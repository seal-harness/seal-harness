-- | The IO-level three-way race + retry wrapper for tool-call timeout/abort.
--
-- This module is the core of the tool-call-timeout-abort-retry mechanism.
-- It is IO-level (no 'App'/'Env' dependency) — the 'App'→'IO' bridge is at
-- the dispatch call site (design Blocker Resolution #1): the dispatcher
-- captures the 'Env' via 'ask', then re-enters 'App' inside the worker
-- thread via @runApp env (uoRun ...)@. The wrapper itself never imports
-- 'Seal.Types.App' — this keeps the race logic testable without a full
-- 'AppEnv'.
--
-- = The three-way race (worker vs timeout vs abort-poll)
--
-- Per-attempt, three 'IO' actions race (via nested 'race'):
--
-- @
-- (worker vs timeoutDelay) vs waitForAbort pollInterval
-- @
--
-- Nesting order: abort wins over timeout (user intent > resource limit). On
-- the worker winning: return the result. On timeout: 'cancel' the worker
-- (which triggers the 'withManagedProcess' bracket cleanup → process-group
-- kill), return 'ToolTimeout'. On abort: 'cancel' the worker, return
-- 'ToolAborted'.
--
-- = Retry logic
--
-- Retry only on 'ToolTimeout' and 'ToolIOError' (transient). Do NOT retry on
-- 'ToolAborted' (user cancelled — respect immediately) or on 'Right'
-- results (success is success, even if the opcode returned a semantic error
-- — that's not a transport failure). Up to 'ttcRetryMax' attempts,
-- exponential backoff via 'computeRetryDelay'. The loop checks 'isAborted'
-- BEFORE sleeping and AFTER sleeping (before the next attempt) so an abort
-- during the retry sleep is detected promptly (design PM question).
module Seal.Tools.Exec.Timeout
  ( runWithTimeoutAbortRetry
  ) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async
  ( Async, async, cancel, race, wait, waitCatch )
import Control.Exception (IOException, try)

import Seal.Tools.Exec.Abort (AbortFlag, isAborted)
import Seal.Tools.Timeout
  ( Microseconds (..), ToolError (..), ToolTimeoutConfig
  , computeRetryDelay, shouldRetry, ttcAbortPollMicros, ttcRetryMax
  )

runWithTimeoutAbortRetry
  :: forall a
   . ToolTimeoutConfig
  -> AbortFlag
  -> Microseconds
  -> IO (Either ToolError a)
  -> IO (Either ToolError a)
runWithTimeoutAbortRetry cfg flag (Microseconds timeoutUs) action = go 0
  where
    go :: Int -> IO (Either ToolError a)
    go attempt = do
      aborted <- isAborted flag
      if aborted
        then pure (Left ToolAborted)
        else do
          result <- raceThreeWay cfg flag timeoutUs action
          case result of
            Right _ -> pure result
            Left err
              | not (shouldRetry err) -> pure result
              | attempt + 1 >= ttcRetryMax cfg ->
                  pure (Left (ToolRetriesExhausted err))
              | otherwise -> do
                  preSleep <- isAborted flag
                  if preSleep
                    then pure (Left ToolAborted)
                    else do
                      let Microseconds delayUs = computeRetryDelay cfg attempt
                      threadDelay delayUs
                      postSleep <- isAborted flag
                      if postSleep
                        then pure (Left ToolAborted)
                        else go (attempt + 1)

raceThreeWay
  :: forall a
   . ToolTimeoutConfig
  -> AbortFlag
  -> Int
  -> IO (Either ToolError a)
  -> IO (Either ToolError a)
raceThreeWay cfg flag timeoutUs action = do
  worker <- async action
  outer <- race
    (race (wait worker) (threadDelay timeoutUs))
    (abortPoll (ttcAbortPollMicros cfg))
  case outer of
    Left inner -> case inner of
      Left r -> pure r
      Right () -> do
        cancelWorker worker
        pure (Left (ToolTimeout (timeoutUs `div` 1_000_000)))
    Right _aborted -> do
      cancelWorker worker
      pure (Left ToolAborted)
  where
    abortPoll :: Int -> IO Bool
    abortPoll pollUs = do
      let loop = do
            a <- isAborted flag
            if a then pure True else do threadDelay pollUs; loop
      loop

cancelWorker :: Async a -> IO ()
cancelWorker worker = do
  cancel worker
  _ <- try @IOException (waitCatch worker)
  pure ()