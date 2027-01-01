{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.PatIngestionSpec (spec) where

import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Data.Aeson (object, (.=))
import Data.Aeson qualified as A
import Data.ByteString.Builder qualified as BSB
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime (..), fromGregorian)
import Network.HTTP.Types (methodPost, statusCode)
import Network.Wai
  ( Application, Request, defaultRequest, pathInfo, requestMethod, responseStatus
  , setRequestBodyChunks )
import Network.Wai.Internal (Response (..), ResponseReceived (..))
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.IO.Unsafe (unsafePerformIO)
import Test.Hspec

import Seal.Gateway.Stream (StreamHealth (..))
import Seal.Agent.Def.Backend (noneBackend)
import Seal.Command.Tab (noTabCloseNotifier)
import Seal.Config.Paths (SealPaths (..), sshAgentsDir)
import Seal.Config.Security (defaultSecurityConfig)
import Seal.Core.AllowList (AllowList (..))
import Seal.Core.Types (mkSessionId)
import Seal.Gateway.API (ApiDeps (..), apiApp)
import Seal.Gateway.Setup (stubSetupDeps)
import Seal.Git.Repo (openConfigRepo)
import Seal.Harness.Registry (newHarnessRegistry)
import Seal.ISA.Opcode (OpResult (..), Opcode, uoRun)
import Seal.ISA.Ops.Bin (binExecOp)
import Seal.Logging.Global (setGlobalLogger, unsetGlobalLogger)
import Seal.Logging.Logger (closeSealLogger, newSealLoggerWithScribe)
import Seal.Providers.Class (ToolResultPart (..))
import Seal.Providers.Registry (knownProviders)
import Seal.Security.Adoption (ConsentChannel (..))
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Security.Policy (AutonomyLevel (..), SecurityPolicy (..))
import Seal.Security.Vault (VaultHandle (vhGet))
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (SessionRuntime (..))
import Seal.Skills.Backend qualified as Skill (noneBackend)
import Seal.SourceControl.AgentRegistry (mkAgentRegistryHandle)
import Seal.SourceControl.Clone (CloneDeps (..))
import Seal.SourceControl.GithubKeys (pinnedGithubKnownHosts)
import Seal.SourceControl.Registry (RepoRegistryHandle, mkRepoRegistryHandle)
import Seal.Tabs (newTabsHandle)
import Seal.TestHelpers.FakeVault (makeFakeVaultRuntime)
import Seal.TestHelpers.ApiTestHarness (noOllamaReadiness)
import Seal.Tools.Args (textBinArg, textBinName)
import Seal.Tools.Exec.Abort (SessionAbortRegistry, newSessionAbortRegistry)
import Seal.Tools.Exec.FileExplorer (mkFailClosedFileExplorer)
import Seal.Tools.Exec.Types (getRemotePath)
import Seal.Tools.Exec.Capture (ExecOutput (..), emptyCaptureResult)
import Seal.Tools.Exec.UIO (runUIOWithEnv)
import Seal.Tools.Exec.UIO.Internal (mkTestUIOEnv)
import Seal.Tools.Exec.UntrustedIO (UntrustedIO (..), mkRemoteUntrustedIOStub)
import Seal.Tools.Ssh.Agent (SshAgentEnv (..), mkFakeSshAgentHandle)
import Seal.Vault.Commands (VaultRuntime (..))
import Seal.Web.UiState (newUiStateHandle)
import Seal.Cron.Store (CronStore (..))

import Katip (Severity (..), Scribe (..), Verbosity (V2), jsonFormat, permitItem)

