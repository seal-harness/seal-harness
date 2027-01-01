{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Chat.Types
  (
    InboundMessage (..)
  , ReceivedAttachment (..)
  , ChatMessageId (..)
  , ConversationKey (..)
  , ReceivedMessage (..)
  , convKeyFromSource
  , SessionMap
  , newSessionMap
  , sessionLookup
  , sessionInsert
  , GatewayConfig (..)
  , defaultGatewayConfig
  , mkGatewayConfig
  , PendingAskKind (..)
  , pendingAskKindFromText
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

data InboundMessage = InboundMessage
  { imSource :: MessageSource
  , imBody   :: Text
  , imCallbackData :: Maybe Text
  , imAttachments :: [ReceivedAttachment]
  , imReplyTo :: Text
    -- ^ The platform's reply target for THIS message (a Signal peer number or
    -- @group:\<id\>@). Carried per message rather than read back from the
    -- channel's last-sender field: an attachment fetch can take seconds, and
    -- a sender admitted meanwhile must not receive this message's refusal.
  } deriving stock (Eq, Show)

data ReceivedAttachment = ReceivedAttachment
  { raId          :: !Text
  , raFileName    :: !(Maybe Text)
  , raContentType :: !(Maybe Text)
  , raSize        :: !(Maybe Int)
  , raCaption     :: !(Maybe Text)
  } deriving stock (Eq, Show)

data ReceivedMessage = ReceivedMessage
  { rmConversationId :: ConversationId
  , rmSender         :: Maybe Text
  , rmReplyTo        :: Text
  , rmBody           :: Text
  , rmCallbackData   :: Maybe Text
  , rmCallbackId     :: Maybe Text
  , rmCallbackMessageId :: Maybe Text
  , rmAttachments :: [ReceivedAttachment]
  } deriving stock (Eq, Show)

newtype ChatMessageId = ChatMessageId Text
  deriving stock (Eq, Show)

data ConversationKey = ConversationKey
  { ckChannel :: Text
  , ckConv    :: Text
  } deriving stock (Eq, Ord, Show)

convKeyFromSource :: MessageSource -> ConversationKey
convKeyFromSource ms = ConversationKey
  { ckChannel = channelKindToText (msChannelKind ms)
  , ckConv = conversationIdText (msConversationId ms)
  }

newtype SessionMap = SessionMap (TVar (Map ConversationKey SessionId))

newSessionMap :: IO SessionMap
newSessionMap = SessionMap <$> newTVarIO Map.empty

sessionLookup :: SessionMap -> ConversationKey -> IO (Maybe SessionId)
sessionLookup (SessionMap tv) key =
  Map.lookup key <$> readTVarIO tv

sessionInsert :: SessionMap -> ConversationKey -> SessionId -> IO ()
sessionInsert (SessionMap tv) key sid =
  atomically (modifyTVar' tv (Map.insert key sid))

data GatewayConfig = GatewayConfig
  { gcHost     :: Text
  , gcHttpPort :: Int
  , gcWsPort   :: Int
  , gcApiBase  :: Text
  , gcWsUrl    :: Text
  , gcWsSecure :: Bool
  , gcTlsCert  :: Maybe Text
  } deriving stock (Eq, Show)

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

data PendingAskKind
  = PakAskHuman
  | PakGate
  deriving stock (Eq, Show)

pendingAskKindFromText :: Text -> PendingAskKind
pendingAskKindFromText t = if t == "gate" then PakGate else PakAskHuman

data StreamingState = StreamingState
  { ssMsgId       :: IORef (Maybe ChatMessageId)
  , ssAccumulated :: IORef Text
  , ssLastEdit    :: IORef (Maybe UTCTime)
  , ssLastLen     :: IORef Int
  , ssLastEntry   :: IORef Text
  , ssSplices     :: IORef [(Int, Text)]
  , ssFinalized   :: IORef Bool
  , ssLastBubbleEdit :: IORef (Maybe UTCTime)
  }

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

resetStreamingState :: StreamingState -> IO ()
resetStreamingState ss = do
  writeIORef (ssMsgId ss) Nothing
  writeIORef (ssAccumulated ss) ""
  writeIORef (ssLastEdit ss) Nothing
  writeIORef (ssLastLen ss) 0
  writeIORef (ssLastEntry ss) ""
  writeIORef (ssSplices ss) []
  writeIORef (ssLastBubbleEdit ss) Nothing
