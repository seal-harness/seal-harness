{-# LANGUAGE OverloadedStrings #-}
-- | Shared types for the chat-channel package. These types depend only on
-- 'seal-gateway-types' — no access to server internals. The 'ChatChannel'
-- type class lives in 'Seal.Channels.Chat.Class' (added in WU-3); this
-- module carries the leaf types both the class and the loop need.
module Seal.Channels.Chat.Types
  ( -- * Inbound messages
    InboundMessage (..)
  , ReceivedAttachment (..)
  , ChatMessageId (..)
    -- * Session tracking
  , ConversationKey (..)
  , ReceivedMessage (..)
  , convKeyFromSource
  , SessionMap
  , newSessionMap
  , sessionLookup
  , sessionInsert
    -- * Gateway config
  , GatewayConfig (..)
  , defaultGatewayConfig
  , mkGatewayConfig
    -- * Pending asks
  , PendingAskKind (..)
  , pendingAskKindFromText
    -- * Streaming
  , StreamingState (..)
  , newStreamingState
  , resetStreamingState
  ) where

import Control.Concurrent.STM
  (TVar, atomically, newTVarIO, readTVarIO, modifyTVar')
import Data.IORef (IORef, newIORef, writeIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime)
import Seal.Gateway.Types.Core (SessionId)
import Seal.Gateway.Types.ChannelKind (channelKindToText)
import Seal.Gateway.Types.MessageSource
  ( ConversationId
  , MessageSource
  , msChannelKind
  , msConversationId
  , conversationIdText
  )

-- | One inbound message from the platform (Signal, Telegram).
data InboundMessage = InboundMessage
  { imSource :: MessageSource
  , imBody   :: Text
  , imCallbackData :: Maybe Text
    -- ^ @Just data@ when this message is a @callback_query@ (button tap);
    -- @Nothing@ for a regular text message. The loop uses this to route
    -- callback taps to the ASK_HUMAN answer-delivery path.
  , imAttachments :: [ReceivedAttachment]
    -- ^ Files the sender attached, in the order they arrived. Empty for a
    -- plain text message. The transport does NOT download them; the loop
    -- fetches each one only after the sender has been admitted and the
    -- conversation's session is resolved (see
    -- 'Seal.Channels.Chat.Class.ccFetchAttachment').
  , imReplyTo :: Text
    -- ^ The platform's reply target for THIS message (a Signal peer number or
    -- @group:\<id\>@). Carried per message rather than read back from the
    -- channel's last-sender field: an attachment fetch can take seconds, and
    -- a sender admitted meanwhile must not receive this message's refusal.
  } deriving stock (Eq, Show)

-- | One file a sender attached to a message.
--
-- Deliberately metadata only. Nothing here can open a file: 'raId' is an
-- opaque id @signal-cli@ can resolve, not a path, and the bytes are fetched
-- through the transport once the sender has been admitted.
data ReceivedAttachment = ReceivedAttachment
  { raId          :: !Text
    -- ^ @signal-cli@'s attachment id.
  , raFileName    :: !(Maybe Text)
    -- ^ The sender's file name. Display data only — the stored file is named
    -- from its content hash by the gateway.
  , raContentType :: !(Maybe Text)
    -- ^ The type the sender declared. Never decides whether the file is an
    -- image: that is decided by sniffing the bytes.
  , raSize        :: !(Maybe Int)
    -- ^ The size the sender declared. A hint for an early refusal; the
    -- decoded bytes are measured again, and the gateway enforces the limit.
  , raCaption     :: !(Maybe Text)
    -- ^ A caption carried on the attachment itself. Signal writes a photo's
    -- caption into the message body, but an attachment's own caption also
    -- occurs, so both are read.
  } deriving stock (Eq, Show)

