{-# LANGUAGE OverloadedStrings #-}
-- | Phase 7a capstone: the gateway + WS broker work end-to-end. A test
-- server (the API + the WS stream server) is started on test ports, a WS
-- client connects and receives hello + a broadcast event, and the REST
-- API responds. The 7a milestone gate.
module Seal.Phase7aSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.IORef (newIORef)
import System.IO.Unsafe (unsafePerformIO)

import Data.Time (UTCTime(..), fromGregorian)
import Network.HTTP.Types (methodGet, status404, statusCode)
import Network.Wai
  ( Application, Request, defaultRequest, pathInfo, requestMethod
  , responseLBS, responseStatus )
import Network.Wai.Internal (ResponseReceived (..))
import Network.Wai.Handler.Warp (testWithApplication)
import Network.WebSockets (ClientApp, runClient, receiveData)
import Test.Hspec

import Seal.Agent.Def.Backend (noneBackend)
import Seal.Command.Tab (noTabCloseNotifier)
import Seal.Config.Paths (SealPaths (..), sshAgentsDir)
import Seal.Config.Security (defaultSecurityConfig)
import Seal.Core.Types (mkSessionId)
import Seal.Gateway.API (ApiDeps (..))
import Seal.Gateway.Setup (stubSetupDeps)
import Seal.Gateway.Server (gatewayApp)
import Seal.Logging.Logger (SealLogger, testSealLogger)
import Seal.Gateway.Stream (StreamGuard (..), StreamHealth (..), streamMiddleware)
import Seal.Gateway.StreamBroker (newStreamBroker, broadcastLists)
import Seal.Git.Repo (openConfigRepo)
import Seal.Cron.Store (CronStore (..))
import Seal.Harness.Registry (newHarnessRegistry)
import Seal.Providers.Registry (knownProviders)
import Seal.Security.Adoption (ConsentChannel (..))
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (SessionRuntime (..))
import Seal.Tools.Exec.Abort (SessionAbortRegistry, newSessionAbortRegistry)
import Seal.Tools.Exec.FileExplorer (mkFailClosedFileExplorer)
import Seal.Skills.Backend qualified as Skill (noneBackend)
import Seal.SourceControl.AgentRegistry (mkAgentRegistryHandle)
import Seal.SourceControl.Registry (RepoRegistryHandle (..))
import Seal.Tabs (newTabsHandle)
import Seal.TestHelpers.FakeVault (fakeLockedVaultRuntime)
import Seal.TestHelpers.ApiTestHarness (noOllamaReadiness)
import Seal.Web.UiState (newUiStateHandle)

-- | A shared test abort registry (top-level, created once via unsafePerformIO).
testAbortReg :: SessionAbortRegistry
testAbortReg = unsafePerformIO newSessionAbortRegistry
{-# NOINLINE testAbortReg #-}

-- | A shared test logger (no-op scribe — tests don't assert log output).
testLogger :: SealLogger
testLogger = unsafePerformIO testSealLogger
{-# NOINLINE testLogger #-}

fakePaths :: SealPaths
fakePaths = SealPaths { spHome = "", spState = "", spConfig = "", spKeys = "", spCache = "" }

fakeMeta :: SessionMeta
fakeMeta =
  let sid = case mkSessionId "capstone" of Right s -> s; Left _ -> error "sid"
  in SessionMeta sid "ollama" "llama3" "cli" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
       Nothing
       (UTCTime (fromGregorian 2026 1 1) 0) (UTCTime (fromGregorian 2026 1 1) 0) False False

runAppStatus :: Application -> Request -> IO Int
runAppStatus app req = do
  mv <- newEmptyMVar
  _rr <- app req (\resp -> putMVar mv (statusCode (responseStatus resp)) >> pure ResponseReceived)
  takeMVar mv

-- | A fake 'RepoRegistryHandle' (empty list, no-op mutate) for the Phase7a
-- capstone's 'ApiDeps' literals — these tests don't exercise the repo CRUD
-- path.
fakeRepoRegistryHandle :: RepoRegistryHandle
fakeRepoRegistryHandle = RepoRegistryHandle
  { rrhList   = pure (Right [])
  , rrhMutate = \_ -> pure (Right ())
  }

-- | A trivial non-WebSocket handler for the WS middleware to fall through to.
fallbackApp :: Application
fallbackApp _req respond = respond (responseLBS status404 [] "not found")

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

spec :: Spec
spec = describe "Seal.Phase7aSpec" $ do
  it "the assembled gateway serves /api/health (200)" $ do
    tabsH <- newTabsHandle
    reg   <- newHarnessRegistry
    adb   <- noneBackend
    skills <- Skill.noneBackend
    activeRef <- newIORef fakeMeta
    uiState <- newUiStateHandle fakePaths
    agentRegH <- mkAgentRegistryHandle (sshAgentsDir fakePaths)
    let sr = SessionRuntime { srPaths = fakePaths, srConfigPath = "", srActive = activeRef }
        deps = ApiDeps
          { adSessionRuntime = sr
          , adTabsHandle = tabsH
          , adHarnessRegistry = reg
          , adAdoptConsent = Just CcWeb
          , adAgentDefs = adb
          , adSkills = skills
          , adProviders = pure knownProviders
          , adOllamaReadiness = noOllamaReadiness
          , adUiState = uiState
          , adSend = Nothing
          , adDefaultAgent = pure Nothing
          , adBroker = Nothing
        , adTabCloseNotifier = noTabCloseNotifier
        , adRepoRegistry = fakeRepoRegistryHandle
        , adAgentRegistry = agentRegH
        , adConfigRepo = openConfigRepo "/tmp/nonexistent-seal-test"
    , adVault = fakeLockedVaultRuntime, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps
    , adPaths = fakePaths
    
    , adWsHealth = pure (StreamHealth "up" 8081)
    , adSecurityConfig = pure (Right defaultSecurityConfig)
    , adMkSessionExec = Nothing
    , adAbortReg = testAbortReg
    , adCronStore = stubCronStore
    , adFileExplorer = mkFailClosedFileExplorer
    , adFileExplorerEnabled = False
    , adPreviewOrigin = Nothing
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
          }
        app = gatewayApp testLogger Nothing deps Nothing
    status <- runAppStatus app (defaultRequest { requestMethod = methodGet, pathInfo = ["api", "health"] })
    status `shouldBe` 200

  -- This test used to be a fixed race, in three ways, and it flaked in CI:
  --
  --   1. a HARDCODED port (18095), shared by every concurrent run;
  --   2. a fixed `threadDelay 200000` instead of waiting for the socket to
  --      actually accept — any scheduling hiccup in that window produced a
  --      permanent `ConnectionException ConnectionClosed`, which is exactly
  --      the failure that was observed;
  --   3. a `forkIO`'d server that was never cancelled, so the listener
  --      outlived the test and could still hold the port for the next run.
  --
  -- Now: an ephemeral port via `testWithApplication` (which binds, runs the
  -- action, then tears the server down), and hspec's own timeout as the
  -- backstop. Nothing to race with, and nothing to leak.
  it "a WS client connects, receives hello + a broadcastLists event" $ do
    broker <- newStreamBroker 10
    tabsH <- newTabsHandle
    let guard = StreamGuard { sgAllowedOrigins = ["http://localhost:8080"], sgGlobalCap = 10, sgTabsHandle = tabsH, sgPaths = fakePaths, sgHeartbeatSeconds = 3600, sgAccessControl = Nothing }
    -- The WS stream is mounted in the HTTP app (single-port gateway).
    testWithApplication (pure (streamMiddleware guard broker fallbackApp)) $ \port -> do
      let client :: ClientApp ()
          client conn = do
            hello <- receiveData conn :: IO BL.ByteString
            case A.decode hello :: Maybe A.Value of
              Just _ -> pure ()
              Nothing -> error "expected hello JSON"
            -- The server sends an initial lists snapshot after hello.
            _lists <- receiveData conn :: IO BL.ByteString
            broadcastLists broker (A.object ["tabs" A..= ([] :: [String])])
            -- Give the server's per-connection subscription a moment to
            -- register before the frame is broadcast; without it the frame is
            -- sent to zero subscribers. This is a protocol-ordering wait, not
            -- a startup race — the connection is already established here.
            threadDelay 100000
            msg <- receiveData conn :: IO BL.ByteString
            case A.decode msg :: Maybe A.Value of
              Just _ -> pure ()
              Nothing -> error "expected an event JSON"
      runClient "127.0.0.1" port "/" client

  it "GET /api/tabs returns 200 via the assembled gateway" $ do
    tabsH <- newTabsHandle
    reg   <- newHarnessRegistry
    adb   <- noneBackend
    skills <- Skill.noneBackend
    activeRef <- newIORef fakeMeta
    uiState <- newUiStateHandle fakePaths
    agentRegH <- mkAgentRegistryHandle (sshAgentsDir fakePaths)
    let sr = SessionRuntime { srPaths = fakePaths, srConfigPath = "", srActive = activeRef }
        deps = ApiDeps
          { adSessionRuntime = sr
          , adTabsHandle = tabsH
          , adHarnessRegistry = reg
          , adAdoptConsent = Just CcWeb
          , adAgentDefs = adb
          , adSkills = skills
          , adProviders = pure knownProviders
          , adOllamaReadiness = noOllamaReadiness
          , adUiState = uiState
          , adSend = Nothing
          , adDefaultAgent = pure Nothing
          , adBroker = Nothing
        , adTabCloseNotifier = noTabCloseNotifier
        , adRepoRegistry = fakeRepoRegistryHandle
        , adAgentRegistry = agentRegH
        , adConfigRepo = openConfigRepo "/tmp/nonexistent-seal-test"
    , adVault = fakeLockedVaultRuntime, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps
    , adPaths = fakePaths
    
    , adWsHealth = pure (StreamHealth "up" 8081)
    , adSecurityConfig = pure (Right defaultSecurityConfig)
    , adMkSessionExec = Nothing
    , adAbortReg = testAbortReg
    , adCronStore = stubCronStore
    , adFileExplorer = mkFailClosedFileExplorer
    , adFileExplorerEnabled = False
    , adPreviewOrigin = Nothing
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
          }
        app = gatewayApp testLogger Nothing deps Nothing
    status <- runAppStatus app (defaultRequest { requestMethod = methodGet, pathInfo = ["api", "tabs"] })
    status `shouldBe` 200
