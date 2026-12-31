{-# LANGUAGE OverloadedStrings #-}
-- | Shared test helper for a stubbed 'CloneDeps' used by non-Git opcode
-- tests that don't exercise Git credential resolution.
module Seal.TestHelpers.FixtureRepo
  ( stubCloneDeps
  ) where

import Data.IORef (newIORef)

import Seal.SourceControl.AgentRegistry (mkAgentRegistryHandle)
import Seal.SourceControl.Clone (CloneDeps (..))
import Seal.SourceControl.GithubKeys (pinnedGithubKnownHosts)
import Seal.TestHelpers.FakeRegistry (fakeRepoRegistryHandle)
import Seal.TestHelpers.FakeVault (makeFakeVaultRuntime)
import Seal.Tools.Ssh.Agent (SshAgentEnv (..), mkFakeSshAgentHandle)

-- | A stub 'CloneDeps' for parity tests that don't exercise Git credential
-- resolution (non-Git opcodes). All fields are stubbed via the existing
-- test helpers.
stubCloneDeps :: IO CloneDeps
stubCloneDeps = do
  vault <- makeFakeVaultRuntime []
  agentRef <- newIORef []
  agentReg <- mkAgentRegistryHandle "/tmp/seal-test-agent-reg-unused"
  let agent = mkFakeSshAgentHandle agentRef
        (SshAgentEnv "/tmp/seal-fake-sock" "0")
  pure CloneDeps
    { cdVault = vault
    , cdRepoReg = fakeRepoRegistryHandle
    , cdSshAgent = agent
    , cdAgentRegistry = agentReg
    , cdPinnedKnownHosts = pinnedGithubKnownHosts
    , cdKeyfilesDir = "/tmp/seal-test-keyfiles-unused"
    , cdIsRemote = False
    }
