{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.Types.TabList
  ( TabRef (..)
  , TabStatus (..)
  , Tab (..)
  , ConversationKey (..)
  , RelayMode (..)
  , CursorState (..)
  , TabList (..)
  , TabKindArg (..)
  , ForceMode (..)
  , TabSlashCommand (..)
  , emptyTabList
  , tabCount
  , insertTab
  , lookupTab
  , lookupByRef
  , removeTab
  , renameTab
  , rebindTab
  , slotOf
  ) where

import Data.Aeson (FromJSON, ToJSON)
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)

import Seal.Gateway.Types.ChannelKind (ChannelKind)
import Seal.Gateway.Types.MessageSource (ConversationId)
import Seal.Gateway.Types.Core (SessionId)
import Seal.Gateway.Types.Tab (TabIndex (..), TabKind, mkTabIndex, maxTabCount)
import Seal.Gateway.Types.HarnessId (HarnessId)

data TabRef = BoundSession SessionId | BoundHarness HarnessId
  deriving stock (Eq, Show, Generic)
  deriving anyclass (ToJSON, FromJSON)

data TabStatus = Live | Dead
  deriving stock (Eq, Show, Generic)
  deriving anyclass (ToJSON, FromJSON)

data Tab = Tab
  { tIndex  :: TabIndex
  , tRef    :: TabRef
  , tKind   :: TabKind
  , tLabel  :: Maybe Text
  , tStatus :: TabStatus
  } deriving stock (Eq, Show, Generic)
  deriving anyclass (ToJSON, FromJSON)

data ConversationKey = ConversationKey ChannelKind ConversationId
  deriving stock (Eq, Ord, Show)

data RelayMode = FocusedOnly | ActivityDigest | Firehose
  deriving stock (Eq, Show)

data CursorState = CursorState
  { csFocused   :: TabRef
  , csRelayMode :: RelayMode
  } deriving stock (Eq, Show)

newtype TabList = TabList { tlTabs :: [Tab] }
  deriving stock (Eq, Show, Generic)
  deriving anyclass (ToJSON, FromJSON)

emptyTabList :: TabList
emptyTabList = TabList []

tabCount :: TabList -> Int
tabCount = length . tlTabs

maxTabs :: Int
maxTabs = maxTabCount

insertTab :: TabRef -> TabKind -> Maybe Text -> TabList -> Either Text TabList
insertTab ref kind label (TabList ts)
  | ref `elem` map tRef ts = Left "tab ref already bound"
  | length ts >= maxTabs   = Left ("tab list full (" <> T.pack (show maxTabs) <> " slots)")
  | otherwise =
      let idx = mkTabIndex (length ts)
      in case idx of
           Right i -> Right (TabList (ts <> [Tab i ref kind label Live]))
           Left e  -> Left e

lookupTab :: TabList -> TabIndex -> Maybe Tab
lookupTab (TabList ts) i = go ts
  where
    go [] = Nothing
    go (t:rest)
      | tIndex t == i = Just t
      | otherwise     = go rest

lookupByRef :: TabList -> TabRef -> Maybe Tab
lookupByRef (TabList ts) ref = go ts
  where
    go [] = Nothing
    go (t:rest)
      | tRef t == ref = Just t
      | otherwise    = go rest

removeTab :: TabList -> TabIndex -> Either Text TabList
removeTab (TabList ts) i =
  case break (\t -> tIndex t == i) ts of
    (_, []) -> Left "tab index out of range"
    (before, _t : after) ->
      let survivors = before <> after
          renumbered = zipWith (\n t -> t { tIndex = mkIdx n }) [0..] survivors
      in Right (TabList renumbered)
  where
    mkIdx n = case mkTabIndex n of
      Right x -> x
      Left _  -> error ("removeTab: renumber out of range (unreachable, n=" <> show n <> ")")

renameTab :: TabList -> TabIndex -> Text -> Either Text TabList
renameTab (TabList ts) i name =
  case go ts of
    Nothing -> Left "tab index out of range"
    Just ts' -> Right (TabList ts')
  where
    go [] = Nothing
    go (t:rest)
      | tIndex t == i = Just (t { tLabel = Just name } : rest)
      | otherwise     = case go rest of
          Just rest' -> Just (t : rest')
          Nothing   -> Nothing

rebindTab :: TabIndex -> TabRef -> TabList -> Either Text TabList
rebindTab idx newRef (TabList ts) =
  case break (\t -> tIndex t == idx) ts of
    (_, []) -> Left "tab index out of range"
    (before, target : after) ->
      if newRef `elem` map tRef (before <> after)
        then Left "tab ref already bound to another tab"
        else Right (TabList (before <> [target { tRef = newRef }] <> after))

slotOf :: TabList -> TabRef -> Maybe TabIndex
slotOf tl ref = tIndex <$> lookupByRef tl ref

data TabKindArg = TkaAi | TkaProvider | TkaHarness | TkaShell | TkaSsh | TkaTmux
  deriving stock (Eq, Show)

data ForceMode = Force | NoForce
  deriving stock (Eq, Show)

data TabSlashCommand
  = TabNewCmd (Maybe TabKindArg)
  | TabListCmd
  | TabCloseCmd TabIndex ForceMode
  | TabFocusCmd TabIndex
  | TabResumeCmd SessionId
  | TabRenameCmd TabIndex Text
  deriving stock (Eq, Show)