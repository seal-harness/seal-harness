-- | The pure partition step: given the current tab list and the on-disk
-- session list, produce two mutually-exclusive lists. The backend's source
-- of truth for the sidebar's sections.
--
-- Haddock note: Haskell record fields use the @ps@ prefix; the wire keys
-- (in 'Seal.Gateway.ListsSnapshot') drop the prefix
-- (@tabSessions@\/@recentSessions@).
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

-- | The two mutually-exclusive session lists backing the sidebar sections.
data PartitionedSessions = PartitionedSessions
  { psTabSessions      :: [SessionMeta]
    -- ^ wire key: @tabSessions@ — sessions with an open tab.
  , psRecentSessions   :: [SessionMeta]
    -- ^ wire key: @recentSessions@ — sessions with no open tab.
  } deriving stock (Eq, Show)

-- | Partition the session space into two mutually-exclusive lists.
--
-- A session @s@ goes into 'psTabSessions' iff some tab's 'tRef' is
-- @BoundSession (smId s)@; else into 'psRecentSessions'.
--
-- Harness tabs (@'BoundHarness'@) carry no session and pull nothing into
-- 'psTabSessions', so a harness's backing session (if it exists on disk)
-- stays in 'psRecentSessions' — the intentional harness dual-listing is
-- preserved. Only the recent list is filtered by @tabSids@.
partitionSessions :: TabList -> [SessionMeta] -> PartitionedSessions
partitionSessions tl recent =
  let tabSids = Set.fromList [ sid | t <- tlTabs tl, BoundSession sid <- [tRef t] ]
      (tabbed, recent') = partition (\s -> smId s `Set.member` tabSids) recent
  in PartitionedSessions
       { psTabSessions = tabbed
       , psRecentSessions = recent'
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
