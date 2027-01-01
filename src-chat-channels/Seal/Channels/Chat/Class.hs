{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Chat.Class
  ( ChatChannel (..)
  , ChunkUnit (..)
  , QuestionOption (..)
  , ProgressStyle (..)
  ) where

import Data.ByteString (ByteString)
import Data.Text (Text)

import Seal.Channels.Chat.Types (InboundMessage, ChatMessageId, ReceivedAttachment)

data ProgressStyle
  = PsSeparateMessages
  | PsSingleBubble
  deriving stock (Eq, Show)

data ChunkUnit
  = ChunkUtf8Bytes
  | ChunkUtf16Units
  deriving stock (Eq, Show)

data QuestionOption = QuestionOption
  { qoLabel       :: !Text
  , qoDescription :: !Text
  } deriving stock (Eq, Show)

class ChatChannel c where
  ccReceive :: c -> IO (Maybe InboundMessage)

  ccSend :: c -> Text -> IO ()

  ccSendWithId :: c -> Text -> IO (Maybe ChatMessageId)

  ccEditMessage :: c -> ChatMessageId -> Text -> IO Bool

  -- | Send a message that must NOT raise a platform notification, returning
  -- its id so it can be edited later. Used for a turn's progress bubble: the
  -- progress should be visible without pinging the human.
  --
  -- 'Nothing' means the platform cannot send silently, or the send failed; the
  -- loop then falls back to 'ccSendWithId' (which notifies) so progress is
  -- never lost. Default: 'ccSendWithId' — i.e. a channel that cannot send
  -- silently keeps today's behaviour exactly.
  --
  -- Deliberately NOT used for @ASK_HUMAN@ (or any message that must reach the
  -- human): those always use the notifying path.
  ccSendWithIdSilently :: c -> Text -> IO (Maybe ChatMessageId)
  ccSendWithIdSilently c t = ccSendWithId c t

  ccLabel :: c -> Text

  ccSupportsStreaming :: c -> Bool
  ccSupportsStreaming _ = True

  ccProgressStyle :: c -> ProgressStyle
  ccProgressStyle _ = PsSeparateMessages

  ccChunkLimit :: c -> Maybe Int
  ccChunkLimit _ = Nothing

  ccChunkUnit :: c -> ChunkUnit
  ccChunkUnit _ = ChunkUtf8Bytes

  ccEditIntervalMs :: c -> Int
  ccEditIntervalMs _ = 1500

  ccSendWithOptions
    :: c -> Text -> [QuestionOption] -> Text -> IO (Maybe ChatMessageId)
  ccSendWithOptions _ _ _ _ = pure Nothing

  ccAnswerCallback :: c -> Text -> IO ()
  ccAnswerCallback _ _ = pure ()

  ccEditReplyMarkup :: c -> ChatMessageId -> IO ()
  ccEditReplyMarkup _ _ = pure ()

  ccLastChatId :: c -> IO (Maybe Text)
  ccLastChatId _ = pure Nothing

  ccPlatformName :: c -> Text
  ccPlatformName = ccLabel

  ccSendTo :: c -> Text -> Text -> IO ()
  ccSendTo c _ = ccSend c

  ccFetchAttachment
    :: c -> Text -> ReceivedAttachment -> IO (Either Text ByteString)
  ccFetchAttachment _ _ _ = pure (Left "attachments are not supported on this channel")
