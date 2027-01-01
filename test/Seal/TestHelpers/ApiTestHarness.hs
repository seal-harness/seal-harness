{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.TestHelpers.ApiTestHarness
  (
    runApiTest
  , runApiTestOpts
  , ApiTestOptions (..)
  , defaultApiTestOptions
  , runApiTestLocal
  , runApiTestRemote
  , ApiTestEnv (..)
  , callApiNewTab
  , callSetupRepoRaw
  , sendMsgToSession
  , sendMsgToSessionRaw
  , postApiJson
  , getApiJson
  , getTranscript
  , waitForTranscript
  , assertTranscriptContains
  , setScript
  , noOllamaReadiness
  , uemLabel
  , ghEnvMarkerName
  , readGhEnvMarker
  , DummyRepoConfig (..)
  , DummyRepo (..)
  , setupDummyRepo
  , readFileStrict
  , isInfixOfStr
  , testPatToken
  , stubChildWorker
  ) where

import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Concurrent (threadDelay)
import Seal.Session.ExecCache (newSessionExecCache)
import Control.Monad (when, void, unless)
import Control.Exception (catch, SomeException)
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Builder qualified as BSB
import Data.Char (isAsciiLower, isAsciiUpper, isSpace)
import Data.Foldable (toList)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.Maybe (fromMaybe, mapMaybe, maybeToList)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime (..), fromGregorian)
import Network.Info (NetworkInterface (..), getNetworkInterfaces, ipv4)
import Network.HTTP.Client (defaultManagerSettings, newManager)
import Network.HTTP.Types (methodGet, methodPost, statusCode)
import Network.Wai
  ( Application, Request, defaultRequest, pathInfo
  , requestMethod, responseStatus, setRequestBodyChunks )
import Network.Wai.Internal (ResponseReceived (..), Response (..))
import System.Directory
  ( createDirectoryIfMissing, doesFileExist, findExecutable
  , getHomeDirectory, getTemporaryDirectory )
import System.Exit (ExitCode (..))
import System.FilePath ((</>), takeDirectory)
import System.IO.Temp (withSystemTempDirectory)
import System.Process (readCreateProcessWithExitCode, proc, CreateProcess (..))
import Test.Hspec
  ( Spec, SpecWith, describe, it, pendingWith )

import Seal.Channel.Cli (Backends (..), newBackends)
import Seal.Command.Provider (ProviderRuntime (..))
import Seal.Command.Spec (mkRegistry)
import Seal.Command.Tab (noTabCloseNotifier)
import Seal.Config.File (updateRuntimeConfig, DelegationFileConfig (..), rcDelegation, rcMaxTurns)
import Seal.Config.Paths
  ( SealPaths (..), machinesFilePath, securityFilePath
  , sshAgentsDir )
import Seal.Config.Security
  ( SecurityConfig (..), UntrustedExecFileConfig (..), defaultSecurityConfig
  , WriteMode (PreserveCredentials), saveSecurityConfig )
import Seal.Core.Types (ModelId (..), OpName (..), ToolCallId (..), mkSessionId)
import Seal.Gateway.API (ApiDeps (..), apiApp)
import Seal.Gateway.Setup (stubSetupDeps)
import Seal.Gateway.Attachments (newAttachmentStore)
import Seal.Gateway.Send (SendDeps (..), newSessionWakeMutex)
import Seal.Gateway.Stream (StreamHealth (..))
import Seal.Gateway.StreamBroker (newStreamBroker)
import Seal.Git.Repo (ensureConfigRepo, openConfigRepo)
import Seal.Handles.AskReply (newApprovalCache, newAskReplyStore)
import Seal.Harness.Registry (newHarnessRegistry)
import Seal.Harness.Tmux (mkRealTmuxRunner)
import Seal.Ingest (emptyChain)
import Seal.Logging.Logger (testSealLogger)
import Seal.Providers.Class
  ( CompletionResponse (..), ContentBlock (..), Provider (..), SomeProvider (..)
  , StopReason (..), Usage (..) )
import Seal.Providers.OllamaReadiness (OllamaReadiness (..))
import Seal.Providers.Registry (knownProviders)
import Seal.Security.Adoption (ConsentChannel (..))
import Seal.Security.Policy qualified as Policy (AutonomyLevel (Full))
import Seal.Session.Lock (newSessionLocks, newReplyRegistry, sessionTurnInFlight)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (SessionRuntime (..))
import Seal.SourceControl.Repo
  ( RepoCredential (..), SourceRepo (..), VcsKind (..), mkRepoId )
import Seal.SourceControl.AgentRegistry (mkAgentRegistryHandle)
import Seal.SourceControl.Registry (RepoRegistryHandle (..))
import Seal.TestHelpers.FakeVault (makeFakeVaultRuntime)
import Seal.TestHelpers.ScriptProvider (ScriptProvider (..))
import Seal.Agent.Runtime.Delegation
  ( AgentWorkerBuilder, ChildWorkerOutcome (..), ChildExitReason (..)
  , ChildProviderInfo (..) )
