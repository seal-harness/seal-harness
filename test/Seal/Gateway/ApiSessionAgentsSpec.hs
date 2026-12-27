{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiSessionAgentsSpec (spec) where

import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.IORef (newIORef)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Time (UTCTime(..), fromGregorian)
import Data.Vector qualified as V
import Network.HTTP.Types (methodGet)
#if !defined(REMOTE_ONLY_UNTRUSTED)
import Network.Wai (Application)
#endif
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Seal.Agent.Def.Backend (noneBackend, adbUpdate)
import Seal.Agent.Def.Types (AgentDef (..), mkAgentDefId)
import Seal.Config.Paths (SealPaths (..))
import Seal.Config.Security (defaultSecurityConfig)
import Seal.Core.AllowList (AllowList (..))
import Seal.Core.Types (ModelId (..), mkSystemSessionId, mkSessionId)
import Seal.Gateway.API
import Seal.Gateway.Setup (stubSetupDeps)
import Seal.Gateway.Stream (StreamHealth (..))
import Seal.Git.Repo (openConfigRepo)
import Seal.Harness.Registry (newHarnessRegistry)
import Seal.Providers.Registry (knownProviders)
import Seal.Security.Adoption (ConsentChannel (..))
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Session.Workdir (SessionExec (..))
import Seal.SourceControl.Clone (stubCloneDeps)
import Seal.Tools.Exec.Types (RemotePath, mkRemotePath)
import Seal.Tools.Exec.UIO.Internal (mkTestUIOEnv)
import Seal.Tools.Exec.UntrustedIO (mkRemoteUntrustedIOStub)
import Seal.Tools.Exec.WorkdirFs (StubEntry (..), mkInMemWorkdirFs)
import Seal.TestHelpers.FakeVault (fakeLockedVaultRuntime)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (SessionRuntime (..), saveSessionMeta)
import Seal.TestHelpers.ApiTestHarness (noOllamaReadiness)
import Seal.Tools.Exec.FileExplorer (mkFailClosedFileExplorer)
import qualified Seal.Skills.Backend as Skill (noneBackend)
import Seal.Command.Tab (noTabCloseNotifier)
import Seal.Tabs (newTabsHandle)
import Seal.Web.UiState (newUiStateHandle)
import Seal.Gateway.ApiFixtures

spec :: Spec
spec = do

  describe "/api/sessions/:id/agents (session-scoped agent defs)" $ do
    -- Build a session.json + a workdir with a repo carrying
    -- .agents/agents.md + a sub-agent, plus a user agent-def backend with
    -- one def. @mDefault@ sets the configured default_agent (Nothing = none).
    -- Returns an Application ready to query. The caller owns @tmp@ and
    -- brackets it with 'withSystemTempDirectory', so concurrent suite
    -- processes cannot collide.
    --
    -- This used to build a FIXED @/tmp/seal-api-session-agents-test@ and
    -- @removeDirectoryRecursive@ it on every call. Two things then went
    -- wrong under concurrency: a second suite process deleted the first
    -- one's workdir mid-test (discovery returned no defs, so "marks
    -- agents-md as default" intermittently saw @[]@), and the tests in THIS
    -- process re-created the same tree under each other. Blanking a
    -- well-known path in the shared temp tree is also a blast radius worth
    -- avoiding.
    --
    -- Compiled out under the hardened flag, where the tests that use it are
    -- gated (they need a local workdir this build has no executor for).
#if !defined(REMOTE_ONLY_UNTRUSTED)
    let mkSessionAgentsApp :: FilePath -> Maybe T.Text -> IO (Application, T.Text)
        mkSessionAgentsApp tmp mDefault = do
          let stateRoot = tmp </> "state"
              cacheRoot = tmp </> "cache"
              sessionRoot = stateRoot </> "sessions"
          createDirectoryIfMissing True stateRoot
          createDirectoryIfMissing True cacheRoot
          createDirectoryIfMissing True sessionRoot
          let sidTxt = "20260809-120000-sag"
              sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          -- Persist a session.json so the 404 check passes.
          let meta = fakeMeta { smId = sid }
          saveSessionMeta (fakePaths { spState = stateRoot, spCache = cacheRoot }) meta
          -- Build the workdir with a repo carrying .agents/ (protocol).
          let wd = cacheRoot </> "workdirs" </> T.unpack sidTxt
              repoDir = wd </> "my-repo"
          createDirectoryIfMissing True (repoDir </> ".agents" </> "agents" </> "foo-agent")
          writeFile (repoDir </> ".agents" </> "agents.md")
            "---\nkind: agents\n---\nProject guidelines.\n"
          writeFile (repoDir </> ".agents" </> "agents" </> "foo-agent" </> "agent.md")
            "---\nname: Foo\nprovider: ollama\n---\nYou are foo.\n"
          -- A user agent-def backend with one def "user-agent".
          userAdb <- noneBackend
          case mkAgentDefId "user-agent" of
            Right uid -> adbUpdate userAdb (AgentDef
              { adId = uid, adName = "User Agent", adProvider = ""
              , adModel = ModelId "", adSystem = Just "user prompt"
              , adTools = AllowAll, adGroup = Nothing
              , adRole = Nothing, adDescription = Nothing
    , adAllowSpawn = Nothing
              , adCreatedAt = UTCTime (fromGregorian 2026 1 1) 0
              , adUpdatedAt = UTCTime (fromGregorian 2026 1 1) 0
              , adSession = mkSystemSessionId "manual" })
            Left _ -> expectationFailure "invalid user-agent id"
          -- Build ApiDeps with the user backend + the configured default.
          tabsH <- newTabsHandle
          reg <- newHarnessRegistry
          uiState <- newUiStateHandle fakePaths
          skillsBackend <- Skill.noneBackend
          repoRegH <- mkFakeRepoRegistryHandle
          activeRef <- newIORef meta
          let paths = fakePaths { spState = stateRoot, spCache = cacheRoot }
              sr = SessionRuntime { srPaths = paths, srConfigPath = "", srActive = activeRef }
              deps = ApiDeps
                { adSessionRuntime = sr, adTabsHandle = tabsH
                , adHarnessRegistry = reg, adAdoptConsent = Just CcWeb
                , adAgentDefs = userAdb, adSkills = skillsBackend
                , adProviders = pure knownProviders, adUiState = uiState
                , adOllamaReadiness = noOllamaReadiness
                , adSend = Nothing, adDefaultAgent = pure mDefault
                , adBroker = Nothing, adTabCloseNotifier = noTabCloseNotifier
                , adRepoRegistry = repoRegH, adConfigRepo = openConfigRepo "/tmp/nonexistent-seal-test"
        , adAgentRegistry    = fakeAgentRegH
                , adVault = fakeLockedVaultRuntime, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps, adPaths = fakePaths, adWsHealth = pure (StreamHealth "up" 8081), adAbortReg = testAbortReg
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
          pure (apiApp deps, sidTxt)
#endif

    it "returns 200 + the unioned agent list (workdir ⊕ user) for a known session with .agents/" $
#if defined(REMOTE_ONLY_UNTRUSTED)
      -- This fixture seeds a LOCAL session workdir and expects repo agent defs
      -- discovered from it. The hardened artifact has no local untrusted
      -- executor, so the session's exec is fail-closed and no workdir exists.
      -- The remote-workdir variant below is the one that applies there.
      pendingWith "-f remote-only-untrusted has no local workdir"
#else
      withSystemTempDirectory "seal-api-session-agents" $ \tmp -> do
        (app, sid) <- mkSessionAgentsApp tmp Nothing
        (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions", sid, "agents"])
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Array xs) -> do
            let names = [ n | A.Object o <- V.toList xs
                            , Just (A.String n) <- [KeyMap.lookup (Key.fromText "name") o] ]
            -- Workdir defs: my-repo--agents-md, my-repo--foo-agent. User def: user-agent.
            names `shouldContain` ["my-repo--agents-md", "my-repo--foo-agent", "user-agent"]
          _ -> expectationFailure "expected a JSON array"
#endif

    it "marks agents-md as default when no user default_agent is configured" $
#if defined(REMOTE_ONLY_UNTRUSTED)
      pendingWith "-f remote-only-untrusted has no local workdir"
#else
      withSystemTempDirectory "seal-api-session-agents" $ \tmp -> do
        (app, sid) <- mkSessionAgentsApp tmp Nothing
        (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions", sid, "agents"])
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Array xs) -> do
            let defaults = [ (n, isDef)
                         | A.Object o <- V.toList xs
                         , Just (A.String n) <- [KeyMap.lookup (Key.fromText "name") o]
                         , Just (A.Bool isDef) <- [KeyMap.lookup (Key.fromText "isDefault") o]
                         ]
            -- Exactly one entry is marked default: my-repo--agents-md.
            filter snd defaults `shouldBe` [("my-repo--agents-md", True)]
          _ -> expectationFailure "expected a JSON array"
#endif

    it "repo agents.md wins over a configured user default_agent (repo > user precedence)" $
#if defined(REMOTE_ONLY_UNTRUSTED)
      pendingWith "-f remote-only-untrusted has no local workdir"
#else
      withSystemTempDirectory "seal-api-session-agents" $ \tmp -> do
        (app, sid) <- mkSessionAgentsApp tmp (Just "user-agent")
        (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions", sid, "agents"])
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Array xs) -> do
            let defaults = [ (n, isDef)
                         | A.Object o <- V.toList xs
                         , Just (A.String n) <- [KeyMap.lookup (Key.fromText "name") o]
                         , Just (A.Bool isDef) <- [KeyMap.lookup (Key.fromText "isDefault") o]
                         ]
            -- The repo's agents-md wins (repo > user default_agent); the
            -- user's configured default (user-agent) is NOT marked default.
            filter snd defaults `shouldBe` [("my-repo--agents-md", True)]
            defaults `shouldNotSatisfy` (("user-agent", True) `elem`)
          _ -> expectationFailure "expected a JSON array"
#endif

    it "returns 404 for an unknown session id" $ do
      app <- apiApp <$> mkDepsFor fakePaths
      status <- runAppStatus app (testRequest methodGet ["api", "sessions", "99999999-000000-nope", "agents"])
      status `shouldBe` 404

    -- W6 RED (headline integration test): GET /api/sessions/:id/agents in
    -- mode=remote (with mkSessionExec injected with a stub-remote WorkdirFs
    -- seeded with a fixture repo's .agents/agents.md) returns ≥1 repo-local
    -- def. This is the user-visible success metric for the remote-workdir FS
    -- seam — repo-agent discovery works over the remote arm without a live
    -- SSH connection. The test injects adMkSessionExec = Just (const (pure
    -- stubExec)) so handleSessionAgents bypasses the real mkSessionExec
    -- (which would shell out over SSH) and uses the in-memory WorkdirFs
    -- instead.
    -- Bracketed unique dir for the same reason the local variants above are
    -- (this used to be a fixed /tmp path removed at the start of each call).
    it "GET /api/sessions/:id/agents in mode=remote discovers ≥1 repo-local def via stub-remote WorkdirFs"
      $ withSystemTempDirectory "seal-api-session-agents-remote" $ \tmp -> do
      let stateRoot = tmp </> "state"
          cacheRoot = tmp </> "cache"
          sessionRoot = stateRoot </> "sessions"
      createDirectoryIfMissing True stateRoot
      createDirectoryIfMissing True cacheRoot
      createDirectoryIfMissing True sessionRoot
      let sidTxt = "20260815-120000-rem"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          meta = fakeMeta { smId = sid }
      saveSessionMeta (fakePaths { spState = stateRoot, spCache = cacheRoot }) meta
      -- Seed a stub-remote WorkdirFs with a fixture repo carrying
      -- .agents/agents.md (the project-level def) + a sub-agent.
      let agentsMd = "---\nkind: agents\n---\n# Project\nDo good work.\n"
          fooMd = "---\nname: Foo Agent\nprovider: ollama\nmodel: llama3\nenabled: true\n---\nYou are a foo specialist.\n"
          rp :: T.Text -> RemotePath
          rp t = case mkRemotePath t of Right p -> p; Left _ -> error "bad remote path"
          seed = Map.fromList
            [ (rp ".", Directory ["my-repo"])
            , (rp "my-repo", Directory [".agents"])
            , (rp "my-repo/.agents", Directory ["agents.md", "agents"])
            , (rp "my-repo/.agents/agents.md", FileContent agentsMd)
            , (rp "my-repo/.agents/agents", Directory ["foo-agent"])
            , (rp "my-repo/.agents/agents/foo-agent", Directory ["agent.md"])
            , (rp "my-repo/.agents/agents/foo-agent/agent.md", FileContent fooMd)
            ]
          wfs = mkInMemWorkdirFs seed
          -- A stub SessionExec: the WorkdirFs is the in-memory seed; the
          -- UIOEnv carries the stub UntrustedIO (no real SSH). The workspace
          -- root is the stub's /workspace.
          stubExec = SessionExec
            { seUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
            , seWorkdirFs = wfs
            , seWorkspaceRoot = WorkspaceRoot "/workspace"
            }
      -- A user agent-def backend with one def "user-agent" (so the union is
      -- non-empty even without the workdir, proving the workdir defs are
      -- discovered on top).
      userAdb <- noneBackend
      case mkAgentDefId "user-agent" of
        Right uid -> adbUpdate userAdb (AgentDef
          { adId = uid, adName = "User Agent", adProvider = ""
          , adModel = ModelId "", adSystem = Just "user prompt"
          , adTools = AllowAll, adGroup = Nothing
          , adRole = Nothing, adDescription = Nothing
    , adAllowSpawn = Nothing
          , adCreatedAt = UTCTime (fromGregorian 2026 1 1) 0
          , adUpdatedAt = UTCTime (fromGregorian 2026 1 1) 0
          , adSession = mkSystemSessionId "manual" })
        Left _ -> expectationFailure "invalid user-agent id"
      tabsH <- newTabsHandle
      reg <- newHarnessRegistry
      uiState <- newUiStateHandle fakePaths
      skillsBackend <- Skill.noneBackend
      repoRegH <- mkFakeRepoRegistryHandle
      activeRef <- newIORef meta
      let paths = fakePaths { spState = stateRoot, spCache = cacheRoot }
          sr = SessionRuntime { srPaths = paths, srConfigPath = "", srActive = activeRef }
          deps = ApiDeps
            { adSessionRuntime = sr, adTabsHandle = tabsH
            , adHarnessRegistry = reg, adAdoptConsent = Just CcWeb
            , adAgentDefs = userAdb, adSkills = skillsBackend
            , adProviders = pure knownProviders, adUiState = uiState
            , adOllamaReadiness = noOllamaReadiness
            , adSend = Nothing, adDefaultAgent = pure Nothing
            , adBroker = Nothing, adTabCloseNotifier = noTabCloseNotifier
            , adRepoRegistry = repoRegH, adConfigRepo = openConfigRepo "/tmp/nonexistent-seal-test"
        , adAgentRegistry    = fakeAgentRegH
            , adVault = fakeLockedVaultRuntime, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps, adPaths = fakePaths
            , adWsHealth = pure (StreamHealth "up" 8081)
            , adSecurityConfig = pure (Right defaultSecurityConfig)
            , adMkSessionExec = Just (const (pure stubExec))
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
          app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions", sidTxt, "agents"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Array xs) -> do
          let names = [ n | A.Object o <- V.toList xs
                          , Just (A.String n) <- [KeyMap.lookup (Key.fromText "name") o] ]
          -- The repo-local defs (my-repo--agents-md, my-repo--foo-agent) are
          -- discovered via the stub-remote WorkdirFs, alongside the user def.
          names `shouldContain` ["my-repo--agents-md", "my-repo--foo-agent", "user-agent"]
          -- At least one repo-local def is present (the headline success metric).
          names `shouldSatisfy` any ("--agents-md" `T.isSuffixOf`)
        _ -> expectationFailure "expected a JSON array"
