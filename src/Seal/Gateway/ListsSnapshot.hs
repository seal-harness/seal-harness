-- | The wire snapshot for the WS @lists@ frame and the REST @GET /api/lists@
-- endpoint. Carries the previous app's partitioned session lists (mutually
-- exclusive by construction via 'partitionSessions'), the status projection
-- the new rail groups from, and the set of sessions currently in a @thinking@
-- turn (so a freshly-connected web client can hydrate its sidebar without
-- waiting for the next harness-status event). The WS frame wraps this with
-- @{"type": "lists", ...}@ (added by the broadcast path); the REST body is the
-- bare record (no @type@ field).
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

import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Set (Set)
import qualified Data.Set as Set

import Control.Concurrent.Async (mapConcurrently)

import Seal.Config.Paths (SealPaths)
import Seal.Gateway.Types.Core (SessionId, sessionIdText)
import Seal.Gateway.Types.ListsSnapshot (ListsSnapshotWire (..))
import Seal.Gateway.SessionJson
  (resolveFallbackMachine, sessionInfoJsonWithSnippet, tabToJson)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Status (SessionStatus (StActive), sessionStatusWire)
import Seal.Session.Store
  (listArchivedSessions, listSessions, readSessionStatus)
import Seal.Tabs (snapshotTabs, TabsHandle)
import Seal.Tabs.Partition (PartitionedSessions (..), partitionSessions)
import Seal.Tabs.Types (tlTabs)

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
  tl <- snapshotTabs tabsH
  let tabsJson = map tabToJson (tlTabs tl)
  recent   <- listSessions paths
  archived <- listArchivedSessions paths
  -- The partition input is the CONCATENATION, and that is load-bearing:
  -- 'listSessions' skips every session carrying an @archived@ marker and
  -- 'listArchivedSessions' returns only those, so feeding the partition just
  -- 'recent' would drop every session archived before statuses existed.
  let allMetas = recent <> archived
  -- One status read per session ('readSessionStatus' is total: a missing,
  -- unreadable or unknown-word status file reads as 'StActive', and a legacy
  -- marker reads as 'StDone'). Read once and reused for both the projection
  -- and the per-session JSON, rather than twice on this hot path.
  statused <- mapConcurrently (\m -> (,) <$> readSessionStatus paths (smId m) <*> pure m) allMetas
  let archivedSids = Set.fromList (map smId archived)
      ps = partitionSessions tl archivedSids statused
      statusOf :: Map SessionId SessionStatus
      statusOf = Map.fromList [ (smId m, st) | (st, m) <- statused ]
  -- Resolve the display fallback once for the whole snapshot: a session that
  -- recorded no machine shows the registry default (e.g. `arrakis`), not the
  -- hardcoded `local`, which can be forbidden by allow_localhost = false.
  machineFallback <- resolveFallbackMachine paths
  -- Parallelize the per-session JSON construction (each session reads its
  -- transcript files). With 700+ sessions this turns ~10s of sequential
  -- I/O into ~0.6s of 16-way concurrent I/O. 'mapConcurrently' spawns one
  -- thread per session; for the expected single-user scale (hundreds, not
  -- millions) this is fine — the OS scheduler handles the concurrency.
  let json m = sessionInfoJsonWithSnippet machineFallback paths
                 (Map.findWithDefault StActive (smId m) statusOf) m
  recentJson   <- mapConcurrently json (psRecentSessions ps)
  -- 'archivedSessions' is assembled from 'listArchivedSessions' DIRECTLY, not
  -- from the partition: it keeps its legacy marker-derived meaning, so the
  -- previous app's Archived list is byte-identical. It is NOT derived from
  -- status 'done' — see 'Seal.Tabs.Partition'.
  archivedJson <- mapConcurrently json archived
  tabbedJson   <- mapConcurrently json (psTabSessions ps)
  statusJson   <- mapConcurrently (\(w, ms) ->
                    (,) w <$> mapConcurrently json ms) (psByStatus ps)
  pure ListsSnapshotWire
    { lswTabs = tabsJson
    , lswRecentSessions = recentJson
    , lswArchivedSessions = archivedJson
    , lswTabSessions = tabbedJson
    , lswStatusSections = [ (sessionStatusWire st, ms) | (st, ms) <- statusJson ]
    , lswThinkingSessionIds = map sessionIdText (Set.toList thinkingSids)
    , lswWorkingSessionIds = map sessionIdText (Set.toList workingSids)
    , lswNeedsYouSessionIds = map sessionIdText (Set.toList needsYouSids)
    , lswFailedSessionIds = map sessionIdText (Set.toList failedSids)
    }
