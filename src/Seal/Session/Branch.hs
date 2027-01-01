{-# LANGUAGE OverloadedStrings #-}
module Seal.Session.Branch
  ( branchSession
  , forkSession
  , clampBranchLen
  , foldEntryPrefix
  ) where

import Control.Exception (IOException, try)
import Control.Monad (when)
import Data.Aeson qualified as A
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Directory
  ( createDirectoryIfMissing, doesDirectoryExist, doesFileExist
  , removeDirectoryRecursive )

import Seal.Config.Paths
  ( SealPaths, sessionConversationIndexPath, sessionConversationPath
  , sessionDir, sessionEntriesPath, sessionMetaPath )
import Seal.Core.Types (SessionId, sessionIdText)
import Seal.Session.Meta (SessionMeta (..), readSessionMeta)
import Seal.Session.Store (saveSessionMeta)
import Seal.Transcript.ConvIndex (ensureIndex)
import Seal.Transcript.Entries (EntryKind (..), EntryRecord (..), encodeEntryRecordRaw)
import Seal.Util.StrictIO (readFileTextStrict)

clampBranchLen :: Int -> Int -> Int
clampBranchLen parentLen n = max 0 (min parentLen n)

foldEntryPrefix :: Int -> [EntryRecord] -> [EntryRecord]
foldEntryPrefix n = go 0
  where
    go _ [] = []
    go cursor (e : es)
      | after > n = []
      | otherwise = e : go after es
      where
        after = case erKind e of
          EKHarness -> cursor + erConvLen e
          _         -> erConvLen e

branchSession
  :: SealPaths
  -> SessionId
  -> SessionId
  -> Int
  -> IO (Either Text ())
branchSession paths parentSid childSid requestedLen = do
  mParentMeta <- readSessionMeta paths parentSid
  childExists <- doesFileExist (sessionMetaPath paths childSid)
  case (mParentMeta, childExists) of
    (Nothing, _) -> pure (Left ("parent session not found: " <> sessionIdText parentSid))
    (Just _, True) ->
      pure (Left ("refusing to branch into an existing session: " <> sessionIdText childSid))
    (Just _, False) -> do
      let parentConv  = sessionConversationPath paths parentSid
          parentEntry = sessionEntriesPath paths parentSid
          childDir    = sessionDir paths childSid
          childConv   = sessionConversationPath paths childSid
          childEntry  = sessionEntriesPath paths childSid
          childIdx    = sessionConversationIndexPath paths childSid

      eConv <- readConversationByLines parentConv
      case eConv of
        Left err -> pure (Left err)
        Right convBytes -> do
          let n = clampBranchLen (length convBytes) requestedLen
              copiedBytes = take n convBytes
          eResult <- try @IOException $ do
            createDirectoryIfMissing True childDir
            when (n > 0) $ do
              BS.writeFile childConv (BS.concat copiedBytes)
              eEntries <- readEntryPrefix parentEntry n
              case eEntries of
                Right er -> BS.writeFile childEntry er
                Left err -> ioError (userError (T.unpack err))
              _ <- ensureIndex childConv childIdx
              pure ()
          case eResult :: Either IOException () of
            Right () -> pure (Right ())
            Left ioe -> do
              exists <- doesDirectoryExist childDir
              when exists (ignoreIO (removeDirectoryRecursive childDir))
              pure (Left ("could not seed branch: " <> T.pack (show ioe)))

forkSession :: SealPaths -> SessionId -> Int -> SessionMeta -> IO (Either Text SessionMeta)
forkSession paths parentSid n child = do
  eSeed <- branchSession paths parentSid (smId child) n
  case eSeed of
    Left err -> pure (Left err)
    Right () -> do
      let forked = child { smBranchedFrom = Just parentSid }
      saved <- try @IOException (saveSessionMeta paths forked)
      case saved of
        Right () -> pure (Right forked)
        Left ioe -> do
          ignoreIO (removeDirectoryRecursive (sessionDir paths (smId child)))
          pure (Left ("could not save the fork: " <> T.pack (show ioe)))

readConversationByLines :: FilePath -> IO (Either Text [BS.ByteString])
readConversationByLines path = do
  exists <- doesFileExist path
  if not exists
    then pure (Right [])
    else do
      eBs <- try @IOException (BS.readFile path)
      pure $ case eBs of
        Left ioe -> Left ("could not read parent conversation: " <> T.pack (show ioe))
        Right bs ->
          let complete = dropTrailingPartial (BS.split 0x0a bs)
          in Right [ p <> "\n" | p <- complete ]

dropTrailingPartial :: [BS.ByteString] -> [BS.ByteString]
dropTrailingPartial pieces = case reverse pieces of
  ("" : rest) -> reverse rest
  (_  : rest) -> reverse rest
  []          -> []

readEntryPrefix :: FilePath -> Int -> IO (Either Text BS.ByteString)
readEntryPrefix path n = do
  exists <- doesFileExist path
  if not exists
    then pure (Right BS.empty)
    else do
      eRaw <- try @IOException (readFileTextStrict path)
      pure $ case eRaw of
        Left ioe -> Left ("could not read parent entries: " <> T.pack (show ioe))
        Right raw ->
          let decoded = mapMaybe (A.decode . BL.fromStrict . TE.encodeUtf8)
                                (filter (not . T.null) (T.lines raw))
          in Right (BS.concat (map (\e -> encodeEntryRecordRaw e <> "\n")
                                   (foldEntryPrefix n decoded)))

ignoreIO :: IO () -> IO ()
ignoreIO action = do
  _ <- try @IOException action
  pure ()
