{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
-- | WU5 tests (plan rev 3, tests 18b–33): the setup routes and handlers.
--
-- These drive the real 'apiApp', so the mutation guard and the dispatch table
-- are exercised for real, over a temp-dir seal home. The provisioning core is
-- injected (keygen + encryptor are seams, the config writer is the production
-- narrow writer), which keeps the suite free of @age-keygen@ except for the one
-- end-to-end case, which is @pendingWith@ when the binaries are absent.
module Seal.Gateway.SetupApiSpec (spec) where

import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Data.Aeson (Value (..))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Base64.URL qualified as B64Url
import Data.ByteString.Builder qualified as BSB
import Data.ByteString.Lazy qualified as BL
import Data.CaseInsensitive (mk)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Control.Monad (forM_, when)
import Data.Maybe (fromMaybe, isJust)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime (..), fromGregorian)
import Network.HTTP.Types
  ( Header, Status, methodGet, methodPost, statusCode )
import Network.Wai
  ( Application, Request, defaultRequest, pathInfo, requestHeaders
  , requestMethod, responseStatus, responseToStream
  , setRequestBodyChunks )
import Network.Wai.Internal (Response (..), ResponseReceived (..))
import System.Directory
  ( createDirectoryIfMissing, doesFileExist, findExecutable, removeFile )
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Data.Text.IO qualified as TIO
import System.IO.Unsafe (unsafePerformIO)
import Test.Hspec

import Seal.Agent.Def.Backend (noneBackend)
import Seal.Command.Tab (noTabCloseNotifier)
import Seal.Config.BootPlan
  ( BootPlan (..) )
import Seal.Config.File
  ( RuntimeConfig (..), updateRuntimeConfig )
import Seal.Config.Paths
  ( SealPaths (..), configFilePath, machinesFilePath, securityFilePath, sshAgentsDir
  , vaultFilePath )
import Seal.Config.Security
  ( CredentialFileConfig (..), SecurityConfig (..), UntrustedExecFileConfig (..)
  , LocalExecutionRefusal (..), WriteMode (..), allowLocalhostFromSecurity
  , defaultSecurityConfig, loadSecurityConfig, restoreUntrustedExecSection
  , saveSecurityConfig, updateAllowLocalhostSection, updateVaultKeySection )
import Seal.Core.Types (ModelId (..), mkSessionId)
import Seal.Gateway.API (ApiDeps (..), apiApp, unreadableSecurityConfig)
import Seal.Gateway.AccessControl
  ( NewAccess (..), accessControlMiddleware, newAccessControlHandle )
import Seal.Gateway.Setup.Build (hardenBuild)
import Seal.Gateway.Setup (SetupDeps (..), stubSetupDeps)
import Seal.Gateway.Health (HealthDeps (..), HealthSources (..), ProviderOutcome (..))
import Seal.Gateway.Stream (StreamHealth (..))
import Seal.Git.Repo (openConfigRepo)
import Seal.Harness.Registry (newHarnessRegistry)
import Seal.Providers.Class (CompletionResponse, KeyCheck (..), Provider (..), SomeProvider (..))
import Seal.Providers.ListedModels (newListedModels)
import Seal.Security.AccessControl (credentialFromFile)
import Seal.Security.Adoption (ConsentChannel (..))
import Seal.Security.Vault
  ( UnlockMode (UnlockOnDemand), VaultConfig (..), VaultHandle (..), openVault )
import Seal.Security.Vault.Age (mkMockEncryptor)
import Seal.Security.WebAuthn.Types (AccessMode (..), Credential)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (SessionRuntime (..))
import Seal.Skills.Backend qualified as Skill (noneBackend)
import Seal.SourceControl.AgentRegistry (mkAgentRegistryHandle)
import Seal.SourceControl.Registry (RepoRegistryHandle (..))
import Seal.SourceControl.Repo (RepoCredential (..), RepoId (..), SourceRepo (..), VcsKind (..))
import Seal.Tabs (newTabsHandle)
import Seal.TestHelpers.FakeVault (makeFakeVault)
import Seal.TestHelpers.ScriptProvider (ScriptProvider (..))
import Seal.TestHelpers.ApiTestHarness (noOllamaReadiness)
import Seal.Tools.Exec.Abort (SessionAbortRegistry, newSessionAbortRegistry)
import Seal.Tools.Exec.FileExplorer (mkFailClosedFileExplorer)
import Seal.Vault.Backend (ResolvedKey (..))
import Seal.Vault.Commands (VaultRuntime (..))
import Seal.Vault.Provision
  ( ProvisionDeps (..), ProvisionError (..), SetupEncryptor (..)
  , SetupKeygen (..), defaultProvisionDeps )
