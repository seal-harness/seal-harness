{-# LANGUAGE OverloadedStrings #-}
module Seal.Logging.Exceptions
  ( withExceptionLogging
  , withExceptionLoggingRef
  , forkIOLogged
  , mkCorrelationId
  , catchSyncIO
  , trySyncIO
  ) where

import Control.Concurrent (ThreadId, forkIO)
import Control.Exception
  ( catch, throwIO, fromException, SomeException, SomeAsyncException
  , AsyncException (..) )
import Data.Text (Text)
import Data.Text qualified as T
import System.Random (randomIO)

import Seal.Logging.Logger (SealLogger, logIO, escapeNewlines)
import Seal.Session.Log (logTurnError)
import Seal.Handles.Transcript (TranscriptError (..))

import Katip (Severity (..), ls)

withExceptionLogging
  :: SealLogger
  -> Maybe FilePath
  -> Text
  -> IO a
  -> IO (Either Text a)
withExceptionLogging logger mLogPath whereLabel action =
  (Right <$> action) `catch` \e -> do
    case (fromException e :: Maybe AsyncException) of
      Just asyncEx -> do
        logIO logger InfoS (escapeNewlines (ls $
          "shutdown signal in " <> whereLabel <> ": " <> showLs asyncEx))
        logTurnError mLogPath ("shutdown signal in " <> whereLabel <> ": " <> showLs asyncEx)
        throwIO e
      Nothing -> do
        correlationId <- mkCorrelationId
        let (userMsg, fullDetail) = sanitizeException whereLabel e correlationId
        logIO logger ErrorS (escapeNewlines (ls fullDetail))
        logTurnError mLogPath fullDetail
        pure (Left userMsg)

withExceptionLoggingRef
  :: SealLogger
  -> Maybe FilePath
  -> Text
  -> IO a
  -> IO (Either (SomeException, Text) a)
withExceptionLoggingRef logger mLogPath whereLabel action =
  (Right <$> action) `catch` \e -> do
    case (fromException e :: Maybe AsyncException) of
      Just asyncEx -> do
        logIO logger InfoS (escapeNewlines (ls $
          "shutdown signal in " <> whereLabel <> ": " <> showLs asyncEx))
        logTurnError mLogPath ("shutdown signal in " <> whereLabel <> ": " <> showLs asyncEx)
        throwIO e
      Nothing -> do
        correlationId <- mkCorrelationId
        let (_userMsg, fullDetail) = sanitizeException whereLabel e correlationId
        logIO logger ErrorS (escapeNewlines (ls fullDetail))
        logTurnError mLogPath fullDetail
        pure (Left (e, correlationId))

catchSyncIO :: IO a -> a -> IO a
catchSyncIO act fallback =
  act `catch` \e -> case fromException e :: Maybe SomeAsyncException of
    Just _  -> throwIO e
    Nothing -> pure fallback

trySyncIO :: IO a -> IO (Either SomeException a)
trySyncIO act =
  (Right <$> act) `catch` \e -> case fromException e :: Maybe SomeAsyncException of
    Just _  -> throwIO e
    Nothing -> pure (Left e)

mkCorrelationId :: IO Text
mkCorrelationId = do
  n <- abs <$> randomIO :: IO Int
  pure (T.justifyRight 8 '0' (T.pack (show n)))

forkIOLogged :: SealLogger -> Text -> IO () -> IO ThreadId
forkIOLogged logger label action = forkIO $
  action `catch` \e -> case fromException e :: Maybe AsyncException of
    Just _  -> throwIO e
    Nothing -> logIO logger ErrorS
      (escapeNewlines (ls (label <> " thread crashed: " <> showLs e)))

sanitizeException :: Text -> SomeException -> Text -> (Text, Text)
sanitizeException whereLabel e correlationId =
  case (fromException e :: Maybe TranscriptError) of
    Just (TranscriptError te _) ->
      ("transcript error: " <> te, "transcript error: " <> te <> " (" <> whereLabel <> ")")
    Nothing ->
      ( "internal error (" <> whereLabel <> ") [ref: " <> correlationId <> "]"
      , whereLabel <> " failed: " <> T.pack (show e) <> " [ref: " <> correlationId <> "]"
      )

showLs :: Show a => a -> Text
showLs = T.pack . show
