-- | The pure partition step: given the current tab list and every session
-- paired with its parking status, produce the sidebar's mutually-exclusive
-- lists. The backend's source of truth for which section each session is in.
--
-- Haddock note: Haskell record fields use the @ps@ prefix; the wire keys (in
-- 'Seal.Gateway.ListsSnapshot') drop the prefix
-- (@tabSessions@\/@recentSessions@\/@statusSections@).
module Seal.Tabs.Partition
  ( PartitionedSessions (..)
  , partitionSessions
  ) where

import Data.List (partition)
import Data.Set qualified as Set

import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Status
  ( SessionStatus (..), isRecentListStatus, settableStatuses )
import Seal.Tabs.Types (Tab (..), TabList (..), TabRef (..))

-- | The mutually-exclusive session lists backing the sidebar sections.
--
-- Every bucket carries the status alongside the meta: 'Seal.Gateway.SessionJson'
-- is pure and cannot read a status file, and a tab-bound session has an
-- ARBITRARY status, so dropping it here would make the wire's @sessionStatus@
-- unconstructible for exactly the active rows.
data PartitionedSessions = PartitionedSessions
  { psTabSessions    :: [(SessionStatus, SessionMeta)]
    -- ^ wire key: @tabSessions@ — has an open tab.
  , psRecentSessions :: [(SessionStatus, SessionMeta)]
    -- ^ wire key: @recentSessions@ — no tab, status @recent@.
  , psByStatus       :: [(SessionStatus, [SessionMeta])]
    -- ^ wire key: @statusSections@ — no tab, status /= @recent@, in
    -- 'settableStatuses' order, empty groups omitted.
  } deriving stock (Eq, Show)

-- | Partition the session space into the sidebar's sections.
--
-- Rules:
--
-- * /Tab wins./ A session with a 'BoundSession' tab goes into 'psTabSessions'
--   whatever its status — the pre-existing archived+tab-bound rule,
--   generalised. It keeps its status, so the row still renders correctly.
-- * /Mutual exclusion/ holds by construction: one traversal, three-way case.
-- * /Completeness/ holds: every input lands in exactly one bucket.
-- * Harness tabs ('BoundHarness') pull nothing in, so a harness's backing
--   session (if one exists on disk) stays in 'psRecentSessions' — the
--   intentional harness dual-listing.
-- * 'psByStatus' omits empty groups, so the wire carries no empty sections and
--   the frontend has nothing to filter. Order follows 'settableStatuses';
--   within each group the incoming order (newest @smLastActive@ first) is
--   preserved.
partitionSessions
  :: TabList
  -> [(SessionStatus, SessionMeta)]
  -> PartitionedSessions
partitionSessions tl all_ =
  let tabSids = Set.fromList [ sid | t <- tlTabs tl, BoundSession sid <- [tRef t] ]
      (tabbed, rest) = partition (\(_, m) -> smId m `Set.member` tabSids) all_
      -- Recent Sessions is the union of the UNDECIDED and DECIDED-but-unresolved
      -- statuses (recent / finished / canceled) — not a status you pick. So a
      -- session marked finished or canceled stays in Recent, carrying its own
      -- icon, rather than moving to a section of its own.
      (recent, parked) = partition (\(s, _) -> isRecentListStatus s) rest
      -- 'settableStatuses' order (Recent excluded — it is its own bucket), so
      -- the wire order is a product decision rather than a Set accident.
      groups =
        [ (s, [ m | (s', m) <- parked, s' == s ])
        | s <- settableStatuses, not (isRecentListStatus s)
        , any (\(s', _) -> s' == s) parked
        ]
  in PartitionedSessions
       { psTabSessions = tabbed
       , psRecentSessions = recent
       , psByStatus = groups
       }
