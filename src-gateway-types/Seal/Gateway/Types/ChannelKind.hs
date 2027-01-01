{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}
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

channelKindToText :: ChannelKind -> Text
channelKindToText = \case
  Cli        -> "cli"
  Web        -> "web"
  Signal     -> "signal"
  Telegram   -> "telegram"
  Background -> "background"
  Agent      -> "agent"
  Other      -> "other"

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
