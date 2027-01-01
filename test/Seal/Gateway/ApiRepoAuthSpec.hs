{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiRepoAuthSpec (spec) where

import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Text qualified as T
import Network.HTTP.Types (methodGet)
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Seal.Agent.Def.Backend (noneBackend)
import Seal.Config.Paths (SealPaths (..))
import Seal.Config.Security (defaultSecurityConfig)
import Seal.Gateway.API
import Seal.Gateway.Setup (stubSetupDeps)
import Seal.Gateway.Stream (StreamHealth (..), gatewayFeatures)
import Seal.Git.Repo (openConfigRepo)
import Seal.Harness.Registry (newHarnessRegistry)
import Seal.Providers.Registry (knownProviders)
import Seal.Security.Adoption (ConsentChannel (..))
import Seal.Security.Vault (VaultHandle (..))
import Seal.Security.Vault.Age (VaultError (..))
import Seal.TestHelpers.FakeVault (makeFakeVaultRuntime, makeLockedVaultRuntime)
import Seal.Session.Store (SessionRuntime (..))
import Seal.TestHelpers.ApiTestHarness (noOllamaReadiness)
import Seal.Tools.Exec.FileExplorer (mkFailClosedFileExplorer)
import qualified Seal.Skills.Backend as Skill (noneBackend)
import Seal.SourceControl.Registry (RepoRegistryHandle (..), mkRepoRegistryHandle)
import Seal.Command.Tab (noTabCloseNotifier)
import Seal.Tabs (newTabsHandle)
import Seal.Vault.Commands (VaultRuntime (..))
import Seal.Web.UiState (newUiStateHandle)
import Seal.Gateway.ApiFixtures

spec :: Spec
spec = do

  -- ── PAT token ingestion (WU-A) ────────────────────────────────────────
  -- ── PAT token ingestion (WU-A) ────────────────────────────────────────
  -- The `token` field: a top-level, write-only request field. When present
  -- and the credential is PAT/MachineUser, the server `vhPut`s it into the
  -- vault before upserting the repo descriptor (which carries only the vault
  -- key NAME). The token never appears in repos.toml, the response, or logs.
  describe "PAT token ingestion (WU-A)" $ do
    -- Build ApiDeps with an UNLOCKED in-memory vault + a real repos.toml in
    -- a per-test temp dir (so POSTed repos persist and the vault handle is
    -- queryable). Mirrors the deploy-key test's mkDeps.
    let mkVaultApp :: VaultRuntime -> FilePath -> IO ApiDeps
        mkVaultApp vr tmp = do
          tabsH <- newTabsHandle
          reg   <- newHarnessRegistry
          adb   <- noneBackend
          skills <- Skill.noneBackend
          activeRef <- newIORef fakeMeta
          let paths = fakePaths { spState = tmp }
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
            , adVault            = vr, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps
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

    it "POST /api/repos with token: \"xyz\" + PAT → 201; vault has xyz; repos.toml has no xyz; response has no xyz" $
      withSystemTempDirectory "seal-pat" $ \tmp -> do
        vr <- makeFakeVaultRuntime []
        deps <- mkVaultApp vr tmp
        let app = apiApp deps
        req <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"       .= ("patrepo" :: T.Text)
            , "url"      .= ("git@github.com:owner/patrepo.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object
                [ "kind"      .= ("pat" :: T.Text)
                , "vault_key" .= ("seal-pat-patrepo" :: T.Text)
                ]
            , "token"    .= ("xyz" :: T.Text)
            ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 201
        -- Response has no token value.
        let bodyText = T.pack (BC.unpack (BL.toStrict body))
        "xyz" `T.isInfixOf` bodyText `shouldBe` False
        -- Vault has the token under the key.
        mh <- readIORef (vrHandleRef vr)
        case mh of
          Just vh -> vhGet vh "seal-pat-patrepo" `shouldReturn` Right "xyz"
          Nothing -> expectationFailure "vault handle missing"
        -- repos.toml has no token value.
        tomlExists <- doesFileExist (tmp </> "repos.toml")
        tomlExists `shouldBe` True
        tomlBytes <- BL.readFile (tmp </> "repos.toml")
        let tomlText = T.pack (BC.unpack (BL.toStrict tomlBytes))
        "xyz" `T.isInfixOf` tomlText `shouldBe` False

    it "POST /api/repos with token + vault locked → 500 \"vault locked\"" $
      withSystemTempDirectory "seal-pat" $ \tmp -> do
        vr <- makeLockedVaultRuntime
        deps <- mkVaultApp vr tmp
        let app = apiApp deps
        req <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"       .= ("patlocked" :: T.Text)
            , "url"      .= ("git@github.com:owner/patlocked.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object
                [ "kind"      .= ("pat" :: T.Text)
                , "vault_key" .= ("seal-pat-patlocked" :: T.Text)
                ]
            , "token"    .= ("xyz" :: T.Text)
            ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 500
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> case lookupK "error" o of
            Just (A.String e) -> "vault locked" `T.isInfixOf` e `shouldBe` True
            _ -> expectationFailure "expected error string"
          _ -> expectationFailure "expected error JSON object"
        bodyCode body `shouldBe` Just "vault_locked"

    it "POST /api/repos with token + deploy_key → 400 \"token is only valid for pat/machine_user\"" $
      withSystemTempDirectory "seal-pat" $ \tmp -> do
        vr <- makeFakeVaultRuntime []
        deps <- mkVaultApp vr tmp
        let app = apiApp deps
        req <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"       .= ("dkrepo" :: T.Text)
            , "url"      .= ("git@github.com:owner/dkrepo.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object
                [ "kind"      .= ("deploy_key" :: T.Text)
                , "vault_key" .= ("seal-dk-dkrepo" :: T.Text)
                ]
            , "token"    .= ("xyz" :: T.Text)
            ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 400
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> case lookupK "error" o of
            Just (A.String e) -> "token is only valid for pat/machine_user" `T.isInfixOf` e `shouldBe` True
            _ -> expectationFailure "expected error string"
          _ -> expectationFailure "expected error JSON object"

    it "PUT /api/repos/:id with token (same kind) → vault overwritten (rotation)" $
      withSystemTempDirectory "seal-pat" $ \tmp -> do
        vr <- makeFakeVaultRuntime [("seal-pat-rot", "xyz")]
        deps <- mkVaultApp vr tmp
        let app = apiApp deps
        -- Create the repo first (no token — vault pre-seeded).
        createReq <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"       .= ("rot" :: T.Text)
            , "url"      .= ("git@github.com:owner/rot.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object
                [ "kind"      .= ("pat" :: T.Text)
                , "vault_key" .= ("seal-pat-rot" :: T.Text)
                ]
            ]))
        (createSt, _) <- runAppBody app createReq
        createSt `shouldBe` 201
        -- Rotate the token via PUT (same credential kind).
        putReq <- testPut ["api", "repos", "rot"]
          (A.encode (A.object
            [ "url"      .= ("git@github.com:owner/rot.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object
                [ "kind"      .= ("pat" :: T.Text)
                , "vault_key" .= ("seal-pat-rot" :: T.Text)
                ]
            , "token"    .= ("abc" :: T.Text)
            ]))
        (st, _) <- runAppBody app putReq
        st `shouldBe` 200
        -- Vault now has "abc" (overwritten).
        mh <- readIORef (vrHandleRef vr)
        case mh of
          Just vh -> vhGet vh "seal-pat-rot" `shouldReturn` Right "abc"
          Nothing -> expectationFailure "vault handle missing"

    it "PUT /api/repos/:id without token (same kind) → vault unchanged" $
      withSystemTempDirectory "seal-pat" $ \tmp -> do
        vr <- makeFakeVaultRuntime [("seal-pat-keep", "xyz")]
        deps <- mkVaultApp vr tmp
        let app = apiApp deps
        createReq <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"       .= ("keep" :: T.Text)
            , "url"      .= ("git@github.com:owner/keep.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object
                [ "kind"      .= ("pat" :: T.Text)
                , "vault_key" .= ("seal-pat-keep" :: T.Text)
                ]
            ]))
        (createSt, _) <- runAppBody app createReq
        createSt `shouldBe` 201
        -- PUT without a token (same kind) — vault must be untouched.
        putReq <- testPut ["api", "repos", "keep"]
          (A.encode (A.object
            [ "url"      .= ("git@github.com:owner/keep.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object
                [ "kind"      .= ("pat" :: T.Text)
                , "vault_key" .= ("seal-pat-keep" :: T.Text)
                ]
            ]))
        (st, _) <- runAppBody app putReq
        st `shouldBe` 200
        mh <- readIORef (vrHandleRef vr)
        case mh of
          Just vh -> vhGet vh "seal-pat-keep" `shouldReturn` Right "xyz"
          Nothing -> expectationFailure "vault handle missing"

    it "PUT /api/repos/:id changing kind PAT→MachineUser WITH token → old key vhDelete'd, new key populated" $
      withSystemTempDirectory "seal-pat" $ \tmp -> do
        vr <- makeFakeVaultRuntime [("seal-pat-chg", "xyz")]
        deps <- mkVaultApp vr tmp
        let app = apiApp deps
        createReq <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"       .= ("chg" :: T.Text)
            , "url"      .= ("git@github.com:owner/chg.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object
                [ "kind"      .= ("pat" :: T.Text)
                , "vault_key" .= ("seal-pat-chg" :: T.Text)
                ]
            ]))
        (createSt, _) <- runAppBody app createReq
        createSt `shouldBe` 201
        -- Change kind PAT → MachineUser, supplying a token.
        putReq <- testPut ["api", "repos", "chg"]
          (A.encode (A.object
            [ "url"      .= ("git@github.com:owner/chg.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object
                [ "kind"      .= ("machine_user" :: T.Text)
                , "vault_key" .= ("seal-machine_user-chg" :: T.Text)
                , "username"  .= ("bot-account" :: T.Text)
                ]
            , "token"    .= ("abc" :: T.Text)
            ]))
        (st, _) <- runAppBody app putReq
        st `shouldBe` 200
        -- Old key deleted, new key has the token.
        mh <- readIORef (vrHandleRef vr)
        case mh of
          Just vh -> do
            rOld <- vhGet vh "seal-pat-chg"
            case rOld of
              Left _  -> pure ()
              Right _ -> expectationFailure "old vault key should have been deleted"
            vhGet vh "seal-machine_user-chg" `shouldReturn` Right "abc"
          Nothing -> expectationFailure "vault handle missing"

    it "PUT /api/repos/:id changing sign-in keeps a stored secret the repository only used (not one Seal named for it)" $
      withSystemTempDirectory "seal-pat" $ \tmp -> do
        vr <- makeFakeVaultRuntime [("GH_PAT", "shared")]
        deps <- mkVaultApp vr tmp
        let app = apiApp deps
        createReq <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"       .= ("shr" :: T.Text)
            , "url"      .= ("https://github.com/owner/shr.git" :: T.Text)
            , "vcs_kind" .= ("github" :: T.Text)
            , "credential" .= A.object
                [ "kind"      .= ("pat" :: T.Text)
                , "vault_key" .= ("GH_PAT" :: T.Text)
                ]
            ]))
        (createSt, _) <- runAppBody app createReq
        createSt `shouldBe` 201
        putReq <- testPut ["api", "repos", "shr"]
          (A.encode (A.object
            [ "url"      .= ("https://github.com/owner/shr.git" :: T.Text)
            , "vcs_kind" .= ("github" :: T.Text)
            , "credential" .= A.object
                [ "kind"      .= ("machine_user" :: T.Text)
                , "vault_key" .= ("seal-machine_user-shr" :: T.Text)
                , "username"  .= ("bot-account" :: T.Text)
                ]
            , "token"    .= ("abc" :: T.Text)
            ]))
        (st, _) <- runAppBody app putReq
        st `shouldBe` 200
        mh <- readIORef (vrHandleRef vr)
        case mh of
          Just vh -> do
            vhGet vh "GH_PAT" `shouldReturn` Right "shared"
            vhGet vh "seal-machine_user-shr" `shouldReturn` Right "abc"
          Nothing -> expectationFailure "vault handle missing"

    describe "a sign-in change that fails partway" $ do
      -- The repository starts with a PAT stored under its own key; the
      -- change moves it to a machine user with a new token under a new key.
      -- Each write is failed in turn: the repository must keep a sign-in
      -- whose secret is still in the vault.
      let changeBody = A.encode (A.object
            [ "url"      .= ("git@github.com:owner/swap.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object
                [ "kind"      .= ("machine_user" :: T.Text)
                , "vault_key" .= ("seal-machine_user-swap" :: T.Text)
                , "username"  .= ("bot-account" :: T.Text)
                ]
            , "token"    .= ("new-token" :: T.Text)
            ])
          -- Make the repository, then run the change with the vault handle
          -- and registry adjusted; answers the status and, for the
          -- repository's sign-in afterwards, its vault key and that key's secret.
          change adjustVault adjustRegistry = withSystemTempDirectory "seal-swap" $ \tmp -> do
            vr <- makeFakeVaultRuntime [("seal-pat-swap", "old-token")]
            deps <- mkVaultApp vr tmp
            createReq <- testPost ["api", "repos"] (A.encode (A.object
              [ "id"       .= ("swap" :: T.Text)
              , "url"      .= ("git@github.com:owner/swap.git" :: T.Text)
              , "vcs_kind" .= ("git" :: T.Text)
              , "credential" .= A.object [ "kind" .= ("pat" :: T.Text), "vault_key" .= ("seal-pat-swap" :: T.Text) ]
              ]))
            (createSt, _) <- runAppBody (apiApp deps) createReq
            createSt `shouldBe` 201
            vh <- maybe (fail "vault handle missing") pure =<< readIORef (vrHandleRef vr)
            writeIORef (vrHandleRef vr) (Just (adjustVault vh))
            putReq <- testPut ["api", "repos", "swap"] changeBody
            (st, _) <- runAppBody (apiApp deps { adRepoRegistry = adjustRegistry (adRepoRegistry deps) }) putReq
            (_, stored) <- runAppBody (apiApp deps) (testRequest methodGet ["api", "repos", "swap"])
            let key = case lookupK "credential" (replyObject stored) of
                  Just (A.Object c) -> textAt "vault_key" c
                  _ -> Nothing
            secret <- maybe (pure (Left (VaultKeyNotFound ""))) (vhGet vh) key
            pure (st, key, secret)
          refuse :: Either VaultError a
          refuse = Left (VaultBackendError "refused for the test")

      it "is listed among the server's features as repo-signin-safe" $
        gatewayFeatures `shouldContain` ["repo-signin-safe"]

      it "the new secret can't be saved: the old sign-in stays" $ do
        (st, key, secret) <- change (\vh -> vh { vhPut = \_ _ -> pure refuse }) id
        st `shouldBe` 500
        key `shouldBe` Just "seal-pat-swap"
        secret `shouldBe` Right "old-token"

      it "the list can't be saved: the old sign-in stays" $ do
        (st, key, secret) <- change id (\h -> h { rrhMutate = \_ -> pure (Left "disk full") })
        st `shouldBe` 500
        key `shouldBe` Just "seal-pat-swap"
        secret `shouldBe` Right "old-token"

      it "the old secret can't be removed: the new sign-in works" $ do
        (st, key, secret) <- change (\vh -> vh { vhDelete = \_ -> pure refuse }) id
        st `shouldBe` 200
        key `shouldBe` Just "seal-machine_user-swap"
        secret `shouldBe` Right "new-token"

      it "nothing fails: the new sign-in works and the old secret is gone" $ do
        (st, key, secret) <- change id id
        st `shouldBe` 200
        key `shouldBe` Just "seal-machine_user-swap"
        secret `shouldBe` Right "new-token"

    it "PUT /api/repos/:id changing kind WITHOUT token → 400" $
      withSystemTempDirectory "seal-pat" $ \tmp -> do
        vr <- makeFakeVaultRuntime [("seal-pat-chg2", "xyz")]
        deps <- mkVaultApp vr tmp
        let app = apiApp deps
        createReq <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"       .= ("chg2" :: T.Text)
            , "url"      .= ("git@github.com:owner/chg2.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object
                [ "kind"      .= ("pat" :: T.Text)
                , "vault_key" .= ("seal-pat-chg2" :: T.Text)
                ]
            ]))
        (createSt, _) <- runAppBody app createReq
        createSt `shouldBe` 201
        -- Change kind PAT → MachineUser, NO token → 400.
        putReq <- testPut ["api", "repos", "chg2"]
          (A.encode (A.object
            [ "url"      .= ("git@github.com:owner/chg2.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object
                [ "kind"      .= ("machine_user" :: T.Text)
                , "vault_key" .= ("seal-machine_user-chg2" :: T.Text)
                , "username"  .= ("bot-account" :: T.Text)
                ]
            ]))
        (status, body) <- runAppBody app putReq
        status `shouldBe` 400
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> case lookupK "error" o of
            Just (A.String e) -> "no token supplied" `T.isInfixOf` e `shouldBe` True
            _ -> expectationFailure "expected error string"
          _ -> expectationFailure "expected error JSON object"

    it "PUT /api/repos/:id changing only the bot account keeps the stored token" $
      withSystemTempDirectory "seal-pat" $ \tmp -> do
        vr <- makeFakeVaultRuntime [("seal-machine_user-bot", "kept-token")]
        deps <- mkVaultApp vr tmp
        let app = apiApp deps
            body user = A.encode (A.object
              [ "url"      .= ("https://github.com/owner/bot.git" :: T.Text)
              , "vcs_kind" .= ("git" :: T.Text)
              , "credential" .= A.object
                  [ "kind"      .= ("machine_user" :: T.Text)
                  , "vault_key" .= ("seal-machine_user-bot" :: T.Text)
                  , "username"  .= (user :: T.Text)
                  ]
              ])
        createReq <- testPost ["api", "repos"] (A.encode (A.object
          [ "id" .= ("bot" :: T.Text), "url" .= ("https://github.com/owner/bot.git" :: T.Text)
          , "vcs_kind" .= ("git" :: T.Text)
          , "credential" .= A.object
              [ "kind" .= ("machine_user" :: T.Text), "vault_key" .= ("seal-machine_user-bot" :: T.Text)
              , "username" .= ("old-bot" :: T.Text) ]
          ]))
        (createSt, _) <- runAppBody app createReq
        createSt `shouldBe` 201
        putReq <- testPut ["api", "repos", "bot"] (body "new-bot")
        (status, putBody) <- runAppBody app putReq
        status `shouldBe` 200
        case A.decode putBody :: Maybe A.Value of
          Just (A.Object o) -> case lookupK "credential" o of
            Just (A.Object c) -> lookupK "username" c `shouldBe` Just (A.String "new-bot")
            _ -> expectationFailure "expected a credential object"
          _ -> expectationFailure "expected JSON object for PUT"
        mh <- readIORef (vrHandleRef vr)
        case mh of
          Nothing -> expectationFailure "expected an open vault"
          Just vh -> vhGet vh "seal-machine_user-bot" `shouldReturn` Right "kept-token"

    it "PUT /api/repos/:id response body never contains the token value" $
      withSystemTempDirectory "seal-pat" $ \tmp -> do
        vr <- makeFakeVaultRuntime [("seal-pat-resp", "xyz")]
        deps <- mkVaultApp vr tmp
        let app = apiApp deps
        createReq <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"       .= ("resp" :: T.Text)
            , "url"      .= ("git@github.com:owner/resp.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object
                [ "kind"      .= ("pat" :: T.Text)
                , "vault_key" .= ("seal-pat-resp" :: T.Text)
                ]
            ]))
        (createSt, createBody) <- runAppBody app createReq
        createSt `shouldBe` 201
        let createText = T.pack (BC.unpack (BL.toStrict createBody))
        "xyz" `T.isInfixOf` createText `shouldBe` False
        putReq <- testPut ["api", "repos", "resp"]
          (A.encode (A.object
            [ "url"      .= ("git@github.com:owner/resp.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object
                [ "kind"      .= ("pat" :: T.Text)
                , "vault_key" .= ("seal-pat-resp" :: T.Text)
                ]
            , "token"    .= ("abc" :: T.Text)
            ]))
        (putSt, putBody) <- runAppBody app putReq
        putSt `shouldBe` 200
        let putText = T.pack (BC.unpack (BL.toStrict putBody))
        "abc" `T.isInfixOf` putText `shouldBe` False
        -- The 200 body has no top-level `token` field.
        case A.decode putBody :: Maybe A.Value of
          Just (A.Object o) -> lookupK "token" o `shouldBe` Nothing
          _ -> expectationFailure "expected JSON object for PUT"

    it "POST /api/repos with token does not leak the token into gateway logs" $
      withSystemTempDirectory "seal-pat" $ \tmp -> do
        vr <- makeFakeVaultRuntime []
        deps <- mkVaultApp vr tmp
        let app = apiApp deps
        req <- testPost ["api", "repos"]
          (A.encode (A.object
            [ "id"       .= ("logrepo" :: T.Text)
            , "url"      .= ("git@github.com:owner/logrepo.git" :: T.Text)
            , "vcs_kind" .= ("git" :: T.Text)
            , "credential" .= A.object
                [ "kind"      .= ("pat" :: T.Text)
                , "vault_key" .= ("seal-pat-logrepo" :: T.Text)
                ]
            , "token"    .= ("xyz" :: T.Text)
            ]))
        (_, lines_) <- withCaptureGlobalLogger (runAppBody app req)
        let allText = T.unlines lines_
        "xyz" `T.isInfixOf` allText `shouldBe` False
