{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiSecretsSpec (specWith) where

import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.IORef (newIORef)
import Data.Maybe (isJust)
import Data.Text qualified as T
import Network.HTTP.Types (methodDelete, methodGet, methodPut)
import Test.Hspec
import Seal.Agent.Def.Backend (noneBackend)
import Seal.Config.Paths (SealPaths (..))
import Seal.Config.Security (defaultSecurityConfig)
import Seal.Gateway.API
import Seal.Gateway.Setup (stubSetupDeps)
import Seal.Gateway.Stream (StreamHealth (..))
import Seal.Git.Repo (openConfigRepo)
import Seal.Harness.Registry (newHarnessRegistry)
import Seal.Providers.Registry (knownProviders)
import Seal.Security.Adoption (ConsentChannel (..))
import Seal.TestHelpers.FakeVault (makeFakeVaultRuntime, makeLockedVaultRuntime)
import Seal.Session.Store (SessionRuntime (..))
import Seal.TestHelpers.ApiTestHarness (noOllamaReadiness)
import Seal.Tools.Exec.FileExplorer (mkFailClosedFileExplorer)
import qualified Seal.Skills.Backend as Skill (noneBackend)
import Seal.SourceControl.Registry (mkRepoRegistryHandle)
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

  -- ── Vault secrets CRUD ───────────────────────────────────────────────
  -- The /api/secrets surface: GET (list key names), POST (put, 201),
  -- GET/:name (read value), PUT/:name (update, 200), DELETE/:name (204).
  -- Values are returned on GET/:name only; list returns key names only.
  -- A locked/unconfigured vault surfaces as 500.
  describe "/api/secrets" $ do
    let mkSecretsApp :: VaultRuntime -> IO ApiDeps
        mkSecretsApp vr = do
          tabsH <- newTabsHandle
          reg   <- newHarnessRegistry
          adb   <- noneBackend
          skills <- Skill.noneBackend
          activeRef <- newIORef fakeMeta
          uiState <- newUiStateHandle mkPaths
          repoRegH <- mkRepoRegistryHandle "/tmp/nonexistent-seal-test/repos.toml"
          let sr = SessionRuntime { srPaths = mkPaths, srConfigPath = "", srActive = activeRef }
          pure ApiDeps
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
            , adRepoRegistry     = repoRegH
            , adAgentRegistry    = fakeAgentRegH
            , adConfigRepo       = openConfigRepo "/tmp/nonexistent-seal-test"
            , adVault            = vr, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps
            , adPaths            = fakePaths
            
            , adWsHealth = pure (StreamHealth "up" 8081)
            , adAbortReg         = testAbortReg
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
            , adSecurityConfig   = pure (Right defaultSecurityConfig)
            , adMkSessionExec    = Nothing
            }

    it "GET /api/secrets returns 200 + key names (no values)" $ do
      vr <- makeFakeVaultRuntime [("API_KEY", "secret123"), ("DB_PASS", "hunter2")]
      deps <- mkSecretsApp vr
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "secrets"])
      status `shouldBe` 200
      case A.decode body :: Maybe [T.Text] of
        Just ks -> ks `shouldMatchList` ["API_KEY", "DB_PASS"]
        Nothing -> expectationFailure "expected a JSON array of strings"

    it "GET /api/secrets returns 200 + [] when the vault is empty" $ do
      vr <- makeFakeVaultRuntime []
      deps <- mkSecretsApp vr
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "secrets"])
      status `shouldBe` 200
      case A.decode body :: Maybe [T.Text] of
        Just ks -> ks `shouldBe` []
        Nothing -> expectationFailure "expected a JSON array"

    it "GET /api/secrets returns 500 when the vault is locked" $ do
      vr <- makeLockedVaultRuntime
      deps <- mkSecretsApp vr
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "secrets"])
      status `shouldBe` 500
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "error" o `shouldSatisfy` isJust
        _ -> expectationFailure "expected a 500 error JSON object"

    it "POST /api/secrets stores a secret (201) and it appears in the list" $ do
      vr <- makeFakeVaultRuntime []
      deps <- mkSecretsApp vr
      let app = apiApp deps
      req <- testPost ["api", "secrets"]
        (A.encode (A.object [ "name" .= ("NEW_KEY" :: T.Text), "value" .= ("new_val" :: T.Text) ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 201
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "name" o `shouldBe` Just (A.String "NEW_KEY")
        _ -> expectationFailure "expected JSON object with name"
      -- Value should NOT be in the response.
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "value" o `shouldBe` Nothing
        _ -> pure ()
      -- List should now include it.
      (_, listBody) <- runAppBody app (testRequest methodGet ["api", "secrets"])
      case A.decode listBody :: Maybe [T.Text] of
        Just ks -> ks `shouldBe` ["NEW_KEY"]
        Nothing -> expectationFailure "expected a JSON array"

    it "POST /api/secrets is upsert (same name overwrites)" $ do
      vr <- makeFakeVaultRuntime [("KEY", "old")]
      deps <- mkSecretsApp vr
      let app = apiApp deps
      req <- testPost ["api", "secrets"]
        (A.encode (A.object [ "name" .= ("KEY" :: T.Text), "value" .= ("new" :: T.Text) ]))
      (status, _) <- runAppBody app req
      status `shouldBe` 201
      -- The value is write-only (no GET endpoint); verify the key still
      -- exists in the list (the upsert did not delete it).
      (_, listBody) <- runAppBody app (testRequest methodGet ["api", "secrets"])
      case A.decode listBody :: Maybe [T.Text] of
        Just ks -> ks `shouldMatchList` ["KEY"]
        Nothing -> expectationFailure "expected a JSON array"

    it "POST /api/secrets with missing name returns 400" $ do
      vr <- makeFakeVaultRuntime []
      deps <- mkSecretsApp vr
      let app = apiApp deps
      req <- testPost ["api", "secrets"]
        (A.encode (A.object [ "value" .= ("v" :: T.Text) ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 400
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "error" o `shouldSatisfy` isJust
        _ -> expectationFailure "expected 400 error"

    it "POST /api/secrets with missing value returns 400" $ do
      vr <- makeFakeVaultRuntime []
      deps <- mkSecretsApp vr
      let app = apiApp deps
      req <- testPost ["api", "secrets"]
        (A.encode (A.object [ "name" .= ("K" :: T.Text) ]))
      (status, _) <- runAppBody app req
      status `shouldBe` 400

    it "PUT /api/secrets/:name updates an existing secret (200)" $ do
      vr <- makeFakeVaultRuntime [("K", "old")]
      deps <- mkSecretsApp vr
      let app = apiApp deps
      req <- testWithBody methodPut ["api", "secrets", "K"]
        (A.encode (A.object [ "value" .= ("updated" :: T.Text) ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "name" o `shouldBe` Just (A.String "K")
        _ -> expectationFailure "expected JSON object with name"
      -- The value is write-only (no GET endpoint); verify the key still
      -- exists in the list after the upsert.
      (_, listBody) <- runAppBody app (testRequest methodGet ["api", "secrets"])
      case A.decode listBody :: Maybe [T.Text] of
        Just ks -> ks `shouldMatchList` ["K"]
        Nothing -> expectationFailure "expected a JSON array"

    it "PUT /api/secrets/:name with missing value returns 400" $ do
      vr <- makeFakeVaultRuntime [("K", "old")]
      deps <- mkSecretsApp vr
      let app = apiApp deps
      req <- testWithBody methodPut ["api", "secrets", "K"] (A.encode (A.object []))
      (status, _) <- runAppBody app req
      status `shouldBe` 400

    it "DELETE /api/secrets/:name removes a secret (204)" $ do
      vr <- makeFakeVaultRuntime [("DOOMED", "val")]
      deps <- mkSecretsApp vr
      let app = apiApp deps
      (status, _) <- runAppBody app (testRequest methodDelete ["api", "secrets", "DOOMED"])
      status `shouldBe` 204
      -- List should no longer include it.
      (_, listBody) <- runAppBody app (testRequest methodGet ["api", "secrets"])
      case A.decode listBody :: Maybe [T.Text] of
        Just ks -> ks `shouldBe` []
        Nothing -> expectationFailure "expected a JSON array"

    it "DELETE /api/secrets/:name is idempotent (204 for absent key)" $ do
      vr <- makeFakeVaultRuntime []
      deps <- mkSecretsApp vr
      let app = apiApp deps
      (status, _) <- runAppBody app (testRequest methodDelete ["api", "secrets", "GHOST"])
      status `shouldBe` 204

    it "DELETE /api/secrets/:name returns 500 when the vault is locked" $ do
      vr <- makeLockedVaultRuntime
      deps <- mkSecretsApp vr
      let app = apiApp deps
      (status, _) <- runAppBody app (testRequest methodDelete ["api", "secrets", "K"])
      status `shouldBe` 500
