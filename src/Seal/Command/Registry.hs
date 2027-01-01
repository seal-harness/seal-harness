module Seal.Command.Registry
  ( CoreCommandDeps (..)
  , coreCommandSpecs
  , mintTabSession
  ) where

import Seal.Agent.Def.Backend (AgentDefBackend)
import Seal.Command.Agent (agentCommandSpec)
import Seal.Command.Model (ModelTranscriptWriter, modelCommandSpec)
import Seal.Command.Provider (ProviderRuntime, providerCommandSpec)
import Seal.Command.Repo (RepoTestSeam, repoCommandSpec)
import Seal.Command.Session (sessionCommandSpec)
import Seal.Command.Spec (CommandSpec)
import Seal.Command.Stop (StopTranscriptWriter, stopCommandSpec)
import Seal.Command.Tab (TabCloseNotifier, tabCommandSpec, terseGrammarSpec)
import Seal.Config.Paths (SealPaths)
import Data.Either (fromRight)
import Seal.Config.File (RuntimeConfig, defaultRuntimeConfig, loadRuntimeConfig)
import Data.Text (Text)
import Seal.Session.Meta (SessionMeta)
import Seal.Config.Machines (MachineName)
import Seal.Session.Store (SessionRuntime, initSessionMeta)
import Seal.SourceControl.Registry (RepoRegistryHandle)
import Seal.Tabs (TabsHandle)
import Seal.Tools.Exec.Abort (SessionAbortRegistry)
import Seal.Agent.Runtime.RunRecord (RunRecordRegistry)
import Seal.Vault.Commands (VaultRuntime, vaultCommandSpec)

data CoreCommandDeps = CoreCommandDeps
  { ccdVault       :: VaultRuntime
  , ccdProvider    :: ProviderRuntime
  , ccdSession     :: SessionRuntime
  , ccdAgentDefs   :: AgentDefBackend
  , ccdCfgPath     :: FilePath
  , ccdPaths       :: SealPaths
  , ccdTabs        :: TabsHandle
  , ccdTabCloseNotifier :: TabCloseNotifier
  , ccdAbortReg    :: SessionAbortRegistry
  , ccdRunRecords  :: RunRecordRegistry
  , ccdStopWriter  :: StopTranscriptWriter
  , ccdModelWriter :: ModelTranscriptWriter
  , ccdRepoReg     :: RepoRegistryHandle
  , ccdRepoSeam    :: Maybe RepoTestSeam
  }

coreCommandSpecs :: CoreCommandDeps -> [CommandSpec]
coreCommandSpecs d =
  [ vaultCommandSpec (ccdVault d)
  , providerCommandSpec (ccdProvider d)
  , sessionCommandSpec (ccdSession d)
  , modelCommandSpec (ccdProvider d) (ccdSession d) (ccdModelWriter d)
  , agentCommandSpec (ccdAgentDefs d) (ccdCfgPath d)
  , tabCommandSpec (ccdPaths d) (ccdTabs d) (ccdTabCloseNotifier d)
      (mintTabSession (ccdPaths d) (loadRuntimeConfig (ccdCfgPath d)) (ccdAgentDefs d) Nothing)
  , stopCommandSpec (ccdAbortReg d) (ccdRunRecords d) (ccdSession d) (ccdStopWriter d)
  , terseGrammarSpec
  ]
  <> [ repoCommandSpec (ccdRepoReg d) seam | Just seam <- [ccdRepoSeam d] ]

mintTabSession
  :: SealPaths -> IO (Either Text RuntimeConfig) -> AgentDefBackend
  -> Maybe MachineName -> IO SessionMeta
mintTabSession paths loadCfg backend mMachine = do
  eCfg <- loadCfg
  initSessionMeta paths (fromRight defaultRuntimeConfig eCfg) backend mMachine