import Seal.Tools.Exec.Abort (newSessionAbortRegistry)
import Seal.ISA.RepeatDetect (newSessionRepeatRegistry)
import Seal.Tools.Exec.Remote (RemoteRunner (..))
import Seal.Tools.Exec.Types (ExecError (..))
import Seal.Tools.Exec.FileExplorer (mkFailClosedFileExplorer)
import Seal.Tabs (newTabsHandle)
import Seal.Web.UiState (newUiStateHandle)
import Seal.Memory.Embedding (nullEmbeddingBackend)
import Seal.Cron.Store (CronStore (..))

noOllamaReadiness :: Text -> IO OllamaReadiness
noOllamaReadiness _ = pure RdPending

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

data ApiTestEnv = ApiTestEnv
  { ateApp         :: Application
  , ateDeps        :: ApiDeps
  , atePaths       :: SealPaths
  , ateIsRemote    :: Bool
    -- ^ Whether this fixture runs every untrusted call on a separate machine
    -- ^ Which untrusted executor wiring this environment uses. The test
    -- body must NOT branch on this for assertions — both modes must assert
    -- the same contract. It exists so fixtures can observe the executor's
    -- own boundary (local: process env; remote: composed ssh command) and
    -- so diagnostics can label output.
  , ateProviderRef :: IORef [CompletionResponse]
  , ateDummyRepo   :: Maybe DummyRepo
  , ateCapturedSshArgv :: Maybe (IORef [([String], Maybe ByteString)])
  }

uemLabel :: Bool -> Text
uemLabel isRemote = if isRemote then "remote" else "local"

testPatToken :: Text
testPatToken = "seal-test-pat-token-12345"

data ApiTestOptions = ApiTestOptions
  { atoFakeRemoteRunner :: Bool
  , atoChildWorker :: Maybe AgentWorkerBuilder
  , atoStubWorkerFromDepth :: Int
  , atoChildProvider :: Bool
  , atoChildOnlyProvider :: Bool
  , atoMaxTurnsConfig :: Maybe Int
  , atoDelegationConfig :: Maybe DelegationFileConfig
  }

newtype ForeverToolProvider = ForeverToolProvider (IORef Int)

instance Provider ForeverToolProvider where
  complete (ForeverToolProvider nRef) _ = do
    n <- atomicModifyIORef' nRef (\k -> (k + 1, k))
    pure (Right (CompletionResponse
      [ CbToolUse (ToolCallId ("t" <> T.pack (show n))) (OpName "SHELL_EXEC")
          (A.object ["command" .= ("true" :: Text)]) ]
      StopToolUse (Usage 0 0)))
  listModels _ = pure (Right [])

defaultApiTestOptions :: ApiTestOptions
defaultApiTestOptions = ApiTestOptions
  { atoFakeRemoteRunner = False
  , atoChildWorker = Nothing
  , atoStubWorkerFromDepth = 2
  , atoChildProvider = False
  , atoChildOnlyProvider = False
  , atoMaxTurnsConfig = Nothing
  , atoDelegationConfig = Nothing
  }

data DummyRepoConfig = DummyRepoConfig
  { drcRepoId     :: Text
  , drcCredential :: RepoCredential
  }

data DummyRepo = DummyRepo
  { drBareRepoPath :: FilePath
  , drRepo         :: SourceRepo
  , drKeyfilePath  :: Maybe FilePath
  , drCleanup      :: IO ()
  }

setupDummyRepo :: FilePath -> DummyRepoConfig -> IO DummyRepo
setupDummyRepo tmp cfg = do
  let repoIdText = drcRepoId cfg
      bareRepoPath = tmp </> "bare.git"
      keyfilesDir = tmp </> "state" </> "repos" </> "keys"
      keyfilePath = keyfilesDir </> T.unpack repoIdText
  createDirectoryIfMissing True keyfilesDir

  runProc "git" ["init", "--bare", bareRepoPath] Nothing

  currentUser <- whoami

  (ec, _, err) <- readCreateProcessWithExitCode
    (proc "ssh-keygen"
      [ "-t", "ed25519"
      , "-f", keyfilePath
      , "-N", ""
      , "-C", "seal-test"
      ]) ""
  case ec of
    ExitFailure _ -> error ("setupDummyRepo: ssh-keygen failed: " <> err)
    ExitSuccess -> pure ()

  homeDir <- getHomeDirectory
  let sshDir = homeDir </> ".ssh"
      authorizedKeysPath = sshDir </> "authorized_keys"
      pubKeyPath = keyfilePath <> ".pub"
  createDirectoryIfMissing True sshDir
  pubKey <- readFileStrict pubKeyPath
  appendFile authorizedKeysPath (pubKey <> "\n")

  scanHost <- selfHostName
  (scanEc, scanOut, _) <- readCreateProcessWithExitCode
    (proc "ssh-keyscan" ["-t", "ed25519", scanHost]) ""
  let knownHostsPath = tmp </> "exec-known-hosts"
  case scanEc of
    ExitFailure _ -> writeFile knownHostsPath ""
    ExitSuccess -> writeFile knownHostsPath scanOut

  let sshUrl = T.pack (currentUser <> "@localhost:" <> bareRepoPath)
      rid = case mkRepoId repoIdText of Right i -> i; Left e -> error (show e)
      repo = SourceRepo
        { srId = rid
        , srUrl = sshUrl
        , srVcsKind = VcsGitHub
        , srCredential = drcCredential cfg
        , srDeployKeyPublic = Nothing
        , srKeyfilePath = Nothing
        }

  pure DummyRepo
    { drBareRepoPath = bareRepoPath
    , drRepo = repo
    , drKeyfilePath = Just keyfilePath
    , drCleanup = do
        exists <- doesFileExist authorizedKeysPath
        when exists $ do
          content <- readFileStrict authorizedKeysPath
          let filtered = unlines (filter (not . isInfixOfStr pubKey) (lines content))
          writeFile authorizedKeysPath filtered
    }

