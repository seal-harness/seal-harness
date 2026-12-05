{-# LANGUAGE OverloadedStrings #-}
-- | The pure partition step: given the current tab list and the on-disk
-- session lists paired with their statuses, produce the previous app's two
-- mutually-exclusive session buckets plus a total projection of the same
-- input by status.
--
-- Haddock note: Haskell record fields use the @ps@ prefix; the wire keys
-- (in 'Seal.Gateway.ListsSnapshot') drop the prefix
-- (@tabSessions@\/@recentSessions@\/@statusSections@).
--
-- __The archived bucket is not here.__ The previous app's @archivedSessions@
-- list is the legacy @archived@ marker, and after the input is paired with
-- statuses a legacy-marker session and a status-file-@done@ session are both
-- @(StDone, meta)@ — the marker is no longer visible to this function. Deriving
-- an archived bucket from status here would put a status-@done@ tabless session
-- in both the recent list and the archived list at once, breaking the mutual
-- exclusion the previous app relies on. So
-- 'Seal.Gateway.ListsSnapshot.buildListsSnapshot' assembles
-- @archivedSessions@ straight from 'listArchivedSessions'.
module Seal.Tabs.Partition
  ( PartitionedSessions (..)
  , partitionSessions
  ) where

import Data.List (partition)
import Data.Set qualified as Set

import Seal.Core.Types (SessionId)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Status (SessionStatus, settableStatuses)
import Seal.Tabs.Types (Tab (..), TabList (..), TabRef (..))

-- | The previous app's two mutually-exclusive buckets, plus the status
-- projection the new rail groups from.
data PartitionedSessions = PartitionedSessions
  { psTabSessions    :: [SessionMeta]
    -- ^ wire key: @tabSessions@ — sessions with an open tab.
  , psRecentSessions :: [SessionMeta]
    -- ^ wire key: @recentSessions@ — sessions with no open tab.
  , psByStatus       :: [(SessionStatus, [SessionMeta])]
    -- ^ wire key: @statusSections@ — a __total projection of the whole input
    -- by status__: tab or no tab, all four statuses, in 'settableStatuses'
    -- order, empty groups omitted. It deliberately overlaps the two buckets
    -- above; nothing consumes it as a partition. It is the one input the new
    -- rail groups from, so a parked session that keeps its tab still has a
    -- section to land in.
    --
    -- @\/bg@ sessions ('smChannel' @== \"bg\"@) are EXCLUDED: they must never
    -- appear in the rail. They stay in 'psTabSessions'\/'psRecentSessions'
    -- unchanged, so the previous app is untouched.
  } deriving stock (Eq, Show)

-- | Partition the session space.
--
-- A session goes into 'psTabSessions' iff some tab's 'tRef' is
-- @BoundSession (smId s)@; otherwise into 'psRecentSessions'. Those two are
-- mutually exclusive and cover the input exactly, as they always have.
--
-- Harness tabs (@'BoundHarness'@) carry no session and pull nothing into
-- 'psTabSessions', so a harness's backing session (if it exists on disk)
-- stays in 'psRecentSessions' — the intentional harness dual-listing is
-- preserved.
--
-- 'psByStatus' is computed independently of tabs and covers every input
-- session whose channel is not @bg@ exactly once.
--
-- The caller passes the CONCATENATION of the non-archived and archived lists,
-- because 'psByStatus' must include a session archived before statuses existed
-- (it reads as 'StDone' and belongs under Done). The two legacy buckets,
-- however, must keep their exact previous meaning — non-archived only — so the
-- archived ids come in as their own argument and are subtracted from those two
-- buckets. Without that subtraction an archived session would newly appear in
-- @recentSessions@ (it is not tabbed), duplicating it in the previous app's
-- Recent and Archived lists at once. The status cannot serve as the marker: a
-- legacy-marker session and a status-file-@done@ session are both 'StDone'.
partitionSessions :: TabList -> Set.Set SessionId -> [(SessionStatus, SessionMeta)] -> PartitionedSessions
partitionSessions tl archivedSids statused =
  let tabSids = Set.fromList [ sid | t <- tlTabs tl, BoundSession sid <- [tRef t] ]
      -- The previous app's two buckets are over the NON-ARCHIVED sessions, as
      -- they always were.
      metas = [ s | (_, s) <- statused, smId s `Set.notMember` archivedSids ]
      (tabbed, recent') = partition (\s -> smId s `Set.member` tabSids) metas
      railable = [ (st, s) | (st, s) <- statused, smChannel s /= "bg" ]
  in PartitionedSessions
       { psTabSessions = tabbed
       , psRecentSessions = recent'
       , psByStatus =
           [ (st, [ s | (st', s) <- railable, st' == st ])
           | st <- settableStatuses
           , any ((== st) . fst) railable
           ]
       }