-- | A raw received message from the transport: the conversation id, the
-- sender's user id (if available), and the message body. The transport
-- derives these from authenticated transport metadata (e.g. Telegram's
-- @chat.id@ + @from.id@, Signal's peer phone number + UUID). The body is
-- the message text. Pure data; the adapter's reader loop constructs a
-- 'MessageSource' from these fields.
data ReceivedMessage = ReceivedMessage
  { rmConversationId :: ConversationId
  , rmSender         :: Maybe Text
  , rmReplyTo        :: Text
    -- ^ The platform-specific reply target (Telegram chat id, Signal
    -- phone number). Used by the adapter to address sends/edits.
  , rmBody           :: Text
  , rmCallbackData   :: Maybe Text
    -- ^ @Just data@ when the message is a @callback_query@ (button tap);
    -- @Nothing@ for a regular text message. The data is the
    -- @callback_data@ string the keyboard was built with.
  , rmCallbackId     :: Maybe Text
    -- ^ @Just id@ for callback_query (for answerCallbackQuery); @Nothing@
    -- for regular messages.
  , rmCallbackMessageId :: Maybe Text
    -- ^ @Just msgId@ for callback_query (the message holding the
    -- keyboard, so the adapter can remove it after a tap); @Nothing@
    -- for regular messages.
  , rmAttachments :: [ReceivedAttachment]
    -- ^ Attached files, metadata only. See 'ReceivedAttachment'.
  } deriving stock (Eq, Show)

-- | A platform message identifier (opaque: a Telegram @message_id@ or a
-- Signal timestamp). Used for editing streaming bubbles.
newtype ChatMessageId = ChatMessageId Text
  deriving stock (Eq, Show)

-- | The per-conversation routing key: (channel-kind-text, conversation-id-text).
-- Derived from the 'MessageSource' (both fields are server-derived, never
-- user-supplied, so a sender cannot forge a key).
data ConversationKey = ConversationKey
  { ckChannel :: Text
  , ckConv    :: Text
  } deriving stock (Eq, Ord, Show)

-- | Derive the conversation key from a 'MessageSource'.
convKeyFromSource :: MessageSource -> ConversationKey
convKeyFromSource ms = ConversationKey
  { ckChannel = channelKindToText (msChannelKind ms)
  , ckConv = conversationIdText (msConversationId ms)
  }

-- | A client-side session map: conversation key → session id. Replaces the
-- server-side 'CursorStore'. Thread-safe via 'TVar'.
newtype SessionMap = SessionMap (TVar (Map ConversationKey SessionId))

-- | Create a new empty session map.
newSessionMap :: IO SessionMap
newSessionMap = SessionMap <$> newTVarIO Map.empty

-- | Look up the session id for a conversation key.
sessionLookup :: SessionMap -> ConversationKey -> IO (Maybe SessionId)
sessionLookup (SessionMap tv) key =
  Map.lookup key <$> readTVarIO tv

-- | Insert (or replace) a conversation's session id.
sessionInsert :: SessionMap -> ConversationKey -> SessionId -> IO ()
sessionInsert (SessionMap tv) key sid =
  atomically (modifyTVar' tv (Map.insert key sid))

-- | The gateway connection config: where the HTTP API and WS server live.
data GatewayConfig = GatewayConfig
  { gcHost     :: Text    -- ^ e.g. @"localhost"@
  , gcHttpPort :: Int     -- ^ e.g. 8080
  , gcWsPort   :: Int     -- ^ e.g. 8081
  , gcApiBase  :: Text    -- ^ e.g. @"http://localhost:8080/api"@
  , gcWsUrl    :: Text    -- ^ e.g. @"ws://localhost:8081"@
  , gcWsSecure :: Bool    -- ^ Connect to the WS server over TLS (@wss@)
  , gcTlsCert  :: Maybe Text
    -- ^ PEM certificate to trust for the gateway connection. Used only when
    -- 'gcWsSecure' is set; the gateway's generated certificate is self-signed.
  } deriving stock (Eq, Show)

-- | Default config for localhost with typical ports.
defaultGatewayConfig :: GatewayConfig
defaultGatewayConfig = GatewayConfig
  { gcHost = "localhost"
  , gcHttpPort = 8080
  , gcWsPort = 8081
  , gcApiBase = "http://localhost:8080/api"
  , gcWsUrl = "ws://localhost:8081"
  , gcWsSecure = False
  , gcTlsCert = Nothing
  }

-- | Build the client config for a gateway listening on @port@ at @host@.
-- @secure@ selects @https@ and @wss@; the gateway serves both HTTP and WS on
-- the same port. @cert@ is the PEM certificate to trust for that connection.
mkGatewayConfig :: Text -> Int -> Bool -> Maybe Text -> GatewayConfig
mkGatewayConfig host port secure cert = GatewayConfig
  { gcHost = host
  , gcHttpPort = port
  , gcWsPort = port
  , gcApiBase = scheme <> "://" <> host <> ":" <> portText <> "/api"
  , gcWsUrl = wsScheme <> "://" <> host <> ":" <> portText
  , gcWsSecure = secure
  , gcTlsCert = cert
  }
  where
    scheme = if secure then "https" else "http"
    wsScheme = if secure then "wss" else "ws"
    portText = T.pack (show port)

-- | The kind of a pending ask, decoded from the gateway's ask payload
-- (@kind: "gate" | "ask_human"@). This package depends only on
-- 'seal-gateway-types' (it cannot import the gateway's own 'AskKind'), so
-- the wire contract is mirrored here; unknown or absent values default to
-- 'PakAskHuman' (the wire change is additive, so an old server without
-- the field is indistinguishable from an ASK_HUMAN ask).
data PendingAskKind
  = PakAskHuman
  | PakGate
  deriving stock (Eq, Show)

-- | Decode the wire text. Anything other than @"gate"@ — including the
-- absent field an old server effectively sends — is 'PakAskHuman'.
pendingAskKindFromText :: Text -> PendingAskKind
pendingAskKindFromText t = if t == "gate" then PakGate else PakAskHuman

-- | Mutable streaming state for one conversation's streaming bubble. Lives
-- in 'IORef's so the WS event handler can call create/edit without passing
-- state around.
data StreamingState = StreamingState
  { ssMsgId       :: IORef (Maybe ChatMessageId)
  , ssAccumulated :: IORef Text
  , ssLastEdit    :: IORef (Maybe UTCTime)
  , ssLastLen     :: IORef Int
    -- ^ Codepoints in the accumulated text at the last platform edit.
    -- The edit gate measures NEW text since the last edit, not the total.
  , ssLastEntry   :: IORef Text
    -- ^ The text of the most recently recorded response entry. The gateway's
    -- streaming accumulator is turn-scoped, so a later response's text can
    -- already INCLUDE an earlier one; this is what lets the loop tell "the
    -- same text arriving again" from "a genuinely new segment".
  , ssSplices     :: IORef [(Int, Text)]
    -- ^ Tool-progress lines for the single-edited-bubble style, each paired
    -- with the length of the turn's cumulative streamed text when it fired.
    -- The offset lets the renderer splice the line into the text where it
    -- actually happened instead of appending every tool line at the end.
    -- Unused by the default ('PsSeparateMessages') style.
  , ssFinalized   :: IORef Bool
    -- ^ 'True' once the turn's final entry has been delivered (the
    -- bubble was finalized). Late entry-updates — which can arrive after
    -- the recorded entry, because the server's streaming path and the
    -- post-turn broadcast are unsynchronized — are ignored while set.
    -- Cleared when a new turn starts (harness-status: thinking).
  , ssLastBubbleEdit :: IORef (Maybe UTCTime)
    -- ^ When the last successful single-bubble EDIT landed. Both edit sources
    -- (streaming frames and tool calls) share this ONE field, so a turn cannot
    -- exceed one edit per interval by alternating between them. A create does
    -- not set it (a create is not an edit) and a failed edit does not set it,
    -- so the next event retries instead of waiting out another interval.
    -- Unused by the default ('PsSeparateMessages') style.
  }

-- | Create fresh streaming state for one conversation.
newStreamingState :: IO StreamingState
newStreamingState = do
  msgId <- newIORef Nothing
  accum <- newIORef ""
  lastEdit <- newIORef Nothing
  lastLen <- newIORef 0
  lastEntry <- newIORef ""
  splices <- newIORef []
  finalized <- newIORef False
  lastBubbleEdit <- newIORef Nothing
  pure StreamingState
    { ssMsgId = msgId
    , ssAccumulated = accum
    , ssLastEdit = lastEdit
    , ssLastLen = lastLen
    , ssLastEntry = lastEntry
    , ssSplices = splices
    , ssFinalized = finalized
    , ssLastBubbleEdit = lastBubbleEdit
    }

-- | Reset the streaming state for a new segment/turn: the bubble id is
-- cleared (the next entry-update creates a new bubble), the accumulated
-- text is dropped, and the rate-limit clock is reset. Does NOT clear
-- 'ssFinalized' — the finalize paths set it /after/ resetting, so a
-- blanket clear here would race. Callers that start a new turn (the
-- @thinking@ harness-status) clear it explicitly.
resetStreamingState :: StreamingState -> IO ()
resetStreamingState ss = do
  writeIORef (ssMsgId ss) Nothing
  writeIORef (ssAccumulated ss) ""
  writeIORef (ssLastEdit ss) Nothing
  writeIORef (ssLastLen ss) 0
  writeIORef (ssLastEntry ss) ""
  writeIORef (ssSplices ss) []
  writeIORef (ssLastBubbleEdit ss) Nothing