runApiTest
  :: Maybe DummyRepoConfig
  -> (ApiTestEnv -> IO ())
  -> Spec
runApiTest mRepoCfg =
  runApiTestOpts mRepoCfg defaultApiTestOptions

runApiTestOpts
  :: Maybe DummyRepoConfig
  -> ApiTestOptions
  -> (ApiTestEnv -> IO ())
  -> Spec
runApiTestOpts mRepoCfg opts body = do
  describe "local mode" $ runApiTestLocal mRepoCfg opts body
  describe "remote mode" $ runApiTestRemote mRepoCfg opts body

runApiTestLocal
  :: Maybe DummyRepoConfig
  -> ApiTestOptions
  -> (ApiTestEnv -> IO ())
  -> SpecWith ()
#if defined(REMOTE_ONLY_UNTRUSTED)
runApiTestLocal _ _ _ =
  it "local (omitted from this build)" $
    pendingWith "-f remote-only-untrusted omits the local untrusted executor"
#else
runApiTestLocal mRepoCfg opts body = it "local" $ do
  withSystemTempDirectory "seal-api-test" $ \tmp -> do
    mRepo <- traverse (setupDummyRepo tmp) mRepoCfg
    env <- buildTestEnv tmp False mRepo opts
    body env
#endif

runApiTestRemote
  :: Maybe DummyRepoConfig
  -> ApiTestOptions
  -> (ApiTestEnv -> IO ())
  -> SpecWith ()
runApiTestRemote mRepoCfg opts body = it "remote" $ do
  let runBody = withSystemTempDirectory "seal-api-test" $ \tmp -> do
          mRepo <- traverse (setupDummyRepo tmp) mRepoCfg
          env <- buildTestEnv tmp True mRepo opts
          body env
  keygenExe <- findExecutable "ssh-keygen"
  case keygenExe of
    Nothing -> pendingWith "ssh-keygen not available"
    Just _ ->
      if atoFakeRemoteRunner opts
        then do
          host <- selfHostName
          if host == "localhost"
            then pendingWith "no non-loopback interface; a machine list naming this host is refused"
            else runBody
        else do
          agentExe <- findExecutable "ssh-agent"
          keyscanExe <- findExecutable "ssh-keyscan"
          sshdExe <- findExecutable "sshd"
          case (agentExe, keyscanExe, sshdExe) of
            (Nothing, _, _) -> pendingWith "ssh-agent not available"
            (_, Nothing, _) -> pendingWith "ssh-keyscan not available"
            (_, _, Nothing) -> pendingWith "sshd not available (cannot SSH to localhost)"
            _ -> do
              sshWorks <- testSshToLocalhost
              if not sshWorks
                then pendingWith "SSH to localhost not working (sshd not running or pubkey auth not configured)"
                else runBody

buildTestEnv
  :: FilePath -> Bool -> Maybe DummyRepo -> ApiTestOptions
  -> IO ApiTestEnv
