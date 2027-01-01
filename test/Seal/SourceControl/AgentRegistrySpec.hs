{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}
module Seal.SourceControl.AgentRegistrySpec (spec) where

import Control.Exception (try)
import Data.Map.Strict qualified as Map
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Signals (sigTERM, signalProcess)
import System.Process (readCreateProcessWithExitCode, proc)
import Test.Hspec
import Text.Read (readMaybe)

import Seal.SourceControl.AgentRegistry
import Seal.TestHelpers.SshAgentGuard (waitPidGone)
import Seal.Tools.Ssh.Agent (SshAgentEnv (..))

spec :: Spec
spec = describe "Seal.SourceControl.AgentRegistry" $ do
  describe "persist + load round-trip" $ do
    it "saves and reloads an agent entry" $
      withSystemTempDirectory "seal-agentreg" $ \dir -> do
        h <- mkAgentRegistryHandle dir
        let env = SshAgentEnv { saeAuthSock = "/tmp/agent-123", saeAgentPid = "12345" }
        arUpsert h "repo-key-A" env
        loaded <- arLoad h
        loaded `shouldBe` Map.fromList [("repo-key-A", env)]

    it "absent dir loads as empty" $
      withSystemTempDirectory "seal-agentreg" $ \dir -> do
        h <- mkAgentRegistryHandle dir
        loaded <- arLoad h
        loaded `shouldBe` Map.empty

    it "overwrites an existing entry on re-upsert" $
      withSystemTempDirectory "seal-agentreg" $ \dir -> do
        h <- mkAgentRegistryHandle dir
        let env1 = SshAgentEnv { saeAuthSock = "/tmp/agent-1", saeAgentPid = "111" }
            env2 = SshAgentEnv { saeAuthSock = "/tmp/agent-2", saeAgentPid = "222" }
        arUpsert h "repo-key-A" env1
        arUpsert h "repo-key-A" env2
        loaded <- arLoad h
        loaded `shouldBe` Map.fromList [("repo-key-A", env2)]

    it "removes an entry" $
      withSystemTempDirectory "seal-agentreg" $ \dir -> do
        h <- mkAgentRegistryHandle dir
        let env = SshAgentEnv { saeAuthSock = "/tmp/agent-1", saeAgentPid = "111" }
        arUpsert h "repo-key-A" env
        arRemove h "repo-key-A"
        loaded <- arLoad h
        loaded `shouldBe` Map.empty

  describe "probe (liveness check)" $ do
    it "reports Dead for a non-existent socket" $ do
      let env = SshAgentEnv { saeAuthSock = "/tmp/nonexistent-sock-xyz", saeAgentPid = "99999" }
      status <- probeAgent env
      status `shouldBe` AgentDead

    it "reports Alive for a real running ssh-agent" $ do
        (_ec, out, _err) <- readCreateProcessWithExitCode (proc "ssh-agent" ["-s"]) ""
        case parseAgentEnv out of
          Nothing -> pendingWith "ssh-agent not available or unparseable in this env"
          Just env -> do
            status <- probeAgent env
            status `shouldBe` AgentAlive
            case readMaybe @Int (saeAgentPid env) of
              Nothing -> pure ()
              Just pid -> do
                _ <- try @IOError (signalProcess sigTERM (fromIntegral pid))
                gone <- waitPidGone pid
                gone `shouldBe` True

  describe "probeAndSweep" $ do
    it "removes dead entries and keeps alive ones" $
      withSystemTempDirectory "seal-agentreg" $ \dir -> do
        h <- mkAgentRegistryHandle dir
        let deadEnv = SshAgentEnv { saeAuthSock = "/tmp/nonexistent-sock-xyz", saeAgentPid = "99999" }
        arUpsert h "dead-key" deadEnv
        (_ec, out, _err) <- readCreateProcessWithExitCode (proc "ssh-agent" ["-s"]) ""
        case parseAgentEnv out of
          Nothing -> pendingWith "ssh-agent not available or unparseable in this env"
          Just aliveEnv -> do
            arUpsert h "alive-key" aliveEnv
            arProbeAndSweep h
            loaded <- arLoad h
            Map.lookup "dead-key" loaded `shouldBe` Nothing
            Map.lookup "alive-key" loaded `shouldBe` Just aliveEnv
            case readMaybe @Int (saeAgentPid aliveEnv) of
              Nothing -> pure ()
              Just pid -> do
                _ <- try @IOError (signalProcess sigTERM (fromIntegral pid))
                gone <- waitPidGone pid
                gone `shouldBe` True

  describe "reuse-on-restart (the core invariant)" $ do
    it "a second handle reuses the persisted agent (no new agent needed)" $
      withSystemTempDirectory "seal-agentreg" $ \dir -> do
        let env = SshAgentEnv { saeAuthSock = "/tmp/agent-reuse", saeAgentPid = "44444" }
        h1 <- mkAgentRegistryHandle dir
        arUpsert h1 "repo-key-X" env
        h2 <- mkAgentRegistryHandle dir
        loaded <- arLoad h2
        loaded `shouldBe` Map.fromList [("repo-key-X", env)]