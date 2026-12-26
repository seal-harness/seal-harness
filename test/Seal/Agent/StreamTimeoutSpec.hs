{-# LANGUAGE OverloadedStrings #-}
-- | Unit tests for the pure provider-stream watchdog logic
-- ('Seal.Agent.StreamTimeout'). The loop-level behaviour (a raced stream
-- surviving past the old flat cap, a stalled stream killed with a
-- truthful message) is pinned by the integration tests in
-- "Seal.Agent.LoopSpec" under @stream watchdog@.
module Seal.Agent.StreamTimeoutSpec (spec) where

import Data.IORef (newIORef)
import Data.Text qualified as T
import Data.Time (UTCTime (..), addUTCTime, diffUTCTime, fromGregorian)
import System.Timeout (timeout)
import Test.Hspec (Expectation, Spec, describe, it, shouldBe, shouldSatisfy)
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck

import Seal.Agent.StreamTimeout
import Seal.Core.Types (ToolCallId (..))
import Seal.Providers.Class (StreamEvent (..), StopReason (..), Usage (..))

-- | A fixed epoch so every deadline test reads as plain offsets.
epoch :: UTCTime
epoch = UTCTime (fromGregorian 2026 11 30) 0

-- | @epoch + n seconds@.
at :: Double -> UTCTime
at s = addUTCTime (realToFrac s) epoch

-- | Assert the message contains a fragment (repo style for Text).
hasFragment :: T.Text -> T.Text -> Expectation
hasFragment msg frag = msg `shouldSatisfy` (frag `T.isInfixOf`)

-- | Assert the verdict is 'Nothing' (keep streaming).
keepGoing :: StreamTimeoutConfig -> Double -> StreamProgress -> Expectation
keepGoing cfg now p = watchdogVerdict cfg (at now) p `shouldBe` Nothing

-- | Assert the verdict is the given kill.
killsWith :: StreamKill -> StreamTimeoutConfig -> Double -> StreamProgress -> Expectation
killsWith k cfg now p = watchdogVerdict cfg (at now) p `shouldBe` Just k

spec :: Spec
spec = describe "Seal.Agent.StreamTimeout" $ do

  describe "defaultStreamTimeoutConfig" $
    it "keeps the 300s stall window and raises the total cap to 1800s" $ do
      stcIdleSeconds defaultStreamTimeoutConfig `shouldBe` 300
      stcTotalSeconds defaultStreamTimeoutConfig `shouldBe` 1800

  describe "watchdogVerdict" $ do
    let cfg = StreamTimeoutConfig { stcIdleSeconds = 5, stcTotalSeconds = 100 }
        fresh = initialStreamProgress epoch

    it "lets a stream run while chunks keep arriving inside the idle window" $ do
      let active = noteStreamEvent (at 4.9) (StreamTextChunk "x") fresh
      keepGoing cfg 4.9 active
      keepGoing cfg 5 active     -- the window counts from the LAST chunk
      keepGoing cfg 8.9 active
      -- silence since 4.9: stalls at 9.9, i.e. 5s after the last chunk
      killsWith SkIdle cfg 9.9 active
      killsWith SkIdle cfg 10 active

    it "kills a silent stream at exactly the idle window (never-emitted case)" $ do
      keepGoing cfg 4.999 fresh
      killsWith SkIdle cfg 5 fresh
      killsWith SkIdle cfg 6 fresh

    it "kills an actively-streaming stream at the total cap, not the idle window" $ do
      let shortCap = StreamTimeoutConfig { stcIdleSeconds = 100, stcTotalSeconds = 50 }
          started = initialStreamProgress (at 1)
          active = noteStreamEvent (at 51) (StreamTextChunk "x") started
          -- last chunk at 51, started at 1: at 52 the elapsed (51s) exceeds total
      killsWith SkTotal shortCap 52 active

    it "reports the total cap when both deadlines have passed between polls" $ do
      let cfg' = StreamTimeoutConfig { stcIdleSeconds = 100, stcTotalSeconds = 150 }
          stalled = initialStreamProgress epoch
      killsWith SkTotal cfg' 200 stalled

  describe "noteStreamEvent" $ do
    it "counts every event and accumulates UTF-8 payload bytes" $ do
      let p0 = initialStreamProgress epoch
          p1 = noteStreamEvent (at 1) (StreamTextChunk "hello") p0
          p2 = noteStreamEvent (at 2) (StreamThinkingChunk "héllo") p1
          p3 = noteStreamEvent (at 3) (StreamToolDelta (ToolCallId "t1") "{\"a\":1}") p2
          p4 = noteStreamEvent (at 4) (StreamDone StopEnd (Usage 0 0)) p3
      spChunks p4 `shouldBe` 4
      -- "hello" = 5 B; "héllo" = 6 B (é is 2 UTF-8 bytes); delta = 7 B; done = 0
      spBytes p4 `shouldBe` 18
      spLastChunkAt p4 `shouldBe` at 4
      spStartedAt p4 `shouldBe` epoch

    it "counts a text chunk's UTF-8 length, not its char count" $ do
      let p1 = noteStreamEvent (at 1) (StreamTextChunk "€€€") (initialStreamProgress epoch)
      spBytes p1 `shouldBe` 9

  describe "watchdogPollMicros" $ do
    it "polls at most every 250ms (default: 4 wakeups/s per stream)" $
      watchdogPollMicros defaultStreamTimeoutConfig `shouldBe` 250_000
    it "shrinks to a quarter of the smaller window for sub-second configs" $
      watchdogPollMicros (StreamTimeoutConfig 0.15 30) `shouldBe` 37_500
    it "never polls slower than the smaller window and floors at 10ms" $
      watchdogPollMicros (StreamTimeoutConfig 0.02 30) `shouldBe` 10_000

  describe "renderStreamKill" $ do
    -- Two chunks, 12 bytes, started at epoch.
    let cfg = defaultStreamTimeoutConfig
        p = noteStreamEvent epoch (StreamTextChunk "12345678")
          (noteStreamEvent epoch (StreamTextChunk "1234") (initialStreamProgress epoch))
        idleMsg = renderStreamKill cfg SkIdle (at 315) p "ollama" "glm-5.3"
        totalMsg = renderStreamKill cfg SkTotal (at 1800) p "ollama" "glm-5.3"

    it "an idle kill says the provider went silent, for how long, and what arrived" $ do
      idleMsg `hasFragment` "stream stalled: no data from ollama/glm-5.3 for 300s"
      idleMsg `hasFragment` "(2 chunks, 12 B over 315s)"
      idleMsg `hasFragment`
        "the provider connection is open but silent; send the message again to retry"

    it "a total-cap kill says the stream was still receiving and names the knob" $ do
      totalMsg `hasFragment`
        "stream reached the 1800s total cap while still receiving from ollama/glm-5.3"
      totalMsg `hasFragment` "(2 chunks, 12 B over 1800s)"
      totalMsg `hasFragment`
        "raise [stream_timeout] total_seconds if the model legitimately needs longer"

    it "renders fractional seconds verbatim (the operator set them)" $ do
      let small = StreamTimeoutConfig 0.15 0.3
          msg = renderStreamKill small SkIdle (at 0.2) p "ollama" "m"
      msg `hasFragment` "for 0.15s"

    it "renders kibibytes for larger payloads" $ do
      let big = noteStreamEvent epoch (StreamTextChunk (T.replicate 8192 "a"))
              (initialStreamProgress epoch)
          msg = renderStreamKill defaultStreamTimeoutConfig SkIdle (at 315) big "p" "m"
      msg `hasFragment` "8.0 KiB"

  describe "runStreamWatchdog" $
    it "returns the verdict on the first check when a deadline has already passed" $ do
      let stale = initialStreamProgress (UTCTime (fromGregorian 2020 1 1) 0)
      ref <- newIORef stale
      -- Bounded: a watchdog that never fires must fail the test, not hang it.
      mKill <- timeout 5_000_000 (runStreamWatchdog defaultStreamTimeoutConfig ref)
      mKill `shouldBe` Just SkTotal

  -- The contract, randomized over bounded windows and clock offsets: a
  -- kill may only fire once its own deadline has actually passed, and the
  -- total cap takes precedence. Both kill kinds and the keep-going case
  -- occur across the generated space (windows and offsets range freely
  -- past and before each other), so this is not vacuous.
  prop "fires only when its deadline has passed, total cap first" $
    forAll (choose (1 :: Int, 300)) $ \idle ->
      forAll (choose (1 :: Int, 600)) $ \totalS ->
        forAll (choose (0 :: Int, 1000)) $ \start ->
          forAll (choose (start :: Int, start + totalS + 50)) $ \lastChunk ->
            forAll (choose (start :: Int, start + totalS + 50)) $ \now -> do
              let cfg = StreamTimeoutConfig (fromIntegral idle) (fromIntegral totalS)
                  started = at (fromIntegral start)
                  p = StreamProgress
                        { spStartedAt = started
                        , spLastChunkAt = at (fromIntegral lastChunk)
                        , spChunks = 0
                        , spBytes = 0
                        }
                  nowT = at (fromIntegral now)
                  elapsed = realToFrac (nowT `diffUTCTime` started) :: Double
                  silence = realToFrac (nowT `diffUTCTime` at (fromIntegral lastChunk)) :: Double
              case watchdogVerdict cfg nowT p of
                Nothing -> (elapsed < fromIntegral totalS && silence < fromIntegral idle) `shouldBe` True
                Just SkTotal -> (elapsed >= fromIntegral totalS) `shouldBe` True
                Just SkIdle -> (silence >= fromIntegral idle && elapsed < fromIntegral totalS) `shouldBe` True