buildTestEnv tmp isRemoteMode mRepo opts = do
  let stateRoot  = tmp </> "state"
      configRoot = tmp </> "config"
      sessionRoot = stateRoot </> "sessions"
  createDirectoryIfMissing True stateRoot
  createDirectoryIfMissing True configRoot
  createDirectoryIfMissing True sessionRoot
  createDirectoryIfMissing True (tmp </> "cache")
  ensureConfigRepo configRoot
  case atoDelegationConfig opts of
    Nothing -> pure ()
    Just dfc -> do
      _ <- updateRuntimeConfig (configRoot </> "config.toml")
             (\rc -> rc { rcDelegation = Just dfc })
      pure ()
  case atoMaxTurnsConfig opts of
    Nothing -> pure ()
    Just n -> do
      _ <- updateRuntimeConfig (configRoot </> "config.toml")
             (\rc -> rc { rcMaxTurns = Just n })
      pure ()
  let configRepo = openConfigRepo configRoot
  backends <- newBackends (SealPaths { spHome = configRoot, spState = configRoot </> "state", spConfig = configRoot, spKeys = configRoot </> "keys", spCache = configRoot </> "cache" }) configRepo nullEmbeddingBackend
  wakeMutex <- newSessionWakeMutex
  tabsH <- newTabsHandle
  reg <- newHarnessRegistry
  tmuxR <- mkRealTmuxRunner
  askReply <- newAskReplyStore 0
  approvals <- newApprovalCache
  testReplies <- newReplyRegistry
  testLocks <- newSessionLocks
  testAbortReg <- newSessionAbortRegistry
  broker <- newStreamBroker 10
  testRepeatReg <- newSessionRepeatRegistry

  let paths = SealPaths
        { spHome = tmp, spState = stateRoot, spConfig = configRoot
        , spKeys = tmp </> "keys", spCache = tmp </> "cache"
        }
  providerRef <- newIORef []

  let mVaultSeed = case mRepo of
        Just dr -> case srCredential (drRepo dr) of
          CredDeployKey vk -> Just (vk, "")
          CredPat vk       -> Just (vk, TE.encodeUtf8 testPatToken)
          _                -> Nothing
        Nothing -> Nothing
  vaultRt <- makeFakeVaultRuntime (maybeToList mVaultSeed)

  let testTime = UTCTime (fromGregorian 2026 1 1) 0
      meta0 = SessionMeta
        { smId = case mkSessionId "test" of Right s -> s; Left _ -> error "sid"
        , smProvider = "ollama", smModel = "llama3.2", smChannel = "web"
        , smParent = Nothing, smAgent = Nothing, smSystemOverride = Nothing
        , smAgentName = Nothing, smDescription = Nothing, smSealFrontMatter = True
        , smRepoUrl = Nothing, smMachine = Nothing, smRepoBranch = Nothing
        , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
        , smCreatedAt = testTime, smLastActive = testTime
        }
  activeRef <- newIORef meta0
  let sr = SessionRuntime
        { srPaths = paths, srConfigPath = configRoot </> "config.toml"
        , srActive = activeRef }
  uiState <- newUiStateHandle paths
  mgr <- newManager defaultManagerSettings
  cntRef <- newIORef 0

  let rt = vaultRt
      pr = ProviderRuntime
        { prConfigPath = configRoot </> "config.toml", prVault = rt
        , prManager = mgr, prCallCounter = cntRef
        , prOllamaReadiness = noOllamaReadiness }

  let resolveStub :: SessionMeta -> IO (Either Text (SomeProvider, ModelId))
      resolveStub _ = pure (Right (SomeProvider (ScriptProvider providerRef), ModelId "test-model"))

  let repos = maybeToList (drRepo <$> mRepo)
      repoRegH = RepoRegistryHandle
        { rrhList = pure (Right repos)
        , rrhMutate = \_ -> pure (Right ())
        }
  agentRegH <- mkAgentRegistryHandle (sshAgentsDir paths)

  -- Security config: remote mode means allow_localhost = false. Write it to
  -- security.toml so runTurnBody picks it up (the turn engine loads
  -- SecurityConfig from disk, not from ApiDeps).
  --
  -- The SSH coordinates do NOT go here any more: they are a named machine in
  -- machines.toml, which 'writeRemoteMachinesToml' writes below. That is what
  -- the feature under test is for — one file for the policy, one for the hosts.
  currentUser <- if isRemoteMode then whoami else pure ""
  let mKeyfilePath = mRepo >>= drKeyfilePath
      secCfg = if isRemoteMode
        then buildRemoteSecurityConfig
        else defaultSecurityConfig
  _ <- saveSecurityConfig (securityFilePath paths) secCfg PreserveCredentials
  when isRemoteMode $ do
    host <- T.pack <$> selfHostName
    writeRemoteMachinesToml paths tmp currentUser host mKeyfilePath

  logger <- testSealLogger
  execCache <- newSessionExecCache
  attachmentStore <- newAttachmentStore
  mCaptureRef <- if isRemoteMode && atoFakeRemoteRunner opts
    then Just <$> newIORef []
    else pure Nothing
  mRunner <- case mCaptureRef of
    Just ref -> Just <$> mkSetupRepoFakeRunner (spHome paths </> ghEnvMarkerName) ref
    Nothing  -> pure Nothing
  let sendDeps = SendDeps
        { sdPaths = paths
        , sdVault = rt        , sdTurnComplete = \_ _ -> pure ()
        , sdRepoReg = repoRegH
        , sdAgentReg = agentRegH
        , sdProvider = pr
        , sdSession = sr
        , sdBackends = backends
        , sdConfigRepo = configRepo
        , sdPreprocess = emptyChain
        , sdRegistry = mkRegistry []
        , sdResolve = resolveStub
        , sdAutonomy = Policy.Full
        , sdBroker = Just broker
        , sdHarnessRegistry = reg
        , sdTmuxRunner = tmuxR
        , sdHttpManager = Just mgr
        , sdAskReply = askReply
        , sdApprovals = approvals
        , sdReplies = testReplies
        , sdLocks = testLocks
        , sdAbortReg = testAbortReg
        , sdRepeatReg = testRepeatReg
        , sdTabsHandle = tabsH
        , sdLogger = logger
        , sdIsRemote = isRemoteMode
        , sdExecCache = execCache
        , sdRemoteRunner = mRunner
        , sdHostKeyAdoption = Nothing
        , sdAttachments = attachmentStore
        , sdMkWorker = atoChildWorker opts
        , sdMkWorkerStubDepth = atoStubWorkerFromDepth opts
        , sdWakeMutex = wakeMutex
        , sdEnableIdleWake = False
        , sdOnTurnFailure = Nothing
        , sdOnProviderAnswered = Nothing
        , sdResolveProviderOverride =
            if atoChildOnlyProvider opts
              then Just (\_ -> do
                nRef <- newIORef 0
                pure (Right (SomeProvider (ForeverToolProvider nRef), ModelId "test-model", ChildProviderInfo "test" Nothing Nothing)))
              else if atoChildProvider opts
                then Just (\_ -> pure (Right (SomeProvider (ScriptProvider providerRef), ModelId "test-model", ChildProviderInfo "test" Nothing Nothing)))
                else Nothing
        }
      deps = ApiDeps
        { adSessionRuntime = sr
        , adTabsHandle = tabsH
        , adHarnessRegistry = reg
        , adAdoptConsent = Just CcWeb
        , adAgentDefs = bAgentDefs backends
        , adSkills = bSkills backends
        , adProviders = pure knownProviders
        , adOllamaReadiness = noOllamaReadiness
        , adUiState = uiState
        , adSend = Just sendDeps
        , adDefaultAgent = pure Nothing
        , adBroker = Just broker
        , adTabCloseNotifier = noTabCloseNotifier
        , adRepoRegistry = repoRegH
        , adAgentRegistry = agentRegH
        , adConfigRepo = configRepo
        , adVault = rt, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps
        , adPaths = paths
        
        , adWsHealth = pure (StreamHealth "up" 8081)
        , adAbortReg = testAbortReg
        , adCronStore = stubCronStore
        , adSecurityConfig = pure (Right secCfg)
        , adMkSessionExec = Nothing
        , adFileExplorer = mkFailClosedFileExplorer
        , adFileExplorerEnabled = False
        , adPreviewOrigin = Nothing
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304
, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
        }
      app = apiApp deps
  pure ApiTestEnv
    { ateApp = app
    , ateDeps = deps
    , atePaths = paths
    , ateIsRemote = isRemoteMode
    , ateProviderRef = providerRef
    , ateDummyRepo = mRepo
    , ateCapturedSshArgv = mCaptureRef
    }

