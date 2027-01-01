{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Logging.ChannelContext
  ( ChannelContext (..)
  , ctxFromSession
  ) where

import Data.Aeson (ToJSON (..), object, (.=))
import Data.Text (Text)
import GHC.Generics (Generic)

import Katip (LogItem (..), ToObject (..), PayloadSelection (..))

import Seal.Core.ChannelKind (ChannelKind (..), channelKindToText, channelKindFromText)
import Seal.Core.Types (sessionIdText)
import Seal.Session.Meta (SessionMeta (..))

data ChannelContext = ChannelContext
  { ccChannelKind         :: Maybe ChannelKind
  , ccConversationIdHash  :: Maybe Text
  , ccSessionId           :: Maybe Text
  }
  deriving stock (Eq, Show, Generic)

instance ToJSON ChannelContext where
  toJSON ctx = object
    [ "channelKind"        .= fmap channelKindToText (ccChannelKind ctx)
    , "conversationIdHash" .= ccConversationIdHash ctx
    , "sessionId"          .= ccSessionId ctx
    ]

instance ToObject ChannelContext

instance LogItem ChannelContext where
  payloadKeys _ _ = AllKeys

ctxFromSession :: SessionMeta -> ChannelContext
ctxFromSession meta =
  ChannelContext
    { ccChannelKind        = channelKindFromText (smChannel meta)
    , ccConversationIdHash = Nothing
    , ccSessionId          = Just (sessionIdText (smId meta))
    }

