{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE LambdaCase #-}
module Seal.Gateway.ApiProvidersSpec (specWith) where

import Control.Monad (forM_)
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Map.Strict qualified as Map
import Data.Either (isLeft, isRight)
import Data.Maybe (fromMaybe, isJust)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Vector qualified as V
import Network.HTTP.Client (defaultManagerSettings, newManager)
import Network.HTTP.Types (methodDelete, methodGet, status200)
import Network.Wai qualified as Wai
import Network.Wai.Handler.Warp (testWithApplication)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Seal.Agent.Def.Backend (noneBackend)
import Seal.Config.File (RuntimeConfig (..), ProviderConfig (..), defaultRuntimeConfig, loadRuntimeConfig, providerModels, saveRuntimeConfig)
import Seal.Config.Paths (SealPaths (..), vaultFilePath)
import Seal.Config.Security (defaultSecurityConfig)
import Seal.Gateway.API
import Seal.Gateway.Setup (SetupDeps (..), stubSetupDeps)
import Seal.Gateway.Stream (StreamHealth (..))
import Seal.Git.Repo (ensureConfigRepo, openConfigRepo)
import Seal.Harness.Registry (newHarnessRegistry)
import Seal.Providers.ContextWindow (modelContextWindow)
import Seal.Providers.Registry (KnownProvider (..), knownProviders, resolveProviderByName)
import Seal.Security.Adoption (ConsentChannel (..))
import Seal.Security.Vault (VaultHandle (..))
import Seal.TestHelpers.FakeVault (fakeLockedVaultRuntime, makeFakeVaultRuntime, makeLockedVault, makeLockedVaultRuntime, vaultRuntimeFromHandle)
import Seal.Session.Store (SessionRuntime (..))
import Seal.Providers.OllamaReadiness (OllamaReadiness (..))
import Seal.TestHelpers.ApiTestHarness (noOllamaReadiness)
import Seal.Tools.Exec.FileExplorer (mkFailClosedFileExplorer)
import qualified Seal.Skills.Backend as Skill (noneBackend)
import Seal.Command.Tab (noTabCloseNotifier)
import Seal.Tabs (newTabsHandle)
import Seal.Vault.Commands (VaultRuntime (..))
import Seal.Web.UiState (newUiStateHandle)
import Seal.Gateway.ApiFixtures

-- | Takes the state dir the aggregate created, so the suite keeps
-- exactly one shared temp dir (see @Seal.Gateway.ApiSpec@).
specWith :: FilePath -> Spec
specWith sharedStateDir = do
  let mkPaths = fakePaths { spState = sharedStateDir }
      mkApp = apiApp <$> mkDepsFor mkPaths

  it "GET /api/providers returns 200 with a JSON array" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "providers"])
    status `shouldBe` 200

  it "GET /api/providers returns all known providers with a configured flag" $ do
    -- adProviders yields the *configured* subset (here: ollama only). The
    -- handler emits every 'knownProviders', flagging each as @configured@
    -- by membership — so the frontend can show all supported providers and
    -- mark which still need a credential.
    let mkAppFiltered = do
          tabsH <- newTabsHandle
          reg   <- newHarnessRegistry
          adb   <- noneBackend
          skills <- Skill.noneBackend
          activeRef <- newIORef fakeMeta
          uiState <- newUiStateHandle mkPaths
          let sr = SessionRuntime { srPaths = mkPaths, srConfigPath = "", srActive = activeRef }
              deps = ApiDeps
                { adSessionRuntime  = sr
                , adTabsHandle      = tabsH
                , adHarnessRegistry = reg
                , adAdoptConsent    = Just CcWeb
                , adAgentDefs       = adb
                , adSkills          = skills
                , adProviders       = pure [OllamaProvider]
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
          pure (apiApp deps)
    app <- mkAppFiltered
    (_, body) <- runAppBody app (testRequest methodGet ["api", "providers"])
    let arr = case A.decode body :: Maybe [A.Value] of
          Just xs -> xs
          Nothing -> error ("could not decode providers body: " ++ show body)
    -- Every known provider is present (all six, in D2 order).
    length arr `shouldBe` length knownProviders
    -- Each entry has a name; build a name -> configured map.
    let entries = [ (n, c) | e <- arr, A.Object o <- [e]
                          , Just (A.String n) <- [lookupK "name" o]
                          , Just c <- [case lookupK "configured" o of
                                        Just (A.Bool b) -> Just b
                                        _ -> Nothing]
                          ]
        byName = Map.fromList entries
    -- Ollama is configured; the others are not.
    byName `shouldBe` Map.fromList
              [ ("anthropic", False)
              , ("ollama", True)
              , ("ollama-cloud", False)
              , ("openrouter", False)
              , ("openai", False)
              , ("openai-compatible", False)
              ]

  it "GET /api/providers/anthropic/models returns 200" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "providers", "anthropic", "models"])
    status `shouldBe` 200

  it "GET /api/providers/anthropic/models/claude-sonnet-4-20250514/context returns 200" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet
      ["api", "providers", "anthropic", "models", "claude-sonnet-4-20250514", "context"])
    status `shouldBe` 200

  -- Design item 21: the OpenAI static list is non-empty, and EVERY id in it is
  -- sized by ContextWindow.hs (modelContextWindow returns Int, not Maybe, so
  -- an unknown id scores 0 and the UI would render no percentage). Also pins
  -- that Ollama Cloud's list stays empty - its catalogue is the operator's own.
  it "item 21: the OpenAI static model list is non-empty and every id is sized" $ do
    app <- mkApp
    (status, body) <- runAppBody app
      (testRequest methodGet ["api", "providers", "openai", "models"])
    status `shouldBe` 200
    let entries = case A.decode body :: Maybe [A.Value] of
          Just xs -> xs
          Nothing -> error ("could not decode models body: " ++ show body)
        ids = [ i | A.Object o <- entries, Just (A.String i) <- [lookupK "name" o] ]
    ids `shouldSatisfy` (not . null)
    -- Every published id must resolve to a positive context window, or the UI
    -- shows a model it cannot size.
    forM_ ids $ \i ->
      modelContextWindow i `shouldSatisfy` (> 0)
    -- The contextWindow field the wire carries agrees with the lookup.
    forM_ entries $ \case
      A.Object o -> case (lookupK "name" o, lookupK "contextWindow" o) of
        (Just (A.String i), Just (A.Number w)) ->
          w `shouldBe` fromIntegral (modelContextWindow i)
        _ -> expectationFailure "expected name + contextWindow"
      _ -> expectationFailure "expected object"
    -- gpt-4o is deliberately absent: ContextWindow's clause is "gpt-4o-" with a
    -- trailing dash, so the bare id scores 0.
    ids `shouldSatisfy` notElem "gpt-4o"

  it "item 21: the Ollama Cloud static model list is empty" $ do
    app <- mkApp
    (status, body) <- runAppBody app
      (testRequest methodGet ["api", "providers", "ollama-cloud", "models"])
    status `shouldBe` 200
    (A.decode body :: Maybe [A.Value]) `shouldBe` Just []

  -- Items 26-27: /api/providers/all carries the two 1:1 booleans, and a custom
  -- instance is typed openai-compatible. Uses the real temp-config harness so
  -- the routes see a genuine install.
  it "items 26-27: /api/providers/all carries requiresBaseUrl/requiresName" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      (status, body) <- runAppBody (apiApp deps)
        (testRequest methodGet ["api", "providers", "all"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode providers/all: " ++ show body)
          row n = [ o | A.Object o <- arr, lookupK "name" o == Just (A.String n) ]
          boolAt n k = case row n of
            (o:_) -> case lookupK k o of
              Just (A.Bool b) -> Just b
              _ -> Nothing
            [] -> Nothing
      -- Only the generic type requires an operator-supplied endpoint and name.
      boolAt "openai-compatible" "requiresBaseUrl" `shouldBe` Just True
      boolAt "openai-compatible" "requiresName" `shouldBe` Just True
      boolAt "openai" "requiresBaseUrl" `shouldBe` Just False
      boolAt "openai" "requiresName" `shouldBe` Just False
      boolAt "ollama-cloud" "requiresBaseUrl" `shouldBe` Just False
      boolAt "ollama-cloud" "requiresName" `shouldBe` Just False
      -- Ollama's base URL is optional but STILL SHOWN, so the flag is False
      -- while the field renders (D7: required is not visible).
      boolAt "ollama" "requiresBaseUrl" `shouldBe` Just False

  -- Item 27b: the PUT path's typeId (resolveExistingTarget) is a SECOND
  -- literal from the create path's; a create-only test cannot see it.
  it "item 27b: a PUT on a custom instance echoes type openai-compatible" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPost ["api", "providers"]
        (A.encode (A.object
          [ "name" .= ("local-vllm" :: T.Text)
          , "type" .= ("openai-compatible" :: T.Text)
          , "api_key" .= ("sk-local" :: T.Text)
          , "base_url" .= ("http://localhost:8000/v1" :: T.Text)
          ]))
      (createStatus, _) <- runAppBody app req
      createStatus `shouldBe` 201
      putReq <- testPut ["api", "providers", "local-vllm"]
        (A.encode (A.object [ "default_model" .= ("my-model" :: T.Text) ]))
      (status, body) <- runAppBody app putReq
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) ->
          lookupK "type" o `shouldBe` Just (A.String "openai-compatible")
        _ -> expectationFailure "expected a JSON object"

  -- Item 33: a custom instance must NOT inherit Ollama readiness. The typeId
  -- guard at API.hs:3246 becomes a tautology if it still says "openai".
  it "item 33: a custom instance carries no readiness keys" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPost ["api", "providers"]
        (A.encode (A.object
          [ "name" .= ("local-vllm" :: T.Text)
          , "type" .= ("openai-compatible" :: T.Text)
          , "api_key" .= ("sk-local" :: T.Text)
          , "base_url" .= ("http://localhost:8000/v1" :: T.Text)
          ]))
      (createStatus, _) <- runAppBody app req
      createStatus `shouldBe` 201
      (_, body) <- runAppBody app (testRequest methodGet ["api", "providers", "all"])
      let arr = fromMaybe [] (A.decode body :: Maybe [A.Value])
          row = [ o | A.Object o <- arr, lookupK "name" o == Just (A.String "local-vllm") ]
      case row of
        (o:_) -> do
          lookupK "readiness" o `shouldBe` Nothing
          lookupK "readinessModels" o `shouldBe` Nothing
        [] -> expectationFailure "custom instance missing from providers/all"

  it "GET /api/providers/unknown/models returns 200 with []" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "providers", "unknown", "models"])
    status `shouldBe` 200

  it "GET /api/providers/all returns 200 with all known providers" $ do
    app <- mkApp
    (status, body) <- runAppBody app (testRequest methodGet ["api", "providers", "all"])
    status `shouldBe` 200
    let arr = case A.decode body :: Maybe [A.Value] of
          Just xs -> xs
          Nothing -> error ("could not decode providers/all body: " ++ show body)
    length arr `shouldBe` length knownProviders
    forM_ arr $ \case
      A.Object o -> do
        lookupK "name" o `shouldSatisfy` isJust
        lookupK "isDefault" o `shouldSatisfy` isJust
        lookupK "authStatus" o `shouldSatisfy` isJust
      _ -> expectationFailure "expected object"

  it "GET /api/providers/all returns authStatus for locked vault" $ do
    app <- mkApp
    (_, body) <- runAppBody app (testRequest methodGet ["api", "providers", "all"])
    let arr = case A.decode body :: Maybe [A.Value] of
          Just xs -> xs
          Nothing -> error ("could not decode providers/all body: " ++ show body)
    -- mkApp uses fakeLockedVaultRuntime, so Ollama with default local URL
    -- shows "keyless" and Anthropic shows "vault-locked".
    forM_ arr $ \case
      A.Object o -> case lookupK "name" o of
        Just (A.String n)
          | n == "ollama"    -> lookupK "authStatus" o `shouldBe` Just (A.String "keyless")
          | n == "anthropic" -> lookupK "authStatus" o `shouldBe` Just (A.String "none")
        _ -> pure ()
      _ -> pure ()

  -- ── Provider CRUD (POST / PUT / DELETE) ───────────────────────────────

  it "POST /api/providers with name=anthropic + api_key stores key in vault + seeds config" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      let mkDeps = mkProviderTestDeps tmp cfgRoot vault
      deps <- mkDeps
      let app = apiApp deps
      req <- testPost ["api", "providers"]
        (A.encode (A.object
          [ "name" .= ("anthropic" :: T.Text)
          , "api_key" .= ("sk-test-123" :: T.Text)
          ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 201
      -- Response has the provider detail (no api_key echoed)
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> do
          lookupK "name" o `shouldBe` Just (A.String "anthropic")
          lookupK "api_key" o `shouldBe` Nothing
          lookupK "authStatus" o `shouldBe` Just (A.String "api-key")
        _ -> expectationFailure "expected JSON object"
      -- Config has default_provider seeded
      eCfg <- loadRuntimeConfig (cfgRoot </> "config.toml")
      case eCfg of
        Right cfg -> rcDefaultProvider cfg `shouldBe` Just "anthropic"
        Left e    -> expectationFailure ("config load failed: " <> T.unpack e)

  it "POST /api/providers with unknown name returns 400" $ do
    vault <- makeFakeVaultRuntime []
    deps <- mkProviderTestDeps "/tmp/seal-prov-err" "/tmp/seal-prov-err" vault
    let app = apiApp deps
    req <- testPost ["api", "providers"]
      (A.encode (A.object [ "name" .= ("unknown" :: T.Text), "api_key" .= ("k" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 400

  it "POST /api/providers with ollama + base_url (no api_key) configures keyless" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPost ["api", "providers"]
        (A.encode (A.object
          [ "name" .= ("ollama" :: T.Text)
          , "base_url" .= ("http://localhost:11434" :: T.Text)
          ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 201
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "authStatus" o `shouldBe` Just (A.String "keyless")
        _ -> expectationFailure "expected JSON object"

  it "PUT /api/providers/:name with default_model updates config" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPut ["api", "providers", "anthropic"]
        (A.encode (A.object [ "default_model" .= ("claude-sonnet-4" :: T.Text) ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "defaultModel" o `shouldBe` Just (A.String "claude-sonnet-4")
        _ -> expectationFailure "expected JSON object"

  it "PUT /api/providers/:name sets a built-in's address, and an empty one clears it; a custom one keeps its address" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
          cfgPath = cfgRoot </> "config.toml"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      saveRuntimeConfig cfgPath defaultRuntimeConfig { rcProviders = Map.fromList
        [("team-llm", ProviderConfig { pcDefaultModel = Just "m", pcBaseUrl = Just "http://localhost:8000/v1", pcModels = Nothing, pcProviderType = Nothing })] }
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
          put name u = do
            req <- testPut ["api", "providers", name] (A.encode (A.object [ "base_url" .= (u :: T.Text) ]))
            runAppStatus app req
          baseOf name = fmap (fmap (\c -> pcBaseUrl =<< Map.lookup name (rcProviders c))) (loadRuntimeConfig cfgPath)
      put "anthropic" "https://proxy.example.com" `shouldReturn` 200
      baseOf "anthropic" `shouldReturn` Right (Just "https://proxy.example.com")
      put "anthropic" "" `shouldReturn` 200
      baseOf "anthropic" `shouldReturn` Right Nothing
      put "team-llm" "" `shouldReturn` 200
      baseOf "team-llm" `shouldReturn` Right (Just "http://localhost:8000/v1")

  it "POST + PUT /api/providers store the frequent-model list in config.toml" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPost ["api", "providers"]
        (A.encode (A.object
          [ "name" .= ("anthropic" :: T.Text)
          , "api_key" .= ("sk-test-123" :: T.Text)
          , "models" .= (["claude-opus-4-8", " claude-sonnet-4 ", ""] :: [T.Text])
          ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 201
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) ->
          lookupK "models" o `shouldBe`
            Just (A.Array (V.fromList [A.String "claude-opus-4-8", A.String "claude-sonnet-4"]))
        _ -> expectationFailure "expected JSON object"
      eCfg <- loadRuntimeConfig (cfgRoot </> "config.toml")
      case eCfg of
        Right cfg -> providerModels cfg "anthropic" `shouldBe` ["claude-opus-4-8", "claude-sonnet-4"]
        Left e    -> expectationFailure ("config load failed: " <> T.unpack e)
      -- PUT replaces the list (and [] clears it).
      req2 <- testPut ["api", "providers", "anthropic"]
        (A.encode (A.object [ "models" .= (["gpt-4o"] :: [T.Text]) ]))
      (status2, body2) <- runAppBody app req2
      status2 `shouldBe` 200
      case A.decode body2 :: Maybe A.Value of
        Just (A.Object o) ->
          lookupK "models" o `shouldBe` Just (A.Array (V.fromList [A.String "gpt-4o"]))
        _ -> expectationFailure "expected JSON object"

  it "PUT /api/providers/:name with api_key rotates the vault key" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime [("ANTHROPIC_API_KEY", "old-key")]
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPut ["api", "providers", "anthropic"]
        (A.encode (A.object [ "api_key" .= ("new-key" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200

  it "DELETE /api/providers/:name removes vault key + clears default" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      -- Seed config with default_provider = anthropic
      let cfgPath = cfgRoot </> "config.toml"
      saveRuntimeConfig cfgPath (defaultRuntimeConfig { rcDefaultProvider = Just "anthropic" })
      vault <- makeFakeVaultRuntime [("ANTHROPIC_API_KEY", "sk-test")]
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      status <- runAppStatus app (testRequest methodDelete ["api", "providers", "anthropic"])
      status `shouldBe` 204
      -- Config default should be cleared
      eCfg <- loadRuntimeConfig cfgPath
      case eCfg of
        Right cfg -> rcDefaultProvider cfg `shouldBe` Nothing
        Left e    -> expectationFailure ("config load failed: " <> T.unpack e)

  it "DELETE /api/providers/ollama resets its saved address and models; another built-in keeps its section" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
          cfgPath = cfgRoot </> "config.toml"
          section = ProviderConfig { pcDefaultModel = Just "qwen3", pcBaseUrl = Just "http://gpu-box:11434", pcModels = Just ["qwen3"], pcProviderType = Nothing }
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      saveRuntimeConfig cfgPath defaultRuntimeConfig
        { rcDefaultProvider = Just "ollama"
        , rcProviders = Map.fromList [("ollama", section), ("openai", section { pcBaseUrl = Nothing })] }
      vault <- makeFakeVaultRuntime [("OPENAI_API_KEY", "sk-openai")]
      deps <- mkProviderTestDeps tmp cfgRoot vault
      runAppStatus (apiApp deps) (testRequest methodDelete ["api", "providers", "ollama"]) `shouldReturn` 204
      runAppStatus (apiApp deps) (testRequest methodDelete ["api", "providers", "openai"]) `shouldReturn` 204
      eCfg <- loadRuntimeConfig cfgPath
      case eCfg of
        Right cfg -> do
          Map.member "ollama" (rcProviders cfg) `shouldBe` False
          Map.member "openai" (rcProviders cfg) `shouldBe` True
          rcDefaultProvider cfg `shouldBe` Nothing
        Left e -> expectationFailure ("config load failed: " <> T.unpack e)

  it "DELETE /api/providers/:name leaves another provider's sign-in in place" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime [("ANTHROPIC_OAUTH_TOKENS", "tokens"), ("OPENAI_API_KEY", "sk-openai")]
      deps <- mkProviderTestDeps tmp cfgRoot vault
      runAppStatus (apiApp deps) (testRequest methodDelete ["api", "providers", "openai"])
        `shouldReturn` 204
      mh <- readIORef (vrHandleRef vault)
      case mh of
        Nothing -> expectationFailure "vault handle missing"
        Just vh -> do
          fmap isRight (vhGet vh "ANTHROPIC_OAUTH_TOKENS") `shouldReturn` True
          fmap isRight (vhGet vh "OPENAI_API_KEY") `shouldReturn` False

  it "DELETE /api/providers/:name reports a key that can't be removed and changes nothing" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
          cfgPath = cfgRoot </> "config.toml"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      saveRuntimeConfig cfgPath (defaultRuntimeConfig { rcDefaultProvider = Just "anthropic" })
      vault <- vaultRuntimeFromHandle . Just =<< makeLockedVault
      deps <- mkProviderTestDeps tmp cfgRoot vault
      runAppStatus (apiApp deps) (testRequest methodDelete ["api", "providers", "anthropic"])
        `shouldReturn` 500
      fmap (fmap rcDefaultProvider) (loadRuntimeConfig cfgPath) `shouldReturn` Right (Just "anthropic")

  it "a locked vault is reported with the vault_locked code, keeping the old message" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      saveRuntimeConfig (cfgRoot </> "config.toml") defaultRuntimeConfig
      vault <- vaultRuntimeFromHandle . Just =<< makeLockedVault
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      updateReq <- testPut ["api", "providers", "openai"]
        (A.encode (A.object [ "api_key" .= ("sk-rotated" :: T.Text) ]))
      (st1, b1) <- runAppBody app updateReq
      st1 `shouldBe` 500
      bodyCode b1 `shouldBe` Just "vault_locked"
      bodyError b1 `shouldBe` Just "VaultLocked"
      (st2, b2) <- runAppBody app (testRequest methodGet ["api", "secrets"])
      st2 `shouldBe` 500
      bodyCode b2 `shouldBe` Just "vault_locked"
      (st3, b3) <- runAppBody app (testRequest methodDelete ["api", "providers", "anthropic"])
      st3 `shouldBe` 500
      bodyCode b3 `shouldBe` Just "vault_locked"
      chanReq <- testPost ["api", "channels"]
        (A.encode (A.object
          [ "id" .= ("tg" :: T.Text), "kind" .= ("telegram" :: T.Text)
          , "token" .= ("new-token" :: T.Text) ]))
      (st4, b4) <- runAppBody app chanReq
      st4 `shouldBe` 500
      bodyCode b4 `shouldBe` Just "vault_locked"

  it "a key saved while no vault is open says whether the vault is locked or missing" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      saveRuntimeConfig (cfgRoot </> "config.toml") defaultRuntimeConfig
      vault <- vaultRuntimeFromHandle Nothing
      deps0 <- mkProviderTestDeps tmp cfgRoot vault
      let paths = fakePaths { spConfig = cfgRoot }
          app = apiApp deps0 { adPaths = paths }
          save = testPost ["api", "providers"]
            (A.encode (A.object [ "name" .= ("openai" :: T.Text), "api_key" .= ("sk-new" :: T.Text) ]))
      (st1, b1) <- runAppBody app =<< save
      st1 `shouldBe` 500
      bodyCode b1 `shouldBe` Just "vault_not_open"
      bodyField "state" b1 `shouldBe` Just "missing"
      createDirectoryIfMissing True (cfgRoot </> "vault")
      BS.writeFile (vaultFilePath paths) "sealed"
      (_, b2) <- runAppBody app =<< save
      bodyCode b2 `shouldBe` Just "vault_not_open"
      bodyField "state" b2 `shouldBe` Just "locked"

  it "an unreadable settings file is reported with the settings_unreadable code" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      BS.writeFile (cfgRoot </> "config.toml") "default_provider = [unclosed"
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      (st, body) <- runAppBody (apiApp deps) (testRequest methodGet ["api", "providers"])
      st `shouldBe` 503
      bodyCode body `shouldBe` Just "settings_unreadable"
      fmap ("settings file" `T.isInfixOf`) (bodyError body) `shouldBe` Just True

  it "provider changes are refused while the settings file can't be read" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
          cfgPath = cfgRoot </> "config.toml"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      BS.writeFile cfgPath "default_provider = [unclosed"
      original <- BS.readFile cfgPath
      vault <- makeFakeVaultRuntime [("OPENAI_API_KEY", "sk-old")]
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      createReq <- testPost ["api", "providers"]
        (A.encode (A.object [ "name" .= ("anthropic" :: T.Text), "api_key" .= ("sk-new" :: T.Text) ]))
      runAppStatus app createReq `shouldReturn` 503
      updateReq <- testPut ["api", "providers", "openai"]
        (A.encode (A.object [ "api_key" .= ("sk-rotated" :: T.Text) ]))
      runAppStatus app updateReq `shouldReturn` 503
      runAppStatus app (testRequest methodDelete ["api", "providers", "openai"]) `shouldReturn` 503
      mh <- readIORef (vrHandleRef vault)
      case mh of
        Nothing -> expectationFailure "vault handle missing"
        Just vh -> do
          fmap isRight (vhGet vh "ANTHROPIC_API_KEY") `shouldReturn` False
          vhGet vh "OPENAI_API_KEY" `shouldReturn` Right "sk-old"
      BS.readFile cfgPath `shouldReturn` original

  it "channel changes are refused while the settings file can't be read" $
    withSystemTempDirectory "seal-chan" $ \tmp -> do
      let cfgRoot = tmp </> "config"
          cfgPath = cfgRoot </> "config.toml"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      BS.writeFile cfgPath "default_provider = [unclosed"
      original <- BS.readFile cfgPath
      vault <- makeFakeVaultRuntime [("TELEGRAM_BOT_TOKEN_tg", "old-token")]
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      createReq <- testPost ["api", "channels"]
        (A.encode (A.object
          [ "id" .= ("tg" :: T.Text), "kind" .= ("telegram" :: T.Text)
          , "token" .= ("new-token" :: T.Text) ]))
      runAppStatus app createReq `shouldReturn` 503
      runAppStatus app (testRequest methodDelete ["api", "channels", "tg"]) `shouldReturn` 503
      mh <- readIORef (vrHandleRef vault)
      case mh of
        Nothing -> expectationFailure "vault handle missing"
        Just vh -> vhGet vh "TELEGRAM_BOT_TOKEN_tg" `shouldReturn` Right "old-token"
      BS.readFile cfgPath `shouldReturn` original

  it "provider and channel lists report unreadable settings instead of an empty list" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      BS.writeFile (cfgRoot </> "config.toml") "default_provider = [unclosed"
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      runAppStatus app (testRequest methodGet ["api", "providers"]) `shouldReturn` 503
      runAppStatus app (testRequest methodGet ["api", "providers", "all"]) `shouldReturn` 503
      runAppStatus app (testRequest methodGet ["api", "channels"]) `shouldReturn` 503

  it "DELETE /api/providers/:name with unknown provider returns 400" $ do
    vault <- makeFakeVaultRuntime []
    deps <- mkProviderTestDeps "/tmp/seal-prov-err" "/tmp/seal-prov-err" vault
    let app = apiApp deps
    status <- runAppStatus app (testRequest methodDelete ["api", "providers", "unknown"])
    status `shouldBe` 400

  it "POST /api/providers creates a named OpenAI-compatible instance" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPost ["api", "providers"]
        (A.encode (A.object
          [ "name" .= ("local-vllm" :: T.Text)
          , "type" .= ("openai-compatible" :: T.Text)
          , "api_key" .= ("sk-local" :: T.Text)
          , "base_url" .= ("http://localhost:8000/v1" :: T.Text)
          ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 201
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> do
          lookupK "name" o `shouldBe` Just (A.String "local-vllm")
          lookupK "type" o `shouldBe` Just (A.String "openai-compatible")
          lookupK "authStatus" o `shouldBe` Just (A.String "api-key")
        _ -> expectationFailure "expected JSON object"
      eCfg <- loadRuntimeConfig (cfgRoot </> "config.toml")
      case eCfg of
        Right cfg -> do
          rcDefaultProvider cfg `shouldBe` Just "local-vllm"
          Map.member "local-vllm" (rcProviders cfg) `shouldBe` True
        Left e -> expectationFailure ("config load failed: " <> T.unpack e)
      -- It is listed as a configured provider by name (the shape the
      -- session composers consume).
      (_, listedBody) <- runAppBody app (testRequest methodGet ["api", "providers"])
      let listedNames = case A.decode listedBody :: Maybe [A.Value] of
            Just xs -> [ n | A.Object o <- xs, Just (A.String n) <- [lookupK "name" o] ]
            Nothing -> []
      listedNames `shouldContain` ["local-vllm"]
      -- ...and by the CRUD list's detail endpoint.
      (_, allBody) <- runAppBody app (testRequest methodGet ["api", "providers", "all"])
      let names = case A.decode allBody :: Maybe [A.Value] of
            Just xs -> [ n | A.Object o <- xs, Just (A.String n) <- [lookupK "name" o] ]
            Nothing -> []
      names `shouldContain` ["local-vllm"]

  it "POST /api/providers rejects a duplicate custom name" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      saveRuntimeConfig (cfgRoot </> "config.toml")
        defaultRuntimeConfig { rcProviders = Map.fromList
          [("local-vllm", ProviderConfig { pcDefaultModel = Nothing
                                         , pcBaseUrl = Just "http://localhost:8000/v1"
                                         , pcModels = Nothing
                                         , pcProviderType = Nothing })] }
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPost ["api", "providers"]
        (A.encode (A.object
          [ "name" .= ("local-vllm" :: T.Text)
          , "type" .= ("openai-compatible" :: T.Text)
          , "api_key" .= ("sk-local" :: T.Text)
          , "base_url" .= ("http://localhost:9000/v1" :: T.Text)
          ]))
      status <- runAppStatus app req
      status `shouldBe` 409

  it "POST /api/providers rejects an invalid custom name" $ do
    vault <- makeFakeVaultRuntime []
    deps <- mkProviderTestDeps "/tmp/seal-prov-err" "/tmp/seal-prov-err" vault
    let app = apiApp deps
    req <- testPost ["api", "providers"]
      (A.encode (A.object
        [ "name" .= ("Bad Name" :: T.Text)
        , "type" .= ("openai-compatible" :: T.Text)
        , "api_key" .= ("k" :: T.Text)
        , "base_url" .= ("http://localhost:8000/v1" :: T.Text)
        ]))
    status <- runAppStatus app req
    status `shouldBe` 400

  it "DELETE /api/providers/:name removes a custom instance's section" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      let cfgPath = cfgRoot </> "config.toml"
      saveRuntimeConfig cfgPath defaultRuntimeConfig
        { rcDefaultProvider = Just "local-vllm"
        , rcProviders = Map.fromList
            [("local-vllm", ProviderConfig { pcDefaultModel = Nothing
                                           , pcBaseUrl = Just "http://localhost:8000/v1"
                                           , pcModels = Nothing
                                           , pcProviderType = Nothing }) ]
        }
      vault <- makeFakeVaultRuntime [("PROVIDER_APIKEY_LOCAL_VLLM", "sk-local")]
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      status <- runAppStatus app (testRequest methodDelete ["api", "providers", "local-vllm"])
      status `shouldBe` 204
      eCfg <- loadRuntimeConfig cfgPath
      case eCfg of
        Right cfg -> do
          Map.member "local-vllm" (rcProviders cfg) `shouldBe` False
          rcDefaultProvider cfg `shouldBe` Nothing
        Left e -> expectationFailure ("config load failed: " <> T.unpack e)

  -- ── Default provider endpoints (GET/PUT /api/providers/default) ──────

  it "GET /api/providers/default returns null when no default is set" $ do
    vault <- makeFakeVaultRuntime []
    deps <- mkProviderTestDeps "/tmp/seal-prov-def" "/tmp/seal-prov-def" vault
    let app = apiApp deps
    (status, body) <- runAppBody app (testRequest methodGet ["api", "providers", "default"])
    status `shouldBe` 200
    case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> lookupK "provider" o `shouldBe` Just A.Null
      _ -> expectationFailure "expected JSON object"

  it "PUT /api/providers/default sets the default + persists to config" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPut ["api", "providers", "default"]
        (A.encode (A.object [ "provider" .= ("anthropic" :: T.Text) ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "provider" o `shouldBe` Just (A.String "anthropic")
        _ -> expectationFailure "expected JSON object"
      eCfg <- loadRuntimeConfig (cfgRoot </> "config.toml")
      case eCfg of
        Right cfg -> rcDefaultProvider cfg `shouldBe` Just "anthropic"
        Left e    -> expectationFailure ("config load failed: " <> T.unpack e)

  it "PUT /api/providers/default with null clears the default" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      let cfgPath = cfgRoot </> "config.toml"
      saveRuntimeConfig cfgPath (defaultRuntimeConfig { rcDefaultProvider = Just "anthropic" })
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPut ["api", "providers", "default"]
        (A.encode (A.object [ "provider" .= A.Null ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "provider" o `shouldBe` Just A.Null
        _ -> expectationFailure "expected JSON object"
      eCfg <- loadRuntimeConfig cfgPath
      case eCfg of
        Right cfg -> rcDefaultProvider cfg `shouldBe` Nothing
        Left e    -> expectationFailure ("config load failed: " <> T.unpack e)

  it "PUT /api/providers/default with unknown provider returns 400" $ do
    vault <- makeFakeVaultRuntime []
    deps <- mkProviderTestDeps "/tmp/seal-prov-err" "/tmp/seal-prov-err" vault
    let app = apiApp deps
    req <- testPut ["api", "providers", "default"]
      (A.encode (A.object [ "provider" .= ("unknown" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 400

  -- --------------------------------------------------------------------------
  -- WU4: an Ollama INSTANCE through the gateway (design tests 14-19c, 6f, 4d)
  -- --------------------------------------------------------------------------

  it "14: POST /api/providers type=ollama creates the instance with provider_type and no seeded default_model" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPost ["api", "providers"]
        (A.encode (A.object
          [ "name" .= ("arrakis-ollama" :: T.Text)
          , "type" .= ("ollama" :: T.Text)
          , "base_url" .= ("http://arrakis.local:11434" :: T.Text)
          , "default_model" .= ("qwen4" :: T.Text)
          ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 201
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "type" o `shouldBe` Just (A.String "ollama")
        _ -> expectationFailure "expected a JSON object"
      eCfg <- loadRuntimeConfig (cfgRoot </> "config.toml")
      case eCfg of
        Left e -> expectationFailure ("config load failed: " <> T.unpack e)
        Right cfg -> case Map.lookup "arrakis-ollama" (rcProviders cfg) of
          Nothing -> expectationFailure "arrakis-ollama section missing"
          Just p -> do
            pcProviderType p `shouldBe` Just "ollama"
            pcDefaultModel p `shouldBe` Just "qwen4"
            pcBaseUrl p `shouldBe` Just "http://arrakis.local:11434"

  it "14b: POST type=ollama with NO default_model does not seed one (no llama3.2 fallback written)" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPost ["api", "providers"]
        (A.encode (A.object
          [ "name" .= ("arrakis-ollama" :: T.Text)
          , "type" .= ("ollama" :: T.Text)
          , "base_url" .= ("http://arrakis.local:11434" :: T.Text)
          ]))
      (status, _) <- runAppBody app req
      status `shouldBe` 201
      eCfg <- loadRuntimeConfig (cfgRoot </> "config.toml")
      case eCfg of
        Left e -> expectationFailure ("config load failed: " <> T.unpack e)
        Right cfg -> (pcDefaultModel =<< Map.lookup "arrakis-ollama" (rcProviders cfg))
                       `shouldBe` Nothing

  it "14c: the create reply carries the CREATED name's readiness, not the built-in ollama's" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps0 <- mkProviderTestDeps tmp cfgRoot vault
      -- the seam answers per NAME: "arrakis-ollama" is Ready 2, anything else
      -- (incl. the literal "ollama") is Pending. A reply built from the
      -- built-in's value would read "pending".
      let deps = deps0 { adOllamaReadiness = \n ->
                    pure (if n == "arrakis-ollama" then RdReady 2 else RdPending) }
      req <- testPost ["api", "providers"]
        (A.encode (A.object
          [ "name" .= ("arrakis-ollama" :: T.Text)
          , "type" .= ("ollama" :: T.Text)
          , "base_url" .= ("http://arrakis.local:11434" :: T.Text)
          , "default_model" .= ("qwen4" :: T.Text)
          ]))
      (status, body) <- runAppBody (apiApp deps) req
      status `shouldBe` 201
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> do
          lookupK "readiness" o `shouldBe` Just (A.String "ready")
          lookupK "readinessModels" o `shouldBe` Just (A.Number 2)
        _ -> expectationFailure "expected a JSON object"

  it "14d: the update reply carries the UPDATED name's readiness, not the built-in ollama's" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
          cfgPath = cfgRoot </> "config.toml"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      saveRuntimeConfig cfgPath defaultRuntimeConfig
        { rcProviders = Map.fromList
            [ ("arrakis-ollama", ProviderConfig { pcDefaultModel = Just "qwen4"
                                                 , pcBaseUrl = Just "http://arrakis.local:11434"
                                                 , pcModels = Nothing
                                                 , pcProviderType = Just "ollama" }) ] }
      vault <- makeFakeVaultRuntime []
      deps0 <- mkProviderTestDeps tmp cfgRoot vault
      let deps = deps0 { adOllamaReadiness = \n ->
                    pure (if n == "arrakis-ollama" then RdReady 3 else RdPending) }
      req <- testPut ["api", "providers", "arrakis-ollama"]
        (A.encode (A.object [ "default_model" .= ("qwen5" :: T.Text) ]))
      (status, body) <- runAppBody (apiApp deps) req
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "readiness" o `shouldBe` Just (A.String "ready")
        _ -> expectationFailure "expected a JSON object"

  it "15: POST type=ollama with no api_key and the vault CLOSED is 201; nothing is stored" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeLockedVaultRuntime
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPost ["api", "providers"]
        (A.encode (A.object
          [ "name" .= ("arrakis-ollama" :: T.Text)
          , "type" .= ("ollama" :: T.Text)
          , "base_url" .= ("http://arrakis.local:11434" :: T.Text)
          , "default_model" .= ("qwen4" :: T.Text)
          ]))
      (status, _) <- runAppBody app req
      status `shouldBe` 201
      -- 15's second clause, with an UNLOCKED vault that can be enumerated: a
      -- keyless create stores NOTHING — not even an empty string.
      vault2 <- makeFakeVaultRuntime []
      deps2 <- mkProviderTestDeps tmp cfgRoot vault2
      req2 <- testPost ["api", "providers"]
        (A.encode (A.object
          [ "name" .= ("second-ollama" :: T.Text)
          , "type" .= ("ollama" :: T.Text)
          , "base_url" .= ("http://arrakis.local:11435" :: T.Text)
          , "default_model" .= ("qwen4" :: T.Text)
          ]))
      (status2, _) <- runAppBody (apiApp deps2) req2
      status2 `shouldBe` 201
      mh <- readIORef (vrHandleRef vault2)
      case mh of
        Nothing -> expectationFailure "vault handle missing"
        Just vh -> do
          keys <- vhList vh
          keys `shouldBe` Right []

  it "14b: POST type=ollama with NO default_model does not seed one (no llama3.2 fallback written)" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPost ["api", "providers"]
        (A.encode (A.object
          [ "name" .= ("arrakis-ollama" :: T.Text)
          , "type" .= ("ollama" :: T.Text)
          , "base_url" .= ("http://arrakis.local:11434" :: T.Text)
          ]))
      (status, _) <- runAppBody app req
      status `shouldBe` 201
      eCfg <- loadRuntimeConfig (cfgRoot </> "config.toml")
      case eCfg of
        Left e -> expectationFailure ("config load failed: " <> T.unpack e)
        Right cfg -> (pcDefaultModel =<< Map.lookup "arrakis-ollama" (rcProviders cfg))
                       `shouldBe` Nothing

  it "14c: the create reply carries the CREATED name's readiness, not the built-in ollama's" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps0 <- mkProviderTestDeps tmp cfgRoot vault
      -- the seam answers per NAME: "arrakis-ollama" is Ready 2, anything else
      -- (incl. the literal "ollama") is Pending. A reply built from the
      -- built-in's value would read "pending".
      let deps = deps0 { adOllamaReadiness = \n ->
                    pure (if n == "arrakis-ollama" then RdReady 2 else RdPending) }
      req <- testPost ["api", "providers"]
        (A.encode (A.object
          [ "name" .= ("arrakis-ollama" :: T.Text)
          , "type" .= ("ollama" :: T.Text)
          , "base_url" .= ("http://arrakis.local:11434" :: T.Text)
          , "default_model" .= ("qwen4" :: T.Text)
          ]))
      (status, body) <- runAppBody (apiApp deps) req
      status `shouldBe` 201
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> do
          lookupK "readiness" o `shouldBe` Just (A.String "ready")
          lookupK "readinessModels" o `shouldBe` Just (A.Number 2)
        _ -> expectationFailure "expected a JSON object"

  it "14d: the update reply carries the UPDATED name's readiness, not the built-in ollama's" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
          cfgPath = cfgRoot </> "config.toml"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      saveRuntimeConfig cfgPath defaultRuntimeConfig
        { rcProviders = Map.fromList
            [ ("arrakis-ollama", ProviderConfig { pcDefaultModel = Just "qwen4"
                                                 , pcBaseUrl = Just "http://arrakis.local:11434"
                                                 , pcModels = Nothing
                                                 , pcProviderType = Just "ollama" }) ] }
      vault <- makeFakeVaultRuntime []
      deps0 <- mkProviderTestDeps tmp cfgRoot vault
      let deps = deps0 { adOllamaReadiness = \n ->
                    pure (if n == "arrakis-ollama" then RdReady 3 else RdPending) }
      req <- testPut ["api", "providers", "arrakis-ollama"]
        (A.encode (A.object [ "default_model" .= ("qwen5" :: T.Text) ]))
      (status, body) <- runAppBody (apiApp deps) req
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "readiness" o `shouldBe` Just (A.String "ready")
        _ -> expectationFailure "expected a JSON object"

  it "15b: POST type=ollama with an api_key stores it at PROVIDER_APIKEY_<NAME>, never OLLAMA_API_KEY" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPost ["api", "providers"]
        (A.encode (A.object
          [ "name" .= ("arrakis-ollama" :: T.Text)
          , "type" .= ("ollama" :: T.Text)
          , "base_url" .= ("http://arrakis.local:11434" :: T.Text)
          , "api_key" .= ("sk-inst" :: T.Text)
          ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 201
      -- the reply echoes no key
      body `shouldNotSatisfy` (BS.isInfixOf "sk-inst" . BL.toStrict)
      mh <- readIORef (vrHandleRef vault)
      case mh of
        Nothing -> expectationFailure "vault handle missing"
        Just vh -> do
          vhGet vh "PROVIDER_APIKEY_ARRAKIS_OLLAMA" `shouldReturn` Right "sk-inst"
          vhGet vh "OLLAMA_API_KEY" >>= (`shouldSatisfy` isLeft)

  it "16: GET /api/providers/all emits the instance with type ollama, baseUrl verbatim, and readiness" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps0 <- mkProviderTestDeps tmp cfgRoot vault
      -- the trailing slash is the point: a normalising implementation
      -- (stripTrailingSlash / T.strip) would drop it
      let typed = "http://arrakis.local:11434/"
      -- the readiness seam answers per NAME (WU3's signature); only the
      -- instance's own name is Ready 2
      let deps = deps0 { adOllamaReadiness = \n ->
                    pure (if n == "arrakis-ollama" then RdReady 2 else RdPending) }
          app = apiApp deps
      req <- testPost ["api", "providers"]
        (A.encode (A.object
          [ "name" .= ("arrakis-ollama" :: T.Text)
          , "type" .= ("ollama" :: T.Text)
          , "base_url" .= (typed :: T.Text)
          , "default_model" .= ("qwen4" :: T.Text)
          ]))
      (createStatus, _) <- runAppBody app req
      createStatus `shouldBe` 201
      (_, body) <- runAppBody app (testRequest methodGet ["api", "providers", "all"])
      let arr = fromMaybe [] (A.decode body :: Maybe [A.Value])
          row = [ o | A.Object o <- arr, lookupK "name" o == Just (A.String "arrakis-ollama") ]
      case row of
        (o:_) -> do
          lookupK "type" o `shouldBe` Just (A.String "ollama")
          lookupK "baseUrl" o `shouldBe` Just (A.String typed)
          -- its OWN readiness, gated on the KIND (an instance is not named
          -- "ollama", so a name-gated readinessFields would emit neither key)
          lookupK "readiness" o `shouldBe` Just (A.String "ready")
          lookupK "readinessModels" o `shouldBe` Just (A.Number 2)
        [] -> expectationFailure "arrakis-ollama missing from providers/all"

  it "17: PUT on the instance does not change the kind and the reply echoes type ollama" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPost ["api", "providers"]
        (A.encode (A.object
          [ "name" .= ("arrakis-ollama" :: T.Text)
          , "type" .= ("ollama" :: T.Text)
          , "base_url" .= ("http://arrakis.local:11434" :: T.Text)
          , "default_model" .= ("qwen4" :: T.Text)
          ]))
      (createStatus, _) <- runAppBody app req
      createStatus `shouldBe` 201
      putReq <- testPut ["api", "providers", "arrakis-ollama"]
        (A.encode (A.object
          [ "default_model" .= ("qwen5" :: T.Text)
          , "provider_type" .= ("openai-compatible" :: T.Text)
          ]))
      (status, body) <- runAppBody app putReq
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "type" o `shouldBe` Just (A.String "ollama")
        _ -> expectationFailure "expected a JSON object"
      eCfg <- loadRuntimeConfig (cfgRoot </> "config.toml")
      case eCfg of
        Right cfg -> (pcProviderType =<< Map.lookup "arrakis-ollama" (rcProviders cfg))
                       `shouldBe` Just "ollama"
        Left e -> expectationFailure ("config load failed: " <> T.unpack e)

  it "18: DELETE on the instance removes its section; DELETE on ollama still resets" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
          cfgPath = cfgRoot </> "config.toml"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      saveRuntimeConfig cfgPath defaultRuntimeConfig
        { rcProviders = Map.fromList
            [ ("arrakis-ollama", ProviderConfig { pcDefaultModel = Just "qwen4"
                                                 , pcBaseUrl = Just "http://arrakis.local:11434"
                                                 , pcModels = Nothing
                                                 , pcProviderType = Just "ollama" })
            , ("ollama", ProviderConfig { pcDefaultModel = Nothing
                                        , pcBaseUrl = Just "http://gpu-box:11434"
                                        , pcModels = Nothing
                                        , pcProviderType = Nothing }) ] }
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      s1 <- runAppStatus app (testRequest methodDelete ["api", "providers", "arrakis-ollama"])
      s1 `shouldBe` 204
      e1 <- loadRuntimeConfig cfgPath
      case e1 of
        Right cfg -> Map.member "arrakis-ollama" (rcProviders cfg) `shouldBe` False
        Left e -> expectationFailure ("config load failed: " <> T.unpack e)
      s2 <- runAppStatus app (testRequest methodDelete ["api", "providers", "ollama"])
      s2 `shouldBe` 204
      e2 <- loadRuntimeConfig cfgPath
      case e2 of
        -- the built-in is reset by removing its section: the address it had
        -- is gone, and the built-in falls back to its default
        Right cfg -> Map.lookup "ollama" (rcProviders cfg) `shouldBe` Nothing
        Left e -> expectationFailure ("config load failed: " <> T.unpack e)

  it "19: GET /api/providers includes the configured Ollama instance with type ollama" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
          cfgPath = cfgRoot </> "config.toml"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      saveRuntimeConfig cfgPath defaultRuntimeConfig
        { rcProviders = Map.fromList
            [ ("arrakis-ollama", ProviderConfig { pcDefaultModel = Just "qwen4"
                                                 , pcBaseUrl = Just "http://arrakis.local:11434"
                                                 , pcModels = Nothing
                                                 , pcProviderType = Just "ollama" }) ] }
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      (_, body) <- runAppBody app (testRequest methodGet ["api", "providers"])
      let arr = fromMaybe [] (A.decode body :: Maybe [A.Value])
          row = [ o | A.Object o <- arr, lookupK "name" o == Just (A.String "arrakis-ollama") ]
      case row of
        (o:_) -> lookupK "type" o `shouldBe` Just (A.String "ollama")
        [] -> expectationFailure "arrakis-ollama missing from /api/providers"

  it "19b: PUT /api/providers/default makes the instance the default" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
          cfgPath = cfgRoot </> "config.toml"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      saveRuntimeConfig cfgPath defaultRuntimeConfig
        { rcProviders = Map.fromList
            [ ("arrakis-ollama", ProviderConfig { pcDefaultModel = Just "qwen4"
                                                 , pcBaseUrl = Just "http://arrakis.local:11434"
                                                 , pcModels = Nothing
                                                 , pcProviderType = Just "ollama" }) ] }
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPut ["api", "providers", "default"]
        (A.encode (A.object [ "provider" .= ("arrakis-ollama" :: T.Text) ]))
      (status, _) <- runAppBody app req
      status `shouldBe` 200
      eCfg <- loadRuntimeConfig cfgPath
      case eCfg of
        Right cfg -> rcDefaultProvider cfg `shouldBe` Just "arrakis-ollama"
        Left e -> expectationFailure ("config load failed: " <> T.unpack e)

  it "19c: PUT on the instance stores an edited base_url and default_model" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
          cfgPath = cfgRoot </> "config.toml"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      saveRuntimeConfig cfgPath defaultRuntimeConfig
        { rcProviders = Map.fromList
            [ ("arrakis-ollama", ProviderConfig { pcDefaultModel = Just "qwen4"
                                                 , pcBaseUrl = Just "http://arrakis.local:11434"
                                                 , pcModels = Nothing
                                                 , pcProviderType = Just "ollama" }) ] }
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPut ["api", "providers", "arrakis-ollama"]
        (A.encode (A.object
          [ "base_url" .= ("http://new-host.local:11434" :: T.Text)
          , "default_model" .= ("qwen5" :: T.Text)
          ]))
      (status, _) <- runAppBody app req
      status `shouldBe` 200
      eCfg <- loadRuntimeConfig cfgPath
      case eCfg of
        Right cfg -> case Map.lookup "arrakis-ollama" (rcProviders cfg) of
          Nothing -> expectationFailure "section missing"
          Just p -> do
            pcBaseUrl p `shouldBe` Just "http://new-host.local:11434"
            pcDefaultModel p `shouldBe` Just "qwen5"
        Left e -> expectationFailure ("config load failed: " <> T.unpack e)

  it "6f: an Ollama instance's authStatus is probe-first — key present, locked, or keyless" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
          cfgPath = cfgRoot </> "config.toml"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      saveRuntimeConfig cfgPath defaultRuntimeConfig
        { rcProviders = Map.fromList
            [ ("arrakis-ollama", ProviderConfig { pcDefaultModel = Just "qwen4"
                                                 , pcBaseUrl = Just "http://arrakis.local:11434"
                                                 , pcModels = Nothing
                                                 , pcProviderType = Just "ollama" }) ] }
      let authOf vault name = do
            deps <- mkProviderTestDeps tmp cfgRoot vault
            (_, body) <- runAppBody (apiApp deps) (testRequest methodGet ["api", "providers", "all"])
            let arr = fromMaybe [] (A.decode body :: Maybe [A.Value])
                row = [ o | A.Object o <- arr, lookupK "name" o == Just (A.String name) ]
            pure (case row of
                    (o:_) -> lookupK "authStatus" o
                    []    -> Nothing)
      -- a stored key is "api-key", on any host
      withKey <- makeFakeVaultRuntime [("PROVIDER_APIKEY_ARRAKIS_OLLAMA", "sk-inst")]
      authOf withKey "arrakis-ollama" `shouldReturn` Just (A.String "api-key")
      -- a LOCKED handle (accessors return VaultLocked) -> vault-locked
      lockedHandle <- makeLockedVault
      locked <- vaultRuntimeFromHandle (Just lockedHandle)
      authOf locked "arrakis-ollama" `shouldReturn` Just (A.String "vault-locked")
      -- NO handle at all (unconfigured) -> keyless on a non-cloud host
      noHandle <- vaultRuntimeFromHandle Nothing
      authOf noHandle "arrakis-ollama" `shouldReturn` Just (A.String "keyless")
      -- no key -> keyless on a non-cloud host
      noKey <- makeFakeVaultRuntime []
      authOf noKey "arrakis-ollama" `shouldReturn` Just (A.String "keyless")

  it "6f: a cloud Ollama instance with no key reports authStatus none (never keyless)" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
          cfgPath = cfgRoot </> "config.toml"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      saveRuntimeConfig cfgPath defaultRuntimeConfig
        { rcProviders = Map.fromList
            [ ("cloud-ollama", ProviderConfig { pcDefaultModel = Just "qwen4"
                                              , pcBaseUrl = Just "https://ollama.com"
                                              , pcModels = Nothing
                                              , pcProviderType = Just "ollama" }) ] }
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      (_, body) <- runAppBody (apiApp deps) (testRequest methodGet ["api", "providers", "all"])
      let arr = fromMaybe [] (A.decode body :: Maybe [A.Value])
          row = [ o | A.Object o <- arr, lookupK "name" o == Just (A.String "cloud-ollama") ]
      case row of
        (o:_) -> lookupK "authStatus" o `shouldBe` Just (A.String "none")
        []    -> expectationFailure "cloud-ollama missing from providers/all"

  it "4d: an unresolvable provider_type reports authStatus none and no readiness (never a configured row)" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
          cfgPath = cfgRoot </> "config.toml"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      -- the section IS customProviderNames-visible (valid name), but its kind
      -- is Left, so it must not read as set up
      saveRuntimeConfig cfgPath defaultRuntimeConfig
        { rcProviders = Map.fromList
            [ ("broken-kind", ProviderConfig { pcDefaultModel = Just "qwen4"
                                             , pcBaseUrl = Just "http://h:1"
                                             , pcModels = Nothing
                                             , pcProviderType = Just "foo" }) ] }
      -- the vault HOLDS the name-derived key, so a fall-through to the generic
      -- probe (vaultKeyNameForName broken-kind -> PROVIDER_APIKEY_BROKEN_KIND)
      -- would report "api-key" instead of "none"
      vault <- makeFakeVaultRuntime [("PROVIDER_APIKEY_BROKEN_KIND", "sk-x")]
      deps <- mkProviderTestDeps tmp cfgRoot vault
      (_, body) <- runAppBody (apiApp deps) (testRequest methodGet ["api", "providers", "all"])
      let arr = fromMaybe [] (A.decode body :: Maybe [A.Value])
          row = [ o | A.Object o <- arr, lookupK "name" o == Just (A.String "broken-kind") ]
      case row of
        (o:_) -> do
          lookupK "authStatus" o `shouldBe` Just (A.String "none")
          lookupK "type" o `shouldBe` Just (A.String "unknown")
          lookupK "readiness" o `shouldBe` Nothing
        [] -> expectationFailure "broken-kind missing from providers/all"

  it "16b: POST /api/providers/<instance>/test reads the daemon's /api/tags" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
          cfgPath = cfgRoot </> "config.toml"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      -- a fake daemon on a loopback port
      seen <- newIORef (0 :: Int)
      let tagsApp _req respond = do
            modifyIORef' seen (+ 1)
            respond (Wai.responseLBS status200 []
              "{\"models\":[{\"name\":\"qwen4\"},{\"name\":\"llama3.2\"}]}")
      testWithApplication (pure tagsApp) $ \port -> do
        let url = "http://127.0.0.1:" <> T.pack (show port)
        saveRuntimeConfig cfgPath defaultRuntimeConfig
          { rcProviders = Map.fromList
              [ ("arrakis-ollama", ProviderConfig { pcDefaultModel = Just "qwen4"
                                                   , pcBaseUrl = Just url
                                                   , pcModels = Nothing
                                                   , pcProviderType = Just "ollama" }) ] }
        vault <- makeFakeVaultRuntime []
        deps0 <- mkProviderTestDeps tmp cfgRoot vault
        mgr <- newManager defaultManagerSettings
        counter <- newIORef 0
        let resolveName name model = do
              mh <- readIORef (vrHandleRef vault)
              eCfg <- loadRuntimeConfig cfgPath
              case eCfg of
                Left err -> pure (Left err)
                Right rc -> resolveProviderByName mh mgr rc name model counter
            deps = deps0 { adSetup = (adSetup deps0)
                             { sdResolveProvider = resolveName } }
        req <- testPost ["api", "providers", "arrakis-ollama", "test"] "{}"
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 200
        -- the test reports the daemon's own model list
        let bodyT = TE.decodeUtf8 (BL.toStrict body)
        bodyT `shouldSatisfy` ("\"ok\":true" `T.isInfixOf`)
        -- qwen4 is also the configured default_model; llama3.2 is ONLY
        -- obtainable from the daemon's /api/tags body, so it proves the
        -- listing came from the daemon.
        bodyT `shouldSatisfy` ("qwen4" `T.isInfixOf`)
        bodyT `shouldSatisfy` ("llama3.2" `T.isInfixOf`)
        hits <- readIORef seen
        hits `shouldSatisfy` (> 0)