ghEnvMarkerName :: FilePath
ghEnvMarkerName = "gh-invocation.env"

readGhEnvMarker :: FilePath -> IO [(Text, Text)]
readGhEnvMarker path = do
  exists <- doesFileExist path
  if not exists
    then error ("readGhEnvMarker: no gh invocation was observed (missing " <> path <> ")")
    else do
      content <- readFileStrict path
      pure [ (T.pack k, T.dropAround (== '\'') (T.pack v))
           | l <- lines content
           , not (null l)
           , let (k, rest) = break (== '=') l
           , not (null rest)
           , let v = drop 1 rest
           ]

mkSetupRepoFakeRunner
  :: FilePath
  -> IORef [([String], Maybe ByteString)]
  -> IO RemoteRunner
mkSetupRepoFakeRunner markerPath ref = do
  cloneCredOkRef <- newIORef False
  let record argv mStdin = case reverse argv of
        (cmd : _) -> do
          modifyIORef' ref (++ [(argv, mStdin)])
          respondGhFake markerPath cloneCredOkRef cmd mStdin
        [] -> pure (Right "")
  pure RemoteRunner
    { runRemote      = \_sink argv -> record argv Nothing
    , runRemoteStdin = \_sink argv stdin -> record argv (Just stdin)
    , runRemoteStdinEnv = \_sink _env argv stdin -> record argv (Just stdin)
    , runRemoteEnv   = \_sink _env argv -> record argv Nothing
    , runRemoteStream = \argv _action -> record argv Nothing >> pure (Left ExecRemoteUnreachable)
    , runRemoteBytes = \argv -> record argv Nothing >> pure (Right ("", False))
    }

respondGhFake
  :: FilePath -> IORef Bool -> String -> Maybe ByteString -> IO (Either ExecError Text)