testAbortReg :: SessionAbortRegistry
testAbortReg = unsafePerformIO newSessionAbortRegistry
{-# NOINLINE testAbortReg #-}

data GhRecordedExec = GhRecordedExec
  { greBinary     :: Text
  , greArgs       :: [Text]
  , greCwd        :: Maybe Text
  , greEnvExtras  :: [(String, String)]
  , greUsedGitEnv :: Bool
  , greUsedEnv    :: Bool
  , greUsedPlain  :: Bool
  } deriving stock (Eq, Show)

ghFakeUio :: IORef [GhRecordedExec] -> Text -> Text -> UntrustedIO
ghFakeUio seen remoteUrl finalOutput =
  mkRemoteUntrustedIOStub
    { uioBinExec = \_sink _cs bin args mCwd -> do
        let binText = textBinName bin
            argTexts = map textBinArg args
            output = if binText == "git" && "config" `elem` argTexts
                       then remoteUrl
                       else finalOutput
        modifyIORef' seen (++ [GhRecordedExec binText argTexts (fmap getRemotePath mCwd) [] False False True])
        pure (Right (ExecOutput output emptyCaptureResult 0))
    , uioBinExecEnv = \_sink extras _cs bin args mCwd -> do
        let binText = textBinName bin
            argTexts = map textBinArg args
        modifyIORef' seen (++ [GhRecordedExec binText argTexts (fmap getRemotePath mCwd) extras False True False])
        pure (Right (ExecOutput finalOutput emptyCaptureResult 0))
    , uioBinExecGitEnv = \_sink extras _mKnownHosts _cs bin args mCwd -> do
        let binText = textBinName bin
            argTexts = map textBinArg args
        modifyIORef' seen (++ [GhRecordedExec binText argTexts (fmap getRemotePath mCwd) extras True True False])
        pure (Right (ExecOutput finalOutput emptyCaptureResult 0))
    }

mkPatCloneDeps :: VaultRuntime -> RepoRegistryHandle -> IO CloneDeps
mkPatCloneDeps vr repoReg = do
  agentRegH <- mkAgentRegistryHandle "/tmp/seal-test-patingestion-agentreg"
  agentCallsRef <- newIORef []
  pure CloneDeps
    { cdVault = vr
    , cdRepoReg = repoReg
    , cdSshAgent = mkFakeSshAgentHandle agentCallsRef (SshAgentEnv "/tmp/fake" "0")
    , cdAgentRegistry = agentRegH
    , cdPinnedKnownHosts = pinnedGithubKnownHosts
    , cdKeyfilesDir = "/tmp/seal-test-patingestion-keyfiles"
    , cdIsRemote = False
    }

testPost :: [Text] -> BL.ByteString -> IO Request
testPost = testWithBody methodPost

testWithBody :: BC.ByteString -> [Text] -> BL.ByteString -> IO Request
testWithBody mth path body = do
  usedRef <- newIORef False
  let readChunk = do
        already <- readIORef usedRef
        if already
          then pure BC.empty
          else do writeIORef usedRef True
                  pure (BL.toStrict body)
  pure (setRequestBodyChunks readChunk (defaultRequest { requestMethod = mth, pathInfo = path }))

runAppBody :: Application -> Request -> IO (Int, BL.ByteString)
runAppBody app req = do
  mv <- newEmptyMVar
  _rr <- app req (\resp -> do
    let st = statusCode (responseStatus resp)
        body = case resp of
          ResponseBuilder _ _ b -> BSB.toLazyByteString b
          _ -> BL.fromStrict BC.empty
    putMVar mv (st, body)
    pure ResponseReceived)
  takeMVar mv

mkCaptureScribe :: IO (Scribe, IORef [Text])
mkCaptureScribe = do
  ref <- newIORef []
  let scribe = Scribe
        { liPush = \item -> do
            let rendered = jsonFormat False V2 item
            modifyIORef' ref (T.pack (show rendered) :)
        , scribePermitItem = permitItem DebugS
        , scribeFinalizer = pure ()
        }
  pure (scribe, ref)

withCaptureGlobalLogger :: IO a -> IO (a, [Text])
withCaptureGlobalLogger action = do
  (scribe, ref) <- mkCaptureScribe
  logger <- newSealLoggerWithScribe scribe DebugS
  setGlobalLogger logger
  result <- action
  closeSealLogger logger
  lines_ <- readIORef ref
  unsetGlobalLogger
  pure (result, lines_)

fakePaths :: SealPaths
fakePaths = SealPaths
  { spHome = "", spState = "", spConfig = "", spKeys = "", spCache = "" }

fakeMeta :: SessionMeta
fakeMeta =
  let sid = case mkSessionId "test" of Right s -> s; Left _ -> error "sid"
  in SessionMeta sid "ollama" "llama3" "cli" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
       Nothing
       (UTCTime (fromGregorian 2026 1 1) 0) (UTCTime (fromGregorian 2026 1 1) 0) False False

mkVaultDeps :: VaultRuntime -> FilePath -> IO (ApiDeps, RepoRegistryHandle)
mkVaultDeps vr tmp = do
  tabsH <- newTabsHandle
  reg   <- newHarnessRegistry
  adb   <- noneBackend
  skills <- Skill.noneBackend
  activeRef <- newIORef fakeMeta
  let paths = fakePaths { spState = tmp }
  uiState <- newUiStateHandle paths
  repoRegH <- mkRepoRegistryHandle (tmp </> "repos.toml")
  agentRegH <- mkAgentRegistryHandle (sshAgentsDir paths)
  let sr = SessionRuntime { srPaths = paths, srConfigPath = "", srActive = activeRef }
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
        , adRepoRegistry     = repoRegH
        , adAgentRegistry    = agentRegH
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
  pure (deps, repoRegH)

testOp :: Opcode
testOp = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []

ghPrCreateInput :: A.Value
ghPrCreateInput = object
  [ "binary" .= ("gh" :: Text)
  , "args" .= (["pr", "create"] :: [Text])
  ]

runOp :: UntrustedIO -> CloneDeps -> Opcode -> A.Value -> IO OpResult
runOp uio deps op input =
  runUIOWithEnv (mkTestUIOEnv uio deps) (uoRun op input)

-- | Get the @n@th recorded exec (0-indexed) after asserting there are at
-- least @n+1@ entries. Test-only partial (the test owns the invariant).
getExec :: IORef [GhRecordedExec] -> Int -> IO GhRecordedExec
getExec ref idx = do
  recorded <- readIORef ref
  case drop idx recorded of
    (e : _) -> pure e
    _       -> error ("getExec: expected at least " <> show (idx + 1) <> " entries (test invariant violation)")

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
spec = describe "Seal.Gateway.PatIngestion (cross-layer integration)" $ do

  it "POST /api/repos with token: \"xyz\" → 201; vault has xyz; repos.toml has no xyz; BIN_EXEC gh injects GH_TOKEN=xyz" $
    withSystemTempDirectory "seal-patingestion" $ \tmp -> do
      vr <- makeFakeVaultRuntime []
      (deps, repoRegH) <- mkVaultDeps vr tmp
      let app = apiApp deps

      req <- testPost ["api", "repos"]
        (A.encode (A.object
          [ "id"       .= ("test" :: Text)
          , "url"      .= ("git@github.com:owner/test.git" :: Text)
          , "vcs_kind" .= ("github" :: Text)
          , "credential" .= A.object
              [ "kind"      .= ("pat" :: Text)
              , "vault_key" .= ("seal-pat-test" :: Text)
              ]
          , "token"    .= ("xyz" :: Text)
          ]))
      ((status, body), logLines) <- withCaptureGlobalLogger (runAppBody app req)

      status `shouldBe` 201
      let bodyText = T.pack (BC.unpack (BL.toStrict body))
      "xyz" `T.isInfixOf` bodyText `shouldBe` False

      let allLogs = T.unlines logLines
      "xyz" `T.isInfixOf` allLogs `shouldBe` False

      mh <- readIORef (vrHandleRef vr)
      case mh of
        Just vh -> vhGet vh "seal-pat-test" `shouldReturn` Right "xyz"
        Nothing -> expectationFailure "vault handle missing"

      tomlExists <- doesFileExist (tmp </> "repos.toml")
      tomlExists `shouldBe` True
      tomlBytes <- BL.readFile (tmp </> "repos.toml")
      let tomlText = T.pack (BC.unpack (BL.toStrict tomlBytes))
      "xyz" `T.isInfixOf` tomlText `shouldBe` False

      seen <- newIORef []
      let registeredUrl = "git@github.com:owner/test.git\n"
          uio = ghFakeUio seen registeredUrl "done\n"
      cloneDeps <- mkPatCloneDeps vr repoRegH
      result <- runOp uio cloneDeps testOp ghPrCreateInput

      orIsError result `shouldBe` False
      orParts result `shouldBe` [TrpText "done\n"]

      recorded <- readIORef seen
      length recorded `shouldBe` 2
      preflight <- getExec seen 0
      greBinary preflight `shouldBe` "git"
      greArgs preflight `shouldBe` ["config", "--get", "remote.origin.url"]
      greUsedPlain preflight `shouldBe` True
      ghExec <- getExec seen 1
      greBinary ghExec `shouldBe` "gh"
      greArgs ghExec `shouldBe` ["pr", "create"]
      greUsedEnv ghExec `shouldBe` True
      greUsedGitEnv ghExec `shouldBe` False
      greUsedPlain ghExec `shouldBe` False
      lookup "GH_TOKEN" (greEnvExtras ghExec) `shouldBe` Just "xyz"
