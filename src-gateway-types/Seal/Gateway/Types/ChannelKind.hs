{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}
-- | The channel enumeration: the closed set of channels the runtime knows
-- about, plus an 'Other' escape hatch for future channels. The lowercase
-- tag from 'channelKindToText' is the value the transcript's @_te_metadata@
-- @channel@ field carries.
--
-- 'Agent' is the one kind that is not an inbound transport: a message one
-- session sends another with @SESSION_SEND@ is not a person's, and recording
-- it under the receiving surface's own channel would say it was. It is
-- provenance only — channel *configuration* admits just @signal@ and
-- @telegram@ ('Seal.Channels.Config.restrictChannelKind'), so no agent can be
-- configured as an inbound chat channel.
--
-- Canonical home for the gateway API contract; 'Seal.Core.ChannelKind' in
-- the server re-exports from here.
module Seal.Gateway.Types.ChannelKind
  ( ChannelKind (..)
  , channelKindToText
  , channelKindFromText
  ) where

import Data.Aeson (FromJSON, ToJSON)
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)

data ChannelKind
  = Cli | Web | Signal | Telegram | Background | Agent | Other
  deriving stock (Eq, Ord, Show, Enum, Bounded, Generic)
  deriving anyclass (ToJSON, FromJSON)

-- | The lowercase tag for the transcript's metadata field.
channelKindToText :: ChannelKind -> Text
channelKindToText = \case
  Cli        -> "cli"
  Web        -> "web"
  Signal     -> "signal"
  Telegram   -> "telegram"
  Background -> "background"
  Agent      -> "agent"
  Other      -> "other"

-- | Inverse of 'channelKindToText', case-insensitive. 'Nothing' for unknown
-- tags (the caller decides whether to fall back to 'Other' or reject).
channelKindFromText :: Text -> Maybe ChannelKind
channelKindFromText t = case T.toCaseFold t of
  "cli"        -> Just Cli
  "web"        -> Just Web
  "signal"     -> Just Signal
  "telegram"   -> Just Telegram
  "background" -> Just Background
  "agent"      -> Just Agent
  "other"      -> Just Other
  _            -> Nothing
