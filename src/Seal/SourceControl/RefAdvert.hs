{-# LANGUAGE OverloadedStrings #-}
-- | The branches a git smart-HTTP advertisement lists, and the one its
-- @HEAD@ points at.
--
-- The answer to @GET \<repo\>.git\/info\/refs?service=git-upload-pack@ is a
-- run of pkt-lines: four hex digits giving the line's length (the four
-- included), then the line; @0000@ is a flush. First the service line and a
-- flush, then one line per ref (@\<object id\> SP \<refname\>@), the first
-- one followed by a NUL and the capabilities, then a flush. The @symref@
-- capability names what @HEAD@ points at, which is the default branch.
--
-- Pure and total. The answer may be cut short (only a bounded prefix is
-- read) or not be an advertisement at all; neither throws. Only names that
-- 'mkBranchName' takes come out, so a hostile answer can't hand the page a
-- name Seal would refuse to clone.
module Seal.SourceControl.RefAdvert
  ( RefAdvert (..)
  , parseAdvertisement
  , maxBranches
  ) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Char (isHexDigit)
import Control.Monad (guard)
import Data.Maybe (fromMaybe, listToMaybe, mapMaybe)
import Data.Set qualified as Set
import Data.Text.Encoding qualified as TE

import Seal.Tools.Args (BranchName, branchNameText, mkBranchName)

-- | What an advertisement says about branches.
data RefAdvert = RefAdvert
  { _refAdvert_branches :: ![BranchName]
    -- ^ The branches, in the order advertised (git sorts them by name).
  , _refAdvert_default :: !(Maybe BranchName)
    -- ^ The branch @HEAD@ points at, when it names one.
  , _refAdvert_truncated :: !Bool
    -- ^ More branches may exist: the cap was reached, or the answer
    -- stopped before its closing flush.
  }
  deriving stock (Eq, Show)

-- | The most branches offered. A person picks from a list, not a dump; a
-- repository with more still takes any name typed.
maxBranches :: Int
maxBranches = 500

data Pkt = PktFlush | PktData !ByteString

-- | Split into pkt-lines. The flag says the input stopped mid-line or held
-- something that is not a pkt-line (a list stopped there has no closing
-- flush, so it reads as cut short); what came before it is kept. Each step
-- consumes at least four bytes, so this always ends.
pktLines :: ByteString -> ([Pkt], Bool)
pktLines = go []
  where
    go acc bs
      | BS.null bs = (reverse acc, False)
      | otherwise = case pktLength (BS.take 4 bs) of
          Just 0 -> go (PktFlush : acc) (BS.drop 4 bs)
          Just n
            | n >= 4 && BS.length bs >= n -> go (PktData (BS.take (n - 4) (BS.drop 4 bs)) : acc) (BS.drop n bs)
          _ -> (reverse acc, True)

-- | The length prefix: exactly four hex digits.
pktLength :: ByteString -> Maybe Int
pktLength h
  | BS.length h == 4 && BC.all isHexDigit h = Just (BS.foldl' (\a c -> a * 16 + hexVal c) 0 h)
  | otherwise = Nothing
  where
    hexVal c
      | c >= 48 && c <= 57 = fromIntegral c - 48
      | c >= 97 && c <= 102 = fromIntegral c - 87
      | otherwise = fromIntegral c - 55

-- | The branches in an advertisement, at most @cap@ of them; 'Nothing' when
-- the answer does not start like an upload-pack advertisement.
parseAdvertisement :: Int -> ByteString -> Maybe RefAdvert
parseAdvertisement cap body = case pkts of
  PktData svc : PktFlush : rest
    | stripNl svc == "# service=git-upload-pack" -> Just (fromRefs rest)
  _ -> Nothing
  where
    (pkts, _) = pktLines body
    fromRefs rest =
      let (refPkts, after) = break isFlush rest
          lines' = [ stripNl d | PktData d <- refPkts ]
          found = dedupe (mapMaybe (branchOf . refName) lines')
          caps = listToMaybe [ BS.drop 1 c | l <- lines', let c = BS.dropWhile (/= 0) l, not (BS.null c) ]
          -- Only the closing flush says the list is whole.
          ended = not (null after)
      in RefAdvert
           { _refAdvert_branches = take cap found
           , _refAdvert_default = caps >>= headTarget
           , _refAdvert_truncated = not ended || length found > cap
           }
    isFlush = \case
      PktFlush -> True
      PktData _ -> False

-- | The refname of a ref line: after the object id and a space, before
-- any NUL. 'Nothing' for anything else.
refName :: ByteString -> Maybe ByteString
refName l =
  let (oid, rest) = BS.break (== 32) (BS.takeWhile (/= 0) l)
  in if (BS.length oid == 40 || BS.length oid == 64) && BC.all isHexDigit oid && not (BS.null rest)
       then Just (BS.drop 1 rest)
       else Nothing

-- | The branch a refname names, when it is one Seal takes.
branchOf :: Maybe ByteString -> Maybe BranchName
branchOf mRef = do
  ref <- mRef
  raw <- BS.stripPrefix "refs/heads/" ref
  guard (not (BS.null raw) && BS.length raw <= 255)
  t <- either (const Nothing) Just (TE.decodeUtf8' raw)
  b <- either (const Nothing) Just (mkBranchName t)
  -- mkBranchName trims; a name that needed trimming isn't the one advertised.
  if branchNameText b == t then Just b else Nothing

-- | The branch the @symref=HEAD:refs\/heads\/\<b\>@ capability names.
headTarget :: ByteString -> Maybe BranchName
headTarget caps =
  listToMaybe (mapMaybe (branchOf . BS.stripPrefix "symref=HEAD:") (BC.words caps))

stripNl :: ByteString -> ByteString
stripNl b = fromMaybe b (BS.stripSuffix "\n" b)

dedupe :: [BranchName] -> [BranchName]
dedupe = go Set.empty
  where
    go _ [] = []
    go seen (b : bs)
      | Set.member (branchNameText b) seen = go seen bs
      | otherwise = b : go (Set.insert (branchNameText b) seen) bs
