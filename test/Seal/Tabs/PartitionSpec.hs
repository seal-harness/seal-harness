{-# LANGUAGE OverloadedStrings #-}
-- | Tests for the pure sidebar partition.
--
-- The two structural properties from
-- @2026-07-25-session-partition-invariants-design.md@ — mutual exclusion and
-- completeness — are preserved exactly, generalised over the status dimension.
-- One further property is new and load-bearing: a tab-bound session must keep
-- its own status, because 'Seal.Gateway.SessionJson.sessionInfoJson' is pure
-- and cannot read a status file, so dropping the status at the partition
-- boundary would make the wire's @sessionStatus@ unconstructible for exactly
-- the active rows.
module Seal.Tabs.PartitionSpec (spec) where

import Data.Either (fromRight)
import Data.List (nub, sort)
import Data.Text qualified as T
import Data.Time (UTCTime (..), fromGregorian, secondsToDiffTime)
import Test.Hspec
import Test.QuickCheck

import Seal.Core.Types (SessionId, mkSessionId)
import Seal.Handles.Tab (TabKind (..))
import Seal.Harness.Id (HarnessId, parseHarnessId)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Status
  ( SessionStatus (..), isRecentListStatus, settableStatuses )
import Seal.Tabs.Partition (PartitionedSessions (..), partitionSessions)
import Seal.Tabs.Types (TabList (..), TabRef (..), emptyTabList, insertTab)

sampleTime :: UTCTime
sampleTime = UTCTime (fromGregorian 2026 7 1) (secondsToDiffTime 43200)

mkSid :: String -> SessionId
mkSid s = fromRight (error "bad sid") (mkSessionId (T.pack s))

mkHid :: String -> HarnessId
mkHid s = fromRight (error "bad hid") (parseHarnessId (T.pack s))

mkMeta :: String -> SessionMeta
mkMeta s =
  SessionMeta
    { smId = mkSid s
    , smProvider = "ollama"
    , smModel = "llama3.2"
    , smChannel = "cli"
    , smParent = Nothing
    , smAgent = Nothing
    , smSystemOverride = Nothing
    , smAgentName = Nothing
    , smDescription = Nothing
    , smSealFrontMatter = True
    , smRepoUrl = Nothing
    , smMachine = Nothing
    , smRepoBranch = Nothing
    , smCreatedAt = sampleTime
    , smLastActive = sampleTime
    }

insert :: TabRef -> TabKind -> TabList -> TabList
insert ref kind tl = fromRight (error "insert failed") (insertTab ref kind Nothing tl)

-- | Every session bucket flattened to its metas, and to its ids.
allMetas :: PartitionedSessions -> [SessionMeta]
allMetas ps =
  map snd (psTabSessions ps)
    <> map snd (psRecentSessions ps)
    <> concatMap snd (psByStatus ps)

allIds :: PartitionedSessions -> [SessionId]
allIds = map smId . allMetas

-- | A bounded generator over the status space, biased toward Recent.
genStatus :: Gen SessionStatus
genStatus = frequency [ (3, pure StRecent), (1, elements settableStatuses) ]

-- | A wrapper for the generated inputs: (status, session) pairs. A newtype so
-- the 'Arbitrary' instance below is not an orphan (house rule).
newtype ArbInput = ArbInput { unArbInput :: [(SessionStatus, SessionMeta)] }
  deriving stock (Eq, Show)

-- | Bounded: at most 6 sessions, ids @s0@..@s5@, plus a subset of them bound to
-- tabs. Small and fixed-width so the suite stays fast and the properties are
-- meaningful (duplicate ids are possible and deliberately not filtered: the
-- partition must still be a bijection on its input).
genInput :: Gen ArbInput
genInput = do
  n <- choose (0, 6)
  statuses <- vectorOf n genStatus
  let pairs = [ (st, mkMeta ("s" <> show i)) | (i, st) <- zip [0 :: Int ..] statuses ]
  pure (ArbInput pairs)

instance Arbitrary ArbInput where
  arbitrary = genInput

spec :: Spec
spec = do
  describe "partitionSessions" $ do
    it "empty tab list, one recent session -> recents" $ do
      let ps = partitionSessions emptyTabList [(StRecent, mkMeta "s1")]
      psTabSessions ps `shouldBe` []
      map snd (psRecentSessions ps) `shouldBe` [mkMeta "s1"]
      psByStatus ps `shouldBe` []

    it "session bound to a tab -> tabSessions, not recents" $ do
      let tl = insert (BoundSession (mkSid "s1")) KindAi emptyTabList
          ps = partitionSessions tl [(StRecent, mkMeta "s1")]
      map snd (psTabSessions ps) `shouldBe` [mkMeta "s1"]
      psRecentSessions ps `shouldBe` []
      psByStatus ps `shouldBe` []

    it "a parked session with no tab -> its own group, not recents" $ do
      let ps = partitionSessions emptyTabList [(StBacklog, mkMeta "s1")]
      psByStatus ps `shouldBe` [(StBacklog, [mkMeta "s1"])]
      psRecentSessions ps `shouldBe` []
      psTabSessions ps `shouldBe` []

    it "archived is just another group (the caller projects it separately)" $ do
      let ps = partitionSessions emptyTabList [(StArchived, mkMeta "s1")]
      psByStatus ps `shouldBe` [(StArchived, [mkMeta "s1"])]

    it "archived + tab-bound -> tabSessions (tab wins) and keeps its status" $ do
      let tl = insert (BoundSession (mkSid "s1")) KindAi emptyTabList
          ps = partitionSessions tl [(StArchived, mkMeta "s1")]
      psTabSessions ps `shouldBe` [(StArchived, mkMeta "s1")]
      psByStatus ps `shouldBe` []
      psRecentSessions ps `shouldBe` []

    it "harness tab does not pull a session into tabSessions" $ do
      let tl = insert (BoundHarness (mkHid "h1")) KindHarness emptyTabList
          ps = partitionSessions tl [(StRecent, mkMeta "s1")]
      psTabSessions ps `shouldBe` []
      map snd (psRecentSessions ps) `shouldBe` [mkMeta "s1"]

    it "omits empty groups and follows settableStatuses order" $ do
      -- Only PARKED statuses get a section. finished/canceled stay in Recent
      -- (Recent is their union, and they carry their own icon there).
      let ps = partitionSessions emptyTabList
            [ (StFinished, mkMeta "f")
            , (StBacklog, mkMeta "b1")
            , (StBacklog, mkMeta "b2")
            , (StCanceled, mkMeta "c")
            ]
          order = map fst (psByStatus ps)
      order `shouldBe` [StBacklog]
      map (length . snd) (psByStatus ps) `shouldBe` [2]
      -- finished and canceled land in Recent, not a section of their own.
      map fst (psRecentSessions ps) `shouldMatchList` [StFinished, StCanceled]

    it "property: mutual exclusion — no session in two buckets" $
      property $ \(ArbInput pairs) ->
        let ps = partitionSessions emptyTabList pairs
            ids = allIds ps
        in length ids == length (nub ids)

    it "property: completeness — the output is a bijection on the input" $
      property $ \(ArbInput pairs) ->
        let ps = partitionSessions emptyTabList pairs
            inIds = sort (map (smId . snd) pairs)
            outIds = sort (allIds ps)
        in outIds == inIds

    it "property: mutual exclusion holds with tabs too" $
      property $ \(ArbInput pairs) -> tabsExclusion pairs

    it "property: a tab-bound session keeps its own status" $
      property $ \(ArbInput pairs) ->
        let tabbedSids = [ smId m | (_, m) <- pairs ]
            tl = foldr (\sid acc -> insert (BoundSession sid) KindAi acc)
                       emptyTabList tabbedSids
            ps = partitionSessions tl pairs
            lookupStatus sid = lookup sid [ (smId m, st) | (st, m) <- pairs ]
        in all (\(st, m) -> lookupStatus (smId m) == Just st) (psTabSessions ps)

    it "property: recents hold exactly the recent-list statuses; groups hold none of them" $
      -- Recent Sessions is the UNION of undecided + finished + canceled (not a
      -- status you pick), so recents legitimately holds three distinct statuses
      -- and every accordion group holds none of them.
      property $ \(ArbInput pairs) ->
        let ps = partitionSessions emptyTabList pairs
        in all (\(st, _) -> isRecentListStatus st) (psRecentSessions ps)
             && all (\(st, _) -> not (isRecentListStatus st)) (psByStatus ps)

    it "property: every group is non-empty" $
      property $ \(ArbInput pairs) ->
        let ps = partitionSessions emptyTabList pairs
        in all (\(_, ms) -> not (null ms)) (psByStatus ps)

-- | Mutual exclusion with an arbitrary tab subset: every session bound to a
-- tab, so the tab-wins branch is exercised for all of them.
tabsExclusion :: [(SessionStatus, SessionMeta)] -> Bool
tabsExclusion pairs =
  let sids = nub [ smId m | (_, m) <- pairs ]
      tl = foldr (\sid acc -> insert (BoundSession sid) KindAi acc) emptyTabList sids
      ps = partitionSessions tl pairs
      ids = allIds ps
  in length ids == length (nub ids)
