{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ServerSpec (spec) where

import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Data.CaseInsensitive (mk)
import Data.List (isInfixOf)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Time (UTCTime(..), fromGregorian)
import Control.Monad (when)
import Network.HTTP.Types (methodDelete, methodGet, methodPost, methodPut, status200, status401, statusCode)
import Network.Wai
  ( Application, Request, Response, defaultRequest, pathInfo, requestMethod
  , responseLBS, responseHeaders, responseStatus, setRequestBodyChunks )
import Network.Wai.Handler.Warp (getHost, getPort)
import Network.Wai.Internal (ResponseReceived (..))
import Data.String (fromString)
import System.IO.Temp (withSystemTempDirectory)
import System.IO.Unsafe (unsafePerformIO)
import System.Directory (createDirectoryIfMissing)
import Data.ByteString.Char8 qualified as BC
import Test.Hspec

import Seal.Gateway.Config (GatewayConfig (..), defaultGatewayConfig)
import Seal.Gateway.Stream (StreamHealth (..))
import Seal.Agent.Def.Backend (noneBackend)
import Seal.Config.Paths (SealPaths (..), sshAgentsDir)
import Seal.Config.Security (defaultSecurityConfig)
import Seal.Core.Types (mkSessionId)
import Seal.Gateway.Server (announceAccessChanges, gatewayApp, isExposedBind, requestTimingMiddlewareWith, warpSettingsFor)
import Seal.Gateway.StreamBroker (newStreamBroker, subscribe)
import Seal.Gateway.Types.Stream (BrokerEvent (..), ChangedArea (..))
import Seal.Gateway.Embedded (embeddedAssetCount)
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
import Seal.Command.Tab (noTabCloseNotifier)
import Seal.Git.Repo (openConfigRepo)
import Seal.Logging.Logger (SealLogger, testSealLogger)
import System.FilePath ((</>))
import Seal.Tabs (newTabsHandle)
import Seal.Gateway.API (ApiDeps (..))
import Seal.Gateway.Setup (stubSetupDeps)
import Seal.TestHelpers.FakeVault (fakeLockedVaultRuntime)
import Seal.TestHelpers.ApiTestHarness (noOllamaReadiness)
import Seal.Web.UiState (newUiStateHandle)
import Seal.Cron.Store (CronStore (..))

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
  let sid = case mkSessionId "test" of Right s -> s; Left _ -> error "sid"
  in SessionMeta sid "ollama" "llama3" "cli" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing Nothing (UTCTime (fromGregorian 2026 1 1) 0) (UTCTime (fromGregorian 2026 1 1) 0) False False

runAppStatus :: Application -> Request -> IO Int
runAppStatus app req = do
  mv <- newEmptyMVar
  _rr <- app req (\resp -> putMVar mv (statusCode (responseStatus resp)) >> pure ResponseReceived)
  takeMVar mv

-- | Run an app and capture the full Response (for header/body inspection).
runAppResp :: Application -> Request -> IO Response
runAppResp app req = do
  mv <- newEmptyMVar
  _rr <- app req (\resp -> putMVar mv resp >> pure ResponseReceived)
  takeMVar mv

-- | Check if a response has a specific header value (case-insensitive).
hasHeader :: Response -> BC.ByteString -> BC.ByteString -> Bool
hasHeader resp name value =
  any (\(n, v) -> n == mk name && v == value) (responseHeaders resp)

mkDeps :: IO ApiDeps
mkDeps = do
  tabsH <- newTabsHandle
  reg   <- newHarnessRegistry
  adb   <- noneBackend
  skills <- Skill.noneBackend
  activeRef <- newIORef fakeMeta
  uiState <- newUiStateHandle fakePaths
  let sr = SessionRuntime { srPaths = fakePaths, srConfigPath = "", srActive = activeRef }
      repoRegH = RepoRegistryHandle
        { rrhList   = pure (Right [])
        , rrhMutate = \_ -> pure (Right ())
        }
  agentRegH <- mkAgentRegistryHandle (sshAgentsDir fakePaths)
  pure (ApiDeps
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
    , adRepoRegistry = repoRegH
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
    })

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
spec :: Spec
spec = describe "Seal.Gateway.Server" $ do
  it "gatewayApp routes /api/health to the API" $ do
    deps <- mkDeps
    let app = gatewayApp testLogger Nothing deps Nothing
    status <- runAppStatus app (defaultRequest { pathInfo = ["api", "health"] })
    status `shouldBe` 200

  it "POST /api/client-log accepts a browser log line" $ do
    deps <- mkDeps
    remaining <- newIORef (Just (BC.pack "{\"level\":\"info\",\"msg\":\"unit test line\"}"))
    let readBody = do
          m <- readIORef remaining
          case m of
            Nothing -> pure (BC.pack "")
            Just chunk -> writeIORef remaining Nothing >> pure chunk
        req = setRequestBodyChunks readBody defaultRequest
          { requestMethod = methodPost, pathInfo = ["api", "client-log"] }
    status <- runAppStatus (gatewayApp testLogger Nothing deps Nothing) req
    status `shouldBe` 204

  it "gatewayApp returns 404 for a non-api path with no static dir" $ do
    deps <- mkDeps
    let app = gatewayApp testLogger Nothing deps Nothing
    status <- runAppStatus app (defaultRequest { pathInfo = ["foo", "bar"] })
    -- When assets are embedded: SPA fallback → 200.
    -- When no assets (fresh checkout): emptyEmbedResponse → 404.
    if embeddedAssetCount > 0
      then status `shouldBe` 200
      else status `shouldBe` 404

  -- ── Embedded serving tests (only when assets are embedded) ─────────

  it "serveEmbedded: GET / returns 200 (index.html) when assets embedded" $
    when (embeddedAssetCount > 0) $ do
      deps <- mkDeps
      let app = gatewayApp testLogger Nothing deps Nothing
      status <- runAppStatus app (defaultRequest { pathInfo = [] })
      status `shouldBe` 200

  it "serveEmbedded: GET /some/spa/route returns 200 (SPA fallback) when assets embedded" $
    when (embeddedAssetCount > 0) $ do
      deps <- mkDeps
      let app = gatewayApp testLogger Nothing deps Nothing
      status <- runAppStatus app (defaultRequest { pathInfo = ["some", "spa", "route"] })
      status `shouldBe` 200

  it "serveEmbedded: GET /assets/nonexistent.js returns 404 (asset miss)" $
    when (embeddedAssetCount > 0) $ do
      deps <- mkDeps
      let app = gatewayApp testLogger Nothing deps Nothing
      status <- runAppStatus app (defaultRequest { pathInfo = ["assets", "nonexistent.js"] })
      status `shouldBe` 404

  it "serveEmbedded: GET /user.profile returns 200 (SPA fallback, .profile not in assetExtensions)" $
    when (embeddedAssetCount > 0) $ do
      deps <- mkDeps
      let app = gatewayApp testLogger Nothing deps Nothing
      status <- runAppStatus app (defaultRequest { pathInfo = ["user.profile"] })
      status `shouldBe` 200

  it "serveEmbedded: all responses have X-Content-Type-Options: nosniff" $
    when (embeddedAssetCount > 0) $ do
      deps <- mkDeps
      let app = gatewayApp testLogger Nothing deps Nothing
      resp <- runAppResp app (defaultRequest { pathInfo = [] })
      responseStatus resp `shouldBe` status200
      hasHeader resp "X-Content-Type-Options" "nosniff" `shouldBe` True

  it "gatewayApp serves index.html for the root with a static dir" $
    withSystemTempDirectory "seal-static-test" $ \dir -> do
      BC.writeFile (dir </> "index.html") "<html>ok</html>"
      deps <- mkDeps
      let app = gatewayApp testLogger Nothing deps (Just dir)
      status <- runAppStatus app (defaultRequest { pathInfo = [] })
      status `shouldBe` 200

  -- ── Disk-path traversal tests ──────────────────────────────────────

  it "serveStatic: GET /../ does not return 200" $
    withSystemTempDirectory "seal-static-test" $ \dir -> do
      BC.writeFile (dir </> "index.html") "<html>ok</html>"
      deps <- mkDeps
      let app = gatewayApp testLogger Nothing deps (Just dir)
      status <- runAppStatus app (defaultRequest { pathInfo = [".."] })
      status `shouldNotBe` 200

  it "serveStatic: GET /subdir/file serves nested files" $
    withSystemTempDirectory "seal-static-test" $ \dir -> do
      createDirectoryIfMissing True (dir </> "assets")
      BC.writeFile (dir </> "assets" </> "test.js") "console.log('hi');"
      BC.writeFile (dir </> "index.html") "<html>ok</html>"
      deps <- mkDeps
      let app = gatewayApp testLogger Nothing deps (Just dir)
      status <- runAppStatus app (defaultRequest { pathInfo = ["assets", "test.js"] })
      status `shouldBe` 200

  it "serveStatic: GET /nonexistent.js returns 404 (asset miss, not HTML)" $
    withSystemTempDirectory "seal-static-test" $ \dir -> do
      BC.writeFile (dir </> "index.html") "<html>ok</html>"
      deps <- mkDeps
      let app = gatewayApp testLogger Nothing deps (Just dir)
      status <- runAppStatus app (defaultRequest { pathInfo = ["nonexistent.js"] })
      status `shouldBe` 404

  it "gatewayApp serves /api/openapi.json as JSON" $ do
    deps <- mkDeps
    let app = gatewayApp testLogger Nothing deps Nothing
    status <- runAppStatus app (defaultRequest { pathInfo = ["api", "openapi.json"], requestMethod = methodGet })
    status `shouldBe` 200

  it "gatewayApp serves /api/openapi as HTML (Swagger UI)" $ do
    deps <- mkDeps
    let app = gatewayApp testLogger Nothing deps Nothing
    status <- runAppStatus app (defaultRequest { pathInfo = ["api", "openapi"], requestMethod = methodGet })
    status `shouldBe` 200

  -- ── requestTimingMiddleware ─────────────────────────────────────────

  describe "announceAccessChanges" $ do
    let capture = do
          broker <- newStreamBroker 10
          seen <- newIORef []
          let sid = either (error . show) id (mkSessionId "changes")
          _ <- subscribe broker sid (\case BeChanged a -> modifyIORef' seen (a :); _ -> pure ()) (pure ())
          pure (Just broker, readIORef seen)
        okApp _ respond = respond (responseLBS status200 [] "{}")
        refusedApp _ respond = respond (responseLBS status401 [] "{}")
        call app m path = runAppStatus app (defaultRequest { pathInfo = path, requestMethod = m })

    it "announces access after a passkey is renamed, removed, added or confirmed with" $ do
      (mBroker, seen) <- capture
      let app = announceAccessChanges mBroker okApp
      _ <- call app methodPut ["api", "auth", "credentials", "abc"]
      _ <- call app methodDelete ["api", "auth", "credentials", "abc"]
      _ <- call app methodPost ["api", "auth", "credentials", "verify"]
      _ <- call app methodPost ["api", "auth", "enroll", "verify"]
      seen `shouldReturn` replicate 4 ChangedAccess

    it "announces nothing for a refused request or one that changes no passkey" $ do
      (mBroker, seen) <- capture
      _ <- call (announceAccessChanges mBroker refusedApp) methodDelete ["api", "auth", "credentials", "abc"]
      _ <- call (announceAccessChanges mBroker refusedApp) methodPost ["api", "auth", "enroll", "verify"]
      let app = announceAccessChanges mBroker okApp
      _ <- call app methodGet ["api", "auth", "credentials"]
      _ <- call app methodPost ["api", "auth", "credentials", "options"]
      _ <- call app methodPost ["api", "auth", "enroll", "options"]
      _ <- call app methodPost ["api", "auth", "login", "verify"]
      seen `shouldReturn` []

  describe "Seal.Gateway.Server.requestTimingMiddlewareWith" $ do
    let okApp _ respond = respond (responseLBS status200 [] "ok")

    it "logs the HTTP method, path, status, and duration for each request" $ do
      logRef <- newIORef ([] :: [String])
      let logger msg = modifyIORef' logRef (++ [msg])
          timedApp = requestTimingMiddlewareWith logger okApp
      status <- runAppStatus timedApp (defaultRequest { pathInfo = ["api", "lists"], requestMethod = methodGet })
      status `shouldBe` 200
      logs <- readIORef logRef
      length logs `shouldBe` 1
      case logs of
        (entry : _) -> do
          entry `shouldSatisfy` ("GET" `isInfixOf`)
          entry `shouldSatisfy` ("api/lists" `isInfixOf`)
          entry `shouldSatisfy` ("200" `isInfixOf`)
          entry `shouldSatisfy` ("ms" `isInfixOf`)
        [] -> expectationFailure "expected at least one log entry"

    it "is transparent — the response is unchanged" $ do
      logRef <- newIORef ([] :: [String])
      let logger msg = modifyIORef' logRef (++ [msg])
          timedApp = requestTimingMiddlewareWith logger okApp
      status <- runAppStatus timedApp (defaultRequest { pathInfo = ["api", "health"], requestMethod = methodGet })
      status `shouldBe` 200

    it "logs POST method correctly" $ do
      logRef <- newIORef ([] :: [String])
      let logger msg = modifyIORef' logRef (++ [msg])
          timedApp = requestTimingMiddlewareWith logger okApp
      _ <- runAppStatus timedApp (defaultRequest { pathInfo = ["api", "sessions", "new"], requestMethod = methodPost })
      logs <- readIORef logRef
      case logs of
        (entry : _) -> entry `shouldSatisfy` ("POST" `isInfixOf`)
        [] -> expectationFailure "expected at least one log entry"

  -- The gateway used to REFUSE to bind a non-loopback address when
  -- `untrusted_execution.mode = "remote"`. That was a compensating control for
  -- an unauthenticated config write that could flip `remote` to `local`; the
  -- type split removed the write, and the refusal then only pushed operators
  -- toward `mode = "local"` — the weaker configuration, because in remote mode
  -- the agent cannot reach the harness binary or its environment. What is left
  -- is a warning, so the only observable decision here is whether one is
  -- logged. A non-loopback bind is never refused.
  describe "isExposedBind" $ do
    it "warns for every address a remote client can reach" $
      map isExposedBind ["0.0.0.0", "::", "192.168.0.107", "seal.example.com"]
        `shouldBe` [True, True, True, True]

    it "does not warn for loopback, which nothing off-host can reach" $
      map isExposedBind ["127.0.0.1", "::1", "localhost"]
        `shouldBe` [False, False, False]

  -- ── warpSettingsFor ─────────────────────────────────────────────────
  -- Warp's default host preference is the IPv4 wildcard, so before
  -- 'warpSettingsFor' the configured host never reached the listener and
  -- `seal serve` bound every interface. These assertions are the only thing
  -- that distinguishes the two behaviours: connecting to localhost succeeds
  -- under a wildcard bind too.
  describe "warpSettingsFor" $ do
    it "binds the configured host" $ do
      getHost (warpSettingsFor defaultGatewayConfig)
        `shouldBe` fromString "localhost"
      getHost (warpSettingsFor defaultGatewayConfig { gcHost = "0.0.0.0" })
        `shouldBe` fromString "0.0.0.0"

    it "listens on the configured port" $
      getPort (warpSettingsFor defaultGatewayConfig { gcPort = 9090 })
        `shouldBe` 9090