import Seal.Web.UiState (newUiStateHandle)
import Seal.Cron.Store (CronStore (..))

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
spec = describe "Seal.Gateway.Setup API" $ do

  describe "origin guard" $
    it "the setup routes are origin-guarded" $
      withHarness defaultHarness $ \h -> do
        getResp <- runApp (hApp h) =<< getReq "/api/setup" [origin "https://evil.example"]
        statusCode (responseStatus getResp) `shouldBe` 403
        postResp <- runApp (hApp h) =<< postJson "/api/setup/vault"
          [origin "https://evil.example"] "{\"backend\":\"local\"}"
        statusCode (responseStatus postResp) `shouldBe` 403
        -- Nothing ran: no vault file, no security.toml.
        doesFileExist (vaultFilePath (hPaths h)) `shouldReturn` False
        doesFileExist (securityFilePath (hPaths h)) `shouldReturn` False

  describe "GET /api/health/checks" $
    it "answers with the checks" $
      withHarness defaultHarness $ \h -> do
        (status, _, body) <- runAppBody (hApp h) =<< getReq "/api/health/checks" []
        statusCode status `shouldBe` 200
        body `shouldSatisfy` hasField "overall"
        body `shouldSatisfy` contains "\"id\":\"vault\""

  describe "GET /api/setup" $ do
    it "returns the documented shape" $
      withHarness defaultHarness $ \h -> do
        (status, hdrs, body) <- runAppBody (hApp h) =<< getReq "/api/setup" []
        statusCode status `shouldBe` 200
        lookup (mk "Cache-Control") hdrs `shouldBe` Just "no-store"
        body `shouldSatisfy` hasField "required_complete"
        body `shouldSatisfy` hasField "steps"
        body `shouldSatisfy` hasField "providers"
        body `shouldSatisfy` contains "\"vault\""
        body `shouldSatisfy` contains "\"provider\""
        -- Path-free: the temp home never appears in a web-readable body.
        body `shouldSatisfy` (not . contains (T.pack (spHome (hPaths h))))

    it "WU-1: reports the machines step and the five local/machine facts" $
      withHarness defaultHarness $ \h -> do
        (status, _, body) <- runAppBody (hApp h) =<< getReq "/api/setup" []
        statusCode status `shouldBe` 200
        body `shouldSatisfy` contains "\"id\":\"machines\""
        body `shouldSatisfy` contains "\"code\":\"no_machines\""
        body `shouldSatisfy` contains "\"machine_count\":0"
        body `shouldSatisfy` contains "\"reached_machines\":0"
        body `shouldSatisfy` contains "\"machines_unreadable\":false"
        body `shouldSatisfy` contains "\"local_execution_recorded\":false"
        body `shouldSatisfy` contains "\"allow_localhost\":true"
        -- The build flag is the build's own answer: true in a
        -- remote-only-untrusted build, false in the default one.
        body `shouldSatisfy` contains
          (if hardenBuild then "\"hardened_build\":true" else "\"hardened_build\":false")

    it "A1: reports the optional repository step, marked not required" $
      withHarness defaultHarness $ \h -> do
        (status, _, body) <- runAppBody (hApp h) =<< getReq "/api/setup" []
        statusCode status `shouldBe` 200
        body `shouldSatisfy` contains "\"id\":\"repository\""
        body `shouldSatisfy` contains "\"code\":\"no_repository\""
        -- Not required: `required_complete` stays driven by the two real steps.
        body `shouldSatisfy` contains "\"required_complete\":false"

    it "A2: one registered repository makes the step ready" $
      withHarness defaultHarness { hcRepos = Right [oneRepo] } $ \h -> do
        (_, _, body) <- runAppBody (hApp h) =<< getReq "/api/setup" []
        body `shouldSatisfy` contains "\"code\":\"repository_set_up\""
        body `shouldSatisfy` contains "\"detail\":\"Set up.\""
        -- Still not required, so still not gating: vault and provider decide.
        body `shouldSatisfy` contains "\"required_complete\":false"

    it "A3: an unreadable registry blocks the row without gating setup" $
      withHarness defaultHarness { hcRepos = Left "repos.toml: line 2" } $ \h -> do
        (status, _, body) <- runAppBody (hApp h) =<< getReq "/api/setup" []
        -- handleSetupState documents itself as "Never fails", and this endpoint
        -- is the gate's own probe.
        statusCode status `shouldBe` 200
        body `shouldSatisfy` contains "\"code\":\"repositories_unreadable\""
        body `shouldSatisfy` contains "\"status\":\"blocked\""
        -- The invariant: required_complete == (vault ready && provider ready),
        -- in R0 exactly as in R2.
        body `shouldSatisfy` contains "\"required_complete\":false"

    -- Item 24: asserted PER CARD BY id, not by whole-body substring. The old
    -- hasBoolField check was a `contains` over the entire body, so
    -- "requires_base_url":true anywhere satisfied it while the per-provider
    -- semantics silently inverted - a paired True/False test passes even if
    -- every card's flag is wrong.
    it "item 24: carries the right requires_base_url/requires_name per card" $
      withHarness defaultHarness $ \h -> do
        (_, _, body) <- runAppBody (hApp h) =<< getReq "/api/setup" []
        let cards = maybe [] cardObjects
                      (A.decodeStrict (BL.toStrict body))
        -- Every known provider is present exactly once.
        map (cardText "id") cards `shouldBe`
          [ "anthropic", "ollama", "ollama-cloud"
          , "openrouter", "openai", "openai-compatible" ]
        -- Only the generic type requires the operator to supply the endpoint
        -- and a unique name. A built-in endpoint means the wizard must not ask.
        forM_ cards $ \c -> do
          let i = cardText "id" c
              wantsBoth = i == "openai-compatible"
          cardBool "requires_base_url" c `shouldBe` wantsBoth
          cardBool "requires_name" c `shouldBe` wantsBoth
        -- Ollama's base URL is optional but must still be OFFERED, so
        -- requires_base_url is False for it while the field renders: the flag
        -- means REQUIRED, not VISIBLE (D7).
        let ollamaCard = [ c | c <- cards, cardText "id" c == "ollama" ]
        length ollamaCard `shouldBe` 1

    it "never 500s on missing or undecodable files" $
      withHarness defaultHarness $ \h -> do
        let bad = "not = [valid toml"
        BS.writeFile (securityFilePath (hPaths h)) (TE.encodeUtf8 bad)
        BS.writeFile (configFilePath (hPaths h)) (TE.encodeUtf8 bad)
        (status, _, body) <- runAppBody (hApp h) =<< getReq "/api/setup" []
        statusCode status `shouldBe` 200
        body `shouldSatisfy` contains "blocked"

  describe "fail-closed on an unreadable security config" $ do

    -- A security config the gateway cannot read must answer as the boot
    -- refusal does — local execution NOT permitted, the registry unresolved —
    -- never the permissive default.
    it "GET /api/machines lists no machine (the registry does not resolve)" $
      withHarness defaultHarness { hcSecurityUnreadable = True } $ \h -> do
        (status, _, body) <- runAppBody (hApp h) =<< getReq "/api/machines" []
        statusCode status `shouldBe` 200
        body `shouldSatisfy` contains "\"machines\":[]"

    -- The sites that take a VALUE (session exec, vaultNotOpen) read through
    -- readSecurityConfigOr, which answers with `local` refused on a failed read:
    -- never the permissive default. A resolved registry from that value has no
    -- `local`, so nothing can be offered or run on this machine.
    it "a failed read yields a config that refuses local execution" $
      withHarness defaultHarness { hcSecurityUnreadable = True } $ \_h -> do
        allowLocalhostFromSecurity unreadableSecurityConfig `shouldBe` False
        -- ...and the default config it is derived from WOULD permit it, so the
        -- assertion above is not vacuous.
        allowLocalhostFromSecurity defaultSecurityConfig `shouldBe` True

  describe "the passkey middleware" $
    it "the setup routes sit behind the passkey middleware" $
      withSystemTempDirectory "seal-setup-mw" $ \dir -> do
        let paths = testPaths dir
        createDirectoryIfMissing True (spConfig paths)
        unconfigured <- newAccessControlHandle paths unconfiguredPlan
        app <- harnessApp defaultHarness paths
        -- AccessUnconfigured: default-deny with the documented error code.
        respU <- runApp (accessControlMiddleware (naHandle unconfigured) app)
          =<< getReq "/api/setup" []
        statusCode (responseStatus respU) `shouldBe` 403
        forM_ ["/api/setup", "/api/setup/vault", "/api/setup/vault/reopen"] $ \path -> do
          r <- runApp (accessControlMiddleware (naHandle unconfigured) app)
                 =<< postJson path [] "{}"
          statusCode (responseStatus r) `shouldBe` 403
        -- AccessPasskey with no session: unauthenticated.
        passkey <- newAccessControlHandle paths passkeyPlan
        respP <- runApp (accessControlMiddleware (naHandle passkey) app)
          =<< getReq "/api/setup" []
        statusCode (responseStatus respP) `shouldBe` 401
        -- ...and reachable once the middleware authorises the caller. (The base
        -- branch admits a passkey session or the per-run service token; the
        -- token is the one a headless test can mint without a WebAuthn
        -- ceremony, and both land on the same decision.)
        respOK <- runApp (accessControlMiddleware (naHandle passkey) app)
          =<< getReq "/api/setup" [bearer (naServiceToken passkey)]
        statusCode (responseStatus respOK) `shouldBe` 200

  describe "POST /api/setup/vault" $ do
    it "local reports AlreadyExists when a key is recorded" $
      withHarness defaultHarness $ \h -> do
        recordKeyIn h Nothing
        resp <- runApp (hApp h) =<< postJson "/api/setup/vault" [] "{\"backend\":\"local\"}"
        statusCode (responseStatus resp) `shouldBe` 409

    it "resume succeeds where local is refused" $
      withHarness defaultHarness $ \h -> do
        recordKeyIn h Nothing
        local <- runApp (hApp h) =<< postJson "/api/setup/vault" [] "{\"backend\":\"local\"}"
        statusCode (responseStatus local) `shouldBe` 409
        resume <- runApp (hApp h) =<< postJson "/api/setup/vault" [] "{\"backend\":\"resume\"}"
        statusCode (responseStatus resume) `shouldBe` 201
        doesFileExist (vaultFilePath (hPaths h)) `shouldReturn` True

    it "maps ProvisionError to status codes" $
      withHarness defaultHarness $ \h -> do
        let post body = runApp (hApp h) =<< postJson "/api/setup/vault" [] body
        unknown <- post "{\"backend\":\"floppy\"}"
        statusCode (responseStatus unknown) `shouldBe` 400
        relative <- post
          "{\"backend\":\"user\",\"recipient\":\"age1qqq\",\"identity_path\":\"rel/keys.txt\"}"
        statusCode (responseStatus relative) `shouldBe` 400
        notJson <- post "not json"
        statusCode (responseStatus notJson) `shouldBe` 400
        -- 409: another setup holds the lock.
        let lockPath = securityFilePath (hPaths h) <> ".lock"
        BS.writeFile lockPath ""
        inProgress <- post "{\"backend\":\"local\"}"
        statusCode (responseStatus inProgress) `shouldBe` 409
        removeIfExists lockPath
        -- 422: the round-trip failed.
        withHarness defaultHarness { hcRoundTripFails = True } $ \h2 -> do
          r <- runApp (hApp h2) =<< postJson "/api/setup/vault" [] "{\"backend\":\"local\"}"
          statusCode (responseStatus r) `shouldBe` 422
        -- 422: the plugin needs a TTY.
        withHarness defaultHarness { hcYubiNeedsTty = True } $ \h3 -> do
          r <- runApp (hApp h3) =<< postJson "/api/setup/vault" [] "{\"backend\":\"yubikey\"}"
          statusCode (responseStatus r) `shouldBe` 422
        -- 500: the config write failed.
        withHarness defaultHarness { hcWriteFails = True } $ \h4 -> do
          r <- runApp (hApp h4) =<< postJson "/api/setup/vault" [] "{\"backend\":\"local\"}"
          statusCode (responseStatus r) `shouldBe` 500

    it "names each failure by its code, beside the unchanged sentence" $ do
      let codeOf cfg body = withHarness cfg $ \h -> do
            (_, _, b) <- runAppBody (hApp h) =<< postJson "/api/setup/vault" [] body
            pure b
          local = "{\"backend\":\"local\"}"
          yubi = "{\"backend\":\"yubikey\"}"
      missing <- codeOf defaultHarness { hcKeygenMissing = True } local
      missing `shouldSatisfy` contains "\"code\":\"age_missing\""
      missing `shouldSatisfy` contains "a required key-generation tool is not installed"
      tty <- codeOf defaultHarness { hcYubiNeedsTty = True } yubi
      tty `shouldSatisfy` contains "\"code\":\"needs_terminal\""
      noAnswer <- codeOf defaultHarness { hcRoundTripFails = True } yubi
      noAnswer `shouldSatisfy` contains "\"code\":\"key_no_answer\""
      badKey <- codeOf defaultHarness { hcRoundTripFails = True } local
      badKey `shouldSatisfy` contains "\"code\":\"key_check_failed\""
      written <- codeOf defaultHarness { hcWriteFails = True } local
      written `shouldSatisfy` contains "\"code\":\"config_write_failed\""
      withHarness defaultHarness $ \h -> do
        recordKeyIn h Nothing
        (_, _, exists) <- runAppBody (hApp h) =<< postJson "/api/setup/vault" [] local
        exists `shouldSatisfy` contains "\"code\":\"vault_exists\""
      withHarness defaultHarness $ \h -> do
        BS.writeFile (securityFilePath (hPaths h) <> ".lock") ""
        (_, _, busy) <- runAppBody (hApp h) =<< postJson "/api/setup/vault" [] local
        busy `shouldSatisfy` contains "\"code\":\"setup_in_progress\""
        busy `shouldNotSatisfy` contains (T.pack (spHome (hPaths h)))

    it "rejects a non-JSON content type" $
      withHarness defaultHarness $ \h -> do
        resp <- runApp (hApp h) =<< postWith "/api/setup/vault"
          [(mk "Content-Type", "text/plain")] "{\"backend\":\"local\"}"
        statusCode (responseStatus resp) `shouldBe` 415

    it "a setup body over the cap is rejected" $
      withHarness defaultHarness $ \h -> do
        resp <- runApp (hApp h) =<< postWith "/api/setup/vault"
          [(mk "Content-Type", "application/json")]
          ("{\"backend\":\"local\",\"pad\":\"" <> BS.replicate 9000 97 <> "\"}")
        statusCode (responseStatus resp) `shouldBe` 413

    it "the yubikey TTY path returns a runnable hint" $
      withHarness defaultHarness { hcYubiNeedsTty = True } $ \h -> do
        (status, _, body) <- runAppBody (hApp h)
          =<< postJson "/api/setup/vault" [] "{\"backend\":\"yubikey\"}"
        statusCode status `shouldBe` 422
        body `shouldSatisfy` contains "hint"
        body `shouldSatisfy` contains ".seal/keys"
        body `shouldSatisfy` contains "--touch-policy always"
        body `shouldSatisfy` contains "--pin-policy once"
        -- No key material, ever.
        body `shouldSatisfy` (not . contains "age1")

    it "the local backend end to end" $
      withHarness defaultHarness { hcRealProvisioning = True } $ \h -> do
        mKeygen <- findExecutable "age-keygen"
        mAge <- findExecutable "age"
        case (mKeygen, mAge) of
          (Just _, Just _) -> do
            (status, _, body) <- runAppBody (hApp h)
              =<< postJson "/api/setup/vault" [] "{\"backend\":\"local\"}"
            statusCode status `shouldBe` 201
            body `shouldSatisfy` contains "\"recipient\""
            body `shouldSatisfy` contains "\"key_type\":\"x25519\""
            -- The identity path is never in a response.
            body `shouldSatisfy` (not . contains "identity")
            -- ...and the wizard's vault step is now ready.
            (gStatus, _, gBody) <- runAppBody (hApp h) =<< getReq "/api/setup" []
            statusCode gStatus `shouldBe` 200
            gBody `shouldSatisfy` contains "\"ready\""
          _ -> pendingWith "age-keygen/age not on PATH"

  describe "POST /api/setup/local-execution" $ do

