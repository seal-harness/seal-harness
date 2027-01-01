{-# LANGUAGE OverloadedStrings #-}
-- The durable per-child record: what a sub-agent was asked to do, where it
-- ran, and how it ended, written beside its transcript so the answer survives
-- the gateway process.
--
-- Before this record, every one of those facts lived only in the in-memory
-- runtime: after a restart a finished sub-agent was indistinguishable from one
-- that never ran, and a successful delegation read as a failure.
module Seal.Agent.Runtime.AgentRecordSpec (spec) where

import Data.Time (UTCTime (..), fromGregorian)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Agent.Runtime.AgentRecord
  ( AgentRecord (..), AgentState (..), Activity (..), readAgentRecord, writeAgentRecord
  , readPeer, settleRunRecord )
import Seal.Config.Paths (SealPaths (..), agentSessionDir, sessionDir)
import Seal.Core.Types (mkSessionId)
import Seal.Agent.Runtime.Delegation (ChildStatus (..), ChildExitReason (..))

spec :: Spec
spec = describe "the durable agent record" $ do

  it "round-trips through disk" $
    withSystemTempDirectory "seal-agent-record" $ \tmp -> do
      let paths  = mkPaths tmp
          parent = sidOf "20260703-100000-001"
          child  = sidOf "20260703-100000-002"
          dir    = agentSessionDir paths parent child
          rec    = runningRecord parent child
      writeAgentRecord dir rec
      readAgentRecord dir `shouldReturn` Just rec

  it "records a spawn state before anything has run" $
    withSystemTempDirectory "seal-agent-record" $ \tmp -> do
      let paths  = mkPaths tmp
          parent = sidOf "20260703-100000-003"
          child  = sidOf "20260703-100000-004"
          dir    = agentSessionDir paths parent child
      writeAgentRecord dir (runningRecord parent child)
      Just rec <- readAgentRecord dir
      -- The spawn write is what makes a child that fails before its first turn
      -- visible at all: the provider-resolution failure path returns before
      -- anything else is written.
      arState rec `shouldBe` AgentRunning
      arAgent rec `shouldBe` "seal-researcher"
      arParentSession rec `shouldBe` parent

  it "settles to done with an end time and no cause" $
    withSystemTempDirectory "seal-agent-record" $ \tmp -> do
      let paths  = mkPaths tmp
          parent = sidOf "20260703-100000-005"
          child  = sidOf "20260703-100000-006"
          dir    = agentSessionDir paths parent child
          rec    = (runningRecord parent child)
                     { arState = AgentDone, arEndedAt = Just later, arActivity = Nothing }
      writeAgentRecord dir rec
      Just out <- readAgentRecord dir
      arState out `shouldBe` AgentDone
      arEndedAt out `shouldBe` Just later
      arCause out `shouldBe` Nothing

  it "keeps a named cause when it failed" $
    withSystemTempDirectory "seal-agent-record" $ \tmp -> do
      let paths  = mkPaths tmp
          parent = sidOf "20260703-100000-007"
          child  = sidOf "20260703-100000-008"
          dir    = agentSessionDir paths parent child
          rec    = (runningRecord parent child)
                     { arState = AgentFailed, arEndedAt = Just later
                     , arCause = Just "provider-timeout" }
      writeAgentRecord dir rec
      Just out <- readAgentRecord dir
      arState out `shouldBe` AgentFailed
      -- The closed vocabulary the turn-failure card already uses, never the
      -- exception text: an exception message can carry a vault value or a
      -- path under ~/.seal.
      arCause out `shouldBe` Just "provider-timeout"

  it "does not overwrite an end time already recorded" $
    withSystemTempDirectory "seal-agent-record" $ \tmp -> do
      let paths  = mkPaths tmp
          parent = sidOf "20260703-100000-009"
          child  = sidOf "20260703-100000-010"
          dir    = agentSessionDir paths parent child
          settled = (runningRecord parent child)
                      { arState = AgentDone, arEndedAt = Just later }
      writeAgentRecord dir settled
      -- A late write from another path must not un-settle a finished run.
      writeAgentRecord dir ((runningRecord parent child) { arState = AgentRunning })
      Just out <- readAgentRecord dir
      arState out `shouldBe` AgentDone
      arEndedAt out `shouldBe` Just later

  it "returns Nothing for a missing record rather than failing" $
    withSystemTempDirectory "seal-agent-record" $ \tmp -> do
      let paths  = mkPaths tmp
          parent = sidOf "20260703-100000-011"
          child  = sidOf "20260703-100000-012"
      readAgentRecord (agentSessionDir paths parent child) `shouldReturn` Nothing

  it "returns Nothing for a corrupt record rather than failing" $
    withSystemTempDirectory "seal-agent-record" $ \tmp -> do
      let paths  = mkPaths tmp
          parent = sidOf "20260703-100000-013"
          child  = sidOf "20260703-100000-014"
          dir    = agentSessionDir paths parent child
      createDirectoryIfMissing True dir
      writeFile (dir </> "agent.json") "{ this is not json"
      readAgentRecord dir `shouldReturn` Nothing

  it "writes the record where the transcript lives, so one resolution finds both" $
    withSystemTempDirectory "seal-agent-record" $ \tmp -> do
      let paths  = mkPaths tmp
          parent = sidOf "20260703-100000-015"
          child  = sidOf "20260703-100000-016"
          dir    = agentSessionDir paths parent child
      writeAgentRecord dir (runningRecord parent child)
      doesFileExist (dir </> "agent.json") `shouldReturn` True

  describe "arNotify (the peer notification flag)" $ do
    it "round-trips through disk" $
      withSystemTempDirectory "seal-agent-record-notify" $ \tmp -> do
        let paths  = mkPaths tmp
            parent = sidOf "20260703-100001-001"
            child  = sidOf "20260703-100001-002"
            dir    = agentSessionDir paths parent child
            rec    = (runningRecord parent child) { arNotify = Just True }
        writeAgentRecord dir rec
        Just back <- readAgentRecord dir
        back `shouldBe` rec
        arNotify back `shouldBe` Just True

    it "is Nothing (⇒ on) for a record written before the field existed" $
      withSystemTempDirectory "seal-agent-record-legacy" $ \tmp -> do
        let paths  = mkPaths tmp
            parent = sidOf "20260703-100001-003"
            child  = sidOf "20260703-100001-004"
            dir    = agentSessionDir paths parent child
        createDirectoryIfMissing True dir
        -- a record written by an older build: no "notify" key at all
        writeFile (dir </> "agent.json")
          "{\"agent\":\"a\",\"parentSession\":\"20260703-100001-003\",\"childSession\":\"20260703-100001-004\",\"depth\":1,\"startedAt\":\"2026-07-03T00:00:00Z\"}"
        m <- readAgentRecord dir
        fmap arNotify m `shouldBe` Just Nothing

    it "survives settleRunRecord" $
      withSystemTempDirectory "seal-agent-record-settle" $ \tmp -> do
        let paths  = mkPaths tmp
            parent = sidOf "20260703-100001-005"
            child  = sidOf "20260703-100001-006"
            dir    = agentSessionDir paths parent child
        writeAgentRecord dir ((runningRecord parent child) { arNotify = Just False })
        settleRunRecord dir CsCompleted CerCompleted
        Just out <- readAgentRecord dir
        arNotify out `shouldBe` Just False
        arState out `shouldBe` AgentDone

  describe "readPeer" $ do
    it "returns (spawner, notify) for a peer's record" $
      withSystemTempDirectory "seal-peer-read" $ \tmp -> do
        let paths  = mkPaths tmp
            origin = sidOf "20260703-100002-001"
            peer   = sidOf "20260703-100002-002"
            dir    = sessionDir paths peer
        createDirectoryIfMissing True dir
        writeAgentRecord dir ((runningRecord origin peer) { arNotify = Just False })
        readPeer paths peer `shouldReturn` Just (origin, False)

    it "defaults to on when the record carries no notify key" $
      withSystemTempDirectory "seal-peer-default" $ \tmp -> do
        let paths  = mkPaths tmp
            origin = sidOf "20260703-100002-003"
            peer   = sidOf "20260703-100002-004"
            dir    = sessionDir paths peer
        createDirectoryIfMissing True dir
        -- written by an older build: no "notify" key in the file at all
        writeFile (dir </> "agent.json")
          "{\"agent\":\"a\",\"parentSession\":\"20260703-100002-003\",\"childSession\":\"20260703-100002-004\",\"depth\":1,\"startedAt\":\"2026-07-03T00:00:00Z\"}"
        readPeer paths peer `shouldReturn` Just (origin, True)

    it "is Nothing for a nested child (its record is not at top level)" $
      withSystemTempDirectory "seal-peer-nested" $ \tmp -> do
        let paths  = mkPaths tmp
            parent = sidOf "20260703-100002-005"
            child  = sidOf "20260703-100002-006"
            dir    = agentSessionDir paths parent child
        createDirectoryIfMissing True dir
        writeAgentRecord dir (runningRecord parent child)
        readPeer paths child `shouldReturn` Nothing

    it "is Nothing for a session with no agent.json" $
      withSystemTempDirectory "seal-peer-missing" $ \tmp -> do
        let paths = mkPaths tmp
            sid   = sidOf "20260703-100002-007"
        readPeer paths sid `shouldReturn` Nothing

    it "is Nothing for a corrupt agent.json (no throw)" $
      withSystemTempDirectory "seal-peer-corrupt" $ \tmp -> do
        let paths = mkPaths tmp
            peer  = sidOf "20260703-100002-008"
            dir   = sessionDir paths peer
        createDirectoryIfMissing True dir
        writeFile (dir </> "agent.json") "{not json"
        readPeer paths peer `shouldReturn` Nothing

    it "is Nothing when the record carries an invalid session id (no throw)" $
      withSystemTempDirectory "seal-peer-badid" $ \tmp -> do
        let paths = mkPaths tmp
            peer  = sidOf "20260703-100002-009"
            dir   = sessionDir paths peer
        createDirectoryIfMissing True dir
        writeFile (dir </> "agent.json")
          "{\"agent\":\"a\",\"parentSession\":\"\",\"childSession\":\"x\",\"depth\":1,\"startedAt\":\"2026-07-03T00:00:00Z\"}"
        readPeer paths peer `shouldReturn` Nothing

  where
    mkPaths root =
      SealPaths root (root </> "config") (root </> "state") (root </> "keys") (root </> "cache")

    sidOf t = either (error . show) id (mkSessionId t)

    later = UTCTime (fromGregorian 2026 7 3) 3600

    runningRecord parent child = AgentRecord
      { arAgent = "seal-researcher"
      , arParentSession = parent
      , arChildSession = child
      , arProvider = Just "ollama-cloud"
      , arModel = Just "glm-5"
      , arDepth = 1
      , arStartedAt = UTCTime (fromGregorian 2026 7 3) 0
      , arEndedAt = Nothing
      , arState = AgentRunning
      , arCause = Nothing
      , arActivity = Just (Activity "SHELL_EXEC" "rg \"listProviderModels\"")
      , arGoal = Just "find the tests"
      , arContext = Nothing
      , arNotify = Nothing
      }
