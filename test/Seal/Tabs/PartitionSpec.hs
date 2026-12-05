{-# LANGUAGE OverloadedStrings #-}
-- | The partition's contract, pinned with EXAMPLES.
--
-- There is no QuickCheck here and that is deliberate: 'SessionMeta',
-- 'TabList', 'SessionId' and 'TabRef' have no 'Arbitrary' instances in
-- @test\/Seal\/TestHelpers\/Arbitrary.hs@, so a property would have meant
-- inventing four bounded generators (design §6.1) — new work that this unit
-- does not need. Examples are honest about what they cover: each states one
-- case a property could not name, and each property-shaped claim carries a
-- NON-VACUITY companion (a fixture with at least one session), because a
-- property over an empty list passes forever.
--
-- The archived bucket is NOT the partition's any more. After the input is
-- mapped to @(status, meta)@ a legacy-marker session and a status-file-@done@
-- session are both @(StDone, meta)@, so the marker is invisible here; the
-- previous app's @archivedSessions@ is assembled by
-- 'Seal.Gateway.ListsSnapshot' straight from 'listArchivedSessions'. That is
-- also why the examples that used to feed a separate archived list now feed
-- the one input.
module Seal.Tabs.PartitionSpec (spec) where

import Data.Either (fromRight)
import Data.List (nub)
import qualified Data.Set as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime (..), fromGregorian, secondsToDiffTime)
import Test.Hspec

import Seal.Core.Types (mkSessionId, SessionId)
import Seal.Handles.Tab (TabKind (..))
import Seal.Harness.Id (HarnessId, parseHarnessId)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Status (SessionStatus (..), settableStatuses)
import Seal.Tabs.Partition (PartitionedSessions (..), partitionSessions)
import Seal.Tabs.Types (TabList (..), TabRef (..), emptyTabList, insertTab)

sampleTime :: UTCTime
sampleTime = UTCTime (fromGregorian 2026 7 1) (secondsToDiffTime 43200)

mkSid :: String -> SessionId
mkSid s = fromRight (error "bad sid") (mkSessionId (T.pack s))

mkHid :: String -> HarnessId
mkHid s = fromRight (error "bad hid") (parseHarnessId (T.pack s))

mkMeta :: String -> SessionMeta
mkMeta = mkMetaIn "cli"

-- | A session created through a given channel (@\"bg\"@ is the one the rail
-- must never see).
mkMetaIn :: Text -> String -> SessionMeta
mkMetaIn channel s =
  SessionMeta
    { smId = mkSid s
    , smProvider = "ollama"
    , smModel = "llama3.2"
    , smChannel = channel
    , smParent = Nothing
    , smAgent = Nothing
    , smSystemOverride = Nothing
    , smAgentName = Nothing
    , smDescription = Nothing
    , smSealFrontMatter = True
    , smRepoUrl = Nothing
    , smMachine = Nothing
    , smRepoBranch = Nothing
    , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
    , smCreatedAt = sampleTime
    , smLastActive = sampleTime
    }

insert :: TabRef -> TabKind -> TabList -> TabList
insert ref kind tl = fromRight (error "insert failed") (insertTab ref kind Nothing tl)

-- | The ids of one status group, or @[]@ when the status has no group.
groupIds :: SessionStatus -> PartitionedSessions -> [SessionId]
groupIds st ps = maybe [] (map smId) (lookup st (psByStatus ps))