#if defined(REMOTE_ONLY_UNTRUSTED)
    -- A hardened build can only record "no local": allow=true is refused.
    it "200: records allow_localhost false with the marker" $
      withHarness defaultHarness { hcReached = 1 } $ \h -> do
        (status, _, body) <- runAppBody (hApp h)
          =<< postJson "/api/setup/local-execution" [] "{\"allow_localhost\": false}"
        statusCode status `shouldBe` 200
        body `shouldSatisfy` hasBoolField "allow_localhost" False
        body `shouldSatisfy` hasBoolField "local_execution_recorded" True
        Right sec <- loadSecurityConfig (securityFilePath (hPaths h))
        scUntrustedExec sec `shouldBe` Just (UntrustedExecFileConfig False True)
#else
    it "200: records allow_localhost true with the marker" $
      withHarness defaultHarness $ \h -> do
        (status, _, body) <- runAppBody (hApp h)
          =<< postJson "/api/setup/local-execution" [] "{\"allow_localhost\": true}"
        statusCode status `shouldBe` 200
        body `shouldSatisfy` hasBoolField "allow_localhost" True
        body `shouldSatisfy` hasBoolField "local_execution_recorded" True
        Right sec <- loadSecurityConfig (securityFilePath (hPaths h))
        scUntrustedExec sec `shouldBe` Just (UntrustedExecFileConfig True True)
#endif

#if defined(REMOTE_ONLY_UNTRUSTED)
    -- A hardened build has no local executor, so asking for local execution is
    -- refused outright (belt-and-braces: enforceRemoteOnly refuses boot on
    -- allow_localhost = true too).
    it "422 hardened_build: allow=true is refused in a hardened build" $
      withHarness defaultHarness $ \h -> do
        (status, _, body) <- runAppBody (hApp h)
          =<< postJson "/api/setup/local-execution" [] "{\"allow_localhost\": true}"
        statusCode status `shouldBe` 422
        body `shouldSatisfy` contains "\"code\":\"hardened_build\""
