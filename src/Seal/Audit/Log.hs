{-# LANGUAGE OverloadedStrings #-}
module Seal.Audit.Log
  ( AuditLogger
  , AuditSink (..)
  , fileAuditSink
  , fileAuditSinkWithGit
  , setAuditLogger
  , globalAuditWrite
  , withAuditLogger
  , auditWrite
  , auditWriteIf
  , formatAuditLine
  , auditFileName
  ) where

import Control.Exception (catch, SomeException, bracket)
import Control.Monad (when)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime (..), getCurrentTime, formatTime, defaultTimeLocale)
import System.FilePath ((</>))
import System.IO.Unsafe (unsafePerformIO)

import Seal.Core.Types (OpName (..), SessionId, sessionIdText)

data AuditSink = AuditSink
  { asWriteLine :: Text -> IO ()
  , asGitHash :: IO (Maybe Text)
  , asOnWrite :: OpName -> Maybe Text -> IO ()
  }

fileAuditSink :: FilePath -> AuditSink
fileAuditSink dir = AuditSink
  { asWriteLine = writeLineToFile dir
  , asGitHash = pure Nothing
  , asOnWrite = \_ _ -> pure ()
  }

fileAuditSinkWithGit :: FilePath -> IO (Maybe Text) -> AuditSink
fileAuditSinkWithGit dir gitHashAction = AuditSink
  { asWriteLine = writeLineToFile dir
  , asGitHash = gitHashAction
  , asOnWrite = \_ _ -> pure ()
  }

writeLineToFile :: FilePath -> Text -> IO ()
writeLineToFile dir line = do
  now <- getCurrentTimeSafe
  let fname = "audit-" <> formatTime defaultTimeLocale "%Y-%m" now <> ".log"
      path = dir </> fname
  appendFile path (T.unpack line <> "\n")
    `catch` \(_ :: SomeException) -> pure ()

getCurrentTimeSafe :: IO UTCTime
getCurrentTimeSafe = getCurrentTime
  `catch` \(_ :: SomeException) -> pure (UTCTime (toEnum 0) 0)

newtype AuditLogger = AuditLogger
  { alSink :: AuditSink
  }

globalAuditLoggerRef :: IORef (Maybe AuditLogger)
globalAuditLoggerRef = unsafePerformIO (newIORef Nothing)
{-# NOINLINE globalAuditLoggerRef #-}

setAuditLogger :: AuditSink -> IO ()
setAuditLogger sink = writeIORef globalAuditLoggerRef (Just (AuditLogger sink))

globalAuditWrite
  :: UTCTime -> Maybe SessionId -> OpName -> Maybe Text
  -> Text -> IO ()
globalAuditWrite ts mSession opName mAction targetId = do
  mLogger <- readIORef globalAuditLoggerRef
  case mLogger of
    Nothing -> pure ()
    Just logger -> do
      mGitHash <- asGitHash (alSink logger) `catch` \(_ :: SomeException) -> pure Nothing
      let line = formatAuditLine ts mSession opName mAction targetId mGitHash
      asWriteLine (alSink logger) line
        `catch` \(_ :: SomeException) -> pure ()
      asOnWrite (alSink logger) opName mAction
        `catch` \(_ :: SomeException) -> pure ()

withAuditLogger :: AuditSink -> (AuditLogger -> IO a) -> IO a
withAuditLogger sink = bracket before after
  where
    before = do
      let logger = AuditLogger sink
      writeIORef globalAuditLoggerRef (Just logger)
      pure logger
    after _ = writeIORef globalAuditLoggerRef Nothing

auditWrite
  :: AuditLogger -> UTCTime -> Maybe SessionId -> OpName -> Maybe Text
  -> Text -> Maybe Text -> IO ()
auditWrite logger ts mSession opName mAction targetId mGitHash = do
  let line = formatAuditLine ts mSession opName mAction targetId mGitHash
  asWriteLine (alSink logger) line
    `catch` \(_ :: SomeException) -> pure ()

auditWriteIf
  :: AuditLogger -> (OpName -> Maybe Text -> Bool)
  -> UTCTime -> Maybe SessionId -> OpName -> Maybe Text
  -> Text -> Maybe Text -> IO ()
auditWriteIf logger predicate ts mSession opName mAction targetId mGitHash =
  when (predicate opName mAction) $
    auditWrite logger ts mSession opName mAction targetId mGitHash

formatAuditLine
  :: UTCTime -> Maybe SessionId -> OpName -> Maybe Text
  -> Text -> Maybe Text -> Text
formatAuditLine ts mSession (OpName opName) mAction targetId mGitHash =
  T.intercalate " "
    [ T.pack (formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%S.%3qZ" ts)
    , "session=" <> maybe "-" sessionIdText mSession
    , "op=" <> opName
    , "action=" <> fromMaybe "-" mAction
    , "id=" <> targetId
    , "git=" <> fromMaybe "-" mGitHash
    ]

auditFileName :: UTCTime -> FilePath
auditFileName ts =
  "audit-" <> formatTime defaultTimeLocale "%Y-%m" ts <> ".log"
