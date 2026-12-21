-- | The pure partition step: given the current tab list and the on-disk
-- session lists (non-archived + archived), produce three mutually-exclusive
-- lists. The backend's source of truth for the sidebar's three sections.
--
-- Haddock note: Haskell record fields use the @ps@ prefix; the wire keys
-- (in 'Seal.Gateway.ListsSnapshot') drop the prefix
-- (@tabSessions@\/@recentSessions@\/@archivedSessions@).
module Seal.Tabs.Partition
  ( PartitionedSessions (..)
  , partitionSessions
  , limitSessions
  ) where

import Data.List (partition, sortOn)
import Data.Ord (Down (..))
import Data.Set (Set)
import Data.Set qualified as Set

import Seal.Core.Types (SessionId)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Tabs.Types (Tab (..), TabList (..), TabRef (..))

-- | The three mutually-exclusive session lists backing the sidebar sections.
data PartitionedSessions = PartitionedSessions
  { psTabSessions      :: [SessionMeta]
    -- ^ wire key: @tabSessions@ — non-archived sessions with an open tab.
  , psRecentSessions   :: [SessionMeta]
    -- ^ wire key: @recentSessions@ — non-archived, no open tab.
  , psArchivedSessions :: [SessionMeta]
    -- ^ wire key: @archivedSessions@ — archived, tab or not.
  } deriving stock (Eq, Show)

-- | Partition the session space into three mutually-exclusive lists.
--
-- A session @s@ goes into 'psArchivedSessions' iff archived; else into
-- 'psTabSessions' iff some tab's 'tRef' is @BoundSession (smId s)@; else
-- into 'psRecentSessions'.
--
-- Harness tabs (@'BoundHarness'@) carry no session and pull nothing into
-- 'psTabSessions', so a harness's backing session (if it exists on disk)
-- stays in 'psRecentSessions' — the intentional harness dual-listing is
-- preserved.
--
-- An archived + tab-bound session goes into 'psArchivedSessions': the
-- archive flag wins, so "stop and archive" is never undone by a tab that a
-- finishing turn (or an older client) left open. Only the recent list is
-- filtered by @tabSids@.
partitionSessions :: TabList -> [SessionMeta] -> [SessionMeta] -> PartitionedSessions
partitionSessions tl recent archived =
  let tabSids = Set.fromList [ sid | t <- tlTabs tl, BoundSession sid <- [tRef t] ]
      (tabbed, recent') = partition (\s -> smId s `Set.member` tabSids) recent
  in PartitionedSessions
       { psTabSessions = tabbed
       , psRecentSessions = recent'
       , psArchivedSessions = archived
       }

-- | Keep at most @n@ sessions from a newest-first list, but never drop a
-- session whose id is in @keep@.
--
-- The lists snapshot used to carry every session on disk, which made it
-- hundreds of kilobytes and slowed every WS connect. The sidebar only ever
-- shows the recent ones, plus whatever is still active (a turn running or
-- waiting on a person, or a failed last turn), so those are kept regardless
-- of age and the rest are capped. The result stays newest-first.
limitSessions :: Set SessionId -> Int -> [SessionMeta] -> [SessionMeta]
limitSessions keep n xs =
  let ordered = sortOn (Down . smLastActive) xs
      (kept, rest) = partition (\s -> smId s `Set.member` keep) ordered
  in sortOn (Down . smLastActive) (kept <> take (max 0 n) rest)
