{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
-- | A gateway you can actually talk to, assembled from the public surface.
--
-- An out-of-tree channel test suite cannot mirror 'ApiDeps' (35 fields) or
-- 'SendDeps' (37); this module owns that assembly. 'withTestGateway' builds
-- the deps, binds a real gateway on an ephemeral localhost port (HTTP + WS
-- on one port, as production does), and hands back the port, the service
-- token, the token-bearing manager, the scripted provider ref, the
-- turn-completion feed, a transcript reader and the temp 'SealPaths'.
--
-- Everything it resolves lives under the bracket's own
-- 'withSystemTempDirectory' tree: nothing touches @~/.seal/@, and no
-- machines.toml is written (an empty machine registry is what keeps the
-- ssh-mux CAF from being forced).
module Seal.TestSupport.Gateway
  ( TestGateway (..)
  , TestGatewayOptions (..)
  , TestUntrustedExec (..)
  , defaultTestGatewayOptions
  , withTestGateway
  ) where

import Control.Concurrent (newEmptyMVar, putMVar, takeMVar)
import Control.Concurrent.Async (race)
import Control.Exception (bracket)
import Control.Monad (forM_, when)
import Data.Aeson (Value)
import Data.IORef (IORef, newIORef)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Network.HTTP.Client (Manager, defaultManagerSettings, newManager)
import Network.Socket (close)
import Network.Wai (Application)
import Network.Wai.Handler.Warp
  ( defaultSettings, openFreePort, runSettingsSocket, setBeforeMainLoop
  , setHost, setPort )
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Timeout (timeout)

import Control.Concurrent.STM (TQueue, atomically, newTQueueIO, readTQueue, writeTQueue)
import Seal.Command.Provider (ProviderRuntime (..))
import Seal.Command.Serve (gatewayManager)
import Seal.Command.Tab (noTabCloseNotifier)
import Seal.Config.BootPlan (BootPlan (..))
import Seal.Config.Paths
  ( SealPaths (..), machinesFilePath, repoKeysDir, securityFilePath, sshAgentsDir )
import Seal.Config.File (RuntimeConfig (..), updateRuntimeConfig)
import Seal.Config.Security
  ( SecurityConfig (..), UntrustedExecFileConfig (..), WriteMode (..)
  , defaultSecurityConfig, saveSecurityConfig )
import Seal.Core.Backends (Backends (..), newBackends)
import Seal.Core.Types (ModelId (..), SessionId)
import Seal.Gateway.AccessControl (NewAccess (..), newAccessControlHandle)
import Seal.Gateway.API (ApiDeps (..))
import Seal.Gateway.Attachments (newAttachmentStore)
import Seal.Gateway.Config (GatewayConfig (..), defaultGatewayConfig)
import Seal.Gateway.Send (SendDeps (..), newSessionWakeMutex)
import Seal.Gateway.Server (gatewayAppWithStream)
import Seal.Gateway.Setup (stubSetupDeps)
import Seal.Gateway.Stream (StreamGuard (..), StreamHealth (..))
import Seal.Gateway.StreamBroker (newStreamBroker)
import Seal.Gateway.Transcript (readTranscriptEntries, showIso)
import Seal.Git.Repo (ensureConfigRepo, openConfigRepo)
import Seal.Handles.AskReply (newApprovalCache, newAskReplyStore)
import Seal.Security.Adoption (ConsentChannel (CcWeb))
import Seal.Web.UiState (newUiStateHandle)
import Seal.Handles.Harness (HarnessError (HeTmuxMissing))
import Seal.Harness.Registry (newHarnessRegistry)
import Seal.Harness.Tmux (TmuxRunner (..))
import Seal.Command.Spec (mkRegistry)
import Seal.ISA.RepeatDetect (newSessionRepeatRegistry)
import Seal.Ingest (emptyChain)
import Seal.Logging.Logger (testSealLogger)
import Seal.Memory.Embedding (nullEmbeddingBackend)
import Seal.Providers.Class (CompletionResponse (..), SomeProvider (..))
import Seal.Providers.OllamaReadiness (OllamaReadiness (..))
import Seal.Providers.Registry (knownProviders)
import Seal.Security.Policy qualified as Policy
import Seal.Security.WebAuthn.Types (AccessMode (..))
import Seal.Session.ExecCache (cachedSessionExec, newSessionExecCache)
import Seal.Session.Lock (newReplyRegistry, newSessionLocks)
import Seal.Session.Meta (SessionMeta (..), readSessionMeta)
import Seal.Session.Store (SessionRuntime (..), listSessions, newSessionMeta)
import Seal.SourceControl.AgentRegistry (mkAgentRegistryHandle)
import Seal.SourceControl.Clone (CloneDeps (..))
import Seal.SourceControl.GithubKeys (pinnedGithubKnownHosts)
import Seal.SourceControl.Registry (mkRepoRegistryHandle)
import Seal.Tabs (newTabsHandle)
import Seal.TestSupport.ScriptProvider (ScriptProvider (..))
import Seal.TestSupport.Vault (makeFakeVaultRuntime)
import Seal.Tools.Exec.Abort (newSessionAbortRegistry)
import Seal.Tools.Exec.FileExplorer (mkFailClosedFileExplorer)
import Seal.Tools.Exec.Remote (mkFakeRemoteRunner)
import Seal.Tools.Exec.Types (ExecError (ExecRemoteRequired))
import Seal.Tools.Ssh.Agent (SshAgentEnv (..), mkFakeSshAgentHandle)

-- | What the facade hands back to the test.
data TestGateway = TestGateway
  { tgPort         :: !Int
  , tgBaseUrl      :: !Text
  , tgServiceToken :: !Text
  , tgManager      :: !Manager
  , tgScript       :: !(IORef [CompletionResponse])
  , tgPaths        :: !SealPaths
  , tgDeps         :: !ApiDeps
  , tgSessions     :: !(IO [SessionMeta])
  , tgTranscript   :: !(SessionId -> IO [Value])
  , tgAwaitTurn    :: !(IO (Maybe (SessionId, Either Text ())))
  }

-- | How the test gateway runs untrusted opcodes.
data TestUntrustedExec = TestExecLocal | TestExecDeny
  deriving stock (Eq, Show)

-- | The options record. Every field has a default.
data TestGatewayOptions = TestGatewayOptions
  { tgoScript        :: ![CompletionResponse]
    -- ^ the scripted provider's initial script (default [])
  , tgoUntrustedExec :: !TestUntrustedExec
    -- ^ default 'TestExecLocal', which EXECUTES real untrusted opcodes in
    -- the test process; 'TestExecDeny' runs none
  , tgoMaxTurns      :: !(Maybe Int)
    -- ^ default Nothing; when 'Just' n, writes @max_turns = n@ into config.toml
  , tgoTurnTimeoutUs :: !Int
    -- ^ default 10_000_000; bounds BOTH the @tgAwaitTurn@ wait and the bind wait
  }

defaultTestGatewayOptions :: TestGatewayOptions
defaultTestGatewayOptions = TestGatewayOptions
  { tgoScript        = []
  , tgoUntrustedExec = TestExecLocal
  , tgoMaxTurns      = Nothing
  , tgoTurnTimeoutUs = 10 * 1000 * 1000
  }

-- | Stand up a gateway on an ephemeral localhost port and run @body@.
withTestGateway :: TestGatewayOptions -> (TestGateway -> IO a) -> IO a
withTestGateway opts body =
  withSystemTempDirectory "seal-test" $ \tmp ->
    bracket openFreePort (close . snd) $ \(port, sock) -> do
      ready <- newEmptyMVar
      paths <- mkPaths tmp
      (app, gw) <- buildGateway opts paths port
      -- The invariant behind "nothing writes ~/.seal/ssh-mux": no machine is
      -- configured, so no ssh argv is ever composed. The facade writes no
      -- machines.toml - asserted AFTER the deps are built, so a write by
      -- buildGateway would actually be caught.
      hasMachines <- doesFileExist (machinesFilePath paths)
      when hasMachines (fail "withTestGateway: machines.toml exists; the facade must not write one")
      let ss = setHost "127.0.0.1" $ setPort port $
                 setBeforeMainLoop (putMVar ready ()) defaultSettings
      -- The serving thread is raced against the body: the body wins, so its
      -- value survives; a server that dies instead fails the bind handshake.
      race (runSettingsSocket ss sock app)
           (timeout (tgoTurnTimeoutUs opts) (takeMVar ready) >>= \case
              Nothing -> fail "gateway did not bind"
              Just () -> body gw)
        >>= \case
          Left () -> fail "gateway exited before the body finished"
          Right r -> pure r

-- | Write the temp tree into the five SealPaths directories.
mkPaths :: FilePath -> IO SealPaths
mkPaths tmp = do
  let home  = tmp </> "home"
      state = tmp </> "state"
      cfg   = tmp </> "config"
      keys  = tmp </> "keys"
      cache = tmp </> "cache"
  forM_ [home, state, cfg, keys, cache] (createDirectoryIfMissing True)
  ensureConfigRepo cfg
  pure SealPaths
    { spHome   = home
    , spConfig = cfg
    , spState  = state
    , spKeys   = keys
    , spCache  = cache
    }

-- | Build the whole gateway from the options. The port is already bound.
buildGateway
  :: TestGatewayOptions -> SealPaths -> Int -> IO (Application, TestGateway)
buildGateway opts paths port = do
  logger <- testSealLogger
  let deny   = case tgoUntrustedExec opts of { TestExecDeny -> True; TestExecLocal -> False }
      origin = "http://127.0.0.1:" <> T.pack (show port)
      secCfg = defaultSecurityConfig
        { scUntrustedExec = Just UntrustedExecFileConfig
            { uefcAllowLocalhost         = not deny
            , uefcLocalExecutionRecorded = True
            } }
  _ <- saveSecurityConfig (securityFilePath paths) secCfg PreserveCredentials
  backends <- newBackends paths (openConfigRepo (spConfig paths)) nullEmbeddingBackend
  wakeMutex <- newSessionWakeMutex
  tabsH <- newTabsHandle
  reg <- newHarnessRegistry
  askReply <- newAskReplyStore 0
  approvals <- newApprovalCache
  replies <- newReplyRegistry
  locks <- newSessionLocks
  abortReg <- newSessionAbortRegistry
  repeatReg <- newSessionRepeatRegistry
  broker <- newStreamBroker 10
  execCache <- newSessionExecCache
  attachments <- newAttachmentStore
  repoRegH <- mkRepoRegistryHandle (spConfig paths </> "repos.toml")
  agentRegH <- mkAgentRegistryHandle (sshAgentsDir paths)
  uiState <- newUiStateHandle paths
  vaultRt <- makeFakeVaultRuntime []
  scriptRef <- newIORef (tgoScript opts)
  mgr <- newManager defaultManagerSettings
  cntRef <- newIORef 0
  seedMeta <- newSessionMeta paths "test" "test" "web" Nothing Nothing
  activeRef <- newIORef seedMeta
  sshCalls <- newIORef []
  turnQ <- newTQueueIO :: IO (TQueue (SessionId, Either Text ()))
  case tgoMaxTurns opts of
    Nothing -> pure ()
    Just n -> do
      _ <- updateRuntimeConfig (spConfig paths </> "config.toml")
             (\rc -> rc { rcMaxTurns = Just n })
      pure ()
  let sr = SessionRuntime
        { srPaths = paths, srConfigPath = spConfig paths </> "config.toml"
        , srActive = activeRef }
      pr = ProviderRuntime
        { prConfigPath = spConfig paths </> "config.toml", prVault = vaultRt
        , prManager = mgr, prCallCounter = cntRef
        , prOllamaReadiness = \_ -> pure RdPending }
      resolveStub _ =
        pure (Right (SomeProvider (ScriptProvider scriptRef), ModelId "test"))
      cloneDeps = CloneDeps
        { cdVault = vaultRt
        , cdRepoReg = repoRegH
        , cdSshAgent = mkFakeSshAgentHandle sshCalls (SshAgentEnv "" "")
        , cdAgentRegistry = agentRegH
        , cdPinnedKnownHosts = pinnedGithubKnownHosts
        , cdKeyfilesDir = repoKeysDir paths
        , cdIsRemote = False
        }
      fakeRunner = mkFakeRemoteRunner (Left ExecRemoteRequired)
      sendDeps = SendDeps
        { sdPaths = paths
        , sdVault = vaultRt
        , sdRepoReg = repoRegH
        , sdAgentReg = agentRegH
        , sdProvider = pr
        , sdSession = sr
        , sdBackends = backends
        , sdConfigRepo = openConfigRepo (spConfig paths)
        , sdPreprocess = emptyChain
        , sdRegistry = mkRegistry []
        , sdResolve = resolveStub
        , sdAutonomy = if deny then Policy.Deny else Policy.Full
        , sdBroker = Just broker
        , sdHarnessRegistry = reg
        , sdTmuxRunner = TmuxRunner (const (pure (Left HeTmuxMissing)))
        , sdHttpManager = Nothing
        , sdAskReply = askReply
        , sdApprovals = approvals
        , sdReplies = replies
        , sdLocks = locks
        , sdAbortReg = abortReg
        , sdRepeatReg = repeatReg
        , sdTabsHandle = tabsH
        , sdLogger = logger
        , sdIsRemote = deny
        , sdExecCache = execCache
        , sdRemoteRunner = Just fakeRunner
        , sdAttachments = attachments
        , sdHostKeyAdoption = Nothing
        , sdMkWorker = Nothing
        , sdResolveProviderOverride = Nothing
        , sdMkWorkerStubDepth = 2
        , sdWakeMutex = wakeMutex
        , sdTurnComplete = \sid r -> atomically (writeTQueue turnQ (sid, r))
        , sdEnableIdleWake = False
        , sdOnTurnFailure = Nothing
        , sdOnProviderAnswered = Nothing
        }
      deps = ApiDeps
        { adSessionRuntime = sr
        , adTabsHandle = tabsH
        , adHarnessRegistry = reg
        , adAdoptConsent = Just CcWeb
        , adAgentDefs = bAgentDefs backends
        , adSkills = bSkills backends
        , adProviders = pure knownProviders
        , adOllamaReadiness = \_ -> pure RdPending
        , adUiState = uiState
        , adSend = Just sendDeps
        , adDefaultAgent = pure Nothing
        , adBroker = Just broker
        , adTabCloseNotifier = noTabCloseNotifier
        , adRepoRegistry = repoRegH
        , adAgentRegistry = agentRegH
        , adConfigRepo = openConfigRepo (spConfig paths)
        , adVault = vaultRt
        , adPaths = paths
        , adWsHealth = pure (StreamHealth "up" port)
        , adSecurityConfig = pure (Right secCfg)
        , adMkSessionExec = Just (\sid ->
            cachedSessionExec execCache paths secCfg sid cloneDeps fakeRunner Nothing Nothing)
        , adCanonicalOrigin = Just origin
        , adSetup = stubSetupDeps
        , adAbortReg = abortReg
        , adCronStore = bCronStore backends
        , adFileExplorer = mkFailClosedFileExplorer
        , adFileExplorerEnabled = False
        , adPreviewOrigin = Nothing
        , adDownloadPromptBytes = 268435456
        , adDownloadChunkBytes = 4194304
        , adMediaPreviewBytes = 33554432
        , adDownloadAllowBlocked = False
        , adHttpManager = Nothing
        , adIconCache = Nothing
        , adHealth = Nothing
        , adPartCache = Nothing
        }
  let plan = BootPlan
        { bpMode = AccessUnconfigured
        , bpOrigin = Just origin
        , bpRpId = Just "127.0.0.1"
        , bpCreds = Map.empty
        , bpMintGrant = Nothing
        }
  newAccess <- newAccessControlHandle paths plan
  let access = naHandle newAccess
      serviceToken = naServiceToken newAccess
      guard = StreamGuard
        { sgAllowedOrigins = []
        , sgGlobalCap = 10
        , sgTabsHandle = tabsH
        , sgPaths = paths
        , sgHeartbeatSeconds = 3600
        , sgAccessControl = Just access
        }
      app = gatewayAppWithStream logger (Just access) deps Nothing guard broker
  gwMgr <- gatewayManager logger
    (defaultGatewayConfig { gcHost = "127.0.0.1", gcPort = port })
    "127.0.0.1" serviceToken
  pure (app, TestGateway
    { tgPort = port
    , tgBaseUrl = origin
    , tgServiceToken = serviceToken
    , tgManager = gwMgr
    , tgScript = scriptRef
    , tgPaths = paths
    , tgDeps = deps
    , tgSessions = listSessions paths
    , tgTranscript = \sid -> do
        mMeta <- readSessionMeta paths sid
        case mMeta of
          Nothing -> pure []
          Just meta -> readTranscriptEntries paths (smModel meta) (showIso (smCreatedAt meta)) sid
    , tgAwaitTurn = timeout (tgoTurnTimeoutUs opts) (atomically (readTQueue turnQ))
    })
