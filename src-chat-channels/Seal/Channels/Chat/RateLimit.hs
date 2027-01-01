{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Chat.RateLimit
  ( StreamProgressConfig (..)
  , defaultStreamProgressConfig
  , shouldEdit
  , addCursor
  , stripCursor
  ) where

import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime, diffUTCTime)

data StreamProgressConfig = StreamProgressConfig
  { spcEnabled         :: Bool
  , spcEditIntervalMs  :: Int
  , spcBufferThreshold :: Int
  , spcCursor          :: Text
  } deriving stock (Eq, Show)

defaultStreamProgressConfig :: StreamProgressConfig
defaultStreamProgressConfig = StreamProgressConfig
  { spcEnabled = True
  , spcEditIntervalMs = 1500
  , spcBufferThreshold = 80
  , spcCursor = "\x2589"
  }

shouldEdit :: StreamProgressConfig -> UTCTime -> Maybe UTCTime -> Int -> Bool
shouldEdit cfg now mLastEdit accumLen =
  accumLen >= spcBufferThreshold cfg || timeElapsed
  where
    timeElapsed = case mLastEdit of
      Nothing -> True
      Just lastEdit ->
        diffUTCTime now lastEdit * 1000
          >= fromIntegral (spcEditIntervalMs cfg)

addCursor :: StreamProgressConfig -> Text -> Text
addCursor cfg text =
  if T.null (spcCursor cfg) then text else text <> spcCursor cfg

stripCursor :: StreamProgressConfig -> Text -> Text
stripCursor cfg text =
  if T.null (spcCursor cfg)
    then text
    else fromMaybe text (T.stripSuffix (spcCursor cfg) text)