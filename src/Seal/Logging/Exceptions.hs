{-# LANGUAGE OverloadedStrings #-}
-- | Unified exception handling helper. Replaces the 6 duplicated @catch@
-- patterns across 'Seal.Gateway.Send', and
-- 'Seal.Channel.Cli' with a single function that:
--
-- 1. Catches /synchronous/ exceptions only. 'AsyncException' (including
--    'ThreadKilled') is rethrown after logging at 'InfoS' — shutdown must
--    propagate to the bracket, not be swallowed.
-- 2. Logs the full exception to the operator log via 'logIO' at 'ErrorS',
--    including the 'where' label and the logger's 'ChannelContext'.
-- 3. Returns a /sanitized/ 'Text' for the user (via 'Left'): a generic
--    message (@\"internal error (\<where\>) [ref: \<correlationId\>]"@)
--    with a short correlation id so the operator can correlate the user's
--    report to the log entry. 'TranscriptError' text passes through
--    unchanged (it's already user-facing).
-- 4. Calls the optional session-log path ('logTurnError') alongside the
--    katip emission, so the per-session @seal.log@ audit trail is kept.
-- 5. Escapes newlines in the exception text before logging (log-injection
--    defense).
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

-- | Run an 'IO' action, catching synchronous exceptions. Logs the exception
-- with the logger's context + the given 'where' label, calls the optional
-- session-log fallback, and returns either a sanitized error text (for the
-- caller to send to the user) or the original result.
--
-- 'AsyncException' (including 'ThreadKilled') is NOT caught — it is
-- rethrown after logging at 'InfoS', so shutdown propagates to the
-- bracket.
withExceptionLogging
  :: SealLogger
  -> Maybe FilePath          -- ^ session log path (for seal.log fallback)
  -> Text                    -- ^ 'where' label (e.g. "slash command", "turn")
  -> IO a
  -> IO (Either Text a)
withExceptionLogging logger mLogPath whereLabel action =
  (Right <$> action) `catch` \e -> do
    case (fromException e :: Maybe AsyncException) of
      Just asyncEx -> do
        logIO logger InfoS (escapeNewlines (ls $
          "shutdown signal in " <> whereLabel <> ": " <> showLs asyncEx))
        -- Also record the shutdown in the per-session log so an operator
        -- inspecting seal.log after a hung session can see WHY the turn
        -- died (e.g. ThreadKilled) rather than just a dangling [TURN]
        -- start with no matching end. Best-effort (logTurnError swallows
        -- IO errors) and rethrown after logging so the bracket cleanup
        -- (idle broadcast) still fires.
        logTurnError mLogPath ("shutdown signal in " <> whereLabel <> ": " <> showLs asyncEx)
        throwIO e
      Nothing -> do
        correlationId <- mkCorrelationId
        let (userMsg, fullDetail) = sanitizeException whereLabel e correlationId
        logIO logger ErrorS (escapeNewlines (ls fullDetail))
        logTurnError mLogPath fullDetail
        pure (Left userMsg)

-- | Like 'withExceptionLogging', but also hands the caller the exception and
-- the correlation id it logged.
--
-- The three-part result exists because a failure report needs all three, and
-- only one of them survives the plain variant:
--
-- * the /exception/ — so the report can classify the real cause. The plain
--   variant consumes it into a sanitized 'Text', which is not recoverable.
-- * the /ref/ — so the report's reference id is the SAME id as the log line.
--   The plain variant mints it internally and only embeds it inside the
--   returned 'Text', so a caller cannot use it to join to @seal.log@.
-- * the /result/ — 'Right' on success, so the caller’s happy path is unchanged.
--
-- 'AsyncException' is rethrown after logging, exactly as in the plain variant:
-- a shutdown is not a failure.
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

-- | Run an 'IO' action, catching only synchronous exceptions and returning
-- the fallback on failure. 'SomeAsyncException' is rethrown (the same rule
-- as 'withExceptionLogging' and the delegation worker's child seam), so a
-- timeout or a thread kill still propagates.
catchSyncIO :: IO a -> a -> IO a
catchSyncIO act fallback =
  act `catch` \e -> case fromException e :: Maybe SomeAsyncException of
    Just _  -> throwIO e
    Nothing -> pure fallback

-- | 'try' for synchronous exceptions only: async exceptions are rethrown.
trySyncIO :: IO a -> IO (Either SomeException a)
trySyncIO act =
  (Right <$> act) `catch` \e -> case fromException e :: Maybe SomeAsyncException of
    Just _  -> throwIO e
    Nothing -> pure (Left e)

-- | Generate a short correlation id (8 hex chars from a random nonce).
mkCorrelationId :: IO Text
mkCorrelationId = do
  n <- abs <$> randomIO :: IO Int
  pure (T.justifyRight 8 '0' (T.pack (show n)))

-- | Fork a thread whose synchronous exceptions are LOGGED rather than left to
-- the RTS default handler.
--
-- Every bare @forkIO@ site in the harness previously had this hole: an
-- exception in the forked thread printed to stderr and left no trace in the
-- session log or anywhere a user would look. In the failure that motivated
-- this work, that is one of the ways a session could appear to simply stop.
--
-- 'AsyncException' is deliberately RETHROWN and NOT logged. This repo uses
-- 'killThread' for ordinary shutdown (@Agent.Runtime.Registry@,
-- @Chat.Telegram@, @Chat.Signal@), so logging it would emit a spurious ERROR
-- on every normal teardown. This mirrors 'withExceptionLogging', which
-- rethrows for the same reason, and the rule stated in the design: a shutdown
-- is not a failure.
--
-- The log line carries the exception's @show@ at @ErrorS@ with a caller
-- supplied label. It is an /operator/ log line, not a user-facing surface --
-- the closed-vocabulary rule that governs 'Seal.Transcript.TurnFailure' is
-- about what crosses to the model and to chat channels, neither of which this
-- touches.
forkIOLogged :: SealLogger -> Text -> IO () -> IO ThreadId
forkIOLogged logger label action = forkIO $
  action `catch` \e -> case fromException e :: Maybe AsyncException of
    Just _  -> throwIO e
    Nothing -> logIO logger ErrorS
      (escapeNewlines (ls (label <> " thread crashed: " <> showLs e)))

-- | Sanitize an exception for user-facing text. Returns:
-- * (userMsg, fullDetail) where userMsg is safe to send to the user
--   and fullDetail is the complete exception text for the operator log.
sanitizeException :: Text -> SomeException -> Text -> (Text, Text)
sanitizeException whereLabel e correlationId =
  case (fromException e :: Maybe TranscriptError) of
    Just (TranscriptError te _) ->
      ("transcript error: " <> te, "transcript error: " <> te <> " (" <> whereLabel <> ")")
    Nothing ->
      ( "internal error (" <> whereLabel <> ") [ref: " <> correlationId <> "]"
      , whereLabel <> " failed: " <> T.pack (show e) <> " [ref: " <> correlationId <> "]"
      )

-- | Helper to show something as LogStr-compatible Text.
showLs :: Show a => a -> Text
showLs = T.pack . show
