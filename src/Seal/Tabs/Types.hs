module Seal.Tabs.Types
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

import Seal.Gateway.Types.TabList
