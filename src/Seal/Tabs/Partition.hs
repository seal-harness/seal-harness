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

data PartitionedSessions = PartitionedSessions
  { psTabSessions      :: [SessionMeta]
  , psRecentSessions   :: [SessionMeta]
  } deriving stock (Eq, Show)

partitionSessions :: TabList -> [SessionMeta] -> PartitionedSessions
partitionSessions tl recent =
  let tabSids = Set.fromList [ sid | t <- tlTabs tl, BoundSession sid <- [tRef t] ]
      (tabbed, recent') = partition (\s -> smId s `Set.member` tabSids) recent
  in PartitionedSessions
       { psTabSessions = tabbed
       , psRecentSessions = recent'
       }

limitSessions :: Set SessionId -> Int -> [SessionMeta] -> [SessionMeta]
limitSessions keep n xs =
  let ordered = sortOn (Down . smLastActive) xs
      (kept, rest) = partition (\s -> smId s `Set.member` keep) ordered
  in sortOn (Down . smLastActive) (kept <> take (max 0 n) rest)
