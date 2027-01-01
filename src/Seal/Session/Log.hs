{-# LANGUAGE OverloadedStrings #-}
-- | Best-effort per-session diagnostic log (@\<sessionDir\>\/seal.log@).
--
-- Records turn lifecycle events (start/end/duration) and failures (exceptions,
-- provider errors) that are NOT already captured in @entries.jsonl@ or
-- @conversation.jsonl@. The transcript files record what the model + opcodes
-- did; this log records what the /harness/ did — where it started, where it
-- stopped, and why it failed when it failed.
--
-- Design constraints:
--
-- 1. /Best-effort, never throws./ A write error (full disk, permissions,
--    missing parent dir) is swallowed — the log must never break the agent
--    loop. The worst case is a missing log line, not a crashed session.
-- 2. /Append-only, one line per event./ Each line carries an ISO-8601
--    timestamp prefix + a level tag + the message. Human-readable,
--    grep-friendly.
-- 3. /No duplication of transcript data./ Message content, tool-call inputs,
--    and opcode results are already in @conversation.jsonl@ / @entries.jsonl@.
--    This log records only lifecycle boundaries + failure diagnostics.
module Seal.Session.Log
  ( appendSessionLog
  , logTurnStart
  , logTurnEnd
  , logTurnError
  , logProviderError
  , logMaxTurns
  , logTruncation
  , logTruncationGiveUp
  , logModelResponse
  , logStreamResult
  , logToolDispatch
  , logDegenerateResponse
  , logRetryAttempt
  , logRetryExhausted
  , maxLengthContinueRetries
  ) where

import Control.Exception (catch, SomeException)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime, getCurrentTime, formatTime, defaultTimeLocale)
import System.IO (withFile, IOMode (AppendMode), hPutStr)
import Seal.Providers.Class (StopReason (..), ContentBlock (..))
import Seal.Core.Types (OpName (..))

maxLengthContinueRetries :: Int
maxLengthContinueRetries = 3

appendSessionLog :: Maybe FilePath -> Text -> Text -> IO ()
appendSessionLog Nothing       _     _ = pure ()
appendSessionLog (Just path) level msg = do
  now <- getCurrentTime
  let line = T.unpack (formatLogLine now level msg)
  withFile path AppendMode (`hPutStr` (line <> "\n"))
    `catch` \(_ :: SomeException) -> pure ()

formatLogLine :: UTCTime -> Text -> Text -> Text
formatLogLine ts level msg =
  T.pack (formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%S%3QZ" ts)
  <> " [" <> level <> "] " <> msg

logTurnStart :: Maybe FilePath -> Int -> IO ()
logTurnStart mPath turnN =
  appendSessionLog mPath "TURN" ("start (turns remaining: " <> T.pack (show turnN) <> ")")

logTurnEnd :: Maybe FilePath -> Int -> Integer -> IO ()
logTurnEnd mPath turnN ms =
  appendSessionLog mPath "TURN" ("end (turns remaining: " <> T.pack (show turnN)
    <> ", " <> T.pack (show ms) <> "ms)")

logTurnError :: Maybe FilePath -> Text -> IO ()
logTurnError mPath err =
  appendSessionLog mPath "ERROR" ("turn failed: " <> err)

logProviderError :: Maybe FilePath -> Text -> IO ()
logProviderError mPath err =
  appendSessionLog mPath "ERROR" ("provider error: " <> err)

logMaxTurns :: Maybe FilePath -> IO ()
logMaxTurns mPath =
  appendSessionLog mPath "WARN" "stopped: too many tool turns (hit aeMaxTurns)"

logTruncation :: Maybe FilePath -> Int -> IO ()
logTruncation mPath attempt =
  appendSessionLog mPath "WARN"
    ("response truncated (StopMaxTokens) - requesting continuation ("
      <> T.pack (show attempt) <> "/" <> T.pack (show maxLengthContinueRetries) <> ")")

logTruncationGiveUp :: Maybe FilePath -> IO ()
logTruncationGiveUp mPath =
  appendSessionLog mPath "WARN"
    ("stopped: response remained truncated after "
      <> T.pack (show maxLengthContinueRetries)
      <> " continuation attempts")

logModelResponse :: Maybe FilePath -> StopReason -> [ContentBlock] -> IO ()
logModelResponse mPath stopReason blocks =
  appendSessionLog mPath "DEBUG"
    ("model response: stop=" <> stopReasonText stopReason
      <> " blocks=" <> T.pack (show (length blocks))
      <> " toolCalls=" <> T.pack (show (length [ () | CbToolUse{} <- blocks ]))
      <> " textLen=" <> T.pack (show (sum [ T.length t | CbText t <- blocks ]))
      <> " thinkingLen=" <> T.pack (show (sum [ T.length t | CbThinking t <- blocks ])))

logStreamResult :: Maybe FilePath -> Either Text a -> IO ()
logStreamResult mPath result =
  appendSessionLog mPath "DEBUG" $
    case result of
      Right _ -> "stream result: success"
      Left err
        | err == "(stopped)" -> "stream result: aborted (user stop)"
        | "stream timed out" `T.isInfixOf` err -> "stream result: timeout"
        | otherwise -> "stream result: error (" <> err <> ")"

logToolDispatch :: Maybe FilePath -> OpName -> Bool -> Int -> IO ()
logToolDispatch mPath (OpName name) isError resultSize =
  appendSessionLog mPath "DEBUG"
    ("tool dispatch: " <> name
      <> " result=" <> (if isError then "error" else "ok")
      <> " parts=" <> T.pack (show resultSize))

logDegenerateResponse :: Maybe FilePath -> StopReason -> [ContentBlock] -> IO ()
logDegenerateResponse mPath stopReason blocks =
  appendSessionLog mPath "WARN"
    ("degenerate response: stop=" <> stopReasonText stopReason
      <> " blocks=" <> T.pack (show (length blocks))
      <> " — model returned no usable content (no tool calls, no text)")

logRetryAttempt :: Maybe FilePath -> Int -> Int -> Text -> Int -> IO ()
logRetryAttempt mPath attempt maxRetries reason delayMs =
  appendSessionLog mPath "INFO"
    ("retry attempt " <> T.pack (show attempt) <> "/" <> T.pack (show maxRetries)
      <> ": reason=" <> reason
      <> " backoff=" <> T.pack (show delayMs) <> "ms")

logRetryExhausted :: Maybe FilePath -> Int -> Text -> IO ()
logRetryExhausted mPath maxRetries reason =
  appendSessionLog mPath "ERROR"
    ("retry exhausted after " <> T.pack (show maxRetries)
      <> " attempts: " <> reason
      <> " — see seal.log for full diagnostic details")

stopReasonText :: StopReason -> Text
stopReasonText StopEnd        = "StopEnd"
stopReasonText StopToolUse    = "StopToolUse"
stopReasonText StopMaxTokens  = "StopMaxTokens"
stopReasonText (StopOther t)  = "StopOther:" <> t
