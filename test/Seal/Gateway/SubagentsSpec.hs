{-# LANGUAGE OverloadedStrings #-}
-- | The descendant walk behind @GET /api/sessions/:id/subagents@.
--
-- The interesting cases are the ones a naive implementation gets wrong: a
-- GRANDCHILD (which a one-level scan misses), a nested parent (whose own
-- directory is not @sessions\/\<sid\>@), a corrupt @agent.json@ (which must cost
-- one row, not the response), and a transcript that is gone (which must still
-- be listed).
module Seal.Gateway.SubagentsSpec (spec, routeSpec) where

import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Text qualified as T
import Data.Time (UTCTime (..), fromGregorian, secondsToDiffTime)
import Data.Maybe (mapMaybe)
import Data.Vector qualified as V
import Network.HTTP.Types (methodGet, methodPost)
import System.Directory (createDirectoryIfMissing, removeFile)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Agent.Runtime.AgentRecord
  ( AgentRecord (..), AgentState (..), writeAgentRecord )
import Seal.Config.Paths (SealPaths (..), SessionLocation (..), locateSession, sessionsRoot)
import Seal.Core.Types (SessionId, mkSessionId, sessionIdText)
import Seal.Gateway.API (apiApp)
import Seal.Gateway.ApiFixtures (mkDepsFor, runAppBody, testRequest)
import Seal.Gateway.Subagents
  ( SubagentList (..), SubagentRow (..), subagentCountCap, subagentDepthCap
  , subagentListing, subagentRows )

spec :: Spec
spec = describe "Seal.Gateway.Subagents.subagentRows" $ do
  it "returns [] for a session that started no sub-agents" $
    withSystemTempDirectory "seal-subagents" $ \tmp -> do
      let paths = mkPaths tmp
      createDirectoryIfMissing True (rootDir paths </> T.unpack (sessionIdText parent))
      subagentRows paths parent `shouldReturn` []

  it "lists a direct child with its agent, state and depth" $
    withSystemTempDirectory "seal-subagents" $ \tmp -> do
      let paths = mkPaths tmp
      _ <- seedChild paths parent child
        (rec parent child "seal-researcher" AgentRunning 1 t1)
      rows <- subagentRows paths parent
      length rows `shouldBe` 1
      r <- case rows of
        [x] -> pure x
        _   -> expectationFailure ("expected exactly one row, got " <> show (length rows)) >> error "unreachable"
      srRunAgent r `shouldBe` "seal-researcher"
      srRunChild r `shouldBe` child
      srRunParent r `shouldBe` parent
      srRunDepth r `shouldBe` 1
      srRunState r `shouldBe` AgentRunning
      srRunStartedAt r `shouldBe` t1
      srRunEndedAt r `shouldBe` Nothing

  it "lists a grandchild under the child that started it" $
    -- The case a one-level scan misses.
    withSystemTempDirectory "seal-subagents" $ \tmp -> do
      let paths = mkPaths tmp
      _ <- seedChild paths parent child
        (rec parent child "seal-designer" AgentRunning 1 t1)
      _ <- seedChild paths child grandchild
        (rec child grandchild "seal-tester" AgentRunning 2 t2)
      rows <- subagentRows paths parent
      length rows `shouldBe` 2
      map srRunChild rows `shouldBe` [child, grandchild]
      map srRunDepth rows `shouldBe` [1, 2]
      (rows !! 1) `shouldSatisfy` \r -> srRunParent r == child

  it "finds a nested parent's children, whose own dir is not sessions/<sid>" $
    -- A nested parent lives under an ancestor's agents/ tree. Composing its
    -- path from the session id would look in sessions/<sid> and find nothing.
    withSystemTempDirectory "seal-subagents" $ \tmp -> do
      let paths = mkPaths tmp
      _ <- seedChild paths grandparent parent
        (rec grandparent parent "seal-designer" AgentRunning 1 t1)
      _ <- seedChild paths parent child
        (rec parent child "seal-tester" AgentRunning 2 t2)
      rows <- subagentRows paths grandparent
      map srRunChild rows `shouldBe` [parent, child]

  it "orders most-recently-started first within a depth" $
    withSystemTempDirectory "seal-subagents" $ \tmp -> do
      let paths = mkPaths tmp
          a = sidOf "20260101-000000-00a"
          b = sidOf "20260101-000000-00b"
      _ <- seedChild paths parent a (rec parent a "early" AgentDone 1 t1)
      _ <- seedChild paths parent b (rec parent b "late" AgentDone 1 t2)
      rows <- subagentRows paths parent
      map srRunAgent rows `shouldBe` ["late", "early"]

  it "still lists a child whose transcript is gone" $
    withSystemTempDirectory "seal-subagents" $ \tmp -> do
      let paths = mkPaths tmp
      d <- seedChild paths parent child
                 (rec parent child "seal-coder" AgentDone 1 t1)
      removeFile (d </> "conversation.jsonl")
      rows <- subagentRows paths parent
      length rows `shouldBe` 1
      map srRunTranscript rows `shouldBe` [False]

  it "marks a child whose transcript is present" $
    withSystemTempDirectory "seal-subagents" $ \tmp -> do
      let paths = mkPaths tmp
      _ <- seedChild paths parent child (rec parent child "seal-coder" AgentDone 1 t1)
      rows <- subagentRows paths parent
      map srRunTranscript rows `shouldBe` [True]

  it "skips a corrupt agent.json rather than failing the whole list" $
    withSystemTempDirectory "seal-subagents" $ \tmp -> do
      let paths = mkPaths tmp
      d <- seedChild paths parent child (rec parent child "good" AgentDone 1 t1)
      bad <- seedChildDir paths parent (sidOf "20260101-000000-00d")
      writeFile (bad </> "agent.json") "{not json"
      rows <- subagentRows paths parent
      -- The good row survives; the corrupt one costs one row, not the request.
      map srRunAgent rows `shouldBe` ["good"]
      (d, bad) `shouldSatisfy` uncurry (/=)

  it "does not walk past the depth cap" $
    withSystemTempDirectory "seal-subagents" $ \tmp -> do
      let paths = mkPaths tmp
          -- A chain one deeper than the cap allows.
          s1 = sidOf "20260101-000000-101"
          s2 = sidOf "20260101-000000-102"
          s3 = sidOf "20260101-000000-103"
          s4 = sidOf "20260101-000000-104"
      _ <- seedChild paths parent s1 (rec parent s1 "a1" AgentDone 1 t1)
      _ <- seedChild paths s1 s2 (rec s1 s2 "a2" AgentDone 2 t1)
      _ <- seedChild paths s2 s3 (rec s2 s3 "a3" AgentDone 3 t1)
      _ <- seedChild paths s3 s4 (rec s3 s4 "a4" AgentDone 4 t1)
      rows <- subagentRows paths parent
      map srRunDepth rows `shouldBe` [1 .. subagentDepthCap]
      map srRunChild rows `shouldNotContain` [s4]

  it "truncates at the count cap" $
    withSystemTempDirectory "seal-subagents" $ \tmp -> do
      let paths = mkPaths tmp
      -- One more than the cap, so the cap is what stops it.
      mapM_ (\i -> do
        let c = sidOf (pad i)
        _ <- seedChild paths parent c (rec parent c ("agent" <> T.pack (show i)) AgentDone 1 t1)
        pure ()) [1 .. subagentCountCap + 1]
      listing <- subagentListing paths parent
      length (slRows listing) `shouldBe` subagentCountCap
      -- A truncated list must SAY it is truncated, or a missing agent looks
      -- like one that never ran.
      slTruncated listing `shouldBe` True

  it "does not report truncation when the whole tree fits" $
    withSystemTempDirectory "seal-subagents" $ \tmp -> do
      let paths = mkPaths tmp
      _ <- seedChild paths parent child (rec parent child "only" AgentDone 1 t1)
      listing <- subagentListing paths parent
      slTruncated listing `shouldBe` False

-- | The route, driven through 'apiApp' — the same path the UI uses. Needs no
-- shared state dir: every case builds its own tree.
routeSpec :: Spec
routeSpec = describe "GET /api/sessions/:id/subagents" $ do
  -- Each case gets its own tree: the route reads the filesystem, so a shared
  -- dir would let one case see another's children.
  it "404s for a session with no session.json" $
    withSystemTempDirectory "seal-subagents-api" $ \tmp -> do
      let paths = mkPaths tmp
      deps <- mkDepsFor paths
      (status, _) <- runAppBody (apiApp deps)
        (testRequest methodGet ["api", "sessions", "20260101-000000-900", "subagents"])
      status `shouldBe` 404

  it "answers an empty list for a session that started no sub-agents" $ do
    withSystemTempDirectory "seal-subagents-api" $ \tmp -> do
      let paths = mkPaths tmp
          sid = sidOf "20260101-000000-901"
      seedTopSession paths sid
      deps <- mkDepsFor paths
      (status, body) <- runAppBody (apiApp deps)
        (testRequest methodGet ["api", "sessions", sessionIdText sid, "subagents"])
      status `shouldBe` 200
      agentCount body `shouldBe` 0
      -- A wrong path must NOT give 200: this asserts the route exists rather
      -- than that some catch-all answered.
      (wrongStatus, _) <- runAppBody (apiApp deps)
        (testRequest methodGet ["api", "sessions", sessionIdText sid, "subagentz"])
      wrongStatus `shouldBe` 404

  it "lists a child with its state, depth and transcript availability" $ do
    withSystemTempDirectory "seal-subagents-api" $ \tmp -> do
      let paths = mkPaths tmp
          sid = sidOf "20260101-000000-902"
          kid = sidOf "20260101-000000-903"
      seedTopSession paths sid
      _ <- seedChild paths sid kid (rec sid kid "seal-coder" AgentDone 1 t1)
      deps <- mkDepsFor paths
      (status, body) <- runAppBody (apiApp deps)
        (testRequest methodGet ["api", "sessions", sessionIdText sid, "subagents"])
      status `shouldBe` 200
      let o = agents body
      length o `shouldBe` 1
      mapMaybe (lookupText "agent") o `shouldBe` ["seal-coder"]
      mapMaybe (lookupText "state") o `shouldBe` ["done"]
      mapMaybe (lookupText "transcript") o `shouldBe` ["available"]

  it "reports a child whose transcript is gone as missing, not absent" $ do
    withSystemTempDirectory "seal-subagents-api" $ \tmp -> do
      let paths = mkPaths tmp
          sid = sidOf "20260101-000000-904"
          kid = sidOf "20260101-000000-905"
      seedTopSession paths sid
      d <- seedChild paths sid kid (rec sid kid "seal-coder" AgentDone 1 t1)
      removeFile (d </> "conversation.jsonl")
      deps <- mkDepsFor paths
      (_, body) <- runAppBody (apiApp deps)
        (testRequest methodGet ["api", "sessions", sessionIdText sid, "subagents"])
      agentCount body `shouldBe` 1
      mapMaybe (lookupText "transcript") (agents body) `shouldBe` ["missing"]

  describe "POST /api/sessions/:id/subagents/:child/again" $ do
    it "404s for a child that is not under this session" $
      withSystemTempDirectory "seal-subagents-again" $ \tmp -> do
        let paths = mkPaths tmp
            mine = sidOf "20260101-000000-920"
            other = sidOf "20260101-000000-921"
            kids = sidOf "20260101-000000-922"
        seedTopSession paths mine
        seedTopSession paths other
        _ <- seedChild paths other kids (rec other kids "someone-elses" AgentFailed 1 t1)
        deps <- mkDepsFor paths
        (status, _) <- runAppBody (apiApp deps)
          (testRequest methodPost
            ["api", "sessions", sessionIdText mine, "subagents", sessionIdText kids, "again"])
        status `shouldBe` 404

    it "refuses when the run recorded no goal, rather than re-running it empty" $
      -- The load-bearing case. A record from before goal capture has nothing to
      -- re-run WITH; starting one with an empty task would be a button that
      -- lies about what it did.
      withSystemTempDirectory "seal-subagents-again" $ \tmp -> do
        let paths = mkPaths tmp
            sid = sidOf "20260101-000000-923"
            kid = sidOf "20260101-000000-924"
        seedTopSession paths sid
        -- Explicitly a record with no goal.
        _ <- seedChild paths sid kid
               (recNoGoal sid kid "old-run" AgentFailed 1 t1)
        deps <- mkDepsFor paths
        (status, body) <- runAppBody (apiApp deps)
          (testRequest methodPost
            ["api", "sessions", sessionIdText sid, "subagents", sessionIdText kid, "again"])
        status `shouldBe` 409
        (A.decode body :: Maybe A.Value) `shouldSatisfy` \case
          Just (A.Object o) ->
            case KeyMap.lookup "error" o of
              Just (A.String m) -> "no goal" `T.isInfixOf` m
              _ -> False
          _ -> False

  describe "POST /api/sessions/:id/subagents/:child/stop" $ do
    it "404s for a child that is not under this session" $
      -- The parent/child check is what makes the breadcrumb honest: without
      -- it, any child id could be stopped through any parent's path.
      withSystemTempDirectory "seal-subagents-stop" $ \tmp -> do
        let paths = mkPaths tmp
            mine = sidOf "20260101-000000-910"
            other = sidOf "20260101-000000-911"
            kids = sidOf "20260101-000000-912"
        seedTopSession paths mine
        seedTopSession paths other
        _ <- seedChild paths other kids (rec other kids "someone-elses" AgentRunning 1 t1)
        deps <- mkDepsFor paths
        (status, _) <- runAppBody (apiApp deps)
          (testRequest methodPost
            ["api", "sessions", sessionIdText mine, "subagents", sessionIdText kids, "stop"])
        status `shouldBe` 404

    it "stops a settled child as a no-op success" $
      -- The operator asked for a state the world is already in.
      withSystemTempDirectory "seal-subagents-stop" $ \tmp -> do
        let paths = mkPaths tmp
            sid = sidOf "20260101-000000-913"
            kid = sidOf "20260101-000000-914"
        seedTopSession paths sid
        d <- seedChild paths sid kid (rec sid kid "done-already" AgentDone 1 t1)
        writeAgentRecord d (rec sid kid "done-already" AgentDone 1 t1)
        deps <- mkDepsFor paths
        (status, body) <- runAppBody (apiApp deps)
          (testRequest methodPost
            ["api", "sessions", sessionIdText sid, "subagents", sessionIdText kid, "stop"])
        status `shouldBe` 200
        (A.decode body :: Maybe A.Value) `shouldSatisfy` \case
          Just (A.Object o) -> KeyMap.lookup "stopped" o == Just (A.Bool True)
          _                 -> False

    it "rejects a malformed child id" $ do
      withSystemTempDirectory "seal-subagents-stop" $ \tmp -> do
        let paths = mkPaths tmp
            sid = sidOf "20260101-000000-915"
        seedTopSession paths sid
        deps <- mkDepsFor paths
        (status, _) <- runAppBody (apiApp deps)
          (testRequest methodPost
            ["api", "sessions", sessionIdText sid, "subagents", "not a session id", "stop"])
        -- 400, not 404: the id is malformed, which is a bad request rather
        -- than a missing resource. (It never reaches the parent/child check.)
        status `shouldBe` 400

  it "says whether the list was truncated" $ do
    withSystemTempDirectory "seal-subagents-api" $ \tmp -> do
      let paths = mkPaths tmp
          sid = sidOf "20260101-000000-906"
      seedTopSession paths sid
      deps <- mkDepsFor paths
      (_, body) <- runAppBody (apiApp deps)
        (testRequest methodGet ["api", "sessions", sessionIdText sid, "subagents"])
      -- Present and false for a tree that fits: the client must be able to
      -- trust the absence of agents it cannot see.
      (A.decode body :: Maybe A.Value) `shouldSatisfy` \case
        Just (A.Object o) -> KeyMap.lookup "truncated" o == Just (A.Bool False)
        _                 -> False
  where
    agentCount body = length (agents body)
    agents body = case A.decode body :: Maybe A.Value of
      Just (A.Object o) | Just (A.Array a) <- KeyMap.lookup "agents" o ->
        [x | x@(A.Object _) <- V.toList a]
      _ -> []
    lookupText k (A.Object o) = case KeyMap.lookup (Key.fromText k) o of
      Just (A.String t) -> Just t
      _                 -> Nothing
    lookupText _ _ = Nothing

-- ---------------------------------------------------------------------------
-- Shared fixtures
-- ---------------------------------------------------------------------------

mkPaths :: FilePath -> SealPaths
mkPaths root = SealPaths root (root </> "config") (root </> "state")
                          (root </> "keys") (root </> "cache")

rootDir :: SealPaths -> FilePath
rootDir = sessionsRoot

sidOf :: T.Text -> SessionId
sidOf t = either (error . T.unpack) id (mkSessionId t)

pad :: Int -> T.Text
pad i = let s = show i in T.pack ("20260101-000000-" <> replicate (3 - length s) '0' <> s)

parent, child, grandchild, grandparent :: SessionId
parent = sidOf "20260101-000000-001"
child = sidOf "20260101-000000-002"
grandchild = sidOf "20260101-000000-003"
grandparent = sidOf "20260101-000000-004"

t1, t2 :: UTCTime
t1 = UTCTime (fromGregorian 2026 1 1) (secondsToDiffTime 100)
t2 = UTCTime (fromGregorian 2026 1 1) (secondsToDiffTime 200)

rec :: SessionId -> SessionId -> T.Text
    -> AgentState -> Int -> UTCTime -> AgentRecord
rec p c agent st depth started = AgentRecord
  { arAgent         = agent
  , arParentSession = p
  , arChildSession  = c
  , arProvider      = Just "test"
  , arModel         = Just "m"
  , arDepth         = depth
  , arStartedAt     = started
  , arEndedAt       = Nothing
  , arState         = st
  , arCause         = Nothing
  , arActivity      = Nothing
  , arGoal          = Just "some goal"
  , arContext       = Nothing
  , arNotify        = Nothing
  }

-- | A record with no goal, as one written before goal capture would be.
recNoGoal :: SessionId -> SessionId -> T.Text -> AgentState -> Int -> UTCTime
          -> AgentRecord
recNoGoal p c agent st depth started =
  (rec p c agent st depth started) { arGoal = Nothing, arContext = Nothing }

-- | Seed a child directory with an agent.json and a conversation file.
seedChild :: SealPaths -> SessionId
          -> SessionId -> AgentRecord -> IO FilePath
seedChild paths p c r = do
  d <- seedChildDir paths p c
  writeFile (d </> "conversation.jsonl") ""
  writeAgentRecord d r
  pure d

seedChildDir :: SealPaths -> SessionId
              -> SessionId -> IO FilePath
seedChildDir paths p c = do
  pdir <- parentDir paths p
  let d = pdir </> "agents" </> T.unpack (sessionIdText c)
  createDirectoryIfMissing True d
  pure d

-- | Where a parent's directory is, for the fixture. Resolved the same way
-- production does, so seeding a grandchild under a nested parent exercises the
-- real path rather than a re-implemented one. 'locateSession' accepts only a
-- directory that holds a session, so the fixture gives each one a conversation
-- file.
parentDir :: SealPaths -> SessionId -> IO FilePath
parentDir paths p = do
  let top = rootDir paths </> T.unpack (sessionIdText p)
  createDirectoryIfMissing True top
  writeFile (top </> "conversation.jsonl") ""
  loc <- locateSession paths p
  pure $ case loc of
    Located d -> d
    _         -> top

-- | A top-level session with a session.json, for the route tests.
seedTopSession :: SealPaths -> SessionId -> IO ()
seedTopSession paths sid = do
  let d = rootDir paths </> T.unpack (sessionIdText sid)
  createDirectoryIfMissing True d
  writeFile (d </> "session.json")
    "{\"id\":\"x\",\"provider\":\"p\",\"model\":\"m\",\"created_at\":\"2026-01-01T00:00:00Z\",\"last_active\":\"2026-01-01T00:00:00Z\"}"
  writeFile (d </> "conversation.jsonl") ""