#endif

    -- DoD 7: the running gateway sees the choice without a restart, so the
    -- new-machine picker stops offering `local`.
    it "the machine list stops offering local in the same process" $
      withHarness defaultHarness { hcReached = 1 } $ \h -> do
        (_, _, listBefore) <- runAppBody (hApp h) =<< getReq "/api/machines" []
        listBefore `shouldSatisfy` contains "\"is_local\":true"
        r <- runApp (hApp h)
          =<< postJson "/api/setup/local-execution" [] "{\"allow_localhost\": false}"
        statusCode (responseStatus r) `shouldBe` 200
        (_, _, listAfter) <- runAppBody (hApp h) =<< getReq "/api/machines" []
        listAfter `shouldSatisfy` (not . contains "\"is_local\":true")

    -- WU-3: turning local execution off with no default makes the reached
    -- machine the default, in the same request — with no default and no
    -- `local`, a new session would fail with MachineDefaultUnset.
    it "turning local off with no default names a reached machine the default" $
      withHarness defaultHarness { hcReached = 1 } $ \h -> do
        -- One reached machine, no default.
        writeFile (machinesFilePath (hPaths h)) $ unlines
          [ "[machines.builder]"
          , "host = \"builder.example.com\""
          , "user = \"seal\""
          , "workspace = \"/srv/seal\""
          , "os = \"linux\""
          ]
        (status, _, body) <- runAppBody (hApp h)
          =<< postJson "/api/setup/local-execution" [] "{\"allow_localhost\": false}"
        statusCode status `shouldBe` 200
        body `shouldSatisfy` contains "\"default_machine\":\"builder\""
        raw <- BL.readFile (machinesFilePath (hPaths h))
        raw `shouldSatisfy` contains "default = \"builder\""

    -- WU-3: a machine deleted between the write and the re-check must not leave
    -- local off with nothing to run on: the section is restored and the answer
    -- is 422 no_working_machine.
    it "a machine deleted mid-request restores the section and answers 422" $
      withHarness defaultHarness { hcDeleteAfterWrite = True } $ \h -> do
        (status, _, body) <- runAppBody (hApp h)
          =<< postJson "/api/setup/local-execution" [] "{\"allow_localhost\": false}"
        statusCode status `shouldBe` 422
        body `shouldSatisfy` contains "\"code\":\"no_working_machine\""
        -- The previous section is back: no marker, so the choice can be made again.
        Right sec <- loadSecurityConfig (securityFilePath (hPaths h))
        fmap uefcLocalExecutionRecorded (scUntrustedExec sec) `shouldBe` Nothing

    it "400: a malformed body or a missing field" $
      withHarness defaultHarness $ \h -> do
        r1 <- runApp (hApp h) =<< postJson "/api/setup/local-execution" [] "not json"
        statusCode (responseStatus r1) `shouldBe` 400
        r2 <- runApp (hApp h) =<< postJson "/api/setup/local-execution" [] "{}"
        statusCode (responseStatus r2) `shouldBe` 400

    it "409: the second call is refused and the file is unchanged" $
      withHarness defaultHarness { hcReached = 1 } $ \h -> do
        r1 <- runApp (hApp h) =<< postJson "/api/setup/local-execution" [] firstBody
        statusCode (responseStatus r1) `shouldBe` 200
        wasOnDisk <- TIO.readFile (securityFilePath (hPaths h))
        (status2, _, body2) <- runAppBody (hApp h)
          =<< postJson "/api/setup/local-execution" [] secondBody
        statusCode status2 `shouldBe` 409
        body2 `shouldSatisfy` contains "\"code\":\"setup_recorded\""
        body2 `shouldSatisfy` contains "security.toml"
        TIO.readFile (securityFilePath (hPaths h)) `shouldReturn` wasOnDisk

    it "422 no_working_machine: allow=false with nothing reached" $
      withHarness defaultHarness $ \h -> do
        (status, _, body) <- runAppBody (hApp h)
          =<< postJson "/api/setup/local-execution" [] "{\"allow_localhost\": false}"
        statusCode status `shouldBe` 422
        body `shouldSatisfy` contains "\"code\":\"no_working_machine\""
        -- Nothing was recorded.
        Right sec <- loadSecurityConfig (securityFilePath (hPaths h))
        fmap uefcLocalExecutionRecorded (scUntrustedExec sec) `shouldBe` Nothing

    it "500: a write failure answers with a fixed sentence carrying no path" $
      withHarness defaultHarness { hcRecordFails = True } $ \h -> do
        (status, _, body) <- runAppBody (hApp h)
          =<< postJson "/api/setup/local-execution" [] firstBody
        statusCode status `shouldBe` 500
        body `shouldSatisfy` (not . contains (T.pack (spHome (hPaths h))))
        body `shouldSatisfy` contains "could not be written"

  describe "POST /api/setup/vault/reopen" $ do
    it "reports no key, no file, unreadable" $
      withHarness defaultHarness $ \h -> do
        r1 <- runApp (hApp h) =<< postJson "/api/setup/vault/reopen" [] "{}"
        statusCode (responseStatus r1) `shouldBe` 409
        recordKeyIn h Nothing
        r2 <- runApp (hApp h) =<< postJson "/api/setup/vault/reopen" [] "{}"
        statusCode (responseStatus r2) `shouldBe` 409
        -- Present but not decryptable by the recorded key.
        BS.writeFile (vaultFilePath (hPaths h)) "ciphertext-from-another-key"
        (status3, _, body3) <- runAppBody (hApp h)
          =<< postJson "/api/setup/vault/reopen" [] "{}"
        statusCode status3 `shouldBe` 422
        body3 `shouldSatisfy` contains "hint"
        body3 `shouldSatisfy` contains "\"code\":\"vault_unreadable\""
        body3 `shouldSatisfy` contains "identity"

    it "opens and unlocks a startup-mode vault" $
      withHarness defaultHarness $ \h -> do
        writeMockVault h
        recordKeyIn h (Just "startup")
        (status, _, body) <- runAppBody (hApp h)
          =<< postJson "/api/setup/vault/reopen" [] "{}"
        statusCode status `shouldBe` 200
        body `shouldSatisfy` hasBoolField "opened" True
        body `shouldSatisfy` hasBoolField "locked" False
        (isJust <$> readIORef (hRef h)) `shouldReturn` True

  describe "POST /api/providers/:name/test" $ do
    it "uses the resolver seam" $
      withHarness defaultHarness $ \h -> do
        publishHandle h
        (okStatus, _, okBody) <- runAppBody (hApp h)
          =<< postJson "/api/providers/ollama/test" [] "{}"
        statusCode okStatus `shouldBe` 200
        okBody `shouldSatisfy` hasBoolField "ok" True
        unknown <- runApp (hApp h) =<< postJson "/api/providers/nope/test" [] "{}"
        statusCode (responseStatus unknown) `shouldBe` 400
        -- A provider failure is a 200 with ok:false, not an HTTP error.
        withHarness defaultHarness { hcResolverFails = True } $ \h2 -> do
          publishHandle h2
          (s2, _, b2) <- runAppBody (hApp h2)
            =<< postJson "/api/providers/ollama/test" [] "{}"
          statusCode s2 `shouldBe` 200
          b2 `shouldSatisfy` hasBoolField "ok" False
          b2 `shouldSatisfy` contains "error"

    it "says the key was checked, with the time it took, only when the provider was asked" $ do
      withHarness defaultHarness $ \h -> do
        publishHandle h
        (_, _, body) <- runAppBody (hApp h) =<< postJson "/api/providers/ollama/test" [] "{}"
        body `shouldSatisfy` hasBoolField "verified" False
        body `shouldNotSatisfy` contains "latencyMs"
      withHarness defaultHarness { hcAsksProvider = True } $ \h -> do
        publishHandle h
        (_, _, body) <- runAppBody (hApp h) =<< postJson "/api/providers/ollama/test" [] "{}"
        body `shouldSatisfy` hasBoolField "verified" True
        body `shouldSatisfy` contains "\"latencyMs\":"
        body `shouldSatisfy` contains "\"models\":1"

    it "names the models the provider listed, in its order, only when the provider was asked" $ do
      let listed = ["qwen3-coder:480b", "gpt-oss:120b", "deepseek-v3.1:671b"]
      withHarness defaultHarness { hcAsksProvider = True, hcListed = Just listed } $ \h -> do
        publishHandle h
        (_, _, body) <- runAppBody (hApp h) =<< postJson "/api/providers/ollama/test" [] "{}"
        modelNamesOf body `shouldBe` Just listed
        body `shouldSatisfy` contains "\"models\":3"
      withHarness defaultHarness { hcListed = Just listed } $ \h -> do
        publishHandle h
        (_, _, body) <- runAppBody (hApp h) =<< postJson "/api/providers/ollama/test" [] "{}"
        body `shouldNotSatisfy` hasField "modelNames"

    it "remembers what the provider listed, and offers it with the providers" $ do
      let listed = ["qwen3-coder:480b", "gpt-oss:120b"]
      withHarness defaultHarness { hcAsksProvider = True, hcListed = Just listed } $ \h -> do
        publishHandle h
        (_, _, unlisted) <- runAppBody (hApp h) =<< getReq "/api/providers/all" []
        listedOf "ollama" unlisted `shouldBe` Nothing
        _ <- runApp (hApp h) =<< postJson "/api/providers/ollama/test" [] "{}"
        (_, _, listedNow) <- runAppBody (hApp h) =<< getReq "/api/providers/all" []
        listedOf "ollama" listedNow `shouldBe` Just (listed, True)
        listedOf "anthropic" listedNow `shouldBe` Nothing
      withHarness defaultHarness { hcListed = Just listed } $ \h -> do
        publishHandle h
        _ <- runApp (hApp h) =<< postJson "/api/providers/ollama/test" [] "{}"
        (_, _, body) <- runAppBody (hApp h) =<< getReq "/api/providers/all" []
        listedOf "ollama" body `shouldBe` Nothing

    -- Ollama Cloud and OpenRouter list their models to anyone: the list
    -- passing must not read as a working key.
    it "fails with key rejected when the list answers but the key check refuses the key" $
      withHarness defaultHarness
        { hcAsksProvider = True, hcListed = Just ["gpt-oss:120b"]
        , hcKeyCheck = KeyRejected "the endpoint rejected the API key (HTTP 401) \8212 re-enter it with /provider remove and /provider add for this provider." } $ \h -> do
          publishHandle h
          (_, _, body) <- runAppBody (hApp h) =<< postJson "/api/providers/ollama/test" [] "{}"
          body `shouldSatisfy` hasBoolField "ok" False
          body `shouldSatisfy` contains "\"cause\":\"provider-key-rejected\""
          body `shouldNotSatisfy` contains "/provider"

    it "passes unchecked, never verified, when the key check cannot be made" $
      withHarness defaultHarness
        { hcAsksProvider = True, hcListed = Just ["gpt-oss:120b"], hcKeyCheck = KeyNotChecked } $ \h -> do
          publishHandle h
          (_, _, body) <- runAppBody (hApp h) =<< postJson "/api/providers/ollama/test" [] "{}"
          body `shouldSatisfy` hasBoolField "ok" True
          body `shouldSatisfy` hasBoolField "verified" False
          body `shouldNotSatisfy` contains "latencyMs"

    it "verifies when the key check accepts the key" $
      withHarness defaultHarness
        { hcAsksProvider = True, hcListed = Just ["gpt-oss:120b"], hcKeyCheck = KeyAccepted } $ \h -> do
          publishHandle h
          (_, _, body) <- runAppBody (hApp h) =<< postJson "/api/providers/ollama/test" [] "{}"
          body `shouldSatisfy` hasBoolField "verified" True

    it "caps the named models but still counts them all" $ do
      let listed = [ "m" <> T.pack (show i) | i <- [1 .. 600 :: Int] ]
      withHarness defaultHarness { hcAsksProvider = True, hcListed = Just listed } $ \h -> do
        publishHandle h
        (_, _, body) <- runAppBody (hApp h) =<< postJson "/api/providers/ollama/test" [] "{}"
        modelNamesOf body `shouldBe` Just (take 500 listed)
        body `shouldSatisfy` contains "\"models\":600"
    it "names a failed resolve by its cause code and never echoes the resolver's text" $
      withHarness defaultHarness { hcResolverFails = True } $ \h -> do
        publishHandle h
        (_, _, body) <- runAppBody (hApp h) =<< postJson "/api/providers/ollama/test" [] "{}"
        body `shouldSatisfy` contains "\"cause\":\"provider-unresolved\""
        body `shouldNotSatisfy` contains "provider refused"

    -- The texts below are what the OpenAI-compatible client says for each
    -- reply; only a cause code (and its fixed headline) may reach the page.
    forM_
      [ ("the endpoint rejected the API key (HTTP 401) \8212 re-enter it with /provider remove and /provider add for this provider.", "provider-key-rejected")
      , ("the provider is rate limiting this credential (HTTP 429) \8212 wait a moment and retry, or switch models with /model use.", "provider-rate-limited")
      , ("the provider returned HTTP 500: Traceback (most recent call last) RAW-BODY", "provider-error")
      , ("could not read the model list: Error in $: Unexpected \"<html><body>RAW-BODY\", expecting JSON value", "unusable-response")
      , ("the endpoint returned no model list", "unusable-response")
      , ("the provider's model-list request failed (connection or transport error)", "provider-unreachable")
      ] $ \(err, cause) ->
        it ("reports " <> T.unpack cause <> " by code, without the provider's words") $
          withHarness defaultHarness { hcListFails = Just err } $ \h -> do
            publishHandle h
            (s, _, body) <- runAppBody (hApp h) =<< postJson "/api/providers/ollama/test" [] "{}"
            statusCode s `shouldBe` 200
            body `shouldSatisfy` hasBoolField "ok" False
            body `shouldSatisfy` contains ("\"cause\":\"" <> cause <> "\"")
            forM_ ["/provider", "/model", "RAW-BODY", "<html>", "HTTP"] $ \raw ->
              body `shouldNotSatisfy` contains raw

    -- A test is a real call to the provider, so it tells the provider
    -- health check what happened, just as a finished turn does.
    it "tells the provider health check when the test passed or failed" $ do
      let outcomes h = map (\case ProviderAnswered _ -> Nothing; ProviderFailedWith c _ -> Just c) <$> readIORef (hTested h)
      withHarness defaultHarness { hcAsksProvider = True } $ \h -> do
        publishHandle h
        _ <- runApp (hApp h) =<< postJson "/api/providers/ollama/test" [] "{}"
        outcomes h `shouldReturn` [Nothing]
      withHarness defaultHarness
        { hcAsksProvider = True, hcListed = Just ["gpt-oss:120b"]
        , hcKeyCheck = KeyRejected "the endpoint rejected the API key (HTTP 401)" } $ \h -> do
          publishHandle h
          _ <- runApp (hApp h) =<< postJson "/api/providers/ollama/test" [] "{}"
          outcomes h `shouldReturn` [Just "provider-key-rejected"]

    it "tells the provider health check nothing when the test proved nothing" $ do
      -- No provider was asked (a built-in list), or the vault was not open.
      withHarness defaultHarness $ \h -> do
        publishHandle h
        _ <- runApp (hApp h) =<< postJson "/api/providers/ollama/test" [] "{}"
        _ <- runApp (hApp h) =<< postJson "/api/providers/nope/test" [] "{}"
        length <$> readIORef (hTested h) `shouldReturn` 0
      withHarness defaultHarness { hcAsksProvider = True } $ \h -> do
        _ <- runApp (hApp h) =<< postJson "/api/providers/ollama/test" [] "{}"
        length <$> readIORef (hTested h) `shouldReturn` 0

    it "answers 500 when the vault is not open" $
      withHarness defaultHarness $ \h -> do
        resp <- runApp (hApp h) =<< postJson "/api/providers/ollama/test" [] "{}"
        statusCode (responseStatus resp) `shouldBe` 500

    it "re-reads config" $
      withHarness defaultHarness $ \h -> do
        publishHandle h
        _ <- runApp (hApp h) =<< postJson "/api/providers/ollama/test" [] "{}"
        updateRuntimeConfig (configFilePath (hPaths h))
          (\cfg -> cfg { rcDefaultModel = Just "llama3.2:70b" })
          `shouldReturn` Right ()
        _ <- runApp (hApp h) =<< postJson "/api/providers/ollama/test" [] "{}"
        calls <- readIORef (hCalls h)
        map (modelText . snd) (reverse calls) `shouldBe` ["llama3.2", "llama3.2:70b"]