respondGhFake markerPath cloneCredOkRef cmdStr mStdin = do
  let cmd = T.pack cmdStr
  case () of
    _ | "remote.origin.url" `T.isInfixOf` cmd -> pure (Right "__NONE__\n")
      | "__OK__" `T.isInfixOf` cmd -> do
          ok <- readIORef cloneCredOkRef
          pure (Right (if ok then "__OK__\n" else "__MISSING__\n"))
      | otherwise -> case parseGhCloneCmd cmd mStdin of
          Nothing -> pure (Right "")
          Just (url, effEnv) -> do
            appendFile markerPath (ghMarkerLines url effEnv)
            writeIORef cloneCredOkRef (ghCredsOk effEnv)
            pure (Right "Cloning into 'seal-test'...\n")

ghCredsOk :: [(Text, Text)] -> Bool
ghCredsOk effEnv =
  lookup "GH_TOKEN" effEnv == Just testPatToken
  && lookup "GIT_TERMINAL_PROMPT" effEnv == Just "0"

parseGhCloneCmd :: Text -> Maybe ByteString -> Maybe (Text, [(Text, Text)])
parseGhCloneCmd cmd mStdin
  | "sh -c " `T.isInfixOf` cmd = parseStdinGhCloneCmd cmd mStdin
  | otherwise = parseEnvGhCloneCmd cmd

parseStdinGhCloneCmd :: Text -> Maybe ByteString -> Maybe (Text, [(Text, Text)])
parseStdinGhCloneCmd cmd mStdin = do
  stdin <- mStdin
  let segments = T.splitOn " && " cmd
      shSegment = case reverse segments of (s : _) -> s; [] -> cmd
      fullInner = T.dropEnd 1 (T.drop (T.length "sh -c '") shSegment)
      unescaped = T.replace "'\\''" "'" fullInner
  let parts = T.splitOn "; " unescaped
      readKeys = [ T.drop (T.length "read -r ") p
                 | p <- parts, "read -r " `T.isPrefixOf` p
                 ]
      stdinLines = T.lines (TE.decodeUtf8Lenient stdin)
  let effEnv = zip (map T.strip readKeys) stdinLines
  case [ T.drop (T.length "exec ") p | p <- parts, "exec " `T.isPrefixOf` p ] of
    (execCmd : _) -> do
      url <- T.stripPrefix "gh repo clone '" execCmd
      pure (T.takeWhile (/= '\'') url, effEnv)
    [] -> Nothing

parseEnvGhCloneCmd :: Text -> Maybe (Text, [(Text, Text)])
parseEnvGhCloneCmd cmd = case reverse (T.splitOn " && " cmd) of
  [] -> Nothing
  (final : _) -> do
    afterEnv <- T.stripPrefix "env " final
    let ws = T.words afterEnv
        (assigns, rest) = span isAssign ws
        effEnv = mapMaybe parseAssign assigns
        trailing = T.unwords rest
    url <- T.stripPrefix "gh repo clone '" trailing
    pure (T.takeWhile (/= '\'') url, effEnv)
  where
    isAssign w = case T.uncons w of
      Just (c, _) -> c /= '\'' && T.any (== '=') w && "=" `T.isPrefixOf` T.dropWhile isNameChar w
      Nothing     -> False
    isNameChar c = isAsciiLower c || isAsciiUpper c || c == '_'
    parseAssign w = case T.breakOn "=" w of
      (k, v) | not (T.null k), "='" `T.isPrefixOf` v ->
        Just (k, T.takeWhile (/= '\'') (T.drop 2 v))
      _ -> Nothing

ghMarkerLines :: Text -> [(Text, Text)] -> String
ghMarkerLines url effEnv = T.unpack (T.concat
  [ "URL='" <> url <> "'\n"
  , "GH_TOKEN='" <> fromMaybe "" (lookup "GH_TOKEN" effEnv) <> "'\n"
  , "GIT_TERMINAL_PROMPT='" <> fromMaybe "" (lookup "GIT_TERMINAL_PROMPT" effEnv) <> "'\n"
  ])

buildRemoteSecurityConfig :: SecurityConfig
buildRemoteSecurityConfig =
  defaultSecurityConfig
    { scUntrustedExec = Just (UntrustedExecFileConfig False False) }

-- | The @machines.toml@ half of the remote fixture: one machine named
-- @default@, whose coordinates point at the local sshd the fixture starts.
--
-- @host@ must NOT be a loopback form. Resolution's loopback guard refuses a
-- machine whose host is @localhost@, @127.0.0.0/8@, @::1@ and the unspecified
-- addresses (that is DW-5), so a fixture describing a separate machine cannot
-- spell one of those — the fixture would then be exercising a configuration the
-- product rejects, and every remote test would fail-closed for the wrong
-- reason. @exec.internal@ is a name that resolves nowhere: the fake runner
-- never dials, it only records the argv, so the name is free to be honest.
--
-- The identity (private key) must be set so @sshExecArgv@ passes @-i <key>@.
-- Without it SSH falls back to the default keys and the agent, neither of which
-- has the test key.
writeRemoteMachinesToml
  :: SealPaths -> FilePath -> String -> Text -> Maybe FilePath -> IO ()
