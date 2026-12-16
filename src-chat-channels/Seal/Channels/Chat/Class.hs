{-# LANGUAGE OverloadedStrings #-}
-- | The 'ChatChannel' type class — the seam a chat channel implements to
-- be wired into the generic loop ('Seal.Channels.Chat.Loop'). Each method
-- is an 'IO' action so the type is uniform between real and mock variants.
--
-- The class is minimal: receive from the platform, send to the platform,
-- send with a returned message id (for editing), edit a message, and a
-- label. The generic loop handles all routing, session tracking, WS
-- streaming, and ASK_HUMAN through the gateway API.
--
-- Optional methods ('ccSendWithOptions', 'ccAnswerCallback',
-- 'ccEditReplyMarkup', 'ccLastChatId') have default no-op / 'Nothing'
-- implementations so channels that don't support inline keyboards (Signal,
-- mock) fall back to the text-based question rendering.
module Seal.Channels.Chat.Class
  ( ChatChannel (..)
  , ChunkUnit (..)
  , QuestionOption (..)
  , ProgressStyle (..)
  ) where

import Data.ByteString (ByteString)
import Data.Text (Text)

import Seal.Channels.Chat.Types (InboundMessage, ChatMessageId, ReceivedAttachment)

-- | How the loop renders a turn's progress on the platform.
--
-- 'PsSeparateMessages' (the default) is the long-standing behaviour: each
-- text segment and each tool call becomes its own message. 'PsSingleBubble'
-- creates one message per turn and edits it in place, so a turn produces a
-- single notification instead of one per tool call.
--
-- Deliberately opt-in per channel: it depends on the platform's edit support
-- being reliable in practice. Signal and Telegram both opt in; every other
-- channel keeps the default.
data ProgressStyle
  = PsSeparateMessages
  | PsSingleBubble
  deriving stock (Eq, Show)

-- | The unit a platform expresses its maximum message length in.
--
-- This is not cosmetic. Signal's limit is a byte budget (it inlines the first
-- ~2048 /utf-8 bytes/ and moves the rest to an attachment), while Telegram's
-- 4096 is measured in /utf-16 code units/. Counting code points — 'T.length' —
-- is correct for neither: an emoji is 4 bytes and 2 UTF-16 units but a single
-- code point. Chunking a multi-byte message by code-point count silently
-- overruns the platform's real limit and the tail gets truncated or demoted to
-- an attachment.
--
-- Lives here rather than in "Seal.Channels.Chat.Bubble" so the 'ChatChannel'
-- class can name it without an import cycle ('Bubble' already imports this
-- module).
data ChunkUnit
  = ChunkUtf8Bytes
  | ChunkUtf16Units
  deriving stock (Eq, Show)

-- | One discrete choice offered alongside an ASK_HUMAN question. Mirrors
-- 'Seal.Handles.AskReply.QuestionOption' but lives in the chat-channel
-- package (no dependency on server internals). The label is the value
-- returned when the human picks this choice; the description is a one-line
-- explanation shown alongside the button.
data QuestionOption = QuestionOption
  { qoLabel       :: !Text
  , qoDescription :: !Text
  } deriving stock (Eq, Show)

