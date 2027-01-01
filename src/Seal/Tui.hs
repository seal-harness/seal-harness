{-# LANGUAGE OverloadedStrings #-}
module Seal.Tui (runTui) where

import Control.Monad (forM_)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Maybe (fromMaybe)
import qualified Data.Text as T

import Network.HTTP.Client.TLS (newTlsManager)

import Seal.Channel.Cli (Backends (..), newBackends, runCliTui)
import Seal.Logging.Logger (SealLogger)
import Seal.Command.Channel
  ( ChannelRuntime (..), channelCommandSpec, mkRealSignalCli
  , mkRealTelegramBotApi, mkRealVaultStore )
import Seal.Command.New (NewDeps (..), newCommandSpec)
import Seal.Command.Provider (ProviderRuntime (..))
import Seal.Command.Model (mkModelTranscriptWriter)
import Seal.Command.Stop (mkStopTranscriptWriter)
import Seal.Command.Registry (CoreCommandDeps (..), coreCommandSpecs)
import Seal.Command.Spec (mkRegistry)
import Seal.Command.Tab (noTabCloseNotifier)
import Seal.Config.File (RuntimeConfig (..), defaultRuntimeConfig, loadRuntimeConfig)
import Seal.Providers.OllamaReadinessProbe
  ( mkOllamaProbes, defaultProbesConfig, oprReadiness )
import Seal.Config.Migrate (migrateSecurityConfig)
import Seal.Config.Templates (ensureConfigTemplates)
import Seal.Config.Machines (resolveRegistryForSecurity)
import Seal.Config.Security (SecurityConfig (..), defaultSecurityConfig, loadSecurityConfig)
import Seal.Config.Paths
  ( SealPaths (..)
  , auditDir
  , configFilePath
  , ensureSealDirs
  , getSealPaths
  , reposFilePath
  , sshAgentsDir
  , securityFilePath
  , vaultFilePath
  )
import Seal.Git.Repo (ensureConfigRepo, openConfigRepo, gitShortHead)
import Seal.Audit.Log (fileAuditSinkWithGit, setAuditLogger)
import Seal.Handles.AskReply (newAskReplyStore)
import Seal.Ingest (emptyChain)
import Seal.Security.Policy (AutonomyLevel)
import Seal.Security.Vault (VaultConfig (..), VaultHandle, openVault)
import Seal.SourceControl.AgentRegistry (mkAgentRegistryHandle, arProbeAndSweep)
import Seal.SourceControl.Registry (mkRepoRegistryHandle)
import Seal.Session.Lock (newSessionLocks)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (SessionRuntime (..), initSession)
import Seal.Tabs (newTabsHandle, insertTabH)
import Seal.Tabs.Types (TabRef (..))
import Seal.Handles.Tab (TabKind (..))
import Seal.Tools.Exec.Abort (newSessionAbortRegistry)
import Seal.ISA.RepeatDetect (newSessionRepeatRegistry)
import Seal.Memory.EngramBackend (resolveEmbeddingBackend)
import Seal.Vault.Backend (parseUnlockMode, resolveEncryptor)
import Seal.Vault.Commands (VaultRuntime (..))
import Seal.Harness.Registry (newHarnessRegistry)
import Seal.Harness.Tmux (mkRealTmuxRunner)

tryOpenVault :: SealPaths -> SecurityConfig -> IO (Maybe VaultHandle)
tryOpenVault paths cfg =
  case (scVaultRecipient cfg, scVaultIdentity cfg) of
    (Just _, Just _) ->
      resolveEncryptor cfg >>= \case
        Left err -> do
          putStrLn ("Warning: vault not available: " <> show err)
          pure Nothing
        Right enc -> do
          let vcfg = VaultConfig
                { vcPath    = maybe (vaultFilePath paths) T.unpack
                                    (scVaultPath cfg)
                , vcKeyType = fromMaybe "x25519" (scVaultKeyType cfg)
                , vcUnlock  = parseUnlockMode (scVaultUnlock cfg)
                }
          Just <$> openVault vcfg enc
    _ -> pure Nothing

runTui :: AutonomyLevel -> SealLogger -> IO ()
runTui autonomy logger = do
  paths <- getSealPaths
  ensureSealDirs paths
  migrateSecurityConfig paths
  (createdTemplates, templateWarnings) <- ensureConfigTemplates paths
  forM_ createdTemplates $ \fp ->
    putStrLn ("Wrote a documented config template at " <> fp)
  forM_ templateWarnings $ \w -> putStrLn ("Warning: " <> T.unpack w)
  let cfgPath = configFilePath paths
  cfg <- loadRuntimeConfig cfgPath >>= \case
    Left err -> do
      putStrLn ("Warning: could not load config: " <> T.unpack err)
      pure defaultRuntimeConfig
    Right c  -> pure c
  secCfg <- loadSecurityConfig (securityFilePath paths) >>= \case
    Left err -> do
      putStrLn ("Warning: could not load security config: " <> T.unpack err)
      pure defaultSecurityConfig
    Right c  -> pure c
  mHandle <- tryOpenVault paths secCfg
  ref     <- newIORef mHandle
  let rt = VaultRuntime
            { vrPaths      = paths
            , vrConfigPath = cfgPath
            , vrHandleRef  = ref
            }
  mgr <- newTlsManager
  callCounter <- newIORef 0
  probes <- mkOllamaProbes
    (defaultProbesConfig mgr (loadRuntimeConfig cfgPath >>= \case
        Left _  -> pure defaultRuntimeConfig
        Right c -> pure c))
  let pr = ProviderRuntime
            { prConfigPath  = cfgPath
            , prVault       = rt
            , prManager     = mgr
            , prCallCounter = callCounter
            , prOllamaReadiness = oprReadiness probes
            }
  let cfgRoot = spConfig paths
  ensureConfigRepo cfgRoot
  let repo = openConfigRepo cfgRoot
  setAuditLogger (fileAuditSinkWithGit (auditDir paths) (gitShortHead repo))
  embedding <- resolveEmbeddingBackend (rcEmbedding cfg) (spHome paths)
  backends <- newBackends paths repo embedding
  tabsH   <- newTabsHandle
  cli <- mkRealSignalCli
  tgApi <- mkRealTelegramBotApi
  vaultStore <- mkRealVaultStore mHandle
  let channelRt = ChannelRuntime { crConfigPath = cfgPath, crSignalCli = cli
                                 , crTelegramBotApi = tgApi
                                 , crVaultStore = vaultStore }
  sessionMeta <- initSession paths cfg (bAgentDefs backends) Nothing
  activeRef   <- newIORef sessionMeta
  let sr = SessionRuntime
             { srPaths      = paths
             , srConfigPath = cfgPath
             , srActive     = activeRef
             }
  askReply <- newAskReplyStore 0
  repoReg <- mkRepoRegistryHandle (reposFilePath paths)
  agentRegH <- mkAgentRegistryHandle (sshAgentsDir paths)
  arProbeAndSweep agentRegH
  abortReg <- newSessionAbortRegistry
  repeatReg <- newSessionRepeatRegistry
  locks <- newSessionLocks
  let newDeps = NewDeps
        { ndPaths = paths
        , ndCfg = pure cfg
        , ndAgentDefs = backends
        , ndChannelLabel = "cli"
        , ndOldMeta = readIORef activeRef
        , ndInsertTab = \_caps newMeta -> do
            oldMeta <- readIORef activeRef
            let oldSid = smId oldMeta
            _ <- insertTabH tabsH (BoundSession (smId newMeta)) KindProvider Nothing
            writeIORef activeRef newMeta
            pure oldSid
        , ndSetupRepo = Nothing
        , ndRepoReg = Just repoReg
        , ndMachines =
            resolveRegistryForSecurity paths secCfg
        }
  let coreDeps = CoreCommandDeps
        { ccdVault       = rt
        , ccdProvider    = pr
        , ccdSession     = sr
        , ccdAgentDefs   = bAgentDefs backends
        , ccdCfgPath     = cfgPath
        , ccdPaths       = paths
        , ccdTabs        = tabsH
        , ccdTabCloseNotifier = noTabCloseNotifier
        , ccdAbortReg    = abortReg
        , ccdRunRecords  = bRunRecords backends
        , ccdStopWriter  = mkStopTranscriptWriter paths locks Nothing
        , ccdModelWriter = mkModelTranscriptWriter paths locks Nothing
        , ccdRepoReg     = repoReg
        , ccdRepoSeam    = Nothing
        }
      registry = mkRegistry
        ( coreCommandSpecs coreDeps
          <> [ channelCommandSpec channelRt
             , newCommandSpec newDeps
             ]
        )
  harnessReg <- newHarnessRegistry
  tmuxRunner <- mkRealTmuxRunner
  runCliTui paths rt repoReg agentRegH pr sr registry emptyChain backends tabsH autonomy askReply logger harnessReg tmuxRunner abortReg repeatReg locks
