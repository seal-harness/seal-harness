{-# LANGUAGE OverloadedStrings #-}
module Seal.Tools.Exec.TimeoutSpec (spec) where

import Control.Concurrent (forkIO, threadDelay)
import Test.Hspec

import Seal.Tools.Exec.Abort
import Seal.Tools.Exec.Timeout
import Seal.Tools.Timeout

spec :: Spec
spec = describe "Seal.Tools.Exec.Timeout" $ do

  let cfg = defaultToolTimeoutConfig

  describe "runWithTimeoutAbortRetry" $ do

    it "fast-completing action returns result immediately" $ do
      flag <- newAbortFlag
      let action = pure (Right ("done" :: String) :: Either ToolError String)
      r <- runWithTimeoutAbortRetry cfg flag (Microseconds 1_000_000) action
      r `shouldBe` Right "done"

    it "hanging action times out (retried then exhausted)" $ do
      flag <- newAbortFlag
      let cfg' = cfg { ttcDefaultSeconds = 1, ttcRetryMax = 3, ttcRetryBaseMicros = 1_000, ttcRetryFactor = 1.0 }
          tinyTimeout = Microseconds 50_000
          action = do
            threadDelay 10_000_000
            pure (Right "should not reach" :: Either ToolError String)
      r <- runWithTimeoutAbortRetry cfg' flag tinyTimeout action
      case r of
        Left (ToolRetriesExhausted (ToolTimeout _)) -> pure ()
        _ -> expectationFailure ("expected ToolRetriesExhausted ToolTimeout, got " ++ show r)

    it "aborted action returns ToolAborted" $ do
      flag <- newAbortFlag
      setAbort flag
      let action = do
            threadDelay 10_000_000
            pure (Right "should not reach" :: Either ToolError String)
      r <- runWithTimeoutAbortRetry cfg flag (Microseconds 1_000_000) action
      r `shouldBe` Left ToolAborted

    it "aborted mid-action returns ToolAborted (detected during race)" $ do
      flag <- newAbortFlag
      let cfg' = cfg { ttcAbortPollMicros = 10_000, ttcDefaultSeconds = 10 }
          action = do
            threadDelay 5_000_000
            pure (Right "should not reach" :: Either ToolError String)
      _ <- forkSetAbort flag 30_000
      r <- runWithTimeoutAbortRetry cfg' flag (Microseconds 60_000_000) action
      case r of
        Left ToolAborted -> pure ()
        _ -> expectationFailure ("expected ToolAborted, got " ++ show r)

    it "transient IO error retried 3x then ToolRetriesExhausted" $ do
      flag <- newAbortFlag
      let cfg' = cfg { ttcRetryMax = 3, ttcRetryBaseMicros = 1_000, ttcRetryFactor = 1.0 }
          action = pure (Left (ToolIOError "transient") :: Either ToolError String)
      r <- runWithTimeoutAbortRetry cfg' flag (Microseconds 1_000_000) action
      case r of
        Left (ToolRetriesExhausted (ToolIOError _)) -> pure ()
        _ -> expectationFailure ("expected ToolRetriesExhausted ToolIOError, got " ++ show r)

    it "successful action not retried (returns immediately)" $ do
      flag <- newAbortFlag
      let action = pure (Right ("ok" :: String) :: Either ToolError String)
      r <- runWithTimeoutAbortRetry cfg flag (Microseconds 1_000_000) action
      r `shouldBe` Right "ok"

    it "abort during retry sleep: detected before next attempt" $ do
      flag <- newAbortFlag
      let cfg' = cfg { ttcRetryMax = 5, ttcRetryBaseMicros = 500_000, ttcRetryFactor = 1.0 }
          action = pure (Left (ToolTimeout 1) :: Either ToolError String)
      _ <- forkSetAbort flag 100_000
      r <- runWithTimeoutAbortRetry cfg' flag (Microseconds 10_000_000) action
      case r of
        Left ToolAborted -> pure ()
        _ -> expectationFailure ("expected ToolAborted (abort during sleep), got " ++ show r)

    it "ToolAborted is NOT retried (respects user cancellation immediately)" $ do
      flag <- newAbortFlag
      let action = pure (Left ToolAborted :: Either ToolError String)
      r <- runWithTimeoutAbortRetry cfg flag (Microseconds 1_000_000) action
      r `shouldBe` Left ToolAborted

    it "Right result with error semantics is NOT retried" $ do
      flag <- newAbortFlag
      -- A 'Right' result that's semantically an error (the opcode returned
      -- an error OpResult). This is NOT a transport failure — must NOT retry.
      let action = pure (Right ("semantic error" :: String) :: Either ToolError String)
      r <- runWithTimeoutAbortRetry cfg flag (Microseconds 1_000_000) action
      r `shouldBe` Right "semantic error"

forkSetAbort :: AbortFlag -> Int -> IO ()
forkSetAbort flag delayUs = do
  _ <- forkIO $ do
    threadDelay delayUs
    setAbort flag
  pure ()