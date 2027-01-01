{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
-- | The @seal serve@ startup wiring: build the gateway + broker + API from
-- the existing startup (paths → config → vault → session → backends →
-- tabsHandle → broker → gateway). Parallel to @seal tui@ and @seal signal@.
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
import System.Directory (canonicalizePath, doesFileExist, doesPathExist)
import System.Environment (lookupEnv)
import System.FilePath (splitSearchPath, takeDirectory)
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
import Seal.Core.Types (OpName (..), SessionId, mkSessionId, sessionIdText)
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
import Seal.Config.File (RuntimeConfig (..), defaultRuntimeConfig, loadRuntimeConfig, resolveContextThreshold, toolTimeoutConfig)
import Seal.Config.Migrate (migrateSecurityConfig)
import Seal.Config.Templates (ensureConfigTemplates)
import Seal.Config.BootPlan
  ( BindCoordinates (..), BootPlan (bpOrigin, bpMintGrant), bootPlan, bootRefusalMessage, preflight )
import Seal.Security.EnrollmentGrant (GrantSource (..))
import Seal.Config.Security
  ( AccessControlFileConfig (..), SecurityConfig (..), UntrustedExecFileConfig (..)
  , LocalExecutionRefusal (..), allowLocalhostFromSecurity, allowedProgramsFromSecurity
  , gatewayConfigFromSecurity, loadSecurityConfig, updateAllowLocalhostSection )
#if defined(REMOTE_ONLY_UNTRUSTED)
-- Only the hardened boot path runs the check (see its call site), so these are
-- unused — and unused imports are errors under -Werror — in a default build.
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
import Seal.Cron.Types
  ( CronFireDelegate, CronFireOutcome (..), CronJob (..), CronTask (..)
  , computeNextFire, jobPrompt )
import Seal.Cron.Store (CronStore (..))
import Seal.Cron.Runner (RunnerDeps (..), startProgram)
import Seal.Tools.Exec.UntrustedIO (mkLocalUntrustedIO, uioProgramRun)
import Seal.Tools.Exec.UIO (renderUntrustedErr)
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Tools.Timeout (ToolTimeoutConfig (..))
import Seal.Transcript.InFlight (repairInterruptedTurns)
import Seal.Gateway.Health
  ( HealthDeps (..), HealthSources (..), ProviderOutcome (..), announceHealthIfChanged, newHealthNotifier
  , providerOutcomeOf, vaultHeld )
import Seal.Transcript.TurnFailure (TurnFailure (..))
import Seal.Core.TurnEngine (TurnFailureNotice (..))
import Seal.Agent.Def.Types (mkAgentDefId)
import Control.Concurrent.STM (atomically, newTVarIO, readTVarIO, writeTVar)

-- | Full @seal serve@ startup wiring. Mirrors 'Seal.Tui.runTui': paths →
-- config → vault → session → backends → tabsH → broker → gateway + WS
-- server.
--
-- Ctrl-C is handled here: SIGINT reaches the RTS as a 'UserInterrupt' on the
-- main thread, which 'handleServeInterrupt' turns into a shutdown log line
-- naming the live sub-agents (whose forked threads die with this process)
-- followed by exit 130.
runServeMain :: AutonomyLevel -> Maybe FilePath -> Bool -> SealLogger -> IO ()
runServeMain autonomy mCliStaticDir noEnrollToken logger = do
  -- Filled in once the backends exist; 'Nothing' means an interrupt landed
  -- during startup, before there was a runtime to report on.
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
  -- Claim this SEAL_HOME for the life of the process before anything else
  -- starts listening. The lock is advisory and kernel-held, so a previous
  -- daemon that crashed does not block this one (design §12).
  _serveLock <- claimSealHome paths
  -- Probe + sweep the persistent ssh-agent registry: GC dead agents from
  -- a crashed/killed seal process so their stale entries don't accumulate
  -- (#88). Live agents are reused (the key is still loaded).
  -- This handle is THE shared handle for the entire process — threaded
  -- through ChannelDeps, SendDeps, ApiDeps, and mkRepoTestSeam so all
  -- git-op call sites share the same arhLive/arhLock/arhCache.
  agentRegH <- mkAgentRegistryHandle (sshAgentsDir paths)
  arProbeAndSweep agentRegH
  -- GC the content-addressed agent-metadata snapshot cache: keep the
  -- newest N entries, drop the rest. Best-effort — failures are ignored.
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
  -- An out-of-range [context] threshold falls back to the default, and the
  -- operator is told so once, here, before any turn runs. A range problem is
  -- not a reason to refuse to start; a mistyped value is, and
  -- 'loadRuntimeConfig' has already reported that above.
  forM_ (snd (resolveContextThreshold cfg)) (logIO logger WarningS . ls)
  secCfg <- loadSecurityConfig (securityFilePath paths) >>= \case
    Left err -> do
      -- Fail closed. Degrading an unparseable security.toml to the defaults
      -- would silently reopen the access-control enrollment window on every
      -- boot, so the gateway refuses to start and prints the diagnostics.
      logIO logger ErrorS ("could not load security config: " <> ls err)
      ioError (userError ("security.toml could not be parsed; refusing to start. "
                          <> T.unpack err))
    Right c  -> pure c
  -- The setup wizard records allow_localhost ONCE, through
  -- sdRecordLocalExecution; this ref is the running gateway's view of the
  -- file, so the new-machine picker stops offering `local` without a restart.
  -- Only that one route writes it; a hand edit still needs a restart.
  secRef <- newIORef (Right secCfg)
  -- The cron program gate (design D2): the operator's `[cron]
  -- allowed_programs`, resolved once at boot the way the runner resolves a
  -- candidate — `~\/` expanded, canonical when the path exists. An entry that
  -- is not absolute or `~\/` cannot be allowed, so it is dropped with one
  -- warning naming it (ignoring only narrows the list). The list is read at
  -- fire time from this boot snapshot; a hand edit needs a restart.
  cronAllowedPrograms <- do
    let sealHome = spHome paths
        userHome = takeDirectory sealHome
        entries = allowedProgramsFromSecurity secCfg
        good e = "/" `T.isPrefixOf` e || "~/" `T.isPrefixOf` e
        expand t
          | t == "~" = userHome
          | "~/" `T.isPrefixOf` t = userHome <> T.unpack (T.drop 1 t)
          | otherwise = T.unpack t
    forM_ (filter (not . good) entries) $ \raw ->
      logIO logger WarningS (ls ("cron: allowed_programs entry ignored (not an absolute path or ~/...): " <> raw))
    canon <- mapM (\raw -> do
                    let fp = expand raw
                    ex <- doesPathExist fp
                    if ex then canonicalizePath fp else pure fp)
                  (filter good entries)
    pure (Set.fromList canon)
  -- The PATH a bare program name is searched in, read once for the same reason.
  cronPathEnv <- splitSearchPath . fromMaybe "" <$> lookupEnv "PATH"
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

  -- Access control is resolved ONCE here, before any channel is forked or any
  -- port is bound, so the refuse-to-start matrix (design §10) runs first.
  let gwCfgForAccess = gatewayConfigFromSecurity secCfg
  let gwCfgAccess = case mCliStaticDir of
        Just dir -> gwCfgForAccess { gcStaticDir = Just (T.pack dir) }
        Nothing  -> gwCfgForAccess
  -- TLS is validated before anything binds. A half-configured certificate/key
  -- pair is a boot refusal rather than a handshake failure on the first
  -- connection, where the message would be about a cipher, not a typo.
  case tlsConfigError gwCfgAccess of
    Just err -> do
      logIO logger ErrorS ("gateway: " <> ls err)
      ioError (userError (T.unpack err))
    Nothing -> pure ()
  -- `host` is handed to Warp, so an unusable value is a boot refusal rather
  -- than a string in a log line: a malformed or unresolvable host used to be
  -- harmless (it only fed the printed URL) and now aborts inside Warp, after
  -- the banner. Both halves run here, beside the TLS check, before anything
  -- binds.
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
  -- TLS paths default under keys/tls, so `tls = true` is the whole
  -- configuration. A missing pair is generated with openssl rather than left
  -- to the operator; see 'Seal.Security.TlsCert' for why that is not a
  -- substitute for a trusted certificate.
  --
  -- A pair Seal generated at the default paths is Seal's to maintain: it is
  -- replaced when it cannot serve a browser a legal certificate. A pair the
  -- operator pointed at with tls_cert/tls_key is never validated or replaced.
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
  -- The §10 matrix runs here, before any channel is forked or port bound.
  bootInputs <- preflight paths
  let planResult = bootInputs >>= bootPlan (BindCoordinates (gcHost gwCfgAccess)
                                                             (gcPort gwCfgAccess))
  access <- case planResult of
    Left refusal -> do
      let reason = bootRefusalMessage refusal
      logIO logger ErrorS ("access control: " <> ls reason)
      ioError (userError (T.unpack reason))
    -- Serving HTTPS makes the https origin authoritative; a verified origin
    -- that still says http:// would fail every ceremony's origin check.
    Right plan -> case tlsOriginError (tlsEnabled gwCfgAccess) (bpOrigin plan) of
      Just err -> do
        logIO logger ErrorS ("gateway: " <> ls err)
        ioError (userError (T.unpack err))
      Nothing -> do
        -- @--no-enrollment-token@: the operator asserts the network is
        -- secured (firewall/VPN), so a 'CliWindow' grant (no secret) is
        -- minted instead of a 'CliToken' grant. The browser can enroll a
        -- passkey without pasting a token. Passkey auth stays enabled —
        -- this is not @mode = "none"@.
        let adjustedPlan = if noEnrollToken
              then plan { bpMintGrant = CliWindow <$ bpMintGrant plan }
              else plan
        newAccessControlHandle paths adjustedPlan
  printAccessControlBanner paths access
  mHandle <- tryOpenVault paths secCfg logger
  ref     <- newIORef mHandle
  -- Finish or undo any promotion a crash interrupted before serving requests.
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
  -- The Ollama readiness cache (design D2.4/D2.5), created before the
  -- 'ProviderRuntime' that carries its read side and long before
  -- @let deps = ApiDeps@ / 'runGateway' (DoD 23).
  --
  -- The manager is @mgr@, the PROVIDER manager — never 'gatewayManager', which
  -- installs a @managerModifyRequest@ stamping @Authorization: Bearer
  -- <gateway service token>@ onto every request. Building the probe on that
  -- manager would ship the gateway's service token to an operator-set
  -- @base_url@ (design D2.9).
  --
  -- 'pcReadConfig' re-reads config.toml per refresh (design D2.10), mirroring
  -- the @adProviders@ seam, so an edited @base_url@ takes effect without a
  -- restart.
  let loadProbeCfg = fromRight defaultRuntimeConfig <$> loadRuntimeConfig cfgPath
  -- Created here, before the probes, so a change in what Ollama answers can
  -- tell open pages.
  broker <- newStreamBroker 1024
  probes <- mkOllamaProbes (defaultProbesConfig mgr loadProbeCfg)
    { pcOnChange = broadcastChanged (Just broker) ChangedProviders }
  -- Warm the cache at startup, non-blocking: 'oprRefresh' forks and returns, so
  -- the first @\/api\/providers@ is not blank and the HTTP bind is never
  -- delayed.
  oprRefresh probes
  -- Ollama cannot tell Seal when it starts, stops or gains a model, so while a
  -- page is open Seal asks it again once the cached answer is due; a changed
  -- answer is announced (above), and the pages read it again.
  void (forkIO (forever (do
    threadDelay defaultTtlMicro
    watching <- (> 0) <$> subscriberCount broker
    when watching (oprRefresh probes))))
  let pr = ProviderRuntime
            { prConfigPath  = cfgPath
            , prVault       = rt
            , prManager     = mgr
            , prCallCounter = callCounter
            -- Created earlier and shared with the gateway's ApiDeps. The TUI
            -- builds its own inline probes; this ProcessRuntime is the
            -- gateway's, and @\/provider list@ run inside a gateway-hosted CLI
            -- session can share the cache.
            , prOllamaReadiness = oprReadiness probes
            }
      cfgRoot = spConfig paths
  ensureConfigRepo cfgRoot
  let repo = openConfigRepo cfgRoot
  embedding <- resolveEmbeddingBackend (rcEmbedding cfg) (spHome paths)
  backends0 <- newBackends paths repo embedding
  -- Publish the sub-agent runtime so an interrupt during the gateway run can
  -- log exactly which children are being taken down with the process
  -- ('Seal.Command.Shutdown').
  writeIORef runtimeRef (Just (bRuntime backends0))
  -- Cron fire delegate: creates a fresh session and runs the job's prompt
  -- through the web turn path. The delegate closes over an IORef that is
  -- filled once 'sendDeps' is constructed (below) — this breaks the
  -- circular dependency (Backends → scheduler → delegate → SendDeps →
  -- Backends). Until the IORef is filled, the delegate returns an error
  -- (the scheduler records a Failed run, same as the old stub, but only
  -- for the brief window before sendDeps exists).
  cronSendDepsRef <- newIORef (Nothing :: Maybe SendDeps)
  -- The schedule store the scheduler and its run updates write through: each
  -- saved change (last run, run count, switching off) tells open pages.
  let cronStore = announceCronWrites (Just broker) (bCronStore backends0)
  -- Cross-session audit log: set up the process-global audit logger.
  -- Writes monthly-rotated files under @~\/.seal\/audit\/@, capturing the
  -- config repo's git HEAD hash on each write, and tells open pages when an
  -- audited agent write changed what they show.
  setAuditLogger ((fileAuditSinkWithGit (auditDir paths) (gitShortHead repo))
    { asOnWrite = announceAudited (Just broker) })
  -- The last real provider call's outcome, from finished turns and
  -- provider tests, for the health check. Nothing calls a provider to fill it.
  providerOutcomeVar <- newTVarIO Nothing
  -- When the scheduler last ticked, for the health check.
  lastTickVar <- newTVarIO Nothing
  -- What the health checks read: memory and local settings only.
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
  -- Something a health check reads changed: send the summary if it differs.
  let healthChanged = announceHealthIfChanged healthNotifier
        `catch` \(_ :: SomeException) -> pure ()
  -- A failed turn that says something about the provider updates its
  -- health check.
  let noteTurnFailure notice =
        for_ (providerOutcomeOf (tfCause (_turnFailureNotice_failure notice)) (_turnFailureNotice_at notice)) $ \o -> do
          atomically (writeTVar providerOutcomeVar (Just o))
          healthChanged
  -- Per-fire completion handlers, keyed by the session id the fire minted.
  -- Keyed rather than a single slot because up to csMaxConcurrent fires can be
  -- in flight at once. An entry is inserted before the turn is forked and
  -- removed by the handler after it fires once, so a later turn on the same
  -- session cannot observe a stale handler. Sessions with no entry (every
  -- non-cron session) make sdTurnComplete a no-op.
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
      -- Start one cron session and send it @prompt@. Today's path for a
      -- message schedule, and what a program schedule's "Message the agent
      -- after the run" uses, with the composed prompt (design D5).
      openCronSession :: CronJob -> T.Text -> IO (Either T.Text SessionId)
      openCronSession job prompt = do
        mSendDeps <- readIORef cronSendDepsRef
        case mSendDeps of
          Nothing -> pure (Left "cron fire delegate: sendDeps not yet initialized")
          Just sendDeps
            -- A prompt that starts with '/' is routed by handleSend to the
            -- slash-command path, which never starts a plain turn — so no
            -- completion would ever be reported and the run would look wedged.
            -- Reject it here, at fire time, as a run failure the operator can
            -- see in the run history and (via checkAutoDisable) get notified
            -- about, rather than silently losing it.
            | "/" `T.isPrefixOf` T.stripStart prompt ->
                pure (Left "cron prompt must not start with '/': slash commands do not start a turn, so the run could never complete")
            | otherwise -> do
            -- Resolve the agent def id from the job, falling back to the
            -- configured default. The job's agent_def_id is a raw Text;
            -- validate it through the smart constructor.
            cronCfg <- loadCfgLocal
            (mAgent, mProv, mModel) <- resolveDefaultAgent (bAgentDefs backends0) cronCfg
            let (cfgProv, cfgModel) = defaultSessionSelection cronCfg
                mJobAgent = case cjAgentDefId job of
                  Just raw -> case mkAgentDefId raw of
                    Right aid -> Just aid
                    Left _ -> Nothing
                  Nothing -> mAgent
                -- The job's own provider/model override comes first, then
                -- the bound agent def's override, then Seal's configured
                -- default. The two fields are independent: a job that sets
                -- neither resolves exactly as it did before this feature, and
                -- a model with no provider applies to whichever provider
                -- resolves. An absent job field is 'Nothing', so the
                -- resolution chain is unchanged for every other caller.
                provider = fromMaybe (fromMaybe cfgProv mProv) (cjProvider job)
                model = fromMaybe (fromMaybe cfgModel mModel) (cjModel job)
            meta <- newSession paths provider model "cron" mJobAgent Nothing
            let sid = smId meta
            -- Register the completion handler BEFORE forking the turn: the turn
            -- can finish (or fail) as soon as it starts, and a completion with
            -- no registered handler would be dropped, leaving the run looking
            -- in-flight forever — the bug this all exists to fix.
            registerCronHandler (sessionIdText sid) $ \outcome -> do
              now <- getCurrentTime
              csUpdateRun cronStore (cjId job)
                (applyRunOutcome now outcome)
              case outcome of
                Left _ ->
                  checkAutoDisable cronStore (\_ -> pure ()) now job
                Right _ -> pure ()
              unregisterCronHandler (sessionIdText sid)
            void (forkIO (void (handleSend sendDeps sid Nothing prompt)))
            pure (Right sid)
      -- ---------------------------------------------------------------------
      -- Program schedules (design D5): the gate, the fork and the completion
      -- live in 'Seal.Cron.Runner'; this is the wiring.
      -- ---------------------------------------------------------------------
      -- The runner's dependencies: the boot-time allow-list, the home and
      -- Seal-home paths, the PATH, the time limit, and the local executor.
      -- The executor is the local arm only: a program runs on the machine
      -- Seal runs on (requirements constraint 3), never on a remote machine.
      programRunnerDeps :: CronJob -> RunnerDeps
      programRunnerDeps job = RunnerDeps
        { rdAllowed = cronAllowedPrograms
        , rdHome = takeDirectory (spHome paths)
        , rdSealHome = spHome paths
        , rdPathEnv = cronPathEnv
        , rdLimitSecs = limitSeconds
        , rdResolve = \fp -> do
            ex <- doesPathExist fp
            if ex then Just <$> canonicalizePath fp else pure Nothing
        , rdRun = \spec -> do
            -- 'uioProgramRun' ignores the workspace root (the working
            -- directory travels in the spec), so any root builds the same
            -- executor; the seal home is passed to keep the argument honest.
            res <- uioProgramRun (mkLocalUntrustedIO (WorkspaceRoot (spHome paths)))
                     Nothing spec
            pure $ case res of
              Left err -> Left (renderUntrustedErr err)
              Right outcome -> Right outcome
        , rdWriteRun = csUpdateRun cronStore
        , rdAnnounce = broadcastChanged (Just broker) ChangedSchedules
        , rdOpenSession = openCronSession
        , rdOnFailed = \now _run -> checkAutoDisable cronStore (\_ -> pure ()) now job
        }
      limitSeconds :: Int
      limitSeconds =
        let ttc = toolTimeoutConfig cfg
        in max 1 (min (ttcMaxSeconds ttc) (ttcDefaultSeconds ttc))
      cronFireDelegate :: CronFireDelegate
      cronFireDelegate job now = case cjTask job of
        CtMessage _ -> do
          -- Today's path, byte-identical: the message schedule's run opens a
          -- session with the job's message.
          eSid <- openCronSession job (jobPrompt job)
          pure (fmap CronSessionStarted eSid)
        CtProgram _ ->
#if defined(REMOTE_ONLY_UNTRUSTED)
          -- This build has no local executor; a cron program runs on the
          -- machine Seal runs on, which it does not have (design D5). The
          -- program wiring below is still compiled (it is the same source in
          -- both builds) but never called: 'programRunnerDeps' is named here so
          -- the compiler does not drop it as unused and the hardening stays a
          -- compile-time fact rather than a deleted import.
          do
            let _unusedWiring = (programRunnerDeps job, startProgram, now)
            pure (Left "cron programs run on the machine Seal runs on, which this build does not have")
#else
          do
            eStarted <- startProgram (programRunnerDeps job) job now
            pure (fmap (const CronProgramStarted) eStarted)
#endif
  -- Wire the fire delegate into the backends so CRON_MANAGE action=trigger
  -- (and any other consumer of bCronFire) can fire jobs too, not just the
  -- scheduler. The original backends had bCronFire = Nothing. Shadow the
  -- binding so all downstream consumers (chanDeps, sendDeps, ApiDeps) see
  -- the wired delegate.
  let backends = backends0 { bCronFire = Just cronFireDelegate }
      -- What agent turns write through: the same stores, each telling open
      -- settings pages when a write is saved. The API keeps 'backends', as
      -- its routes announce their own saves.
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
  -- Mark the sessions whose last turn failed, the cut-off turns recorded
  -- above included.
  restoreFailedLastTurns broker (sessionsRoot paths)
    `catch` (\e -> logIO logger WarningS
                 (ls ("failed sessions: startup scan failed: " <> T.pack (show (e :: SomeException)))))
  -- Mark the sessions still waiting for an answer to a question the last
  -- process had open.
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
  -- Start the cron scheduler (background thread).
  cronStopSignal <- newTVarIO False
  let cronScheduler = CronScheduler
        { csStore = cronStore
        , csFireDelegate = cronFireDelegate
        , csClock = do
            -- Read once per tick, so it also tells the health check the
            -- scheduler is alive.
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
  -- W4: the source-control repo registry handle (closes over
  -- repos.toml). Built once at startup and threaded into ApiDeps for
  -- /api/repos CRUD. The handle's rrhList/rrhMutate re-read the file on
  -- each call so mutations from other processes are reflected.
  repoRegH <- mkRepoRegistryHandle (reposFilePath paths)
  -- W5: the /repo slash command's test seam. The ls-remote arm runs real
  -- git against repoCloneStateDir; the vault-list arm backs the /repo info
  -- non-blocking vault-key advisory. The vault handle (mHandle) may be
  -- 'Nothing' if the vault is not configured — in that case /repo test
  -- surfaces 'vault locked' (fail-closed) and /repo info skips the advisory.
  repoSeam <- mkRepoTestSeam rt repoRegH agentRegH paths
  -- The repository access check (POST /api/repos/:id/check). It runs here,
  -- on the control plane, where the vault is: the token never travels to an
  -- execution machine for a check. The probe uses the PROVIDER manager
  -- @mgr@, never 'gatewayManager' (which adds Seal's service token to every
  -- request). One check per repository at a time.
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
  -- The branches New session offers: the same probe, reading further.
  repoBranchesGate <- newSingleFlight
  let repoBranches sr = singleFlight repoBranchesGate (srId sr) $ do
        res <- listRepoBranches repoCheckDeps sr
        forM_ res (logIO logger InfoS . ls . branchesLogLine sr)
        pure res
  -- W5: persisting tab handle. Load the persisted tab list, drop tabs whose
  -- session.json is missing on disk (stale), and seed the TVar. Harness tabs
  -- (BoundHarness) are kept as-is; the periodic reconcile sweep (run later)
  -- re-resolves their liveness and marks missing windows 'orphaned'. No
  -- broadcast at boot (no WS client connected yet); the first subscriber's
  -- broadcast trigger refreshes the sidebar.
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
  -- Persisting cursor store: load + seed so existing Telegram/Signal
  -- conversations re-resolve to their prior sessions (carrying the user's
  -- /model use choice) after a seal serve restart. A cursor pointing at a
  -- session whose session.json is missing degrades gracefully —
  -- resolveTabSession returns Nothing and the loop mints a fresh session
  -- on the next message (exactly as if the cursor were absent). No
  -- boot-time stale sweep is needed.
  cursorsH <- newPersistingCursorStore (cursorMapPath paths)
  mCursors <- loadCursorMap (cursorMapPath paths)
  for_ mCursors (seedCursorStore cursorsH)
  -- Persisting watch-state store: load + seed so a conversation's
  -- watch-all-tabs mode is restored after a @seal serve@ restart.
  -- Mirrors the cursor-store boot path above.
  watchState <- newPersistingWatchState (saveWatchMap (watchMapPath paths))
  mWatch <- loadWatchMap (watchMapPath paths)
  for_ mWatch (seedWatchState watchState)
  reg     <- newHarnessRegistry
  tmuxR   <- mkRealTmuxRunner
  uiState <- newUiStateHandle paths
  askReply <- newAskReplyStore 0  -- 0 = block indefinitely (no timeout); a
                                 -- future phase may surface a configurable
                                 -- per-session timeout.
  adoptionState <- newAdoptionState
  approvals <- newApprovalCache
  -- Build an in-memory active session (NOT persisted to disk) so the
  -- active-session ref has valid provider/model fallbacks. The session
  -- only lands on disk when the user sends the first message (the web send
  -- handler writes the transcript to the session dir). This avoids
  -- polluting the sessions list with an empty session on every `seal serve`.
  sessionMeta <- initSessionMeta paths cfg (bAgentDefs backends) Nothing
  activeRef   <- newIORef sessionMeta
  -- Build the shared ChannelDeps early so the reply registry + write locks
  -- can be shared with the web send handler (SendDeps). The cursor store,
  -- reply registry, and write locks are created inside newChannelDeps.
  let loadCfg = fromRight defaultRuntimeConfig <$> loadRuntimeConfig cfgPath
      -- The channel CloneDeps need "is the untrusted plane another machine"
      -- for the deploy-key clone path. allow_localhost = false is exactly that
      -- state: no local executor, so every call must reach a named machine.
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
      -- The /new command for the web: mints a fresh session, swaps srActive,
      -- inserts a new tab into the TabsHandle, swaps srActive to the new
      -- session, and returns the old sid. When -r/--repo is given, the
      -- repo is cloned via SETUP_REPO (same as the web "Set up repo").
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
      -- The slash-command registry is built from the shared
      -- 'coreCommandSpecs' (the channel-agnostic core: vault, provider,
      -- session, model, agent, tab, stop, terseGrammar, new, repo) plus
      -- the web's call/skill placeholders. 'runSlash' rebuilds call/skill
      -- AND stop per-request via 'replaceCallSkillSpecs' so those commands
      -- target the request's explicit 'SessionId' (the web is
      -- multi-session; srActive is not authoritative). The placeholders
      -- here never run.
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
          -- ^ ONE shared instance: turns (web + channels), /call dispatches,
          -- and GET /api/sessions/:id/agents all hit the same cache.
        , sdAttachments = attachmentStore
        , sdHostKeyAdoption = Just (mkHostKeyAdoptionWeb adoptionState (Just broker) askReply)
          -- ^ Per-session TOFU adoption over one process-wide state; the
          -- question is delivered through the session's ask store.
        , sdMkWorker    = Nothing
          -- ^ Production: always use the real 'buildWorker' →
          -- 'mkDelegateWorker' path. The 'sdMkWorker' seam is for gateway
          -- API integration tests only.
        , sdResolveProviderOverride = Nothing
          -- ^ Production: resolve child providers via the real
          -- 'resolveChild'. The seam is for gateway API integration tests
          -- only (orchestrator children running scripted turns).
        , sdMkWorkerStubDepth = 2
        , sdWakeMutex = wakeMutex
        , sdEnableIdleWake = True
          -- ^ Irrelevant in production ('sdMkWorker' is 'Nothing'); the
          -- default keeps the depth-conditional stub semantics coherent.
        , sdOnTurnFailure = Just noteTurnFailure
        , sdOnProviderAnswered = Just $ do
            now <- getCurrentTime
            atomically (writeTVar providerOutcomeVar (Just (ProviderAnswered now)))
            healthChanged
        }
  -- Publish the fully-constructed sendDeps to the cron fire delegate so
  -- the scheduler can start spawning sessions for due jobs.
  writeIORef cronSendDepsRef (Just sendDeps)
  -- Build the gateway config (from the [gateway] section or the default)
  let gwCfg = gwCfgTls
  -- The WS stream server's liveness, published through /api/health. The
  -- ref is created BEFORE the ApiDeps that reads it and is filled in by
  -- the WS server thread once it has attempted its bind. Reporting the
  -- CONFIGURED port unconditionally was the bug: a WS that failed to bind
  -- (port already in use) still advertised the dead port, so the frontend
  -- connected to a non-WebSocket port and its transcript froze.
  wsHealthRef <- newIORef (StreamHealth "starting" (gcPort gwCfg))
  -- File explorer: enabled by default (file_explorer_enabled = true).
  -- The operator can disable it via [gateway] file_explorer_enabled = false.
  -- The handle is built from the security
  -- config: local mode → mkLocalFileExplorer, remote mode with SSH →
  -- mkRemoteFileExplorer, remote mode without SSH → mkFailClosedFileExplorer
  -- (fail-closed — NOT a local fallback, per architect review).
  let fileExplorerEnabled = fromMaybe True (gcFileExplorerEnabled gwCfg)
      downloadPromptBytes = fromMaybe 268435456 (gcFileDownloadPromptBytes gwCfg)
      downloadChunkBytes  = fromMaybe 4194304 (gcFileDownloadChunkBytes gwCfg)
      downloadAllowBlocked = fromMaybe False (gcFileDownloadAllowBlocked gwCfg)
      -- Ceiling for an inline image preview. 32 MiB comfortably covers
      -- camera and phone photos while bounding gateway memory and the
      -- per-file remote transport.
      mediaPreviewBytes = 33554432
  -- The explorer follows the session machine, whose coordinates now live in
  -- machines.toml. WU-6b makes this per-session rather than once-at-boot; until
  -- then it is built from the registry's session machine at boot, which is the
  -- same machine every session starts on.
  mExplorerSsh <- do
    eReg <- resolveRegistryForSecurity paths secCfg
    pure $ case eReg of
      Left _ -> Left ()
      Right machReg -> case resolveRegistryTarget machReg Nothing of
        Right (_, MtSsh sshCfg) -> Right sshCfg
        _                       -> Left ()
  fileExplorer <- case mExplorerSsh of
    -- WU-1: split ceilings — viewer reads stay at maxScanBytes (128 KiB),
    -- downloads use a 4 MiB chunk size (full config wiring comes in WU-2).
    Left () -> pure (mkLocalFileExplorer maxScanBytes downloadChunkBytes)
    Right sshCfg -> mkRemoteFileExplorer sshCfg mkRealRemoteRunner maxScanBytes downloadChunkBytes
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
            -- The configured-provider list is computed on each request so
            -- newly-added credentials are reflected without a restart. Both
            -- inputs are re-read: the vault handle from the same ref the
            -- commands use, and config.toml from disk — a provider whose
            -- *credential* arrives through the vault, but whose *endpoint*
            -- (`[providers.openai-compatible] base_url`) arrives through the
            -- config, is only "configured" once both are visible.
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
        -- The setup endpoints' real seams: the provisioning core and a
        -- provider resolver that re-reads config.toml + the vault handle on
        -- every call (so a provider saved during setup is what a
        -- Test-connection ping actually reaches).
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
                    -- The running gateway's view, so the new-machine picker
                    -- stops offering `local` without a restart.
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
  -- The WS stream server is MOUNTED in the HTTP application (same port),
  -- so there is no second listener and no second port to collide with.
  --
  -- The Origin allowlist is the configured list PLUS origins derived from
  -- the HTTP server's host + port. A wildcard host (0.0.0.0) means "bind all
  -- interfaces" — the browser may reach the server via any of them, so we
  -- can't enumerate the allowed origins ahead of time. In that case, pass an
  -- empty allowlist to the WS guard, which triggers wildcard mode (accept
  -- any Origin) — overriding even the default loopback origin. For a specific
  -- host, derive the origin + prepend it to the configured list.
  let isWildcard = gcHost gwCfg == "0.0.0.0" || gcHost gwCfg == "::"
      -- The scheme has to match what clients actually reach: with TLS on they
      -- send an https Origin, and an http-only allowlist would reject the
      -- WebSocket handshake.
      scheme = if tlsEnabled gwCfg then "https" else "http"
      httpOrigins = [ scheme <> "://" <> gcHost gwCfg <> ":" <> T.pack (show (gcPort gwCfg))
                    | not isWildcard ]
      origins = if isWildcard
                  then []  -- wildcard host → empty allowlist → Stream.hs accepts any
                  else httpOrigins <> gcAllowedOrigins gwCfg
      guard = StreamGuard
        { sgAllowedOrigins = origins
        , sgGlobalCap = 1024
        , sgTabsHandle = tabsH
        , sgPaths = paths
        , sgHeartbeatSeconds = 30
        , sgAccessControl = Just (naHandle access)
        }
  -- The WS server shares the HTTP listener, so it is up as soon as the
  -- HTTP server is. Record that in the health state the /api/health
  -- endpoint publishes.
  writeIORef wsHealthRef (StreamHealth "up" (gcPort gwCfg))
  logIO logger InfoS ("WS stream server mounted on the same port ("
    <> ls (gcHost gwCfg <> ":" <> T.pack (show (gcPort gwCfg))) <> ")")
  -- Periodically clear stale "thinking" sessions (a safety net for a turn
  -- that died without its bracket cleanup broadcasting idle). Runs every 5
  -- minutes and clears only sessions that have been SILENT for 30 minutes
  -- — every entry/tool-call broadcast refreshes the session's stamp — and
  -- are not busy (no turn in flight, no running background children). A
  -- long turn that is still producing output is never cleared: reporting
  -- it idle mid-turn mis-sorts the sidebar, drops the chat channels'
  -- /watch state, and closes a /bg connection.
  _ <- forkIO $ forever $ do
    threadDelay (5 * 60 * 1_000_000)
    void (reconcileStaleThinking broker
            (\sid -> or <$> sequence
              [ sessionTurnInFlight (sdLocks sendDeps) sid
              , hasRunningChildren (bRuntime backends) sid
              , isRunningPeer (bRuntime backends) sid ])
            (30 * 60))
  -- Fork channel listeners for any configured channel. Each channel gets
  -- its own askReply store; the tab list is shared (passed by the
  -- listener). The channels connect to the gateway as clients (HTTP + WS)
  -- via the 'seal-chat-channels' package. Iterates 'rcChannels' (design
  -- §3.5): each entry is resolved and forked; failures log a warning.
  forkChatChannels logger gwCfg mgr (naServiceToken access) cfg mHandle watchState
  -- Run the HTTP gateway (blocks). A non-loopback bind is allowed in every
  -- configuration; it is warned about, never refused (see 'runGateway').
  runGateway logger (Just (naHandle access)) gwCfg deps guard broker

-- | Build the /repo command's 'RepoTestSeam' from the live vault runtime +
-- paths. The 'VaultRuntime' holds the 'IORef' of the (maybe) live
-- 'VaultHandle'; when the vault is unconfigured/locked ('Nothing' in the
-- ref), @rtsLsRemote@ fails closed to 'CloneVaultError VaultLocked' (via
-- 'Clone.resolveVaultHandle') and @rtsVaultList@ returns 'Left VaultLocked'
-- (/repo info shows the locked advisory). Mirrors 'vaultGetByName' in
-- 'Seal.ISA.Ops.Secret'.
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

-- | Take the per-@SEAL_HOME@ daemon lock for the life of this process.
--
-- Refuses rather than queueing: two daemons on one @SEAL_HOME@ would fight for
-- the same port and the same transcript directories, and the second one is
-- always a mistake. The returned lock is never released explicitly — process
-- exit is the release.
claimSealHome :: SealPaths -> IO ServeLock
claimSealHome paths = do
  locked <- acquireServeLock (serveLockPath paths)
  case locked of
    Left err -> ioError (userError (T.unpack err))
    Right lock -> pure lock

-- | Open the vault if both recipient and identity are configured. Mirrors
-- 'Seal.Tui.tryOpenVault'; duplicated to keep this module standalone.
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

-- ---------------------------------------------------------------------------
-- Channel listener forking
-- ---------------------------------------------------------------------------

-- | Does the session.json backing a 'BoundSession' tab exist on disk? Used
-- at boot to drop stale tabs (the session was deleted out-of-band). Harness
-- tabs (BoundHarness) are always kept (the reconcile sweep handles them).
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

-- ---------------------------------------------------------------------------
-- Chat-channel fork functions (gateway-API-client implementation)
-- ---------------------------------------------------------------------------
-- | The address a co-located chat channel uses to reach the gateway. A
-- wildcard bind is not dialable, so it maps to loopback.
clientHostFor :: Seal.Gateway.Config.GatewayConfig -> T.Text
clientHostFor gwCfg
  | Seal.Gateway.Config.gcHost gwCfg == "0.0.0.0" = "127.0.0.1"
  | otherwise = Seal.Gateway.Config.gcHost gwCfg

-- | The manager every chat channel uses to call the gateway API.
--
-- It carries the process-local service token, so the channel passes the
-- access-control gate without a browser passkey session, and under TLS it
-- trusts the gateway's own PEM certificate: the generated pair is
-- self-signed, so the system store cannot verify it. The token is injected by
-- the manager rather than threaded through every 'HttpClient' call.
gatewayManager
  :: SealLogger
  -> Seal.Gateway.Config.GatewayConfig
  -> T.Text   -- ^ Client host
  -> T.Text   -- ^ Gateway service token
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

-- | Fork a single resolved chat channel. This is the post-resolution body
-- extracted from the former monolithic @forkNewSignalChatChannel@ /
-- @forkNewTelegramChatChannel@ (design §3.5): resolution has already
-- happened ('resolveChannelConfig' in the caller); this function builds the
-- gateway-client transport and forks 'withSignalChatChannel' or
-- 'withTelegramChatChannel'. The existing library functions are reused
-- unchanged. The 'ChannelId' is used only for diagnostic logging.
forkResolvedChannel
  :: SealLogger
  -> Seal.Gateway.Config.GatewayConfig
  -> Manager
    -- ^ Gateway API manager (pinned to the gateway certificate under TLS).
  -> Manager
    -- ^ Shared manager for Telegram's own API.
  -> T.Text
    -- ^ Gateway service token (sent on the WS handshake).
  -> ChannelId
  -> ResolvedChannel
  -> WatchState
  -> IO ()
forkResolvedChannel logger gwCfg gwMgr mgr serviceToken chanId resolved watchState = do
  let clientHost = clientHostFor gwCfg
      -- The WS stream is served on the SAME port as the HTTP API. When the
      -- gateway serves TLS, the channel client must speak https/wss too and
      -- trust the gateway's own certificate: plain http against the TLS
      -- listener fails with 'InsecureConnectionDenied', and the generated
      -- certificate is self-signed, so the system store cannot verify it.
      chatGwCfg = ChatTypes.mkGatewayConfig clientHost
        (Seal.Gateway.Config.gcPort gwCfg)
        (tlsEnabled gwCfg)
        (Seal.Gateway.Config.gcTlsCert gwCfg)
      -- The WS handshake also passes the access-control gate, so the
      -- channel's connection carries the same service token as its HTTP
      -- calls (which the manager injects).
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
      -- Register the bot's command menu (/help on Telegram shows it) from
      -- the gateway's slash-command registry. Forked: the chat listeners are
      -- started before 'runGateway' binds the HTTP port, so an immediate
      -- fetch always races the bind — 'registerWithRetry' retries for ~10s.
      -- Failure is non-fatal (the bot still works; the menu is stale).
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


-- ---------------------------------------------------------------------------
-- Access-control boot banner
-- ---------------------------------------------------------------------------

-- | Print the boot banner through the gateway's banner module, deciding the TTY
-- case here because only the process knows what its stderr is.
printAccessControlBanner :: SealPaths -> NewAccess -> IO ()
printAccessControlBanner paths access = do
  stderrIsTTY <- hIsTerminalDevice stderr
  printAccessControlBannerTo stderrIsTTY (TIO.hPutStrLn stderr) paths access

-- | Fork chat-channel listeners for every entry in 'rcChannels' (design
-- §3.5). Each 'ChannelConfig' is resolved via the pure
-- 'resolveChannelConfig'; the caller pre-fetches the vault token for
-- Telegram channels via 'vhGet' + 'telegramVaultKeyFor'. A channel that
-- fails resolution logs a warning rather than crashing serve startup.
-- Replaces the former single-fork @forkNewSignalChatChannel@ /
-- @forkNewTelegramChatChannel@.
forkChatChannels
  :: SealLogger
  -> Seal.Gateway.Config.GatewayConfig
  -> Manager
  -> T.Text
    -- ^ Gateway service token.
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
      -- Pre-fetch the vault token for Telegram channels (IO); Signal
      -- channels pass Nothing (the account lives in config, not the vault).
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
