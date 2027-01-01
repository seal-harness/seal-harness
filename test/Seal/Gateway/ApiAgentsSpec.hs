{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiAgentsSpec (specWith) where

import Control.Monad (forM_)
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.IORef (newIORef)
import Data.Maybe (isJust)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Time (UTCTime(..), fromGregorian)
import Network.HTTP.Types (methodGet)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Seal.Agent.Def.Backend (noneBackend, adbRead, adbUpdate)
import Seal.Agent.Def.Types (AgentDef (..), mkAgentDefId)
import Seal.Channel.Cli (Backends (..), newBackends)
import Seal.Config.File (RuntimeConfig (..), defaultRuntimeConfig, loadRuntimeConfig, saveRuntimeConfig)
import Seal.Config.Paths (SealPaths (..))
import Seal.Config.Security (defaultSecurityConfig)
import Seal.Core.AllowList (AllowList (..))
import Seal.Core.Types (ModelId (..), mkSystemSessionId, OpName (..))
import Seal.Gateway.API
import Seal.Gateway.Setup (stubSetupDeps)
import Seal.Gateway.Stream (StreamHealth (..))
import Seal.Git.Repo (ensureConfigRepo, openConfigRepo)
import Seal.Harness.Registry (newHarnessRegistry)
import Seal.Providers.Registry (knownProviders)
import Seal.Security.Adoption (ConsentChannel (..))
import Seal.TestHelpers.FakeVault (fakeLockedVaultRuntime)
import Seal.Session.Store (SessionRuntime (..))
import Seal.TestHelpers.ApiTestHarness (noOllamaReadiness)
import Seal.Tools.Exec.FileExplorer (mkFailClosedFileExplorer)
import Seal.Skills.Backend qualified as Skill (markdownSkillBackend, noneBackend, sbCreate)
import Seal.Skills.Types (Skill (..), mkSkillId)
import Seal.Command.Tab (noTabCloseNotifier)
import Seal.Tabs (newTabsHandle)
import Seal.Web.UiState (newUiStateHandle)
import Seal.Memory.Embedding (nullEmbeddingBackend)
import Seal.Gateway.ApiFixtures

-- | Takes the state dir the aggregate created, so the suite keeps
-- exactly one shared temp dir (see @Seal.Gateway.ApiSpec@).
specWith :: FilePath -> Spec
specWith sharedStateDir = do
  let mkPaths = fakePaths { spState = sharedStateDir }
      mkApp = apiApp <$> mkDepsFor mkPaths

  it "GET /api/agents returns 200 with a JSON array" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "agents"])
    status `shouldBe` 200

  it "GET /api/agents marks the configured default agent isDefault=true" $ do
    -- Seed two agent defs, configure `default_agent = "zoe"`, and verify
    -- the zoe entry has isDefault=true and the other false.
    let mkAppDefault = do
          tabsH <- newTabsHandle
          reg   <- newHarnessRegistry
          adb   <- noneBackend
          skills <- Skill.noneBackend
          activeRef <- newIORef fakeMeta
          uiState <- newUiStateHandle mkPaths
          let now = UTCTime (fromGregorian 2026 7 1) 0
          let zoeId  = case mkAgentDefId "zoe" of Right x -> x; Left _ -> error "zoe"
              devId  = case mkAgentDefId "dev" of Right x -> x; Left _ -> error "dev"
              mkZoe = AgentDef zoeId "zoe" "" (ModelId "") Nothing AllowAll Nothing Nothing Nothing Nothing now now (mkSystemSessionId "manual")
              mkDev = AgentDef devId "dev" "" (ModelId "") Nothing AllowAll Nothing Nothing Nothing Nothing now now (mkSystemSessionId "manual")
          adbUpdate adb mkZoe
          adbUpdate adb mkDev
          let sr = SessionRuntime { srPaths = mkPaths, srConfigPath = "", srActive = activeRef }
              deps = ApiDeps
                { adSessionRuntime  = sr
                , adTabsHandle      = tabsH
                , adHarnessRegistry = reg
                , adAdoptConsent    = Just CcWeb
                , adAgentDefs       = adb
                , adSkills          = skills
                , adProviders       = pure knownProviders
                , adOllamaReadiness = noOllamaReadiness
                , adUiState         = uiState
                , adSend            = Nothing
                 , adDefaultAgent    = pure (Just "zoe")
                 , adBroker          = Nothing
    , adTabCloseNotifier = noTabCloseNotifier
        , adRepoRegistry     = fakeRepoRegistryHandle
        , adAgentRegistry    = fakeAgentRegH
    , adConfigRepo       = openConfigRepo "/tmp/nonexistent-seal-test"
                , adVault            = fakeLockedVaultRuntime, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps
                , adPaths            = fakePaths, adWsHealth = pure (StreamHealth "up" 8081), adAbortReg = testAbortReg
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
    , adSecurityConfig = pure (Right defaultSecurityConfig)
    , adMkSessionExec = Nothing
                 }
          pure (apiApp deps)
    app <- mkAppDefault
    (_, body) <- runAppBody app (testRequest methodGet ["api", "agents"])
    let arr = case A.decode body :: Maybe [A.Value] of
          Just xs -> xs
          Nothing -> error ("could not decode agents body: " ++ show body)
    length arr `shouldBe` 2
    let isDefaultOf v = case v of
          A.Object o -> case lookupK "isDefault" o of
            Just (A.Bool b) -> Just b
            _               -> Nothing
          _ -> Nothing
        nameOf v = case v of
          A.Object o -> case lookupK "name" o of
            Just (A.String n) -> Just n
            _                  -> Nothing
          _ -> Nothing
    let zoe = filter (\v -> nameOf v == Just "zoe") arr
        dev = filter (\v -> nameOf v == Just "dev") arr
    length zoe `shouldBe` 1
    length dev `shouldBe` 1
    case zoe of (z:_) -> isDefaultOf z `shouldBe` Just True
                _     -> expectationFailure "zoe missing"
    case dev of (d:_) -> isDefaultOf d `shouldBe` Just False
                _     -> expectationFailure "dev missing"

  -- ── Default-agent endpoint ──────────────────────────────────────────
  -- GET /api/agents/default returns the configured default; PUT sets it
  -- (persisted to config.toml) or clears it. The named agent must exist.

  it "GET /api/agents/default returns 200 + {agent: null} when no default configured" $ do
    app <- mkApp
    (_, body) <- runAppBody app (testRequest methodGet ["api", "agents", "default"])
    case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> lookupK "agent" o `shouldBe` Just A.Null
      _ -> expectationFailure "expected JSON object"

  it "PUT /api/agents/default sets the default + persists to config.toml" $
    withSystemTempDirectory "seal-default" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      let repo = openConfigRepo cfgRoot
      backends <- newBackends (SealPaths { spHome = cfgRoot, spState = cfgRoot </> "state", spConfig = cfgRoot, spKeys = cfgRoot </> "keys", spCache = cfgRoot </> "cache" }) repo nullEmbeddingBackend
      tabsH <- newTabsHandle
      reg <- newHarnessRegistry
      activeRef <- newIORef fakeMeta
      uiState <- newUiStateHandle (fakePaths { spState = tmp })
      let now = UTCTime (fromGregorian 2026 7 1) 0
          adb = bAgentDefs backends
          zoeId = case mkAgentDefId "zoe" of Right x -> x; Left _ -> error "zoe"
          zoe = AgentDef zoeId "zoe" "" (ModelId "") Nothing AllowAll Nothing Nothing Nothing Nothing now now (mkSystemSessionId "manual")
      adbUpdate adb zoe
      let paths = fakePaths { spState = tmp, spConfig = cfgRoot }
          sr = SessionRuntime { srPaths = paths, srConfigPath = cfgRoot </> "config.toml", srActive = activeRef }
          deps = ApiDeps
            { adSessionRuntime  = sr
            , adTabsHandle      = tabsH
            , adHarnessRegistry = reg
            , adAdoptConsent    = Just CcWeb
            , adAgentDefs       = adb
            , adSkills          = bSkills backends
            , adProviders       = pure knownProviders
            , adOllamaReadiness = noOllamaReadiness
            , adUiState         = uiState
            , adSend            = Nothing
             , adDefaultAgent    = do
                c <- loadRuntimeConfig (cfgRoot </> "config.toml")
                pure (case c of Right cfg -> rcDefaultAgent cfg; Left _ -> Nothing)
            , adBroker          = Nothing
    , adTabCloseNotifier = noTabCloseNotifier
        , adRepoRegistry     = fakeRepoRegistryHandle
        , adAgentRegistry    = fakeAgentRegH
    , adConfigRepo       = openConfigRepo "/tmp/nonexistent-seal-test"
                , adVault            = fakeLockedVaultRuntime, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps
                , adPaths            = fakePaths, adWsHealth = pure (StreamHealth "up" 8081), adAbortReg = testAbortReg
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
    , adSecurityConfig = pure (Right defaultSecurityConfig)
    , adMkSessionExec = Nothing
            }
          app = apiApp deps
      req <- testPut ["api", "agents", "default"]
        (A.encode (A.object [ "agent" .= ("zoe" :: T.Text) ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "agent" o `shouldBe` Just (A.String "zoe")
        _ -> expectationFailure "expected JSON object"
      -- The default landed on disk.
      eCfg <- loadRuntimeConfig (cfgRoot </> "config.toml")
      case eCfg of
        Right cfg -> rcDefaultAgent cfg `shouldBe` Just "zoe"
        Left e    -> expectationFailure ("config load failed: " <> T.unpack e)
      -- A follow-up GET /api/agents reflects the new default (zoe isDefault=true).
      (_, bodyList) <- runAppBody app (testRequest methodGet ["api", "agents"])
      case A.decode bodyList :: Maybe [A.Value] of
        Just xs -> do
          let isDefaultOf v = case v of
                A.Object o -> case lookupK "isDefault" o of Just (A.Bool b) -> Just b; _ -> Nothing
                _ -> Nothing
              nameOf v = case v of
                A.Object o -> case lookupK "name" o of Just (A.String n) -> Just n; _ -> Nothing
                _ -> Nothing
          case filter (\v -> nameOf v == Just "zoe") xs of
            (z:_) -> isDefaultOf z `shouldBe` Just True
            _     -> expectationFailure "zoe missing from list"
        Nothing -> expectationFailure "expected a list"

  it "PUT /api/agents/default with agent=null clears the default" $
    withSystemTempDirectory "seal-default" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      let repo = openConfigRepo cfgRoot
      backends <- newBackends (SealPaths { spHome = cfgRoot, spState = cfgRoot </> "state", spConfig = cfgRoot, spKeys = cfgRoot </> "keys", spCache = cfgRoot </> "cache" }) repo nullEmbeddingBackend
      tabsH <- newTabsHandle
      reg <- newHarnessRegistry
      activeRef <- newIORef fakeMeta
      uiState <- newUiStateHandle (fakePaths { spState = tmp })
      let adb = bAgentDefs backends
          cfgPath = cfgRoot </> "config.toml"
      -- Seed config.toml with a default already set.
      saveRuntimeConfig cfgPath defaultRuntimeConfig { rcDefaultAgent = Just "zoe" }
      let paths = fakePaths { spState = tmp, spConfig = cfgRoot }
          sr = SessionRuntime { srPaths = paths, srConfigPath = cfgPath, srActive = activeRef }
          deps = ApiDeps
            { adSessionRuntime  = sr
            , adTabsHandle      = tabsH
            , adHarnessRegistry = reg
            , adAdoptConsent    = Just CcWeb
            , adAgentDefs       = adb
            , adSkills          = bSkills backends
            , adProviders       = pure knownProviders
            , adOllamaReadiness = noOllamaReadiness
            , adUiState         = uiState
            , adSend            = Nothing
            , adDefaultAgent    = do
                c <- loadRuntimeConfig cfgPath
                pure (case c of Right cfg -> rcDefaultAgent cfg; Left _ -> Nothing)
            , adBroker          = Nothing
    , adTabCloseNotifier = noTabCloseNotifier
        , adRepoRegistry     = fakeRepoRegistryHandle
        , adAgentRegistry    = fakeAgentRegH
    , adConfigRepo       = openConfigRepo "/tmp/nonexistent-seal-test"
                , adVault            = fakeLockedVaultRuntime, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps
                , adPaths            = fakePaths, adWsHealth = pure (StreamHealth "up" 8081), adAbortReg = testAbortReg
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
    , adSecurityConfig = pure (Right defaultSecurityConfig)
    , adMkSessionExec = Nothing
            }
          app = apiApp deps
      req <- testPut ["api", "agents", "default"]
        (A.encode (A.object [ "agent" .= (Nothing :: Maybe T.Text) ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "agent" o `shouldBe` Just A.Null
        _ -> expectationFailure "expected JSON object"
      eCfg <- loadRuntimeConfig cfgPath
      case eCfg of
        Right cfg -> rcDefaultAgent cfg `shouldBe` Nothing
        Left e    -> expectationFailure ("config load failed: " <> T.unpack e)

  it "PUT /api/agents/default returns 404 when the named agent doesn't exist" $ do
    app <- mkApp
    req <- testPut ["api", "agents", "default"]
      (A.encode (A.object [ "agent" .= ("ghost" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 404

  it "PUT /api/agents/default returns 400 on a malformed agent id" $ do
    app <- mkApp
    req <- testPut ["api", "agents", "default"]
      (A.encode (A.object [ "agent" .= ("bad id!" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 400

  it "renaming the default agent moves the default to the new id" $
    withSystemTempDirectory "seal-default" $ \tmp -> do
      (app, cfgPath) <- defaultAgentApp tmp ["zoe"]
      put0 <- testPut ["api", "agents", "default"] (A.encode (A.object [ "agent" .= ("zoe" :: T.Text) ]))
      runAppStatus app put0 >>= (`shouldBe` 200)
      req <- testPut ["api", "agents", "zoe"] (A.encode (A.object [ "new_id" .= ("zara" :: T.Text) ]))
      runAppStatus app req >>= (`shouldBe` 200)
      fmap rcDefaultAgent <$> loadRuntimeConfig cfgPath `shouldReturn` Right (Just "zara")

  it "renaming an agent onto another agent's id is refused and keeps both" $
    withSystemTempDirectory "seal-default" $ \tmp -> do
      (app, _) <- defaultAgentApp tmp ["zoe", "max"]
      req <- testPut ["api", "agents", "zoe"] (A.encode (A.object [ "new_id" .= ("max" :: T.Text), "name" .= ("Zoe" :: T.Text) ]))
      runAppStatus app req >>= (`shouldBe` 409)
      (_, body) <- runAppBody app (testRequest methodGet ["api", "agents"])
      let ids = case A.decode body :: Maybe [A.Value] of
            Just xs -> [ i | A.Object o <- xs, Just (A.String i) <- [lookupK "id" o] ]
            Nothing -> []
      ids `shouldBe` ["max", "zoe"]
      (_, maxBody) <- runAppBody app (testRequest methodGet ["api", "agents", "max"])
      case A.decode maxBody :: Maybe A.Value of
        Just (A.Object o) -> lookupK "displayName" o `shouldBe` Just (A.String "max")
        _ -> expectationFailure "expected max"

  it "an agent or skill group that isn't a plain name is refused" $
    withSystemTempDirectory "seal-default" $ \tmp -> do
      (app, _) <- defaultAgentApp tmp ["zoe"]
      forM_ ["../up", "a/b", ".hidden", "..", "/abs", "a\\b", "a.b"] $ \g -> do
        post <- testPost ["api", "agents"] (A.encode (A.object [ "id" .= ("new1" :: T.Text), "group" .= (g :: T.Text) ]))
        runAppStatus app post >>= (`shouldBe` 400)
        put <- testPut ["api", "agents", "zoe"] (A.encode (A.object [ "group" .= (g :: T.Text) ]))
        runAppStatus app put >>= (`shouldBe` 400)
        skill <- testPost ["api", "skills"] (A.encode (A.object [ "id" .= ("s1" :: T.Text), "group" .= (g :: T.Text), "description" .= ("d" :: T.Text), "body" .= ("b" :: T.Text) ]))
        runAppStatus app skill >>= (`shouldBe` 400)
      ok <- testPut ["api", "agents", "zoe"] (A.encode (A.object [ "group" .= ("core-1" :: T.Text) ]))
      runAppStatus app ok >>= (`shouldBe` 200)

  it "deleting the default agent clears the default" $
    withSystemTempDirectory "seal-default" $ \tmp -> do
      (app, cfgPath) <- defaultAgentApp tmp ["zoe", "max"]
      put0 <- testPut ["api", "agents", "default"] (A.encode (A.object [ "agent" .= ("zoe" :: T.Text) ]))
      runAppStatus app put0 >>= (`shouldBe` 200)
      delOther <- testDelete ["api", "agents", "max"]
      runAppStatus app delOther >>= (`shouldBe` 204)
      fmap rcDefaultAgent <$> loadRuntimeConfig cfgPath `shouldReturn` Right (Just "zoe")
      del <- testDelete ["api", "agents", "zoe"]
      runAppStatus app del >>= (`shouldBe` 204)
      fmap rcDefaultAgent <$> loadRuntimeConfig cfgPath `shouldReturn` Right Nothing

  -- ── Agent CRUD ───────────────────────────────────────────────────────
  -- GET /api/agents now returns the full def (provider/model/system/tools)
  -- so the Agents UI can render + edit every field. POST creates, PUT
  -- updates (preserving created_at), GET one fetches, DELETE is idempotent.

  it "GET /api/agents returns the full def (provider/model/system/tools)" $ do
    -- Seed a def directly through the backend so the test is independent
    -- of POST. mkDepsFor uses the in-memory noneBackend; reach in via a
    -- second app built with the seeded backend.
    adb <- noneBackend
    skills <- Skill.noneBackend
    tabsH <- newTabsHandle
    reg <- newHarnessRegistry
    activeRef <- newIORef fakeMeta
    uiState <- newUiStateHandle mkPaths
    let now = UTCTime (fromGregorian 2026 7 1) 0
        aid = case mkAgentDefId "full" of Right x -> x; Left _ -> error "aid"
        d = AgentDef aid "Full Name" "anthropic" (ModelId "claude-sonnet-4") (Just "be terse")
            (AllowOnly (Set.fromList [OpName "FILE_READ", OpName "ASK_HUMAN"])) Nothing Nothing Nothing Nothing now now (mkSystemSessionId "manual")
    adbUpdate adb d
    let sr = SessionRuntime { srPaths = mkPaths, srConfigPath = "", srActive = activeRef }
        deps = ApiDeps
          { adSessionRuntime  = sr
          , adTabsHandle      = tabsH
          , adHarnessRegistry = reg
          , adAdoptConsent    = Just CcWeb
          , adAgentDefs       = adb
          , adSkills          = skills
          , adProviders       = pure knownProviders
          , adOllamaReadiness = noOllamaReadiness
          , adUiState         = uiState
          , adSend            = Nothing
          , adDefaultAgent    = pure Nothing
          , adBroker          = Nothing
    , adTabCloseNotifier = noTabCloseNotifier
        , adRepoRegistry     = fakeRepoRegistryHandle
        , adAgentRegistry    = fakeAgentRegH
    , adConfigRepo       = openConfigRepo "/tmp/nonexistent-seal-test"
                , adVault            = fakeLockedVaultRuntime, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps
                , adPaths            = fakePaths, adWsHealth = pure (StreamHealth "up" 8081), adAbortReg = testAbortReg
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
    , adSecurityConfig = pure (Right defaultSecurityConfig)
    , adMkSessionExec = Nothing
          }
        app' = apiApp deps
    (_, body) <- runAppBody app' (testRequest methodGet ["api", "agents"])
    let arr = case A.decode body :: Maybe [A.Value] of
          Just xs -> xs
          Nothing -> error ("could not decode agents body: " ++ show body)
    length arr `shouldBe` 1
    case arr of
      (A.Object o : _) -> do
        lookupK "id" o `shouldBe` Just (A.String "full")
        lookupK "displayName" o `shouldBe` Just (A.String "Full Name")
        lookupK "provider" o `shouldBe` Just (A.String "anthropic")
        lookupK "model" o `shouldBe` Just (A.String "claude-sonnet-4")
        lookupK "system" o `shouldBe` Just (A.String "be terse")
        -- tools is an array of opcode names (AllowOnly)
        case lookupK "tools" o of
          Just (A.Array xs) -> length xs `shouldBe` 2
          _ -> expectationFailure "expected tools array"
      _ -> expectationFailure "first agent not an object"

  it "POST /api/agents creates a def and GET /api/agents/:id returns it" $ do
    app <- mkApp
    req <- testPost ["api", "agents"]
      (A.encode (A.object
        [ "id" .= ("planner" :: T.Text)
        , "name" .= ("Planner" :: T.Text)
        , "provider" .= ("ollama" :: T.Text)
        , "model" .= ("llama3.2" :: T.Text)
        , "system" .= ("You plan tasks." :: T.Text)
        , "tools" .= (["FILE_READ", "ASK_HUMAN"] :: [T.Text])
        ]))
    (status, body) <- runAppBody app req
    status `shouldBe` 201
    case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> lookupK "id" o `shouldBe` Just (A.String "planner")
      _ -> expectationFailure "expected JSON object"
    -- Fetch it back via GET /api/agents/planner
    -- The noneBackend in mkApp is fresh each call, so POST + GET must share
    -- the SAME app. Use the first app for the GET.
    (_, body2) <- runAppBody app (testRequest methodGet ["api", "agents", "planner"])
    case A.decode body2 :: Maybe A.Value of
      Just (A.Object o) -> do
        lookupK "id" o `shouldBe` Just (A.String "planner")
        lookupK "provider" o `shouldBe` Just (A.String "ollama")
        lookupK "system" o `shouldBe` Just (A.String "You plan tasks.")
      _ -> expectationFailure "expected JSON object for GET one"

  it "POST /api/agents rejects a malformed id with 400" $ do
    app <- mkApp
    req <- testPost ["api", "agents"]
      (A.encode (A.object [ "id" .= ("bad id!" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 400

  it "POST /api/agents rejects a missing id with 400" $ do
    app <- mkApp
    req <- testPost ["api", "agents"] (A.encode (A.object [ "name" .= ("no id" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 400

  it "PUT /api/agents/:id updates an existing def and preserves created_at" $ do
    -- Build a seeded backend + app, then PUT a change and verify created_at
    -- is preserved while updated_at advances.
    adb <- noneBackend
    skills <- Skill.noneBackend
    tabsH <- newTabsHandle
    reg <- newHarnessRegistry
    activeRef <- newIORef fakeMeta
    uiState <- newUiStateHandle mkPaths
    let oldCreated = UTCTime (fromGregorian 2026 1 1) 0
        aid = case mkAgentDefId "eddy" of Right x -> x; Left _ -> error "aid"
        seed = AgentDef aid "Eddy" "ollama" (ModelId "llama3.2") Nothing AllowAll Nothing Nothing Nothing Nothing oldCreated oldCreated (mkSystemSessionId "manual")
    adbUpdate adb seed
    let sr = SessionRuntime { srPaths = mkPaths, srConfigPath = "", srActive = activeRef }
        deps = ApiDeps
          { adSessionRuntime  = sr
          , adTabsHandle      = tabsH
          , adHarnessRegistry = reg
          , adAdoptConsent    = Just CcWeb
          , adAgentDefs       = adb
          , adSkills          = skills
          , adProviders       = pure knownProviders
          , adOllamaReadiness = noOllamaReadiness
          , adUiState         = uiState
          , adSend            = Nothing
          , adDefaultAgent    = pure Nothing
          , adBroker          = Nothing
    , adTabCloseNotifier = noTabCloseNotifier
        , adRepoRegistry     = fakeRepoRegistryHandle
        , adAgentRegistry    = fakeAgentRegH
    , adConfigRepo       = openConfigRepo "/tmp/nonexistent-seal-test"
                , adVault            = fakeLockedVaultRuntime, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps
                , adPaths            = fakePaths, adWsHealth = pure (StreamHealth "up" 8081), adAbortReg = testAbortReg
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
    , adSecurityConfig = pure (Right defaultSecurityConfig)
    , adMkSessionExec = Nothing
          }
        app = apiApp deps
    req <- testPut ["api", "agents", "eddy"]
      (A.encode (A.object
        [ "name" .= ("Eddy 2" :: T.Text)
        , "provider" .= ("anthropic" :: T.Text)
        , "model" .= ("claude-sonnet-4" :: T.Text)
        , "system" .= ("be nice" :: T.Text)
        ]))
    (status, body) <- runAppBody app req
    status `shouldBe` 200
    case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> do
        lookupK "displayName" o `shouldBe` Just (A.String "Eddy 2")
        lookupK "provider" o `shouldBe` Just (A.String "anthropic")
        case lookupK "created_at" o of
          Just (A.String t) -> t `shouldSatisfy` ("2026-01-01" `T.isInfixOf`)
          _ -> expectationFailure "expected created_at string"
      _ -> expectationFailure "expected JSON object for PUT"

  it "PUT /api/agents/:id keeps the agent's spawn setting" $ do
    deps <- mkDepsFor fakePaths
    let t0 = UTCTime (fromGregorian 2026 1 1) 0
        aid = case mkAgentDefId "eddy" of Right x -> x; Left _ -> error "aid"
        seed = AgentDef aid "Eddy" "ollama" (ModelId "llama3.2") Nothing AllowAll Nothing Nothing Nothing (Just False) t0 t0 (mkSystemSessionId "manual")
    adbUpdate (adAgentDefs deps) seed
    req <- testPut ["api", "agents", "eddy"]
      (A.encode (A.object [ "description" .= ("a new description" :: T.Text) ]))
    runAppStatus (apiApp deps) req `shouldReturn` 200
    fmap adAllowSpawn <$> adbRead (adAgentDefs deps) aid `shouldReturn` Just (Just False)

  it "PUT /api/skills/:id moving a skill to another group leaves one file" $
    withSystemTempDirectory "seal-skill-move" $ \tmp -> do
      let cfgRoot = tmp </> "config"
          skillsDir = cfgRoot </> "skills"
          t0 = UTCTime (fromGregorian 2026 1 1) 0
          sid = case mkSkillId "x" of Right i -> i; Left _ -> error "sid"
      ensureConfigRepo cfgRoot
      skills <- Skill.markdownSkillBackend skillsDir (openConfigRepo cfgRoot)
      Skill.sbCreate skills (Skill sid "d" "b" (Just "A") t0 t0 (mkSystemSessionId "manual"))
      deps0 <- mkDepsFor fakePaths
      let deps = deps0 { adSkills = skills }
      req <- testPut ["api", "skills", "user/A/x"]
        (A.encode (A.object [ "group" .= ("B" :: T.Text), "description" .= ("d" :: T.Text) ]))
      runAppStatus (apiApp deps) req `shouldReturn` 200
      doesFileExist (skillsDir </> "A" </> "x.md") `shouldReturn` False
      doesFileExist (skillsDir </> "B" </> "x.md") `shouldReturn` True
      -- A rename that keeps the same file must not delete it.
      req2 <- testPut ["api", "skills", "user/B/x"]
        (A.encode (A.object [ "new_id" .= ("B/x" :: T.Text), "description" .= ("d" :: T.Text) ]))
      runAppStatus (apiApp deps) req2 `shouldReturn` 200
      doesFileExist (skillsDir </> "B" </> "x.md") `shouldReturn` True

  it "PUT /api/agents/:id on a missing def returns 404" $ do
    app <- mkApp
    req <- testPut ["api", "agents", "ghost"]
      (A.encode (A.object [ "name" .= ("Ghost" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 404

  it "PUT /api/agents/:id with new_id renames the def (old id gone, new id present)" $ do
    adb <- noneBackend
    skills <- Skill.noneBackend
    tabsH <- newTabsHandle
    reg <- newHarnessRegistry
    activeRef <- newIORef fakeMeta
    uiState <- newUiStateHandle mkPaths
    let oldCreated = UTCTime (fromGregorian 2026 1 1) 0
        oldId = case mkAgentDefId "alpha" of Right x -> x; Left _ -> error "aid"
        seed = AgentDef oldId "Alpha" "ollama" (ModelId "llama3.2") Nothing AllowAll Nothing Nothing Nothing Nothing oldCreated oldCreated (mkSystemSessionId "manual")
    adbUpdate adb seed
    let sr = SessionRuntime { srPaths = mkPaths, srConfigPath = "", srActive = activeRef }
        deps = ApiDeps
          { adSessionRuntime  = sr
          , adTabsHandle      = tabsH
          , adHarnessRegistry = reg
          , adAdoptConsent    = Just CcWeb
          , adAgentDefs       = adb
          , adSkills          = skills
          , adProviders       = pure knownProviders
          , adOllamaReadiness = noOllamaReadiness
          , adUiState         = uiState
          , adSend            = Nothing
          , adDefaultAgent    = pure Nothing
          , adBroker          = Nothing
    , adTabCloseNotifier = noTabCloseNotifier
        , adRepoRegistry     = fakeRepoRegistryHandle
        , adAgentRegistry    = fakeAgentRegH
    , adConfigRepo       = openConfigRepo "/tmp/nonexistent-seal-test"
                , adVault            = fakeLockedVaultRuntime, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps
                , adPaths            = fakePaths, adWsHealth = pure (StreamHealth "up" 8081), adAbortReg = testAbortReg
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
    , adSecurityConfig = pure (Right defaultSecurityConfig)
    , adMkSessionExec = Nothing
          }
        app = apiApp deps
    req <- testPut ["api", "agents", "alpha"]
      (A.encode (A.object [ "new_id" .= ("beta" :: T.Text), "name" .= ("Beta" :: T.Text) ]))
    (status, body) <- runAppBody app req
    status `shouldBe` 200
    case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> do
        lookupK "id" o `shouldBe` Just (A.String "beta")
        lookupK "displayName" o `shouldBe` Just (A.String "Beta")
        -- created_at preserved from the seed
        case lookupK "created_at" o of
          Just (A.String t) -> t `shouldSatisfy` ("2026-01-01" `T.isInfixOf`)
          _ -> expectationFailure "expected created_at string"
      _ -> expectationFailure "expected JSON object for rename"
    -- The old id is gone.
    (_, bodyOld) <- runAppBody app (testRequest methodGet ["api", "agents", "alpha"])
    case A.decode bodyOld :: Maybe A.Value of
      Just (A.Object o) -> lookupK "error" o `shouldSatisfy` isJust
      _ -> expectationFailure "expected 404 object for old id"
    -- The new id is readable.
    (_, bodyNew) <- runAppBody app (testRequest methodGet ["api", "agents", "beta"])
    case A.decode bodyNew :: Maybe A.Value of
      Just (A.Object o) -> lookupK "id" o `shouldBe` Just (A.String "beta")
      _ -> expectationFailure "expected JSON object for new id"

  it "PUT /api/agents/:id with a malformed new_id returns 400" $ do
    adb <- noneBackend
    skills <- Skill.noneBackend
    tabsH <- newTabsHandle
    reg <- newHarnessRegistry
    activeRef <- newIORef fakeMeta
    uiState <- newUiStateHandle mkPaths
    let now = UTCTime (fromGregorian 2026 7 1) 0
        aid = case mkAgentDefId "keep" of Right x -> x; Left _ -> error "aid"
        seed = AgentDef aid "Keep" "" (ModelId "") Nothing AllowAll Nothing Nothing Nothing Nothing now now (mkSystemSessionId "manual")
    adbUpdate adb seed
    let sr = SessionRuntime { srPaths = mkPaths, srConfigPath = "", srActive = activeRef }
        deps = ApiDeps
          { adSessionRuntime  = sr
          , adTabsHandle      = tabsH
          , adHarnessRegistry = reg
          , adAdoptConsent    = Just CcWeb
          , adAgentDefs       = adb
          , adSkills          = skills
          , adProviders       = pure knownProviders
          , adOllamaReadiness = noOllamaReadiness
          , adUiState         = uiState
          , adSend            = Nothing
          , adDefaultAgent    = pure Nothing
          , adBroker          = Nothing
    , adTabCloseNotifier = noTabCloseNotifier
        , adRepoRegistry     = fakeRepoRegistryHandle
        , adAgentRegistry    = fakeAgentRegH
    , adConfigRepo       = openConfigRepo "/tmp/nonexistent-seal-test"
                , adVault            = fakeLockedVaultRuntime, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps
                , adPaths            = fakePaths, adWsHealth = pure (StreamHealth "up" 8081), adAbortReg = testAbortReg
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
    , adSecurityConfig = pure (Right defaultSecurityConfig)
    , adMkSessionExec = Nothing
          }
        app = apiApp deps
    req <- testPut ["api", "agents", "keep"]
      (A.encode (A.object [ "new_id" .= ("bad id!" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 400

  it "DELETE /api/agents/:id returns 204 and the def is gone" $ do
    adb <- noneBackend
    skills <- Skill.noneBackend
    tabsH <- newTabsHandle
    reg <- newHarnessRegistry
    activeRef <- newIORef fakeMeta
    uiState <- newUiStateHandle mkPaths
    let now = UTCTime (fromGregorian 2026 7 1) 0
        aid = case mkAgentDefId "delme" of Right x -> x; Left _ -> error "aid"
        seed = AgentDef aid "delme" "" (ModelId "") Nothing AllowAll Nothing Nothing Nothing Nothing now now (mkSystemSessionId "manual")
    adbUpdate adb seed
    let sr = SessionRuntime { srPaths = mkPaths, srConfigPath = "", srActive = activeRef }
        deps = ApiDeps
          { adSessionRuntime  = sr
          , adTabsHandle      = tabsH
          , adHarnessRegistry = reg
          , adAdoptConsent    = Just CcWeb
          , adAgentDefs       = adb
          , adSkills          = skills
          , adProviders       = pure knownProviders
          , adOllamaReadiness = noOllamaReadiness
          , adUiState         = uiState
          , adSend            = Nothing
          , adDefaultAgent    = pure Nothing
          , adBroker          = Nothing
    , adTabCloseNotifier = noTabCloseNotifier
        , adRepoRegistry     = fakeRepoRegistryHandle
        , adAgentRegistry    = fakeAgentRegH
    , adConfigRepo       = openConfigRepo "/tmp/nonexistent-seal-test"
                , adVault            = fakeLockedVaultRuntime, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps
                , adPaths            = fakePaths, adWsHealth = pure (StreamHealth "up" 8081), adAbortReg = testAbortReg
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
    , adSecurityConfig = pure (Right defaultSecurityConfig)
    , adMkSessionExec = Nothing
          }
        app = apiApp deps
    req <- testDelete ["api", "agents", "delme"]
    status <- runAppStatus app req
    status `shouldBe` 204
    -- Subsequent GET returns 404.
    (_, body) <- runAppBody app (testRequest methodGet ["api", "agents", "delme"])
    case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> lookupK "error" o `shouldSatisfy` isJust
      _ -> expectationFailure "expected JSON object for GET after delete"

  it "DELETE /api/agents/:id is idempotent (204 for missing def)" $ do
    app <- mkApp
    req <- testDelete ["api", "agents", "never-existed"]
    status <- runAppStatus app req
    status `shouldBe` 204

  it "DELETE /api/agents/:id rejects a malformed id with 400" $ do
    app <- mkApp
    req <- testDelete ["api", "agents", "bad id!"]
    status <- runAppStatus app req
    status `shouldBe` 400
