{-# LANGUAGE OverloadedStrings #-}
-- | The wire snapshot for the WS @lists@ frame and the REST @GET /api/lists@
-- endpoint. Carries the partitioned session lists (mutually exclusive by
-- construction via 'partitionSessions') plus the set of sessions currently
-- in a @thinking@ turn (so a freshly-connected web client can hydrate its
-- sidebar without waiting for the next harness-status event). The WS frame
-- wraps this with @{"type": "lists", ...}@ (added by the broadcast path);
-- the REST body is the bare record (no @type@ field).
--
-- The 'ListsSnapshotWire' type lives in 'Seal.Gateway.Types.ListsSnapshot'
-- (the 'seal-gateway-types' library stanza). Only the builder
-- ('buildListsSnapshot') stays here — it depends on 'TabsHandle',
-- 'SealPaths', and 'SessionStore' (server-internal types).
--
-- Takes 'TabsHandle' + 'SealPaths' directly (NOT 'ApiDeps') so this module
-- does NOT import 'Seal.Gateway.API' — avoids a source-level import cycle
-- ('Seal.Gateway.API' imports this module for the /api/lists route).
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
import Seal.Session.Store (listArchivedSessions, listSessions)
import Seal.Tabs (snapshotTabs, TabsHandle)
import Seal.Tabs.Partition (PartitionedSessions (..), limitSessions, partitionSessions)
import Seal.Tabs.Types (tlTabs)

-- | How many sessions the snapshot sends per group. The lists used to carry
-- every session on disk (hundreds, ~290 KB once), which made every WS
-- connect send a frame big enough to stall. The sidebar only needs the
-- recent ones; sessions that are still active (working, waiting on a person,
-- or failed) are kept regardless of age by 'limitSessions'.
sentSessionLimit :: Int
sentSessionLimit = 100

-- | Build the partitioned snapshot. Takes the components directly (not
-- 'ApiDeps') so this module stays free of a cycle with 'Seal.Gateway.API'.
-- The @thinking@ set is the broker's current in-memory view of which
-- sessions are mid-turn, so a freshly-connected web client can hydrate
-- its sidebar (the live activity stream only carries forward from here).
-- The @working@ set is the sessions with a turn under way, also while it
-- waits for a person (the web app's Working group). The @needsYou@ set is the sessions waiting for a person; the @failed@ set
-- the sessions with an unresolved problem.
buildListsSnapshot :: TabsHandle -> SealPaths -> Set SessionId -> Set SessionId -> Set SessionId -> Set SessionId -> IO ListsSnapshotWire
buildListsSnapshot tabsH paths thinkingSids workingSids needsYouSids failedSids = do
  startedAt <- getCurrentTime
  tl <- snapshotTabs tabsH
  let tabsJson = map tabToJson (tlTabs tl)
  recent   <- listSessions paths
  archived <- listArchivedSessions paths
  let ps = partitionSessions tl recent archived
      -- Keep the snapshot bounded: at most 'sentSessionLimit' recent and
      -- archived sessions, plus any that are still active. Tab sessions are
      -- already a separate, open-tab-sized list.
      keep = Set.unions [thinkingSids, workingSids, needsYouSids, failedSids]
      bounded = ps
        { psRecentSessions = limitSessions keep sentSessionLimit (psRecentSessions ps)
        , psArchivedSessions = limitSessions keep sentSessionLimit (psArchivedSessions ps)
        }
  -- Resolve the display fallback once for the whole snapshot: a session that
  -- recorded no machine shows the registry default (e.g. `arrakis`), not the
  -- hardcoded `local`, which can be forbidden by allow_localhost = false.
  machineFallback <- resolveFallbackMachine paths
  -- Parallelize the per-session JSON construction (each session reads its
  -- transcript files). Only the sessions kept above are read. With 700+
  -- sessions this turns ~10s of sequential I/O into ~0.6s of 16-way
  -- concurrent I/O. 'mapConcurrently' spawns one thread per session; for the
  -- expected single-user scale (hundreds, not millions) this is fine — the
  -- OS scheduler handles the concurrency.
  recentJson   <- mapConcurrently (sessionInfoJsonWithSnippet machineFallback paths) (psRecentSessions bounded)
  archivedJson <- mapConcurrently (sessionInfoJsonWithSnippet machineFallback paths) (psArchivedSessions bounded)
  tabbedJson   <- mapConcurrently (sessionInfoJsonWithSnippet machineFallback paths) (psTabSessions bounded)
  finishedAt <- getCurrentTime
  globalLogIO InfoS (ls ("[lists] buildListsSnapshot sessions recent="
    <> T.pack (show (length recentJson)) <> " archived=" <> T.pack (show (length archivedJson))
    <> " tabbed=" <> T.pack (show (length tabbedJson)) <> " in "
    <> T.pack (show (round (realToFrac (diffUTCTime finishedAt startedAt) * 1000 :: Double) :: Int))
    <> "ms"))
  pure ListsSnapshotWire
    { lswTabs = tabsJson
    , lswRecentSessions = recentJson
    , lswArchivedSessions = archivedJson
    , lswTabSessions = tabbedJson
    , lswThinkingSessionIds = map sessionIdText (Set.toList thinkingSids)
    , lswWorkingSessionIds = map sessionIdText (Set.toList workingSids)
    , lswNeedsYouSessionIds = map sessionIdText (Set.toList needsYouSids)
    , lswFailedSessionIds = map sessionIdText (Set.toList failedSids)
    }
