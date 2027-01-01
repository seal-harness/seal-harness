{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiReposSpec (specWith) where

import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (sort)
import Data.Maybe (fromJust, isJust)
import Data.Text qualified as T
import Network.HTTP.Types (methodGet)
import System.Directory (doesFileExist, findExecutable)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Seal.Agent.Def.Backend (noneBackend)
import Seal.Config.Paths (SealPaths (..))
import Seal.Config.Security (defaultSecurityConfig)
import Seal.Gateway.API
import Seal.Gateway.Setup (SetupDeps (..), stubSetupDeps)
import Seal.Gateway.Stream (StreamHealth (..))
import Seal.Git.Repo (openConfigRepo)
import Seal.Harness.Registry (newHarnessRegistry)
import Seal.Providers.Registry (knownProviders)
import Seal.Security.Adoption (ConsentChannel (..))
import Seal.SourceControl.AccessCheck (AccessCause (..), AccessHow (..), AccessResult (..), BranchesResult (..), accessHeadline)
import Seal.SourceControl.RefAdvert (RefAdvert (..))
import Seal.Tools.Args (mkBranchName)
import Seal.Security.Vault.Age (VaultError (..))
import Seal.TestHelpers.FakeVault (fakeLockedVaultRuntime, makeFakeVaultRuntime)
import Seal.Session.Store (SessionRuntime (..))
import Seal.TestHelpers.ApiTestHarness (noOllamaReadiness)
import Seal.Tools.Exec.FileExplorer (mkFailClosedFileExplorer)
import qualified Seal.Skills.Backend as Skill (noneBackend)
import Seal.SourceControl.Registry (mkRepoRegistryHandle)
import Seal.SourceControl.Repo (SourceRepo (..))
import Seal.Command.Tab (noTabCloseNotifier)
import Seal.Tabs (newTabsHandle)
import Seal.Web.UiState (newUiStateHandle)
import Seal.Gateway.ApiFixtures

-- | Takes the state dir the aggregate created, so the suite keeps
-- exactly one shared temp dir (see @Seal.Gateway.ApiSpec@).
specWith :: FilePath -> Spec
specWith sharedStateDir = do
  let mkPaths = fakePaths { spState = sharedStateDir }

  -- ── Repo CRUD (W4) ───────────────────────────────────────────────────
  -- The /api/repos surface: GET (list), POST (idempotent upsert, 201),
  -- GET/:id, PUT/:id (200, 404 if missing), DELETE/:id (idempotent 204).
  -- Validation: mkRepoId, urlShapeValid, host allow-list, parseVcsKind,
  -- parseCredentialKind. A corrupt repos.toml surfaces as 500 (AC5/S2).
  -- The credential object carries only vault key NAMES (never secret
  -- bytes) — the no-secret-in-response guard asserts the descriptor never
  -- leaks a token/value/secret/password field.
  describe "/api/repos" $ do
    -- Build an ApiDeps whose adRepoRegistry points at a REAL repos.toml
    -- in a per-test temp dir (so upsert/remove persist across requests
    -- within the test). The adConfigRepo is a nonexistent path — the
    -- best-effort gitCommitAll is wrapped in try, so a missing repo is
    -- harmless.
    let mkRepoApp :: FilePath -> IO ApiDeps
        mkRepoApp tmp = do
          tabsH <- newTabsHandle
          reg   <- newHarnessRegistry
          adb   <- noneBackend
          skills <- Skill.noneBackend
          activeRef <- newIORef fakeMeta
          uiState <- newUiStateHandle mkPaths
          repoRegH <- mkRepoRegistryHandle (tmp </> "repos.toml")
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

    describe "POST /api/repos/:id/check" $ do
      let addRepo app = do
            req <- testPost ["api", "repos"]
              (A.encode (A.object
                [ "id" .= ("docs" :: T.Text)
                , "url" .= ("https://github.com/acme/docs.git" :: T.Text)
                , "vcs_kind" .= ("github" :: T.Text)
                , "credential" .= A.object [ "kind" .= ("pat" :: T.Text), "vault_key" .= ("seal-pat-docs" :: T.Text) ]
                ]))
            (st, _) <- runAppBody app req
            st `shouldBe` 201
          withCheck tmp answer = do
            deps <- mkRepoApp tmp
            seen <- newIORef []
            let check r = modifyIORef' seen (r :) >> answer
            pure (apiApp deps { adSetup = stubSetupDeps { sdCheckRepo = check } }, seen)
          postCheck app rid = runAppBody app =<< testPost ["api", "repos", rid, "check"] ""
          keysOf body = case A.decode body :: Maybe A.Value of
            Just (A.Object o) -> Just (sort (map Key.toText (KeyMap.keys o)))
            _ -> Nothing

      it "a pass is 200 {ok, how, latencyMs} and checks the stored repository" $
        withSystemTempDirectory "seal-repos" $ \tmp -> do
          (app, seen) <- withCheck tmp (pure (Right (AccessOk AccessOverHttps 42)))
          addRepo app
          (st, body) <- postCheck app "docs"
          st `shouldBe` 200
          A.decode body `shouldBe` Just (A.object [ "ok" .= True, "how" .= ("https" :: T.Text), "latencyMs" .= (42 :: Int) ])
          checked <- readIORef seen
          map srUrl checked `shouldBe` ["https://github.com/acme/docs.git"]

      it "a failure is 200 {ok:false, cause, error} with nothing else" $
        withSystemTempDirectory "seal-repos" $ \tmp -> do
          (app, _) <- withCheck tmp (pure (Right (AccessFailed AccessTokenRejected)))
          addRepo app
          (st, body) <- postCheck app "docs"
          st `shouldBe` 200
          keysOf body `shouldBe` Just ["cause", "error", "ok"]
          A.decode body `shouldBe` Just (A.object
            [ "ok" .= False, "cause" .= ("token-rejected" :: T.Text), "error" .= accessHeadline AccessTokenRejected ])

      it "an unknown repository is 404 and nothing is checked" $
        withSystemTempDirectory "seal-repos" $ \tmp -> do
          (app, seen) <- withCheck tmp (pure (Right (AccessOk AccessOverHttps 1)))
          (st, _) <- postCheck app "nope"
          st `shouldBe` 404
          readIORef seen `shouldReturn` []

      it "a malformed id is 400" $
        withSystemTempDirectory "seal-repos" $ \tmp -> do
          (app, seen) <- withCheck tmp (pure (Right (AccessOk AccessOverHttps 1)))
          (st, _) <- postCheck app "bad.id"
          st `shouldBe` 400
          readIORef seen `shouldReturn` []

      it "a vault that is not open gets the locked-vault answer, never a result" $
        withSystemTempDirectory "seal-repos" $ \tmp -> do
          (app, _) <- withCheck tmp (pure (Left VaultLocked))
          addRepo app
          (st, body) <- postCheck app "docs"
          st `shouldBe` 500
          case A.decode body :: Maybe A.Value of
            Just (A.Object o) -> do
              lookupK "code" o `shouldBe` Just (A.String "vault_locked")
              lookupK "ok" o `shouldBe` Nothing
            _ -> expectationFailure "expected a JSON object"

    describe "GET /api/repos/:id/branches" $ do
      let addRepo app = do
            req <- testPost ["api", "repos"]
              (A.encode (A.object
                [ "id" .= ("docs" :: T.Text)
                , "url" .= ("https://github.com/acme/docs.git" :: T.Text)
                , "vcs_kind" .= ("github" :: T.Text)
                , "credential" .= A.object [ "kind" .= ("pat" :: T.Text), "vault_key" .= ("seal-pat-docs" :: T.Text) ]
                ]))
            (st, _) <- runAppBody app req
            st `shouldBe` 201
          withBranches tmp answer = do
            deps <- mkRepoApp tmp
            seen <- newIORef []
            let list r = modifyIORef' seen (r :) >> answer
            pure (apiApp deps { adSetup = stubSetupDeps { sdRepoBranches = list } }, seen)
          getBranches app rid = runAppBody app (testRequest methodGet ["api", "repos", rid, "branches"])
          keysOf body = case A.decode body :: Maybe A.Value of
            Just (A.Object o) -> Just (sort (map Key.toText (KeyMap.keys o)))
            _ -> Nothing
          advert = RefAdvert
            { _refAdvert_branches = either (const []) pure (mkBranchName "dev") <> either (const []) pure (mkBranchName "main")
            , _refAdvert_default = either (const Nothing) Just (mkBranchName "main")
            , _refAdvert_truncated = False
            }

      it "a list is 200 {ok, branches, default, truncated} for the stored repository" $
        withSystemTempDirectory "seal-repos" $ \tmp -> do
          (app, seen) <- withBranches tmp (pure (Right (BranchesOk advert)))
          addRepo app
          (st, body) <- getBranches app "docs"
          st `shouldBe` 200
          A.decode body `shouldBe` Just (A.object
            [ "ok" .= True, "branches" .= (["dev", "main"] :: [T.Text]), "default" .= ("main" :: T.Text), "truncated" .= False ])
          listed <- readIORef seen
          map srUrl listed `shouldBe` ["https://github.com/acme/docs.git"]

      it "a failure is 200 {ok:false, cause, error} with the access check's cause" $
        withSystemTempDirectory "seal-repos" $ \tmp -> do
          (app, _) <- withBranches tmp (pure (Right (BranchesFailed AccessNotFound)))
          addRepo app
          (st, body) <- getBranches app "docs"
          st `shouldBe` 200
          keysOf body `shouldBe` Just ["cause", "error", "ok"]
          A.decode body `shouldBe` Just (A.object
            [ "ok" .= False, "cause" .= ("not-found" :: T.Text), "error" .= accessHeadline AccessNotFound ])

      it "an unknown repository is 404 and nothing is asked" $
        withSystemTempDirectory "seal-repos" $ \tmp -> do
          (app, seen) <- withBranches tmp (pure (Right (BranchesOk advert)))
          (st, _) <- getBranches app "nope"
          st `shouldBe` 404
          readIORef seen `shouldReturn` []

      it "a malformed id is 400" $
        withSystemTempDirectory "seal-repos" $ \tmp -> do
          (app, seen) <- withBranches tmp (pure (Right (BranchesOk advert)))
          (st, _) <- getBranches app "bad.id"
          st `shouldBe` 400
          readIORef seen `shouldReturn` []

      it "a vault that is not open gets the locked-vault answer" $
        withSystemTempDirectory "seal-repos" $ \tmp -> do
          (app, _) <- withBranches tmp (pure (Left VaultLocked))
          addRepo app
          (st, body) <- getBranches app "docs"
          st `shouldBe` 500
          case A.decode body :: Maybe A.Value of
            Just (A.Object o) -> lookupK "code" o `shouldBe` Just (A.String "vault_locked")
            _ -> expectationFailure "expected a JSON object"

    it "GET /api/repos returns 200 + [] when the registry is empty" $
      withSystemTempDirectory "seal-repos" $ \tmp -> do
        deps <- mkRepoApp tmp
        let app = apiApp deps
        (status, body) <- runAppBody app (testRequest methodGet ["api", "repos"])
        status `shouldBe` 200
        case A.decode body :: Maybe [A.Value] of
          Just xs -> xs `shouldBe` []
          Nothing -> expectationFailure "expected a JSON array"

    it "POST /api/repos creates a PAT repo (201) and GET /api/repos/:id returns it" $
      withSystemTempDirectory "seal-repos" $ \tmp -> do
        deps <- mkRepoApp tmp
        let app = apiApp deps
        req <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"       .= ("myrepo" :: T.Text)
            , "url"      .= ("git@github.com:owner/myrepo.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object
                [ "kind"      .= ("pat" :: T.Text)
                , "vault_key" .= ("github_pat" :: T.Text)
                ]
            ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 201
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "id" o `shouldBe` Just (A.String "myrepo")
            lookupK "url" o `shouldBe` Just (A.String "git@github.com:owner/myrepo.git")
            lookupK "vcs_kind" o `shouldBe` Just (A.String "git")
            case lookupK "credential" o of
              Just (A.Object co) -> do
                lookupK "kind" co `shouldBe` Just (A.String "pat")
                lookupK "vault_key" co `shouldBe` Just (A.String "github_pat")
                lookupK "username" co `shouldBe` Nothing
              _ -> expectationFailure "expected credential object"
          _ -> expectationFailure "expected JSON object for POST repo"
        -- GET it back.
        (_, body2) <- runAppBody app (testRequest methodGet ["api", "repos", "myrepo"])
        case A.decode body2 :: Maybe A.Value of
          Just (A.Object o) -> lookupK "id" o `shouldBe` Just (A.String "myrepo")
          _ -> expectationFailure "expected JSON object for GET repo"

    it "POST /api/repos is idempotent upsert (same id, new url → 201 + updated)" $
      withSystemTempDirectory "seal-repos" $ \tmp -> do
        deps <- mkRepoApp tmp
        let app = apiApp deps
        let postRepo urlStr = testPost ["api", "repos"]
              (A.encode (A.object
                [ "id"       .= ("r1" :: T.Text)
                , "url"      .= (urlStr :: T.Text)
                , "vcs_kind" .= ("github" :: T.Text)
                , "credential" .= A.object
                    [ "kind" .= ("pat" :: T.Text), "vault_key" .= ("k" :: T.Text) ]
                ]))
        req1 <- postRepo "https://github.com/owner/r1.git"
        (st1, b1) <- runAppBody app req1
        st1 `shouldBe` 201
        case A.decode b1 :: Maybe A.Value of
          Just (A.Object o) -> lookupK "url" o `shouldBe` Just (A.String "https://github.com/owner/r1.git")
          _ -> expectationFailure "expected first POST body"
        req2 <- postRepo "https://github.com/owner/r1-renamed.git"
        (st2, b2) <- runAppBody app req2
        st2 `shouldBe` 201
        case A.decode b2 :: Maybe A.Value of
          Just (A.Object o) -> lookupK "url" o `shouldBe` Just (A.String "https://github.com/owner/r1-renamed.git")
          _ -> expectationFailure "expected second POST body"
        -- GET reflects the updated url.
        (_, b3) <- runAppBody app (testRequest methodGet ["api", "repos", "r1"])
        case A.decode b3 :: Maybe A.Value of
          Just (A.Object o) -> lookupK "url" o `shouldBe` Just (A.String "https://github.com/owner/r1-renamed.git")
          _ -> expectationFailure "expected GET after upsert"

    it "POST /api/repos with missing id returns 400" $
      withSystemTempDirectory "seal-repos" $ \tmp -> do
        deps <- mkRepoApp tmp
        let app = apiApp deps
        req <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "url"      .= ("https://github.com/o/r.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object [ "kind" .= ("pat" :: T.Text), "vault_key" .= ("k" :: T.Text) ]
            ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "POST /api/repos with a bad id (slash) returns 400" $
      withSystemTempDirectory "seal-repos" $ \tmp -> do
        deps <- mkRepoApp tmp
        let app = apiApp deps
        req <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"       .= ("bad/id" :: T.Text)
            , "url"      .= ("https://github.com/o/r.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object [ "kind" .= ("pat" :: T.Text), "vault_key" .= ("k" :: T.Text) ]
            ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "POST /api/repos with an empty url returns 400" $
      withSystemTempDirectory "seal-repos" $ \tmp -> do
        deps <- mkRepoApp tmp
        let app = apiApp deps
        req <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"       .= ("r2" :: T.Text)
            , "url"      .= ("" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object [ "kind" .= ("pat" :: T.Text), "vault_key" .= ("k" :: T.Text) ]
            ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "POST /api/repos with a malformed url (not SSH/HTTPS) returns 400" $
      withSystemTempDirectory "seal-repos" $ \tmp -> do
        deps <- mkRepoApp tmp
        let app = apiApp deps
        req <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"       .= ("r3" :: T.Text)
            , "url"      .= ("not-a-url" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object [ "kind" .= ("pat" :: T.Text), "vault_key" .= ("k" :: T.Text) ]
            ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "POST /api/repos with a disallowed host returns 400" $
      withSystemTempDirectory "seal-repos" $ \tmp -> do
        deps <- mkRepoApp tmp
        let app = apiApp deps
        req <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"       .= ("r4" :: T.Text)
            , "url"      .= ("git@evil.com:owner/repo.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object [ "kind" .= ("pat" :: T.Text), "vault_key" .= ("k" :: T.Text) ]
            ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "POST /api/repos with an unknown credential.kind returns 400" $
      withSystemTempDirectory "seal-repos" $ \tmp -> do
        deps <- mkRepoApp tmp
        let app = apiApp deps
        req <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"       .= ("r5" :: T.Text)
            , "url"      .= ("https://github.com/o/r.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object [ "kind" .= ("magic" :: T.Text), "vault_key" .= ("k" :: T.Text) ]
            ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "POST /api/repos with machine_user but no username returns 400" $
      withSystemTempDirectory "seal-repos" $ \tmp -> do
        deps <- mkRepoApp tmp
        let app = apiApp deps
        req <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"       .= ("r6" :: T.Text)
            , "url"      .= ("https://github.com/o/r.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object
                [ "kind" .= ("machine_user" :: T.Text), "vault_key" .= ("k" :: T.Text) ]
            ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "PUT /api/repos/:id on a missing repo returns 404" $
      withSystemTempDirectory "seal-repos" $ \tmp -> do
        deps <- mkRepoApp tmp
        let app = apiApp deps
        req <- testPut ["api", "repos", "ghost"]
          (A.encode (A.object
            [ "url"      .= ("https://github.com/o/ghost.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object [ "kind" .= ("pat" :: T.Text), "vault_key" .= ("k" :: T.Text) ]
            ]))
        status <- runAppStatus app req
        status `shouldBe` 404

    it "PUT /api/repos/:id updates an existing repo (200 + updated descriptor)" $
      withSystemTempDirectory "seal-repos" $ \tmp -> do
        deps <- mkRepoApp tmp
        let app = apiApp deps
        createReq <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"       .= ("putr" :: T.Text)
            , "url"      .= ("https://github.com/o/putr.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object [ "kind" .= ("pat" :: T.Text), "vault_key" .= ("k" :: T.Text) ]
            ]))
        (createSt, _) <- runAppBody app createReq
        createSt `shouldBe` 201
        putReq <- testPut ["api", "repos", "putr"]
          (A.encode (A.object
            [ "url"      .= ("https://github.com/o/putr-v2.git" :: T.Text)
            , "vcs_kind" .= ("github" :: T.Text)
            , "credential" .= A.object [ "kind" .= ("deploy_key" :: T.Text), "vault_key" .= ("dk" :: T.Text) ]
            ]))
        (st, body) <- runAppBody app putReq
        st `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "id" o `shouldBe` Just (A.String "putr")
            lookupK "url" o `shouldBe` Just (A.String "https://github.com/o/putr-v2.git")
            lookupK "vcs_kind" o `shouldBe` Just (A.String "github")
            case lookupK "credential" o of
              Just (A.Object co) -> lookupK "kind" co `shouldBe` Just (A.String "deploy_key")
              _ -> expectationFailure "expected credential object"
          _ -> expectationFailure "expected JSON object for PUT repo"

    it "PUT /api/repos/:id preserves deploy_key_public + keyfile_path from the existing entry" $
      withSystemTempDirectory "seal-repos" $ \tmp -> do
        -- Regression: handleRepoUpdate parsed a fresh SourceRepo from the
        -- PUT body with srDeployKeyPublic=Nothing, srKeyfilePath=Nothing,
        -- then upsertRepo replaced the entry — wiping the deploy-key state
        -- even though the keyfile still existed on disk. The frontend
        -- triggers this when, after creating a deploy-key repo, the user
        -- clicks Save in the (now-edit) form.
        keygenExe <- findExecutable "ssh-keygen"
        case keygenExe of
          Nothing -> pendingWith "ssh-keygen not available in this environment"
          Just _  -> pure ()
        vault <- makeFakeVaultRuntime []
        let paths = fakePaths { spState = tmp }
            mkDeps = do
              tabsH <- newTabsHandle
              reg   <- newHarnessRegistry
              adb   <- noneBackend
              skills <- Skill.noneBackend
              activeRef <- newIORef fakeMeta
              uiState <- newUiStateHandle paths
              repoRegH <- mkRepoRegistryHandle (tmp </> "repos.toml")
              let sr = SessionRuntime { srPaths = paths, srConfigPath = "", srActive = activeRef }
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
                , adVault            = vault, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps
                , adPaths            = paths
                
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
        deps <- mkDeps
        let app = apiApp deps
        -- Create a deploy-key repo with generate_key=true.
        createReq <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"           .= ("dkr" :: T.Text)
            , "url"          .= ("git@github.com:owner/dkr.git" :: T.Text)
            , "vcs_kind"     .= ("git" :: T.Text)
            , "generate_key" .= True
            , "credential"   .= A.object
                [ "kind"      .= ("deploy_key" :: T.Text)
                , "vault_key" .= ("seal-deploy-key-passphrase:dkr" :: T.Text)
                ]
            ]))
        (createSt, createBody) <- runAppBody app createReq
        createSt `shouldBe` 201
        let initialPub = case A.decode createBody :: Maybe A.Value of
              Just (A.Object o) -> case lookupK "deploy_key_public" o of
                Just (A.String pk) -> Just pk
                _ -> Nothing
              _ -> Nothing
        case initialPub of
          Nothing -> expectationFailure "expected deploy_key_public after create"
          Just _  -> pure ()
        -- PUT a body the way the frontend's edit-mode Save does: NO
        -- deploy_key_public, NO keyfile_path, NO generate_key.
        putReq <- testPut ["api", "repos", "dkr"]
          (A.encode (A.object
            [ "url"      .= ("git@github.com:owner/dkr.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object
                [ "kind"      .= ("deploy_key" :: T.Text)
                , "vault_key" .= ("seal-deploy-key-passphrase:dkr" :: T.Text)
                ]
            ]))
        (putSt, putBody) <- runAppBody app putReq
        putSt `shouldBe` 200
        -- The deploy_key_public + keyfile_path must survive the PUT.
        case A.decode putBody :: Maybe A.Value of
          Just (A.Object o) -> do
            case lookupK "deploy_key_public" o of
              Just (A.String pk) -> pk `shouldBe` fromJust initialPub
              _ -> expectationFailure "deploy_key_public was wiped by PUT"
            case lookupK "keyfile_path" o of
              Just (A.String _) -> pure ()
              _ -> expectationFailure "keyfile_path was wiped by PUT"
          _ -> expectationFailure "expected JSON object after PUT"
        -- And the registry (GET) must still carry the fields.
        (_, getBody) <- runAppBody app (testRequest methodGet ["api", "repos", "dkr"])
        case A.decode getBody :: Maybe A.Value of
          Just (A.Object o) -> case lookupK "deploy_key_public" o of
            Just (A.String pk) -> pk `shouldBe` fromJust initialPub
            _ -> expectationFailure "deploy_key_public missing from GET after PUT"
          _ -> expectationFailure "expected JSON object for GET after PUT"

    it "DELETE /api/repos/:id returns 204 and is idempotent" $
      withSystemTempDirectory "seal-repos" $ \tmp -> do
        deps <- mkRepoApp tmp
        let app = apiApp deps
        createReq <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"       .= ("delr" :: T.Text)
            , "url"      .= ("https://github.com/o/delr.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object [ "kind" .= ("pat" :: T.Text), "vault_key" .= ("k" :: T.Text) ]
            ]))
        (createSt, _) <- runAppBody app createReq
        createSt `shouldBe` 201
        delReq1 <- testDelete ["api", "repos", "delr"]
        st1 <- runAppStatus app delReq1
        st1 `shouldBe` 204
        -- GET → 404.
        (_, body) <- runAppBody app (testRequest methodGet ["api", "repos", "delr"])
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> lookupK "error" o `shouldSatisfy` isJust
          _ -> expectationFailure "expected 404 object after delete"
        -- Delete again → still 204 (idempotent).
        delReq2 <- testDelete ["api", "repos", "delr"]
        st2 <- runAppStatus app delReq2
        st2 `shouldBe` 204

    it "DELETE /api/repos/:id with a malformed id returns 400" $
      withSystemTempDirectory "seal-repos" $ \tmp -> do
        deps <- mkRepoApp tmp
        let app = apiApp deps
        req <- testDelete ["api", "repos", "bad/id"]
        status <- runAppStatus app req
        status `shouldBe` 400

    it "GET /api/repos/:id with a malformed id returns 400" $
      withSystemTempDirectory "seal-repos" $ \tmp -> do
        deps <- mkRepoApp tmp
        let app = apiApp deps
        (_, body) <- runAppBody app (testRequest methodGet ["api", "repos", "bad/id"])
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> lookupK "error" o `shouldSatisfy` isJust
          _ -> expectationFailure "expected 400 error object"

    it "never leaks a secret value in the repo descriptor (vault_key is a NAME)" $
      withSystemTempDirectory "seal-repos" $ \tmp -> do
        deps <- mkRepoApp tmp
        let app = apiApp deps
            secretValue = "ghp_SUPERSECRET_never_in_response_12345"
        -- POST a repo whose vault_key is a known name; the registry never
        -- stores the secret VALUE, so no response field should match it.
        createReq <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"       .= ("sec" :: T.Text)
            , "url"      .= ("https://github.com/o/sec.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object
                [ "kind" .= ("machine_user" :: T.Text)
                , "vault_key" .= ("github_token" :: T.Text)
                , "username" .= ("bot-account" :: T.Text)
                ]
            ]))
        (st, body) <- runAppBody app createReq
        st `shouldBe` 201
        let bodyText = T.pack (BC.unpack (BL.toStrict body))
        -- The secret value must not appear anywhere in the response.
        secretValue `T.isInfixOf` bodyText `shouldBe` False
        -- The credential object carries the vault key NAME + username, and
        -- has NO token/value/secret/password field.
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> case lookupK "credential" o of
            Just (A.Object co) -> do
              lookupK "vault_key" co `shouldBe` Just (A.String "github_token")
              lookupK "username" co `shouldBe` Just (A.String "bot-account")
              lookupK "token" co `shouldBe` Nothing
              lookupK "value" co `shouldBe` Nothing
              lookupK "secret" co `shouldBe` Nothing
              lookupK "password" co `shouldBe` Nothing
            _ -> expectationFailure "expected credential object"
          _ -> expectationFailure "expected JSON object"
        -- GET the list and the single repo — same guard.
        (_, listBody) <- runAppBody app (testRequest methodGet ["api", "repos"])
        let listText = T.pack (BC.unpack (BL.toStrict listBody))
        secretValue `T.isInfixOf` listText `shouldBe` False
        (_, oneBody) <- runAppBody app (testRequest methodGet ["api", "repos", "sec"])
        let oneText = T.pack (BC.unpack (BL.toStrict oneBody))
        secretValue `T.isInfixOf` oneText `shouldBe` False

    it "POST /api/repos with generate_key=true twice (re-register deploy-key repo) overwrites the keyfile without ssh-keygen prompting" $
      withSystemTempDirectory "seal-repos" $ \tmp -> do
        -- ssh-keygen prompts "Overwrite (y/n)?" interactively when the
        -- keyfile already exists; the server pipes empty stdin, so ssh-keygen
        -- exits 1 and the POST returns 500. The handler must remove the
        -- existing keyfile + .pub before invoking ssh-keygen.
        keygenExe <- findExecutable "ssh-keygen"
        case keygenExe of
          Nothing -> pendingWith "ssh-keygen not available in this environment"
          Just _  -> pure ()
        -- An UNLOCKED in-memory vault (deploy-key generation writes the
        -- passphrase via vhPut) + real adPaths pointing at the tmp dir so
        -- repoKeysDir resolves to a writable location.
        vault <- makeFakeVaultRuntime []
        let paths = fakePaths { spState = tmp }
            mkDeps = do
              tabsH <- newTabsHandle
              reg   <- newHarnessRegistry
              adb   <- noneBackend
              skills <- Skill.noneBackend
              activeRef <- newIORef fakeMeta
              uiState <- newUiStateHandle paths
              repoRegH <- mkRepoRegistryHandle (tmp </> "repos.toml")
              let sr = SessionRuntime { srPaths = paths, srConfigPath = "", srActive = activeRef }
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
                , adVault            = vault, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps
                , adPaths            = paths
                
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
        deps <- mkDeps
        let app = apiApp deps
        let postRepo = testPost ["api", "repos"]
              (A.encode (A.object
                [ "id"           .= ("dkr" :: T.Text)
                , "url"          .= ("git@github.com:owner/dkr.git" :: T.Text)
                , "vcs_kind"     .= ("git" :: T.Text)
                , "generate_key" .= True
                , "credential"   .= A.object
                    [ "kind"      .= ("deploy_key" :: T.Text)
                    , "vault_key" .= ("seal-deploy-key-passphrase:dkr" :: T.Text)
                    ]
                ]))
        -- First POST → 201 with a public key.
        req1 <- postRepo
        (st1, body1) <- runAppBody app req1
        st1 `shouldBe` 201
        case A.decode body1 :: Maybe A.Value of
          Just (A.Object o) ->
            case lookupK "deploy_key_public" o of
              Just (A.String pk) -> T.length pk `shouldSatisfy` (> 0)
              _ -> expectationFailure "expected deploy_key_public string after first POST"
          _ -> expectationFailure "expected JSON object after first POST"
        -- The encrypted keyfile + .pub must exist on disk.
        let keyfile = tmp </> "repos" </> "keys" </> "dkr"
        doesFileExist keyfile      `shouldReturn` True
        doesFileExist (keyfile <> ".pub") `shouldReturn` True
        -- Second POST (re-register, same id) → must NOT 500. Before the fix
        -- ssh-keygen prompted "Overwrite (y/n)?", read EOF, exited 1.
        req2 <- postRepo
        (st2, body2) <- runAppBody app req2
        st2 `shouldBe` 201
        case A.decode body2 :: Maybe A.Value of
          Just (A.Object o) ->
            case lookupK "deploy_key_public" o of
              Just (A.String pk) -> T.length pk `shouldSatisfy` (> 0)
              _ -> expectationFailure "expected deploy_key_public string after second POST"
          _ -> expectationFailure "expected JSON object after second POST"

    it "GET /api/repos surfaces a corrupt repos.toml as 500 (NOT empty 200)" $ do
      -- Build an ApiDeps whose adRepoRegistry returns Left on rrhList
      -- (simulating a corrupt repos.toml). The handler must propagate the
      -- error as 500, not silently return [].
      tabsH <- newTabsHandle
      reg   <- newHarnessRegistry
      adb   <- noneBackend
      skills <- Skill.noneBackend
      activeRef <- newIORef fakeMeta
      uiState <- newUiStateHandle mkPaths
      corruptH <- mkCorruptRepoRegistryHandle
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
            , adRepoRegistry     = corruptH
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
      (status, body) <- runAppBody app (testRequest methodGet ["api", "repos"])
      status `shouldBe` 500
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "error" o `shouldSatisfy` isJust
        _ -> expectationFailure "expected a 500 error JSON object"
