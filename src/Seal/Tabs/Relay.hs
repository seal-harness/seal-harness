{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Tabs.Relay
  ( RelayEvent (..)
  , relayEvent
  ) where

import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)

import Seal.Tabs.Types (RelayMode (..))

data RelayEvent
  = StreamStart Text
  | ChunkOf Text
  | StreamEnd
  deriving stock (Eq, Show, Generic)

relayEvent :: RelayMode -> RelayEvent -> [Text]
relayEvent FocusedOnly (ChunkOf t) = [t]
relayEvent FocusedOnly _           = []
relayEvent ActivityDigest StreamEnd = ["[tab] activity"]
relayEvent ActivityDigest _         = []
relayEvent Firehose e                = [T.pack (show e)]