{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
-- | The reusable gateway API integration test harness. Builds 'ApiDeps'
-- wired for local OR remote mode, with a mock LLM provider (via
-- 'ScriptProvider') and optional dummy repo setup (bare git repo + SSH
-- keypair + authorized_keys bracket). Tests written against this harness
-- run the same test body in both modes, giving local/remote parity for
-- free.
--
-- See @docs/superpowers/specs/2026-08-21-gateway-api-integration-test-harness-design.md@
-- for the full design.
module Seal.TestHelpers.ApiTestHarness
  ( -- * Entry point
    runApiTest
  , runApiTestOpts
  , ApiTestOptions (..)
  , defaultApiTestOptions
  , runApiTestLocal
  , runApiTestRemote
    -- * Test environment
  , ApiTestEnv (..)
    -- * Helpers
  , callApiNewTab
  , callSetupRepoRaw
  , sendMsgToSession
  , sendMsgToSessionRaw
  , postApiJson
  , getApiJson
  , getTranscript
  , waitForTranscript
  , assertTranscriptContains
  , setScript
    -- * Offline stubs
  , noOllamaReadiness
  , uemLabel
  , ghEnvMarkerName
  , readGhEnvMarker
    -- * Dummy repo
  , DummyRepoConfig (..)
  , DummyRepo (..)
  , setupDummyRepo
  , readFileStrict
  , isInfixOfStr
  , testPatToken
    -- * Stub child worker
  , stubChildWorker
  ) where

import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Concurrent (threadDelay)
import Seal.Session.ExecCache (newSessionExecCache)
import Control.Monad (when, void, unless)
import Control.Exception (catch, SomeException)
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Builder qualified as BSB
import Data.Char (isAsciiLower, isAsciiUpper, isSpace)
import Data.Foldable (toList)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.Maybe (fromMaybe, mapMaybe, maybeToList)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime (..), fromGregorian)
import Network.Info (NetworkInterface (..), getNetworkInterfaces, ipv4)
import Network.HTTP.Client (defaultManagerSettings, newManager)
import Network.HTTP.Types (methodGet, methodPost, statusCode)
import Network.Wai
  ( Application, Request, defaultRequest, pathInfo
  , requestMethod, responseStatus, setRequestBodyChunks )
import Network.Wai.Internal (ResponseReceived (..), Response (..))
import System.Directory
  ( createDirectoryIfMissing, doesFileExist, findExecutable
  , getHomeDirectory, getTemporaryDirectory )
import System.Exit (ExitCode (..))
import System.FilePath ((</>), takeDirectory)
import System.IO.Temp (withSystemTempDirectory)
import System.Process (readCreateProcessWithExitCode, proc, CreateProcess (..))
import Test.Hspec
  ( Spec, SpecWith, describe, it, pendingWith )

import Seal.Channel.Cli (Backends (..), newBackends)
import Seal.Command.Provider (ProviderRuntime (..))
import Seal.Command.Spec (mkRegistry)
import Seal.Command.Tab (noTabCloseNotifier)
import Seal.Config.File (updateRuntimeConfig, DelegationFileConfig (..), rcDelegation, rcMaxTurns)
import Seal.Config.Paths
  ( SealPaths (..), machinesFilePath, securityFilePath, sessionContextTruncationPromptedPath
  , sshAgentsDir )
import Seal.Config.Security
  ( SecurityConfig (..), UntrustedExecFileConfig (..), defaultSecurityConfig
  , WriteMode (PreserveCredentials), saveSecurityConfig )
import Seal.Core.Types (ModelId (..), OpName (..), ToolCallId (..), mkSessionId)
import Seal.Gateway.API (ApiDeps (..), apiApp)
import Seal.Gateway.Setup (stubSetupDeps)
import Seal.Gateway.Attachments (newAttachmentStore)
import Seal.Gateway.Send (SendDeps (..), newSessionWakeMutex)
import Seal.Gateway.Stream (StreamHealth (..))
import Seal.Gateway.StreamBroker (newStreamBroker)
import Seal.Git.Repo (ensureConfigRepo, openConfigRepo)
import Seal.Handles.AskReply (newApprovalCache, newAskReplyStore)
import Seal.Harness.Registry (newHarnessRegistry)
import Seal.Harness.Tmux (mkRealTmuxRunner)
import Seal.Ingest (emptyChain)
import Seal.Logging.Logger (testSealLogger)
import Seal.Providers.Class
  ( CompletionResponse (..), ContentBlock (..), Provider (..), SomeProvider (..)
  , StopReason (..), Usage (..) )
import Seal.Providers.OllamaReadiness (OllamaReadiness (..))
import Seal.Providers.Registry (knownProviders)
import Seal.Security.Adoption (ConsentChannel (..))
import Seal.Security.Policy qualified as Policy (AutonomyLevel (Full))
import Seal.Session.Lock (newSessionLocks, newReplyRegistry, sessionTurnInFlight)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (SessionRuntime (..), claimContextTruncationPrompt)
import Seal.SourceControl.Repo
  ( RepoCredential (..), SourceRepo (..), VcsKind (..), mkRepoId )
import Seal.SourceControl.AgentRegistry (mkAgentRegistryHandle)
import Seal.SourceControl.Registry (RepoRegistryHandle (..))
import Seal.TestHelpers.FakeVault (makeFakeVaultRuntime)
import Seal.TestHelpers.ScriptProvider (ScriptProvider (..))
import Seal.Agent.Runtime.Delegation
  ( AgentWorkerBuilder, ChildWorkerOutcome (..), ChildExitReason (..)
  , ChildProviderInfo (..) )
import Seal.Tools.Exec.Abort (newSessionAbortRegistry)
import Seal.ISA.RepeatDetect (newSessionRepeatRegistry)
import Seal.Tools.Exec.Remote (RemoteRunner (..))
import Seal.Tools.Exec.Types (ExecError (..))
import Seal.Tools.Exec.FileExplorer (mkFailClosedFileExplorer)
import Seal.Tabs (newTabsHandle)
import Seal.Web.UiState (newUiStateHandle)
import Seal.Memory.Embedding (nullEmbeddingBackend)
import Seal.Cron.Store (CronStore (..))

-- | The shared Ollama readiness stub (design D6.2). Every @ApiDeps@ and
-- 'ProviderRuntime' literal in the test suite references this ONE constant, so
-- adding the readiness seam is a mechanical, one-field churn and no test ever
-- touches the network or the real PATH.
--
-- 'RdPending' rather than 'RdUnknown' is deliberate: @pending@ is the honest
-- "no probe result yet" value and is the one state the frontend renders as an
-- empty readiness slot, so existing assertions about the auth badge keep
-- passing unchanged (design test 34).
noOllamaReadiness :: Text -> IO OllamaReadiness
noOllamaReadiness _ = pure RdPending

-- | A pure 'CronStore' stub for ApiDeps literals that don't exercise cron.
stubCronStore :: CronStore
stubCronStore = CronStore
  { csCreate    = \_ -> error "cron store stub: csCreate"
  , csRead      = \_ -> error "cron store stub: csRead"
  , csList      = \_ -> error "cron store stub: csList"
  , csSave      = \_ -> error "cron store stub: csSave"
  , csDelete    = \_ -> error "cron store stub: csDelete"
  , csRecordRun = \_ _ -> error "cron store stub: csRecordRun"
  , csListRuns  = \_ _ -> error "cron store stub: csListRuns"
  , csUpdateRun = \_ _ -> error "cron store stub: csUpdateRun"
  , csModify = \_ _ -> error "cron store stub: csModify"
  , csLock = error "cron store stub: csLock"
  }

