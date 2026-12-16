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
  ( AgentRecord (..), AgentState (..), Activity (..), readAgentRecord, writeAgentRecord )
import Seal.Config.Paths (SealPaths (..), agentSessionDir)
import Seal.Core.Types (mkSessionId)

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
      }