-- ---------------------------------------------------------------------------
-- Harness
-- ---------------------------------------------------------------------------

-- | One registered repository, for the cases that need the optional step to
-- report "set up". The smallest valid 'SourceRepo': the count is all the step
-- reads, so the other fields only have to decode. 'RepoId''s constructor is
-- exported, so a fixture needs no 'mkRepoId' unwrap and no partial function.
oneRepo :: SourceRepo
oneRepo = SourceRepo
  { srId = RepoId "e2e-readable"
  , srUrl = "https://github.com/acme/e2e-readable.git"
  , srVcsKind = VcsGitHub
  , srCredential = CredPat "github-pat"
  , srDeployKeyPublic = Nothing
  , srKeyfilePath = Nothing
  }

data HarnessConfig = HarnessConfig
  { hcCanonical        :: Maybe Text
  , hcRoundTripFails   :: Bool
  , hcWriteFails       :: Bool
  , hcYubiNeedsTty     :: Bool
  , hcKeygenMissing    :: Bool
  , hcRealProvisioning :: Bool
  , hcResolverFails    :: Bool
  , hcListFails        :: Maybe Text
  , hcAsksProvider     :: Bool
  , hcListed           :: Maybe [Text]
  , hcKeyCheck         :: KeyCheck
  , hcRepos            :: Either Text [SourceRepo]
    -- ^ What the repo registry handle answers. 'Left' is an unreadable file.
  , hcSecurityUnreadable :: Bool
    -- ^ The gateway's security config read answers 'Left' (fail-closed test).
  , hcReached :: Int
    -- ^ How many machines the record callback treats as reached.
  , hcRecordFails :: Bool
    -- ^ The local-execution writer fails (the 500 test).
  , hcDeleteAfterWrite :: Bool
    -- ^ The machine disappears between the write and the re-check (the
    -- delete-race case): the first check sees it, the re-check does not.
  }

