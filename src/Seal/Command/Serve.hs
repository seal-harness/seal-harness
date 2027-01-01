{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Command.Serve
  ( runServeMain
  , gatewayManager
  ) where

import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.MVar (withMVar)
import Control.Exception (SomeException, catch, try)
import Control.Monad (when, filterM, void, forever)
import Data.Foldable (for_, forM_)
import Data.Either (fromRight)
import Data.ByteString qualified as BS
import Data.Map.Strict qualified as Map
import GHC.Clock (getMonotonicTimeNSec)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.Maybe (catMaybes, fromMaybe, isNothing)
import Data.Time (getCurrentTime)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.X509.CertificateStore
  (CertificateStore, listCertificates, makeCertificateStore, readCertificateStore)
import Data.Set qualified as Set
import Network.Connection (TLSSettings (..))
import Network.HTTP.Client
  ( Manager, ManagerSettings (..), Request (..), defaultManagerSettings
  , newManager )
import Network.HTTP.Client.TLS
  ( mkManagerSettings, newTlsManager, tlsManagerSettings )
import Network.TLS (ClientParams (..), Shared (..), defaultParamsClient)
import System.Directory (doesFileExist)
import System.IO (hIsTerminalDevice, stderr)
import System.Posix.Process (getParentProcessID, getProcessGroupID, getProcessID)
import System.Posix.Unistd (getSystemID, nodeName)
import System.X509 (getSystemCertificateStore)

import Katip (Severity (..), ls)

import qualified Seal.Signal.Config
import qualified Seal.Telegram.Config
import qualified Data.Text.Encoding as TE
import Seal.Channels.Chat.Loop
  ( ChatChannelConfig (cccStartWs), runChatChannel, defaultChatChannelConfig
  , WatchState, newPersistingWatchState, seedWatchState )
import Seal.Channels.Chat.Types qualified as ChatTypes
  (GatewayConfig (..), mkGatewayConfig)
import Seal.Channels.Chat.WsClient qualified as ChatWs (startWsClient)
import Seal.Channels.Chat.Signal as ChatSignal
  (withSignalChatChannel, mkRealSignalChatTransportWith, signalCliDefault)
import Seal.Channels.Chat.Telegram as ChatTelegram
  (withTelegramChatChannel, mkRealTelegramChatTransport, tgSetCommandsViaApi,
   telegramApiOrigin)
import Seal.Channels.Chat.TelegramCommands (registerWithRetry)
import Seal.Channels.Chat.HttpClient qualified as ChatHttp
import Seal.Channels.Chat.WatchPersist (saveWatchMap, loadWatchMap)
import Seal.Channels.Config
import Seal.Core.ChannelKind (ChannelKind (..))

import Seal.Agent.Runtime.Registry (AgentRuntime, hasRunningChildren, isRunningPeer)
import Seal.Channel.Cli (Backends (..), newBackends, resolveSessionProvider)
import Seal.Session.Lock (sessionTurnInFlight)
import Seal.Channels.Cursor
  ( newPersistingCursorStore, seedCursorStore )
import Seal.Channels.Cursor.Persist (loadCursorMap)
import Seal.Channels.Loop (ChannelDeps (..), newChannelDeps, mkTabCloseNotifier)
import Seal.Command.Call (callCommandSpec)
import Seal.Command.Skill (skillCommandSpec)
import Seal.Core.Types (OpName (..), mkSessionId, sessionIdText)
import Seal.ISA.Dispatch (DispatchError (OpNotFound))
import Seal.Command.New (NewDeps (..), newCommandSpec)
import Seal.Command.Provider (ProviderRuntime (..))
import Seal.Command.Model (mkModelTranscriptWriter)
import Seal.Command.Registry (CoreCommandDeps (..), coreCommandSpecs)
import Seal.Command.Repo (RepoTestSeam (..))
import Seal.Command.Shutdown (handleServeInterrupt, installSigtermReporter)
import Seal.Command.Stop (mkStopTranscriptWriter)
import Seal.Command.Spec (mkRegistry)
import Seal.Gateway.Attachments (newAttachmentStore)
import Seal.Gateway.Send
  ( SendDeps (..), handleSend, handleSetupRepo, mkHostKeyAdoptionWeb
  , newSessionWakeMutex )
import Seal.Tools.Exec.HostKeyAdoption.Internal (newAdoptionState)
import Seal.Logging.Logger (SealLogger, logIO)
import Seal.Config.File (RuntimeConfig (..), defaultRuntimeConfig, loadRuntimeConfig, resolveContextThreshold)
import Seal.Config.Migrate (migrateSecurityConfig)
import Seal.Config.Templates (ensureConfigTemplates)
import Seal.Config.BootPlan
  ( BindCoordinates (..), BootPlan (bpOrigin, bpMintGrant), bootPlan, bootRefusalMessage, preflight )
import Seal.Security.EnrollmentGrant (GrantSource (..))
import Seal.Config.Security
  ( AccessControlFileConfig (..), SecurityConfig (..), UntrustedExecFileConfig (..)
  , LocalExecutionRefusal (..), allowLocalhostFromSecurity, gatewayConfigFromSecurity
  , loadSecurityConfig, updateAllowLocalhostSection )
#if defined(REMOTE_ONLY_UNTRUSTED)
import Seal.Config.Security (untrustedExecConfigFromSecurity)
import Seal.Tools.Exec.Untrusted (enforceRemoteOnly)
#endif
import Seal.Config.Machines
  ( MachineTarget (..), resolveRegistryForSecurity )
import Seal.Tools.Exec.Machine (resolveRegistryTarget)
import Seal.Config.Paths (SealPaths (..), auditDir, configFilePath, cursorMapPath, ensureSealDirs, getSealPaths, repoKeysDir, reposFilePath, securityFilePath, serveLockPath, sessionMetaPath, sessionsRoot, sshAgentsDir, tabListPath, tlsCertPath, tlsKeyPath, vaultFilePath, watchMapPath)
import Seal.Security.DaemonLock (ServeLock, acquireServeLock)
import Seal.Gateway.AccessControl
  ( NewAccess (..), accessControlCredentialCount, accessControlMode
  , newAccessControlHandle, printAccessControlBannerTo )
import Seal.Gateway.API (ApiDeps (..))
import Seal.Gateway.PreviewToken (newPreviewOrigin)
import Seal.Gateway.SitePreviewOrigin (runPreviewOrigin)
import Seal.Gateway.MachineKeys
  ( machineKeysLock, recoverPendingMachineKeyPromotions, sweepPendingMachineKeys )
import Seal.Gateway.ProviderIcon (newIconCache)
import Seal.Gateway.ToolResultPreview (newPartCache)
import Seal.Gateway.Config
  ( GatewayConfig (..), gatewayHostError
  , gatewayHostResolutionError, hostResolves, tlsConfigError, tlsEnabled, tlsOriginError
  , effectiveTlsPaths )
import Seal.Tools.Exec.FileExplorer (mkLocalFileExplorer, mkRemoteFileExplorer)
import Seal.Tools.Exec.Remote (mkRealRemoteRunner)
import Seal.Gateway.Server (runGateway)
import Seal.Providers.OllamaReadinessProbe
  ( ProbesConfig (..), mkOllamaProbes, defaultProbesConfig, defaultTtlMicro, oprReadiness, oprRefresh )
import Seal.Gateway.Setup (SetupDeps (..))

import Seal.Gateway.Broadcast (announceAgentWrites, announceAudited, announceCronWrites, broadcastChanged, restoreFailedLastTurns, restoreOpenQuestions)
import Seal.Gateway.Stream (StreamGuard (..), StreamHealth (..))
import Seal.Gateway.StreamBroker (newStreamBroker, reconcileStaleThinking, subscriberCount)
import Seal.Gateway.Types.Stream (ChangedArea (..))
import Seal.Audit.Log (AuditSink (..), fileAuditSinkWithGit, setAuditLogger)
import Seal.Git.Repo (ensureConfigRepo, openConfigRepo, gitShortHead)
import Seal.Harness.Registry (newHarnessRegistry)
import Seal.Harness.Tmux (mkRealTmuxRunner)
import Seal.Handles.AskReply (newApprovalCache, newAskReplyStore)
import Seal.Handles.Tab (mkTabIndex, TabKind(..))
import Seal.Ingest (emptyChain)
import Seal.Providers.ListedModels (newListedModels)
import Seal.Providers.Registry (configuredProviders, resolveProviderByName)
import Seal.Security.Adoption (ConsentChannel (..))
import Seal.Security.Policy (AutonomyLevel)
import Seal.Security.Vault.Age (VaultError (..))
import Seal.Security.AccessControl (originHostOf)
import Seal.Security.TlsCert
  ( TlsCertOutcome (..), certificateExpiryWarning, ensureCertificateAt
  , ensureGeneratedCertificate, generatedCertificateTrustHint
  , localAddressNames, sanHostsFor, sanInputsFor )
import Seal.Security.Vault (VaultConfig (..), VaultHandle (..), openVault)
import qualified Seal.SourceControl.Clone as Clone
import Seal.SourceControl.Clone (lsRemoteRepo)
import Seal.SourceControl.AccessCheck
  ( AccessCheckDeps (..), accessLogLine, branchesLogLine, checkRepoAccess, httpProbeSend, listRepoBranches
  , newSingleFlight, singleFlight )
import Seal.SourceControl.Repo (SourceRepo (srId))
import Seal.SourceControl.GithubKeys (pinnedGithubKnownHosts)
import Seal.Session.AgentMetaCache
  ( agentMetaCacheDir, gcAgentMetaCache, agentMetaCacheKeepN )
import Seal.SourceControl.AgentRegistry (AgentRegistryHandle, mkAgentRegistryHandle, arProbeAndSweep)
import Seal.SourceControl.Registry (RepoRegistryHandle, mkRepoRegistryHandle)
import Seal.Tools.Ssh.Agent (mkRealSshAgentHandle)
import Seal.Session.Store (SessionRuntime (..), initSessionMeta, newSession, resolveDefaultAgent, defaultSessionSelection)
import Seal.Session.Workdir (mkVaultArmedRunner)
import Seal.Tabs (newPersistingTabsHandle, insertTabH, seedTabsHandle, ensureTabUnlessClosed)
import Seal.Transcript.LastTurn (sessionsWithFailedLastTurn)
import Seal.Transcript.OpenQuestion (sessionsWaitingForAnswer)
import Seal.Tabs.Persist (loadTabList)
import Seal.Text.LineFile (maxScanBytes)
import Seal.Tabs.Types (Tab (..), TabList (..), TabRef (..))
import Seal.Session.Meta (SessionMeta (..))
import Seal.Memory.EngramBackend (resolveEmbeddingBackend)
import Seal.Vault.Backend (parseUnlockMode, resolveEncryptor)
import Seal.Vault.Provision (defaultProvisionDeps)
import Seal.Vault.Commands (VaultRuntime (..))
import Seal.Web.UiState (newUiStateHandle)
import Seal.Cron.Scheduler (CronScheduler (..), startCronScheduler, defaultTickInterval, defaultMaxConcurrent, applyRunOutcome, checkAutoDisable, reconcileStaleRuns)
import Seal.Cron.Types (CronJob (..), computeNextFire)
import Seal.Cron.Store (CronStore (..))
import Seal.Transcript.InFlight (repairInterruptedTurns)
import Seal.Gateway.Health
  ( HealthDeps (..), HealthSources (..), ProviderOutcome (..), announceHealthIfChanged, newHealthNotifier
  , providerOutcomeOf, vaultHeld )
import Seal.Transcript.TurnFailure (TurnFailure (..))
import Seal.Core.TurnEngine (TurnFailureNotice (..))
import Seal.ISA.Ops.Cron (CronFireDelegate)
import Seal.Agent.Def.Types (mkAgentDefId)
import Control.Concurrent.STM (atomically, newTVarIO, readTVarIO, writeTVar)

runServeMain :: AutonomyLevel -> Maybe FilePath -> Bool -> SealLogger -> IO ()
runServeMain autonomy mCliStaticDir noEnrollToken logger = do
  runtimeRef <- newIORef Nothing
  pid <- getProcessID
  pgid <- getProcessGroupID
  ppid <- getParentProcessID
  logIO logger DebugS
    (ls ("[serve] pid=" <> T.pack (show (fromIntegral pid :: Int))
         <> " pgid=" <> T.pack (show (fromIntegral pgid :: Int))
         <> " ppid=" <> T.pack (show (fromIntegral ppid :: Int))))
  installSigtermReporter logger runtimeRef
  runServeMainInner autonomy mCliStaticDir noEnrollToken logger runtimeRef
    `catch` handleServeInterrupt logger runtimeRef

runServeMainInner
  :: AutonomyLevel -> Maybe FilePath -> Bool -> SealLogger -> IORef (Maybe AgentRuntime) -> IO ()
runServeMainInner autonomy mCliStaticDir noEnrollToken logger runtimeRef = do
  paths <- getSealPaths
  ensureSealDirs paths
  _serveLock <- claimSealHome paths
  agentRegH <- mkAgentRegistryHandle (sshAgentsDir paths)
  arProbeAndSweep agentRegH
  gcAgentMetaCache (agentMetaCacheDir paths) agentMetaCacheKeepN
  migrateSecurityConfig paths
  -- First-run scaffolding, after the migration so the security template cannot
  -- pre-empt it (see 'Seal.Config.Templates.seedSecurity'). Never overwrites and
  -- never fatal: a missing template must not keep the harness from booting.
  (createdTemplates, templateWarnings) <- ensureConfigTemplates paths
  forM_ templateWarnings (logIO logger WarningS . ls)
  forM_ createdTemplates $ \fp ->
    logIO logger InfoS ("wrote a documented config template at " <> ls (T.pack fp))
  let cfgPath = configFilePath paths
  cfg <- loadRuntimeConfig cfgPath >>= \case
    Left err -> do
      logIO logger WarningS ("could not load config: " <> ls err)
      pure defaultRuntimeConfig
    Right c  -> pure c
  forM_ (snd (resolveContextThreshold cfg)) (logIO logger WarningS . ls)
  secCfg <- loadSecurityConfig (securityFilePath paths) >>= \case
    Left err -> do
      logIO logger ErrorS ("could not load security config: " <> ls err)
      ioError (userError ("security.toml could not be parsed; refusing to start. "
                          <> T.unpack err))
    Right c  -> pure c
  secRef <- newIORef (Right secCfg)
  -- The @-f remote-only-untrusted@ startup check (design §8 step 3, WU-16).
  --
  -- __CPP-gated on the flag, and it MUST be.__ A DEFAULT build has the local
  -- executor and therefore honours @allow_localhost = true@ — applying this
  -- check there refuses to start on every fresh install, because the shipped
  -- @security.toml@ leaves @[untrusted_execution]@ absent and the absent
  -- section defaults to @true@. The check exists because a HARDENED binary
  -- cannot honour @true@, so only that build runs it.
#if defined(REMOTE_ONLY_UNTRUSTED)
  case enforceRemoteOnly (untrustedExecConfigFromSecurity secCfg) of
    Left err -> do
      logIO logger ErrorS ("untrusted execution: " <> ls err)
      ioError (userError (T.unpack err))
    Right () -> pure ()
#endif

  let gwCfgForAccess = gatewayConfigFromSecurity secCfg
  let gwCfgAccess = case mCliStaticDir of
        Just dir -> gwCfgForAccess { gcStaticDir = Just (T.pack dir) }
        Nothing  -> gwCfgForAccess
  case tlsConfigError gwCfgAccess of
    Just err -> do
      logIO logger ErrorS ("gateway: " <> ls err)
      ioError (userError (T.unpack err))
    Nothing -> pure ()
  case gatewayHostError (gcHost gwCfgAccess) of
    Just err -> do
      logIO logger ErrorS ("gateway: " <> ls err)
      ioError (userError (T.unpack err))
    Nothing -> pure ()
  gatewayHostResolutionError hostResolves (gcHost gwCfgAccess) >>= \case
    Just err -> do
      logIO logger ErrorS ("gateway: " <> ls err)
      ioError (userError (T.unpack err))
    Nothing -> pure ()
  gwCfgTls <- if tlsEnabled gwCfgAccess
    then do
      let (certPath, keyPath) =
            effectiveTlsPaths (tlsCertPath paths) (tlsKeyPath paths) gwCfgAccess
          managed = isNothing (gcTlsCert gwCfgAccess) && isNothing (gcTlsKey gwCfgAccess)
          warnSelfSigned = logIO logger WarningS (ls (generatedCertificateTrustHint certPath))
      systemId <- getSystemID
      addresses <- localAddressNames
      let hosts = sanHostsFor
                    (sanInputsFor gwCfgAccess
                       (T.pack (nodeName systemId))
                       (scAccessControl secCfg >>= acfcOrigin >>= originHostOf)
                       addresses)
      ensured <- (if managed then ensureGeneratedCertificate else ensureCertificateAt)
                   certPath keyPath hosts
      case ensured of
        Left err -> do
          logIO logger ErrorS ("gateway: " <> ls err)
          ioError (userError (T.unpack err))
        Right TlsCertUnchanged ->
          logIO logger DebugS ("TLS certificate unchanged at " <> ls (T.pack certPath))
        Right TlsCertCreated -> do
          logIO logger InfoS ("generated a self-signed TLS certificate for "
            <> ls (T.intercalate ", " hosts) <> " at " <> ls (T.pack certPath)
            <> " (private key " <> ls (T.pack keyPath) <> ", mode 0600)")
          warnSelfSigned
        Right (TlsCertReplaced why) -> do
          logIO logger WarningS
            ("replaced the generated TLS certificate at " <> ls (T.pack certPath)
              <> ": " <> ls why <> ".")
          logIO logger WarningS
            ("the previous pair is kept at " <> ls (T.pack (certPath <> ".bak"))
              <> " and " <> ls (T.pack (keyPath <> ".bak"))
              <> "; trust the new certificate on every device that uses this gateway.")
          warnSelfSigned
      expiry <- certificateExpiryWarning certPath
      forM_ expiry (logIO logger WarningS . ls)
      pure gwCfgAccess { gcTlsCert = Just (T.pack certPath)
                        , gcTlsKey  = Just (T.pack keyPath) }
    else pure gwCfgAccess
  bootInputs <- preflight paths
  let planResult = bootInputs >>= bootPlan (BindCoordinates (gcHost gwCfgAccess)
                                                             (gcPort gwCfgAccess))
  access <- case planResult of
    Left refusal -> do
      let reason = bootRefusalMessage refusal
      logIO logger ErrorS ("access control: " <> ls reason)
      ioError (userError (T.unpack reason))
    Right plan -> case tlsOriginError (tlsEnabled gwCfgAccess) (bpOrigin plan) of
      Just err -> do
        logIO logger ErrorS ("gateway: " <> ls err)
        ioError (userError (T.unpack err))
      Nothing -> do
        let adjustedPlan = if noEnrollToken
              then plan { bpMintGrant = CliWindow <$ bpMintGrant plan }
              else plan
        newAccessControlHandle paths adjustedPlan
  printAccessControlBanner paths access
  mHandle <- tryOpenVault paths secCfg logger
  ref     <- newIORef mHandle
  withMVar machineKeysLock $ \_ -> do
    recoverPendingMachineKeyPromotions paths mHandle
    sweepPendingMachineKeys paths mHandle
  let rt = VaultRuntime
            { vrPaths      = paths
            , vrConfigPath = cfgPath
            , vrHandleRef  = ref
            }
  mgr <- newTlsManager
  callCounter <- newIORef 0
  let loadProbeCfg = fromRight defaultRuntimeConfig <$> loadRuntimeConfig cfgPath
  broker <- newStreamBroker 1024
  probes <- mkOllamaProbes (defaultProbesConfig mgr loadProbeCfg)
    { pcOnChange = broadcastChanged (Just broker) ChangedProviders }
  oprRefresh probes
  void (forkIO (forever (do
    threadDelay defaultTtlMicro
    watching <- (> 0) <$> subscriberCount broker
    when watching (oprRefresh probes))))
  let pr = ProviderRuntime
            { prConfigPath  = cfgPath
            , prVault       = rt
            , prManager     = mgr
            , prCallCounter = callCounter
            , prOllamaReadiness = oprReadiness probes
            }
      cfgRoot = spConfig paths
  ensureConfigRepo cfgRoot
  let repo = openConfigRepo cfgRoot
  embedding <- resolveEmbeddingBackend (rcEmbedding cfg) (spHome paths)
  backends0 <- newBackends paths repo embedding
  writeIORef runtimeRef (Just (bRuntime backends0))
  cronSendDepsRef <- newIORef (Nothing :: Maybe SendDeps)
  let cronStore = announceCronWrites (Just broker) (bCronStore backends0)
  setAuditLogger ((fileAuditSinkWithGit (auditDir paths) (gitShortHead repo))
    { asOnWrite = announceAudited (Just broker) })
  providerOutcomeVar <- newTVarIO Nothing
  lastTickVar <- newTVarIO Nothing
  let healthSources = HealthSources
        { _healthSources_now = getCurrentTime
        , _healthSources_access = do
            mode <- accessControlMode (naHandle access)
            count <- accessControlCredentialCount (naHandle access)
            pure (Just (mode, count))
        , _healthSources_vault = vaultHeld ref (vaultFilePath paths)
        , _healthSources_provider = readTVarIO providerOutcomeVar
        , _healthSources_scheduler = do
            lastTick <- readTVarIO lastTickVar
            on <- csList (bCronStore backends0) True
            nexts <- mapM (\j -> computeNextFire (cjSchedule j) (cjTimezone j)
                             (fromMaybe (cjCreatedAt j) (cjLastFire j))) on
            pure ( lastTick, fromIntegral defaultTickInterval, length on
                 , foldr (\x -> Just . maybe x (min x)) Nothing (catMaybes nexts) )
        , _healthSources_channels =
            either (const Nothing) (Just . Map.size . rcChannels) <$> loadRuntimeConfig cfgPath
        }
  healthNotifier <- newHealthNotifier healthSources broker
  let healthChanged = announceHealthIfChanged healthNotifier
        `catch` \(_ :: SomeException) -> pure ()
  let noteTurnFailure notice =
        for_ (providerOutcomeOf (tfCause (_turnFailureNotice_failure notice)) (_turnFailureNotice_at notice)) $ \o -> do
          atomically (writeTVar providerOutcomeVar (Just o))
          healthChanged
  cronRunHandlers <- newIORef (Map.empty :: Map.Map T.Text (Either T.Text () -> IO ()))
  let lookupCronHandler sid = Map.lookup sid <$> readIORef cronRunHandlers
      unregisterCronHandler sid =
        modifyIORef' cronRunHandlers (Map.delete sid)
      registerCronHandler sid h =
        modifyIORef' cronRunHandlers (Map.insert sid h)
      turnComplete sid outcome = do
        case outcome of
          Right () -> do
            now <- getCurrentTime
            atomically (writeTVar providerOutcomeVar (Just (ProviderAnswered now)))
            healthChanged
          Left _ -> pure ()
        mH <- lookupCronHandler (sessionIdText sid)
        case mH of
          Nothing -> pure ()
          Just h  -> h outcome
  let loadCfgLocal = fromRight defaultRuntimeConfig <$> loadRuntimeConfig cfgPath
      cronFireDelegate :: CronFireDelegate
      cronFireDelegate job = do
        mSendDeps <- readIORef cronSendDepsRef
        case mSendDeps of
          Nothing -> pure (Left "cron fire delegate: sendDeps not yet initialized")
          Just sendDeps
            | "/" `T.isPrefixOf` T.stripStart (cjPrompt job) ->
                pure (Left "cron prompt must not start with '/': slash commands do not start a turn, so the run could never complete")
            | otherwise -> do
            cronCfg <- loadCfgLocal
            (mAgent, mProv, mModel) <- resolveDefaultAgent (bAgentDefs backends0) cronCfg
            let (cfgProv, cfgModel) = defaultSessionSelection cronCfg
                mJobAgent = case cjAgentDefId job of
                  Just raw -> case mkAgentDefId raw of
                    Right aid -> Just aid
                    Left _ -> Nothing
                  Nothing -> mAgent
                provider = fromMaybe (fromMaybe cfgProv mProv) (cjProvider job)
                model = fromMaybe (fromMaybe cfgModel mModel) (cjModel job)
            meta <- newSession paths provider model "cron" mJobAgent Nothing
            let sid = smId meta
            registerCronHandler (sessionIdText sid) $ \outcome -> do
              now <- getCurrentTime
              csUpdateRun cronStore (cjId job)
                (applyRunOutcome now outcome)
              case outcome of
                Left _ ->
                  checkAutoDisable cronStore (\_ -> pure ()) now job
                Right _ -> pure ()
              unregisterCronHandler (sessionIdText sid)
            void (forkIO (void (handleSend sendDeps sid Nothing (cjPrompt job))))
            pure (Right sid)
  let backends = backends0 { bCronFire = Just cronFireDelegate }
      agentBackends = announceAgentWrites (Just broker) backends
  -- Repair run rows left in flight by a previous process, BEFORE the scheduler
  -- forks. A row still Pending/Running at process start cannot belong to this
  -- process, so no turn is in flight for it: without this, a store wedged by the
  -- missing-completion bug stays wedged (its stale rows keep counting against
  -- the concurrency budget) even after the fix ships. Best-effort: a failure
  -- here must not prevent the gateway from starting.
  -- Record each turn the last process died in the middle of: a session still
  -- marked in flight gets one failure entry saying the turn was cut off.
  -- Before any turn can start. Best-effort: a failure here must not stop the
  -- gateway.
  (do
      repaired <- repairInterruptedTurns (sessionsRoot paths)
      for_ repaired $ \(sid, failureRef) ->
        logIO logger WarningS (ls ("turn in session " <> sid
          <> " was cut off when Seal stopped; recorded it (ref " <> failureRef <> ")")))
    `catch` (\e -> logIO logger WarningS
                 (ls ("interrupted turns: startup repair failed: " <> T.pack (show (e :: SomeException)))))
  restoreFailedLastTurns broker (sessionsRoot paths)
    `catch` (\e -> logIO logger WarningS
                 (ls ("failed sessions: startup scan failed: " <> T.pack (show (e :: SomeException)))))
  restoreOpenQuestions broker (sessionsRoot paths)
    `catch` (\e -> logIO logger WarningS
                 (ls ("open questions: startup scan failed: " <> T.pack (show (e :: SomeException)))))
  _ <- (do
          now <- getCurrentTime
          n <- reconcileStaleRuns cronStore now
          when (n > 0) $
            logIO logger InfoS (ls ("cron: reconciled " <> T.pack (show n)
                                    <> " stale run row(s) at startup"))
          pure n)
        `catch` (\e -> do
                    logIO logger WarningS
                      (ls ("cron: startup reconciliation failed: "
                           <> T.pack (show (e :: SomeException))))
                    pure 0)
  cronStopSignal <- newTVarIO False
  let cronScheduler = CronScheduler
        { csStore = cronStore
        , csFireDelegate = cronFireDelegate
        , csClock = do
            now <- getCurrentTime
            atomically (writeTVar lastTickVar (Just now))
            pure now
        , csTickInterval = defaultTickInterval
        , csStopSignal = cronStopSignal
        , csMaxConcurrent = defaultMaxConcurrent
        , csNotifyHuman = \_msg -> pure ()
        }
  void (forkIO (startCronScheduler cronScheduler))
  wakeMutex <- newSessionWakeMutex
  repoRegH <- mkRepoRegistryHandle (reposFilePath paths)
  repoSeam <- mkRepoTestSeam rt repoRegH agentRegH paths
  repoCheckGate <- newSingleFlight
  let repoCheckDeps = AccessCheckDeps
        { _accessCheck_send = httpProbeSend mgr
        , _accessCheck_vault = readIORef (vrHandleRef rt)
        , _accessCheck_lsRemote = rtsLsRemote repoSeam
        , _accessCheck_clockMs = (`div` 1000000) <$> getMonotonicTimeNSec
        , _accessCheck_timeoutMicros = 15000000
        }
      checkRepo sr = singleFlight repoCheckGate (srId sr) $ do
        res <- checkRepoAccess repoCheckDeps sr
        forM_ res (logIO logger InfoS . ls . accessLogLine sr)
        pure res
  repoBranchesGate <- newSingleFlight
  let repoBranches sr = singleFlight repoBranchesGate (srId sr) $ do
        res <- listRepoBranches repoCheckDeps sr
        forM_ res (logIO logger InfoS . ls . branchesLogLine sr)
        pure res
  let tabsPath = tabListPath paths
  tabsH <- newPersistingTabsHandle tabsPath
  mPersisted <- loadTabList tabsPath
  case mPersisted of
    Nothing -> pure ()
    Just tl -> do
      kept <- filterM (sessionTabExists paths) (tlTabs tl)
      seedTabsHandle tabsH (renumberTabs kept)
  -- Give a tab back to the sessions a person is looking at that have none: a
  -- session waiting on an answer (or whose last turn failed) shows in Active
  -- tabs whether or not it holds a tab, so without one its row has no id (no
  -- chat address) and its /watch notifications read "Tab ?". The turn-start
  -- and turn-end auto-tab calls prevent this going forward; this repairs what
  -- was already open when the last process stopped (a question that outlived
  -- a restart, a turn cut off mid-ask). Best-effort: a failure must not stop
  -- the gateway.
  (do
      openQ <- sessionsWaitingForAnswer (sessionsRoot paths)
      failed <- sessionsWithFailedLastTurn (sessionsRoot paths)
      for_ (Set.toList (Set.union openQ failed)) $ \sidTxt ->
        case mkSessionId sidTxt of
          Left _ -> pure ()
          Right sid -> ensureTabUnlessClosed paths tabsH KindAi sid)
    `catch` (\e -> logIO logger WarningS
                 (ls ("active tabs: startup repair failed: " <> T.pack (show (e :: SomeException)))))
  cursorsH <- newPersistingCursorStore (cursorMapPath paths)
  mCursors <- loadCursorMap (cursorMapPath paths)
  for_ mCursors (seedCursorStore cursorsH)
  watchState <- newPersistingWatchState (saveWatchMap (watchMapPath paths))
  mWatch <- loadWatchMap (watchMapPath paths)
  for_ mWatch (seedWatchState watchState)
  reg     <- newHarnessRegistry
  tmuxR   <- mkRealTmuxRunner
  uiState <- newUiStateHandle paths
  askReply <- newAskReplyStore 0
  adoptionState <- newAdoptionState
  approvals <- newApprovalCache
  sessionMeta <- initSessionMeta paths cfg (bAgentDefs backends) Nothing
  activeRef   <- newIORef sessionMeta
  let loadCfg = fromRight defaultRuntimeConfig <$> loadRuntimeConfig cfgPath
      isRemoteExec = not (allowLocalhostFromSecurity secCfg)
  chanDeps <- newChannelDeps
        paths rt repoRegH agentRegH pr agentBackends autonomy (Just broker)
        reg tmuxR (Just mgr) approvals loadCfg isRemoteExec tabsH logger cursorsH
  attachmentStore <- newAttachmentStore
  let sr = SessionRuntime
             { srPaths      = paths
             , srConfigPath = cfgPath
             , srActive     = activeRef
             }
      newDeps = NewDeps
        { ndPaths = paths
        , ndCfg = loadCfg
        , ndAgentDefs = backends
        , ndChannelLabel = "web"
        , ndOldMeta = readIORef activeRef
        , ndInsertTab = \_caps newMeta -> do
            oldMeta <- readIORef activeRef
            let oldSid = smId oldMeta
            _ <- insertTabH tabsH (BoundSession (smId newMeta)) KindProvider Nothing
            writeIORef activeRef newMeta
            pure oldSid
        , ndSetupRepo = Just (handleSetupRepo sendDeps)
        , ndRepoReg = Just repoRegH
        , ndMachines =
            resolveRegistryForSecurity paths secCfg
        }
      placeholderDispatcher _ _ = pure (Left (OpNotFound (OpName "placeholder")))
      coreDeps = CoreCommandDeps
        { ccdVault       = rt
        , ccdProvider    = pr
        , ccdSession     = sr
        , ccdAgentDefs   = bAgentDefs backends
        , ccdCfgPath     = cfgPath
        , ccdPaths       = paths
        , ccdTabs        = tabsH
        , ccdTabCloseNotifier = mkTabCloseNotifier (cdCursors chanDeps) (cdReplies chanDeps)
        , ccdAbortReg    = cdAbortReg chanDeps
        , ccdRunRecords  = bRunRecords backends
        , ccdStopWriter  = mkStopTranscriptWriter paths (cdLocks chanDeps) (Just broker)
        , ccdModelWriter = mkModelTranscriptWriter paths (cdLocks chanDeps) (Just broker)
        , ccdRepoReg     = repoRegH
        , ccdRepoSeam    = Just repoSeam
        }
      registry = mkRegistry
        ( coreCommandSpecs coreDeps
          <> [ skillCommandSpec (bSkills backends) placeholderDispatcher
             , callCommandSpec placeholderDispatcher
             , newCommandSpec newDeps
             ]
        )
      sendDeps = SendDeps
        { sdPaths      = paths
        , sdVault      = rt
        , sdRepoReg    = repoRegH
        , sdAgentReg   = agentRegH
        , sdProvider   = pr
        , sdSession    = sr
        , sdBackends   = agentBackends
        , sdConfigRepo = repo
        , sdPreprocess = emptyChain
        , sdRegistry   = registry
        , sdResolve    = resolveSessionProvider pr
        , sdAutonomy   = autonomy
        , sdBroker     = Just broker
        , sdHarnessRegistry = reg
        , sdTmuxRunner  = tmuxR
        , sdHttpManager = Just mgr
        , sdAskReply    = askReply
        , sdApprovals   = approvals
        , sdReplies     = cdReplies chanDeps
        , sdTurnComplete = turnComplete
        , sdLocks       = cdLocks chanDeps
        , sdAbortReg    = cdAbortReg chanDeps
        , sdRepeatReg   = cdRepeatReg chanDeps
        , sdTabsHandle  = tabsH
        , sdLogger      = logger
        , sdIsRemote    = isRemoteExec
        , sdExecCache   = cdExecCache chanDeps
        , sdRemoteRunner = Nothing
        , sdAttachments = attachmentStore
        , sdHostKeyAdoption = Just (mkHostKeyAdoptionWeb adoptionState (Just broker) askReply)
        , sdMkWorker    = Nothing
        , sdResolveProviderOverride = Nothing
        , sdMkWorkerStubDepth = 2
        , sdWakeMutex = wakeMutex
        , sdEnableIdleWake = True
        , sdOnTurnFailure = Just noteTurnFailure
        , sdOnProviderAnswered = Just $ do
            now <- getCurrentTime
            atomically (writeTVar providerOutcomeVar (Just (ProviderAnswered now)))
            healthChanged
        }
  writeIORef cronSendDepsRef (Just sendDeps)
  let gwCfg = gwCfgTls
  wsHealthRef <- newIORef (StreamHealth "starting" (gcPort gwCfg))
  previewOrigin <-
    if fromMaybe True (gcFileExplorerEnabled gwCfg)
      then Just <$> newPreviewOrigin
      else pure Nothing
  let fileExplorerEnabled = fromMaybe True (gcFileExplorerEnabled gwCfg)
      downloadPromptBytes = fromMaybe 268435456 (gcFileDownloadPromptBytes gwCfg)
      downloadChunkBytes  = fromMaybe 4194304 (gcFileDownloadChunkBytes gwCfg)
      downloadAllowBlocked = fromMaybe False (gcFileDownloadAllowBlocked gwCfg)
      mediaPreviewBytes = 33554432
  mExplorerSsh <- do
    eReg <- resolveRegistryForSecurity paths secCfg
    pure $ case eReg of
      Left _ -> Left ()
      Right machReg -> case resolveRegistryTarget machReg Nothing of
        Right (nm, MtSsh sshCfg) -> Right (nm, sshCfg)
        _                        -> Left ()
  fileExplorer <- case mExplorerSsh of
    Left () -> pure (mkLocalFileExplorer maxScanBytes downloadChunkBytes)
    Right (nm, sshCfg) -> mkRemoteFileExplorer sshCfg
      (mkVaultArmedRunner paths nm (readIORef (vrHandleRef rt)) sshCfg mkRealRemoteRunner)
      maxScanBytes downloadChunkBytes
  iconCache <- newIconCache
  partCache <- newPartCache
  listedModels <- newListedModels
  let deps = ApiDeps
        { adSessionRuntime  = sr
        , adTabsHandle      = tabsH
        , adHarnessRegistry = reg
        , adAdoptConsent    = Just CcWeb
        , adAgentDefs       = bAgentDefs backends
        , adSkills          = bSkills backends
        , adProviders       = do
            mh <- readIORef (vrHandleRef rt)
            cfg' <- loadCfg
            configuredProviders mh cfg'
        , adUiState         = uiState
        , adSend            = Just sendDeps
        , adDefaultAgent    = rcDefaultAgent <$> loadCfg
        , adBroker          = Just broker
        , adTabCloseNotifier = mkTabCloseNotifier (cdCursors chanDeps) (cdReplies chanDeps)
        , adRepoRegistry     = repoRegH
        , adAgentRegistry    = agentRegH
        , adConfigRepo       = repo
        , adVault            = rt
        , adCanonicalOrigin = naOrigin access
        , adSetup = SetupDeps
            { sdProvision = defaultProvisionDeps paths
            , sdRecordLocalExecution = \allow -> do
                let decide secCfg0 = case scUntrustedExec secCfg0 of
                      Just u | uefcLocalExecutionRecorded u -> Left LocalExecutionRecorded
                      _ -> Right allow
                written <- updateAllowLocalhostSection (securityFilePath paths) decide
                case written of
                  Left err -> pure (Left err)
                  Right (Left refusal) -> pure (Right (Left refusal))
                  Right (Right value) -> do
                    loaded <- loadSecurityConfig (securityFilePath paths)
                    case loaded of
                      Right fresh -> writeIORef secRef (Right fresh)
                      Left _ -> pure ()
                    pure (Right (Right value))
            , sdResolveProvider = \name model -> do
                mh' <- readIORef (vrHandleRef rt)
                cfg' <- loadRuntimeConfig cfgPath
                case cfg' of
                  Left err -> pure (Left err)
                  Right rc' -> resolveProviderByName mh' mgr rc' name model callCounter
            , sdListedModels = listedModels
            , sdCheckRepo = checkRepo
            , sdRepoBranches = repoBranches
            }
        , adPaths            = paths
        , adWsHealth         = readIORef wsHealthRef
        , adSecurityConfig   = readIORef secRef
        , adMkSessionExec    = Nothing
        , adAbortReg         = cdAbortReg chanDeps
        , adCronStore        = bCronStore backends
        , adFileExplorer     = fileExplorer
        , adFileExplorerEnabled = fileExplorerEnabled
        , adPreviewOrigin = previewOrigin
        , adDownloadPromptBytes = downloadPromptBytes
        , adDownloadChunkBytes  = downloadChunkBytes
        , adDownloadAllowBlocked = downloadAllowBlocked
        , adMediaPreviewBytes   = mediaPreviewBytes
        , adHttpManager = Just mgr
        , adIconCache = Just iconCache
        , adHealth = Just HealthDeps
            { _healthDeps_sources = healthSources
            , _healthDeps_changed = healthChanged
            , _healthDeps_providerTested = \o -> do
                atomically (writeTVar providerOutcomeVar (Just o))
                healthChanged
            }
        , adPartCache = Just partCache
        , adOllamaReadiness = oprReadiness probes
        }
  let isWildcard = gcHost gwCfg == "0.0.0.0" || gcHost gwCfg == "::"
      scheme = if tlsEnabled gwCfg then "https" else "http"
      httpOrigins = [ scheme <> "://" <> gcHost gwCfg <> ":" <> T.pack (show (gcPort gwCfg))
                    | not isWildcard ]
      origins = if isWildcard
                  then []
                  else httpOrigins <> gcAllowedOrigins gwCfg
      guard = StreamGuard
        { sgAllowedOrigins = origins
        , sgGlobalCap = 1024
        , sgTabsHandle = tabsH
        , sgPaths = paths
        , sgHeartbeatSeconds = 30
        , sgAccessControl = Just (naHandle access)
        }
  writeIORef wsHealthRef (StreamHealth "up" (gcPort gwCfg))
  logIO logger InfoS ("WS stream server mounted on the same port ("
    <> ls (gcHost gwCfg <> ":" <> T.pack (show (gcPort gwCfg))) <> ")")
  _ <- forkIO $ forever $ do
    threadDelay (5 * 60 * 1_000_000)
    void (reconcileStaleThinking broker
            (\sid -> or <$> sequence
              [ sessionTurnInFlight (sdLocks sendDeps) sid
              , hasRunningChildren (bRuntime backends) sid
              , isRunningPeer (bRuntime backends) sid ])
            (30 * 60))
  forkChatChannels logger gwCfg mgr (naServiceToken access) cfg mHandle watchState
  for_ previewOrigin $ \h ->
    void . forkIO $
      runPreviewOrigin gwCfg deps h
        `catch` \(e :: SomeException) ->
          logIO logger WarningS ("site preview origin did not start: "
            <> ls (T.pack (show e)))
  runGateway logger (Just (naHandle access)) gwCfg deps guard broker

mkRepoTestSeam :: VaultRuntime -> RepoRegistryHandle -> AgentRegistryHandle -> SealPaths -> IO RepoTestSeam
mkRepoTestSeam rt repoRegH agentRegH paths = do
  pure RepoTestSeam
    { rtsLsRemote  = \repo -> do
        let deps = Clone.CloneDeps
              { Clone.cdVault = rt
              , Clone.cdRepoReg = repoRegH
              , Clone.cdSshAgent = mkRealSshAgentHandle
              , Clone.cdAgentRegistry = agentRegH
              , Clone.cdPinnedKnownHosts = pinnedGithubKnownHosts
              , Clone.cdKeyfilesDir = repoKeysDir paths
              , Clone.cdIsRemote = False
              }
        lsRemoteRepo deps repo
  , rtsVaultList = do
      mh <- readIORef (vrHandleRef rt)
      case mh of
        Nothing -> pure (Left VaultLocked)
        Just vh -> vhList vh
  , rtsVaultPut = \k v -> do
      mh <- readIORef (vrHandleRef rt)
      case mh of
        Nothing -> pure (Left VaultLocked)
        Just vh -> vhPut vh k v
  }

claimSealHome :: SealPaths -> IO ServeLock
claimSealHome paths = do
  locked <- acquireServeLock (serveLockPath paths)
  case locked of
    Left err -> ioError (userError (T.unpack err))
    Right lock -> pure lock

tryOpenVault :: SealPaths -> SecurityConfig -> SealLogger -> IO (Maybe VaultHandle)
tryOpenVault paths fcfg logger =
  case (scVaultRecipient fcfg, scVaultIdentity fcfg) of
    (Just _, Just _) ->
      resolveEncryptor fcfg >>= \case
        Left err -> do
          logIO logger WarningS ("vault not available: " <> ls (T.pack (show err)))
          pure Nothing
        Right enc -> do
          let vcfg = VaultConfig
                { vcPath    = maybe (vaultFilePath paths) T.unpack (scVaultPath fcfg)
                , vcKeyType = fromMaybe "x25519" (scVaultKeyType fcfg)
                , vcUnlock  = parseUnlockMode (scVaultUnlock fcfg)
                }
          Just <$> openVault vcfg enc
    _ -> pure Nothing

sessionTabExists :: SealPaths -> Tab -> IO Bool
sessionTabExists paths t = case tRef t of
  BoundSession sid -> doesFileExist (sessionMetaPath paths sid)
  BoundHarness _  -> pure True

-- | Renumber a tab list so slots stay contiguous 0..n-1 after dropping stale
-- tabs (I1: the tab list invariant). The TVar's smart constructors would
-- do this via 'removeTab', but here we renumber in bulk after a boot-time
-- filter, so the indices are recomputed from position.
renumberTabs :: [Tab] -> TabList
renumberTabs ts = TabList (zipWith renumber [0..] ts)
  where
    renumber n t = t { tIndex = mkIdx n }
    mkIdx n = case mkTabIndex n of
      Right i -> i
      Left _  -> error ("renumberTabs: index out of range (unreachable, n=" <> show n <> ")")

clientHostFor :: Seal.Gateway.Config.GatewayConfig -> T.Text
clientHostFor gwCfg
  | Seal.Gateway.Config.gcHost gwCfg == "0.0.0.0" = "127.0.0.1"
  | otherwise = Seal.Gateway.Config.gcHost gwCfg

gatewayManager
  :: SealLogger
  -> Seal.Gateway.Config.GatewayConfig
  -> T.Text
  -> T.Text
  -> IO Manager
gatewayManager logger gwCfg clientHost serviceToken = do
  base <- if tlsEnabled gwCfg then tlsSettings else pure defaultManagerSettings
  newManager (base { managerModifyRequest = pure . authorize })
  where
    authorize req = req
      { requestHeaders =
          ("Authorization", "Bearer " <> TE.encodeUtf8 serviceToken)
            : filter ((/= "Authorization") . fst) (requestHeaders req)
      }
    tlsSettings = case Seal.Gateway.Config.gcTlsCert gwCfg of
      Nothing -> pure tlsManagerSettings
      Just certPath -> do
        mPinned <- readCertificateStore (T.unpack certPath)
        case mPinned of
          Nothing -> do
            logIO logger WarningS
              ("gateway: cannot read TLS certificate at " <> ls certPath
                 <> "; chat channels may fail to verify the TLS handshake")
            pure tlsManagerSettings
          Just pinned -> do
            eSystem <- try getSystemCertificateStore
              :: IO (Either SomeException CertificateStore)
            let systemCerts = either (const []) listCertificates eSystem
                store = makeCertificateStore (systemCerts <> listCertificates pinned)
                baseParams = defaultParamsClient (T.unpack clientHost) BS.empty
                params = baseParams
                  { clientShared = (clientShared baseParams) { sharedCAStore = store } }
            pure (mkManagerSettings (TLSSettings params) Nothing)

forkResolvedChannel
  :: SealLogger
  -> Seal.Gateway.Config.GatewayConfig
  -> Manager
  -> Manager
  -> T.Text
  -> ChannelId
  -> ResolvedChannel
  -> WatchState
  -> IO ()
forkResolvedChannel logger gwCfg gwMgr mgr serviceToken chanId resolved watchState = do
  let clientHost = clientHostFor gwCfg
      chatGwCfg = ChatTypes.mkGatewayConfig clientHost
        (Seal.Gateway.Config.gcPort gwCfg)
        (tlsEnabled gwCfg)
        (Seal.Gateway.Config.gcTlsCert gwCfg)
      chanCfg = (defaultChatChannelConfig gwMgr chatGwCfg)
        { cccStartWs = ChatWs.startWsClient
            (ChatTypes.gcWsSecure chatGwCfg)
            (ChatTypes.gcTlsCert chatGwCfg)
            (Just serviceToken) }
      cid = channelIdText chanId
  case resolved of
    ResolvedSignal account chunkLimit allow -> do
      let accountText = Seal.Signal.Config.signalAccountText account
      eTransport <- ChatSignal.mkRealSignalChatTransportWith ChatSignal.signalCliDefault accountText
      case eTransport of
        Left err -> logIO logger WarningS
                      ("channel " <> ls cid <> ": signal chat channel: " <> ls err)
        Right transport ->
          void (forkIO (withSignalChatChannel
                          allow
                          chunkLimit
                         1000000
                          transport
                          (\chan -> runChatChannel chanCfg chan watchState)))
    ResolvedTelegram token chunkLimit allow -> do
      let tokenText = Seal.Telegram.Config.telegramTokenText token
      transport <- ChatTelegram.mkRealTelegramChatTransport ChatTelegram.telegramApiOrigin tokenText mgr
      void (forkIO (do
        eRes <- registerWithRetry 10 1000000
                  (ChatHttp.httpGetCommands gwMgr (ChatTypes.gcApiBase chatGwCfg))
                  (tgSetCommandsViaApi mgr ChatTelegram.telegramApiOrigin tokenText)
        case eRes of
          Right () -> pure ()
          Left e   -> logIO logger WarningS
                        ("channel " <> ls cid
                           <> ": telegram chat channel: command menu not registered: " <> ls e)))
      void (forkIO (withTelegramChatChannel
                      allow
                      chunkLimit
                     1000000
                      transport
                      (\chan -> runChatChannel chanCfg chan watchState)))


printAccessControlBanner :: SealPaths -> NewAccess -> IO ()
printAccessControlBanner paths access = do
  stderrIsTTY <- hIsTerminalDevice stderr
  printAccessControlBannerTo stderrIsTTY (TIO.hPutStrLn stderr) paths access

forkChatChannels
  :: SealLogger
  -> Seal.Gateway.Config.GatewayConfig
  -> Manager
  -> T.Text
  -> RuntimeConfig
  -> Maybe VaultHandle
  -> WatchState
  -> IO ()
forkChatChannels logger gwCfg mgr serviceToken cfg mHandle watchState = do
  let clientHost = clientHostFor gwCfg
  gwMgr <- gatewayManager logger gwCfg clientHost serviceToken
  void (Map.traverseWithKey (forkOne gwMgr) (rcChannels cfg))
  where
    forkOne gwMgr chanId chanCfg = do
      mVaultToken <- case (ccKind chanCfg, mHandle) of
        (Telegram, Just vh) -> do
          r <- vhGet vh (telegramVaultKeyFor chanId)
          pure (case r of
            Right bs -> Just (TE.decodeUtf8 bs)
            Left _   -> Nothing)
        _ -> pure Nothing
      case resolveChannelConfig chanId chanCfg mVaultToken of
        Left err -> logIO logger WarningS
                      ("channel " <> ls (channelIdText chanId) <> ": " <> ls err)
        Right resolved ->
          void (forkIO (forkResolvedChannel logger gwCfg gwMgr mgr serviceToken
                          chanId resolved watchState))
