{-# LANGUAGE OverloadedStrings #-}
-- | The provider-stream watchdog. The loop races every provider stream
-- against two deadlines (see 'watchdogVerdict'):
--
-- 1. /Idle window/ ('stcIdleSeconds'): no chunk received for this long
--    means the connection is open but silent — a genuine stall. This is
--    what the pre-watchdog error message always /claimed/ (\"no data for
--    5 minutes\"); the old implementation was in fact a flat
--    total-duration cap, so a response streaming actively was killed at
--    five minutes with a message that denied it (#369).
--
-- 2. /Total cap/ ('stcTotalSeconds'): a backstop for a stream that keeps
--    receiving forever. Its message says the stream was /still receiving/
--    and names the config knob to raise.
--
-- When both deadlines would fire between two poll ticks, the total cap
-- wins (the bounded kill takes precedence over the stall diagnosis).
--
-- All decision logic here is pure and unit-tested directly; the loop's
-- call site wires 'runStreamWatchdog' into its existing abort race and
-- is the only behavioural edit. Config resolution mirrors @[tool_timeout]@:
-- an optional @[stream_timeout]@ section ('Seal.Config.File') with
-- 'Double' seconds, compiled-in defaults, clamped to >= 1s.
module Seal.Agent.StreamTimeout
  ( StreamTimeoutConfig (..)
  , defaultStreamTimeoutConfig
  , StreamProgress (..)
  , initialStreamProgress
  , streamEventBytes
  , noteStreamEvent
  , StreamKill (..)
  , watchdogVerdict
  , watchdogPollMicros
  , renderStreamKill
  , runStreamWatchdog
  ) where

import Control.Concurrent (threadDelay)
import Data.ByteString.Char8 qualified as BS
import Data.IORef (IORef, readIORef)
import Data.Text (Text)
import Data.Text.Encoding qualified as TE
import Data.Text qualified as T
import Data.Time (UTCTime, diffUTCTime, getCurrentTime)
import Text.Printf (printf)

import Seal.Providers.Class (StreamEvent (..))

-- | The two watchdog windows, in seconds. 'stcIdleSeconds' preserves the
-- pre-watchdog stall detection (300s); 'stcTotalSeconds' replaces the old
-- flat 5-minute /total/ cap with a generous backstop, because the flat cap
-- is what killed every legitimately-long generation on slow or hosted
-- models (#369).
data StreamTimeoutConfig = StreamTimeoutConfig
  { stcIdleSeconds :: Double
    -- ^ Kill when no chunk has been received for this long.
  , stcTotalSeconds :: Double
    -- ^ Backstop: kill when the stream has run this long, however
    -- actively it is receiving.
  } deriving stock (Eq, Show)

-- | Idle 5 minutes (unchanged stall detection), total 30 minutes
-- (raised from the old flat 5-minute cap — see the module docs).
defaultStreamTimeoutConfig :: StreamTimeoutConfig
defaultStreamTimeoutConfig = StreamTimeoutConfig
  { stcIdleSeconds = 300
  , stcTotalSeconds = 1800
  }

-- | What the watchdog has observed so far. 'spLastChunkAt' starts equal to
-- 'spStartedAt', so a stream that never emits a chunk stalls at exactly
-- the idle window (\"no data for 300s, 0 chunks\") — truthful, not a
-- special case.
data StreamProgress = StreamProgress
  { spStartedAt :: UTCTime
    -- ^ When the stream call began (both deadlines are measured from here).
  , spLastChunkAt :: UTCTime
    -- ^ When the last chunk of any kind arrived.
  , spChunks :: !Int
    -- ^ Total events received (text, thinking, tool-call lifecycle).
  , spBytes :: !Int
    -- ^ Total payload bytes received (UTF-8 length of text deltas +
    -- tool-argument deltas; lifecycle events carry none).
  } deriving stock (Eq, Show)

-- | A stream starting at @now@ with nothing received yet.
initialStreamProgress :: UTCTime -> StreamProgress
initialStreamProgress now = StreamProgress
  { spStartedAt = now
  , spLastChunkAt = now
  , spChunks = 0
  , spBytes = 0
  }

-- | Payload bytes carried by one event, for 'spBytes' accounting.
streamEventBytes :: StreamEvent -> Int
streamEventBytes ev = case ev of
  StreamTextChunk t      -> utf8Len t
  StreamThinkingChunk t -> utf8Len t
  StreamToolDelta _ t   -> utf8Len t
  StreamToolEnd _ _ _   -> 0  -- args already counted via the deltas
  StreamToolStart _ _  -> 0
  StreamDone _ _       -> 0
  where
    utf8Len = BS.length . TE.encodeUtf8

-- | Record the arrival of one event: bumps the chunk count, adds its
-- payload bytes, and resets the idle window's reference point.
noteStreamEvent :: UTCTime -> StreamEvent -> StreamProgress -> StreamProgress
noteStreamEvent now ev p = p
  { spLastChunkAt = now
  , spChunks = spChunks p + 1
  , spBytes = spBytes p + streamEventBytes ev
  }

-- | Why the watchdog killed the stream. The two are distinguished because
-- they demand opposite remediations: a stall retries the same request; a
-- cap hit either raises the cap or shrinks the response.
data StreamKill = SkIdle | SkTotal
  deriving stock (Eq, Show)

-- | The pure watchdog decision: 'Just' when the stream should be killed
-- (and why), 'Nothing' to keep streaming. Total-cap is checked first, so
-- when both deadlines have passed between polls the bounded kill is the
-- one reported.
watchdogVerdict :: StreamTimeoutConfig -> UTCTime -> StreamProgress -> Maybe StreamKill
watchdogVerdict cfg now p
  | elapsed >= realToFrac (stcTotalSeconds cfg) = Just SkTotal
  | silence >= realToFrac (stcIdleSeconds cfg) = Just SkIdle
  | otherwise = Nothing
  where
    elapsed = now `diffUTCTime` spStartedAt p
    silence = now `diffUTCTime` spLastChunkAt p

-- | How often the watchdog thread re-checks the verdict: never more than
-- a quarter of the smaller window, never more than 250ms (the default
-- costs ~4 wakeups/s per stream), never less than 10ms. Sub-second
-- configs keep tests responsive.
watchdogPollMicros :: StreamTimeoutConfig -> Int
watchdogPollMicros cfg =
  max 10_000 (floor (min 0.25 (min (stcIdleSeconds cfg) (stcTotalSeconds cfg) / 4) * 1_000_000))

-- | Render the kill as the user-facing error body. The loop prefixes it
-- with @provider error: @ (as every provider failure is), so the message
-- must carry its own identity: provider label, model, and what was
-- received before the kill. Contains no secrets — the same display
-- fields the loop renders elsewhere.
renderStreamKill
  :: StreamTimeoutConfig -> StreamKill -> UTCTime -> StreamProgress
  -> Text -> Text -> Text
renderStreamKill cfg kill now p providerLabel modelText =
  let evidence = " (" <> T.pack (show (spChunks p)) <> " chunks, "
                   <> renderBytes (spBytes p) <> " over "
                   <> formatSeconds elapsed <> ")"
      who = providerLabel <> "/" <> modelText
      elapsed = realToFrac (now `diffUTCTime` spStartedAt p) :: Double
  in case kill of
    SkIdle ->
      "stream stalled: no data from " <> who
        <> " for " <> formatSeconds (stcIdleSeconds cfg)
        <> evidence
        <> " — the provider connection is open but silent; send the message again to retry"
    SkTotal ->
      "stream reached the " <> formatSeconds (stcTotalSeconds cfg)
        <> " total cap while still receiving from " <> who
        <> evidence
        <> " — raise [stream_timeout] total_seconds if the model legitimately needs longer"

-- | Render a duration in seconds the way it was configured: whole
-- numbers without a trailing @.0@, fractions verbatim.
formatSeconds :: Double -> Text
formatSeconds s
  | s == fromIntegral whole = T.pack (show whole) <> "s"
  | otherwise = T.pack (show s) <> "s"
  where
    whole = truncate s :: Int

-- | Render a byte count in B / KiB / MiB, one decimal above 1024.
renderBytes :: Int -> Text
renderBytes n
  | n < 1024 = T.pack (show n) <> " B"
  | n < 1048576 = T.pack (printf "%.1f" (fromIntegral n / 1024 :: Double)) <> " KiB"
  | otherwise = T.pack (printf "%.1f" (fromIntegral n / 1048576 :: Double)) <> " MiB"

-- | The watchdog thread body: poll the verdict until it fires. Raced
-- against the stream (and the abort poll) by the loop; the loser of the
-- race is cancelled, so this never outlives the stream it watches.
runStreamWatchdog :: StreamTimeoutConfig -> IORef StreamProgress -> IO StreamKill
runStreamWatchdog cfg progressRef = go
  where
    pollUs = watchdogPollMicros cfg
    go = do
      now <- getCurrentTime
      p <- readIORef progressRef
      case watchdogVerdict cfg now p of
        Just kill -> pure kill
        Nothing   -> threadDelay pollUs >> go
