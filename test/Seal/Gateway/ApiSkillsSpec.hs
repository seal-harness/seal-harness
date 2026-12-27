{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiSkillsSpec (specWith) where

import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.IORef (newIORef)
import Data.Maybe (isJust)
import Data.Text qualified as T
import Data.Time (UTCTime(..), fromGregorian)
import Network.HTTP.Types (methodGet)
import Test.Hspec
import Seal.Agent.Def.Backend (noneBackend)
import Seal.Config.Paths (SealPaths (..))
import Seal.Config.Security (defaultSecurityConfig)
import Seal.Core.Types (mkSystemSessionId)
import Seal.Gateway.API
import Seal.Gateway.Setup (stubSetupDeps)
import Seal.Gateway.Stream (StreamHealth (..))
import Seal.Git.Repo (openConfigRepo)
import Seal.Harness.Registry (newHarnessRegistry)
import Seal.Providers.Registry (knownProviders)
import Seal.Security.Adoption (ConsentChannel (..))
import Seal.TestHelpers.FakeVault (fakeLockedVaultRuntime)
import Seal.Session.Store (SessionRuntime (..))
import Seal.TestHelpers.ApiTestHarness (noOllamaReadiness)
import Seal.Tools.Exec.FileExplorer (mkFailClosedFileExplorer)
import qualified Seal.Skills.Backend as Skill (noneBackend, sbCreate)
import Seal.Skills.Types (Skill (..), mkSkillId)
import Seal.Command.Tab (noTabCloseNotifier)
import Seal.Tabs (newTabsHandle)
import Seal.Web.UiState (newUiStateHandle)
import Seal.Gateway.ApiFixtures

-- | Takes the state dir the aggregate created, so the suite keeps
-- exactly one shared temp dir (see @Seal.Gateway.ApiSpec@).
specWith :: FilePath -> Spec
specWith sharedStateDir = do
  let mkPaths = fakePaths { spState = sharedStateDir }
      mkApp = apiApp <$> mkDepsFor mkPaths

  -- ── Skill CRUD ───────────────────────────────────────────────────────

  it "GET /api/skills returns 200 with a JSON array" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "skills"])
    status `shouldBe` 200

  it "POST /api/skills creates a skill and GET /api/skills/:id returns it" $ do
    app <- mkApp
    req <- testPost ["api", "skills"]
      (A.encode (A.object
        [ "id" .= ("coding" :: T.Text)
        , "description" .= ("Coding skill" :: T.Text)
        , "body" .= ("## Coding\n\nWrite code carefully." :: T.Text)
        ]))
    (status, body) <- runAppBody app req
    status `shouldBe` 201
    case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> do
        lookupK "id" o `shouldBe` Just (A.String "coding")
        lookupK "description" o `shouldBe` Just (A.String "Coding skill")
        lookupK "body" o `shouldBe` Just (A.String "## Coding\n\nWrite code carefully.")
      _ -> expectationFailure "expected JSON object for POST skill"
    -- GET it back (same app — the in-memory backend is shared).
    (_, body2) <- runAppBody app (testRequest methodGet ["api", "skills", "coding"])
    case A.decode body2 :: Maybe A.Value of
      Just (A.Object o) -> lookupK "id" o `shouldBe` Just (A.String "coding")
      _ -> expectationFailure "expected JSON object for GET skill one"

  it "GET /api/skills/:id on a missing skill returns 404" $ do
    app <- mkApp
    (_, body) <- runAppBody app (testRequest methodGet ["api", "skills", "ghost"])
    case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> lookupK "error" o `shouldSatisfy` isJust
      _ -> expectationFailure "expected JSON object for missing skill"

  it "PUT /api/skills/:id updates an existing skill and preserves created_at" $ do
    adb <- noneBackend
    skills <- Skill.noneBackend
    tabsH <- newTabsHandle
    reg <- newHarnessRegistry
    activeRef <- newIORef fakeMeta
    uiState <- newUiStateHandle mkPaths
    let oldCreated = UTCTime (fromGregorian 2026 1 1) 0
        sid = case mkSkillId "writer" of Right x -> x; Left _ -> error "sid"
        seed = Skill sid "Writer" "draft text" Nothing oldCreated oldCreated (mkSystemSessionId "manual")
    Skill.sbCreate skills seed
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
    req <- testPut ["api", "skills", "writer"]
      (A.encode (A.object
        [ "description" .= ("Writer 2" :: T.Text)
        , "body" .= ("## Writer\n\nUpdated body." :: T.Text)
        ]))
    (status, body) <- runAppBody app req
    status `shouldBe` 200
    case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> do
        lookupK "description" o `shouldBe` Just (A.String "Writer 2")
        lookupK "body" o `shouldBe` Just (A.String "## Writer\n\nUpdated body.")
        case lookupK "created_at" o of
          Just (A.String t) -> t `shouldSatisfy` ("2026-01-01" `T.isInfixOf`)
          _ -> expectationFailure "expected created_at string"
      _ -> expectationFailure "expected JSON object for PUT skill"

  it "PUT /api/skills/:id on a missing skill returns 404" $ do
    app <- mkApp
    req <- testPut ["api", "skills", "ghost"]
      (A.encode (A.object [ "description" .= ("x" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 404

  it "PUT /api/skills/:id with new_id renames the skill (old id gone, new id present)" $ do
    adb <- noneBackend
    skills <- Skill.noneBackend
    tabsH <- newTabsHandle
    reg <- newHarnessRegistry
    activeRef <- newIORef fakeMeta
    uiState <- newUiStateHandle mkPaths
    let oldCreated = UTCTime (fromGregorian 2026 1 1) 0
        sid = case mkSkillId "alpha" of Right x -> x; Left _ -> error "sid"
        seed = Skill sid "Alpha" "body" Nothing oldCreated oldCreated (mkSystemSessionId "manual")
    Skill.sbCreate skills seed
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
    req <- testPut ["api", "skills", "alpha"]
      (A.encode (A.object [ "new_id" .= ("beta" :: T.Text), "description" .= ("Beta" :: T.Text) ]))
    (status, body) <- runAppBody app req
    status `shouldBe` 200
    case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> do
        lookupK "id" o `shouldBe` Just (A.String "beta")
        lookupK "description" o `shouldBe` Just (A.String "Beta")
        case lookupK "created_at" o of
          Just (A.String t) -> t `shouldSatisfy` ("2026-01-01" `T.isInfixOf`)
          _ -> expectationFailure "expected created_at string"
      _ -> expectationFailure "expected JSON object for skill rename"
    -- Old id gone, new id readable.
    (_, bodyOld) <- runAppBody app (testRequest methodGet ["api", "skills", "alpha"])
    case A.decode bodyOld :: Maybe A.Value of
      Just (A.Object o) -> lookupK "error" o `shouldSatisfy` isJust
      _ -> expectationFailure "expected 404 object for old skill id"
    (_, bodyNew) <- runAppBody app (testRequest methodGet ["api", "skills", "beta"])
    case A.decode bodyNew :: Maybe A.Value of
      Just (A.Object o) -> lookupK "id" o `shouldBe` Just (A.String "beta")
      _ -> expectationFailure "expected JSON object for new skill id"

  it "DELETE /api/skills/:id returns 204 and the skill is gone" $ do
    adb <- noneBackend
    skills <- Skill.noneBackend
    tabsH <- newTabsHandle
    reg <- newHarnessRegistry
    activeRef <- newIORef fakeMeta
    uiState <- newUiStateHandle mkPaths
    let now = UTCTime (fromGregorian 2026 7 1) 0
        sid = case mkSkillId "gone" of Right x -> x; Left _ -> error "sid"
        seed = Skill sid "Gone" "body" Nothing now now (mkSystemSessionId "manual")
    Skill.sbCreate skills seed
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
    req <- testDelete ["api", "skills", "gone"]
    status <- runAppStatus app req
    status `shouldBe` 204
    (_, body) <- runAppBody app (testRequest methodGet ["api", "skills", "gone"])
    case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> lookupK "error" o `shouldSatisfy` isJust
      _ -> expectationFailure "expected JSON object for GET after skill delete"

  it "DELETE /api/skills/:id is idempotent (204 for missing skill)" $ do
    app <- mkApp
    req <- testDelete ["api", "skills", "never-existed"]
    status <- runAppStatus app req
    status `shouldBe` 204

  it "GET /api/skills lists all skills sorted by id" $ do
    adb <- noneBackend
    skills <- Skill.noneBackend
    tabsH <- newTabsHandle
    reg <- newHarnessRegistry
    activeRef <- newIORef fakeMeta
    uiState <- newUiStateHandle mkPaths
    let now = UTCTime (fromGregorian 2026 7 1) 0
        mkS n = case mkSkillId n of
          Right sid -> Skill sid n "body" Nothing now now (mkSystemSessionId "manual")
          Left _    -> error "sid"
    Skill.sbCreate skills (mkS "zeta")
    Skill.sbCreate skills (mkS "alpha")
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
    (_, body) <- runAppBody app (testRequest methodGet ["api", "skills"])
    case A.decode body :: Maybe [A.Value] of
      Just xs -> do
        length xs `shouldBe` 2
        let idOf v = case v of
              A.Object o -> case lookupK "id" o of
                Just (A.String t) -> t
                _ -> ""
              _ -> ""
            ids = map idOf xs
        ids `shouldBe` ["alpha", "zeta"]
      Nothing -> expectationFailure "expected a skills array"