-- ---------------------------------------------------------------------------
-- The test environment
-- ---------------------------------------------------------------------------

data ApiTestEnv = ApiTestEnv
  { ateApp         :: Application
  , ateDeps        :: ApiDeps
  , atePaths       :: SealPaths
  , ateIsRemote    :: Bool
    -- ^ Whether this fixture runs every untrusted call on a separate machine
    -- ^ Which untrusted executor wiring this environment uses. The test
    -- body must NOT branch on this for assertions — both modes must assert
    -- the same contract. It exists so fixtures can observe the executor's
    -- own boundary (local: process env; remote: composed ssh command) and
    -- so diagnostics can label output.
  , ateProviderRef :: IORef [CompletionResponse]
  , ateDummyRepo   :: Maybe DummyRepo
  , ateCapturedSshArgv :: Maybe (IORef [([String], Maybe ByteString)])
    -- ^ Only set in remote mode with the fake remote runner
    -- ('atoFakeRemoteRunner'). Records every ssh argv (+ optional stdin
    -- payload) the session exec attempted, oldest-last. Diagnostics only —
    -- the contract itself is asserted via the shared gh-env marker file.
  }

-- | Human-readable label for a fixture's execution plane (diagnostics only).
--
-- The two configurations this harness exercises are "every untrusted call runs
-- on this machine" and "every untrusted call runs on a separate one". Since
-- @allow_localhost@ is the only thing that decides between them, the label
-- derives from the same 'Bool' the rest of the harness branches on.
uemLabel :: Bool -> Text
uemLabel isRemote = if isRemote then "remote" else "local"

-- | The PAT token seeded into the fake vault for @CredPat@ dummy repos.
-- Tests assert this exact value reaches the composed untrusted command's
-- env (never disk, never a log).
testPatToken :: Text
testPatToken = "seal-test-pat-token-12345"