defaultHarness :: HarnessConfig
defaultHarness = HarnessConfig
  { hcCanonical = Just canonical
  , hcRoundTripFails = False
  , hcWriteFails = False
  , hcYubiNeedsTty = False
  , hcKeygenMissing = False
  , hcRealProvisioning = False
  , hcResolverFails = False
  , hcListFails = Nothing
  , hcAsksProvider = False
  , hcListed = Nothing
  , hcKeyCheck = KeyProvenByList
  , hcRepos = Right []
  , hcSecurityUnreadable = False
  , hcReached = 0
  , hcRecordFails = False
  , hcDeleteAfterWrite = False
  }

data Harness = Harness
  { hApp   :: Application
  , hPaths :: SealPaths
  , hRef   :: IORef (Maybe VaultHandle)
  , hCalls :: IORef [(Text, ModelId)]
  , hTested :: IORef [ProviderOutcome]
    -- ^ What the provider health check was told, newest first.
  , hSecRef :: IORef (Either Text SecurityConfig)
    -- ^ The gateway's view of security.toml, as Serve owns it.
  }

withHarness :: HarnessConfig -> (Harness -> IO a) -> IO a
withHarness config action =
  withSystemTempDirectory "seal-setup-api" $ \dir -> do
    let paths = testPaths dir
    createDirectoryIfMissing True (spConfig paths)
    createDirectoryIfMissing True (dir </> "config" </> "vault")
    ref <- newIORef Nothing
    calls <- newIORef []
    tested <- newIORef []
    secRef <- newIORef $
      if hcSecurityUnreadable config
        then Left "security.toml could not be parsed"
        else Right defaultSecurityConfig
    app <- harnessAppWith config paths ref calls tested secRef
    action Harness { hApp = app, hPaths = paths, hRef = ref, hCalls = calls
                   , hTested = tested, hSecRef = secRef }

harnessApp :: HarnessConfig -> SealPaths -> IO Application
harnessApp config paths = do
  ref <- newIORef Nothing
  calls <- newIORef []
  tested <- newIORef []
  secRef <- newIORef (Right defaultSecurityConfig)
  harnessAppWith config paths ref calls tested secRef

harnessAppWith
  :: HarnessConfig -> SealPaths
  -> IORef (Maybe VaultHandle) -> IORef [(Text, ModelId)] -> IORef [ProviderOutcome]
  -> IORef (Either Text SecurityConfig)
  -> IO Application
