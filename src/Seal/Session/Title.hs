{-# LANGUAGE OverloadedStrings #-}
module Seal.Session.Title
  ( normalizeSessionTitle
  , sessionTitleMaxChars
  , readOwnTitle
  , writeOwnTitle
  , setOwnTitle
  , OwnTitleOutcome (..)
  ) where

import Control.Exception (IOException, try)
import Data.ByteString qualified as BS
import Data.Char (GeneralCategory (..), generalCategory, isAlphaNum, isControl, isSpace)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Directory (createDirectoryIfMissing, renameFile)
import System.FilePath (takeBaseName, takeDirectory)
import System.IO (Handle, hClose, openBinaryTempFile)
import System.Posix.Files (getSymbolicLinkStatus, isRegularFile, setFileMode)
import System.Posix.IO
  ( OpenMode (..), OpenFileFlags (..), defaultFileFlags, fdToHandle, openFd )

import Seal.Config.Paths (SealPaths, sessionOwnTitlePath)
import Seal.Core.Types (SessionId, isValidSessionId, sessionIdText)
import Seal.Session.Meta (SessionMeta (..), readSessionMeta)

sessionTitleMaxChars :: Int
sessionTitleMaxChars = 80

ownTitleReadLimit :: Int
ownTitleReadLimit = 4096

data OwnTitleOutcome
  = OwnTitleSet Text
  | OwnTitleRefused
  | OwnTitleUnreadable
  | OwnTitleNoSession
  deriving stock (Eq, Show)

normalizeSessionTitle :: Text -> Maybe Text
normalizeSessionTitle raw
  | T.null cut || not (T.any isAlphaNum cut) = Nothing
  | otherwise = Just cut
  where
    spaced = T.map spaceOut raw
    kept   = T.filter keep spaced
    flat   = T.unwords (T.words kept)
    cut    = cutTitle flat

spaceOut :: Char -> Char
spaceOut c
  | isSpace c = ' '
  | otherwise = case generalCategory c of
      LineSeparator      -> ' '
      ParagraphSeparator -> ' '
      _                  -> c

keep :: Char -> Bool
keep c
  | c == '\x200C' || c == '\x200D' = True
  | otherwise = case generalCategory c of
      Control            -> False
      Format             -> False
      LineSeparator      -> False
      ParagraphSeparator -> False
      _                  -> not (isControl c)

cutTitle :: Text -> Text
cutTitle t
  | T.length t <= sessionTitleMaxChars = t
  | otherwise = T.dropWhileEnd (== ' ') (T.take (sessionTitleMaxChars - 1) t) <> "…"

readOwnTitle :: SealPaths -> SessionId -> IO (Maybe Text)
readOwnTitle paths sid
  | not (isValidSessionId (sessionIdText sid)) = pure Nothing
  | otherwise = do
      let path = sessionOwnTitlePath paths sid
      eRes <- try @IOException (readRegular path)
      pure $ case eRes of
        Left _ -> Nothing
        Right Nothing -> Nothing
        Right (Just raw) -> case TE.decodeUtf8' raw of
          Left _   -> Nothing
          Right t  -> normalizeSessionTitle t

readRegular :: FilePath -> IO (Maybe BS.ByteString)
readRegular path = do
  st <- getSymbolicLinkStatus path
  if not (isRegularFile st)
    then pure Nothing
    else do
      fd <- openFd path ReadOnly defaultFileFlags { nofollow = True, nonBlock = True }
      h <- fdToHandle fd
      eBs <- try @IOException (readCapped h)
      hClose h
      pure $ case eBs of
        Left _  -> Nothing
        Right bs
          | BS.length bs > ownTitleReadLimit -> Nothing
          | otherwise                        -> Just bs

readCapped :: Handle -> IO BS.ByteString
readCapped h = BS.hGet h (ownTitleReadLimit + 1)

-- | Write a session's own title, atomically.
--
-- A unique temp file in the session directory, chmod @0600@, then rename — the
-- shape of 'Seal.Session.Mark.writeSessionMark'. A half-written title file
-- must never exist, because a truncated title would surface as a partial name.
--
-- There is no delete path: nothing in this feature removes a session's title.
-- Only the person takes a title away, by naming the session themselves.
writeOwnTitle :: SealPaths -> SessionId -> Text -> IO ()
writeOwnTitle paths sid title = do
  let path = sessionOwnTitlePath paths sid
      dir  = takeDirectory path
  createDirectoryIfMissing True dir
  setFileMode dir 0o700
  (tmp, h) <- openBinaryTempFile dir (takeBaseName path <> ".tmp")
  BS.hPut h (TE.encodeUtf8 title)
  hClose h
  setFileMode tmp 0o600
  renameFile tmp path

setOwnTitle :: SealPaths -> SessionId -> Text -> IO OwnTitleOutcome
setOwnTitle paths sid title = do
  mMeta <- readSessionMeta paths sid
  case mMeta of
    Nothing -> pure OwnTitleNoSession
    Just meta
      | personNamed (smDescription meta) -> pure OwnTitleRefused
      | otherwise -> case normalizeSessionTitle title of
          Nothing -> pure OwnTitleUnreadable
          Just t  -> do
            writeOwnTitle paths sid t
            pure (OwnTitleSet t)

personNamed :: Maybe Text -> Bool
personNamed mDesc = case mDesc of
  Just d  -> not (T.null (T.strip d))
  Nothing -> False
