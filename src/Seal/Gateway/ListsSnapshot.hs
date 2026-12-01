{-# LANGUAGE OverloadedStrings #-}
-- 'TupleSections' is used for one call: (st,) in 'renderSection'. Every
-- alternative form trips a different hlint hint (see that function).
{-# LANGUAGE TupleSections #-}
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

import Data.Aeson (object, (.=))
import Data.Set (Set)
import qualified Data.Set as Set

import Control.Concurrent.Async (mapConcurrently)

import Seal.Config.Paths (SealPaths)
import Seal.Gateway.Types.Core (SessionId, sessionIdText)
import Seal.Gateway.Types.ListsSnapshot (ListsSnapshotWire (..))
import Seal.Gateway.SessionJson
  (resolveFallbackMachine, sessionInfoJsonWithSnippet, tabToJson)
import Seal.Session.Status (SessionStatus (..), sessionStatusWire)
import Seal.Session.Store (listSessionsWithStatus)
import Seal.Tabs (snapshotTabs, TabsHandle)
import Seal.Tabs.Partition (PartitionedSessions (..), partitionSessions)
import Seal.Tabs.Types (tlTabs)

-- | Build the partitioned snapshot. Takes the components directly (not
-- 'ApiDeps') so this module stays free of a cycle with 'Seal.Gateway.API'.
-- The @thinking@ set is the broker's current in-memory view of which
-- sessions are mid-turn, so a freshly-connected web client can hydrate
-- its sidebar (the live activity stream only carries forward from here).
buildListsSnapshot :: TabsHandle -> SealPaths -> Set SessionId -> IO ListsSnapshotWire
buildListsSnapshot tabsH paths thinkingSids = do
  tl <- snapshotTabs tabsH
  let tabsJson = map tabToJson (tlTabs tl)
  -- One directory walk for every section (with a status dimension the old
  -- pair of listers would have become five or six walks).
  grouped <- listSessionsWithStatus paths
  let ps = partitionSessions tl grouped
      -- Step A (design §4.4): recentSessions keeps its pre-status meaning —
      -- "no tab, NOT archived" — so a client that predates statusSections
      -- cannot lose a parked session. Archived is EXCLUDED: it has its own
      -- section, and folding it in would violate "only archived hides".
      -- WU7 removes this projection once the frontend reads statusSections.
      -- Re-pair each meta with the status of the group it came from, so the
      -- rendered rows carry their own status.
      rePair (st, ms) = [ (st, m) | m <- ms ]
      stepARecent =
        psRecentSessions ps
          <> concatMap rePair [ g | g@(s, _) <- psByStatus ps, s /= StArchived ]
      archivedPairs =
        concatMap rePair [ g | g@(s, _) <- psByStatus ps, s == StArchived ]
  -- Resolve the display fallback once for the whole snapshot: a session that
  -- recorded no machine shows the registry default (e.g. `arrakis`), not the
  -- hardcoded `local`, which can be forbidden by allow_localhost = false.
  machineFallback <- resolveFallbackMachine paths
  let -- Each row is rendered from the pair, so the session's own status
      -- reaches the wire whichever list it came from (sessionInfoJson is pure
      -- and cannot read a status file).
      renderSession (st, m) =
        sessionInfoJsonWithSnippet machineFallback paths st m
      -- One section object: its wire status word + its rendered rows.
      renderSection (st, ms) = do
        rows <- mapConcurrently renderSession (map (st,) ms)
        pure (object [ "status" .= sessionStatusWire st, "sessions" .= rows ])
  -- Parallelize the per-session JSON construction (each session reads its
  -- transcript files). With 700+ sessions this turns ~10s of sequential
  -- I/O into ~0.6s of 16-way concurrent I/O. 'mapConcurrently' spawns one
  -- thread per session; for the expected single-user scale (hundreds, not
  -- millions) this is fine — the OS scheduler handles the concurrency.
  recentJson   <- mapConcurrently renderSession stepARecent
  archivedJson <- mapConcurrently renderSession archivedPairs
  tabbedJson   <- mapConcurrently renderSession (psTabSessions ps)
  sectionsJson <- mapConcurrently renderSection (psByStatus ps)
  pure ListsSnapshotWire
    { lswTabs = tabsJson
    , lswRecentSessions = recentJson
    , lswArchivedSessions = archivedJson
    , lswTabSessions = tabbedJson
    , lswStatusSections = sectionsJson
    , lswThinkingSessionIds = map sessionIdText (Set.toList thinkingSids)
    }