spec :: Spec
spec = describe "partitionSessions" $ do
  it "empty tab list, one active session -> recents" $ do
    let ps = partitionSessions emptyTabList Set.empty [(StActive, mkMeta "s1")]
    psTabSessions ps `shouldBe` []
    psRecentSessions ps `shouldBe` [mkMeta "s1"]
    -- non-vacuity companion: the input was not empty
    map smId (psRecentSessions ps) `shouldBe` [mkSid "s1"]

  it "session bound to a tab -> tabSessions, not recents" $ do
    let tl = insert (BoundSession (mkSid "s1")) KindAi emptyTabList
        ps = partitionSessions tl Set.empty [(StActive, mkMeta "s1")]
    psTabSessions ps `shouldBe` [mkMeta "s1"]
    psRecentSessions ps `shouldBe` []
    map smId (psTabSessions ps) `shouldBe` [mkSid "s1"]

  it "a status-done session with no tab is a recent session, not an archived one" $ do
    -- The archived bucket left the partition (see the module haddock), so a
    -- parked session is still partitioned by tab presence alone.
    let ps = partitionSessions emptyTabList Set.empty [(StDone, mkMeta "s1")]
    psRecentSessions ps `shouldBe` [mkMeta "s1"]
    psTabSessions ps `shouldBe` []
    groupIds StDone ps `shouldBe` [mkSid "s1"]

  it "a status-done session WITH a tab is in tabSessions AND in its status group" $ do
    -- The case the abandoned design got wrong: parking a session must not
    -- evict it from the tab bucket (the previous app's Active tabs), and the
    -- status projection overlaps the buckets by design.
    let tl = insert (BoundSession (mkSid "s1")) KindAi emptyTabList
        ps = partitionSessions tl Set.empty [(StDone, mkMeta "s1")]
    psTabSessions ps `shouldBe` [mkMeta "s1"]
    psRecentSessions ps `shouldBe` []
    groupIds StDone ps `shouldBe` [mkSid "s1"]

  it "harness tab does not pull a session into tabSessions" $ do
    let tl = insert (BoundHarness (mkHid "h1")) KindHarness emptyTabList
        ps = partitionSessions tl Set.empty [(StActive, mkMeta "s1")]
    psTabSessions ps `shouldBe` []
    psRecentSessions ps `shouldBe` [mkMeta "s1"]

  it "mutual exclusion: no session id in both tabSessions and recentSessions" $ do
    let tl = insert (BoundSession (mkSid "s1")) KindAi emptyTabList
        ps = partitionSessions tl Set.empty
               [ (StActive, mkMeta "s1"), (StBacklog, mkMeta "s2")
               , (StDone, mkMeta "s3"), (StCanceled, mkMeta "s4") ]
        allIds = map smId (psTabSessions ps <> psRecentSessions ps)
    -- non-vacuity companion: the fixture produced rows, so "no duplicates"
    -- is not a statement about an empty list.
    length allIds `shouldBe` 4
    allIds `shouldSatisfy` (\xs -> length xs == length (nub xs))

  it "completeness: every input session appears in exactly one bucket" $ do
    let tl = insert (BoundSession (mkSid "s1")) KindAi emptyTabList
        input = [ (StActive, mkMeta "s1"), (StBacklog, mkMeta "s2")
                , (StDone, mkMeta "s3") ]
        ps = partitionSessions tl Set.empty input
        inputIds = map (smId . snd) input
        outputIds = map smId (psTabSessions ps <> psRecentSessions ps)
    length inputIds `shouldBe` 3
    -- same set, same length (mutual exclusion guarantees no dup -> bijection)
    length outputIds `shouldBe` length inputIds
    outputIds `shouldSatisfy` all (`elem` inputIds)

  it "a /bg session is in no status group, but stays in the legacy buckets" $ do
    -- Deliberate hole: a background session must never reach the rail, but the
    -- previous app still lists it exactly as today.
    let tl = insert (BoundSession (mkSid "bg1")) KindAi emptyTabList
        ps = partitionSessions tl Set.empty
               [ (StActive, mkMetaIn "bg" "bg1")
               , (StBacklog, mkMetaIn "bg" "bg2")
               , (StActive, mkMeta "s1") ]
    map (map smId . snd) (psByStatus ps) `shouldBe` [[mkSid "s1"]]
    map smId (psTabSessions ps) `shouldBe` [mkSid "bg1"]
    -- 's1' has no tab, so it belongs in the legacy recent bucket too; only the
    -- /bg session is kept out of the STATUS projection, never out of the legacy
    -- buckets (that is what leaves the previous app untouched).
    map smId (psRecentSessions ps) `shouldBe` [mkSid "bg2", mkSid "s1"]

  it "psByStatus follows settableStatuses order and omits empty groups" $ do
    let ps = partitionSessions emptyTabList Set.empty
               [ (StCanceled, mkMeta "c1")
               , (StActive, mkMeta "a1")
               , (StActive, mkMeta "a2") ]
    map fst (psByStatus ps) `shouldBe` [StActive, StCanceled]
    map fst (psByStatus ps) `shouldBe` filter (`elem` map fst (psByStatus ps)) settableStatuses
    groupIds StActive ps `shouldBe` [mkSid "a1", mkSid "a2"]
    groupIds StBacklog ps `shouldBe` []
    groupIds StDone ps `shouldBe` []

  it "completeness of psByStatus: every session is in exactly one status group" $ do
    let tl = insert (BoundSession (mkSid "s1")) KindAi emptyTabList
        input = [ (StActive, mkMeta "s1"), (StBacklog, mkMeta "s2")
                , (StDone, mkMeta "s3"), (StCanceled, mkMeta "s4")
                , (StBacklog, mkMeta "s5") ]
        ps = partitionSessions tl Set.empty input
        allIds = concatMap (map smId . snd) (psByStatus ps)
    -- non-vacuity companion: five rows over four statuses, so at least one
    -- group is non-empty and the completeness claim has data behind it.
    length allIds `shouldBe` 5
    length (nub allIds) `shouldBe` 5
    allIds `shouldSatisfy` all (`elem` map (smId . snd) input)

  -- ── The archived-id subtraction (WU3) ──────────────────────────────────
  -- The partition is fed the CONCATENATION of the non-archived and archived
  -- lists, because the status projection must include a session archived
  -- before statuses existed (it reads StDone and belongs under Done). The two
  -- LEGACY buckets must still cover only non-archived sessions, so the caller
  -- passes the archived ids and the partition subtracts them. Delete that
  -- subtraction and a marker-archived, untabbed session newly appears in
  -- recentSessions — duplicating it in the previous app's Recent and Archived
  -- lists at once. These cases are the ones that fail when it goes.
  describe "the archived-id subtraction" $ do
    it "keeps a legacy-archived session out of recentSessions, but in its status group" $ do
      let archivedSid = mkSid "arch1"
          ps = partitionSessions emptyTabList (Set.singleton archivedSid)
                 [ (StDone, mkMeta "arch1"), (StActive, mkMeta "s1") ]
      -- The previous app's Recent list must not gain it...
      map smId (psRecentSessions ps) `shouldBe` [mkSid "s1"]
      map smId (psTabSessions ps) `shouldBe` []
      -- ...while the new rail's Done group must still have it, or an archived
      -- session would be unreachable from the rail after the upgrade.
      groupIds StDone ps `shouldBe` [mkSid "arch1"]

    it "keeps a legacy-archived session out of tabSessions too (the flag wins)" $ do
      -- A session that is BOTH tabbed and marker-archived: today the archive
      -- flag wins and it lists only under Archived. The subtraction has to
      -- beat the tab, not merely the recent bucket.
      let archivedSid = mkSid "arch2"
          tl = insert (BoundSession archivedSid) KindAi emptyTabList
          ps = partitionSessions tl (Set.singleton archivedSid)
                 [ (StDone, mkMeta "arch2") ]
      map smId (psTabSessions ps) `shouldBe` []
      map smId (psRecentSessions ps) `shouldBe` []
      groupIds StDone ps `shouldBe` [mkSid "arch2"]

    it "non-vacuity: without the subtraction the same input leaks" $ do
      -- Passing the empty set is exactly the bug (no subtraction), and on this
      -- input it DOES put the session in recentSessions. Asserting that here
      -- proves the cases above are not passing on an empty fixture.
      let archivedSid = mkSid "arch3"
          noSubtraction = partitionSessions emptyTabList Set.empty
                            [ (StDone, mkMeta "arch3") ]
          withSubtraction = partitionSessions emptyTabList (Set.singleton archivedSid)
                              [ (StDone, mkMeta "arch3") ]
      map smId (psRecentSessions noSubtraction) `shouldBe` [mkSid "arch3"]
      map smId (psRecentSessions withSubtraction) `shouldBe` []