harnessAppWith config paths ref calls tested secRef = do
  tabsH <- newTabsHandle
  reg <- newHarnessRegistry
  adb <- noneBackend
  skills <- Skill.noneBackend
  activeRef <- newIORef fakeMeta
  uiState <- newUiStateHandle paths
  agentRegH <- mkAgentRegistryHandle (sshAgentsDir paths)
  script <- newIORef []
  listedStore <- newListedModels
  let sr = SessionRuntime
        { srPaths = paths
        , srConfigPath = configFilePath paths
        , srActive = activeRef
        }
      repoRegH = RepoRegistryHandle
        { rrhList = pure (hcRepos config)
        , rrhMutate = \_ -> pure (Right ())
        }
      rt = VaultRuntime
        { vrPaths = paths
        , vrConfigPath = configFilePath paths
        , vrHandleRef = ref
        }
      resolver known model = do
        modifyIORef' calls ((known, model) :)
        pure $ if hcResolverFails config
          then Left "provider refused"
          else Right (maybe scripted (SomeProvider . ListFails) (hcListFails config))
      scripted
        | Just names <- hcListed config =
            SomeProvider (Lists (hcAsksProvider config) (map ModelId names) (hcKeyCheck config))
        | hcAsksProvider config = SomeProvider (AsksProvider script)
        | otherwise = SomeProvider (ScriptProvider script)
      deps = ApiDeps
        { adSessionRuntime = sr
        , adTabsHandle = tabsH
        , adHarnessRegistry = reg
        , adAdoptConsent = Just CcWeb
        , adAgentDefs = adb
        , adSkills = skills
        , adProviders = pure []
        , adOllamaReadiness = noOllamaReadiness
        , adUiState = uiState
        , adSend = Nothing
        , adDefaultAgent = pure Nothing
        , adBroker = Nothing
        , adTabCloseNotifier = noTabCloseNotifier
        , adRepoRegistry = repoRegH
        , adAgentRegistry = agentRegH
        , adConfigRepo = openConfigRepo "/tmp/nonexistent-seal-test"
        , adVault = rt
        , adPaths = paths
        , adCanonicalOrigin = hcCanonical config
        , adSetup = SetupDeps
            { sdProvision = provisionDepsFor config paths
            , sdResolveProvider = resolver
            , sdListedModels = listedStore
            , sdCheckRepo = sdCheckRepo stubSetupDeps
            , sdRepoBranches = sdRepoBranches stubSetupDeps
            , sdRecordLocalExecution = recordLocalExecution config paths secRef
            }
        , adWsHealth = pure (StreamHealth "up" 8081)
        , adSecurityConfig = readIORef secRef
        , adMkSessionExec = Nothing
        , adAbortReg = testAbortReg
        , adCronStore = stubCronStore
        , adFileExplorer = mkFailClosedFileExplorer
        , adFileExplorerEnabled = False
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Just stubHealthDeps
    { _healthDeps_providerTested = \o -> modifyIORef' tested (o :) }
, adPartCache = Nothing
        }
  pure (apiApp deps)

-- | Health checks over sources that report nothing.
stubHealthDeps :: HealthDeps
stubHealthDeps = HealthDeps
  { _healthDeps_sources = HealthSources
      { _healthSources_now = pure (UTCTime (fromGregorian 2026 11 1) 0)
      , _healthSources_access = pure Nothing
      , _healthSources_vault = pure (False, False)
      , _healthSources_provider = pure Nothing
      , _healthSources_scheduler = pure (Nothing, 60, 0, Nothing)
      , _healthSources_channels = pure Nothing
      }
  , _healthDeps_changed = pure ()
  , _healthDeps_providerTested = \_ -> pure ()
  }

-- | The provisioning deps the handlers see. Keygen and encryptor are seams;
-- the config writer is the production narrow writer.
provisionDepsFor :: HarnessConfig -> SealPaths -> ProvisionDeps
provisionDepsFor config paths
  | hcRealProvisioning config = defaultProvisionDeps paths
  | otherwise = ProvisionDeps
      { pdKeygen = SetupKeygen
          { skLocal = pure (if hcKeygenMissing config
              then Left (ProvisionKeygenMissing "age-keygen")
              else Right testKey)
          , skYubi  = \_ touch pin ->
              if hcYubiNeedsTty config
                then pure (Left (ProvisionNeedsTty
                  ("age-plugin-yubikey --generate --touch-policy "
                    <> (if touch then "always" else "never")
                    <> " --pin-policy " <> (if pin then "once" else "never")
                    <> " > '~/.seal/keys/default.yubikey.txt'")))
                else pure (Right testKey)
          , skUser = \_ _ -> Right testKey
          }
      , pdEncryptor = SetupEncryptor
          { seMk = \_ _ -> pure (Right mkMockEncryptor)
          , seVerify = \_ -> if hcRoundTripFails config
              then pure (Left "nonce mismatch")
              else pure (Right ())
          }
      , pdWriteConfig =
          if hcWriteFails config
            then \_ -> pure (Left "security.toml is unreadable")
            else updateVaultKeySection (securityFilePath paths)
      , pdLockPath = securityFilePath paths <> ".lock"
      , pdSaveIdentityText = \_ -> pure (Left "not used in this test")
      , pdRecipientFromIdentity = \_ -> pure (Left "not used in this test")
      , pdMoveAside = \_ -> pure (Left "not used in this test")
      }

-- | Publish a live handle so the provider-test handler finds an open vault.
publishHandle :: Harness -> IO ()
publishHandle h = makeFakeVault [] >>= \handle -> writeIORef (hRef h) (Just handle)

-- | Write a vault file the mock encryptor can open, so the reopen path has
-- something real to decrypt.
writeMockVault :: Harness -> IO ()
writeMockVault h = do
  handle <- openVault
    (VaultConfig (vaultFilePath (hPaths h)) "x25519" UnlockOnDemand)
    mkMockEncryptor
  _ <- vhInit handle
  pure ()

-- | Record the vault key on disk, optionally with an unlock mode.
recordKeyIn :: Harness -> Maybe Text -> IO ()
recordKeyIn h unlockMode = do
  saveSecurityConfig (securityFilePath (hPaths h))
    (defaultSecurityConfig
       { scVaultRecipient = Just testRecipient
       , scVaultIdentity  = Just (rkIdentity testKey)
       , scVaultKeyType   = Just "x25519"
       , scVaultUnlock    = unlockMode
       })
    PreserveCredentials `shouldReturn` Right ()

-- ---------------------------------------------------------------------------
-- Access-control plans
-- ---------------------------------------------------------------------------

unconfiguredPlan :: BootPlan
unconfiguredPlan = BootPlan
  { bpMode = AccessUnconfigured
  , bpOrigin = Nothing
  , bpRpId = Nothing
  , bpCreds = Map.empty
  , bpMintGrant = Nothing
  }

passkeyPlan :: BootPlan
passkeyPlan = BootPlan
  { bpMode = AccessPasskey
  , bpOrigin = Just canonical
  , bpRpId = Just "localhost"
  , bpCreds = runtimeCreds (BS.replicate 16 0x11) (BS.replicate 64 0x02)
  , bpMintGrant = Nothing
  }

runtimeCreds :: ByteString -> ByteString -> Map.Map Text Credential
runtimeCreds credId key64 =
  case traverse credentialFromFile (Map.toList (credMap credId key64)) of
    Right kvs -> Map.fromList kvs
    Left e    -> error ("fixture credential must decode: " <> T.unpack e)

credMap :: ByteString -> ByteString -> Map.Map Text CredentialFileConfig
credMap credId key64 = Map.singleton (b64 credId) CredentialFileConfig
  { cfcPublicKey = b64 key64
  , cfcSignCount = 1
  , cfcLabel = "test key"
  , cfcCreatedAt = "2026-10-30T14:00:00Z"
  , cfcRpId = "localhost"
  , cfcAddedVia = Nothing
  }

b64 :: ByteString -> Text
b64 = TE.decodeUtf8 . B64Url.encodeUnpadded

-- ---------------------------------------------------------------------------
-- Requests
-- ---------------------------------------------------------------------------

canonical :: Text
canonical = "http://localhost:8080"

testRecipient :: Text
testRecipient = "age1qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqysq0"

testKey :: ResolvedKey
testKey = ResolvedKey
  { rkRecipient = testRecipient
  , rkIdentity  = "/nonexistent/test/default.identity"
  , rkKeyType   = "x25519"
  }

testPaths :: FilePath -> SealPaths
testPaths dir = SealPaths
  { spHome   = dir
  , spConfig = dir </> "config"
  , spState  = dir </> "state"
  , spKeys   = dir </> "keys"
  , spCache  = dir </> "cache"
  }

origin :: Text -> Header
origin t = (mk "Origin", TE.encodeUtf8 t)

bearer :: Text -> Header
bearer t = (mk "Authorization", TE.encodeUtf8 ("Bearer " <> t))

getReq :: Text -> [Header] -> IO Request
getReq path hdrs = request methodGet path hdrs Nothing

postJson :: Text -> [Header] -> ByteString -> IO Request
postJson path hdrs body =
  request methodPost path ((mk "Content-Type", "application/json") : hdrs) (Just body)

postWith :: Text -> [Header] -> ByteString -> IO Request
postWith path hdrs body = request methodPost path hdrs (Just body)

-- | A one-shot body request: the first read returns the bytes, the next EOF.
request :: ByteString -> Text -> [Header] -> Maybe ByteString -> IO Request
request mth path hdrs mbody = do
  used <- newIORef False
  let readChunk = do
        already <- readIORef used
        if already
          then pure BS.empty
          else writeIORef used True >> pure (fromMaybe BS.empty mbody)
  pure $ setRequestBodyChunks readChunk defaultRequest
    { requestMethod = mth
    , pathInfo = splitPath path
    , requestHeaders = hdrs
    }

splitPath :: Text -> [Text]
splitPath = filter (not . T.null) . T.splitOn "/" . T.dropWhile (== '/')

runApp :: Application -> Request -> IO Response
runApp app req = do
  mv <- newEmptyMVar
  _ <- app req (\resp -> putMVar mv resp >> pure ResponseReceived)
  takeMVar mv

runAppBody :: Application -> Request -> IO (Status, [Header], BL.ByteString)
runAppBody app req = do
  mv <- newEmptyMVar
  _ <- app req $ \resp -> do
    let (st, hdrs, withBody) = responseToStream resp
    ref <- newIORef []
    withBody $ \streamingBody ->
      streamingBody (\builder -> modifyIORef' ref (builder :)) (pure ())
    builders <- readIORef ref
    putMVar mv (st, hdrs, BSB.toLazyByteString (mconcat (reverse builders)))
    pure ResponseReceived
  takeMVar mv

hasField :: Text -> BL.ByteString -> Bool
hasField name = contains ("\"" <> name <> "\"")

-- | A provider whose model list fails with the given text.
newtype ListFails = ListFails Text

instance Provider ListFails where
  listModels (ListFails err) = pure (Left err)
  complete (ListFails err) _ = pure (Left err)

-- | A provider whose model list is a request to the provider.
newtype AsksProvider = AsksProvider (IORef [CompletionResponse])

instance Provider AsksProvider where
  listModels (AsksProvider s) = listModels (ScriptProvider s)
  complete (AsksProvider s) = complete (ScriptProvider s)
  modelListAsksProvider _ = True

-- | A provider with a fixed model list; the flag says whether reading it
-- asks the provider.
data Lists = Lists !Bool ![ModelId] !KeyCheck

instance Provider Lists where
  listModels (Lists _ names _) = pure (Right names)
  complete _ _ = pure (Left "not scripted")
  modelListAsksProvider (Lists asks _ _) = asks
  checkKey (Lists _ _ check) = pure check

-- | A provider row's remembered model names, and whether it says when they
-- were fetched, from a @GET /api/providers/all@ body.
listedOf :: Text -> BL.ByteString -> Maybe ([Text], Bool)
listedOf name body = case A.decode body of
  Just (Array rows) -> case [ o | Object o <- foldr (:) [] rows, KeyMap.lookup "name" o == Just (String name) ] of
    (o : _) -> case KeyMap.lookup "listedModels" o of
      Just v -> case A.fromJSON v of
        A.Success names -> Just (names, isJust (KeyMap.lookup "listedAt" o))
        A.Error _ -> Nothing
      Nothing -> Nothing
    [] -> Nothing
  _ -> Nothing

-- | The @modelNames@ of a test response, when present.
modelNamesOf :: BL.ByteString -> Maybe [Text]
modelNamesOf body = case A.decode body of
  Just (Object o) -> case KeyMap.lookup "modelNames" o of
    Just v -> case A.fromJSON v of
      A.Success names -> Just names
      A.Error _ -> Nothing
    Nothing -> Nothing
  _ -> Nothing

hasBoolField :: Text -> Bool -> BL.ByteString -> Bool
hasBoolField name value =
  contains ("\"" <> name <> "\":" <> (if value then "true" else "false"))

-- | The @providers@ array of a @GET /api/setup@ body, as objects. Reading the
-- cards out lets a test assert PER CARD; a whole-body substring cannot tell
-- which card a flag belongs to.
cardObjects :: Value -> [KeyMap.KeyMap Value]
cardObjects v = case v of
  Object o -> case KeyMap.lookup "providers" o of
    Just (Array arr) -> [ o' | Object o' <- foldr (:) [] arr ]
    _ -> []
  _ -> []

cardText :: Text -> KeyMap.KeyMap Value -> Text
cardText k o = case KeyMap.lookup (Key.fromText k) o of
  Just (String t) -> t
  _ -> ""

cardBool :: Text -> KeyMap.KeyMap Value -> Bool
cardBool k o = case KeyMap.lookup (Key.fromText k) o of
  Just (Bool b) -> b
  _ -> False

contains :: Text -> BL.ByteString -> Bool
contains needle haystack =
  T.isInfixOf needle (TE.decodeUtf8Lenient (BL.toStrict haystack))

removeIfExists :: FilePath -> IO ()
removeIfExists path = do
  exists <- doesFileExist path
  when exists (removeFile path)

modelText :: ModelId -> Text
modelText (ModelId m) = m

-- ---------------------------------------------------------------------------
-- Shared fixtures
-- ---------------------------------------------------------------------------

testAbortReg :: SessionAbortRegistry
testAbortReg = unsafePerformIO newSessionAbortRegistry
{-# NOINLINE testAbortReg #-}

fakeMeta :: SessionMeta
fakeMeta =
  let sid' = case mkSessionId "test" of
        Right s -> s
        Left e  -> error ("test session id: " <> show e)
  in SessionMeta sid' "ollama" "llama3" "cli" Nothing Nothing Nothing Nothing Nothing True
       Nothing Nothing Nothing
       Nothing
       (UTCTime (fromGregorian 2026 1 1) 0) (UTCTime (fromGregorian 2026 1 1) 0) False False

-- | The real writer, with the reached count the harness config names: the same
-- shape Serve wires (the recorded check and the reached check inside the
-- writer's callback).
recordLocalExecution
  :: HarnessConfig -> SealPaths -> IORef (Either Text SecurityConfig)
  -> Bool -> IO (Either Text (Either LocalExecutionRefusal Bool))
recordLocalExecution config paths secRef allow
  | hcRecordFails config = pure (Left "could not write /home/someone/.seal/security.toml")
  | otherwise = do
      loadedBefore <- loadSecurityConfig (securityFilePath paths)
      let previous = case loadedBefore of
            Right sec0 -> scUntrustedExec sec0
            Left _ -> Nothing
          reachedFirst = hcReached config > 0 || hcDeleteAfterWrite config
          decide cfg = case scUntrustedExec cfg of
            Just u | uefcLocalExecutionRecorded u -> Left LocalExecutionRecorded
            _ | not allow && not reachedFirst -> Left LocalExecutionNoMachine
            _ -> Right allow
      written <- updateAllowLocalhostSection (securityFilePath paths) decide
      case written of
        Left err -> pure (Left err)
        Right (Left r) -> pure (Right (Left r))
        Right (Right value) -> do
          -- The delete race: hcDeleteAfterWrite makes the re-check see zero
          -- reached machines, so the writer must restore the previous section
          -- and refuse with no_working_machine.
          let stillReached = if hcDeleteAfterWrite config then 0 else hcReached config
          if not value && stillReached == 0
            then do
              _ <- restoreUntrustedExecSection (securityFilePath paths) previous
              pure (Right (Left LocalExecutionNoMachine))
            else do
              loaded <- loadSecurityConfig (securityFilePath paths)
              case loaded of
                Right fresh -> writeIORef secRef (Right fresh)
                Left _ -> pure ()
              pure (Right (Right value))

-- | The answer a build can record: a hardened build refuses @true@.
#if defined(REMOTE_ONLY_UNTRUSTED)
firstBody :: ByteString
firstBody = "{\"allow_localhost\": false}"
#else
firstBody :: ByteString
firstBody = "{\"allow_localhost\": true}"
#endif

-- | A second, DIFFERENT answer for the 409 case. It is @false@ in BOTH builds:
-- a hardened build cannot even ask for @true@ (422 hardened_build precedes the
-- marker check), and in the default build the first call recorded @true@, so
-- @false@ is still a change the marker must refuse.
secondBody :: ByteString
secondBody = "{\"allow_localhost\": false}"