-- | Options for 'runApiTestOpts'.
data ApiTestOptions = ApiTestOptions
  { atoFakeRemoteRunner :: Bool
    -- ^ In remote mode, inject a content-routed recording fake as the SSH
    -- runner (via 'sdRemoteRunner') instead of the real runner. The fake
    -- answers the SETUP_REPO call sequence (idempotency check → clone →
    -- verify) so the test is hermetic — no live gh/git/network on the SSH
    -- target — while still capturing the fully-composed remote command for
    -- assertion. Local mode is unaffected (the local executor has no runner
    -- seam; it really executes).
  , atoChildWorker :: Maybe AgentWorkerBuilder
    -- ^ When 'Just', inject a stub 'AgentWorkerBuilder' (via 'sdMkWorker' →
    -- 'tdMkWorker') so 'AGENT_START' can run through the gateway without a
    -- real provider call. With W2's depth-conditional stub policy the stub
    -- applies only at depth >= 'atoStubWorkerFromDepth' so orchestrator
    -- children can run REAL scripted turns while grandchildren get the
    -- stub. 'Nothing' (the default — preserves existing tests' behavior)
    -- uses the production 'buildWorker' → 'mkDelegateWorker' path.
  , atoStubWorkerFromDepth :: Int
    -- ^ The depth-conditional stub threshold for 'atoChildWorker'
    -- (issue #154 W2). Default 2: depth-1 spawns run REAL scripted turns
    -- (the orchestrator child), depth-2+ spawns get the stub (the
    -- leaf-most workers). Ignored when 'atoChildWorker' is 'Nothing'.
  , atoChildProvider :: Bool
    -- ^ The child-provider test seam (issue #154 W2): when 'True', the
    -- harness wires 'sdResolveProviderOverride' to a resolver returning
    -- the SAME 'ScriptProvider' ref the top-level 'sdResolve' seam wraps,
    -- so child turns pop the same scripted queue as the parent turn
    -- ('setScript' drives both). 'False' (default) = production resolver.
  , atoChildOnlyProvider :: Bool
    -- ^ When 'True', the harness wires 'sdResolveProviderOverride' to a
    -- resolver that hands a spawned child its OWN provider — a model call
    -- that asks for one more tool call and never answers — instead of the
    -- parent's script queue. That makes the child's own turn budget the only
    -- thing that can end its turn, with no race against the parent's script
    -- (the nondeterminism that makes the shared-queue seam unsuitable for
    -- ordering assertions). Used to observe the budget a delegated session
    -- actually runs on (#160).
  , atoMaxTurnsConfig :: Maybe Int
    -- ^ When 'Just', written into the harness's config.toml as the top-level
    -- @max_turns@ key before boot. Lets a test drive a delegated session's
    -- turn budget through the real config-load path (#160). 'Nothing' (the
    -- default) leaves the key absent — the compiled-in default.
  , atoDelegationConfig :: Maybe DelegationFileConfig
    -- ^ When 'Just', written into the harness's config.toml
    -- @[delegation]@ section before boot (max_spawn_depth /
    -- orchestrator_enabled overrides for the W2 tests). 'Nothing' (the
    -- default) leaves the delegation config absent (defaults).
  }

-- | A provider that never finishes a turn: every model call asks for one more
-- tool call and no final answer ever arrives, so the session's own turn budget
-- is the only thing that can stop it. A deterministic probe for "which
-- @max_turns@ did this session actually run on?" (#160).
newtype ForeverToolProvider = ForeverToolProvider (IORef Int)

instance Provider ForeverToolProvider where
  complete (ForeverToolProvider nRef) _ = do
    n <- atomicModifyIORef' nRef (\k -> (k + 1, k))
    pure (Right (CompletionResponse
      [ CbToolUse (ToolCallId ("t" <> T.pack (show n))) (OpName "SHELL_EXEC")
          (A.object ["command" .= ("true" :: Text)]) ]
      StopToolUse (Usage 0 0)))
  listModels _ = pure (Right [])

defaultApiTestOptions :: ApiTestOptions
defaultApiTestOptions = ApiTestOptions
  { atoFakeRemoteRunner = False
  , atoChildWorker = Nothing
  , atoStubWorkerFromDepth = 2
  , atoChildProvider = False
  , atoChildOnlyProvider = False
  , atoMaxTurnsConfig = Nothing
  , atoDelegationConfig = Nothing
  }

-- ---------------------------------------------------------------------------
-- Dummy repo
-- ---------------------------------------------------------------------------

data DummyRepoConfig = DummyRepoConfig
  { drcRepoId     :: Text
  , drcCredential :: RepoCredential
  }

data DummyRepo = DummyRepo
  { drBareRepoPath :: FilePath
  , drRepo         :: SourceRepo
  , drKeyfilePath  :: Maybe FilePath
  , drCleanup      :: IO ()
  }

-- | Set up a dummy bare git repo for testing git operations over SSH to
-- localhost. Generates a fresh SSH keypair, adds the public key to
-- @~/.ssh/authorized_keys@ (bracket cleanup), creates a bare repo, and
-- returns the 'SourceRepo' + cleanup action.
setupDummyRepo :: FilePath -> DummyRepoConfig -> IO DummyRepo
setupDummyRepo tmp cfg = do
  let repoIdText = drcRepoId cfg
      bareRepoPath = tmp </> "bare.git"
      -- The keyfiles dir must match repoKeysDir paths (spState </> "repos" </> "keys")
      -- so mkCloneDepsTurn finds the keyfile.
      keyfilesDir = tmp </> "state" </> "repos" </> "keys"
      keyfilePath = keyfilesDir </> T.unpack repoIdText
  createDirectoryIfMissing True keyfilesDir

  -- Create the bare repo.
  runProc "git" ["init", "--bare", bareRepoPath] Nothing

  -- Get the current user for the SSH URL.
  currentUser <- whoami

  -- Generate a real SSH keypair. No passphrase — the integration test
  -- uses SHELL_EXEC (not BIN_EXEC credential injection), so the key
  -- doesn't need to be in an ssh-agent. A passphrase-less key works
  -- directly with ssh -i.
  (ec, _, err) <- readCreateProcessWithExitCode
    (proc "ssh-keygen"
      [ "-t", "ed25519"
      , "-f", keyfilePath
      , "-N", ""
      , "-C", "seal-test"
      ]) ""
  case ec of
    ExitFailure _ -> error ("setupDummyRepo: ssh-keygen failed: " <> err)
    ExitSuccess -> pure ()

  -- Add the public key to ~/.ssh/authorized_keys.
  homeDir <- getHomeDirectory
  let sshDir = homeDir </> ".ssh"
      authorizedKeysPath = sshDir </> "authorized_keys"
      pubKeyPath = keyfilePath <> ".pub"
  createDirectoryIfMissing True sshDir
  pubKey <- readFileStrict pubKeyPath
  appendFile authorizedKeysPath (pubKey <> "\n")

  -- Scan the host key of the address the harness will actually dial. The
  -- machine list names a non-loopback address (see 'nonLoopbackSelfAddress'),
  -- so scanning @localhost@ would file the key under a name nothing dials and
  -- the connection would be refused as an unknown host.
  -- The key must be filed under the name the MACHINE LIST dials, or the
  -- connection is refused as unknown. That name is a non-loopback one (see
  -- 'selfHostName'); the repo URL below keeps its original shape because it is
  -- a credential-resolution input, not a transport address.
  scanHost <- selfHostName
  (scanEc, scanOut, _) <- readCreateProcessWithExitCode
    (proc "ssh-keyscan" ["-t", "ed25519", scanHost]) ""
  -- Host keys are pinned in the harness-owned file now, not per repo: the
  -- machine's scKnownHosts is 'execKnownHostsPath', filled at the single
  -- construction site. Writing the scanned key here is what makes the first
  -- connection find it already pinned (no TOFU prompt in a test).
  let knownHostsPath = tmp </> "exec-known-hosts"
  case scanEc of
    ExitFailure _ -> writeFile knownHostsPath ""  -- empty known_hosts; test body will pendingWith
    ExitSuccess -> writeFile knownHostsPath scanOut

  -- Build the SSH URL and SourceRepo.
  let sshUrl = T.pack (currentUser <> "@localhost:" <> bareRepoPath)
      rid = case mkRepoId repoIdText of Right i -> i; Left e -> error (show e)
      repo = SourceRepo
        { srId = rid
        , srUrl = sshUrl
        , srVcsKind = VcsGitHub
        , srCredential = drcCredential cfg
        , srDeployKeyPublic = Nothing
        , srKeyfilePath = Nothing
        }

  pure DummyRepo
    { drBareRepoPath = bareRepoPath
    , drRepo = repo
    , drKeyfilePath = Just keyfilePath
    , drCleanup = do
        exists <- doesFileExist authorizedKeysPath
        when exists $ do
          content <- readFileStrict authorizedKeysPath
          let filtered = unlines (filter (not . isInfixOfStr pubKey) (lines content))
          writeFile authorizedKeysPath filtered
    }

-- ---------------------------------------------------------------------------
-- Entry point
-- ---------------------------------------------------------------------------

-- | Run a test body in both local and remote mode. The test body receives
-- an 'ApiTestEnv' carrying the WAI app, 'ApiDeps', paths, and dummy repo (if
-- requested). The mock provider starts empty — the test body should call
-- 'setScript' to inject the LLM responses (this allows the script to
-- reference dynamic values like the dummy repo's path).
runApiTest
  :: Maybe DummyRepoConfig
  -> (ApiTestEnv -> IO ())
  -> Spec
runApiTest mRepoCfg =
  runApiTestOpts mRepoCfg defaultApiTestOptions

-- | 'runApiTest' with options (fake remote runner, etc.).
runApiTestOpts
  :: Maybe DummyRepoConfig
  -> ApiTestOptions
  -> (ApiTestEnv -> IO ())
  -> Spec
runApiTestOpts mRepoCfg opts body = do
  describe "local mode" $ runApiTestLocal mRepoCfg opts body
  describe "remote mode" $ runApiTestRemote mRepoCfg opts body

-- | Run the test body in local mode only.
--
-- __Under @-f remote-only-untrusted@ this reports a pending instead of
-- running.__ The hardened build has no local untrusted executor by
-- construction, so every fixture below that boots a local session would
-- exercise the fail-closed reason rather than the behaviour it names — and a
-- body asserting "the clone landed in the workdir" would fail against a blank
-- workspace for a reason that is the whole point of the build. Gating here
-- keeps the hardened suite green without weakening any assertion: the local
-- arm is not part of that artifact.
runApiTestLocal
  :: Maybe DummyRepoConfig
  -> ApiTestOptions
  -> (ApiTestEnv -> IO ())
  -> SpecWith ()
#if defined(REMOTE_ONLY_UNTRUSTED)
runApiTestLocal _ _ _ =
  it "local (omitted from this build)" $
    pendingWith "-f remote-only-untrusted omits the local untrusted executor"
#else
runApiTestLocal mRepoCfg opts body = it "local" $ do
  withSystemTempDirectory "seal-api-test" $ \tmp -> do
    mRepo <- traverse (setupDummyRepo tmp) mRepoCfg
    env <- buildTestEnv tmp False mRepo opts
    body env
#endif

-- | Run the test body in remote mode only. Guards with 'pendingWith' when
-- sshd / ssh-keygen / ssh-keyscan are unavailable.
runApiTestRemote
  :: Maybe DummyRepoConfig
  -> ApiTestOptions
  -> (ApiTestEnv -> IO ())
  -> SpecWith ()
runApiTestRemote mRepoCfg opts body = it "remote" $ do
  let runBody = withSystemTempDirectory "seal-api-test" $ \tmp -> do
          mRepo <- traverse (setupDummyRepo tmp) mRepoCfg
          env <- buildTestEnv tmp True mRepo opts
          body env
  keygenExe <- findExecutable "ssh-keygen"
  case keygenExe of
    Nothing -> pendingWith "ssh-keygen not available"
    Just _ ->
      -- With the fake remote runner no live SSH host is needed — only
      -- ssh-keygen (setupDummyRepo generates a keypair unconditionally).
      -- The real-runner path additionally needs agent/keyscan/sshd AND a
      -- verified live ssh-to-localhost, because CI runners may have sshd
      -- listening without pubkey auth configured.
      if atoFakeRemoteRunner opts
        then do
          -- Even with the fake runner the fixture must build a machine list,
          -- and 'selfHostName' can only do that from a non-loopback
          -- interface. In a network-isolated sandbox (the nix check, unlike
          -- `cabal test` on a developer machine) the only interface is
          -- loopback, so it falls back to "localhost", which
          -- 'isLoopbackHost' correctly refuses as "this machine" — the
          -- machine lands in regRejected, regMachines is empty, and
          -- SETUP_REPO fails closed with NoMachineSelected. That is the
          -- guard doing its job, not a defect in the code under test, so
          -- pend here rather than assert a 200 the environment cannot
          -- produce.
          host <- selfHostName
          if host == "localhost"
            then pendingWith "no non-loopback interface; a machine list naming this host is refused"
            else runBody
        else do
          agentExe <- findExecutable "ssh-agent"
          keyscanExe <- findExecutable "ssh-keyscan"
          sshdExe <- findExecutable "sshd"
          case (agentExe, keyscanExe, sshdExe) of
            (Nothing, _, _) -> pendingWith "ssh-agent not available"
            (_, Nothing, _) -> pendingWith "ssh-keyscan not available"
            (_, _, Nothing) -> pendingWith "sshd not available (cannot SSH to localhost)"
            _ -> do
              -- Verify sshd is actually running AND SSH auth works by
              -- attempting a real SSH connection. Just checking port 22
              -- isn't enough.
              sshWorks <- testSshToLocalhost
              if not sshWorks
                then pendingWith "SSH to localhost not working (sshd not running or pubkey auth not configured)"
                else runBody

-- ---------------------------------------------------------------------------
-- Build the test environment
-- ---------------------------------------------------------------------------

buildTestEnv
  :: FilePath -> Bool -> Maybe DummyRepo -> ApiTestOptions
  -> IO ApiTestEnv
buildTestEnv tmp isRemoteMode mRepo opts = do
  let stateRoot  = tmp </> "state"
      configRoot = tmp </> "config"
      sessionRoot = stateRoot </> "sessions"
  createDirectoryIfMissing True stateRoot
  createDirectoryIfMissing True configRoot
  createDirectoryIfMissing True sessionRoot
  createDirectoryIfMissing True (tmp </> "cache")
  ensureConfigRepo configRoot
  -- Delegation-config override (issue #154 W2): write [delegation] into
  -- config.toml BEFORE boot so aswConfig's per-call re-read resolves it.
  case atoDelegationConfig opts of
    Nothing -> pure ()
    Just dfc -> do
      _ <- updateRuntimeConfig (configRoot </> "config.toml")
             (\rc -> rc { rcDelegation = Just dfc })
      pure ()
  -- The loop-limit override (#160), written the same way and for the same
  -- reason: before boot, so the config load the turn engine and the
  -- delegation worker both perform resolves it.
  case atoMaxTurnsConfig opts of
    Nothing -> pure ()
    Just n -> do
      _ <- updateRuntimeConfig (configRoot </> "config.toml")
             (\rc -> rc { rcMaxTurns = Just n })
      pure ()
  let configRepo = openConfigRepo configRoot
  backends <- newBackends (SealPaths { spHome = configRoot, spState = configRoot </> "state", spConfig = configRoot, spKeys = configRoot </> "keys", spCache = configRoot </> "cache" }) configRepo nullEmbeddingBackend
  wakeMutex <- newSessionWakeMutex
  tabsH <- newTabsHandle
  reg <- newHarnessRegistry
  tmuxR <- mkRealTmuxRunner
  askReply <- newAskReplyStore 0
  approvals <- newApprovalCache
  testReplies <- newReplyRegistry
  testLocks <- newSessionLocks
  testAbortReg <- newSessionAbortRegistry
  broker <- newStreamBroker 10
  testRepeatReg <- newSessionRepeatRegistry

  let paths = SealPaths
        { spHome = tmp, spState = stateRoot, spConfig = configRoot
        , spKeys = tmp </> "keys", spCache = tmp </> "cache"
        }
  providerRef <- newIORef []

  -- Vault: fake unlocked, seeded with the repo's secret if needed.
  -- Deploy key: the keypair is passphrase-less, so the vault holds "".
  -- PAT: the vault holds 'testPatToken' (the value tests assert reaches
  -- the composed clone command's env).
  let mVaultSeed = case mRepo of
        Just dr -> case srCredential (drRepo dr) of
          CredDeployKey vk -> Just (vk, "")
          CredPat vk       -> Just (vk, TE.encodeUtf8 testPatToken)
          _                -> Nothing
        Nothing -> Nothing
  vaultRt <- makeFakeVaultRuntime (maybeToList mVaultSeed)

  -- Session runtime.
  -- Named construction: this had drifted far enough that a positional literal
  -- silently bound a timestamp to the wrong field as soon as one was inserted.
  let testTime = UTCTime (fromGregorian 2026 1 1) 0
      meta0 = SessionMeta
        { smId = case mkSessionId "test" of Right s -> s; Left _ -> error "sid"
        , smProvider = "ollama", smModel = "llama3.2", smChannel = "web"
        , smParent = Nothing, smAgent = Nothing, smSystemOverride = Nothing
        , smAgentName = Nothing, smDescription = Nothing, smSealFrontMatter = True
        , smRepoUrl = Nothing, smMachine = Nothing, smRepoBranch = Nothing
        , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
        , smCreatedAt = testTime, smLastActive = testTime
        }
  activeRef <- newIORef meta0
  let sr = SessionRuntime
        { srPaths = paths, srConfigPath = configRoot </> "config.toml"
        , srActive = activeRef }
  uiState <- newUiStateHandle paths
  mgr <- newManager defaultManagerSettings
  cntRef <- newIORef 0

  let rt = vaultRt
      pr = ProviderRuntime
        { prConfigPath = configRoot </> "config.toml", prVault = rt
        , prManager = mgr, prCallCounter = cntRef
        , prOllamaReadiness = noOllamaReadiness }

  -- Provider resolve stub. (The override seam is the def-based resolver below,
  -- which carries the #371 identity triple; this session-meta stub stays as
  -- the plain pair its own callers expect.)
  let resolveStub :: SessionMeta -> IO (Either Text (SomeProvider, ModelId))
      resolveStub _ = pure (Right (SomeProvider (ScriptProvider providerRef), ModelId "llama3.2"))

  -- Repo registry.
  let repos = maybeToList (drRepo <$> mRepo)
      repoRegH = RepoRegistryHandle
        { rrhList = pure (Right repos)
        , rrhMutate = \_ -> pure (Right ())
        }
  agentRegH <- mkAgentRegistryHandle (sshAgentsDir paths)

  -- Security config: remote mode means allow_localhost = false. Write it to
  -- security.toml so runTurnBody picks it up (the turn engine loads
  -- SecurityConfig from disk, not from ApiDeps).
  --
  -- The SSH coordinates do NOT go here any more: they are a named machine in
  -- machines.toml, which 'writeRemoteMachinesToml' writes below. That is what
  -- the feature under test is for — one file for the policy, one for the hosts.
  currentUser <- if isRemoteMode then whoami else pure ""
  let mKeyfilePath = mRepo >>= drKeyfilePath
      secCfg = if isRemoteMode
        then buildRemoteSecurityConfig
        else defaultSecurityConfig
  _ <- saveSecurityConfig (securityFilePath paths) secCfg PreserveCredentials
  when isRemoteMode $ do
    host <- T.pack <$> selfHostName
    writeRemoteMachinesToml paths tmp currentUser host mKeyfilePath

  logger <- testSealLogger
  execCache <- newSessionExecCache
  attachmentStore <- newAttachmentStore
  -- Fake remote runner (remote mode + atoFakeRemoteRunner): enforces the
  -- same observable contract the local-mode gh shim does — the clone only
  -- succeeds if GH_TOKEN/GIT_TERMINAL_PROMPT are scoped to the trailing
  -- gh command of the composed remote string. Both fixtures append what
  -- the gh invocation actually saw to the same marker file, so the test
  -- body asserts one contract with no mode branching.
  mCaptureRef <- if isRemoteMode && atoFakeRemoteRunner opts
    then Just <$> newIORef []
    else pure Nothing
  mRunner <- case mCaptureRef of
    Just ref -> Just <$> mkSetupRepoFakeRunner (spHome paths </> ghEnvMarkerName) ref
    Nothing  -> pure Nothing
  let sendDeps = SendDeps
        { sdPaths = paths
        , sdVault = rt        , sdTurnComplete = \_ _ -> pure ()
        , sdRepoReg = repoRegH
        , sdAgentReg = agentRegH
        , sdProvider = pr
        , sdSession = sr
        , sdBackends = backends
        , sdConfigRepo = configRepo
        , sdPreprocess = emptyChain
        , sdRegistry = mkRegistry []
        , sdResolve = resolveStub
        , sdAutonomy = Policy.Full
        , sdBroker = Just broker
        , sdHarnessRegistry = reg
        , sdTmuxRunner = tmuxR
        , sdHttpManager = Just mgr
        , sdAskReply = askReply
        , sdApprovals = approvals
        , sdReplies = testReplies
        , sdLocks = testLocks
        , sdAbortReg = testAbortReg
        , sdRepeatReg = testRepeatReg
        , sdTabsHandle = tabsH
        , sdLogger = logger
        , sdIsRemote = isRemoteMode
        , sdExecCache = execCache
        , sdRemoteRunner = mRunner
        , sdHostKeyAdoption = Nothing
        , sdAttachments = attachmentStore
        , sdMkWorker = atoChildWorker opts
        , sdMkWorkerStubDepth = atoStubWorkerFromDepth opts
        , sdWakeMutex = wakeMutex
        , sdEnableIdleWake = False
        , sdOnTurnFailure = Nothing
        , sdOnProviderAnswered = Nothing
        , sdResolveProviderOverride =
            if atoChildOnlyProvider opts
              then Just (\_ -> do
                nRef <- newIORef 0
                pure (Right (SomeProvider (ForeverToolProvider nRef), ModelId "llama3.2", ChildProviderInfo "test" Nothing Nothing)))
              else if atoChildProvider opts
                then Just (\_ -> pure (Right (SomeProvider (ScriptProvider providerRef), ModelId "llama3.2", ChildProviderInfo "test" Nothing Nothing)))
                else Nothing
        }
      deps = ApiDeps
        { adSessionRuntime = sr
        , adTabsHandle = tabsH
        , adHarnessRegistry = reg
        , adAdoptConsent = Just CcWeb
        , adAgentDefs = bAgentDefs backends
        , adSkills = bSkills backends
        , adProviders = pure knownProviders
        , adOllamaReadiness = noOllamaReadiness
        , adUiState = uiState
        , adSend = Just sendDeps
        , adDefaultAgent = pure Nothing
        , adBroker = Just broker
        , adTabCloseNotifier = noTabCloseNotifier
        , adRepoRegistry = repoRegH
        , adAgentRegistry = agentRegH
        , adConfigRepo = configRepo
        , adVault = rt, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps
        , adPaths = paths
        
        , adWsHealth = pure (StreamHealth "up" 8081)
        , adAbortReg = testAbortReg
        , adCronStore = stubCronStore
        , adSecurityConfig = pure (Right secCfg)
        , adMkSessionExec = Nothing
        , adFileExplorer = mkFailClosedFileExplorer
        , adFileExplorerEnabled = False
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304
, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
        }
      app = apiApp deps
  pure ApiTestEnv
    { ateApp = app
    , ateDeps = deps
    , atePaths = paths
    , ateIsRemote = isRemoteMode
    , ateProviderRef = providerRef
    , ateDummyRepo = mRepo
    , ateCapturedSshArgv = mCaptureRef
    }

-- | The marker file (relative to the test's @spHome@) that BOTH gh-observer
-- fixtures append to: the local shim records the process env it was given;
-- the remote fake runner records the effective env of the trailing command
-- of the composed remote string. Lines are @KEY='value'@.
ghEnvMarkerName :: FilePath
ghEnvMarkerName = "gh-invocation.env"

-- | Read + parse a gh-env marker file into @[(key, value)]@. Errors with a
-- clear message if the file is absent — for the PAT suite that is itself a
-- contract failure (the gh invocation was never observed).
readGhEnvMarker :: FilePath -> IO [(Text, Text)]
readGhEnvMarker path = do
  exists <- doesFileExist path
  if not exists
    then error ("readGhEnvMarker: no gh invocation was observed (missing " <> path <> ")")
    else do
      content <- readFileStrict path
      pure [ (T.pack k, T.dropAround (== '\'') (T.pack v))
           | l <- lines content
           , not (null l)
           , let (k, rest) = break (== '=') l
           , not (null rest)
           , let v = drop 1 rest
           ]

-- | A content-routed recording fake 'RemoteRunner' that enforces the PAT
-- delivery contract by construction. Each invocation is recorded as
-- @(argv, mStdin)@ (oldest-last); the canned response is chosen by
-- inspecting the composed command string (the last argv element):
--
--   * contains @remote.origin.url@ → idempotency check → @__NONE__@ (empty
--     workspace: no existing clone)
--   * contains @__OK__@            → clone verify → @__OK__@ IFF the clone
--     call carried correctly-scoped credentials, else @__MISSING__@
--   * is the @gh repo clone …@ call → parse the effective env of the
--     TRAILING command of the composed string (POSIX scoping: an @env@
--     prefix before @cd &&@ binds only to @cd@) and append what gh would
--     actually see to the marker file. Wrong/missing token ⇒ the verify
--     call fails, so SETUP_REPO reports a clone failure — exactly as a
--     real remote host would reject the unauthenticated clone.
--   * anything else                → empty success (bootstrap/scans)
mkSetupRepoFakeRunner
  :: FilePath                                -- ^ marker file to append to
  -> IORef [([String], Maybe ByteString)]    -- ^ captured argvs
  -> IO RemoteRunner
mkSetupRepoFakeRunner markerPath ref = do
  cloneCredOkRef <- newIORef False
  let record argv mStdin = case reverse argv of
        (cmd : _) -> do
          modifyIORef' ref (++ [(argv, mStdin)])
          respondGhFake markerPath cloneCredOkRef cmd mStdin
        [] -> pure (Right "")
  pure RemoteRunner
    { runRemote      = \_sink argv -> record argv Nothing
    , runRemoteStdin = \_sink argv stdin -> record argv (Just stdin)
    , runRemoteEnv   = \_sink _env argv -> record argv Nothing
    , runRemoteStream = \argv _action -> record argv Nothing >> pure (Left ExecRemoteUnreachable)
    , runRemoteBytes = \argv -> record argv Nothing >> pure (Right ("", False))
    }

-- | Respond to one recorded ssh invocation (see 'mkSetupRepoFakeRunner').
respondGhFake
  :: FilePath -> IORef Bool -> String -> Maybe ByteString -> IO (Either ExecError Text)
respondGhFake markerPath cloneCredOkRef cmdStr mStdin = do
  let cmd = T.pack cmdStr
  case () of
    _ | "remote.origin.url" `T.isInfixOf` cmd -> pure (Right "__NONE__\n")
      | "__OK__" `T.isInfixOf` cmd -> do
          ok <- readIORef cloneCredOkRef
          pure (Right (if ok then "__OK__\n" else "__MISSING__\n"))
      | otherwise -> case parseGhCloneCmd cmd mStdin of
          Nothing -> pure (Right "")  -- bootstrap / discovery scans
          Just (url, effEnv) -> do
            appendFile markerPath (ghMarkerLines url effEnv)
            writeIORef cloneCredOkRef (ghCredsOk effEnv)
            pure (Right "Cloning into 'seal-test'...\n")

ghCredsOk :: [(Text, Text)] -> Bool
ghCredsOk effEnv =
  lookup "GH_TOKEN" effEnv == Just testPatToken
  && lookup "GIT_TERMINAL_PROMPT" effEnv == Just "0"

-- | Parse a composed remote command into the token-free URL and the env
-- visible to the trailing gh command. Handles TWO shapes:
--
-- 1. @env K='V' … gh repo clone '<url>' '<dest>' -- --depth 1@
--    (the non-secret path — env vars in the command string)
--
-- 2. @sh -c 'read -r K1; read -r K2; …; export K1 K2 …; exec gh repo
--    clone '<url>' '<dest>' -- --depth 1'@ (the stdin-based secret path
--    — env var VALUES are on stdin, newline-separated in the same order
--    as the @read -r@ statements)
--
-- Returns 'Nothing' when the trailing command is not a gh clone.
parseGhCloneCmd :: Text -> Maybe ByteString -> Maybe (Text, [(Text, Text)])
parseGhCloneCmd cmd mStdin
  | "sh -c " `T.isInfixOf` cmd = parseStdinGhCloneCmd cmd mStdin
  | otherwise = parseEnvGhCloneCmd cmd

-- | Parse the stdin-based format: @sh -c 'read -r K1; ...; exec gh repo clone ...'@
-- with the values on stdin (newline-separated, same order as the reads).
-- The inner command's single quotes are escaped as @'\''@ — unescape them
-- before parsing.
parseStdinGhCloneCmd :: Text -> Maybe ByteString -> Maybe (Text, [(Text, Text)])
parseStdinGhCloneCmd cmd mStdin = do
  stdin <- mStdin
  -- Extract the sh -c '...' segment (the last segment after " && ").
  let segments = T.splitOn " && " cmd
      shSegment = case reverse segments of (s : _) -> s; [] -> cmd
      -- Strip the "sh -c '" prefix and the trailing "'".
      fullInner = T.dropEnd 1 (T.drop (T.length "sh -c '") shSegment)
      -- Unescape '\'' → ' for parsing.
      unescaped = T.replace "'\\''" "'" fullInner
  -- Parse the read -r KEY statements.
  let parts = T.splitOn "; " unescaped
      readKeys = [ T.drop (T.length "read -r ") p
                 | p <- parts, "read -r " `T.isPrefixOf` p
                 ]
      stdinLines = T.lines (TE.decodeUtf8Lenient stdin)
  -- Zip the keys with the stdin values.
  let effEnv = zip (map T.strip readKeys) stdinLines
  -- Find the exec command.
  case [ T.drop (T.length "exec ") p | p <- parts, "exec " `T.isPrefixOf` p ] of
    (execCmd : _) -> do
      url <- T.stripPrefix "gh repo clone '" execCmd
      pure (T.takeWhile (/= '\'') url, effEnv)
    [] -> Nothing

-- | Parse the env-prefix format: @env K='V' … gh repo clone '<url>' …@
parseEnvGhCloneCmd :: Text -> Maybe (Text, [(Text, Text)])
parseEnvGhCloneCmd cmd = case reverse (T.splitOn " && " cmd) of
  [] -> Nothing
  (final : _) -> do
    afterEnv <- T.stripPrefix "env " final
    let ws = T.words afterEnv
        (assigns, rest) = span isAssign ws
        effEnv = mapMaybe parseAssign assigns
        trailing = T.unwords rest
    url <- T.stripPrefix "gh repo clone '" trailing
    pure (T.takeWhile (/= '\'') url, effEnv)
  where
    isAssign w = case T.uncons w of
      Just (c, _) -> c /= '\'' && T.any (== '=') w && "=" `T.isPrefixOf` T.dropWhile isNameChar w
      Nothing     -> False
    isNameChar c = isAsciiLower c || isAsciiUpper c || c == '_'
    parseAssign w = case T.breakOn "=" w of
      (k, v) | not (T.null k), "='" `T.isPrefixOf` v ->
        Just (k, T.takeWhile (/= '\'') (T.drop 2 v))
      _ -> Nothing

-- | The marker lines recording what the gh invocation saw.
ghMarkerLines :: Text -> [(Text, Text)] -> String
ghMarkerLines url effEnv = T.unpack (T.concat
  [ "URL='" <> url <> "'\n"
  , "GH_TOKEN='" <> fromMaybe "" (lookup "GH_TOKEN" effEnv) <> "'\n"
  , "GIT_TERMINAL_PROMPT='" <> fromMaybe "" (lookup "GIT_TERMINAL_PROMPT" effEnv) <> "'\n"
  ])

-- | The @security.toml@ half of the remote fixture: local execution is off, so
-- the resolver must take the session machine from @machines.toml@.
buildRemoteSecurityConfig :: SecurityConfig
buildRemoteSecurityConfig =
  defaultSecurityConfig
    { scUntrustedExec = Just (UntrustedExecFileConfig False False) }

-- | The @machines.toml@ half of the remote fixture: one machine named
-- @default@, whose coordinates point at the local sshd the fixture starts.
--
-- @host@ must NOT be a loopback form. Resolution's loopback guard refuses a
-- machine whose host is @localhost@, @127.0.0.0/8@, @::1@ and the unspecified
-- addresses (that is DW-5), so a fixture describing a separate machine cannot
-- spell one of those — the fixture would then be exercising a configuration the
-- product rejects, and every remote test would fail-closed for the wrong
-- reason. @exec.internal@ is a name that resolves nowhere: the fake runner
-- never dials, it only records the argv, so the name is free to be honest.
--
-- The identity (private key) must be set so @sshExecArgv@ passes @-i <key>@.
-- Without it SSH falls back to the default keys and the agent, neither of which
-- has the test key.
writeRemoteMachinesToml
  :: SealPaths -> FilePath -> String -> Text -> Maybe FilePath -> IO ()
writeRemoteMachinesToml paths tmp user host mKeyfilePath = do
  let path = machinesFilePath paths
  createDirectoryIfMissing True (takeDirectory path)
  TIO.writeFile path $ T.unlines $
    [ "default = \"default\""
    , "[machines.default]"
    , "host = \"" <> host <> "\""
    , "user = \"" <> T.pack user <> "\""
    ]
    <> maybe [] (\k -> [ "identity = \"" <> T.pack k <> "\"" ]) mKeyfilePath
    <> [ "workspace = \"" <> T.pack (tmp </> "cache" </> "remote-workspace") <> "\"" ]

-- | A name for this machine that the loopback guard does not refuse.
--
-- This fixture runs a real @sshd@ on the test host, so the harness must dial
-- something that reaches it. @localhost@ and @127.0.0.0/8@ are exactly what the
-- guard rejects — a machine claiming to be the harness machine would defeat the
-- two-plane split — so dialling them would make every remote test fail-closed
-- for a reason unrelated to what it asserts.
--
-- The machine's own hostname is the honest answer: it is not a loopback form, it
-- really is this host, and in practice it resolves back to it. It is *not*
-- verified here. If it does not resolve, @sshd@ is unreachable and the existing
-- @SSH to localhost not working@ guard turns the test into a pending rather than
-- a false failure — which is why this is a hostname and not an address: the repo
-- URL built from it goes through credential resolution, and an IP literal there
-- is refused ("only github.com is supported") before any SSH happens.
-- | A dialable address for this machine that the loopback guard does not
-- refuse.
--
-- This fixture runs a real @sshd@ on the test host, so the harness's machine
-- list must name something that reaches it. @localhost@ and @127.0.0.0/8@ are
-- exactly what the guard rejects — a machine claiming to be the harness machine
-- would defeat the two-plane split — so naming them would make every remote test
-- fail-closed for a reason unrelated to what it asserts.
--
-- A non-loopback address of a local interface is the honest answer: it really is
-- this host, it really is dialable, and it is not a loopback form. That the
-- machine *is* this host is a separate question, and the design answers it with
-- the connect-time host-key comparison (WU-15), not with the host string — so a
-- LAN address here is a legitimate configured machine, not a loophole.
--
-- Note this is only the /transport/ address. The repo URL keeps its
-- @localhost@ shape: it is a credential-resolution input, and that layer
-- accepts only @github.com@.
selfHostName :: IO String
selfHostName = do
  addrs <- map (show . ipv4) <$> getNetworkInterfaces
  case filter (not . isLoopbackish) addrs of
    (a : _) -> pure a
    []      -> pure "localhost"
  where
    isLoopbackish a = take 4 a == "127." || a == "0.0.0.0" || a == "::"

-- ---------------------------------------------------------------------------
-- Test helpers
-- ---------------------------------------------------------------------------

-- | Create a provider tab via POST /api/tabs/new. Returns the session id.
callApiNewTab :: ApiTestEnv -> Text -> Text -> IO Text
callApiNewTab env provider model = do
  req <- testPost ["api", "tabs", "new"]
    (A.encode (A.object
      [ "kind" .= ("provider" :: Text)
      , "provider" .= provider
      , "model" .= model
      ]))
  (st, body) <- runAppBody (ateApp env) req
  if st /= 200
    then error ("callApiNewTab: expected 200, got " <> show st <> ": " <> show body)
    else case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> case KeyMap.lookup (Key.fromText "session_id") o of
        Just (A.String s) -> do
          -- Existing tests on a known-window model (llama3.2) would block on
          -- the new truncation prompt; treat the session as already asked.
          case mkSessionId s of
            Left e -> error ("callApiNewTab: bad session id: " <> T.unpack e)
            Right sid -> do
              _ <- claimContextTruncationPrompt (atePaths env) sid
              exists <- doesFileExist (sessionContextTruncationPromptedPath (atePaths env) sid)
              unless exists (error "callApiNewTab: truncation marker missing")
          pure s
        _ -> error "callApiNewTab: no session_id in response"
      _ -> error "callApiNewTab: invalid JSON response"

-- | Send a message to a session via POST /api/sessions/:id/send.
-- Returns the response body for inspection.
sendMsgToSession :: ApiTestEnv -> Text -> Text -> IO BL.ByteString
sendMsgToSession env sid msg = do
  req <- testPost ["api", "sessions", sid, "send"]
    (A.encode (A.object ["message" .= msg]))
  (st, body) <- runAppBody (ateApp env) req
  when (st /= 200) (error ("sendMsgToSession: expected 200, got " <> show st <> ": " <> show body))
  -- The turn runs async; wait for it to complete by polling the
  -- transcript for a stable entry count (the turn is done when no
  -- new entries appear for 50ms). The ScriptProvider returns
  -- instantly, so this typically resolves in 1-2 polls.
  waitForTurnComplete env sid
  pure body

-- | Poll the transcript until the turn is complete.
--
-- The turn runs asynchronously (forked by 'handleSend'), so the HTTP
-- response returns before the turn finishes. We need to wait for the
-- full script to play out before reading the transcript.
--
-- Strategy: first wait for at least one entry to appear (the turn has
-- started writing), then poll 'sessionTurnInFlight' (which checks the
-- session lock MVar) until it returns 'False' — the turn has released
-- the lock and is truly done. This is robust against mid-turn gaps
-- where the entry count temporarily stabilizes (e.g. between writing a
-- response entry and its tool_result, when an Audited opcode performs
-- an fsync that takes >50ms on a loaded CI machine).
--
-- Falls back to the count-stability heuristic (two consecutive reads
-- with the same count 50ms apart) when 'adSend' is not wired (tests
-- without the full runtime).
waitForTurnComplete :: ApiTestEnv -> Text -> IO ()
waitForTurnComplete env sid = case adSend (ateDeps env) of
  Nothing -> countStabilityFallback
  Just sendDeps -> case mkSessionId sid of
    Left _ -> countStabilityFallback
    Right sId -> do
      -- Phase 1: wait for at least one entry (turn has started).
      waitForFirstEntry
      -- Phase 2: poll until the turn is no longer in flight.
      waitForNotInFlight sendDeps sId
  where
    gapUs = 50000
    timeoutUs = 5000000
    countStabilityFallback = go timeoutUs Nothing
      where
        go remaining mLastCount
          | remaining <= 0 = pure ()
          | otherwise = do
              entries <- getTranscript env sid
              let count = length entries
              case mLastCount of
                Just prev | prev == count -> pure ()  -- stable
                _ -> do
                  threadDelay gapUs
                  go (remaining - gapUs) (Just count)
    waitForFirstEntry = go timeoutUs
      where
        go remaining
          | remaining <= 0 = pure ()
          | otherwise = do
              entries <- getTranscript env sid
              when (null entries) $ do
                threadDelay gapUs
                go (remaining - gapUs)
    waitForNotInFlight sendDeps sId = go timeoutUs
      where
        go remaining
          | remaining <= 0 = pure ()
          | otherwise = do
              inFlight <- sessionTurnInFlight (sdLocks sendDeps) sId
              when inFlight $ do
                threadDelay gapUs
                go (remaining - gapUs)

-- | Like 'sendMsgToSession' but returns the (status, body) for debugging.
sendMsgToSessionRaw :: ApiTestEnv -> Text -> Text -> IO (Int, BL.ByteString)
sendMsgToSessionRaw env sid msg = do
  req <- testPost ["api", "sessions", sid, "send"]
    (A.encode (A.object ["message" .= msg]))
  runAppBody (ateApp env) req

-- | POST a JSON body to an API path; the reply's status and decoded body.
postApiJson :: ApiTestEnv -> [Text] -> A.Value -> IO (Int, Maybe A.Value)
postApiJson env path body = do
  req <- testPost path (A.encode body)
  (st, out) <- runAppBody (ateApp env) req
  pure (st, A.decode out)

-- | GET an API path; the reply's status and decoded body.
getApiJson :: ApiTestEnv -> [Text] -> IO (Int, Maybe A.Value)
getApiJson env path = do
  (st, out) <- runAppBody (ateApp env) (testRequest path)
  pure (st, A.decode out)

-- | Clone a repo into a session's workdir via
-- @POST /api/sessions/:id/setup-repo@ — the endpoint the web combo box
-- calls. Returns the (status, body) for inspection.
callSetupRepoRaw :: ApiTestEnv -> Text -> Text -> IO (Int, BL.ByteString)
callSetupRepoRaw env sid url = do
  req <- testPost ["api", "sessions", sid, "setup-repo"]
    (A.encode (A.object ["url" .= url]))
  runAppBody (ateApp env) req

-- | Get the transcript as a JSON array.
getTranscript :: ApiTestEnv -> Text -> IO [A.Value]
getTranscript env sid = do
  let req = testRequest ["api", "sessions", sid, "transcript"]
  (st, body) <- runAppBody (ateApp env) req
  if st /= 200
    then error ("getTranscript: expected 200, got " <> show st)
    else case A.decode body :: Maybe A.Value of
      Just (A.Array a) -> pure (toList a)
      _ -> pure []

-- | Poll the transcript until the predicate holds, or timeout after 5
-- seconds. The turn runs asynchronously, so the transcript may not be
-- on disk yet when this is called.
waitForTranscript :: ApiTestEnv -> Text -> ([A.Value] -> Bool) -> IO [A.Value]
waitForTranscript env sid predicate = go 5000000
  where
    stepUs = 10000
    go remaining
      | remaining <= 0 = getTranscript env sid  -- last attempt
      | otherwise = do
          entries <- getTranscript env sid
          if predicate entries
            then pure entries
            else do
              threadDelay stepUs
              go (remaining - stepUs)

-- | Assert the transcript contains the given text substring.
-- The turn runs asynchronously (forked by handleSend), so the reply
-- may not be on disk yet. Poll up to 5 seconds (10ms intervals).
assertTranscriptContains :: ApiTestEnv -> Text -> Text -> IO ()
assertTranscriptContains env sid needle = do
  entries <- waitForTranscript env sid (\es -> needle `T.isInfixOf` T.pack (show es))
  let bodyText = T.pack (show entries)
  unless (needle `T.isInfixOf` bodyText)
    (error ("assertTranscriptContains: \"" <> T.unpack needle <> "\" not found in transcript"))

-- | Replace the mock provider's script. Use after 'callApiNewTab' when the
-- test body needs to inject dynamic values (e.g. a clone URL that depends
-- on the dummy repo's temp path) into the LLM responses.
setScript :: ApiTestEnv -> [CompletionResponse] -> IO ()
setScript env = writeIORef (ateProviderRef env)

-- ---------------------------------------------------------------------------
-- WAI request helpers (self-contained — no ApiSpec dependency)
-- ---------------------------------------------------------------------------

testRequest :: [Text] -> Request
testRequest path = defaultRequest { requestMethod = methodGet, pathInfo = path }

testPost :: [Text] -> BL.ByteString -> IO Request
testPost path body = do
  usedRef <- newIORef False
  let readChunk = do
        already <- readIORef usedRef
        if already
          then pure BC.empty
          else do writeIORef usedRef True
                  pure (BL.toStrict body)
  pure (setRequestBodyChunks readChunk (defaultRequest { requestMethod = methodPost, pathInfo = path }))

runAppBody :: Application -> Request -> IO (Int, BL.ByteString)
runAppBody app req = do
  mv <- newEmptyMVar
  void $ app req (\resp -> do
    let st = statusCode (responseStatus resp)
        body = case resp of
          ResponseBuilder _ _ b -> BSB.toLazyByteString b
          _ -> BL.fromStrict BC.empty
    putMVar mv (st, body)
    pure ResponseReceived)
  takeMVar mv

-- ---------------------------------------------------------------------------
-- Misc helpers
-- ---------------------------------------------------------------------------

-- | Run a process with optional cwd, failing on non-zero exit.
runProc :: String -> [String] -> Maybe FilePath -> IO ()
runProc cmd args mCwd = do
  let cp = (proc cmd args) { cwd = mCwd }
  (ec, _, err) <- readCreateProcessWithExitCode cp ""
  case ec of
    ExitSuccess -> pure ()
    ExitFailure n -> error (cmd <> " exited " <> show n <> ": " <> err)

-- | Get the current OS username.
whoami :: IO String
whoami = do
  (ec, out, _) <- readCreateProcessWithExitCode (proc "whoami" []) ""
  case ec of
    ExitSuccess -> pure (filter (not . isSpace) out)
    ExitFailure _ -> pure "nobody"

-- | Strict file read (avoids lazy IO surprises).
readFileStrict :: FilePath -> IO String
readFileStrict path = do
  bs <- BC.readFile path
  pure (T.unpack (TE.decodeUtf8Lenient bs))

-- | isInfixOf for String.
isInfixOfStr :: String -> String -> Bool
isInfixOfStr needle = go
  where
    go [] = False
    go s@(_ : cs)
      | prefix needle s = True
      | otherwise = go cs
    prefix [] _ = True
    prefix _ [] = False
    prefix (p : ps) (q : qs) = p == q && prefix ps qs

-- | Test that SSH to localhost works: generate a throwaway passphrase-less
-- key, add it to authorized_keys, attempt an SSH echo, then clean up.
-- Returns True if SSH works, False otherwise.
testSshToLocalhost :: IO Bool
testSshToLocalhost =
  catch
    (do
      tmp <- getTemporaryDirectory
      let keyPath = tmp </> "seal-ssh-test-key"
      -- Generate a throwaway key.
      (genEc, _, _) <- readCreateProcessWithExitCode
        (proc "ssh-keygen" ["-t", "ed25519", "-f", keyPath, "-N", "", "-C", "seal-ssh-test"]) ""
      if genEc /= ExitSuccess then pure False else do
        -- Add the public key to authorized_keys.
        homeDir <- getHomeDirectory
        let sshDir = homeDir </> ".ssh"
            authKeysPath = sshDir </> "authorized_keys"
        createDirectoryIfMissing True sshDir
        pubKey <- readFileStrict (keyPath <> ".pub")
        appendFile authKeysPath (pubKey <> "\n")
        -- Try SSH.
        (sshEc, _, _) <- readCreateProcessWithExitCode
          (proc "ssh"
            [ "-o", "StrictHostKeyChecking=no"
            , "-o", "UserKnownHostsFile=/dev/null"
            , "-o", "IdentitiesOnly=yes"
            , "-o", "BatchMode=yes"
            , "-i", keyPath
            , "localhost", "echo", "ok"
            ]) ""
        -- Clean up the key from authorized_keys.
        exists <- doesFileExist authKeysPath
        when exists $ do
          content <- readFileStrict authKeysPath
          let filtered = unlines (filter (not . isInfixOfStr pubKey) (lines content))
          writeFile authKeysPath filtered
        pure (sshEc == ExitSuccess))
    (\(_ :: SomeException) -> pure False)

-- | A stub 'AgentWorkerBuilder' for gateway API integration tests that
-- exercise 'AGENT_START'. Returns a 'ChildWorkerOutcome' immediately — no
-- provider call, no real turn — so 'AGENT_START' completes synchronously
-- through the gateway without a live LLM. The child "completes" with the
-- 'SessionId' it was passed (the second argument), mirroring what the
-- production 'mkDelegateWorker' reports via 'cwoChildSession'. The
-- 'ChildRunHooks' are ignored (matching the production worker's discard of
-- them at 'Seal.Agent.Runtime.Delegation.Worker' line 155) — surfacing the
-- @_hooks@ no-op is the job of the integration tests, not this stub.
stubChildWorker :: AgentWorkerBuilder
stubChildWorker _def sid _task _hooks =
  pure (ChildWorkerOutcome (Just "child done") CerCompleted 0 0 (Just sid))