writeRemoteMachinesToml paths tmp user host mKeyfilePath = do
  let path = machinesFilePath paths
  createDirectoryIfMissing True (takeDirectory path)
  TIO.writeFile path $ T.unlines $
    [ "default = \"default\""
    , "[machines.default]"
    , "host = \"" <> host <> "\""
    , "user = \"" <> T.pack user <> "\""
    ]
    <> maybe [] (\k -> [ "identity = \"" <> T.pack k <> "\"" ]) mKeyfilePath
    <> [ "workspace = \"" <> T.pack (tmp </> "cache" </> "remote-workspace") <> "\"" ]

selfHostName :: IO String
selfHostName = do
  addrs <- map (show . ipv4) <$> getNetworkInterfaces
  case filter (not . isLoopbackish) addrs of
    (a : _) -> pure a
    []      -> pure "localhost"
  where
    isLoopbackish a = take 4 a == "127." || a == "0.0.0.0" || a == "::"

callApiNewTab :: ApiTestEnv -> Text -> Text -> IO Text
callApiNewTab env provider model = do
  req <- testPost ["api", "tabs", "new"]
    (A.encode (A.object
      [ "kind" .= ("provider" :: Text)
      , "provider" .= provider
      , "model" .= model
      ]))
  (st, body) <- runAppBody (ateApp env) req
  if st /= 200
    then error ("callApiNewTab: expected 200, got " <> show st <> ": " <> show body)
    else case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> case KeyMap.lookup (Key.fromText "session_id") o of
        Just (A.String s) -> pure s
        _ -> error "callApiNewTab: no session_id in response"
      _ -> error "callApiNewTab: invalid JSON response"

sendMsgToSession :: ApiTestEnv -> Text -> Text -> IO BL.ByteString
sendMsgToSession env sid msg = do
  req <- testPost ["api", "sessions", sid, "send"]
    (A.encode (A.object ["message" .= msg]))
  (st, body) <- runAppBody (ateApp env) req
  when (st /= 200) (error ("sendMsgToSession: expected 200, got " <> show st <> ": " <> show body))
  waitForTurnComplete env sid
  pure body

waitForTurnComplete :: ApiTestEnv -> Text -> IO ()
waitForTurnComplete env sid = case adSend (ateDeps env) of
  Nothing -> countStabilityFallback
  Just sendDeps -> case mkSessionId sid of
    Left _ -> countStabilityFallback
    Right sId -> do
      waitForFirstEntry
      waitForNotInFlight sendDeps sId
  where
    gapUs = 50000
    timeoutUs = 5000000
    countStabilityFallback = go timeoutUs Nothing
      where
        go remaining mLastCount
          | remaining <= 0 = pure ()
          | otherwise = do
              entries <- getTranscript env sid
              let count = length entries
              case mLastCount of
                Just prev | prev == count -> pure ()
                _ -> do
                  threadDelay gapUs
                  go (remaining - gapUs) (Just count)
    waitForFirstEntry = go timeoutUs
      where
        go remaining
          | remaining <= 0 = pure ()
          | otherwise = do
              entries <- getTranscript env sid
              when (null entries) $ do
                threadDelay gapUs
                go (remaining - gapUs)
    waitForNotInFlight sendDeps sId = go timeoutUs
      where
        go remaining
          | remaining <= 0 = pure ()
          | otherwise = do
              inFlight <- sessionTurnInFlight (sdLocks sendDeps) sId
              when inFlight $ do
                threadDelay gapUs
                go (remaining - gapUs)

sendMsgToSessionRaw :: ApiTestEnv -> Text -> Text -> IO (Int, BL.ByteString)
sendMsgToSessionRaw env sid msg = do
  req <- testPost ["api", "sessions", sid, "send"]
    (A.encode (A.object ["message" .= msg]))
  runAppBody (ateApp env) req

postApiJson :: ApiTestEnv -> [Text] -> A.Value -> IO (Int, Maybe A.Value)
postApiJson env path body = do
  req <- testPost path (A.encode body)
  (st, out) <- runAppBody (ateApp env) req
  pure (st, A.decode out)

getApiJson :: ApiTestEnv -> [Text] -> IO (Int, Maybe A.Value)
getApiJson env path = do
  (st, out) <- runAppBody (ateApp env) (testRequest path)
  pure (st, A.decode out)

callSetupRepoRaw :: ApiTestEnv -> Text -> Text -> IO (Int, BL.ByteString)
callSetupRepoRaw env sid url = do
  req <- testPost ["api", "sessions", sid, "setup-repo"]
    (A.encode (A.object ["url" .= url]))
  runAppBody (ateApp env) req

getTranscript :: ApiTestEnv -> Text -> IO [A.Value]
getTranscript env sid = do
  let req = testRequest ["api", "sessions", sid, "transcript"]
  (st, body) <- runAppBody (ateApp env) req
  if st /= 200
    then error ("getTranscript: expected 200, got " <> show st)
    else case A.decode body :: Maybe A.Value of
      Just (A.Array a) -> pure (toList a)
      _ -> pure []

