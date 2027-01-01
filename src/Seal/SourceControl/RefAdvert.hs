{-# LANGUAGE OverloadedStrings #-}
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

data RefAdvert = RefAdvert
  { _refAdvert_branches :: ![BranchName]
  , _refAdvert_default :: !(Maybe BranchName)
  , _refAdvert_truncated :: !Bool
  }
  deriving stock (Eq, Show)

maxBranches :: Int
maxBranches = 500

data Pkt = PktFlush | PktData !ByteString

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

pktLength :: ByteString -> Maybe Int
pktLength h
  | BS.length h == 4 && BC.all isHexDigit h = Just (BS.foldl' (\a c -> a * 16 + hexVal c) 0 h)
  | otherwise = Nothing
  where
    hexVal c
      | c >= 48 && c <= 57 = fromIntegral c - 48
      | c >= 97 && c <= 102 = fromIntegral c - 87
      | otherwise = fromIntegral c - 55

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
          ended = not (null after)
      in RefAdvert
           { _refAdvert_branches = take cap found
           , _refAdvert_default = caps >>= headTarget
           , _refAdvert_truncated = not ended || length found > cap
           }
    isFlush = \case
      PktFlush -> True
      PktData _ -> False

refName :: ByteString -> Maybe ByteString
refName l =
  let (oid, rest) = BS.break (== 32) (BS.takeWhile (/= 0) l)
  in if (BS.length oid == 40 || BS.length oid == 64) && BC.all isHexDigit oid && not (BS.null rest)
       then Just (BS.drop 1 rest)
       else Nothing

branchOf :: Maybe ByteString -> Maybe BranchName
branchOf mRef = do
  ref <- mRef
  raw <- BS.stripPrefix "refs/heads/" ref
  guard (not (BS.null raw) && BS.length raw <= 255)
  t <- either (const Nothing) Just (TE.decodeUtf8' raw)
  b <- either (const Nothing) Just (mkBranchName t)
  if branchNameText b == t then Just b else Nothing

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
