{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ListsSnapshot
  ( ListsSnapshotWire (..)
  , buildListsSnapshot
  ) where

import Data.Set (Set)
import qualified Data.Set as Set
import Data.Text qualified as T
import Data.Time (diffUTCTime, getCurrentTime)

import Control.Concurrent.Async (mapConcurrently)

import Katip (Severity (..), ls)

import Seal.Config.Paths (SealPaths)
import Seal.Logging.Global (globalLogIO)
import Seal.Gateway.Types.Core (SessionId, sessionIdText)
import Seal.Gateway.Types.ListsSnapshot (ListsSnapshotWire (..))
import Seal.Gateway.SessionJson
  (resolveFallbackMachine, sessionInfoJsonWithSnippet, tabToJson)
import Seal.Session.Store (listSessions)
import Seal.Tabs (snapshotTabs, TabsHandle)
import Seal.Tabs.Partition (PartitionedSessions (..), limitSessions, partitionSessions)
import Seal.Tabs.Types (tlTabs)

sentSessionLimit :: Int
sentSessionLimit = 100

buildListsSnapshot :: TabsHandle -> SealPaths -> Set SessionId -> Set SessionId -> Set SessionId -> Set SessionId -> IO ListsSnapshotWire
buildListsSnapshot tabsH paths thinkingSids workingSids needsYouSids failedSids = do
  startedAt <- getCurrentTime
  tl <- snapshotTabs tabsH
  let tabsJson = map tabToJson (tlTabs tl)
  recent   <- listSessions paths
  let ps = partitionSessions tl recent
      keep = Set.unions [thinkingSids, workingSids, needsYouSids, failedSids]
      bounded = ps
        { psRecentSessions = limitSessions keep sentSessionLimit (psRecentSessions ps)
        }
  machineFallback <- resolveFallbackMachine paths
  recentJson   <- mapConcurrently (sessionInfoJsonWithSnippet machineFallback paths) (psRecentSessions bounded)
  tabbedJson   <- mapConcurrently (sessionInfoJsonWithSnippet machineFallback paths) (psTabSessions bounded)
  finishedAt <- getCurrentTime
  globalLogIO InfoS (ls ("[lists] buildListsSnapshot sessions recent="
    <> T.pack (show (length recentJson))
    <> " tabbed=" <> T.pack (show (length tabbedJson)) <> " in "
    <> T.pack (show (round (realToFrac (diffUTCTime finishedAt startedAt) * 1000 :: Double) :: Int))
    <> "ms"))
  pure ListsSnapshotWire
    { lswTabs = tabsJson
    , lswRecentSessions = recentJson
    , lswTabSessions = tabbedJson
    , lswThinkingSessionIds = map sessionIdText (Set.toList thinkingSids)
    , lswWorkingSessionIds = map sessionIdText (Set.toList workingSids)
    , lswNeedsYouSessionIds = map sessionIdText (Set.toList needsYouSids)
    , lswFailedSessionIds = map sessionIdText (Set.toList failedSids)
    }
