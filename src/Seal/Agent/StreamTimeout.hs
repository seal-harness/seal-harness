{-# LANGUAGE OverloadedStrings #-}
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

data StreamTimeoutConfig = StreamTimeoutConfig
  { stcIdleSeconds :: Double
  , stcTotalSeconds :: Double
  } deriving stock (Eq, Show)

defaultStreamTimeoutConfig :: StreamTimeoutConfig
defaultStreamTimeoutConfig = StreamTimeoutConfig
  { stcIdleSeconds = 300
  , stcTotalSeconds = 1800
  }

data StreamProgress = StreamProgress
  { spStartedAt :: UTCTime
  , spLastChunkAt :: UTCTime
  , spChunks :: !Int
  , spBytes :: !Int
  } deriving stock (Eq, Show)

initialStreamProgress :: UTCTime -> StreamProgress
initialStreamProgress now = StreamProgress
  { spStartedAt = now
  , spLastChunkAt = now
  , spChunks = 0
  , spBytes = 0
  }

streamEventBytes :: StreamEvent -> Int
streamEventBytes ev = case ev of
  StreamTextChunk t      -> utf8Len t
  StreamThinkingChunk t -> utf8Len t
  StreamToolDelta _ t   -> utf8Len t
  StreamToolEnd{}       -> 0
  StreamToolStart _ _  -> 0
  StreamDone _ _       -> 0
  where
    utf8Len = BS.length . TE.encodeUtf8

noteStreamEvent :: UTCTime -> StreamEvent -> StreamProgress -> StreamProgress
noteStreamEvent now ev p = p
  { spLastChunkAt = now
  , spChunks = spChunks p + 1
  , spBytes = spBytes p + streamEventBytes ev
  }

data StreamKill = SkIdle | SkTotal
  deriving stock (Eq, Show)

watchdogVerdict :: StreamTimeoutConfig -> UTCTime -> StreamProgress -> Maybe StreamKill
watchdogVerdict cfg now p
  | elapsed >= realToFrac (stcTotalSeconds cfg) = Just SkTotal
  | silence >= realToFrac (stcIdleSeconds cfg) = Just SkIdle
  | otherwise = Nothing
  where
    elapsed = now `diffUTCTime` spStartedAt p
    silence = now `diffUTCTime` spLastChunkAt p

watchdogPollMicros :: StreamTimeoutConfig -> Int
watchdogPollMicros cfg =
  max 10_000 (floor (min 0.25 (min (stcIdleSeconds cfg) (stcTotalSeconds cfg) / 4) * 1_000_000))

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

formatSeconds :: Double -> Text
formatSeconds s
  | s == fromIntegral whole = T.pack (show whole) <> "s"
  | otherwise = T.pack (show s) <> "s"
  where
    whole = truncate s :: Int

renderBytes :: Int -> Text
renderBytes n
  | n < 1024 = T.pack (show n) <> " B"
  | n < 1048576 = T.pack (printf "%.1f" (fromIntegral n / 1024 :: Double)) <> " KiB"
  | otherwise = T.pack (printf "%.1f" (fromIntegral n / 1048576 :: Double)) <> " MiB"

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