-- | The seam a chat channel implements. Each method is an 'IO' action.
class ChatChannel c where
  -- | Receive one inbound message from the platform. Returns 'Nothing' on
  -- EOF (the platform connection closed + inbox drained).
  ccReceive :: c -> IO (Maybe InboundMessage)

  -- | Send a message to the platform (plain text, no returned id).
  ccSend :: c -> Text -> IO ()

  -- | Send a message and return its platform id (for later editing via
  -- 'ccEditMessage'). 'Nothing' if the send failed or the platform doesn't
  -- support message ids.
  ccSendWithId :: c -> Text -> IO (Maybe ChatMessageId)

  -- | Edit a previously sent message: message id, new content. Returns
  -- 'True' on success, 'False' on failure (or unsupported).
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

  -- | The channel's label (e.g. @"signal"@, @"telegram"@).
  ccLabel :: c -> Text

  -- | Whether the channel supports progressive message editing (streaming
  -- text bubbles). Only consulted by the @PsSeparateMessages@ style - a
  -- @PsSingleBubble@ channel always edits, so this is inert for Signal and
  -- Telegram. Default: 'True' (most channels support editing).
  ccSupportsStreaming :: c -> Bool
  ccSupportsStreaming _ = True

  -- | How to render a turn's progress. Default 'PsSeparateMessages' — the
  -- long-standing one-message-per-segment/tool behaviour — so a channel is
  -- unaffected unless it explicitly opts in.
  ccProgressStyle :: c -> ProgressStyle
  ccProgressStyle _ = PsSeparateMessages

  -- | The platform's maximum message length in codepoints, when it has one.
  -- Used by 'PsSingleBubble' to stop live-editing a bubble that has outgrown
  -- a single message and fall back to chunked sends. 'Nothing' (the default)
  -- means no known limit. The loop is polymorphic in the channel, so the
  -- limit has to be reachable through the class rather than from a
  -- channel-specific record field.
  ccChunkLimit :: c -> Maybe Int
  ccChunkLimit _ = Nothing

  -- | The unit 'ccChunkLimit' is expressed in. Only consulted by the chunked
  -- send path ('Seal.Channels.Chat.Bubble.chunkMessage').
  --
  -- Defaults to 'ChunkUtf8Bytes', the stricter of the two: a byte budget
  -- never overruns a platform that actually counts UTF-16 units only for
  -- characters outside the BMP, whereas counting code points overruns both.
  -- A channel whose documented limit is in code units should say so, because
  -- a byte budget then splits earlier than it needs to.
  ccChunkUnit :: c -> ChunkUnit
  ccChunkUnit _ = ChunkUtf8Bytes

  -- | Minimum milliseconds between live edits of a turn's single progress
  -- bubble. Both edit sources (streaming frames and tool calls) share one
  -- bucket, so a turn cannot exceed one edit per interval.
  --
  -- Defaults to 'spcEditIntervalMs' of the streaming config (1500 ms), i.e.
  -- the same cadence the separate-messages style already uses - so this is
  -- not a second, drift-prone constant. It exists because that style's
  -- 'shouldEdit' is an @||@: its 80-codepoint branch forces an edit on every
  -- frame once the accumulator passes the threshold, which is unbounded. The
  -- single-bubble path needs an interval-only gate.
  --
  -- Only consulted by 'PsSingleBubble'. The @idle@ closing edit is never
  -- gated, so a turn always ends on its final content.
  ccEditIntervalMs :: c -> Int
  ccEditIntervalMs _ = 1500

  -- | Send a question with multiple-choice options as an inline keyboard
  -- (one button per option). The @askIdPrefix@ is the 8-hex prefix of the
  -- ask id — the channel embeds it in the callback_data
  -- (@\"<prefix>:<index>\"@) so the loop can tie a button tap back to the
  -- specific pending question. The body carries the full question + option
  -- descriptions; the buttons carry just the short labels. Returns the
  -- platform message id of the sent message (for later keyboard removal
  -- via 'ccEditReplyMarkup'). 'Nothing' if the channel doesn't support
  -- inline keyboards — the loop falls back to 'ccSend' with a numbered
  -- list. Default: 'Nothing' (unsupported).
  ccSendWithOptions
    :: c -> Text -> [QuestionOption] -> Text -> IO (Maybe ChatMessageId)
  ccSendWithOptions _ _ _ _ = pure Nothing

  -- | Acknowledge a callback query (dismiss the button's loading spinner).
  -- Best-effort: never throws. Default: no-op (unsupported).
  ccAnswerCallback :: c -> Text -> IO ()
  ccAnswerCallback _ _ = pure ()

  -- | Remove the inline keyboard from a previously sent message (disable
  -- buttons after a tap so they can't be re-clicked). Best-effort: never
  -- throws. Default: no-op (unsupported).
  ccEditReplyMarkup :: c -> ChatMessageId -> IO ()
  ccEditReplyMarkup _ _ = pure ()

  -- | The last chat id (the platform-specific reply target). 'Nothing' if
  -- no message has been received yet. Used by the loop to determine whether
  -- inline keyboard sends are possible. Default: 'Nothing'.
  ccLastChatId :: c -> IO (Maybe Text)
  ccLastChatId _ = pure Nothing

  -- | The platform's name as it appears in a sentence to a person:
  -- @"Signal"@, @"Telegram"@. Used where the channel itself authors a line
  -- about a message it could not deliver, so the person is told about their
  -- own medium rather than another one.
  --
  -- Default: the channel label, which is already the platform's lowercase
  -- name and is what a channel with no override should say.
  ccPlatformName :: c -> Text
  ccPlatformName = ccLabel

  -- | Send a message to an explicit target rather than to the channel's last
  -- sender.
  --
  -- Every line a channel itself authors about an inbound message (a refusal,
  -- a "not attached" note) goes through here. The alternative — 'ccSend',
  -- which reads the last-sender field — is wrong as soon as the channel does
  -- any work between admitting a message and answering it: a second sender
  -- admitted meanwhile would receive the first message's reply. Fetching an
  -- attachment takes long enough for that to be reachable.
  --
  -- The target is the value the transport put on the inbound message
  -- ('Seal.Channels.Chat.Types.imReplyTo'); it is never derived from message
  -- text. Default: ignore the target and use 'ccSend', for channels whose
  -- sends are inherently addressed.
  ccSendTo :: c -> Text -> Text -> IO ()
  ccSendTo c _ = ccSend c

  -- | Fetch the bytes of one attachment the sender included.
  --
  -- Called only from the loop, after the sender has been admitted and the
  -- conversation's session resolved. The default refuses, so a channel that
  -- does not implement attachment downloads carries on as it always has.
  --
  -- The target is the message's own reply target ('imReplyTo'), not the
  -- channel's last-sender field: a fetch can take seconds.
  ccFetchAttachment
    :: c -> Text -> ReceivedAttachment -> IO (Either Text ByteString)
  ccFetchAttachment _ _ _ = pure (Left "attachments are not supported on this channel")