waitForTranscript :: ApiTestEnv -> Text -> ([A.Value] -> Bool) -> IO [A.Value]
waitForTranscript env sid predicate = go 5000000
  where
    stepUs = 10000
    go remaining
      | remaining <= 0 = getTranscript env sid
      | otherwise = do
          entries <- getTranscript env sid
          if predicate entries
            then pure entries
            else do
              threadDelay stepUs
              go (remaining - stepUs)

assertTranscriptContains :: ApiTestEnv -> Text -> Text -> IO ()
assertTranscriptContains env sid needle = do
  entries <- waitForTranscript env sid (\es -> needle `T.isInfixOf` T.pack (show es))
  let bodyText = T.pack (show entries)
  unless (needle `T.isInfixOf` bodyText)
    (error ("assertTranscriptContains: \"" <> T.unpack needle <> "\" not found in transcript"))

setScript :: ApiTestEnv -> [CompletionResponse] -> IO ()
setScript env = writeIORef (ateProviderRef env)

testRequest :: [Text] -> Request
testRequest path = defaultRequest { requestMethod = methodGet, pathInfo = path }

testPost :: [Text] -> BL.ByteString -> IO Request
testPost path body = do
  usedRef <- newIORef False
  let readChunk = do
        already <- readIORef usedRef
        if already
          then pure BC.empty
          else do writeIORef usedRef True
                  pure (BL.toStrict body)
  pure (setRequestBodyChunks readChunk (defaultRequest { requestMethod = methodPost, pathInfo = path }))

runAppBody :: Application -> Request -> IO (Int, BL.ByteString)
runAppBody app req = do
  mv <- newEmptyMVar
  void $ app req (\resp -> do
    let st = statusCode (responseStatus resp)
        body = case resp of
          ResponseBuilder _ _ b -> BSB.toLazyByteString b
          _ -> BL.fromStrict BC.empty
    putMVar mv (st, body)
    pure ResponseReceived)
  takeMVar mv

runProc :: String -> [String] -> Maybe FilePath -> IO ()
runProc cmd args mCwd = do
  let cp = (proc cmd args) { cwd = mCwd }
  (ec, _, err) <- readCreateProcessWithExitCode cp ""
  case ec of
    ExitSuccess -> pure ()
    ExitFailure n -> error (cmd <> " exited " <> show n <> ": " <> err)

whoami :: IO String
whoami = do
  (ec, out, _) <- readCreateProcessWithExitCode (proc "whoami" []) ""
  case ec of
    ExitSuccess -> pure (filter (not . isSpace) out)
    ExitFailure _ -> pure "nobody"

readFileStrict :: FilePath -> IO String
readFileStrict path = do
  bs <- BC.readFile path
  pure (T.unpack (TE.decodeUtf8Lenient bs))

isInfixOfStr :: String -> String -> Bool
isInfixOfStr needle = go
  where
    go [] = False
    go s@(_ : cs)
      | prefix needle s = True
      | otherwise = go cs
    prefix [] _ = True
    prefix _ [] = False
    prefix (p : ps) (q : qs) = p == q && prefix ps qs

testSshToLocalhost :: IO Bool
testSshToLocalhost =
  catch
    (do
      tmp <- getTemporaryDirectory
      let keyPath = tmp </> "seal-ssh-test-key"
      (genEc, _, _) <- readCreateProcessWithExitCode
        (proc "ssh-keygen" ["-t", "ed25519", "-f", keyPath, "-N", "", "-C", "seal-ssh-test"]) ""
      if genEc /= ExitSuccess then pure False else do
        homeDir <- getHomeDirectory
        let sshDir = homeDir </> ".ssh"
            authKeysPath = sshDir </> "authorized_keys"
        createDirectoryIfMissing True sshDir
        pubKey <- readFileStrict (keyPath <> ".pub")
        appendFile authKeysPath (pubKey <> "\n")
        (sshEc, _, _) <- readCreateProcessWithExitCode
          (proc "ssh"
            [ "-o", "StrictHostKeyChecking=no"
            , "-o", "UserKnownHostsFile=/dev/null"
            , "-o", "IdentitiesOnly=yes"
            , "-o", "BatchMode=yes"
            , "-i", keyPath
            , "localhost", "echo", "ok"
            ]) ""
        exists <- doesFileExist authKeysPath
        when exists $ do
          content <- readFileStrict authKeysPath
          let filtered = unlines (filter (not . isInfixOfStr pubKey) (lines content))
          writeFile authKeysPath filtered
        pure (sshEc == ExitSuccess))
    (\(_ :: SomeException) -> pure False)

stubChildWorker :: AgentWorkerBuilder
stubChildWorker _def sid _task _hooks =
  pure (ChildWorkerOutcome (Just "child done") CerCompleted 0 0 (Just sid))
