module Seal.Handles.Channel
  ( ChannelHandle (..)
  , Deferral (..)
  ) where

import Data.Text (Text)

import Seal.Core.MessageSource (MessageSource)

data Deferral = Deferred | AsyncQueued
  deriving stock (Eq, Show)

data ChannelHandle = ChannelHandle
  { chLabel       :: Text
  , chSend        :: Text -> IO ()
  , chSendError   :: Text -> IO ()
  , chSendChunk   :: Text -> IO ()
  -- ^ Emit one streaming chunk (for tool output / long replies). Channels
  -- that do not stream may batch and call 'chSend' once.
  , chSendWithId  :: Text -> IO (Maybe Text)
  , chEditMessage :: Maybe (Text -> Text -> IO Bool)
  , chDeleteMessage :: Maybe (Text -> IO Bool)
  , chPrompt      :: Text -> IO (Either Deferral Text)
  , chPromptSecret :: Text -> IO (Either Deferral Text)
  , chStreaming   :: Bool
  , chReadSecret  :: IO (Maybe Text)
  , chReceive     :: IO (Maybe MessageSource, Text)
  , chLastChatId  :: IO (Maybe Text)
  }