{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE PatternSynonyms #-}
module Seal.Gateway.ApiSpec (spec) where

import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Concurrent (threadDelay)
import Control.Monad (forM_, replicateM_, void, when)
import Data.Foldable (for_, toList)
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Builder qualified as BSB
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Either (isRight)
import Data.Maybe (fromJust, fromMaybe, isJust, listToMaybe, mapMaybe)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime(..), fromGregorian)
import Data.Vector qualified as V
import Network.HTTP.Client (defaultManagerSettings, newManager)
import Network.HTTP.Types (Header, methodDelete, methodGet, methodPost, methodPut, statusCode)
import Network.Wai
  ( Application, Request, defaultRequest, pathInfo, requestMethod, responseStatus
  , queryString, setRequestBodyChunks )
import Network.Wai.Internal (Response (..), ResponseReceived (..))
import System.Directory
  ( createDirectoryIfMissing, doesDirectoryExist, doesFileExist, emptyPermissions, findExecutable
  , listDirectory, setOwnerReadable, setOwnerWritable, setPermissions )
import System.FilePath (takeDirectory, (</>))
import System.IO.Temp (withSystemTempDirectory)
import System.IO.Unsafe (unsafePerformIO)
import Test.Hspec

import Seal.Agent.Def.Backend (AgentDefBackend, noneBackend, adbRead, adbUpdate)
import Seal.Agent.Def.Types (AgentDef (..), AgentDefId, agentDefIdText, mkAgentDefId)
import Seal.Channel.Cli (Backends (..), newBackends)
import Seal.Command.Provider (ProviderRuntime (..))
import Seal.Command.Spec
  ( Availability (..), CommandGroup (..), CommandName (..), CommandSpec (..)
  , commandAction, mkRegistry )
import Seal.Channels.Config (ChannelId (..), ChannelConfig (..), telegramVaultKeyFor)
import Seal.Core.ChannelKind (ChannelKind (..))
import Seal.Telegram.Config (TelegramConfig (..), defaultTelegramConfig)
import Seal.Command.Skill (skillCommandSpec)
import Seal.Config.File (RuntimeConfig (..), ProviderConfig (..), defaultRuntimeConfig, loadRuntimeConfig, providerModels, saveRuntimeConfig)
import Seal.Config.Paths
  ( SealPaths (..), sessionConversationPath, sessionDir, sessionEntriesPath, sessionMarkPath
  , sessionMetaPath, sessionWorkdir, sshAgentsDir, vaultFilePath )
import Seal.Config.Machines qualified
import Seal.Config.Machines
  ( generatedKeyPath, machineNameText, machinePassphraseVaultKey
  , machinePasswordVaultKey, mkMachineName
  , pendingMachineKeyPath, pendingPassphraseVaultKey )
import Seal.Config.Security
  ( SecurityConfig (..), UntrustedExecFileConfig (..), defaultSecurityConfig )
import Seal.Core.AllowList (AllowList (..))
import Seal.Core.Types
  ( ModelId (..), SessionId, mkSystemSessionId, mkSessionId, sessionIdText
  , ToolCallId (..), OpName (..) )
import Seal.Gateway.API
import Seal.Gateway.Setup (SetupDeps (..), stubSetupDeps)
import Seal.Version (sealCommit, sealSystem, sealVersion)
import Seal.Gateway.Attachments (newAttachmentStore)
import Seal.Gateway.Send (SendDeps (..), SendOutcome (..), sendOutcomeJson, webCallDispatcher, mkWebTurnDeps, newSessionWakeMutex)
import Seal.Gateway.Stream (StreamHealth (..), gatewayFeatures)
import Seal.Gateway.StreamBroker (addLiveTurn, newStreamBroker, setFailedSessions, setNeedsYou, setThinking, subscribe)
import Seal.Gateway.Types.Stream (BrokerEvent (..), ChangedArea (..), changedFrameType)
import Seal.Git.Repo (ensureConfigRepo, openConfigRepo)
import Seal.Cron.Store (CronStore (..), memoryCronStore)
import Seal.Cron.Types (CronJob (..), mkCronJobId)
import Seal.Core.TurnEngine (buildSessionRegistry)
import Seal.ISA.Ops.Session (SessionSendDeps (..))
import Seal.ISA.Registry (registryToolDefs)
import Seal.Harness.Registry (newHarnessRegistry)
import Seal.Harness.Tmux (mkRealTmuxRunner)
import Seal.Handles.AskReply (newApprovalCache, newAskReplyStore)
import Seal.Ingest (emptyChain)
import Seal.Providers.Class
  ( ContentBlock (..), Message, pattern Message, Role (..), ToolResultPart (..)
  , SomeProvider (..), Provider (..), CompletionResponse (..), StopReason (..), Usage (..), ToolDefinition (..) )
import Seal.Providers.ContextWindow (modelContextWindow)
import Seal.Providers.OllamaReadiness (OllamaReadiness (..))
import Seal.Providers.Registry (KnownProvider (..), knownProviders)
import Seal.Security.Adoption (ConsentChannel (..))
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Security.Policy qualified as Policy (AutonomyLevel (Full))
import Seal.Session.Workdir (SessionExec (..))
import Seal.Session.ExecCache (newSessionExecCache)
import Seal.SourceControl.Clone (stubCloneDeps)
import Seal.SourceControl.AccessCheck (AccessCause (..), AccessHow (..), AccessResult (..), BranchesResult (..), accessHeadline)
import Seal.SourceControl.RefAdvert (RefAdvert (..))
import Seal.Tools.Args (mkBranchName)
import Seal.Tools.Exec.Types (RemotePath, mkRemotePath)
import Seal.Tools.Exec.UIO.Internal (mkTestUIOEnv)
import Seal.Tools.Exec.UntrustedIO (mkRemoteUntrustedIOStub)
import Seal.Tools.Exec.WorkdirFs (StubEntry (..), mkInMemWorkdirFs)
import Seal.Security.Vault (VaultHandle (..))
import Seal.Security.Vault.Age (VaultError (..))
import System.Exit (ExitCode (..))
import System.Process (readProcessWithExitCode)

import Seal.TestHelpers.FakeVault (fakeLockedVaultRuntime, makeFakeVaultRuntime, makeLockedVault, makeLockedVaultRuntime, vaultRuntimeFromHandle)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store
  ( SessionRuntime (..), listSessions, newSession, saveSessionMeta, updateSessionArchived )
import Seal.TestHelpers.ApiTestHarness
  ( ApiTestEnv (..), defaultApiTestOptions, noOllamaReadiness, runApiTestLocal )
import Options.Applicative (info)
import Seal.Session.Lock (newSessionLocks, newReplyRegistry, replySubscribe)
import Seal.Tools.Exec.Abort (SessionAbortRegistry, newSessionAbortRegistry)
import Seal.Tools.Exec.FileExplorer (mkFailClosedFileExplorer)
import Seal.ISA.RepeatDetect (SessionRepeatRegistry, newSessionRepeatRegistry)
import Seal.Skills.Backend qualified as Skill (markdownSkillBackend, noneBackend, sbCreate)
import Seal.Skills.Types (Skill (..), mkSkillId)
import Seal.SourceControl.Registry (RepoRegistryHandle (..), mkRepoRegistryHandle)
import Seal.SourceControl.Repo (SourceRepo (..))
import Seal.SourceControl.AgentRegistry (AgentRegistryHandle, mkAgentRegistryHandle)
import Seal.Handles.Tab (TabKind (KindAi, KindHarness, KindProvider))
import Seal.Handles.Channel (ChannelHandle (..), Deferral (..))
import Seal.Harness.Id (newHarnessId)
import Seal.Command.Tab (noTabCloseNotifier)
import Seal.Tabs (newTabsHandle, insertTabH, snapshotTabs)
import Seal.Tabs.Types (Tab (..), TabList (..), TabRef (BoundSession, BoundHarness), tabCount)
import Seal.Util.StrictIO (decodeFileStrict)
import Seal.Vault.Commands (VaultRuntime (..))
import Seal.Web.UiState (newUiStateHandle)

import Katip (Severity (..), Scribe (..), Verbosity (V2), jsonFormat, permitItem)
import Seal.Logging.Global (setGlobalLogger, unsetGlobalLogger)
import Seal.Logging.Logger (closeSealLogger, newSealLoggerWithScribe, testSealLogger)
import Seal.Memory.Embedding (nullEmbeddingBackend)

-- | A shared test abort registry (top-level, created once via unsafePerformIO).
testAbortReg :: SessionAbortRegistry
testAbortReg = unsafePerformIO newSessionAbortRegistry
{-# NOINLINE testAbortReg #-}

-- | A shared test repeat registry (session-read hardening WU4; mirrors
-- 'testAbortReg').
testRepeatReg :: SessionRepeatRegistry
testRepeatReg = unsafePerformIO newSessionRepeatRegistry
{-# NOINLINE testRepeatReg #-}

-- | A provider that returns a scripted list of responses, one per call
-- (mirrors the test helpers in LoopSpec/Phase5Spec). Used by the e2e send
-- test so it's deterministic (no live Ollama/Anthropic call).
newtype ScriptProvider = ScriptProvider (IORef [CompletionResponse])
instance Provider ScriptProvider where
  listModels _ = pure (Right [])
  complete (ScriptProvider ref) _ = do
    rs <- readIORef ref
    case rs of
      (x:xs) -> writeIORef ref xs >> pure (Right x)
      [] -> pure (Right (CompletionResponse [CbText "done"] StopEnd (Usage 0 0)))
fakeAgentRegH :: AgentRegistryHandle
fakeAgentRegH = unsafePerformIO (mkAgentRegistryHandle (sshAgentsDir fakePaths))
{-# NOINLINE fakeAgentRegH #-}

-- | Empty paths, overridden per test. Every override that touches key material
-- must set 'spKeys' as well as 'spHome': the two are independent fields, so a
-- test that sets only 'spHome' writes its keyfiles relative to the process cwd —
-- which is how a generated test keypair once landed inside the repository tree.
fakePaths :: SealPaths
fakePaths = SealPaths
  { spHome = "", spState = "", spConfig = "", spKeys = "" , spCache = ""}

-- | A stub 'ChannelHandle' with no-op sends (mirrors the one in
-- LoopSpec). Tests override individual fields (e.g. chSend) with record
-- update syntax.
stubHandle :: ChannelHandle
stubHandle = ChannelHandle
  { chLabel       = "test"
  , chSend         = \_ -> pure ()
  , chSendWithId   = \_ -> pure Nothing
  , chEditMessage  = Nothing
  , chDeleteMessage = Nothing
  , chSendError    = \_ -> pure ()
  , chSendChunk    = \_ -> pure ()
  , chPrompt       = \_ -> pure (Left Deferred)
  , chPromptSecret = \_ -> pure (Left Deferred)
  , chStreaming    = False
  , chReadSecret   = pure Nothing
  , chReceive      = pure (Nothing, "")
  , chLastChatId   = pure Nothing
  }

fakeMeta :: SessionMeta
fakeMeta =
  let sid = case mkSessionId "test" of Right s -> s; Left _ -> error "sid"
  in SessionMeta sid "ollama" "llama3" "cli" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing Nothing (UTCTime (fromGregorian 2026 1 1) 0) (UTCTime (fromGregorian 2026 1 1) 0) False False

-- | Look up a string-keyed field in an Aeson object, for test assertions.
-- | The @code@ of an error body.
bodyCode :: BL.ByteString -> Maybe T.Text
bodyCode = bodyField "code"

-- | The @error@ message of an error body.
bodyError :: BL.ByteString -> Maybe T.Text
bodyError = bodyField "error"

bodyField :: T.Text -> BL.ByteString -> Maybe T.Text
bodyField k body = case A.decode body of
  Just (A.Object o) | Just (A.String t) <- lookupK k o -> Just t
  _ -> Nothing

lookupK :: T.Text -> KeyMap.KeyMap A.Value -> Maybe A.Value
lookupK key = KeyMap.lookup (Key.fromText key)

-- | Predicate: the 'Value' is a JSON array.
isJustArray :: Maybe A.Value -> Bool
isJustArray (Just (A.Array _)) = True
isJustArray _                  = False

-- | Build a test request with a given method + path.
testRequest :: BC.ByteString -> [T.Text] -> Request
testRequest mth path = defaultRequest
  { requestMethod = mth
  , pathInfo = path
  }

-- | Build a test GET request with query-string parameters.
-- Each pair is (key, value); the value is URL-decoded by Wai.
testRequestWithQuery :: [T.Text] -> [(BC.ByteString, Maybe BC.ByteString)] -> Request
testRequestWithQuery path qs = defaultRequest
  { requestMethod = methodGet
  , pathInfo = path
  , queryString = qs
  }

-- | Build a POST request with a JSON body. The body is delivered as one
-- chunk (then empty, which signals end-of-body to wai). Runs in IO because
-- the body-chunk action holds a one-shot IORef.
testPost :: [T.Text] -> BL.ByteString -> IO Request
testPost = testWithBody methodPost

-- | Build a PUT request with a JSON body.
testPut :: [T.Text] -> BL.ByteString -> IO Request
testPut = testWithBody methodPut

-- | Build a DELETE request (no body).
testDelete :: [T.Text] -> IO Request
testDelete path = pure (defaultRequest { requestMethod = methodDelete, pathInfo = path })

-- | Build a request with a given method + a JSON body.
testWithBody :: BC.ByteString -> [T.Text] -> BL.ByteString -> IO Request
testWithBody mth path body = do
  usedRef <- newIORef False
  let readChunk = do
        already <- readIORef usedRef
        if already
          then pure BC.empty
          else do writeIORef usedRef True
                  pure (BL.toStrict body)
  pure (setRequestBodyChunks readChunk (defaultRequest { requestMethod = mth, pathInfo = path }))

-- | Run the app against a test request, capturing the HTTP status code.
runAppStatus :: Application -> Request -> IO Int
runAppStatus app req = do
  mv <- newEmptyMVar
  _rr <- app req (\resp -> putMVar mv (statusCode (responseStatus resp)) >> pure ResponseReceived)
  takeMVar mv

-- | Run the app against a test request, capturing the status code and body.
-- The API builds responses with `responseLBS` (a `ResponseBuilder`), so we
-- pattern-match on the constructor and run the builder to a lazy ByteString.
-- | A conversation.jsonl line carrying a single user text message.
userConvLine :: T.Text -> BS.ByteString
userConvLine t =
  BL.toStrict (A.encode (A.object
    [ "role" .= ("user" :: T.Text)
    , "content" .= [ A.object [ "tag" .= ("CbText" :: T.Text), "contents" .= t ] ]
    ])) <> "\n"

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

-- | Run the app against a test request, capturing the status code, body, and
-- response headers. Used by tests that assert on headers (e.g. the
-- @Server-Timing@ header on @GET /transcript@).
runAppBodyHeaders :: Application -> Request -> IO (Int, BL.ByteString, [Header])
runAppBodyHeaders app req = do
  mv <- newEmptyMVar
  _rr <- app req (\resp -> do
    let st = statusCode (responseStatus resp)
        (body, hdrs) = case resp of
          ResponseBuilder _ hs b -> (BSB.toLazyByteString b, hs)
          _ -> (BL.fromStrict BC.empty, [])
    putMVar mv (st, body, hdrs)
    pure ResponseReceived)
  takeMVar mv

-- | Extract the status code + body from a 'Response' the API built directly
-- (with `responseLBS`, so a `ResponseBuilder`), for unit-testing the pure
-- response mappers without going through 'Application'.
respStatusBody :: Response -> (Int, BL.ByteString)
respStatusBody resp =
  ( statusCode (responseStatus resp)
  , case resp of
      ResponseBuilder _ _ b -> BSB.toLazyByteString b
      _                     -> BL.fromStrict BC.empty
  )

-- | A test scribe that captures log items into an IORef for assertions.
-- Mirrors 'Seal.Logging.LoggerSpec.mkCaptureScribe' and the pattern in
-- 'Seal.Tools.Exec.LogRedactionSpec'.
mkCaptureScribe :: IO (Scribe, IORef [T.Text])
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

-- | Install a capture scribe as the global logger, run an action, then close
-- the logger and return the captured lines. The global logger ref is always
-- restored to the no-op default (Nothing) after, via 'unsetGlobalLogger', so
-- subsequent tests are unaffected.
withCaptureGlobalLogger :: IO a -> IO (a, [T.Text])
withCaptureGlobalLogger action = do
  (scribe, ref) <- mkCaptureScribe
  logger <- newSealLoggerWithScribe scribe DebugS
  setGlobalLogger logger
  result <- action
  closeSealLogger logger
  lines_ <- readIORef ref
  unsetGlobalLogger
  pure (result, lines_)

-- | Build 'ApiDeps' against the given paths with the common test fakes.
-- Used by the transcript tests that need a per-test temp dir.
mkDepsFor :: SealPaths -> IO ApiDeps
mkDepsFor paths = do
  tabsH <- newTabsHandle
  reg   <- newHarnessRegistry
  adb   <- noneBackend
  skills <- Skill.noneBackend
  activeRef <- newIORef fakeMeta
  uiState <- newUiStateHandle paths
  repoRegH <- mkFakeRepoRegistryHandle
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
                , adVault            = fakeLockedVaultRuntime, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps
                , adPaths            = fakePaths, adWsHealth = pure (StreamHealth "up" 8081), adAbortReg = testAbortReg
                , adCronStore = stubCronStore
                , adFileExplorer = mkFailClosedFileExplorer
                , adFileExplorerEnabled = False
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
    , adMkSessionExec = Nothing
    }

-- | Run a body against a FRESH state + config tree, with @config.toml@
-- written from the given 'RuntimeConfig' and an in-memory agent-def backend
-- the body can seed.
--
-- The rebind-new tests need their own sessions tree: the shared @mkApp@
-- state dir accumulates sessions from every other test, so "which session
-- did this call mint" is not attributable there. They also need a real
-- @config.toml@ path, because the config-default agent is resolved from it
-- (D8: @\/new@ always resolves the agent from config defaults — it never
-- inherits the old session's agent).
withRebindNewEnv
  :: RuntimeConfig
  -> (AgentDefBackend -> IO ())
  -> (ApiDeps -> SealPaths -> IO ())
  -> IO ()
withRebindNewEnv cfg seed body = withSystemTempDirectory "seal-rebind-new" $ \tmp -> do
  let configRoot = tmp </> "config"
      stateRoot  = tmp </> "state"
      cfgPath    = configRoot </> "config.toml"
      paths      = fakePaths { spState = stateRoot, spConfig = configRoot }
  createDirectoryIfMissing True configRoot
  createDirectoryIfMissing True (stateRoot </> "sessions")
  saveRuntimeConfig cfgPath cfg
  adb <- noneBackend
  seed adb
  baseDeps <- mkDepsFor paths
  let deps = baseDeps
        { adSessionRuntime = (adSessionRuntime baseDeps) { srConfigPath = cfgPath }
        , adAgentDefs      = adb
        }
  body deps paths

-- | The agent def the config-default-agent tests bind to.
zoeIdForTest :: AgentDefId
zoeIdForTest = case mkAgentDefId "zoe" of
  Right x -> x
  Left _  -> error "zoe id"

zoeDef :: AgentDef
zoeDef = AgentDef zoeIdForTest "zoe" "" (ModelId "") Nothing AllowAll
           Nothing Nothing Nothing Nothing now now (mkSystemSessionId "manual")
  where
    now = UTCTime (fromGregorian 2026 7 1) 0

-- | Decode a response body that must be a JSON object.
decodedObject :: BL.ByteString -> IO (KeyMap.KeyMap A.Value)
decodedObject body = case A.decode body :: Maybe A.Value of
  Just (A.Object o) -> pure o
  other             -> error ("expected a JSON object, got: " <> show other)

-- | Read the @session_id@ out of a POST @\/api\/sessions\/:id\/new@ response.
sidFromRebindResponse :: BL.ByteString -> IO SessionId
sidFromRebindResponse body = do
  o <- decodedObject body
  case lookupK "session_id" o of
    Just (A.String s) -> case mkSessionId s of
      Right sid -> pure sid
      Left e    -> error ("invalid session_id in response: " <> T.unpack e)
    other -> error ("expected a session_id string, got: " <> show other)

-- | Read a session's @session.json@ back from disk.
readSessionMeta :: SealPaths -> SessionId -> IO SessionMeta
readSessionMeta paths sid = do
  mMeta <- decodeFileStrict (sessionMetaPath paths sid)
  case mMeta of
    Just m  -> pure m
    Nothing -> error ("expected session.json on disk for " <> T.unpack (sessionIdText sid))

-- | A minimal 'CommandSpec' for the @GET \/api\/commands@ tests. Carries an
-- alias so the test can pin "canonical names only, no aliases".
menuSpec :: T.Text -> T.Text -> CommandSpec
menuSpec nm syn = CommandSpec
  { csName         = CommandName nm
  , csAliases      = [CommandName (nm <> "-alias")]
  , csGroup        = GroupGeneral
  , csSynopsis     = syn
  , csParserInfo   = info (pure (commandAction (\_ -> pure ()))) mempty
  , csAvailability = AlwaysAvailable
  }

-- | The same deps, but with the WS health state overridden. Used to
-- assert that @\/api\/health@ reports the ACTUAL WS liveness rather than
-- the configured port.
mkDepsWithHealth :: SealPaths -> StreamHealth -> IO ApiDeps
mkDepsWithHealth paths health = do
  deps <- mkDepsFor paths
  pure deps { adWsHealth = pure health }

-- | Read a field from a decoded JSON object.
healthField :: T.Text -> Maybe A.Value -> Maybe A.Value
healthField key mv = case mv of
  Just (A.Object o) -> KeyMap.lookup (Key.fromText key) o
  _ -> Nothing

-- | POST @\/api\/sessions\/new@ with the given body against a FRESH state
-- dir, and read the created session's 'SessionMeta' back from
-- @session.json@. The fresh dir is required: the shared dir used by the
-- @mkApp@ tests accumulates sessions from every other test, so the channel
-- label could not be attributed to this call. Asserts the parts common to
-- every caller (200 + a non-empty @session_id@ + no tab inserted — the
-- handler must not touch TabsHandle, headless or not) and hands the decoded
-- meta back so a test can assert on the persisted channel label.
-- | A bare session made through POST /api/sessions/new on @app@.
postSessionNewIn :: Application -> A.Value -> IO SessionId
postSessionNewIn app body = do
  (status, respBody) <- runAppBody app =<< testPost ["api", "sessions", "new"] (A.encode body)
  status `shouldBe` 200
  case A.decode respBody of
    Just (A.Object o) | Just (A.String t) <- lookupK "session_id" o, Right sid <- mkSessionId t -> pure sid
    _ -> fail ("no session_id in " <> show respBody)

postSessionNewMeta :: A.Value -> IO SessionMeta
postSessionNewMeta body = withSystemTempDirectory "seal-api-new-session" $ \d -> do
  createDirectoryIfMissing True (d </> "sessions")
  let paths = fakePaths { spState = d }
  deps <- mkDepsFor paths
  let app = apiApp deps
  req <- testPost ["api", "sessions", "new"] (A.encode body)
  (status, respBody) <- runAppBody app req
  status `shouldBe` 200
  let sid = case A.decode respBody :: Maybe A.Value of
        Just (A.Object o) -> case lookupK "session_id" o of
          Just (A.String s) | not (T.null s) -> s
          _ -> error ("expected a non-empty session_id string, got: " <> show respBody)
        _ -> error ("expected JSON object, got: " <> show respBody)
  -- No tab may have been inserted for a bare session.
  (_, tabsBody) <- runAppBody app (testRequest methodGet ["api", "tabs"])
  case A.decode tabsBody :: Maybe [A.Value] of
    Just tabs -> tabs `shouldSatisfy` null
    Nothing   -> error "expected a tabs array"
  sidParsed <- case mkSessionId sid of
    Right s -> pure s
    Left e  -> error ("invalid session id " <> T.unpack sid <> ": " <> T.unpack e)
  mMeta <- decodeFileStrict (sessionMetaPath paths sidParsed)
  case mMeta of
    Just m  -> pure m
    Nothing -> error ("expected session.json on disk for " <> T.unpack sid)

-- | Run a body against a fresh state tree that also carries a
-- @machines.toml@ with a default (@arrakis@) and a second machine
-- (@tokyo@). 'ApiDeps' is built from that tree so 'resolveMachineFromBody'
-- resolves against the SAME registry the test wrote — the machine-selection
-- tests need the real file, not a stub.
withMachineSessionEnv :: (ApiDeps -> SealPaths -> IO ()) -> IO ()
withMachineSessionEnv body = withSystemTempDirectory "seal-machine-session" $ \tmp -> do
  createDirectoryIfMissing True (tmp </> "sessions")
  let paths = fakePaths { spState = tmp, spHome = tmp }
  TIO.writeFile (tmp </> "machines.toml") $ T.unlines
    [ "default = \"arrakis\""
    , ""
    , "[machines]"
    , "  [machines.arrakis]"
    , "    host = \"10.0.0.1\""
    , "    user = \"zoe\""
    , "    workspace = \"/home/zoe\""
    , "  [machines.tokyo]"
    , "    host = \"10.0.0.2\""
    , "    user = \"doug\""
    , "    workspace = \"/home/doug\""
    ]
  deps <- mkDepsFor paths
  body deps paths

-- | The recorded machine of the session a @POST /api/sessions/new@ minted,
-- read back from disk. Fails the test on a non-200 or a missing id.
machineOfNewSession :: ApiDeps -> SealPaths -> A.Value -> IO (Maybe T.Text)
machineOfNewSession deps paths reqBody = do
  req <- testPost ["api", "sessions", "new"] (A.encode reqBody)
  (status, respBody) <- runAppBody (apiApp deps) req
  status `shouldBe` 200
  sidTxt <- case A.decode respBody :: Maybe A.Value of
    Just (A.Object o) -> case lookupK "session_id" o of
      Just (A.String s) -> pure s
      _ -> error ("expected session_id, got: " <> show respBody)
    _ -> error ("expected JSON object, got: " <> show respBody)
  sid <- case mkSessionId sidTxt of
    Right s -> pure s
    Left e  -> error ("invalid session id: " <> T.unpack e)
  meta <- readSessionMeta paths sid
  pure (machineNameText <$> smMachine meta)

-- | A fake 'RepoRegistryHandle' whose @rrhList@ always returns an empty
-- registry and whose @rrhMutate@ always succeeds (no disk I/O). Used by
-- tests that need an 'ApiDeps' but don't exercise the repo CRUD path.
mkFakeRepoRegistryHandle :: IO RepoRegistryHandle
mkFakeRepoRegistryHandle = pure fakeRepoRegistryHandle


-- | Build ApiDeps for provider CRUD tests. Uses a real (fake) vault + a
-- temp config path so updateRuntimeConfig can write.
mkProviderTestDeps :: FilePath -> FilePath -> VaultRuntime -> IO ApiDeps
mkProviderTestDeps tmp cfgRoot vr = do
  tabsH <- newTabsHandle
  reg   <- newHarnessRegistry
  adb   <- noneBackend
  skills <- Skill.noneBackend
  activeRef <- newIORef fakeMeta
  uiState <- newUiStateHandle (fakePaths { spState = tmp })
  let paths = fakePaths { spState = tmp, spConfig = cfgRoot }
      sr = SessionRuntime { srPaths = paths, srConfigPath = cfgRoot </> "config.toml", srActive = activeRef }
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
    , adRepoRegistry     = fakeRepoRegistryHandle
    , adAgentRegistry    = fakeAgentRegH
    , adConfigRepo       = openConfigRepo "/tmp/nonexistent-seal-test"
    , adVault            = vr, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps
    , adPaths            = fakePaths
    
    , adWsHealth = pure (StreamHealth "up" 8081)
    , adAbortReg         = testAbortReg
    , adCronStore = stubCronStore
    , adFileExplorer = mkFailClosedFileExplorer
    , adFileExplorerEnabled = False
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig   = defaultSecurityConfig
    , adMkSessionExec    = Nothing
    }


-- | The pure 'RepoRegistryHandle' value backing 'mkFakeRepoRegistryHandle'.
-- Used by the inline @deps = ApiDeps {…}@ literals (which are in a pure
-- @let@ context) so they don't need an IO action.
fakeRepoRegistryHandle :: RepoRegistryHandle
fakeRepoRegistryHandle = RepoRegistryHandle
  { rrhList   = pure (Right [])
  , rrhMutate = \_ -> pure (Right ())
  }

-- | A fake 'RepoRegistryHandle' whose @rrhList@ always returns 'Left'
-- (simulating a corrupt @repos.toml@). Used to assert GET /api/repos
-- surfaces a corrupt registry as 500 (the AC5/S2 mitigation), NOT a silent
-- empty list.
mkCorruptRepoRegistryHandle :: IO RepoRegistryHandle
mkCorruptRepoRegistryHandle = pure RepoRegistryHandle
  { rrhList   = pure (Left "corrupt repos.toml: parse error")
  , rrhMutate = \_ -> pure (Right ())
  }

-- | Poll an IO action until the predicate holds, or timeout after the
-- given microseconds (retrying every 10ms).
waitForPoll :: Int -> IO a -> (a -> Bool) -> IO Bool
waitForPoll totalWaitUs readAction predicate = go totalWaitUs
  where
    stepUs = 10000
    go remaining
      | remaining <= 0 = pure False
      | otherwise = do
          val <- readAction
          if predicate val
            then pure True
            else do
              threadDelay stepUs
              go (remaining - stepUs)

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

-- | The deps with a fresh broker, and a reader of the areas it announced
-- as changed, in order.
withChangeCapture :: ApiDeps -> IO (ApiDeps, IO [ChangedArea])
withChangeCapture deps = do
  broker <- newStreamBroker 10
  ref <- newIORef []
  let sid = case mkSessionId "changes" of Right s -> s; Left _ -> error "sid"
  _ <- subscribe broker sid (\case BeChanged a -> modifyIORef' ref (a :); _ -> pure ()) (pure ())
  pure (deps { adBroker = Just broker }, reverse <$> readIORef ref)

-- | Saves announce their settings area to open pages; refused ones announce nothing.
changedSpec :: Spec
changedSpec = describe "changed broadcasts" $ do
  it "providers: a create, an update, the default and a delete each announce providers; a refused create does not" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      (deps, seen) <- withChangeCapture =<< mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      refused <- testPost ["api", "providers"] (A.encode (A.object [ "name" .= ("no-such-provider" :: T.Text) ]))
      (refusedStatus, _) <- runAppBody app refused
      refusedStatus `shouldSatisfy` (>= 400)
      seen `shouldReturn` []
      create <- testPost ["api", "providers"]
        (A.encode (A.object
          [ "name" .= ("local-vllm" :: T.Text)
          , "type" .= ("openai-compatible" :: T.Text)
          , "api_key" .= ("sk-local" :: T.Text)
          , "base_url" .= ("http://localhost:8000/v1" :: T.Text)
          ]))
      (createStatus, _) <- runAppBody app create
      createStatus `shouldBe` 201
      update <- testPut ["api", "providers", "local-vllm"] (A.encode (A.object [ "default_model" .= ("my-model" :: T.Text) ]))
      (updateStatus, _) <- runAppBody app update
      updateStatus `shouldBe` 200
      dflt <- testPut ["api", "providers", "default"] (A.encode (A.object [ "provider" .= ("local-vllm" :: T.Text) ]))
      (defaultStatus, _) <- runAppBody app dflt
      defaultStatus `shouldBe` 200
      del <- testDelete ["api", "providers", "local-vllm"]
      (deleteStatus, _) <- runAppBody app del
      deleteStatus `shouldSatisfy` (\c -> c >= 200 && c < 300)
      seen `shouldReturn` replicate 4 ChangedProviders

  it "secrets: a store, an update and a delete each announce secrets with no name in the frame; a refused store does not" $ do
    vault <- makeFakeVaultRuntime []
    (deps, seen) <- withChangeCapture =<< mkProviderTestDeps "/tmp/seal-changed-secrets" "/tmp/seal-changed-secrets" vault
    let app = apiApp deps
    refused <- testPost ["api", "secrets"] (A.encode (A.object [ "name" .= ("" :: T.Text), "value" .= ("v" :: T.Text) ]))
    runAppStatus app refused `shouldReturn` 400
    seen `shouldReturn` []
    store <- testPost ["api", "secrets"] (A.encode (A.object [ "name" .= ("API_KEY" :: T.Text), "value" .= ("s3cret" :: T.Text) ]))
    runAppStatus app store `shouldReturn` 201
    update <- testPut ["api", "secrets", "API_KEY"] (A.encode (A.object [ "value" .= ("n3w" :: T.Text) ]))
    runAppStatus app update `shouldReturn` 200
    runAppStatus app (testRequest methodDelete ["api", "secrets", "API_KEY"]) `shouldReturn` 204
    seen `shouldReturn` replicate 3 ChangedSecrets
    changedFrameType ChangedSecrets `shouldBe` "secrets-changed"

  it "channels: a create, an update and a delete each announce channels; an update of an unknown channel does not" $
    withSystemTempDirectory "seal-chan" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      (deps, seen) <- withChangeCapture =<< mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      refused <- testPut ["api", "channels", "nope"] (A.encode (A.object [ "label" .= ("x" :: T.Text) ]))
      runAppStatus app refused `shouldReturn` 404
      seen `shouldReturn` []
      create <- testPost ["api", "channels"]
        (A.encode (A.object [ "id" .= ("sig1" :: T.Text), "kind" .= ("signal" :: T.Text), "account" .= ("+15555550123" :: T.Text) ]))
      runAppStatus app create `shouldReturn` 201
      update <- testPut ["api", "channels", "sig1"] (A.encode (A.object [ "label" .= ("Sig One" :: T.Text) ]))
      runAppStatus app update `shouldReturn` 200
      runAppStatus app (testRequest methodDelete ["api", "channels", "sig1"]) `shouldReturn` 204
      seen `shouldReturn` replicate 3 ChangedChannels

  it "schedules: a create, an update and a delete each announce schedules; a refused create does not" $
    withSystemTempDirectory "seal-cron-changed" $ \tmp -> do
      let paths = fakePaths { spState = tmp </> "state", spConfig = tmp </> "config" }
      createDirectoryIfMissing True (spState paths </> "sessions")
      createDirectoryIfMissing True (spConfig paths)
      base <- mkDepsFor paths
      store <- memoryCronStore
      (deps, seen) <- withChangeCapture (base { adCronStore = store })
      let app = apiApp deps
      refused <- testPost ["api", "cron"] (A.encode (A.object [ "name" .= ("Daily" :: T.Text), "schedule" .= ("not a schedule" :: T.Text), "prompt" .= ("x" :: T.Text) ]))
      refusedStatus <- runAppStatus app refused
      refusedStatus `shouldSatisfy` (>= 400)
      seen `shouldReturn` []
      create <- testPost ["api", "cron"] (A.encode (A.object [ "name" .= ("Daily" :: T.Text), "schedule" .= ("0 9 * * *" :: T.Text), "prompt" .= ("summarize" :: T.Text) ]))
      (createStatus, body) <- runAppBody app create
      createStatus `shouldBe` 201
      jid <- case A.decode body :: Maybe A.Value of
        Just (A.Object o) | Just (A.String i) <- lookupK "id" o -> pure i
        _ -> expectationFailure "expected a cron job with an id" >> pure ""
      update <- testPut ["api", "cron", jid] (A.encode (A.object [ "prompt" .= ("summarize again" :: T.Text) ]))
      runAppStatus app update `shouldReturn` 200
      deleteStatus <- runAppStatus app (testRequest methodDelete ["api", "cron", jid])
      deleteStatus `shouldSatisfy` (\c -> c >= 200 && c < 300)
      seen `shouldReturn` replicate 3 ChangedSchedules

-- | The body of a JSON object reply, or an empty object.
replyObject :: BL.ByteString -> KeyMap.KeyMap A.Value
replyObject b = case A.decode b of
  Just (A.Object o) -> o
  _ -> KeyMap.empty

-- | A text field of a JSON object.
textAt :: T.Text -> KeyMap.KeyMap A.Value -> Maybe T.Text
textAt k o = case lookupK k o of
  Just (A.String t) -> Just t
  _ -> Nothing

-- | The @details@ object of an error reply.
detailsOf :: BL.ByteString -> KeyMap.KeyMap A.Value
detailsOf b = case lookupK "details" (replyObject b) of
  Just (A.Object o) -> o
  _ -> KeyMap.empty

-- | A save that names the version it read is refused when the item was
-- changed since; without one it is saved as before.
staleSaveSpec :: Spec
staleSaveSpec = describe "stale saves" $ do
  let withApp body = withSystemTempDirectory "seal-stale" $ \tmp -> do
        deps <- mkDepsFor fakePaths { spState = tmp }
        body (apiApp deps)
      createWriter app = do
        req <- testPost ["api", "skills"] (A.encode (A.object
          [ "id" .= ("writer" :: T.Text), "description" .= ("first" :: T.Text), "body" .= ("b" :: T.Text) ]))
        (st, b) <- runAppBody app req
        st `shouldBe` 201
        pure (replyObject b)
      putWriter app fields = do
        req <- testPut ["api", "skills", "writer"] (A.encode (A.object fields))
        runAppBody app req

  it "lists versions among the server's features" $
    gatewayFeatures `shouldContain` ["versions"]

  it "a skill saved with the version it read is saved, with a new version" $ withApp $ \app -> do
    created <- createWriter app
    let v1 = textAt "version" created
    v1 `shouldSatisfy` isJust
    (st, b) <- putWriter app [ "description" .= ("second" :: T.Text), "if_version" .= v1 ]
    st `shouldBe` 200
    textAt "description" (replyObject b) `shouldBe` Just "second"
    textAt "version" (replyObject b) `shouldSatisfy` (\v -> isJust v && v /= v1)

  it "a skill saved with an older version is refused with the current skill, and stays as it is" $ withApp $ \app -> do
    created <- createWriter app
    let v1 = textAt "version" created
    (st2, theirs) <- putWriter app [ "description" .= ("theirs" :: T.Text), "body" .= ("b" :: T.Text) ]
    st2 `shouldBe` 200
    (st, b) <- putWriter app [ "description" .= ("mine" :: T.Text), "body" .= ("b" :: T.Text), "if_version" .= v1 ]
    st `shouldBe` 409
    bodyCode b `shouldBe` Just "stale_version"
    textAt "description" (detailsOf b) `shouldBe` Just "theirs"
    textAt "version" (detailsOf b) `shouldBe` textAt "version" (replyObject theirs)
    (_, now) <- runAppBody app (testRequest methodGet ["api", "skills", "writer"])
    textAt "description" (replyObject now) `shouldBe` Just "theirs"

  describe "schedules" $ do
    let withSchedule body = withSystemTempDirectory "seal-stale-cron" $ \tmp -> do
          base <- mkDepsFor fakePaths { spState = tmp }
          store <- memoryCronStore
          let app = apiApp base { adCronStore = store }
          req <- testPost ["api", "cron"] (A.encode (A.object
            [ "name" .= ("Daily" :: T.Text), "schedule" .= ("0 9 * * *" :: T.Text), "prompt" .= ("summarize" :: T.Text) ]))
          (st, b) <- runAppBody app req
          st `shouldBe` 201
          let created = replyObject b
          jid <- maybe (expectationFailure "expected an id" >> pure "") pure (textAt "id" created)
          body app store jid created
        putJob app jid fields = do
          req <- testPut ["api", "cron", jid] (A.encode (A.object fields))
          runAppBody app req

    it "a schedule's list row and its own read carry the same version" $
      withSchedule $ \app _ jid created -> do
        (_, one) <- runAppBody app (testRequest methodGet ["api", "cron", jid])
        (_, listed) <- runAppBody app (testRequest methodGet ["api", "cron"])
        let rows = case A.decode listed of
              Just [A.Object o] -> o
              _ -> KeyMap.empty
        textAt "version" created `shouldSatisfy` isJust
        textAt "version" (replyObject one) `shouldBe` textAt "version" created
        textAt "version" rows `shouldBe` textAt "version" created

    it "a schedule saved with the version it read is saved" $
      withSchedule $ \app _ jid created -> do
        (st, b) <- putJob app jid [ "prompt" .= ("mine" :: T.Text), "if_version" .= textAt "version" created ]
        st `shouldBe` 200
        textAt "prompt" (replyObject b) `shouldBe` Just "mine"

    it "a run recorded by the scheduler after the read leaves the save current" $
      withSchedule $ \app store jid created -> do
        let cid = case mkCronJobId jid of Right c -> c; Left _ -> error "cron id"
            fired = UTCTime (fromGregorian 2026 7 1) 0
        _ <- csModify store cid (\j -> j { cjLastFire = Just fired, cjRunCount = cjRunCount j + 1, cjConsecutiveFailures = 1, cjUpdatedAt = fired })
        (st, b) <- putJob app jid [ "prompt" .= ("mine" :: T.Text), "if_version" .= textAt "version" created ]
        st `shouldBe` 200
        textAt "prompt" (replyObject b) `shouldBe` Just "mine"
        lookupK "run_count" (replyObject b) `shouldBe` Just (A.Number 1)

    it "the scheduler switching the schedule off after the read makes the save stale" $
      withSchedule $ \app store jid created -> do
        let cid = case mkCronJobId jid of Right c -> c; Left _ -> error "cron id"
        _ <- csModify store cid (\j -> j { cjEnabled = not (cjEnabled j) })
        (st, b) <- putJob app jid [ "prompt" .= ("mine" :: T.Text), "if_version" .= textAt "version" created ]
        st `shouldBe` 409
        bodyCode b `shouldBe` Just "stale_version"
        textAt "prompt" (detailsOf b) `shouldBe` Just "summarize"
        fmap cjPrompt <$> csRead store cid `shouldReturn` Just "summarize"

    it "a schedule saved without a version is saved as before" $
      withSchedule $ \app store jid _ -> do
        let cid = case mkCronJobId jid of Right c -> c; Left _ -> error "cron id"
        _ <- csModify store cid (\j -> j { cjRunCount = cjRunCount j + 1 })
        (st, _) <- putJob app jid [ "prompt" .= ("mine" :: T.Text) ]
        st `shouldBe` 200
        fmap cjPrompt <$> csRead store cid `shouldReturn` Just "mine"


-- | The tools an agent can be given: the names the model is offered, from
-- the registry every session builds.
toolsSpec :: Spec
toolsSpec = describe "the tools list" $ do
  it "is listed among the server's features as tools" $
    gatewayFeatures `shouldContain` ["tools"]

  it "GET /api/tools answers the names of the session registry's tools, in its order" $ do
    let unused :: String -> a
        unused what = error ("not needed for tool names: " <> what)
        registry = buildSessionRegistry (unused "vault") (unused "paths") (unused "clone") (unused "backends")
          (unused "workspace") [] (unused "session") 0 Policy.Full Nothing (unused "start wiring")
          (unused "handoff") (SessionSendDeps { ssdSend = Nothing }) (unused "harness registry") (unused "tmux") Nothing (unused "caps") True
        offered = [ n | ToolDefinition (OpName n) _ _ <- registryToolDefs registry ]
    deps <- mkDepsFor fakePaths
    (st, b) <- runAppBody (apiApp deps) (testRequest methodGet ["api", "tools"])
    st `shouldBe` 200
    A.decode b `shouldBe` Just (map (\n -> A.object [ "name" .= n ]) offered)
    offered `shouldContain` ["SHELL_EXEC"]

-- | The deps with a fresh broker, and a reader of how many @lists@ frames it
-- broadcast. Distinct from 'withChangeCapture', which records 'ChangedArea'
-- and not lists frames.
withListsCapture :: ApiDeps -> IO (ApiDeps, IO Int)
withListsCapture deps = do
  broker <- newStreamBroker 10
  ref <- newIORef (0 :: Int)
  let sid = case mkSessionId "lists-capture" of Right s -> s; Left _ -> error "sid"
  _ <- subscribe broker sid (\case BeListsSnapshot _ -> modifyIORef' ref (+ 1); _ -> pure ()) (pure ())
  pure (deps { adBroker = Just broker }, readIORef ref)

-- | A 'SessionMeta' for a mark test, on the @web@ channel.
markMeta :: SessionId -> SessionMeta
markMeta s = SessionMeta s "anthropic" "claude-sonnet-4" "web"
  Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing Nothing
  (UTCTime (fromGregorian 2026 7 1) 0) (UTCTime (fromGregorian 2026 7 1) 0) False False

-- | The @mark@ field of a @GET /api/sessions@ body, for the given id.
markOf :: [T.Text] -> BL.ByteString -> Maybe T.Text
markOf path body = do
  want <- listToMaybe path
  A.Array xs <- A.decode body :: Maybe A.Value
  obj <- listToMaybe [o | o@(A.Object _) <- toList xs, field "id" o == Just want]
  field "mark" obj
  where
    field k (A.Object o) = case KeyMap.lookup (Key.fromText k) o of
      Just (A.String t) -> Just t
      _                 -> Nothing
    field _ _ = Nothing

markSpec :: Spec
markSpec = describe "PUT /api/sessions/:id/mark" $ do
  let sidTxt = "20260701-120000-061"
      sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"

  it "returns 200 {ok:true} and the session list then reports the mark" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      saveSessionMeta paths (markMeta sid)
      deps <- mkDepsFor paths
      let app = apiApp deps
      st <- runAppStatus app =<< testPut ["api", "sessions", sidTxt, "mark"]
        (A.encode (A.object [ "mark" .= ("on_hold" :: T.Text) ]))
      st `shouldBe` 200
      (listStatus, listBody) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      listStatus `shouldBe` 200
      markOf [sidTxt] listBody `shouldBe` Just "on_hold"

  it "each non-active mark closes that session's own tab" $
    forM_ ["on_hold" :: T.Text, "done", "abandoned"] $ \word ->
      withSystemTempDirectory "seal-api" $ \stateDir -> do
        let paths = fakePaths { spState = stateDir }
            otherTxt = "20260701-120000-062"
            other = case mkSessionId otherTxt of Right s -> s; Left _ -> error "sid"
        saveSessionMeta paths (markMeta other)
        saveSessionMeta paths (markMeta sid)
        deps <- mkDepsFor paths
        _ <- insertTabH (adTabsHandle deps) (BoundSession other) KindAi Nothing
        _ <- insertTabH (adTabsHandle deps) (BoundSession sid) KindAi Nothing
        st <- runAppStatus (apiApp deps) =<< testPut ["api", "sessions", sidTxt, "mark"]
          (A.encode (A.object [ "mark" .= word ]))
        st `shouldBe` 200
        tl <- snapshotTabs (adTabsHandle deps)
        -- Only this session's tab went; the other one is untouched.
        map tRef (tlTabs tl) `shouldBe` [BoundSession other]

  -- Deliberate API totality with no requirement and no caller: it is named so
  -- it is not mistaken for symmetry with /archived (design §5.3).
  it "accepts mark:active, removes the file, and creates no tab" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      saveSessionMeta paths (markMeta sid)
      deps <- mkDepsFor paths
      let app = apiApp deps
      _ <- runAppStatus app =<< testPut ["api", "sessions", sidTxt, "mark"]
        (A.encode (A.object [ "mark" .= ("done" :: T.Text) ]))
      doesFileExist (sessionMarkPath paths sid) `shouldReturn` True
      st <- runAppStatus app =<< testPut ["api", "sessions", sidTxt, "mark"]
        (A.encode (A.object [ "mark" .= ("active" :: T.Text) ]))
      st `shouldBe` 200
      doesFileExist (sessionMarkPath paths sid) `shouldReturn` False
      tl <- snapshotTabs (adTabsHandle deps)
      tabCount tl `shouldBe` 0

  it "returns 404 for an unknown session" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      deps <- mkDepsFor paths
      st <- runAppStatus (apiApp deps) =<< testPut
        ["api", "sessions", "20260701-120000-063", "mark"]
        (A.encode (A.object [ "mark" .= ("done" :: T.Text) ]))
      st `shouldBe` 404

  describe "400s, whose body never echoes the caller-supplied id" $ do
    let badBodies =
          [ ("a missing field", A.encode (A.object []))
          , ("a non-string", A.encode (A.object [ "mark" .= (3 :: Int) ]))
          , ("a word outside the closed set", A.encode (A.object [ "mark" .= ("resume" :: T.Text) ]))
          , ("a case variant", A.encode (A.object [ "mark" .= ("Done" :: T.Text) ]))
          , ("invalid JSON", "{ not json")
          ]
    it "is 400 for each bad body, and never echoes the id" $
      withSystemTempDirectory "seal-api" $ \stateDir -> do
        let paths = fakePaths { spState = stateDir }
        saveSessionMeta paths (markMeta sid)
        deps <- mkDepsFor paths
        let app = apiApp deps
        let noId b t = not (BS.isInfixOf (TE.encodeUtf8 t) b)
        forM_ badBodies $ \(why, body) -> do
          (st, resp) <- runAppBody app =<< testPut ["api", "sessions", sidTxt, "mark"] body
          st `shouldBe` 400
          -- The fixed 400 text never echoes the caller-supplied id.
          (why, noId (BL.toStrict resp) sidTxt) `shouldBe` (why :: T.Text, True)
        -- The mark was never written by any of the refused requests.
        doesFileExist (sessionMarkPath paths sid) `shouldReturn` False

    it "is 400 for a malformed session id, and the body does not echo it" $
      withSystemTempDirectory "seal-api" $ \stateDir -> do
        let paths = fakePaths { spState = stateDir }
        deps <- mkDepsFor paths
        (st, resp) <- runAppBody (apiApp deps) =<< testPut
          ["api", "sessions", "not an id", "mark"]
          (A.encode (A.object [ "mark" .= ("done" :: T.Text) ]))
        st `shouldBe` 400
        BL.toStrict resp `shouldSatisfy` not . BS.isInfixOf (TE.encodeUtf8 "not an id")

  -- The mark does not read or write session.json, so a corrupt one cannot
  -- block a mark change (contrast PUT …/description).
  it "succeeds for a corrupt session.json, and the list still skips that session" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      createDirectoryIfMissing True (sessionDir paths sid)
      writeFile (sessionMetaPath paths sid) "{ not json"
      deps <- mkDepsFor paths
      let app = apiApp deps
      st <- runAppStatus app =<< testPut ["api", "sessions", sidTxt, "mark"]
        (A.encode (A.object [ "mark" .= ("done" :: T.Text) ]))
      st `shouldBe` 200
      (listStatus, listBody) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      listStatus `shouldBe` 200
      BL.toStrict listBody `shouldSatisfy` not . BS.isInfixOf (TE.encodeUtf8 sidTxt)

  it "succeeds for an already-archived session and leaves it in /api/sessions/archived" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      saveSessionMeta paths (markMeta sid)
      _ <- updateSessionArchived paths sid True
      deps <- mkDepsFor paths
      let app = apiApp deps
      st <- runAppStatus app =<< testPut ["api", "sessions", sidTxt, "mark"]
        (A.encode (A.object [ "mark" .= ("done" :: T.Text) ]))
      st `shouldBe` 200
      (archStatus, archBody) <- runAppBody app (testRequest methodGet ["api", "sessions", "archived"])
      archStatus `shouldBe` 200
      BL.toStrict archBody `shouldSatisfy` BS.isInfixOf (TE.encodeUtf8 sidTxt)

  it "broadcasts a lists frame" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      saveSessionMeta paths (markMeta sid)
      (deps, frames) <- withListsCapture =<< mkDepsFor paths
      frames `shouldReturn` 0
      st <- runAppStatus (apiApp deps) =<< testPut ["api", "sessions", sidTxt, "mark"]
        (A.encode (A.object [ "mark" .= ("done" :: T.Text) ]))
      st `shouldBe` 200
      frames `shouldReturn` 1

spec :: Spec
spec = describe "Seal.Gateway.API" $ do
  markSpec
  changedSpec
  staleSaveSpec
  toolsSpec
  -- Shared temp dir for all mkApp-based tests. POST /api/tabs/new with
  -- kind=provider calls newSession, which writes session.json under
  -- spState/sessions/. With spState="" that resolves to ./sessions/ in the
  -- CWD, polluting the repo root. The temp dir isolates these writes.
  -- runIO runs at spec-construction time; the OS cleans up $TMPDIR
  -- (/var/folders/... on macOS) automatically.
  sharedStateDir <- runIO $ do
    dir <- withSystemTempDirectory "seal-api-spec" pure
    createDirectoryIfMissing True (dir </> "sessions")
    pure dir

  let mkPaths = fakePaths { spState = sharedStateDir }
      mkApp = apiApp <$> mkDepsFor mkPaths
      mkAppWithHealth health = apiApp <$> mkDepsWithHealth mkPaths health
      -- An app whose Ollama readiness seam reports a chosen state, so the
      -- wire shape can be asserted (tests 9/10/11/31/32).
      mkAppWithReadiness r = do
        d <- mkDepsFor mkPaths
        pure (apiApp d { adOllamaReadiness = pure r })

  it "GET /api/health returns 200" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "health"])
    status `shouldBe` 200

  it "GET /api/health reports the WS status as up when the WS is healthy" $ do
    app <- mkApp
    (status, body) <- runAppBody app (testRequest methodGet ["api", "health"])
    status `shouldBe` 200
    healthField "wsStatus" (A.decode body) `shouldBe` Just (A.String "up")

  it "GET /api/health reports the WS status as failed when the WS could not bind" $ do
    -- The regression: the health endpoint used to report the CONFIGURED
    -- ws_port unconditionally, so a WS that failed to bind (port already
    -- in use) still advertised the dead port and the frontend connected
    -- to a non-WebSocket port.
    app <- mkAppWithHealth (StreamHealth "failed" 9092)
    (status, body) <- runAppBody app (testRequest methodGet ["api", "health"])
    status `shouldBe` 200
    let decoded = A.decode body
    healthField "wsStatus" decoded `shouldBe` Just (A.String "failed")
    healthField "wsPort" decoded `shouldBe` Just (A.Number 9092)
    case healthField "wsMessage" decoded of
      Just (A.String msg) -> msg `shouldSatisfy` T.isInfixOf "9092"
      other -> expectationFailure ("expected a wsMessage string, got " <> show other)

  it "GET /api/tabs returns 200" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "tabs"])
    status `shouldBe` 200

  it "GET /api/sessions returns 200" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "sessions"])
    status `shouldBe` 200

  it "GET /api/nonexistent returns 404" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "nonexistent"])
    status `shouldBe` 404

  it "POST /api/tabs/new with kind=provider returns 200" $ do
    app <- mkApp
    req <- testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("provider" :: T.Text), "provider" .= ("anthropic" :: T.Text), "model" .= ("claude-sonnet-4" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 200

  it "POST /api/tabs/new with kind=provider does NOT leave an orphan session when the tab insert fails (full tab list)" $ do
    -- Use a FRESH temp dir so sessions from other tests don't leak in and
    -- masquerade as orphans (every test gets its own TabsHandle, so a
    -- session created by another test has no backing tab in THIS handle).
    dir <- withSystemTempDirectory "seal-api-orphan" $ \d -> do
      createDirectoryIfMissing True (d </> "sessions")
      pure d
    let paths = fakePaths { spState = dir }
    deps <- mkDepsFor paths
    -- Fill the tab list to capacity (36 slots) so the next insert fails.
    -- The provider branch mints a session id and attempts the insert; the
    -- session.json must NOT be persisted when the insert fails, otherwise
    -- the orphan surfaces in Recent Sessions with no backing tab.
    replicateM_ 36 $ do
      hid <- newHarnessId
      void $ insertTabH (adTabsHandle deps) (BoundHarness hid) KindHarness Nothing
    -- Drive the request through the real handler so the orphan-prevention
    -- logic in handleTabNew is exercised.
    let appFull = apiApp deps
    req <- testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("provider" :: T.Text), "provider" .= ("anthropic" :: T.Text), "model" .= ("claude-sonnet-4" :: T.Text) ]))
    status <- runAppStatus appFull req
    status `shouldBe` 400
    -- No session.json should have been written for the failed insert —
    -- the fresh dir started empty, and the 36 harness tabs carry no
    -- session, so any on-disk session here is an orphan from this call.
    sessions <- listSessions paths
    sessions `shouldSatisfy` null

  it "POST /api/tabs/new {branch_from} WITHOUT branch_conv_len returns 400 (never a silent empty session)" $ do
    app <- mkApp
    req <- testPost ["api", "tabs", "new"]
      (A.encode (A.object
        [ "kind" .= ("provider" :: T.Text)
        , "provider" .= ("anthropic" :: T.Text)
        , "model" .= ("claude-sonnet-4" :: T.Text)
        , "branch_from" .= ("20260101-000000-000" :: T.Text)
        ]))
    status <- runAppStatus app req
    status `shouldBe` 400

  it "POST /api/tabs/new {branch_from} naming an unknown session returns 404" $ do
    app <- mkApp
    req <- testPost ["api", "tabs", "new"]
      (A.encode (A.object
        [ "kind" .= ("provider" :: T.Text)
        , "provider" .= ("anthropic" :: T.Text)
        , "model" .= ("claude-sonnet-4" :: T.Text)
        , "branch_from" .= ("20260101-000000-000" :: T.Text)
        , "branch_conv_len" .= (3 :: Int)
        ]))
    status <- runAppStatus app req
    status `shouldBe` 404

  it "POST /api/tabs/new with NEITHER branch field is a plain provider session (unchanged)" $ do
    dir <- withSystemTempDirectory "seal-api-plain" $ \d -> do
      createDirectoryIfMissing True (d </> "sessions")
      pure d
    let pathsPlain = fakePaths { spState = dir }
    deps <- mkDepsFor pathsPlain
    let appPlain = apiApp deps
    req <- testPost ["api", "tabs", "new"]
      (A.encode (A.object
        [ "kind" .= ("provider" :: T.Text)
        , "provider" .= ("anthropic" :: T.Text)
        , "model" .= ("claude-sonnet-4" :: T.Text)
        ]))
    status <- runAppStatus appPlain req
    status `shouldBe` 200
    sessionsPlain <- listSessions pathsPlain
    length sessionsPlain `shouldBe` (1 :: Int)

  it "END-TO-END: branching copies the parent transcript prefix into the child" $ do
    dir <- withSystemTempDirectory "seal-api-branch-e2e" $ \d -> do
      createDirectoryIfMissing True (d </> "sessions")
      pure d
    let pathsB = fakePaths { spState = dir }
    deps <- mkDepsFor pathsB
    let appB = apiApp deps
    -- 1. Create a parent session via the real endpoint.
    reqParent <- testPost ["api", "tabs", "new"]
      (A.encode (A.object
        [ "kind" .= ("provider" :: T.Text)
        , "provider" .= ("anthropic" :: T.Text)
        , "model" .= ("claude-sonnet-4" :: T.Text)
        ]))
    (statusParent, bodyParent) <- runAppBody appB reqParent
    statusParent `shouldBe` 200
    parentSidText <- case A.decode bodyParent of
      Just (A.Object o) -> case KeyMap.lookup (Key.fromText "session_id") o of
        Just (A.String t) -> pure t
        _                 -> expectationFailure "no session_id" >> pure ""
      _ -> expectationFailure "bad body" >> pure ""
    parentSid <- case mkSessionId parentSidText of
      Right x  -> pure x
      Left err -> expectationFailure (T.unpack err) >> fail "bad sid"
    -- 2. Give the parent a conversation.
    createDirectoryIfMissing True (sessionDir pathsB parentSid)
    BS.writeFile (sessionConversationPath pathsB parentSid)
      (BS.concat [ userConvLine "one", userConvLine "two", userConvLine "three" ])
    -- 2b. Session ids are timestamp-derived to the MILLISECOND, so minting
    -- the child in the same millisecond as the parent yields the SAME id —
    -- and branchSession refuses to clobber an existing session (a
    -- deliberate guard). Pause past a millisecond before branching. Real
    -- usage always has a human click between the two.
    threadDelay 20000
    -- 3. Branch from it at 2 lines.
    reqBranch <- testPost ["api", "tabs", "new"]
      (A.encode (A.object
        [ "kind" .= ("provider" :: T.Text)
        , "provider" .= ("anthropic" :: T.Text)
        , "model" .= ("claude-sonnet-4" :: T.Text)
        , "branch_from" .= parentSidText
        , "branch_conv_len" .= (2 :: Int)
        ]))
    (statusBranch, bodyBranch) <- runAppBody appB reqBranch
    when (statusBranch /= 200) $
      expectationFailure
        ("branch failed: status=" <> show statusBranch
         <> " body=" <> show bodyBranch)
    childSidText <- case A.decode bodyBranch of
      Just (A.Object o) -> case KeyMap.lookup (Key.fromText "session_id") o of
        Just (A.String t) -> pure t
        _                 -> expectationFailure "no child session_id" >> pure ""
      _ -> expectationFailure "bad body" >> pure ""
    childSid <- case mkSessionId childSidText of
      Right x  -> pure x
      Left err -> expectationFailure (T.unpack err) >> fail "bad child sid"
    -- 4. The child has exactly the first two conversation lines.
    childConv <- BS.readFile (sessionConversationPath pathsB childSid)
    childConv `shouldBe` BS.concat [ userConvLine "one", userConvLine "two" ]
    -- 5. The child's workdir does not exist (empty by construction).
    wdExists <- doesDirectoryExist (sessionWorkdir pathsB childSid)
    wdExists `shouldBe` False
    -- 6. The child does not inherit the parent's repo metadata.
    meta <- readSessionMeta pathsB childSid
    smRepoUrl meta `shouldBe` Nothing

  it "a fork through POST /api/tabs/new leaves no folder when no tab is free, and links back when one is" $ do
    dir <- withSystemTempDirectory "seal-api-tab-fork" $ \d -> do
      createDirectoryIfMissing True (d </> "sessions")
      pure d
    let pathsF = fakePaths { spState = dir }
    deps <- mkDepsFor pathsF
    let appF = apiApp deps
    parent <- postSessionNewIn appF (A.object [])
    BS.writeFile (sessionConversationPath pathsF parent) (userConvLine "one")
    replicateM_ 36 $ do
      hid <- newHarnessId
      void $ insertTabH (adTabsHandle deps) (BoundHarness hid) KindHarness Nothing
    threadDelay 20000
    let forkReq = testPost ["api", "tabs", "new"]
          (A.encode (A.object
            [ "kind" .= ("provider" :: T.Text), "provider" .= ("anthropic" :: T.Text), "model" .= ("claude-sonnet-4" :: T.Text)
            , "branch_from" .= sessionIdText parent, "branch_conv_len" .= (1 :: Int) ]))
    full <- runAppStatus appF =<< forkReq
    full `shouldBe` 400
    listDirectory (dir </> "sessions") `shouldReturn` [T.unpack (sessionIdText parent)]
    -- The same state with tabs free: the fork is made and links back.
    appFree <- apiApp <$> mkDepsFor pathsF
    (status, body) <- runAppBody appFree =<< forkReq
    status `shouldBe` 200
    child <- case A.decode body of
      Just (A.Object o) | Just (A.String t) <- lookupK "session_id" o, Right c <- mkSessionId t -> pure c
      _ -> fail ("no session_id in " <> show body)
    smBranchedFrom <$> readSessionMeta pathsF child `shouldReturn` Just parent

  it "POST /api/sessions/new with branch fields forks without a tab, even with all 36 tabs in use" $ do
    dir <- withSystemTempDirectory "seal-api-fork" $ \d -> do
      createDirectoryIfMissing True (d </> "sessions")
      pure d
    let pathsF = fakePaths { spState = dir }
    deps <- mkDepsFor pathsF
    replicateM_ 36 $ do
      hid <- newHarnessId
      void $ insertTabH (adTabsHandle deps) (BoundHarness hid) KindHarness Nothing
    let appF = apiApp deps
    parent <- postSessionNewIn appF (A.object [])
    BS.writeFile (sessionConversationPath pathsF parent)
      (BS.concat [ userConvLine "one", userConvLine "two", userConvLine "three" ])
    -- Session ids are minted to the millisecond.
    threadDelay 20000
    (status, body) <- runAppBody appF =<< testPost ["api", "sessions", "new"]
      (A.encode (A.object [ "branch_from" .= sessionIdText parent, "branch_conv_len" .= (2 :: Int) ]))
    status `shouldBe` 200
    child <- case A.decode body of
      Just (A.Object o) | Just (A.String t) <- lookupK "session_id" o, Right c <- mkSessionId t -> pure c
      _ -> fail ("no session_id in " <> show body)
    BS.readFile (sessionConversationPath pathsF child)
      `shouldReturn` BS.concat [ userConvLine "one", userConvLine "two" ]
    BS.readFile (sessionConversationPath pathsF parent)
      `shouldReturn` BS.concat [ userConvLine "one", userConvLine "two", userConvLine "three" ]
    (_, listBody) <- runAppBody appF (testRequest methodGet ["api", "sessions"])
    let infos = fromMaybe [] (A.decode listBody :: Maybe [A.Object])
        childInfo = [ o | o <- infos, lookupK "id" o == Just (A.String (sessionIdText child)) ]
    map (lookupK "branchedFrom") childInfo `shouldBe` [Just (A.String (sessionIdText parent))]

  it "a fork that fails partway leaves no folder behind" $ do
    dir <- withSystemTempDirectory "seal-api-fork-fail" $ \d -> do
      createDirectoryIfMissing True (d </> "sessions")
      pure d
    let pathsF = fakePaths { spState = dir }
    appF <- apiApp <$> mkDepsFor pathsF
    parent <- postSessionNewIn appF (A.object [])
    BS.writeFile (sessionConversationPath pathsF parent) (userConvLine "one")
    -- The conversation is copied, then reading the entries fails.
    let entries = sessionEntriesPath pathsF parent
    BS.writeFile entries "{}\n"
    setPermissions entries emptyPermissions
    threadDelay 20000
    status <- runAppStatus appF =<< testPost ["api", "sessions", "new"]
      (A.encode (A.object [ "branch_from" .= sessionIdText parent, "branch_conv_len" .= (1 :: Int) ]))
    setPermissions entries (setOwnerReadable True (setOwnerWritable True emptyPermissions))
    status `shouldBe` 500
    listDirectory (dir </> "sessions") `shouldReturn` [T.unpack (sessionIdText parent)]

  it "POST /api/sessions/new refuses a fork of an unknown session, or one without a length" $ do
    app <- mkApp
    unknown <- runAppStatus app =<< testPost ["api", "sessions", "new"]
      (A.encode (A.object [ "branch_from" .= ("20260101-000000-000" :: T.Text), "branch_conv_len" .= (1 :: Int) ]))
    unknown `shouldBe` 404
    noLen <- runAppStatus app =<< testPost ["api", "sessions", "new"]
      (A.encode (A.object [ "branch_from" .= ("20260101-000000-000" :: T.Text) ]))
    noLen `shouldBe` 400

  it "POST /api/tabs/new with kind=shell returns 501" $ do
    app <- mkApp
    req <- testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("shell" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 501

  it "POST /api/sessions/new creates a bare session and returns 200 + session_id" $ do
    app <- mkApp
    req <- testPost ["api", "sessions", "new"]
      (A.encode (A.object [ "provider" .= ("anthropic" :: T.Text), "model" .= ("claude-sonnet-4" :: T.Text) ]))
    (status, body) <- runAppBody app req
    status `shouldBe` 200
    case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> case KeyMap.lookup (Key.fromText "session_id") o of
        Just (A.String sid) -> T.length sid `shouldSatisfy` (> 0)
        _ -> expectationFailure ("expected session_id string, got: " <> show body)
      _ -> expectationFailure ("expected JSON object, got: " <> show body)
    -- No tab should have been inserted (bare session).
    app2 <- mkApp
    ( _, body2) <- runAppBody app2 (testRequest methodGet ["api", "tabs"])
    case A.decode body2 :: Maybe [A.Value] of
      Just tabs -> tabs `shouldSatisfy` null
      Nothing   -> expectationFailure "expected a tabs array"

  it "POST /api/sessions/new with headless=true labels the session channel \"bg\"" $ do
    meta <- postSessionNewMeta
      (A.object [ "provider" .= ("anthropic" :: T.Text), "model" .= ("claude-sonnet-4" :: T.Text), "headless" .= True ])
    -- /bg sessions carry channel "bg": TurnEngine.shouldAutoTab keys off it to
    -- keep a headless turn out of Active Tabs.
    smChannel meta `shouldBe` "bg"

  it "POST /api/sessions/new without a headless field labels the session channel \"web\"" $ do
    -- The default must stay "web" — the web UI calls this endpoint too.
    metaWeb <- postSessionNewMeta (A.object [])
    smChannel metaWeb `shouldBe` "web"
    -- An explicit `{"headless": false}` is also "web".
    metaExplicit <- postSessionNewMeta (A.object [ "headless" .= False ])
    smChannel metaExplicit `shouldBe` "web"


  it "POST /api/sessions/new marks an agent named in the request as the person's choice" $ do
    chosen <- postSessionNewMeta (A.object [ "agent" .= ("zoe" :: T.Text) ])
    (agentDefIdText <$> smAgent chosen) `shouldBe` Just "zoe"
    smAgentChosen chosen `shouldBe` True
    -- Without one the session gets the default, which nobody chose.
    unchosen <- postSessionNewMeta (A.object [])
    smAgentChosen unchosen `shouldBe` False

  it "POST /api/sessions/new marks a provider or model named in the request as the person's choice" $ do
    picked <- postSessionNewMeta (A.object [ "provider" .= ("ollama" :: T.Text), "model" .= ("qwen3" :: T.Text) ])
    smModel picked `shouldBe` "qwen3"
    smModelChosen picked `shouldBe` True
    onlyProvider <- postSessionNewMeta (A.object [ "provider" .= ("ollama" :: T.Text) ])
    smModelChosen onlyProvider `shouldBe` True
    -- Without either the session runs the default model, which nobody chose.
    unpicked <- postSessionNewMeta (A.object [ "agent" .= ("zoe" :: T.Text) ])
    smModelChosen unpicked `shouldBe` False

  it "POST /api/sessions/new honors an explicit channel (chat-channel origin)" $ do
    metaTg <- postSessionNewMeta (A.object [ "channel" .= ("telegram" :: T.Text) ])
    smChannel metaTg `shouldBe` "telegram"
    -- headless still wins: a bg session must stay "bg".
    metaBg <- postSessionNewMeta
      (A.object [ "channel" .= ("telegram" :: T.Text), "headless" .= True ])
    smChannel metaBg `shouldBe` "bg"
  it "POST /api/sessions/:id/new on a nonexistent session returns 404" $ do
    app <- mkApp
    req <- testPost ["api", "sessions", "99999999-000000-000", "new"] (A.encode (A.object []))
    status <- runAppStatus app req
    status `shouldBe` 404

  it "POST /api/sessions/:id/new on an existing session rebinds its tab + returns 200" $ do
    app <- mkApp
    -- First create a provider tab (which mints a session).
    req1 <- testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("provider" :: T.Text), "provider" .= ("anthropic" :: T.Text), "model" .= ("claude-sonnet-4" :: T.Text) ]))
    (s1, b1) <- runAppBody app req1
    s1 `shouldBe` 200
    oldSid <- case A.decode b1 :: Maybe A.Value of
      Just (A.Object o) -> case KeyMap.lookup (Key.fromText "session_id") o of
        Just (A.String sid) -> pure sid
        _ -> pure (error "expected session_id in tab-new response")
      _ -> pure (error "expected JSON object")
    -- Sleep >1ms so the new session mints a distinct id (formatSessionId is
    -- millisecond-precision; back-to-back mint calls in the same ms would
    -- collide).
    threadDelay 5000  -- 5ms
    -- Now POST /api/sessions/<oldSid>/new — should rebind the tab to a fresh sid.
    req2 <- testPost ["api", "sessions", oldSid, "new"] (A.encode (A.object []))
    (s2, b2) <- runAppBody app req2
    s2 `shouldBe` 200
    let mResp = A.decode b2 :: Maybe A.Value
    case mResp of
      Just (A.Object o) -> do
        case KeyMap.lookup (Key.fromText "session_id") o of
          Just (A.String newSid) -> newSid `shouldNotBe` oldSid
          _ -> expectationFailure ("expected session_id, got: " <> show b2)
        case KeyMap.lookup (Key.fromText "rebound") o of
          Just (A.Bool r) -> r `shouldBe` True
          _ -> expectationFailure ("expected rebound: true, got: " <> show b2)
        case KeyMap.lookup (Key.fromText "tab_index") o of
          Just (A.Number n) -> n `shouldBe` 0
          _ -> expectationFailure ("expected tab_index: 0, got: " <> show b2)
      _ -> expectationFailure ("expected JSON object, got: " <> show b2)
    -- The tab should now be bound to the NEW sid (one tab; ref != oldSid).
    ( _, tabsBody) <- runAppBody app (testRequest methodGet ["api", "tabs"])
    case A.decode tabsBody :: Maybe [A.Value] of
      Just [A.Object tabObj] ->
        case KeyMap.lookup (Key.fromText "session_id") tabObj of
          Just (A.String sid') -> sid' `shouldNotBe` oldSid
          _ -> expectationFailure "expected session_id in tab row"
      Just xs -> expectationFailure ("expected one tab, got " <> show (length xs))
      Nothing -> expectationFailure "expected a tabs array"

  -- ── WU-6: POST /api/sessions/:id/new accepts provider/model/channel and
  -- reports the outcome in a 200 body (never a 400 — see the D2 rationale
  -- in the plan: the session is minted before the rebind, so a 400 would
  -- discard the id the caller needs to print the warning + confirmation).
  describe "POST /api/sessions/:id/new (WU-6)" $ do
    it "honours provider/model/channel overrides (D2)" $
      withRebindNewEnv defaultRuntimeConfig (\_ -> pure ()) $ \deps paths -> do
        oldMeta <- newSession paths "old-prov" "old-model" "web" Nothing Nothing
        -- Bind a tab so the real rebind path is exercised (not the
        -- no-tab path).
        _ <- insertTabH (adTabsHandle deps) (BoundSession (smId oldMeta)) KindProvider Nothing
        threadDelay 5000  -- >1ms: sid minting is millisecond-precision
        req <- testPost ["api", "sessions", sessionIdText (smId oldMeta), "new"]
          (A.encode (A.object
            [ "provider" .= ("x" :: T.Text)
            , "model"    .= ("y" :: T.Text)
            , "channel"  .= ("telegram" :: T.Text) ]))
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 200
        o <- decodedObject body
        lookupK "provider" o `shouldBe` Just (A.String "x")
        lookupK "model" o `shouldBe` Just (A.String "y")
        lookupK "rebound" o `shouldBe` Just (A.Bool True)
        lookupK "rebind_error" o `shouldBe` Just A.Null
        newSid <- sidFromRebindResponse body
        newSid `shouldNotBe` smId oldMeta
        meta <- readSessionMeta paths newSid
        smProvider meta `shouldBe` "x"
        smModel meta `shouldBe` "y"
        smChannel meta `shouldBe` "telegram"

    it "inherits provider/model, takes the agent from config defaults, labels web" $
      withRebindNewEnv (defaultRuntimeConfig { rcDefaultAgent = Just "zoe" })
                       (`adbUpdate` zoeDef) $ \deps paths -> do
        let oldAgent = case mkAgentDefId "old-agent" of
              Right x -> x
              Left _  -> error "old agent id"
        oldMeta <- newSession paths "anthropic" "claude-sonnet-4" "web" (Just oldAgent) Nothing
        _ <- insertTabH (adTabsHandle deps) (BoundSession (smId oldMeta)) KindProvider Nothing
        threadDelay 5000
        req <- testPost ["api", "sessions", sessionIdText (smId oldMeta), "new"]
          (A.encode (A.object []))
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 200
        o <- decodedObject body
        lookupK "provider" o `shouldBe` Just (A.String "anthropic")
        lookupK "model" o `shouldBe` Just (A.String "claude-sonnet-4")
        newSid <- sidFromRebindResponse body
        meta <- readSessionMeta paths newSid
        smProvider meta `shouldBe` "anthropic"
        smModel meta `shouldBe` "claude-sonnet-4"
        smChannel meta `shouldBe` "web"
        -- D8: the config-default agent, NOT the old session's agent.
        smAgent meta `shouldBe` Just zoeIdForTest

    it "returns tab_index null + rebound false when no tab is bound" $
      withRebindNewEnv defaultRuntimeConfig (\_ -> pure ()) $ \deps paths -> do
        oldMeta <- newSession paths "anthropic" "m" "web" Nothing Nothing
        threadDelay 5000
        req <- testPost ["api", "sessions", sessionIdText (smId oldMeta), "new"]
          (A.encode (A.object []))
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 200
        o <- decodedObject body
        lookupK "tab_index" o `shouldBe` Just A.Null
        lookupK "rebound" o `shouldBe` Just (A.Bool False)
        lookupK "rebind_error" o `shouldBe` Just A.Null
        -- The session is still minted: the caller needs the id even when
        -- there was no tab to rebind.
        newSid <- sidFromRebindResponse body
        _ <- readSessionMeta paths newSid
        pure ()

  -- ── /new -x on the chat-channel (HTTP API) path ──────────────────────
  -- The chat-channel loop calls these two endpoints, not the registry /new
  -- command. Both must thread the `machine` through, and reject an unknown
  -- name BEFORE minting, or `-x tokyo` silently created an unpinned session
  -- that ran on the default machine (the reported bug).
  describe "session machine selection (chat-channel /new -x)" $ do

    it "POST /api/sessions/new persists the requested machine" $
      withMachineSessionEnv $ \deps paths -> do
        m <- machineOfNewSession deps paths
               (A.object [ "channel" .= ("telegram" :: T.Text)
                         , "machine" .= ("tokyo" :: T.Text) ])
        m `shouldBe` Just "tokyo"

    it "a fork through POST /api/sessions/new stays on the parent's machine" $
      withMachineSessionEnv $ \deps paths -> do
        let app = apiApp deps
        parent <- postSessionNewIn app (A.object [ "machine" .= ("tokyo" :: T.Text) ])
        BS.writeFile (sessionConversationPath paths parent) (userConvLine "one")
        -- Session ids are minted to the millisecond.
        threadDelay 20000
        m <- machineOfNewSession deps paths
               (A.object [ "branch_from" .= sessionIdText parent, "branch_conv_len" .= (1 :: Int) ])
        m `shouldBe` Just "tokyo"

    it "the server lists machines among its features" $
      gatewayFeatures `shouldContain` ["machines"]

    it "POST /api/sessions/new records the default machine when machine is omitted" $
      -- A session runs where it started: a later change of the default
      -- must not move it.
      withMachineSessionEnv $ \deps paths -> do
        m <- machineOfNewSession deps paths (A.object [ "channel" .= ("telegram" :: T.Text) ])
        m `shouldBe` Just "arrakis"

    it "POST /api/sessions/new records local when no default is set and local is allowed" $
      withSystemTempDirectory "seal-machine-local" $ \tmp -> do
        createDirectoryIfMissing True (tmp </> "sessions")
        let paths = fakePaths { spState = tmp, spHome = tmp, spConfig = tmp }
        deps <- mkDepsFor paths
        m <- machineOfNewSession deps paths (A.object [])
        m `shouldBe` Just "local"

    it "POST /api/sessions/new rejects an unknown machine with 400 and mints nothing" $
      withMachineSessionEnv $ \deps paths -> do
        beforeSessions <- listSessions paths
        req <- testPost ["api", "sessions", "new"]
          (A.encode (A.object [ "machine" .= ("nope" :: T.Text) ]))
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 400
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> case lookupK "error" o of
            Just (A.String e) -> do
              "unknown execution machine \"nope\"" `T.isInfixOf` e `shouldBe` True
              "tokyo" `T.isInfixOf` e `shouldBe` True
            _ -> expectationFailure ("expected an error string, got: " <> show body)
          _ -> expectationFailure ("expected a JSON object, got: " <> show body)
        afterSessions <- listSessions paths
        length afterSessions `shouldBe` length beforeSessions

    it "POST /api/sessions/:id/new persists the machine override" $
      withMachineSessionEnv $ \deps paths -> do
        oldMeta <- newSession paths "anthropic" "claude-sonnet-4" "telegram" Nothing Nothing
        threadDelay 5000
        req <- testPost ["api", "sessions", sessionIdText (smId oldMeta), "new"]
          (A.encode (A.object [ "machine" .= ("tokyo" :: T.Text) ]))
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 200
        newSid <- sidFromRebindResponse body
        meta <- readSessionMeta paths newSid
        (machineNameText <$> smMachine meta) `shouldBe` Just "tokyo"

    it "POST /api/sessions/:id/new rejects an unknown machine with 400 before minting" $
      withMachineSessionEnv $ \deps paths -> do
        oldMeta <- newSession paths "anthropic" "claude-sonnet-4" "telegram" Nothing Nothing
        beforeSessions <- listSessions paths
        req <- testPost ["api", "sessions", sessionIdText (smId oldMeta), "new"]
          (A.encode (A.object [ "machine" .= ("nope" :: T.Text) ]))
        status <- runAppStatus (apiApp deps) req
        status `shouldBe` 400
        afterSessions <- listSessions paths
        length afterSessions `shouldBe` length beforeSessions

    it "GET /api/sessions shows an unpinned session's resolved default, not local" $
      -- The second half of the reported bug: a session with no recorded
      -- machine showed the hardcoded `local` even though local is forbidden.
      -- The sidebar must show the machine the session actually resolves to.
      withMachineSessionEnv $ \deps paths -> do
        _ <- newSession paths "anthropic" "claude-sonnet-4" "web" Nothing Nothing
        (status, body) <- runAppBody (apiApp deps)
          (testRequest methodGet ["api", "sessions"])
        status `shouldBe` 200
        case A.decode body :: Maybe [A.Value] of
          Just [A.Object o] ->
            lookupK "machine" o `shouldBe` Just (A.String "arrakis")
          other -> expectationFailure
            ("expected exactly one session row, got: " <> show other)

  -- The rebind-failure branch is not reliably inducible over HTTP (it needs
  -- an out-of-range race or a same-millisecond sid collision), so it is
  -- pinned through the pure response builder the handler calls.
  describe "rebindNewResponse" $ do
    it "renders the no-tab response (tab_index null, rebound false)" $
      rebindNewResponse "20260101-000000-000" Nothing False Nothing "anthropic" "m"
        `shouldBe` A.object
          [ "session_id"   .= ("20260101-000000-000" :: T.Text)
          , "tab_index"    .= (Nothing :: Maybe Int)
          , "rebound"      .= False
          , "rebind_error" .= (Nothing :: Maybe T.Text)
          , "provider"     .= ("anthropic" :: T.Text)
          , "model"        .= ("m" :: T.Text)
          ]
    it "renders the rebind-failure response (200 body carrying the raw error)" $
      rebindNewResponse "sid" (Just 2) False (Just "tab index out of range") "p" "m"
        `shouldBe` A.object
          [ "session_id"   .= ("sid" :: T.Text)
          , "tab_index"    .= Just (2 :: Int)
          , "rebound"      .= False
          , "rebind_error" .= (Just "tab index out of range" :: Maybe T.Text)
          , "provider"     .= ("p" :: T.Text)
          , "model"        .= ("m" :: T.Text)
          ]

  -- ── WU-3: the POST /api/sessions/:id/setup-repo body parser (widened from
  -- the url-only 'parseRepoUrl') and the response mapper. Both are pure, so
  -- they are pinned directly rather than through the HTTP wiring.
  describe "parseSetupRepoBody" $ do
    let url = "https://github.com/o/r" :: T.Text
    it "returns the url with no branch when the branch is absent" $
      parseSetupRepoBody (A.encode (A.object ["url" .= url]))
        `shouldBe` Just (url, Nothing)

    it "returns the branch when it is a non-blank string" $
      parseSetupRepoBody (A.encode (A.object
        [ "url" .= url, "branch" .= ("dev" :: T.Text) ]))
        `shouldBe` Just (url, Just "dev")

    it "treats an empty branch as absent" $
      parseSetupRepoBody (A.encode (A.object
        [ "url" .= url, "branch" .= ("" :: T.Text) ]))
        `shouldBe` Just (url, Nothing)

    it "treats a whitespace-only branch as absent" $
      parseSetupRepoBody (A.encode (A.object
        [ "url" .= url, "branch" .= ("   " :: T.Text) ]))
        `shouldBe` Just (url, Nothing)

    it "treats a null branch as absent" $
      parseSetupRepoBody (A.encode (A.object
        [ "url" .= url, "branch" .= A.Null ]))
        `shouldBe` Just (url, Nothing)

    it "never reads a non-string branch as a branch" $
      parseSetupRepoBody (A.encode (A.object
        [ "url" .= url, "branch" .= (42 :: Int) ]))
        `shouldBe` Just (url, Nothing)

    it "rejects a body with no url" $
      parseSetupRepoBody (A.encode (A.object ["branch" .= ("dev" :: T.Text)]))
        `shouldBe` (Nothing :: Maybe (T.Text, Maybe T.Text))

    it "rejects a blank url" $
      parseSetupRepoBody (A.encode (A.object ["url" .= ("" :: T.Text)]))
        `shouldBe` (Nothing :: Maybe (T.Text, Maybe T.Text))

    it "rejects a body that is not a JSON object" $ do
      parseSetupRepoBody "not json"
        `shouldBe` (Nothing :: Maybe (T.Text, Maybe T.Text))
      parseSetupRepoBody "[1,2,3]"
        `shouldBe` (Nothing :: Maybe (T.Text, Maybe T.Text))

  -- The response mapper is pinned directly (rather than over HTTP): the route
  -- hands 'handleSetupRepo's 'Either' straight to it.
  describe "handleSetupRepoResponse" $ do
    it "maps a Left to 400 carrying the error text" $ do
      let (st, body) = respStatusBody
            (handleSetupRepoResponse (Left "SETUP_REPO: invalid branch: bad branch"))
      st `shouldBe` 400
      o <- decodedObject body
      lookupK "error" o
        `shouldBe` Just (A.String "SETUP_REPO: invalid branch: bad branch")

    it "maps a Right to 200 {ok:true, message}" $ do
      let (st, body) = respStatusBody
            (handleSetupRepoResponse (Right "cloned r (dev)"))
      st `shouldBe` 200
      o <- decodedObject body
      lookupK "ok" o `shouldBe` Just (A.Bool True)
      lookupK "message" o `shouldBe` Just (A.String "cloned r (dev)")

  -- ── WU-6: GET /api/commands — the slash-command menu the chat channels
  -- render (/help on Signal/Telegram). Canonical names only, no aliases.
  describe "GET /api/commands (WU-6)" $ do
    it "returns [] when the send plumbing is unwired" $ do
      app <- mkApp
      (status, body) <- runAppBody app (testRequest methodGet ["api", "commands"])
      status `shouldBe` 200
      A.decode body `shouldBe` Just ([] :: [A.Value])

    runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
      let registry = mkRegistry
            [ menuSpec "alpha" "Alpha synopsis"
            , menuSpec "beta" "Beta synopsis"
            ]
          baseDeps = ateDeps env
          deps = baseDeps
            { adSend = fmap (\sd -> sd { sdRegistry = registry }) (adSend baseDeps) }
      (status, body) <- runAppBody (apiApp deps) (testRequest methodGet ["api", "commands"])
      status `shouldBe` 200
      A.decode body `shouldBe` Just
        [ A.object
            [ "name" .= ("alpha" :: T.Text)
            , "synopsis" .= ("Alpha synopsis" :: T.Text) ]
        , A.object
            [ "name" .= ("beta" :: T.Text)
            , "synopsis" .= ("Beta synopsis" :: T.Text) ]
        ]

  -- ── WU-10: GET /api/machines — the web new-tab picker's data source.
  describe "GET /api/machines (WU-10)" $ do
    it "returns 200 with a machines array and a default field" $ do
      app <- mkApp
      (status, body) <- runAppBody app (testRequest methodGet ["api", "machines"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> do
          -- The new shape: a `machines` array with per-entry config fields,
          -- and a top-level `default` field (string or null) for picker
          -- backward compat.
          o `shouldSatisfy` KeyMap.member (Key.fromText "machines")
          o `shouldSatisfy` KeyMap.member (Key.fromText "default")
        other -> expectationFailure ("expected an object, got " <> show other)

    it "lists `local` when allow_localhost is on (the default)" $ do
      app <- mkApp
      (_, body) <- runAppBody app (testRequest methodGet ["api", "machines"])
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) ->
          case KeyMap.lookup (Key.fromText "machines") o of
            Just (A.Array xs) ->
              let names = [ name
                          | A.Object entry <- V.toList xs
                          , Just (A.String name) <- [KeyMap.lookup (Key.fromText "name") entry]
                          ]
              in names `shouldContain` ["local" :: T.Text]
            other -> expectationFailure ("expected an array, got " <> show other)
        other -> expectationFailure ("expected an object, got " <> show other)

    it "never returns an identity or key hash — negative" $ do
      -- The identity field (SSH key file path) is never exposed in any
      -- endpoint. `host` and `user` are now legitimately in the response
      -- (they are SSH connection parameters, not secrets), but `identity`
      -- and any key hash must never appear.
      app <- mkApp
      (_, body) <- runAppBody app (testRequest methodGet ["api", "machines"])
      let rendered = TE.decodeUtf8 (BL.toStrict body)
      rendered `shouldNotSatisfy` T.isInfixOf "identity"
      rendered `shouldNotSatisfy` T.isInfixOf "SHA256"

    it "includes the local machine with is_local true" $ do
      app <- mkApp
      (_, body) <- runAppBody app (testRequest methodGet ["api", "machines"])
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) ->
          case KeyMap.lookup (Key.fromText "machines") o of
            Just (A.Array xs) -> do
              let localEntry = [ e
                               | A.Object e <- V.toList xs
                               , Just (A.String "local") <- [KeyMap.lookup (Key.fromText "name") e]
                               ]
              case localEntry of
                [e] -> case KeyMap.lookup (Key.fromText "is_local") e of
                  Just (A.Bool b) -> b `shouldBe` True
                  other -> expectationFailure ("expected is_local bool, got " <> show other)
                _ -> expectationFailure "expected exactly one local entry"
            other -> expectationFailure ("expected an array, got " <> show other)
        other -> expectationFailure ("expected an object, got " <> show other)

  it "GET /api/harnesses returns 200" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "harnesses"])
    status `shouldBe` 200

  it "GET /api/harnesses/discover returns 200" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "harnesses", "discover"])
    status `shouldBe` 200

  it "POST /api/adopt without consent_confirmed returns 400" $ do
    app <- mkApp
    req <- testPost ["api", "adopt"]
      (A.encode (A.object [ "session" .= ("s" :: T.Text), "window" .= ("w" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 400

  it "POST /api/adopt with consent_confirmed=true returns 200" $ do
    app <- mkApp
    req <- testPost ["api", "adopt"]
      (A.encode (A.object [ "session" .= ("s" :: T.Text), "window" .= ("w" :: T.Text), "consent_confirmed" .= True ]))
    status <- runAppStatus app req
    status `shouldBe` 200

  it "POST /api/tabs/0/close returns 204 after a tab is created" $ do
    app <- mkApp
    req1 <- testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("provider" :: T.Text) ]))
    _ <- runAppStatus app req1
    req2 <- testPost ["api", "tabs", "0", "close"] BL.empty
    status <- runAppStatus app req2
    status `shouldBe` 204

  it "POST /api/tabs/0/close returns 404 when no tab exists" $ do
    app <- mkApp
    req <- testPost ["api", "tabs", "0", "close"] BL.empty
    status <- runAppStatus app req
    status `shouldBe` 404

  it "POST /api/tabs/0/rename renames the tab" $ do
    app <- mkApp
    _ <- runAppStatus app =<< testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("provider" :: T.Text) ]))
    req <- testPost ["api", "tabs", "0", "rename"]
      (A.encode (A.object [ "label" .= ("renamed" :: T.Text) ]))
    (status, body) <- runAppBody app req
    status `shouldBe` 200
    case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> do
        lookupK "label" o `shouldBe` Just (A.String "renamed")
        lookupK "tab_index" o `shouldBe` Just (A.Number 0)
      other -> error ("unexpected rename body: " ++ show other)

  it "POST /api/tabs/9/rename returns 404 for an out-of-range index" $ do
    app <- mkApp
    req <- testPost ["api", "tabs", "9", "rename"]
      (A.encode (A.object [ "label" .= ("x" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 404

  it "POST /api/tabs/0/rename returns 400 for a blank label" $ do
    app <- mkApp
    _ <- runAppStatus app =<< testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("provider" :: T.Text) ]))
    req <- testPost ["api", "tabs", "0", "rename"]
      (A.encode (A.object [ "label" .= ("   " :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 400

  it "POST /api/tabs/new {kind:resume} opens a tab on an existing session" $ do
    app <- mkApp
    (_, newBody) <- runAppBody app =<< testPost ["api", "sessions", "new"]
      (A.encode (A.object []))
    sid <- case A.decode newBody :: Maybe A.Value of
      Just (A.Object o) -> case lookupK "session_id" o of
        Just (A.String t) -> pure t
        _                 -> error "sessions/new response had no session_id"
      _ -> error "sessions/new returned a non-object"
    req <- testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("resume" :: T.Text), "session_id" .= sid ]))
    (status, body) <- runAppBody app req
    status `shouldBe` 200
    case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> lookupK "session_id" o `shouldBe` Just (A.String sid)
      other -> error ("unexpected resume body: " ++ show other)

  it "POST /api/tabs/new {kind:resume} returns 404 for an unknown session" $ do
    app <- mkApp
    req <- testPost ["api", "tabs", "new"]
      (A.encode (A.object
        [ "kind" .= ("resume" :: T.Text)
        , "session_id" .= ("20200101-000000-999" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 404

  it "POST /api/tabs/0/dismiss returns 204" $ do
    app <- mkApp
    req1 <- testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("provider" :: T.Text) ]))
    _ <- runAppStatus app req1
    req2 <- testPost ["api", "tabs", "0", "dismiss"] BL.empty
    status <- runAppStatus app req2
    status `shouldBe` 204

  it "POST /api/tabs/0/acknowledge returns 204" $ do
    app <- mkApp
    req1 <- testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("provider" :: T.Text) ]))
    _ <- runAppStatus app req1
    req2 <- testPost ["api", "tabs", "0", "acknowledge"] BL.empty
    status <- runAppStatus app req2
    status `shouldBe` 204

  it "POST /api/tabs/0/release returns 204" $ do
    app <- mkApp
    req1 <- testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("provider" :: T.Text) ]))
    _ <- runAppStatus app req1
    req2 <- testPost ["api", "tabs", "0", "release"] BL.empty
    status <- runAppStatus app req2
    status `shouldBe` 204

  it "POST /api/tabs/0/destroy returns 204" $ do
    app <- mkApp
    req1 <- testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("provider" :: T.Text) ]))
    _ <- runAppStatus app req1
    req2 <- testPost ["api", "tabs", "0", "destroy"] BL.empty
    status <- runAppStatus app req2
    status `shouldBe` 204

  -- T11: sessions + agents + providers + context-window routes

  it "GET /api/sessions returns 200 with a JSON array (empty store)" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "sessions"])
    status `shouldBe` 200

  it "GET /api/sessions includes firstMessageSnippet from conversation.jsonl" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      let convLine :: Message -> BL.ByteString
          convLine m = A.encode m <> "\n"
          conv = [ Message User [CbText "Fix the login bug please"]
                  , Message Assistant [CbText "Sure, let me look"]
                  ]
      BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (mconcat (map convLine conv)))
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode sessions body: " ++ show body)
      length arr `shouldBe` 1
      let o = case arr of
            (A.Object m : _) -> m
            _ -> error "first session not an object"
      lookupK "firstMessageSnippet" o `shouldBe` Just (A.String "Fix the login bug please")

  it "GET /api/sessions truncates long firstMessageSnippet to 80 chars + ellipsis" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      let longMsg = T.replicate 100 "x"
          convLine :: Message -> BL.ByteString
          convLine m = A.encode m <> "\n"
      BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (convLine (Message User [CbText longMsg])))
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode sessions body: " ++ show body)
      let o = case arr of
            (A.Object m : _) -> m
            _ -> error "first session not an object"
      case lookupK "firstMessageSnippet" o of
        Just (A.String snippet) -> do
          T.length snippet `shouldBe` 81
          T.drop 80 snippet `shouldBe` "…"
        other -> error ("unexpected snippet: " ++ show other)

  it "GET /api/sessions returns null firstMessageSnippet when no conversation exists" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode sessions body: " ++ show body)
      let o = case arr of
            (A.Object m : _) -> m
            _ -> error "first session not an object"
      lookupK "firstMessageSnippet" o `shouldBe` Just A.Null

  it "GET /api/sessions surfaces lastUserMessageAt = the most recent request entry's timestamp" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      let convLine :: Message -> BL.ByteString
          convLine m = A.encode m <> "\n"
          -- Two user turns + one assistant turn so the LAST user message is
          -- the SECOND request entry, not the first.
          conv = [ Message User [CbText "first question"]
                  , Message Assistant [CbText "first answer"]
                  , Message User [CbText "second question"]
                  ]
      BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (mconcat (map convLine conv)))
      -- entries.jsonl: request / response / request. The most recent
      -- request entry's timestamp (2026-07-01T12:00:05.000Z) is what
      -- lastUserMessageAt must return.
      BC.writeFile (sdir </> "entries.jsonl") $ BC.pack $ unlines
        [ "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:00.100Z\",\"kind\":\"request\",\"convLen\":1}"
        , "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:01.234Z\",\"kind\":\"response\",\"convLen\":2}"
        , "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:05.000Z\",\"kind\":\"request\",\"convLen\":3}"
        ]
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode sessions body: " ++ show body)
      let o = case arr of
            (A.Object m : _) -> m
            _ -> error "first session not an object"
      lookupK "lastUserMessageAt" o `shouldBe` Just (A.String "2026-07-01T12:00:05.000Z")

  it "GET /api/sessions returns null lastUserMessageAt when no conversation exists" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode sessions body: " ++ show body)
      let o = case arr of
            (A.Object m : _) -> m
            _ -> error "first session not an object"
      lookupK "lastUserMessageAt" o `shouldBe` Just A.Null

  it "GET /api/sessions surfaces tokensUsed = last response's input+output" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      -- Two completed responses; the LAST one's occupancy (400+50) is what the
      -- status bar must show. A cumulative sum (or a per-window reduce) would
      -- give a different number.
      BC.writeFile (sdir </> "entries.jsonl") $ BC.pack $ unlines
        [ "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:00.100Z\",\"kind\":\"request\",\"convLen\":1}"
        , "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:01.234Z\",\"kind\":\"response\",\"convLen\":2,\"usage\":{\"input\":100,\"output\":20}}"
        , "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:02.000Z\",\"kind\":\"request\",\"convLen\":3}"
        , "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:03.000Z\",\"kind\":\"response\",\"convLen\":4,\"usage\":{\"input\":400,\"output\":50}}"
        ]
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode sessions body: " ++ show body)
      let o = case arr of
            (A.Object m : _) -> m
            _ -> error "first session not an object"
      lookupK "tokensUsed" o `shouldBe` Just (A.Number 450)
      -- tokensTotal is the whole session's sum: (100+20) + (400+50).
      lookupK "tokensTotal" o `shouldBe` Just (A.Number 570)

  it "GET /api/sessions reports lastActive as the newest entry's time, not the creation time" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      BC.writeFile (sdir </> "entries.jsonl") $ BC.pack $ unlines
        [ "{\"id\":\"r1\",\"ts\":\"2026-07-01T12:00:00.100Z\",\"kind\":\"request\",\"convLen\":1}"
        , "{\"id\":\"a1\",\"ts\":\"2026-07-01T12:00:01.234Z\",\"kind\":\"response\",\"convLen\":2}"
        , "{\"id\":\"h1\",\"ts\":\"2026-07-02T08:30:00.000Z\",\"kind\":\"harness\",\"convLen\":0}"
        ]
      deps <- mkDepsFor paths
      (status, body) <- runAppBody (apiApp deps) (testRequest methodGet ["api", "sessions"])
      status `shouldBe` 200
      let o = case A.decode body :: Maybe [A.Value] of
            Just (A.Object m : _) -> m
            other -> error ("unexpected sessions body: " ++ show other)
          expected = UTCTime (fromGregorian 2026 7 2) (8 * 3600 + 30 * 60)
          asTime v = case A.fromJSON v of
            A.Success t -> Just (t :: UTCTime)
            A.Error _ -> Nothing
      (lookupK "lastActive" o >>= asTime) `shouldBe` Just expected
      (lookupK "createdAt" o >>= asTime) `shouldBe` Just (UTCTime (fromGregorian 2026 7 1) 0)

  it "GET /api/lists gives each session its newest entry's id and time" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      BC.writeFile (sdir </> "entries.jsonl") $ BC.pack $ unlines
        [ "{\"id\":\"r1\",\"ts\":\"2026-07-01T12:00:00.100Z\",\"kind\":\"request\",\"convLen\":1}"
        , "{\"id\":\"a1\",\"ts\":\"2026-07-01T12:00:01.234Z\",\"kind\":\"response\",\"convLen\":2}"
        , "{\"id\":\"h1\",\"ts\":\"2026-07-01T12:00:02.000Z\",\"kind\":\"harness\",\"convLen\":0}"
        ]
      deps <- mkDepsFor paths
      (status, body) <- runAppBody (apiApp deps) (testRequest methodGet ["api", "lists"])
      status `shouldBe` 200
      let o = case A.decode body :: Maybe A.Value of
            Just (A.Object top) -> case lookupK "recentSessions" top of
              Just (A.Array xs) | [A.Object m] <- foldr (:) [] xs -> m
              other -> error ("unexpected recentSessions: " ++ show other)
            other -> error ("unexpected lists body: " ++ show other)
      lookupK "lastEntryId" o `shouldBe` Just (A.String "a1")
      lookupK "lastEntryAt" o `shouldBe` Just (A.String "2026-07-01T12:00:01.234Z")

  it "GET /api/sessions returns null tokensUsed when no response reported usage" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode sessions body: " ++ show body)
      let o = case arr of
            (A.Object m : _) -> m
            _ -> error "first session not an object"
      lookupK "tokensUsed" o `shouldBe` Just A.Null
      lookupK "tokensTotal" o `shouldBe` Just A.Null

  it "GET /api/sessions/archived returns 200 with [] when none archived" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "sessions", "archived"])
    status `shouldBe` 200

  it "GET /api/sessions/<sid>/transcript returns 200 with [] (no file)" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "sessions", "sess1", "transcript"])
    status `shouldBe` 200

  it "GET /api/sessions/<sid>/transcript emits a Server-Timing header (missing source)" $ do
    app <- mkApp
    (status, _body, hdrs) <- runAppBodyHeaders app
      (testRequest methodGet ["api", "sessions", "sess1", "transcript"])
    status `shouldBe` 200
    -- The header must be present, name-cased correctly, and carry the
    -- `missing` source desc so the frontend can distinguish an empty
    -- response from a not-found session.
    let timing = lookup "Server-Timing" hdrs
    timing `shouldSatisfy` isJust
    BC.unpack (fromJust timing) `shouldContain` "src;desc=\"missing\""
    BC.unpack (fromJust timing) `shouldContain` "tt;dur=0;desc=\"total\""

  it "GET /api/sessions/<sid>/transcript emits a Server-Timing header naming the source and entry count" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      -- Indexed transcript format: write conversation.jsonl only (no entries.jsonl
      -- sidecar) so the source is TSConvOnly.
      let convLine :: Message -> BL.ByteString
          convLine m = A.encode m <> "\n"
          conv = [ Message User [CbText "hi there"]
                 , Message Assistant [CbText "hello back"]
                 ]
      BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (mconcat (map convLine conv)))
      app <- apiApp <$> mkDepsFor paths
      (status, _body, hdrs) <- runAppBodyHeaders app
        (testRequest methodGet ["api", "sessions", sidTxt, "transcript"])
      status `shouldBe` 200
      let timing = lookup "Server-Timing" hdrs
      timing `shouldSatisfy` isJust
      let t = BC.unpack (fromJust timing)
      t `shouldContain` "src;desc=\"conv-only\""
      t `shouldContain` "n;desc=\"2\""

  it "GET /api/sessions/<sid>/transcript rewrites conversation.jsonl blocks to Anthropic shape" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      -- Write a conversation.jsonl using the same on-disk shape the
      -- indexed transcript writer produces (GHC-Generics @tag@/@contents@).
      let convLine :: Message -> BL.ByteString
          convLine m = A.encode m <> "\n"
          conv = [ Message User [CbText "hi there"]
                 , Message Assistant [CbText "hello back"]
                 ]
      BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (mconcat (map convLine conv)))
      -- No session.json -> smModel fallback is fine for this test; the
      -- active IORef holds fakeMeta so the model comes from there.
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app
        (testRequest methodGet ["api", "sessions", sidTxt, "transcript"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode transcript body: " ++ show body)
      length arr `shouldBe` 2
      -- Each conversation entry gets a distinct, stable id derived from its
      -- line index (conversation.jsonl carries no per-entry id). Without
      -- this, every entry would share id "" and the frontend's
      -- reconcileEntries dedup would collapse them onto the first entry,
      -- rendering the assistant message twice and dropping the user message.
      let ids = [ case e of { A.Object m -> lookupK "id" m; _ -> Nothing } | e <- arr ]
      ids `shouldBe` [ Just (A.String "0"), Just (A.String "1") ]
      -- The assistant (response) entry's payload must contain a text block
      -- in the Anthropic shape {type:"text", text:"..."}, NOT the
      -- generic-derived {tag:"CbText", contents:"..."} shape. Otherwise the
      -- frontend renders "(empty response)".
      let respEntry = arr !! 1
          o = case respEntry of { A.Object m -> m; _ -> error "not obj" }
          parsed = case lookupK "payload" o of
            Just v -> v
            Nothing -> error "no payload"
          contentBlocks = case parsed of
            A.Object m -> case lookupK "content" m of
              Just (A.Array a) -> a
              _ -> error "no content array"
            _ -> error "payload not object"
          firstBlock = case length contentBlocks of
            0 -> error "no blocks"
            _ -> contentBlocks V.! 0
          blockObj = case firstBlock of
            A.Object m -> m
            _ -> error "block not object"
      lookupK "type" blockObj `shouldBe` Just (A.String "text")
      lookupK "text" blockObj `shouldBe` Just (A.String "hello back")

  it "GET /api/sessions/<sid>/transcript rewrites CbToolUse and CbToolResult blocks to Anthropic shape" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      -- Write a conversation with tool_use (Assistant) + tool_result (User).
      -- The on-disk shape is aeson's default TaggedObject: CbToolUse fields
      -- are at the TOP LEVEL alongside "tag" (no "contents" wrapper). If
      -- cbToFrontend looks for them under "contents", it falls back to a
      -- text block with raw JSON — which is the bug this test guards against.
      let convLine :: Message -> BL.ByteString
          convLine m = A.encode m <> "\n"
          conv = [ Message User [CbText "list files"]
                  , Message Assistant
                      [ CbToolUse (ToolCallId "call_0") (OpName "FILE_READ")
                          (A.object ["path" .= ("src/main.hs" :: T.Text)])
                      ]
                  , Message User
                      [ CbToolResult (ToolCallId "call_0")
                          [TrpText "module Main where"]
                          False
                      ]
                  , Message Assistant [CbText "done"]
                  ]
      BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (mconcat (map convLine conv)))
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app
        (testRequest methodGet ["api", "sessions", sidTxt, "transcript"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode transcript body: " ++ show body)
      length arr `shouldBe` 4
      -- Entry 1 (Assistant tool_use) must produce a tool_use block, NOT a
      -- fallback text block with raw JSON.
      let respEntry = arr !! 1
          ro = case respEntry of { A.Object m -> m; _ -> error "resp not obj" }
          rparsed = case lookupK "payload" ro of
            Just v -> v
            Nothing -> error "no resp payload"
          rcontent = case rparsed of
            A.Object m -> case lookupK "content" m of
              Just (A.Array a) -> a
              _ -> error "no resp content array"
            _ -> error "resp payload not object"
          toolUseBlock = case rcontent V.! 0 of
            A.Object m -> m
            _ -> error "tool_use block not object"
      lookupK "type" toolUseBlock `shouldBe` Just (A.String "tool_use")
      lookupK "id"   toolUseBlock `shouldBe` Just (A.String "call_0")
      lookupK "name" toolUseBlock `shouldBe` Just (A.String "FILE_READ")
      -- Entry 2 (User tool_result) must produce a tool_result block, NOT a
      -- fallback text block. This is the entry that was rendering as a "You"
      -- message with raw JSON.
      let reqEntry = arr !! 2
          qo = case reqEntry of { A.Object m -> m; _ -> error "req not obj" }
          qparsed = case lookupK "payload" qo of
            Just v -> v
            Nothing -> error "no req payload"
          qmsgs = case qparsed of
            A.Object m -> case lookupK "messages" m of
              Just (A.Array a) -> a
              _ -> error "no messages array"
            _ -> error "req payload not object"
          qmsg = case qmsgs V.! 0 of
            A.Object m -> case lookupK "content" m of
              Just (A.Array a) -> a
              _ -> error "no msg content array"
            _ -> error "msg not object"
          toolResultBlock = case qmsg V.! 0 of
            A.Object m -> m
            _ -> error "tool_result block not object"
      lookupK "type"        toolResultBlock `shouldBe` Just (A.String "tool_result")
      lookupK "tool_use_id" toolResultBlock `shouldBe` Just (A.String "call_0")
      lookupK "is_error"    toolResultBlock `shouldBe` Just (A.Bool False)
      -- The content field must be rewritten from the on-disk ToolResultPart
      -- encoding (bare strings: ["module Main where"]) to the Anthropic
      -- shape: [{type:"text", text:"module Main where"}].
      case lookupK "content" toolResultBlock of
        Just (A.Array parts) -> do
          let p0 = case V.toList parts of (x : _) -> x; [] -> error "empty parts"
          case p0 of
            A.Object po -> do
              lookupK "type" po `shouldBe` Just (A.String "text")
              lookupK "text" po `shouldBe` Just (A.String "module Main where")
            _ -> error ("content part is not an object: " ++ show p0)
        other -> error ("content is not an array: " ++ show other)

  it "GET /api/sessions/<sid>/transcript?preview_bytes shortens a long tool result and says where it is" $
    withBigToolResult $ \app sidTxt big -> do
      let partOf body = case A.decode body :: Maybe [A.Value] of
            Just xs -> listToMaybe (drop 2 xs) >>= toolResultPart
            Nothing -> Nothing
      (_, full) <- runAppBody app (testRequest methodGet ["api", "sessions", sidTxt, "transcript"])
      (partOf full >>= lookupK "text") `shouldBe` Just (A.String big)
      (status, body) <- runAppBody app
        (testRequestWithQuery ["api", "sessions", sidTxt, "transcript"] [("preview_bytes", Just "16")])
      status `shouldBe` 200
      let short = partOf body
      (short >>= lookupK "text") `shouldBe` Just (A.String (T.take 16 big))
      (short >>= lookupK "truncated") `shouldBe` Just (A.Bool True)
      (short >>= lookupK "totalBytes") `shouldBe` Just (A.toJSON (T.length big))
      (short >>= lookupK "ref") `shouldBe` Just (A.object ["entryId" .= ("2" :: T.Text), "block" .= (0 :: Int), "part" .= (0 :: Int)])

  it "GET /api/sessions/<sid>/transcript/tool-result gives slices that join to the whole result" $
    withBigToolResult $ \app sidTxt big -> do
      let ask offset = runAppBody app (testRequestWithQuery ["api", "sessions", sidTxt, "transcript", "tool-result"]
            [("entry", Just "2"), ("block", Just "0"), ("part", Just "0"), ("offset", Just (BC.pack (show offset))), ("limit", Just "300")])
          collect :: Int -> Int -> IO [T.Text]
          collect n offset
            | n > 10 = error "did not end"
            | otherwise = do
                (status, body) <- ask offset
                status `shouldBe` 200
                case A.decode body of
                  Just (A.Object o) -> do
                    lookupK "offset" o `shouldBe` Just (A.toJSON offset)
                    lookupK "totalBytes" o `shouldBe` Just (A.toJSON (T.length big))
                    let text = case lookupK "text" o of Just (A.String t) -> t; _ -> error "no text"
                    case lookupK "nextOffset" o of
                      Just (A.Number next) -> (text :) <$> collect (n + 1) (round next)
                      _ -> pure [text]
                  _ -> error ("not an object: " <> show body)
      slices <- collect 0 16
      map T.length slices `shouldBe` [300, 300, 300, 84]
      T.concat (T.take 16 big : slices) `shouldBe` big
      (past, _) <- ask (1001 :: Int)
      past `shouldBe` 400
      (other, _) <- runAppBody app (testRequestWithQuery ["api", "sessions", sidTxt, "transcript", "tool-result"]
        [("entry", Just "1"), ("block", Just "0"), ("part", Just "0"), ("offset", Just "0")])
      other `shouldBe` 404

  it "GET /api/sessions/<sid>/transcript pulls per-entry timestamps from entries.jsonl" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let convLine :: Message -> BL.ByteString
          convLine m = A.encode m <> "\n"
          conv = [ Message User [CbText "hi there"]
                  , Message Assistant [CbText "hello back"]
                  ]
      BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (mconcat (map convLine conv)))
      -- entries.jsonl with two request/response entries carrying distinct
      -- timestamps, plus an interspersed harness entry (opcode invocation)
      -- that must be filtered out — it has no corresponding conv line.
      BC.writeFile (sdir </> "entries.jsonl") $ BC.pack $ unlines
        [ "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:00.100Z\",\"kind\":\"request\",\"convLen\":1}"
        , "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:00.500Z\",\"kind\":\"harness\",\"convLen\":0,\"meta\":{\"op\":{\"name\":\"MEMORY_READ\"}}}"
        , "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:01.234Z\",\"kind\":\"response\",\"convLen\":2}"
        ]
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app
        (testRequest methodGet ["api", "sessions", sidTxt, "transcript"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode transcript body: " ++ show body)
      length arr `shouldBe` 2
      -- Each conv line gets its timestamp from the matching request/response
      -- entry (NOT the harness entry, NOT the session's smCreatedAt fallback).
      -- Without this fix, both entries shared smCreatedAt and rendered
      -- identical timestamps.
      let tsOf e = case e of
            A.Object m -> lookupK "timestamp" m
            _          -> Nothing
          firstEntry = case arr of
            (x:_) -> x
            []    -> error "expected at least one entry"
      tsOf firstEntry `shouldBe` Just (A.String "2026-07-01T12:00:00.100Z")
      tsOf (arr !! 1) `shouldBe` Just (A.String "2026-07-01T12:00:01.234Z")

  it "GET /api/sessions/<sid>/transcript includes the system prompt in request payloads (indexed transcript format)" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let convLine :: Message -> BL.ByteString
          convLine m = A.encode m <> "\n"
          conv = [ Message User [CbText "hello"] ]
      BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (mconcat (map convLine conv)))
      -- entries.jsonl: one request entry carrying an envelope delta with
      -- system = "You are a helpful assistant." The reconstruct path folds
      -- this delta and the frontend's transcriptToMessages extracts the
      -- `system` field into a collapsed "System" row at the top of the
      -- session. Without the system field in the payload, the row is absent.
      BC.writeFile (sdir </> "entries.jsonl") $ BC.pack $ unlines
        [ "{\"id\":\"e1\",\"ts\":\"2026-07-01T12:00:00.000Z\",\"kind\":\"request\",\"convLen\":1,\"envelope\":{\"model\":\"claude-sonnet-4-20250514\",\"system\":\"You are a helpful assistant.\",\"tools\":[],\"toolChoice\":\"ToolAuto\",\"maxTokens\":65536}}"
        ]
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app
        (testRequest methodGet ["api", "sessions", sidTxt, "transcript"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode transcript body: " ++ show body)
      length arr `shouldBe` 1
      -- The request entry's payload must carry a `system` field with the
      -- system prompt text. The frontend reads `parsed.system` to synthesize
      -- the collapsed "System" row.
      let reqEntry = case arr of
            (x:_) -> x
            []    -> error "expected at least one entry"
          ro = case reqEntry of { A.Object m -> m; _ -> error "req not obj" }
          rparsed = case lookupK "payload" ro of
            Just v -> v
            Nothing -> error "no req payload"
          systemField = case rparsed of
            A.Object m -> lookupK "system" m
            _          -> Nothing
      systemField `shouldBe` Just (A.String "You are a helpful assistant.")

  it "GET /api/sessions/<sid>/transcript lowercases message roles for the frontend (indexed transcript format)" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let convLine :: Message -> BL.ByteString
          convLine m = A.encode m <> "\n"
          conv = [ Message User [CbText "hello world"] ]
      BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (mconcat (map convLine conv)))
      BC.writeFile (sdir </> "entries.jsonl") $ BC.pack $ unlines
        [ "{\"id\":\"e1\",\"ts\":\"2026-07-01T12:00:00.000Z\",\"kind\":\"request\",\"convLen\":1,\"envelope\":{\"model\":\"claude-sonnet-4-20250514\",\"system\":\"You are helpful.\",\"tools\":[],\"toolChoice\":\"ToolAuto\",\"maxTokens\":65536}}"
        ]
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app
        (testRequest methodGet ["api", "sessions", sidTxt, "transcript"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode transcript body: " ++ show body)
      length arr `shouldBe` 1
      let reqEntry = case arr of
            (x:_) -> x
            []    -> error "expected at least one entry"
          ro = case reqEntry of { A.Object m -> m; _ -> error "req not obj" }
          rparsed = case lookupK "payload" ro of
            Just v -> v
            Nothing -> error "no req payload"
          msgs = case rparsed of
            A.Object m -> case lookupK "messages" m of
              Just (A.Array a) -> a
              _                -> error "no messages array"
            _ -> error "payload not object"
          firstMsg = case msgs V.! 0 of
            A.Object m -> m
            _          -> error "msg not object"
      -- GHC-Generics encodes Role as "User"/"Assistant" (capitalized); the
      -- frontend checks `msg.role === "user"` (lowercase). The rewrite must
      -- lowercase the role or the user's first message won't render.
      lookupK "role" firstMsg `shouldBe` Just (A.String "user")
      lookupK "content" firstMsg `shouldSatisfy` isJustArray

  it "GET /api/sessions/<sid>/transcript falls back to smCreatedAt when entries.jsonl is absent" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let convLine :: Message -> BL.ByteString
          convLine m = A.encode m <> "\n"
          conv = [ Message User [CbText "hi"]
                  , Message Assistant [CbText "hey"]
                  ]
      BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (mconcat (map convLine conv)))
      -- No entries.jsonl → both entries fall back to smCreatedAt (the
      -- fakeMeta's createdAt is 2026-01-01T00:00:00Z). They'll share the
      -- fallback timestamp, matching the pre-fix behavior for sessions
      -- without entries.jsonl.
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app
        (testRequest methodGet ["api", "sessions", sidTxt, "transcript"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode transcript body: " ++ show body)
      length arr `shouldBe` 2
      let tsOf e = case e of
            A.Object m -> lookupK "timestamp" m
            _          -> Nothing
          firstEntry = case arr of
            (x:_) -> x
            []    -> error "expected at least one entry"
      -- showIso (UTCTime (fromGregorian 2026 1 1) 0) = "2026-01-01T00:00:00.000Z"
      tsOf firstEntry `shouldBe` Just (A.String "2026-01-01T00:00:00.000Z")
      tsOf (arr !! 1) `shouldBe` Just (A.String "2026-01-01T00:00:00.000Z")

  -- ------------------------------------------------------------------
  -- GET /api/sessions/<sid>/transcript?limit=N — query-param limit tests
  -- ------------------------------------------------------------------

  it "GET /api/sessions/<sid>/transcript?limit=2 returns only the 2 most recent entries" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120001-100"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
          convPath = sdir </> "conversation.jsonl"
      createDirectoryIfMissing True sdir
      let mkEntry n = A.object
            [ "kind" A..= ("user" :: T.Text)
            , "text" A..= T.pack ("msg-" <> show (n :: Int))
            ]
          bs = mconcat [A.encode (mkEntry n) <> "\n" | n <- [1..5]]
      BL.writeFile convPath bs
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app
        (testRequestWithQuery ["api", "sessions", sidTxt, "transcript"]
          [("limit", Just "2")])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode transcript body: " ++ show body)
      length arr `shouldBe` 2

  it "GET /api/sessions/<sid>/transcript?limit=0 returns empty array" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120002-200"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
          convPath = sdir </> "conversation.jsonl"
      createDirectoryIfMissing True sdir
      let mkEntry = A.object
            [ "kind" A..= ("user" :: T.Text)
            , "text" A..= ("only" :: T.Text)
            ]
      BL.writeFile convPath (A.encode mkEntry <> "\n")
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app
        (testRequestWithQuery ["api", "sessions", sidTxt, "transcript"]
          [("limit", Just "0")])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode transcript body: " ++ show body)
      arr `shouldBe` []

  it "GET /api/sessions/<sid>/transcript?limit=999 returns all entries when limit > count" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120003-300"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
          convPath = sdir </> "conversation.jsonl"
      createDirectoryIfMissing True sdir
      let mkEntry n = A.object
            [ "kind" A..= ("user" :: T.Text)
            , "text" A..= T.pack ("msg-" <> show (n :: Int))
            ]
          bs = mconcat [A.encode (mkEntry n) <> "\n" | n <- [1..3]]
      BL.writeFile convPath bs
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app
        (testRequestWithQuery ["api", "sessions", sidTxt, "transcript"]
          [("limit", Just "999")])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode transcript body: " ++ show body)
      length arr `shouldBe` 3

  it "GET /api/sessions/<sid>/transcript without limit returns all entries" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120004-400"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
          convPath = sdir </> "conversation.jsonl"
      createDirectoryIfMissing True sdir
      let mkEntry n = A.object
            [ "kind" A..= ("user" :: T.Text)
            , "text" A..= T.pack ("msg-" <> show (n :: Int))
            ]
          bs = mconcat [A.encode (mkEntry n) <> "\n" | n <- [1..4]]
      BL.writeFile convPath bs
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app
        (testRequest methodGet ["api", "sessions", sidTxt, "transcript"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode transcript body: " ++ show body)
      length arr `shouldBe` 4
  it "POST /api/sessions/<sid>/send returns 200 with {kind:assistant}" $ do
    app <- mkApp
    req <- testPost ["api", "sessions", "sess1", "send"]
      (A.encode (A.object [ "message" .= ("hi" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 200

  it "PUT /api/sessions/<sid>/description returns 200 {ok:true}, persists the description, and surfaces it in /api/sessions" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-050"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "description"]
        (A.encode (A.object [ "description" .= ("my tab name" :: T.Text) ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "ok" o `shouldBe` Just (A.Bool True)
        other -> error ("unexpected description body: " ++ show other)
      -- The description was persisted to session.json.
      mMeta <- decodeFileStrict (sessionMetaPath paths sid) :: IO (Maybe SessionMeta)
      smDescription <$> mMeta `shouldBe` Just (Just "my tab name")
      -- The new label surfaces in the session listing (the sidebar reads
      -- this — the bug was that the sidebar + a refresh lost the name).
      (_, listingBody) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      let arr = case A.decode listingBody :: Maybe A.Value of
            Just (A.Array v) -> V.toList v
            _                -> error "expected an array"
          ours = filter (\case A.Object o -> lookupK "id" o == Just (A.String sidTxt); _ -> False) arr
      length ours `shouldBe` 1
      case ours of
        [A.Object o] -> lookupK "description" o `shouldBe` Just (A.String "my tab name")
        _            -> expectationFailure "expected exactly one matching session"

  it "PUT /api/sessions/<sid>/description with an empty/whitespace body clears the description" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-052"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = (SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False)
                  { smDescription = Just "old name" }
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "description"]
        (A.encode (A.object [ "description" .= ("   " :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      mMeta <- decodeFileStrict (sessionMetaPath paths sid) :: IO (Maybe SessionMeta)
      smDescription <$> mMeta `shouldBe` Just Nothing

  it "PUT /api/sessions/<sid>/description returns 404 when the session has no session.json" $ do
    app <- mkApp
    req <- testPut ["api", "sessions", "missing", "description"]
      (A.encode (A.object [ "description" .= ("new" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 404

  it "PUT /api/sessions/<sid>/description returns 400 on invalid JSON" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-053"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "description"] "{not json"
      status <- runAppStatus app req
      status `shouldBe` 400

  it "PUT /api/sessions/<sid>/archived returns 200 {ok:true} and moves the session to /archived" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-051"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      -- Archive
      req <- testPut ["api", "sessions", sidTxt, "archived"]
        (A.encode (A.object [ "archived" .= True ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "ok" o `shouldBe` Just (A.Bool True)
        other -> error ("unexpected archived body: " ++ show other)
      -- Marker file now exists on disk
      doesFileExist (sdir </> "archived") >>= (`shouldBe` True)
      -- /api/sessions no longer lists it
      (status2, body2) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      status2 `shouldBe` 200
      case A.decode body2 :: Maybe [A.Value] of
        Just xs -> xs `shouldBe` []
        Nothing -> error "could not decode sessions body"
      -- /api/sessions/archived now lists it
      (status3, body3) <- runAppBody app (testRequest methodGet ["api", "sessions", "archived"])
      status3 `shouldBe` 200
      case A.decode body3 :: Maybe [A.Value] of
        Just [A.Object o] -> lookupK "id" o `shouldBe` Just (A.String sidTxt)
        Just xs          -> error ("expected exactly 1 archived session, got " ++ show (length xs))
        Nothing          -> error "could not decode archived body"

  it "PUT /api/sessions/<sid>/archived true closes that session's own tab" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-053"
          otherTxt = "20260701-120000-054"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          other = case mkSessionId otherTxt of Right s -> s; Left _ -> error "sid"
          mk s' = SessionMeta s' "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths (mk other)
      saveSessionMeta paths (mk sid)
      deps <- mkDepsFor paths
      _ <- insertTabH (adTabsHandle deps) (BoundSession other) KindAi Nothing
      _ <- insertTabH (adTabsHandle deps) (BoundSession sid) KindAi Nothing
      req <- testPut ["api", "sessions", sidTxt, "archived"]
        (A.encode (A.object [ "archived" .= True ]))
      status <- runAppStatus (apiApp deps) req
      status `shouldBe` 200
      tl <- snapshotTabs (adTabsHandle deps)
      map tRef (tlTabs tl) `shouldBe` [BoundSession other]

  it "GET /api/lists returns 200 with the partitioned shape (empty)" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "lists"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> do
          lookupK "tabs" o `shouldBe` Just (A.Array mempty)
          lookupK "recentSessions" o `shouldBe` Just (A.Array mempty)
          lookupK "archivedSessions" o `shouldBe` Just (A.Array mempty)
          lookupK "tabSessions" o `shouldBe` Just (A.Array mempty)
          -- thinkingSessionIds is [] when the broker has no thinking
          -- turns in flight (and when adBroker is Nothing in tests).
          lookupK "thinkingSessionIds" o `shouldBe` Just (A.Array mempty)
        other -> error ("unexpected lists body: " ++ show other)

  it "GET /api/lists surfaces thinkingSessionIds from the broker's in-memory thinking set" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      deps <- mkDepsFor paths
      -- Build a real broker and mark two sessions as thinking so the
      -- snapshot hydrates the sidebar on a mid-turn refresh.
      broker <- newStreamBroker 64
      let sidA = case mkSessionId "20260701-120000-aaa" of Right s -> s; Left _ -> error "sidA"
          sidB = case mkSessionId "20260701-120000-bbb" of Right s -> s; Left _ -> error "sidB"
      setThinking broker sidA True
      setThinking broker sidB True
      let app = apiApp deps { adBroker = Just broker }
      (status, body) <- runAppBody app (testRequest methodGet ["api", "lists"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) ->
          case lookupK "thinkingSessionIds" o of
            Just (A.Array xs) ->
              -- The set is serialized as a sorted JSON array of session-id
              -- texts (Set.toList is ordered by SessionId, which matches
              -- the text order for these same-prefix ids).
              length xs `shouldBe` 2
            other -> error ("unexpected thinkingSessionIds: " ++ show other)
        other -> error ("unexpected lists body: " ++ show other)

  it "GET /api/lists lists a session as working while its turn waits for a person" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      deps <- mkDepsFor paths
      broker <- newStreamBroker 64
      let sidA = case mkSessionId "20260701-120000-aaa" of Right s -> s; Left _ -> error "sidA"
      _ <- addLiveTurn broker sidA "turn-1"
      setThinking broker sidA False
      setNeedsYou broker sidA 1 0
      let app = apiApp deps { adBroker = Just broker }
      (status, body) <- runAppBody app (testRequest methodGet ["api", "lists"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> do
          lookupK "workingSessionIds" o `shouldBe` Just (A.toJSON ["20260701-120000-aaa" :: T.Text])
          -- The thinking set keeps its meaning for the chat channels.
          lookupK "thinkingSessionIds" o `shouldBe` Just (A.Array mempty)
        other -> error ("unexpected lists body: " ++ show other)

  it "GET /api/lists lists the sessions waiting for a person" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      deps <- mkDepsFor paths
      broker <- newStreamBroker 64
      let sidA = case mkSessionId "20260701-120000-aaa" of Right s -> s; Left _ -> error "sidA"
          sidB = case mkSessionId "20260701-120000-bbb" of Right s -> s; Left _ -> error "sidB"
      setNeedsYou broker sidA 1 0
      setNeedsYou broker sidB 0 0
      let app = apiApp deps { adBroker = Just broker }
      (status, body) <- runAppBody app (testRequest methodGet ["api", "lists"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) ->
          lookupK "needsYouSessionIds" o `shouldBe` Just (A.toJSON ["20260701-120000-aaa" :: T.Text])
        other -> error ("unexpected lists body: " ++ show other)

  it "GET /api/version reports this build's version, commit and system" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      deps <- mkDepsFor fakePaths { spState = stateDir }
      (status, body) <- runAppBody (apiApp deps) (testRequest methodGet ["api", "version"])
      status `shouldBe` 200
      A.decode body `shouldBe` Just (A.object
        [ "version" A..= sealVersion, "commit" A..= sealCommit, "system" A..= sealSystem ])

  it "GET /api/lists lists the sessions with an unresolved problem" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      deps <- mkDepsFor paths
      broker <- newStreamBroker 64
      let sidA = case mkSessionId "20260701-120000-aaa" of Right s -> s; Left _ -> error "sidA"
      setFailedSessions broker (Set.singleton sidA)
      let app = apiApp deps { adBroker = Just broker }
      (status, body) <- runAppBody app (testRequest methodGet ["api", "lists"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) ->
          lookupK "failedSessionIds" o `shouldBe` Just (A.toJSON ["20260701-120000-aaa" :: T.Text])
        other -> error ("unexpected lists body: " ++ show other)

  it "GET /api/lists partitions: a session with a tab appears in tabSessions, not recentSessions" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-061"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      -- Insert a tab binding this sid
      _ <- insertTabH (adTabsHandle deps) (BoundSession sid) KindAi Nothing
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "lists"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> do
          -- tabSessions contains the sid
          case lookupK "tabSessions" o of
            Just (A.Array xs) -> length xs `shouldBe` 1
            other -> error ("unexpected tabSessions: " ++ show other)
          -- recentSessions is empty (the only session is tab-bound)
          lookupK "recentSessions" o `shouldBe` Just (A.Array mempty)
          -- tabs has the one tab
          case lookupK "tabs" o of
            Just (A.Array xs) -> length xs `shouldBe` 1
            other -> error ("unexpected tabs: " ++ show other)
        other -> error ("unexpected lists body: " ++ show other)

  it "GET /api/lists partitions: an archived session appears in archivedSessions" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-062"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      writeFile (sdir </> "archived") ""
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "lists"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> do
          case lookupK "archivedSessions" o of
            Just (A.Array xs) -> length xs `shouldBe` 1
            other -> error ("unexpected archivedSessions: " ++ show other)
          lookupK "recentSessions" o `shouldBe` Just (A.Array mempty)
          lookupK "tabSessions" o `shouldBe` Just (A.Array mempty)
        other -> error ("unexpected lists body: " ++ show other)

  it "GET /api/lists partitions: an archived+tab-bound session appears in archivedSessions (the flag wins)" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-063"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      writeFile (sdir </> "archived") ""
      deps <- mkDepsFor paths
      _ <- insertTabH (adTabsHandle deps) (BoundSession sid) KindAi Nothing
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "lists"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> do
          case lookupK "archivedSessions" o of
            Just (A.Array xs) -> length xs `shouldBe` 1
            other -> error ("unexpected archivedSessions: " ++ show other)
          -- NOT in tabSessions (an archived session stays archived)
          lookupK "tabSessions" o `shouldBe` Just (A.Array mempty)
        other -> error ("unexpected lists body: " ++ show other)

  it "PUT /api/sessions/<sid>/archived with archived:false unarchives (removes marker, returns to /sessions)" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-052"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      writeFile (sdir </> "archived") ""
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "archived"]
        (A.encode (A.object [ "archived" .= False ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      doesFileExist (sdir </> "archived") >>= (`shouldBe` False)
      -- /api/sessions lists it again
      (_, body2) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      case A.decode body2 :: Maybe [A.Value] of
        Just xs -> length xs `shouldBe` 1
        Nothing -> error "could not decode sessions body"

  it "PUT /api/sessions/<sid>/archived returns 404 when the session doesn't exist" $ do
    app <- mkApp
    req <- testPut ["api", "sessions", "nonexistent", "archived"]
      (A.encode (A.object [ "archived" .= True ]))
    status <- runAppStatus app req
    status `shouldBe` 404

  it "PUT /api/sessions/<sid>/archived returns 400 on a missing archived field" $ do
    app <- mkApp
    req <- testPut ["api", "sessions", "sess1", "archived"]
      (A.encode (A.object [ "other" .= (1 :: Int) ]))
    status <- runAppStatus app req
    status `shouldBe` 400

  it "PUT /api/sessions/<sid>/prompt returns 200 when the session exists" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-051"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "prompt"]
        (A.encode (A.object [ "prompt" .= ("be concise" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200

  it "PUT /api/sessions/<sid>/prompt with empty body clears the override" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-052"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "prompt"]
        (A.encode (A.object [ "prompt" .= ("" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200

  it "GET /api/sessions reports the agent file a session uses, and nothing once it is removed" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      createDirectoryIfMissing True (stateDir </> "sessions")
      let paths = fakePaths { spState = stateDir }
      deps <- mkDepsFor paths
      let app = apiApp deps
      sid <- postSessionNewIn app (A.object [])
      let sidTxt = sessionIdText sid
          agentFileOf = do
            (_, body) <- runAppBody app (testRequest methodGet ["api", "sessions"])
            case A.decode body :: Maybe [A.Value] of
              Just rows -> pure [ lookupK "agentFile" o | A.Object o <- rows, lookupK "id" o == Just (A.String sidTxt) ]
              Nothing   -> fail ("expected a session list, got: " <> show body)
      agentFileOf `shouldReturn` [Just A.Null]
      put1 <- testPut ["api", "sessions", sidTxt, "prompt"]
        (A.encode (A.object [ "prompt" .= ("You review." :: T.Text), "name" .= ("review.md" :: T.Text) ]))
      runAppStatus app put1 `shouldReturn` 200
      agentFileOf `shouldReturn` [Just (A.String "review.md")]
      put2 <- testPut ["api", "sessions", sidTxt, "prompt"] (A.encode (A.object [ "prompt" .= ("" :: T.Text) ]))
      runAppStatus app put2 `shouldReturn` 200
      agentFileOf `shouldReturn` [Just A.Null]

  it "PUT /api/sessions/<sid>/prompt returns 404 when the session is missing" $ do
    app <- mkApp
    req <- testPut ["api", "sessions", "20260701-999999-998", "prompt"]
      (A.encode (A.object [ "prompt" .= ("x" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 404

  it "PUT /api/sessions/<sid>/agent returns 200 when the session exists" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "agent"]
        (A.encode (A.object [ "agent" .= ("dev" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200

  it "PUT /api/sessions/<sid>/agent with empty body clears the binding" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-043"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "agent"]
        (A.encode (A.object [ "agent" .= ("" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200

  it "PUT /api/sessions/<sid>/agent returns 404 when the session is missing" $ do
    app <- mkApp
    req <- testPut ["api", "sessions", "20260701-999999-999", "agent"]
      (A.encode (A.object [ "agent" .= ("dev" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 404

  it "PUT /api/sessions/<sid>/agent returns 400 on an invalid agent id" $ do
    app <- mkApp
    req <- testPut ["api", "sessions", "sess1", "agent"]
      (A.encode (A.object [ "agent" .= ("bad/id with spaces" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 400

  it "PUT /api/sessions/<sid>/agent atomically clears an existing system_override" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-061"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let aid = case mkAgentDefId "dev" of Right x -> x; Left _ -> error "aid"
          meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing (Just aid) (Just "one-off") Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "agent"]
        (A.encode (A.object [ "agent" .= ("zoe" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      -- Reload session.json and verify smAgent=zoe, smSystemOverride=Nothing
      let mp = sessionMetaPath paths sid
      mSaved <- A.decode <$> BL.readFile mp :: IO (Maybe A.Value)
      case mSaved of
        Just (A.Object o) -> do
          lookupK "agent" o `shouldBe` Just (A.String "zoe")
          lookupK "system_override" o `shouldBe` Just A.Null
        _ -> expectationFailure "session.json missing or unparseable"

  it "PUT /api/sessions/<sid>/prompt atomically clears an existing agent binding" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-062"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let aid = case mkAgentDefId "dev" of Right x -> x; Left _ -> error "aid"
          meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing (Just aid) Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "prompt"]
        (A.encode (A.object [ "prompt" .= ("be concise" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      let mp = sessionMetaPath paths sid
      mSaved <- A.decode <$> BL.readFile mp :: IO (Maybe A.Value)
      case mSaved of
        Just (A.Object o) -> do
          lookupK "agent" o `shouldBe` Just A.Null
          lookupK "system_override" o `shouldBe` Just (A.String "be concise")
        _ -> expectationFailure "session.json missing or unparseable"

  it "PUT /api/sessions/<sid>/agent with empty body does NOT clobber an active system_override" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-063"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing (Just "one-off") Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "agent"]
        (A.encode (A.object [ "agent" .= ("" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      let mp = sessionMetaPath paths sid
      mSaved <- A.decode <$> BL.readFile mp :: IO (Maybe A.Value)
      case mSaved of
        Just (A.Object o) -> do
          lookupK "agent" o `shouldBe` Just A.Null
          lookupK "system_override" o `shouldBe` Just (A.String "one-off")
        _ -> expectationFailure "session.json missing or unparseable"

  -- The "Add Seal Harness front matter" toggle. The endpoint persists the
  -- choice to session.json so subsequent turns resolve the system prompt
  -- accordingly (the agent's prompt alone when the front matter is off).
  it "PUT /api/sessions/<sid>/seal-front-matter sets seal_front_matter to false" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-080"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "seal-front-matter"]
        (A.encode (A.object [ "enabled" .= False ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      let mp = sessionMetaPath paths sid
      mSaved <- A.decode <$> BL.readFile mp :: IO (Maybe A.Value)
      case mSaved of
        Just (A.Object o) -> do
          lookupK "seal_front_matter" o `shouldBe` Just (A.Bool False)
        _ -> expectationFailure "session.json missing or unparseable"

  it "PUT /api/sessions/<sid>/seal-front-matter sets seal_front_matter back to true" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-081"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      -- Turn it off first.
      req0 <- testPut ["api", "sessions", sidTxt, "seal-front-matter"]
        (A.encode (A.object [ "enabled" .= False ]))
      s0 <- runAppStatus app req0
      s0 `shouldBe` 200
      -- Then back on.
      req <- testPut ["api", "sessions", sidTxt, "seal-front-matter"]
        (A.encode (A.object [ "enabled" .= True ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      let mp = sessionMetaPath paths sid
      mSaved <- A.decode <$> BL.readFile mp :: IO (Maybe A.Value)
      case mSaved of
        Just (A.Object o) -> do
          lookupK "seal_front_matter" o `shouldBe` Just (A.Bool True)
        _ -> expectationFailure "session.json missing or unparseable"

  it "PUT /api/sessions/<sid>/seal-front-matter rejects a missing 'enabled' field" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-082"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "seal-front-matter"]
        (A.encode (A.object []))
      status <- runAppStatus app req
      status `shouldBe` 400

  it "PUT /api/sessions/<sid>/agent sets agent_name to the agent's id" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-071"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "agent"]
        (A.encode (A.object [ "agent" .= ("zoe" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      let mp = sessionMetaPath paths sid
      mSaved <- A.decode <$> BL.readFile mp :: IO (Maybe A.Value)
      case mSaved of
        Just (A.Object o) -> lookupK "agent_name" o `shouldBe` Just (A.String "zoe")
        _ -> expectationFailure "session.json missing or unparseable"

  it "PUT /api/sessions/<sid>/prompt sets agent_name from the file's frontmatter id" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-072"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
          fileContent = "---\nid: my-uploaded-agent\n---\nYou are a helpful agent."
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "prompt"]
        (A.encode (A.object [ "prompt" .= (fileContent :: T.Text), "name" .= ("my-agent.md" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      let mp = sessionMetaPath paths sid
      mSaved <- A.decode <$> BL.readFile mp :: IO (Maybe A.Value)
      case mSaved of
        Just (A.Object o) -> do
          lookupK "agent" o `shouldBe` Just A.Null
          lookupK "system_override" o `shouldBe` Just (A.String fileContent)
          lookupK "agent_name" o `shouldBe` Just (A.String "my-uploaded-agent")
        _ -> expectationFailure "session.json missing or unparseable"

  it "PUT /api/sessions/<sid>/prompt falls back to the name field when no frontmatter id" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-073"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
          fileContent = "You are a helpful agent with no frontmatter."
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "prompt"]
        (A.encode (A.object [ "prompt" .= (fileContent :: T.Text), "name" .= ("random-prompt.md" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      let mp = sessionMetaPath paths sid
      mSaved <- A.decode <$> BL.readFile mp :: IO (Maybe A.Value)
      case mSaved of
        Just (A.Object o) ->
          lookupK "agent_name" o `shouldBe` Just (A.String "random-prompt.md")
        _ -> expectationFailure "session.json missing or unparseable"

  it "GET /api/sessions emits agent from agent_name when set" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-074"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing (Just "my-uploaded-agent") Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      (_, body) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode sessions body: " ++ show body)
      length arr `shouldBe` 1
      case arr of
        (A.Object o : _) -> lookupK "agent" o `shouldBe` Just (A.String "my-uploaded-agent")
        _                -> expectationFailure "no session row"

  it "GET /api/sessions/:id/workdir returns 200 + the local workdir path" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let cacheDir = stateDir </> "cache"
          paths = fakePaths { spState = stateDir, spCache = cacheDir }
          sidTxt = "20260701-120000-099"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions", sidTxt, "workdir"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> case lookupK "path" o of
          Just (A.String p) ->
            p `shouldBe` T.pack (cacheDir </> "workdirs" </> T.unpack sidTxt)
          other -> expectationFailure ("expected path string, got: " <> show other)
        _ -> expectationFailure ("expected JSON object, got: " <> show body)

  -- WU-6b: the reported workdir must be the one on the machine the session is
  -- RECORDED on, not the one on the current default. A resumed session reports
  -- where its work actually is.
  it "GET /api/sessions/:id/workdir follows the session's recorded machine" $
    withSystemTempDirectory "seal-api-machine" $ \stateDir -> do
      let cacheDir = stateDir </> "cache"
          homeDir = stateDir </> "home"
          paths = fakePaths { spHome = homeDir, spState = stateDir, spCache = cacheDir }
          sidTxt = "20260701-120000-098"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      -- machines.toml: "default" is the default, but this session is recorded on
      -- "builder", whose workspace differs.
      createDirectoryIfMissing True homeDir
      TIO.writeFile (homeDir </> "machines.toml") $ T.unlines
        [ "default = \"default\""
        , "[machines.default]"
        , "host = \"a.example.com\""
        , "user = \"seal\""
        , "workspace = \"/srv/default-ws\""
        , "[machines.builder]"
        , "host = \"b.example.com\""
        , "user = \"seal\""
        , "workspace = \"/srv/builder-ws\""
        ]
      let builder = case mkMachineName "builder" of
            Right n -> n; Left e -> error ("machine fixture: " <> T.unpack e)
          meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing (Just builder) Nothing Nothing
                   (UTCTime (fromGregorian 2026 7 1) 0)
                   (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions", sidTxt, "workdir"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> case lookupK "path" o of
          Just (A.String p) ->
            -- The recorded machine's workspace, NOT the default's.
            p `shouldBe` T.pack ("/srv/builder-ws/workdirs/" <> T.unpack sidTxt)
          other -> expectationFailure ("expected path string, got: " <> show other)
        _ -> expectationFailure ("expected JSON object, got: " <> show body)

  it "GET /api/sessions/:id/workdir returns 404 for an unknown session" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "sessions", "unknown-sid-999", "workdir"])
    status `shouldBe` 404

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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
                , adSecurityConfig   = defaultSecurityConfig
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
                , adSecurityConfig   = defaultSecurityConfig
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
    , adMkSessionExec = Nothing
            }
          app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "repos"])
      status `shouldBe` 500
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "error" o `shouldSatisfy` isJust
        _ -> expectationFailure "expected a 500 error JSON object"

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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
            , adSecurityConfig   = defaultSecurityConfig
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
            , adSecurityConfig   = defaultSecurityConfig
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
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

  describe "readiness on the wire (tests 9-11, 30-33b)" $ do

    it "31: GET /api/providers emits readiness + readiness_models for Ollama only" $ do
      app <- mkAppWithReadiness (RdReady 3)
      (status, body) <- runAppBody app (testRequest methodGet ["api", "providers"])
      status `shouldBe` 200
      case A.decode body :: Maybe [A.Value] of
        Nothing -> expectationFailure "could not decode /api/providers"
        Just arr -> forM_ arr $ \case
          A.Object o -> case lookupK "name" o of
            Just (A.String "ollama") -> do
              lookupK "readiness" o `shouldBe` Just (A.String "ready")
              -- snake_case on this endpoint.
              lookupK "readiness_models" o `shouldBe` Just (A.Number 3)
            Just (A.String _) -> do
              -- ABSENT, not null, for every other provider.
              lookupK "readiness" o `shouldBe` Nothing
              lookupK "readiness_models" o `shouldBe` Nothing
            _ -> pure ()
          _ -> expectationFailure "expected object"

    it "31b: for a non-Ollama provider the keys are ABSENT, not null" $ do
      -- `(.=)` on a Maybe emits an explicit null, which is a THIRD state no
      -- frontend consumer handles (`readiness === undefined` is the
      -- absent-field fallback). This asserts key absence, not null-ness.
      app <- mkAppWithReadiness (RdReady 2)
      (_, body) <- runAppBody app (testRequest methodGet ["api", "providers"])
      case A.decode body :: Maybe [A.Value] of
        Nothing -> expectationFailure "could not decode /api/providers"
        Just arr -> forM_ arr $ \case
          A.Object o -> case lookupK "name" o of
            Just (A.String "ollama") -> pure ()
            Just (A.String _) -> do
              KeyMap.member (Key.fromText "readiness") o `shouldBe` False
              KeyMap.member (Key.fromText "readiness_models") o `shouldBe` False
            _ -> pure ()
          _ -> expectationFailure "expected object"

    it "9: a not-running Ollama carries readiness and NO count" $ do
      app <- mkAppWithReadiness RdNotRunning
      (_, body) <- runAppBody app (testRequest methodGet ["api", "providers"])
      case A.decode body :: Maybe [A.Value] of
        Nothing -> expectationFailure "could not decode /api/providers"
        Just arr -> forM_ arr $ \case
          A.Object o -> case lookupK "name" o of
            Just (A.String "ollama") -> do
              lookupK "readiness" o `shouldBe` Just (A.String "not-running")
              lookupK "readiness_models" o `shouldBe` Nothing
            _ -> pure ()
          _ -> pure ()

    it "10: GET /api/providers/all emits readiness + readinessModels (camelCase)" $ do
      app <- mkAppWithReadiness (RdReady 2)
      (status, body) <- runAppBody app (testRequest methodGet ["api", "providers", "all"])
      status `shouldBe` 200
      case A.decode body :: Maybe [A.Value] of
        Nothing -> expectationFailure "could not decode providers/all"
        Just arr -> forM_ arr $ \case
          A.Object o -> case lookupK "name" o of
            Just (A.String "ollama") -> do
              lookupK "readiness" o `shouldBe` Just (A.String "ready")
              -- camelCase on this endpoint (1:1 wire mapping).
              lookupK "readinessModels" o `shouldBe` Just (A.Number 2)
              lookupK "readiness_models" o `shouldBe` Nothing
            Just (A.String _) -> do
              lookupK "readiness" o `shouldBe` Nothing
              lookupK "readinessModels" o `shouldBe` Nothing
            _ -> pure ()
          _ -> expectationFailure "expected object"

    it "30: configured is unchanged for every readiness value (the no-gate-flap invariant)" $ do
      let configuredFor r = do
            app <- mkAppWithReadiness r
            (_, body) <- runAppBody app (testRequest methodGet ["api", "providers"])
            pure $ case A.decode body :: Maybe [A.Value] of
              Nothing -> Nothing
              Just arr -> listToMaybe
                [ c | A.Object o <- arr
                    , lookupK "name" o == Just (A.String "ollama")
                    , Just (A.Bool c) <- [lookupK "configured" o] ]
      results <- mapM configuredFor
        [RdPending, RdUnknown, RdNotInstalled, RdNotRunning, RdNoModels
        , RdNoFittingModel, RdReady 2, RdCloud]
      -- Every value agrees: readiness never touches `configured`, so a daemon
      -- going down cannot re-open the blocking gate or eject Ollama from the
      -- dropdowns.
      results `shouldBe` replicate 8 (Just True)

    it "WU-B DoD 10: RdNoFittingModel is advisory — configured and required_complete unchanged" $ do
      -- The advisory state must never gate the wizard or flip `configured`.
      app <- mkAppWithReadiness RdNoFittingModel
      (_, body) <- runAppBody app (testRequest methodGet ["api", "providers"])
      case A.decode body :: Maybe [A.Value] of
        Nothing -> expectationFailure "could not decode /api/providers"
        Just arr -> do
          let ollamaCfg = listToMaybe
                [ c | A.Object o <- arr
                    , lookupK "name" o == Just (A.String "ollama")
                    , Just (A.Bool c) <- [lookupK "configured" o] ]
          ollamaCfg `shouldBe` Just True
          let ollamaRd = listToMaybe
                [ r | A.Object o <- arr
                    , lookupK "name" o == Just (A.String "ollama")
                    , Just (A.String r) <- [lookupK "readiness" o] ]
          ollamaRd `shouldBe` Just "no-fitting-model"
      -- And the setup gate is unaffected.
      (setupStatus, setupBody) <- runAppBody app (testRequest methodGet ["api", "setup"])
      setupStatus `shouldBe` 200
      case A.decode setupBody :: Maybe A.Value of
        Just (A.Object o) -> do
          lookupK "required_complete" o `shouldSatisfy` isJust
          -- The Ollama CARD carries the readiness; a non-Ollama card OMITS
          -- both keys (absent, never null). Asserting on a card, not on the
          -- top-level object, which has no such key either way.
          let cards = case lookupK "providers" o of
                Just (A.Array xs) -> [c | A.Object c <- V.toList xs]
                _                 -> []
              ollamaCard = [c | c <- cards, lookupK "id" c == Just (A.String "ollama")]
              otherCard  = [c | c <- cards, lookupK "id" c /= Just (A.String "ollama")]
          ollamaCard `shouldSatisfy` (not . null)
          forM_ ollamaCard $ \c ->
            lookupK "readiness" c `shouldBe` Just (A.String "no-fitting-model")
          forM_ otherCard $ \c -> do
            lookupK "readiness" c `shouldBe` Nothing
            lookupK "readiness_models" c `shouldBe` Nothing
        _ -> expectationFailure "could not decode /api/setup"

    it "10b: a PUT mutation response carries the same readiness (test 33b)" $
      -- providerDetailJsonFor is shared by /all and both mutations, so this
      -- pins that a saved Ollama cannot flip back to Keyless.
      withSystemTempDirectory "seal-prov-readiness" $ \tmp -> do
        let cfgRoot = tmp </> "config"
        createDirectoryIfMissing True cfgRoot
        ensureConfigRepo cfgRoot
        vault <- makeFakeVaultRuntime []
        deps <- mkProviderTestDeps tmp cfgRoot vault
        let app = apiApp deps { adOllamaReadiness = pure RdNoModels }
        req <- testWithBody methodPut ["api", "providers", "ollama"]
          (A.encode (A.object ["default_model" .= ("llama3.2" :: T.Text)]))
        (status, body) <- runAppBody app req
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Nothing -> expectationFailure "could not decode PUT response"
          Just (A.Object o) -> do
            lookupK "readiness" o `shouldBe` Just (A.String "no-models")
            lookupK "readinessModels" o `shouldBe` Nothing
          _ -> expectationFailure "expected object"

    it "10c: DELETE is unchanged — 204 with an empty body" $
      withSystemTempDirectory "seal-prov-del" $ \tmp -> do
        let cfgRoot = tmp </> "config"
        createDirectoryIfMissing True cfgRoot
        ensureConfigRepo cfgRoot
        vault <- makeFakeVaultRuntime []
        deps <- mkProviderTestDeps tmp cfgRoot vault
        let app = apiApp deps { adOllamaReadiness = pure RdNotRunning }
        (status, body) <- runAppBody app (testRequest methodDelete ["api", "providers", "anthropic"])
        status `shouldBe` 204
        -- The bodiless 204 is asserted explicitly: DELETE returns noContent,
        -- and adding a readiness body here would be a wire change.
        BL.toStrict body `shouldBe` ""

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
        [("team-llm", ProviderConfig { pcDefaultModel = Just "m", pcBaseUrl = Just "http://localhost:8000/v1", pcModels = Nothing })] }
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
          section = ProviderConfig { pcDefaultModel = Just "qwen3", pcBaseUrl = Just "http://gpu-box:11434", pcModels = Just ["qwen3"] }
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
                                         , pcModels = Nothing })] }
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
                                           , pcModels = Nothing }) ]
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


  -- ── Channel CRUD (GET/POST/PUT/DELETE /api/channels) ─────────────────

  it "GET /api/channels returns 200 with empty array when no channels" $
    withSystemTempDirectory "seal-chan" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "channels"])
      status `shouldBe` 200
      case A.decode body :: Maybe [A.Value] of
        Just xs -> xs `shouldBe` []
        Nothing -> expectationFailure ("expected JSON array: " ++ show body)

  it "GET /api/channels returns camelCase JSON (textChunkLimit, allowFrom, authStatus)" $
    withSystemTempDirectory "seal-chan" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      let cfgPath = cfgRoot </> "config.toml"
      saveRuntimeConfig cfgPath (defaultRuntimeConfig
        { rcChannels = Map.fromList
            [ (ChannelId "work-signal", ChannelConfig
                { ccKind = Signal
                , ccLabel = Just "Work"
                , ccAccount = Just "+15555550123"
                , ccToken = Nothing
                , ccTextChunkLimit = Just 1998
                , ccAllowFrom = AllowOnly (Set.fromList ["+15555550123"])
                })
            ]
        })
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      (_, body) <- runAppBody app (testRequest methodGet ["api", "channels"])
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode channels body: " ++ show body)
      arr `shouldSatisfy` (not . null)
      forM_ arr $ \case
        A.Object o -> do
          lookupK "id" o `shouldBe` Just (A.String "work-signal")
          lookupK "kind" o `shouldBe` Just (A.String "signal")
          lookupK "label" o `shouldBe` Just (A.String "Work")
          lookupK "account" o `shouldBe` Just (A.String "+15555550123")
          lookupK "textChunkLimit" o `shouldBe` Just (A.Number 1998)
          lookupK "allowFrom" o `shouldSatisfy` isJust
          lookupK "authStatus" o `shouldBe` Just (A.String "configured")
        _ -> expectationFailure "expected object"

  it "POST /api/channels creates a Signal channel" $
    withSystemTempDirectory "seal-chan" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPost ["api", "channels"]
        (A.encode (A.object
          [ "id" .= ("work-signal" :: T.Text)
          , "kind" .= ("signal" :: T.Text)
          , "account" .= ("+15555550123" :: T.Text)
          ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 201
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> do
          lookupK "id" o `shouldBe` Just (A.String "work-signal")
          lookupK "kind" o `shouldBe` Just (A.String "signal")
          lookupK "authStatus" o `shouldBe` Just (A.String "configured")
        _ -> expectationFailure "expected JSON object"
      (gStatus, gBody) <- runAppBody app (testRequest methodGet ["api", "channels"])
      gStatus `shouldBe` 200
      case A.decode gBody :: Maybe [A.Value] of
        Just xs -> xs `shouldSatisfy` (not . null)
        Nothing -> expectationFailure "expected array"

  it "POST /api/channels creates a Telegram channel + stores token in vault" $
    withSystemTempDirectory "seal-chan" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPost ["api", "channels"]
        (A.encode (A.object
          [ "id" .= ("dev-bot" :: T.Text)
          , "kind" .= ("telegram" :: T.Text)
          , "token" .= ("123:abc" :: T.Text)
          ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 201
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> do
          lookupK "id" o `shouldBe` Just (A.String "dev-bot")
          lookupK "kind" o `shouldBe` Just (A.String "telegram")
          lookupK "token" o `shouldBe` Nothing
          lookupK "authStatus" o `shouldBe` Just (A.String "configured")
        _ -> expectationFailure "expected JSON object"
      mh <- readIORef (vrHandleRef vault)
      case mh of
        Just vh -> vhGet vh (telegramVaultKeyFor (ChannelId "dev-bot")) `shouldReturn` Right "123:abc"
        Nothing -> expectationFailure "vault handle missing"

  it "POST /api/channels rejects duplicate id (409)" $
    withSystemTempDirectory "seal-chan" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      let cfgPath = cfgRoot </> "config.toml"
      saveRuntimeConfig cfgPath (defaultRuntimeConfig
        { rcChannels = Map.fromList
            [(ChannelId "dup", ChannelConfig Signal Nothing Nothing Nothing Nothing AllowAll)] })
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPost ["api", "channels"]
        (A.encode (A.object
          [ "id" .= ("dup" :: T.Text)
          , "kind" .= ("signal" :: T.Text)
          , "account" .= ("+1" :: T.Text)
          ]))
      status <- runAppStatus app req
      status `shouldBe` 409

  it "POST /api/channels rejects invalid id (400)" $ do
    vault <- makeFakeVaultRuntime []
    deps <- mkProviderTestDeps "/tmp/seal-chan-err" "/tmp/seal-chan-err" vault
    let app = apiApp deps
    req <- testPost ["api", "channels"]
      (A.encode (A.object
        [ "id" .= ("bad id" :: T.Text)
        , "kind" .= ("signal" :: T.Text)
        ]))
    status <- runAppStatus app req
    status `shouldBe` 400

  it "POST /api/channels rejects invalid kind (400)" $ do
    vault <- makeFakeVaultRuntime []
    deps <- mkProviderTestDeps "/tmp/seal-chan-err2" "/tmp/seal-chan-err2" vault
    let app = apiApp deps
    req <- testPost ["api", "channels"]
      (A.encode (A.object
        [ "id" .= ("ok-id" :: T.Text)
        , "kind" .= ("slack" :: T.Text)
        ]))
    status <- runAppStatus app req
    status `shouldBe` 400

  it "PUT /api/channels/:id updates label + chunk limit" $
    withSystemTempDirectory "seal-chan" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      let cfgPath = cfgRoot </> "config.toml"
      saveRuntimeConfig cfgPath (defaultRuntimeConfig
        { rcChannels = Map.fromList
            [(ChannelId "sig1", ChannelConfig Signal Nothing (Just "+1") Nothing Nothing AllowAll)] })
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPut ["api", "channels", "sig1"]
        (A.encode (A.object
          [ "label" .= ("Sig One" :: T.Text)
          , "text_chunk_limit" .= (1998 :: Int)
          ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> do
          lookupK "label" o `shouldBe` Just (A.String "Sig One")
          lookupK "textChunkLimit" o `shouldBe` Just (A.Number 1998)
        _ -> expectationFailure "expected JSON object"

  it "PUT /api/channels/:id rotates telegram token in vault" $
    withSystemTempDirectory "seal-chan" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      let cfgPath = cfgRoot </> "config.toml"
      saveRuntimeConfig cfgPath (defaultRuntimeConfig
        { rcChannels = Map.fromList
            [(ChannelId "tg1", ChannelConfig Telegram Nothing Nothing Nothing Nothing AllowAll)] })
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      req <- testPut ["api", "channels", "tg1"]
        (A.encode (A.object [ "token" .= ("new-token" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      mh <- readIORef (vrHandleRef vault)
      case mh of
        Just vh -> vhGet vh (telegramVaultKeyFor (ChannelId "tg1")) `shouldReturn` Right "new-token"
        Nothing -> expectationFailure "vault handle missing"

  it "PUT /api/channels/:id returns 404 for unknown id" $ do
    vault <- makeFakeVaultRuntime []
    deps <- mkProviderTestDeps "/tmp/seal-chan-404" "/tmp/seal-chan-404" vault
    let app = apiApp deps
    req <- testPut ["api", "channels", "nope"]
      (A.encode (A.object [ "label" .= ("x" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 404

  it "DELETE /api/channels/:id removes channel" $
    withSystemTempDirectory "seal-chan" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      let cfgPath = cfgRoot </> "config.toml"
      saveRuntimeConfig cfgPath (defaultRuntimeConfig
        { rcChannels = Map.fromList
            [(ChannelId "sig1", ChannelConfig Signal Nothing (Just "+1") Nothing Nothing AllowAll)] })
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      dStatus <- runAppStatus app (testRequest methodDelete ["api", "channels", "sig1"])
      dStatus `shouldBe` 204
      (gStatus, gBody) <- runAppBody app (testRequest methodGet ["api", "channels"])
      gStatus `shouldBe` 200
      case A.decode gBody :: Maybe [A.Value] of
        Just xs -> xs `shouldBe` []
        Nothing -> expectationFailure "expected array"

  it "DELETE /api/channels/:id deletes vault key for telegram" $
    withSystemTempDirectory "seal-chan" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      let cfgPath = cfgRoot </> "config.toml"
          key = telegramVaultKeyFor (ChannelId "tg1")
      saveRuntimeConfig cfgPath (defaultRuntimeConfig
        { rcChannels = Map.fromList
            [(ChannelId "tg1", ChannelConfig Telegram Nothing Nothing Nothing Nothing AllowAll)] })
      vault <- makeFakeVaultRuntime [(key, "tok")]
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      dStatus <- runAppStatus app (testRequest methodDelete ["api", "channels", "tg1"])
      dStatus `shouldBe` 204
      mh <- readIORef (vrHandleRef vault)
      case mh of
        Just vh -> do
          r <- vhGet vh key
          case r of
            Left _  -> pure ()
            Right _ -> expectationFailure "expected vault key to be deleted"
        Nothing -> expectationFailure "vault handle missing"

  it "DELETE /api/channels/:id nullifies legacy field for 'telegram' id" $
    withSystemTempDirectory "seal-chan" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      let cfgPath = cfgRoot </> "config.toml"
      saveRuntimeConfig cfgPath (defaultRuntimeConfig { rcTelegram = Just defaultTelegramConfig })
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      dStatus <- runAppStatus app (testRequest methodDelete ["api", "channels", "telegram"])
      dStatus `shouldBe` 204
      eCfg <- loadRuntimeConfig cfgPath
      case eCfg of
        Right cfg -> rcTelegram cfg `shouldBe` Nothing
        Left e    -> expectationFailure ("config load failed: " <> T.unpack e)

  it "DELETE /api/channels/:id is idempotent (204 for missing id)" $ do
    vault <- makeFakeVaultRuntime []
    deps <- mkProviderTestDeps "/tmp/seal-chan-idem" "/tmp/seal-chan-idem" vault
    let app = apiApp deps
    status <- runAppStatus app (testRequest methodDelete ["api", "channels", "ghost"])
    status `shouldBe` 204

  it "GET /api/channels authStatus: 'missing-credential' for signal without account" $
    withSystemTempDirectory "seal-chan" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      let cfgPath = cfgRoot </> "config.toml"
      saveRuntimeConfig cfgPath (defaultRuntimeConfig
        { rcChannels = Map.fromList
            [(ChannelId "sig-bare", ChannelConfig Signal Nothing Nothing Nothing Nothing AllowAll)] })
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      (_, body) <- runAppBody app (testRequest methodGet ["api", "channels"])
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode channels body: " ++ show body)
      forM_ arr $ \case
        A.Object o -> lookupK "authStatus" o `shouldBe` Just (A.String "missing-credential")
        _ -> pure ()

  it "GET /api/channels authStatus: 'vault-locked' for telegram when vault locked" $
    withSystemTempDirectory "seal-chan" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      let cfgPath = cfgRoot </> "config.toml"
      saveRuntimeConfig cfgPath (defaultRuntimeConfig
        { rcChannels = Map.fromList
            [(ChannelId "tg-locked", ChannelConfig Telegram Nothing Nothing Nothing Nothing AllowAll)] })
      vault <- makeLockedVaultRuntime
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      (_, body) <- runAppBody app (testRequest methodGet ["api", "channels"])
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode channels body: " ++ show body)
      forM_ arr $ \case
        A.Object o -> lookupK "authStatus" o `shouldBe` Just (A.String "vault-locked")
        _ -> pure ()



  -- ── Channel CRUD integration (W6) ────────────────────────────────

  it "channel CRUD integration: full lifecycle create → list → update → delete" $
    withSystemTempDirectory "seal-chan-int" $ \tmp -> do
      let cfgRoot = tmp </> "config"
          hasId v = case v of
            A.Object o -> lookupK "id" o == Just (A.String "lifecycle-sig")
            _ -> False
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      -- create
      req <- testPost ["api", "channels"]
        (A.encode (A.object
          [ "id" .= ("lifecycle-sig" :: T.Text)
          , "kind" .= ("signal" :: T.Text)
          , "account" .= ("+15555550123" :: T.Text)
          ]))
      (cStatus, _) <- runAppBody app req
      cStatus `shouldBe` 201
      -- list → present
      (_, gBody) <- runAppBody app (testRequest methodGet ["api", "channels"])
      case A.decode gBody :: Maybe [A.Value] of
        Just xs -> xs `shouldSatisfy` any hasId
        Nothing -> expectationFailure "expected array after create"
      -- update
      uReq <- testPut ["api", "channels", "lifecycle-sig"]
        (A.encode (A.object [ "label" .= ("Updated" :: T.Text) ]))
      (uStatus, _) <- runAppBody app uReq
      uStatus `shouldBe` 200
      -- delete
      (dStatus, _) <- runAppBody app (testRequest methodDelete ["api", "channels", "lifecycle-sig"])
      dStatus `shouldBe` 204
      -- list → absent
      (_, gBody2) <- runAppBody app (testRequest methodGet ["api", "channels"])
      case A.decode gBody2 :: Maybe [A.Value] of
        Just xs -> xs `shouldSatisfy` not . any hasId
        Nothing -> expectationFailure "expected array after delete"

  it "channel CRUD integration: multiple channels of same type coexist" $
    withSystemTempDirectory "seal-chan-multi" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      -- create sig1
      r1 <- testPost ["api", "channels"] (A.encode (A.object
        [ "id" .= ("sig1" :: T.Text), "kind" .= ("signal" :: T.Text)
        , "account" .= ("+1111" :: T.Text) ]))
      (s1, _) <- runAppBody app r1
      s1 `shouldBe` 201
      -- create sig2 (same kind, different id)
      r2 <- testPost ["api", "channels"] (A.encode (A.object
        [ "id" .= ("sig2" :: T.Text), "kind" .= ("signal" :: T.Text)
        , "account" .= ("+2222" :: T.Text) ]))
      (s2, _) <- runAppBody app r2
      s2 `shouldBe` 201
      -- GET → both present
      (_, body) <- runAppBody app (testRequest methodGet ["api", "channels"])
      case A.decode body :: Maybe [A.Value] of
        Just xs -> length xs `shouldBe` 2
        Nothing -> expectationFailure "expected array with 2 channels"

  it "channel CRUD integration: legacy [telegram] with vault token migrates" $
    withSystemTempDirectory "seal-chan-leg" $ \tmp -> do
      let cfgRoot = tmp </> "config"
          hasTelegramId v = case v of
            A.Object o -> lookupK "id" o == Just (A.String "telegram")
            _ -> False
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      let cfgPath = cfgRoot </> "config.toml"
      -- seed legacy config: [telegram] with no tcToken, token in vault
      saveRuntimeConfig cfgPath (defaultRuntimeConfig
        { rcTelegram = Just defaultTelegramConfig })
      vault <- makeFakeVaultRuntime
        [("TELEGRAM_BOT_TOKEN", "999:legacy-token")]
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      (_, body) <- runAppBody app (testRequest methodGet ["api", "channels"])
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode: " ++ show body)
      -- the migrated "telegram" channel appears
      let found = any hasTelegramId arr
      found `shouldBe` True
      -- authStatus is "configured" (vault has the token)
      forM_ arr $ \case
        A.Object o | lookupK "id" o == Just (A.String "telegram") ->
          lookupK "authStatus" o `shouldBe` Just (A.String "configured")
        _ -> pure ()

  it "channel CRUD integration: legacy [telegram] with tcToken in config migrates" $
    withSystemTempDirectory "seal-chan-leg2" $ \tmp -> do
      let cfgRoot = tmp </> "config"
          hasTelegramId v = case v of
            A.Object o -> lookupK "id" o == Just (A.String "telegram")
            _ -> False
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      let cfgPath = cfgRoot </> "config.toml"
      -- seed legacy config: [telegram] with tcToken (config-level token)
      saveRuntimeConfig cfgPath (defaultRuntimeConfig
        { rcTelegram = Just defaultTelegramConfig
            { tcToken = Just "888:config-token" } })
      vault <- makeFakeVaultRuntime []
      deps <- mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      (_, body) <- runAppBody app (testRequest methodGet ["api", "channels"])
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode: " ++ show body)
      arr `shouldSatisfy` any hasTelegramId
      forM_ arr $ \case
        A.Object o | lookupK "id" o == Just (A.String "telegram") ->
          lookupK "authStatus" o `shouldBe` Just (A.String "configured")
        _ -> pure ()

  -- ── UI state (persisted "new tab" recall) ─────────────────────────────
  -- GET /api/ui/state returns the empty state by default (no file). PUT
  -- /api/ui/state persists the last-chosen options; a follow-up GET
  -- round-trips them. POST /api/ui/custom-models appends to the history;
  -- a follow-up GET lists it.
  it "GET /api/ui/state returns 200 with empty state by default" $ do
    app <- mkApp
    (status, body) <- runAppBody app (testRequest methodGet ["api", "ui", "state"])
    status `shouldBe` 200
    let obj = case A.decode body :: Maybe A.Value of
          Just o -> o
          Nothing -> error ("could not decode ui state: " ++ show body)
        lo = case obj of { A.Object o -> lookupK "last_options" o; _ -> Nothing }
        cms = case obj of { A.Object o -> lookupK "custom_models" o; _ -> Nothing }
    -- last_options is null (Nothing encoded as JSON null); custom_models
    -- is an empty array.
    lo `shouldBe` Just A.Null
    cms `shouldBe` Just (A.Array V.empty)

  it "PUT /api/ui/state persists last_options and round-trips via GET" $
    withSystemTempDirectory "seal-ui-state" $ \tmp -> do
      let paths = fakePaths { spState = tmp }
      deps <- mkDepsFor paths
      let app = apiApp deps
      let opts = A.object
            [ "kind"           .= ("provider" :: T.Text)
            , "provider"       .= ("ollama" :: T.Text)
            , "model"          .= ("llama3.2" :: T.Text)
            , "useCustomModel" .= False
            , "agent"          .= ("" :: T.Text)
            , "flavour"        .= ("claude-code" :: T.Text)
            , "customBinary"   .= ("" :: T.Text)
            , "attachSession"  .= ("" :: T.Text)
            , "attachWindow"   .= ("" :: T.Text)
            , "attachManual"   .= False
            ]
      putReq <- testPut ["api", "ui", "state"] (A.encode opts)
      putStatus <- runAppStatus app putReq
      putStatus `shouldBe` 200
      -- Reload the handle from disk to prove the write persisted.
      deps2 <- mkDepsFor paths
      let app2 = apiApp deps2
      (getStatus, getBody) <- runAppBody app2 (testRequest methodGet ["api", "ui", "state"])
      getStatus `shouldBe` 200
      let lo = case A.decode getBody :: Maybe A.Value of
            Just (A.Object o) -> lookupK "last_options" o
            _                 -> error ("could not decode GET body: " ++ show getBody)
      lo `shouldSatisfy` \case
        Just (A.Object o) -> case lookupK "model" o of
          Just (A.String m) -> m == "llama3.2"
          _                 -> False
        _ -> False

  it "POST /api/ui/custom-models appends and lists via GET" $
    withSystemTempDirectory "seal-ui-models" $ \tmp -> do
      let paths = fakePaths { spState = tmp }
      deps <- mkDepsFor paths
      let app = apiApp deps
      addReq <- testPost ["api", "ui", "custom-models"]
        (A.encode (A.object [ "model" .= ("claude-3-opus" :: T.Text) ]))
      addStatus <- runAppStatus app addReq
      addStatus `shouldBe` 200
      -- Adding a second model keeps both, most-recent first.
      addReq2 <- testPost ["api", "ui", "custom-models"]
        (A.encode (A.object [ "model" .= ("gpt-4o" :: T.Text) ]))
      _ <- runAppStatus app addReq2
      -- Adding a duplicate dedupes (moves to front).
      addReq3 <- testPost ["api", "ui", "custom-models"]
        (A.encode (A.object [ "model" .= ("claude-3-opus" :: T.Text) ]))
      _ <- runAppStatus app addReq3
      -- Reload from disk to prove persistence.
      deps2 <- mkDepsFor paths
      let app2 = apiApp deps2
      (_, getBody) <- runAppBody app2 (testRequest methodGet ["api", "ui", "state"])
      let cms = case A.decode getBody :: Maybe A.Value of
            Just (A.Object o) -> case lookupK "custom_models" o of
              Just (A.Array a) -> V.toList a
              _               -> error "no custom_models array"
            _ -> error "could not decode GET body"
      let toText v = case v of { A.String t -> t; _ -> "" }
      map toText cms `shouldBe` ["claude-3-opus", "gpt-4o"]

  it "POST /api/ui/repos appends and lists via GET" $
    withSystemTempDirectory "seal-ui-repos" $ \tmp -> do
      let paths = fakePaths { spState = tmp }
      deps <- mkDepsFor paths
      let app = apiApp deps
      addReq <- testPost ["api", "ui", "repos"]
        (A.encode (A.object [ "url" .= ("https://github.com/foo/bar" :: T.Text) ]))
      addStatus <- runAppStatus app addReq
      addStatus `shouldBe` 200
      -- A second URL keeps both, most-recent first.
      addReq2 <- testPost ["api", "ui", "repos"]
        (A.encode (A.object [ "url" .= ("git@github.com:x/y" :: T.Text) ]))
      _ <- runAppStatus app addReq2
      -- A duplicate dedupes (moves to front).
      addReq3 <- testPost ["api", "ui", "repos"]
        (A.encode (A.object [ "url" .= ("https://github.com/foo/bar" :: T.Text) ]))
      _ <- runAppStatus app addReq3
      -- Reload from disk to prove persistence.
      deps2 <- mkDepsFor paths
      let app2 = apiApp deps2
      (_, getBody) <- runAppBody app2 (testRequest methodGet ["api", "ui", "state"])
      let rh = case A.decode getBody :: Maybe A.Value of
            Just (A.Object o) -> case lookupK "repo_history" o of
              Just (A.Array a) -> V.toList a
              _               -> error "no repo_history array"
            _ -> error "could not decode GET body"
          toText v = case v of { A.String t -> t; _ -> "" }
      map toText rh `shouldBe` ["https://github.com/foo/bar", "git@github.com:x/y"]

  it "GET /api/ui/state includes repo_history as an empty array by default" $ do
    app <- mkApp
    (_, body) <- runAppBody app (testRequest methodGet ["api", "ui", "state"])
    let rh = case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> lookupK "repo_history" o
          _ -> Nothing
    rh `shouldBe` Just (A.Array V.empty)

  -- ── Wired send path (adSend = Just SendDeps) ──────────────────────────
  -- A session that doesn't exist on disk returns 404. This exercises the
  -- handleSend -> loadSessionMeta -> Nothing path without needing a real
  -- provider/vault (the lookup happens before provider resolution).
  it "sendOutcomeJson (SendSlash with new sid) includes session_id" $ do
    let sid = case mkSessionId "20260719-120000-001" of
          Right s -> s
          Left _  -> error "invalid sid"
        (code, val) = sendOutcomeJson (SendSlash "new session minted" (Just sid))
    code `shouldBe` 200
    case val of
      A.Object o -> do
        case KeyMap.lookup (Key.fromText "kind") o of
          Just (A.String k) -> k `shouldBe` "slash"
          _ -> expectationFailure "expected kind: slash"
        case KeyMap.lookup (Key.fromText "session_id") o of
          Just (A.String s) -> s `shouldBe` "20260719-120000-001"
          _ -> expectationFailure "expected session_id string"
      _ -> expectationFailure "expected JSON object"


  describe "/api/cron provider + model" $ do
    -- Each test gets its own in-memory cron store bound into ApiDeps, so the
    -- CRUD assertions are isolated from every other test's jobs. The store is
    -- a plain record field on ApiDeps, so a record update is enough.
    let withCronStore body = withSystemTempDirectory "seal-cron-provider" $ \tmp -> do
          let paths = fakePaths { spState = tmp </> "state", spConfig = tmp </> "config" }
          createDirectoryIfMissing True (spState paths </> "sessions")
          createDirectoryIfMissing True (spConfig paths)
          base <- mkDepsFor paths
          store <- memoryCronStore
          body (base { adCronStore = store }) store

    it "POST /api/cron stores and echoes provider + model" $ do
      withCronStore $ \deps _ -> do
        let app = apiApp deps
        req <- testPost ["api", "cron"] (A.encode (A.object
          [ "name" .= ("Daily" :: T.Text)
          , "schedule" .= ("0 9 * * *" :: T.Text)
          , "prompt" .= ("summarize" :: T.Text)
          , "provider" .= ("anthropic" :: T.Text)
          , "model" .= ("claude-opus-4-8" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 201
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "provider" o `shouldBe` Just (A.String "anthropic")
            lookupK "model" o `shouldBe` Just (A.String "claude-opus-4-8")
          _ -> expectationFailure "expected a cron job object"

    it "POST /api/cron with neither field returns nulls" $ do
      withCronStore $ \deps _ -> do
        let app = apiApp deps
        req <- testPost ["api", "cron"] (A.encode (A.object
          [ "name" .= ("Daily" :: T.Text)
          , "schedule" .= ("0 9 * * *" :: T.Text)
          , "prompt" .= ("summarize" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 201
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "provider" o `shouldBe` Just A.Null
            lookupK "model" o `shouldBe` Just A.Null
          _ -> expectationFailure "expected a cron job object"

    it "GET /api/cron lists provider + model per job" $ do
      withCronStore $ \deps _ -> do
        let app = apiApp deps
        createReq <- testPost ["api", "cron"] (A.encode (A.object
          [ "name" .= ("Daily" :: T.Text)
          , "schedule" .= ("0 9 * * *" :: T.Text)
          , "prompt" .= ("summarize" :: T.Text)
          , "provider" .= ("ollama" :: T.Text)
          , "model" .= ("llama3.2" :: T.Text)
          ]))
        _ <- runAppBody app createReq
        (status, body) <- runAppBody app (testRequest methodGet ["api", "cron"])
        status `shouldBe` 200
        case A.decode body :: Maybe [A.Value] of
          Just [A.Object o] -> do
            lookupK "provider" o `shouldBe` Just (A.String "ollama")
            lookupK "model" o `shouldBe` Just (A.String "llama3.2")
          _ -> expectationFailure "expected a one-element cron job array"

    it "PUT with an empty provider clears it and leaves model untouched" $ do
      withCronStore $ \deps _ -> do
        let app = apiApp deps
        createReq <- testPost ["api", "cron"] (A.encode (A.object
          [ "name" .= ("Daily" :: T.Text)
          , "schedule" .= ("0 9 * * *" :: T.Text)
          , "prompt" .= ("summarize" :: T.Text)
          , "provider" .= ("anthropic" :: T.Text)
          , "model" .= ("claude-opus-4-8" :: T.Text)
          ]))
        (_, created) <- runAppBody app createReq
        jid <- case A.decode created :: Maybe A.Value of
          Just (A.Object o) -> case lookupK "id" o of
            Just (A.String i) -> pure i
            _ -> expectationFailure "expected id" >> pure ""
          _ -> expectationFailure "expected job object" >> pure ""
        putReq <- testPut ["api", "cron", jid] (A.encode (A.object
          [ "provider" .= ("" :: T.Text) ]))
        (status, body) <- runAppBody app putReq
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            -- "" clears the provider...
            lookupK "provider" o `shouldBe` Just A.Null
            -- ...and the model, never supplied, survives untouched.
            lookupK "model" o `shouldBe` Just (A.String "claude-opus-4-8")
          _ -> expectationFailure "expected a cron job object"

    it "PUT omitting both fields leaves them unchanged" $ do
      withCronStore $ \deps _ -> do
        let app = apiApp deps
        createReq <- testPost ["api", "cron"] (A.encode (A.object
          [ "name" .= ("Daily" :: T.Text)
          , "schedule" .= ("0 9 * * *" :: T.Text)
          , "prompt" .= ("summarize" :: T.Text)
          , "provider" .= ("anthropic" :: T.Text)
          , "model" .= ("claude-opus-4-8" :: T.Text)
          ]))
        (_, created) <- runAppBody app createReq
        jid <- case A.decode created :: Maybe A.Value of
          Just (A.Object o) -> case lookupK "id" o of
            Just (A.String i) -> pure i
            _ -> expectationFailure "expected id" >> pure ""
          _ -> expectationFailure "expected job object" >> pure ""
        putReq <- testPut ["api", "cron", jid] (A.encode (A.object
          [ "name" .= ("Renamed" :: T.Text) ]))
        (status, body) <- runAppBody app putReq
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "name" o `shouldBe` Just (A.String "Renamed")
            lookupK "provider" o `shouldBe` Just (A.String "anthropic")
            lookupK "model" o `shouldBe` Just (A.String "claude-opus-4-8")
          _ -> expectationFailure "expected a cron job object"

    it "POST with an injection-shaped provider is rejected with 400" $ do
      withCronStore $ \deps _ -> do
        let app = apiApp deps
        req <- testPost ["api", "cron"] (A.encode (A.object
          [ "name" .= ("Daily" :: T.Text)
          , "schedule" .= ("0 9 * * *" :: T.Text)
          , "prompt" .= ("summarize" :: T.Text)
          , "provider" .= ("Not A Provider" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "PUT with an injection-shaped provider is rejected with 400" $ do
      withCronStore $ \deps _ -> do
        let app = apiApp deps
        createReq <- testPost ["api", "cron"] (A.encode (A.object
          [ "name" .= ("Daily" :: T.Text)
          , "schedule" .= ("0 9 * * *" :: T.Text)
          , "prompt" .= ("summarize" :: T.Text)
          ]))
        (_, created) <- runAppBody app createReq
        jid <- case A.decode created :: Maybe A.Value of
          Just (A.Object o) -> case lookupK "id" o of
            Just (A.String i) -> pure i
            _ -> expectationFailure "expected id" >> pure ""
          _ -> expectationFailure "expected job object" >> pure ""
        putReq <- testPut ["api", "cron", jid] (A.encode (A.object
          [ "provider" .= ("../seal" :: T.Text) ]))
        status <- runAppStatus app putReq
        status `shouldBe` 400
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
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
            , adSecurityConfig = defaultSecurityConfig
            , adMkSessionExec = Just (const (pure stubExec))
            , adAbortReg = testAbortReg
            , adCronStore = stubCronStore
            , adFileExplorer = mkFailClosedFileExplorer
            , adFileExplorerEnabled = False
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

  it "sendOutcomeJson (SendSlash with no new sid) omits/nulls session_id" $ do
    let (code, val) = sendOutcomeJson (SendSlash "/help output" Nothing)
    code `shouldBe` 200
    case val of
      A.Object o ->
        case KeyMap.lookup (Key.fromText "session_id") o of
          Just A.Null -> pure ()  -- explicit null is fine
          Nothing     -> pure ()  -- omitted is also fine
          _ -> expectationFailure "expected null/absent session_id"
      _ -> expectationFailure "expected JSON object"

  it "POST /api/sessions/<sid>/send with adSend wired returns 404 for a missing session" $ do
    withSystemTempDirectory "seal-send" $ \tmp -> do
      tabsH <- newTabsHandle
      reg   <- newHarnessRegistry
      adb   <- noneBackend
      skills <- Skill.noneBackend
      activeRef <- newIORef fakeMeta
      uiState <- newUiStateHandle (fakePaths { spState = tmp })
      execCache404 <- newSessionExecCache
      attachmentStore <- newAttachmentStore
      let sr = SessionRuntime { srPaths = fakePaths { spState = tmp }, srConfigPath = "", srActive = activeRef }
          sendDeps = SendDeps
            { sdPaths      = fakePaths { spState = tmp }
            , sdVault      = error "sdVault: unused on the 404 path"            , sdTurnComplete = \_ _ -> pure ()
            , sdRepoReg    = fakeRepoRegistryHandle
            , sdAgentReg   = fakeAgentRegH
            , sdProvider   = error "sdProvider: unused on the 404 path"
            , sdSession    = sr
            , sdBackends   = error "sdBackends: unused on the 404 path"
            , sdConfigRepo = error "sdConfigRepo: unused on the 404 path"
            , sdPreprocess = error "sdPreprocess: unused on the 404 path"
            , sdRegistry   = error "sdRegistry: unused on the 404 path"
            , sdResolve    = error "sdResolve: unused on the 404 path"
            , sdAutonomy   = error "sdAutonomy: unused on the 404 path"
            , sdBroker     = Nothing
            , sdHarnessRegistry = error "sdHarnessRegistry: unused on the 404 path"
            , sdTmuxRunner  = error "sdTmuxRunner: unused on the 404 path"
            , sdHttpManager = error "sdHttpManager: unused on the 404 path"
            , sdAskReply    = error "sdAskReply: unused on the 404 path"
            , sdApprovals   = error "sdApprovals: unused on the 404 path"
            , sdReplies     = error "sdReplies: unused on the 404 path"
            , sdLocks       = error "sdLocks: unused on the 404 path"
            , sdAbortReg    = testAbortReg
            , sdRepeatReg   = testRepeatReg
            , sdTabsHandle  = error "sdTabsHandle: unused on the 404 path"
            , sdLogger      = error "sdLogger: unused on the 404 path"
            , sdIsRemote    = False
            , sdExecCache   = execCache404
            , sdRemoteRunner = Nothing
            , sdHostKeyAdoption = Nothing
            , sdAttachments = attachmentStore
            , sdMkWorker    = Nothing
, sdResolveProviderOverride = Nothing
, sdMkWorkerStubDepth = 2
        , sdWakeMutex = error "sdWakeMutex: unused on the 404 path"
        , sdEnableIdleWake = False
        , sdOnTurnFailure = Nothing
        , sdOnProviderAnswered = Nothing
            }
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
            , adSend            = Just sendDeps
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
    , adMkSessionExec = Nothing
            }
          app = apiApp deps
      req <- testPost ["api", "sessions", "no-such-session", "send"]
        (A.encode (A.object [ "message" .= ("hi" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 404

  -- ── End-to-end: tabs/new -> send -> transcript ───────────────────────
  -- Creates a provider session via POST /api/tabs/new, sends a message via
  -- POST /api/sessions/:id/send, then reads the transcript back via GET
  -- /api/sessions/:id/transcript and asserts the assistant reply landed.
  -- A fake provider (ScriptProvider) is injected via sdResolve so the test
  -- is deterministic (no live Ollama/Anthropic call).
  it "e2e: tabs/new -> send -> transcript contains the assistant reply" $
    withSystemTempDirectory "seal-e2e" $ \tmp -> do
      let stateRoot  = tmp </> "state"
          configRoot = tmp </> "config"
          sessionRoot = stateRoot </> "sessions"
      createDirectoryIfMissing True stateRoot
      createDirectoryIfMissing True configRoot
      createDirectoryIfMissing True sessionRoot
      ensureConfigRepo configRoot
      let repo = openConfigRepo configRoot
      backends <- newBackends (SealPaths { spHome = configRoot, spState = configRoot </> "state", spConfig = configRoot, spKeys = configRoot </> "keys", spCache = configRoot </> "cache" }) repo nullEmbeddingBackend
      wakeMutex <- newSessionWakeMutex
      tabsH <- newTabsHandle
      reg   <- newHarnessRegistry
      tmuxR <- mkRealTmuxRunner
      askReply <- newAskReplyStore 0
      approvals <- newApprovalCache
      let adb = bAgentDefs backends
      -- A fake provider that returns one canned assistant reply.
      providerRef <- newIORef
        [ CompletionResponse [CbText "Hello from the fake provider"] StopEnd (Usage 0 0) ]
      -- A real ProviderRuntime whose config path is nonexistent (loadRuntimeConfig
      -- fails -> defaults: 128KiB ceiling + fail-closed exec). The vault ref
      -- holds Nothing so resolveSessionProvider would fail — but sdResolve is
      -- stubbed, so the vault is never consulted.
      vaultRef <- newIORef (Nothing :: Maybe VaultHandle)
      mgr <- newManager defaultManagerSettings
      cntRef <- newIORef 0
      execCache <- newSessionExecCache
      attachmentStore <- newAttachmentStore
      let rt = VaultRuntime { vrPaths = paths, vrConfigPath = configRoot </> "config.toml", vrHandleRef = vaultRef }
          pr = ProviderRuntime { prConfigPath = configRoot </> "config.toml", prVault = rt, prManager = mgr, prCallCounter = cntRef, prOllamaReadiness = noOllamaReadiness }
          paths = SealPaths
            { spHome = tmp, spState = stateRoot, spConfig = configRoot, spKeys = tmp </> "keys" , spCache = ""}
          meta0 = fakeMeta { smId = case mkSessionId "e2e" of Right s -> s; Left _ -> error "sid" }
      activeRef' <- newIORef meta0
      uiState <- newUiStateHandle paths
      testReplies <- newReplyRegistry
      testLocks <- newSessionLocks
      let sr = SessionRuntime { srPaths = paths, srConfigPath = configRoot </> "config.toml", srActive = activeRef' }
          resolveStub :: SessionMeta -> IO (Either T.Text (SomeProvider, ModelId))
          resolveStub _ = pure (Right (SomeProvider (ScriptProvider providerRef), ModelId "llama3.2"))
          sendDeps = SendDeps
            { sdPaths      = paths
            , sdVault      = rt            , sdTurnComplete = \_ _ -> pure ()
            , sdRepoReg    = fakeRepoRegistryHandle
            , sdAgentReg   = fakeAgentRegH
            , sdProvider   = pr
            , sdSession    = sr
            , sdBackends   = backends
            , sdConfigRepo = repo
            , sdPreprocess = emptyChain
            , sdRegistry   = mkRegistry []
            , sdResolve    = resolveStub
            , sdAutonomy   = Policy.Full
            , sdBroker     = Nothing
            , sdHarnessRegistry = reg
            , sdTmuxRunner  = tmuxR
            , sdHttpManager = Nothing
            , sdAskReply    = askReply
            , sdApprovals   = approvals
            , sdReplies     = testReplies
            , sdLocks       = testLocks
            , sdAbortReg    = testAbortReg
            , sdRepeatReg   = testRepeatReg
            , sdTabsHandle  = tabsH
            , sdLogger      = error "sdLogger: set below"
            , sdIsRemote    = False
            , sdExecCache   = execCache
            , sdRemoteRunner = Nothing
            , sdHostKeyAdoption = Nothing
            , sdAttachments = attachmentStore
            , sdMkWorker    = Nothing
, sdResolveProviderOverride = Nothing
, sdMkWorkerStubDepth = 2
        , sdWakeMutex = wakeMutex
        , sdEnableIdleWake = True
        , sdOnTurnFailure = Nothing
        , sdOnProviderAnswered = Nothing
            }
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
            , adSend            = Just sendDeps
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
    , adMkSessionExec = Nothing
            }
          app = apiApp deps
      -- 1. Create a provider tab (persists session.json).
      newReq <- testPost ["api", "tabs", "new"]
        (A.encode (A.object
          [ "kind" .= ("provider" :: T.Text)
          , "provider" .= ("ollama" :: T.Text)
          , "model" .= ("llama3.2" :: T.Text)
          ]))
      (newStatus, newBody) <- runAppBody app newReq
      newStatus `shouldBe` 200
      let newResp = A.decode newBody :: Maybe A.Value
          mSid = case newResp of
            Just (A.Object o) -> case KeyMap.lookup (Key.fromText "session_id") o of
              Just (A.String s) -> Just s
              _ -> Nothing
            _ -> Nothing
      case mSid of
        Nothing -> expectationFailure "tabs/new did not return a session_id"
        Just sidTxt -> do
          -- 2. Send a message.
          sendReq <- testPost ["api", "sessions", sidTxt, "send"]
            (A.encode (A.object
              [ "message" .= ("hello" :: T.Text)
              , "channel" .= ("telegram" :: T.Text)
              , "userId" .= ("12345" :: T.Text)
              , "conversationId" .= ("tg:12345" :: T.Text) ]))
          (sendStatus, _sendBody) <- runAppBody app sendReq
          sendStatus `shouldBe` 200
          -- 3. Poll the transcript; the turn runs async so the reply
          -- may not be on disk yet. Wait up to 5 seconds.
          let pollTranscript = do
                let transcriptReq = testRequest methodGet ["api", "sessions", sidTxt, "transcript"]
                (transcriptStatus, transcriptBody) <- runAppBody app transcriptReq
                if transcriptStatus /= 200
                  then pure False
                  else do
                    let arr = case A.decode transcriptBody :: Maybe A.Value of
                          Just (A.Array a) -> V.toList a
                          _ -> []
                        hasReply = length arr >= 2 &&
                          "Hello from the fake provider" `T.isInfixOf` T.pack (show transcriptBody)
                    pure hasReply
          replyFound <- waitForPoll 5000000 pollTranscript id
          replyFound `shouldBe` True
          -- The request entry's metadata carries the channel + sender id
          -- forwarded from the /send body. This proves the API handler threads
          -- the parsed MessageSource into handleSend (passing Nothing there
          -- would leave channel "web" and no userId).
          case mkSessionId sidTxt of
            Left _ -> expectationFailure "bad session id"
            Right sid' -> do
              raw <- BC.readFile (sessionDir paths sid' </> "entries.jsonl")
              let entries = mapMaybe (A.decode . BL.fromStrict) (BC.lines raw)
                  metas = [ m | Just (A.Object o) <- entries
                              , Just (A.Object m) <- [KeyMap.lookup (Key.fromText "meta") o] ]
              case metas of
                (m : _) -> do
                  KeyMap.lookup (Key.fromText "channel") m `shouldBe` Just (A.String "telegram")
                  KeyMap.lookup (Key.fromText "userId") m `shouldBe` Just (A.String "12345")
                  KeyMap.lookup (Key.fromText "conversationId") m `shouldBe` Just (A.String "tg:12345")
                [] -> expectationFailure "no request entry with meta"

  -- ── Regression: subscribed chat channels must receive the final reply
  -- EXACTLY ONCE after a web-originated turn ──────────────────────────────
  -- A chat channel (Telegram/Signal) that subscribed to the session
  -- (e.g. via /tab focus) used to get the final assistant reply TWICE:
  -- once via taOnStop → replyFanout (the agent loop's stop branch) and
  -- again via the engine bracket cleanup → fanoutLastReply → replyFanout
  -- (both send the identical last-assistant text to every subscribed
  -- handle). Observed on Telegram after /tab focus N mid-turn: the final
  -- message was redundantly sent twice.
  it "e2e: a subscribed chat channel receives the final reply exactly once" $
    withSystemTempDirectory "seal-e2e-fanout" $ \tmp -> do
      let stateRoot  = tmp </> "state"
          configRoot = tmp </> "config"
          sessionRoot = stateRoot </> "sessions"
      createDirectoryIfMissing True stateRoot
      createDirectoryIfMissing True configRoot
      createDirectoryIfMissing True sessionRoot
      ensureConfigRepo configRoot
      let repo = openConfigRepo configRoot
      backends <- newBackends (SealPaths { spHome = configRoot, spState = configRoot </> "state", spConfig = configRoot, spKeys = configRoot </> "keys", spCache = configRoot </> "cache" }) repo nullEmbeddingBackend
      wakeMutex <- newSessionWakeMutex
      tabsH <- newTabsHandle
      reg   <- newHarnessRegistry
      tmuxR <- mkRealTmuxRunner
      askReply <- newAskReplyStore 0
      approvals <- newApprovalCache
      testReplies <- newReplyRegistry
      testLocks <- newSessionLocks
      testLog <- testSealLogger
      execCache <- newSessionExecCache
      attachmentStore <- newAttachmentStore
      let sid = case mkSessionId "e2e-fanout" of Right s -> s; Left _ -> error "sid"
          meta0 = fakeMeta { smId = sid, smChannel = "telegram" }
          paths = SealPaths
            { spHome = tmp, spState = stateRoot, spConfig = configRoot, spKeys = tmp </> "keys" , spCache = tmp </> "cache"}
      -- A fake chat-channel handle that captures every chSend. This is the
      -- handle a Telegram conversation would have registered via
      -- /tab focus (the same chSend the reply fan-out delivers through).
      sentRef <- newIORef ([] :: [T.Text])
      let channelHandle = stubHandle { chSend = \t -> modifyIORef' sentRef (++ [t]) }
      -- Subscribe the handle to the session (what /tab focus does).
      _ <- replySubscribe testReplies channelHandle sid
      -- A fake provider that returns one canned assistant reply.
      providerRef <- newIORef
        [ CompletionResponse [CbText "the one and only reply"] StopEnd (Usage 0 0) ]
      vaultRef <- newIORef (Nothing :: Maybe VaultHandle)
      mgr <- newManager defaultManagerSettings
      cntRef <- newIORef 0
      activeRef' <- newIORef meta0
      uiState <- newUiStateHandle paths
      let rt = VaultRuntime { vrPaths = paths, vrConfigPath = configRoot </> "config.toml", vrHandleRef = vaultRef }
          pr = ProviderRuntime { prConfigPath = configRoot </> "config.toml", prVault = rt, prManager = mgr, prCallCounter = cntRef, prOllamaReadiness = noOllamaReadiness }
          sr = SessionRuntime { srPaths = paths, srConfigPath = configRoot </> "config.toml", srActive = activeRef' }
          resolveStub :: SessionMeta -> IO (Either T.Text (SomeProvider, ModelId))
          resolveStub _ = pure (Right (SomeProvider (ScriptProvider providerRef), ModelId "llama3.2"))
          sendDeps = SendDeps
            { sdPaths      = paths
            , sdVault      = rt            , sdTurnComplete = \_ _ -> pure ()
            , sdRepoReg    = fakeRepoRegistryHandle
            , sdProvider   = pr
            , sdSession    = sr
            , sdBackends   = backends
            , sdConfigRepo = repo
            , sdPreprocess = emptyChain
            , sdRegistry   = mkRegistry []
            , sdResolve    = resolveStub
            , sdAutonomy   = Policy.Full
            , sdBroker     = Nothing
            , sdHarnessRegistry = reg
            , sdTmuxRunner  = tmuxR
            , sdHttpManager = Nothing
            , sdAskReply    = askReply
            , sdApprovals   = approvals
            , sdReplies     = testReplies
            , sdLocks       = testLocks
            , sdAbortReg    = testAbortReg
            , sdRepeatReg   = testRepeatReg
            , sdTabsHandle  = tabsH
            , sdLogger      = testLog
            , sdIsRemote    = False
            , sdExecCache   = execCache
            , sdRemoteRunner = Nothing
            , sdHostKeyAdoption = Nothing
            , sdAttachments = attachmentStore
            , sdMkWorker    = Nothing
            , sdResolveProviderOverride = Nothing
            , sdMkWorkerStubDepth = 2
        , sdWakeMutex = wakeMutex
        , sdEnableIdleWake = True
        , sdOnTurnFailure = Nothing
        , sdOnProviderAnswered = Nothing
            , sdAgentReg    = fakeAgentRegH
            }
          deps = ApiDeps
            { adSessionRuntime  = sr
            , adTabsHandle      = tabsH
            , adHarnessRegistry = reg
            , adAdoptConsent    = Just CcWeb
            , adAgentDefs       = bAgentDefs backends
            , adSkills          = bSkills backends
            , adProviders       = pure knownProviders
            , adOllamaReadiness = noOllamaReadiness
            , adUiState         = uiState
            , adSend            = Just sendDeps
            , adDefaultAgent    = pure Nothing
            , adBroker          = Nothing
            , adTabCloseNotifier = noTabCloseNotifier
            , adRepoRegistry     = fakeRepoRegistryHandle
            , adConfigRepo       = openConfigRepo "/tmp/nonexistent-seal-test"
            , adVault            = fakeLockedVaultRuntime, adCanonicalOrigin = Nothing, adSetup = stubSetupDeps
            , adPaths            = paths, adWsHealth = pure (StreamHealth "up" 8081), adAbortReg = testAbortReg
            , adCronStore = stubCronStore
            , adFileExplorer = mkFailClosedFileExplorer
            , adFileExplorerEnabled = False
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
            , adSecurityConfig = defaultSecurityConfig
            , adMkSessionExec = Nothing
            , adAgentRegistry    = fakeAgentRegH
            }
          app = apiApp deps
      -- Persist the session so handleSend's loadSessionMeta finds it.
      saveSessionMeta paths meta0
      -- Send a plain message (a web-originated turn on a channel-subscribed tab).
      sendReq <- testPost ["api", "sessions", "e2e-fanout", "send"]
        (A.encode (A.object [ "message" .= ("hello" :: T.Text) ]))
      (sendStatus, _) <- runAppBody app sendReq
      sendStatus `shouldBe` 200
      -- The subscribed channel must have received the reply EXACTLY ONCE.
      -- (The surviving delivery carries the provider prefix from the stop
      -- branch: "<provider>/<model>> <text>". Before the fix the channel
      -- got TWO copies — the prefixed one via taOnStop → replyFanout and a
      -- raw one via the engine's fanoutLastReply cleanup.)
      -- The turn runs async; poll for the reply to arrive (up to 5s).
      let pollSends = do
            sends <- readIORef sentRef
            pure (length (filter ("the one and only reply" `T.isInfixOf`) sends))
      replySeen <- waitForPoll 5000000 pollSends (>= 1)
      replySeen `shouldBe` True
      sends <- readIORef sentRef
      let replies = filter ("the one and only reply" `T.isInfixOf`) sends
      length replies `shouldBe` 1
      replies `shouldSatisfy` all ("ollama/llama3.2>" `T.isPrefixOf`)
  -- ── Regression: benign slash commands must not navigate ─────────────
  -- The web gateway is multi-session: srActive is a process-global ref
  -- that may point at a DIFFERENT session than the one a request targets.
  -- A benign slash command (e.g. /skill list) must NOT cause the
  -- frontend to navigate away. The SendSlash outcome's session_id must
  -- be null/absent when the slash command didn't actually swap the
  -- active session during this call. See the runSlash
  -- newSessionIdIfChangedFrom fix in Seal.Gateway.Send.
  it "regression: /skill list on a non-active session returns no session_id" $
    withSystemTempDirectory "seal-slash" $ \tmp -> do
      let stateRoot  = tmp </> "state"
          configRoot = tmp </> "config"
          sessionRoot = stateRoot </> "sessions"
      createDirectoryIfMissing True stateRoot
      createDirectoryIfMissing True configRoot
      createDirectoryIfMissing True sessionRoot
      ensureConfigRepo configRoot
      let repo = openConfigRepo configRoot
      backends <- newBackends (SealPaths { spHome = configRoot, spState = configRoot </> "state", spConfig = configRoot, spKeys = configRoot </> "keys", spCache = configRoot </> "cache" }) repo nullEmbeddingBackend
      wakeMutex <- newSessionWakeMutex
      tabsH <- newTabsHandle
      reg   <- newHarnessRegistry
      tmuxR <- mkRealTmuxRunner
      askReply <- newAskReplyStore 0
      approvals <- newApprovalCache
      let paths = SealPaths
            { spHome = tmp, spState = stateRoot, spConfig = configRoot, spKeys = tmp </> "keys" , spCache = ""}
          -- Two sessions on disk: the "active" one and the "request" one.
          -- The request will target the non-active one.
          activeSidTxt = "20260720-214230-238"
          requestSidTxt = "20260720-214349-258"
          activeSid = case mkSessionId activeSidTxt of Right s -> s; Left _ -> error "active sid"
          requestSid = case mkSessionId requestSidTxt of Right s -> s; Left _ -> error "request sid"
          activeMeta = fakeMeta { smId = activeSid }
          requestMeta = fakeMeta { smId = requestSid }
      -- Persist the request session's meta so handleSend's loadSessionMeta finds it.
      saveSessionMeta paths requestMeta
      -- The process-global active ref points at the OTHER session.
      activeRef <- newIORef activeMeta
      vaultRef <- newIORef (Nothing :: Maybe VaultHandle)
      mgr <- newManager defaultManagerSettings
      cntRef <- newIORef 0
      execCache <- newSessionExecCache
      attachmentStore <- newAttachmentStore
      let rt = VaultRuntime { vrPaths = paths, vrConfigPath = configRoot </> "config.toml", vrHandleRef = vaultRef }
          pr = ProviderRuntime { prConfigPath = configRoot </> "config.toml", prVault = rt, prManager = mgr, prCallCounter = cntRef, prOllamaReadiness = noOllamaReadiness }
          sr = SessionRuntime { srPaths = paths, srConfigPath = configRoot </> "config.toml", srActive = activeRef }
          registry = mkRegistry [ skillCommandSpec (bSkills backends) (webCallDispatcher sendDeps (mkWebTurnDeps sendDeps) requestSid) ]
          sendDeps = SendDeps
            { sdPaths      = paths
            , sdVault      = rt            , sdTurnComplete = \_ _ -> pure ()
            , sdRepoReg    = fakeRepoRegistryHandle
            , sdAgentReg   = fakeAgentRegH
            , sdProvider   = pr
            , sdSession    = sr
            , sdBackends   = backends
            , sdConfigRepo = repo
            , sdPreprocess = emptyChain
            , sdRegistry   = registry
            , sdResolve    = \_ -> pure (Left "unused")
            , sdAutonomy   = Policy.Full
            , sdBroker     = Nothing
            , sdHarnessRegistry = reg
            , sdTmuxRunner  = tmuxR
            , sdHttpManager = Nothing
            , sdAskReply    = askReply
            , sdApprovals   = approvals
            , sdReplies     = error "sdReplies: unused on the slash path"
            , sdLocks       = error "sdLocks: unused on the slash path"
            , sdAbortReg    = testAbortReg
            , sdRepeatReg   = testRepeatReg
            , sdTabsHandle  = tabsH
            , sdLogger      = error "sdLogger: set below"
            , sdIsRemote    = False
            , sdExecCache   = execCache
            , sdRemoteRunner = Nothing
            , sdHostKeyAdoption = Nothing
            , sdAttachments = attachmentStore
            , sdMkWorker    = Nothing
, sdResolveProviderOverride = Nothing
, sdMkWorkerStubDepth = 2
        , sdWakeMutex = wakeMutex
        , sdEnableIdleWake = True
        , sdOnTurnFailure = Nothing
        , sdOnProviderAnswered = Nothing
            }
          deps = ApiDeps
            { adSessionRuntime  = sr
            , adTabsHandle      = tabsH
            , adHarnessRegistry = reg
            , adAdoptConsent    = Just CcWeb
            , adAgentDefs       = bAgentDefs backends
            , adSkills          = bSkills backends
            , adProviders       = pure knownProviders
            , adOllamaReadiness = noOllamaReadiness
            , adUiState         = error "adUiState: unused on the slash path"
            , adSend            = Just sendDeps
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
    , adMkSessionExec = Nothing
            }
          app = apiApp deps
      -- Send /skill list to the REQUEST session (not the active one).
      sendReq <- testPost ["api", "sessions", requestSidTxt, "send"]
        (A.encode (A.object [ "message" .= ("/skill list" :: T.Text) ]))
      (status, body) <- runAppBody app sendReq
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> do
          -- kind must be "slash"
          case KeyMap.lookup (Key.fromText "kind") o of
            Just (A.String k) -> k `shouldBe` "slash"
            _ -> expectationFailure "expected kind: slash"
          -- session_id must be absent or null — the slash command did NOT
          -- swap the active session, so the frontend must NOT navigate.
          case KeyMap.lookup (Key.fromText "session_id") o of
            Nothing         -> pure ()
            Just A.Null     -> pure ()
            Just other      -> expectationFailure ("expected no session_id, got: " <> show other)
        _ -> expectationFailure "expected JSON object"

  -- ── Regression: /skill load must record the SKILL_LOAD transcript entry
  -- on the REQUEST session, not the process-global active session ──────
  -- webCallDispatcher reads srActive (the process-global active session
  -- ref) to decide which session's transcript to record the SKILL_LOAD
  -- result entry on. On a multi-session web gateway, the request's session
  -- may differ from srActive. The entry MUST land on the request session
  -- (the one the frontend is focused on / will re-seed from), otherwise
  -- the skill-load tool-call box never appears in the UI. This test sends
  -- /skill load to a non-active session and asserts the SKILL_LOAD entry
  -- is present in THAT session's transcript (via GET /transcript).
  it "regression: /skill load records the SKILL_LOAD entry on the request session" $
    withSystemTempDirectory "seal-skill-load" $ \tmp -> do
      let stateRoot  = tmp </> "state"
          configRoot = tmp </> "config"
          sessionRoot = stateRoot </> "sessions"
      createDirectoryIfMissing True stateRoot
      createDirectoryIfMissing True configRoot
      createDirectoryIfMissing True sessionRoot
      ensureConfigRepo configRoot
      let repo = openConfigRepo configRoot
      backends <- newBackends (SealPaths { spHome = configRoot, spState = configRoot </> "state", spConfig = configRoot, spKeys = configRoot </> "keys", spCache = configRoot </> "cache" }) repo nullEmbeddingBackend
      wakeMutex <- newSessionWakeMutex
      tabsH <- newTabsHandle
      reg   <- newHarnessRegistry
      tmuxR <- mkRealTmuxRunner
      askReply <- newAskReplyStore 0
      approvals <- newApprovalCache
      testReplies <- newReplyRegistry
      testLocks <- newSessionLocks
      testLog <- testSealLogger
      let paths = SealPaths
            { spHome = tmp, spState = stateRoot, spConfig = configRoot, spKeys = tmp </> "keys" , spCache = ""}
          activeSidTxt = "20260720-214230-238"
          requestSidTxt = "20260720-214349-258"
          activeSid = case mkSessionId activeSidTxt of Right s -> s; Left _ -> error "active sid"
          requestSid = case mkSessionId requestSidTxt of Right s -> s; Left _ -> error "request sid"
          activeMeta = fakeMeta { smId = activeSid }
          requestMeta = fakeMeta { smId = requestSid }
      -- Persist BOTH sessions so the transcript seed read for either one
      -- resolves (readTranscriptEntries falls back to the session.json
      -- model/createdAt when reconstructing).
      saveSessionMeta paths activeMeta
      saveSessionMeta paths requestMeta
      -- The process-global active ref points at the OTHER session.
      activeRef <- newIORef activeMeta
      vaultRef <- newIORef (Nothing :: Maybe VaultHandle)
      mgr <- newManager defaultManagerSettings
      cntRef <- newIORef 0
      execCache <- newSessionExecCache
      attachmentStore <- newAttachmentStore
      let rt = VaultRuntime { vrPaths = paths, vrConfigPath = configRoot </> "config.toml", vrHandleRef = vaultRef }
          pr = ProviderRuntime { prConfigPath = configRoot </> "config.toml", prVault = rt, prManager = mgr, prCallCounter = cntRef, prOllamaReadiness = noOllamaReadiness }
          sr = SessionRuntime { srPaths = paths, srConfigPath = configRoot </> "config.toml", srActive = activeRef }
          registry = mkRegistry [ skillCommandSpec (bSkills backends) (webCallDispatcher sendDeps (mkWebTurnDeps sendDeps) requestSid) ]
          sendDeps = SendDeps
            { sdPaths      = paths
            , sdVault      = rt            , sdTurnComplete = \_ _ -> pure ()
            , sdRepoReg    = fakeRepoRegistryHandle
            , sdAgentReg   = fakeAgentRegH
            , sdProvider   = pr
            , sdSession    = sr
            , sdBackends   = backends
            , sdConfigRepo = repo
            , sdPreprocess = emptyChain
            , sdRegistry   = registry
            , sdResolve    = \_ -> pure (Left "unused")
            , sdAutonomy   = Policy.Full
            , sdBroker     = Nothing
            , sdHarnessRegistry = reg
            , sdTmuxRunner  = tmuxR
            , sdHttpManager = Nothing
            , sdAskReply    = askReply
            , sdApprovals   = approvals
            , sdReplies     = testReplies
            , sdLocks       = testLocks
            , sdAbortReg    = testAbortReg
            , sdRepeatReg   = testRepeatReg
            , sdTabsHandle  = tabsH
            , sdLogger      = testLog
            , sdIsRemote    = False
            , sdExecCache   = execCache
            , sdRemoteRunner = Nothing
            , sdHostKeyAdoption = Nothing
            , sdAttachments = attachmentStore
            , sdMkWorker    = Nothing
, sdResolveProviderOverride = Nothing
, sdMkWorkerStubDepth = 2
        , sdWakeMutex = wakeMutex
        , sdEnableIdleWake = True
        , sdOnTurnFailure = Nothing
        , sdOnProviderAnswered = Nothing
            }
          deps = ApiDeps
            { adSessionRuntime  = sr
            , adTabsHandle      = tabsH
            , adHarnessRegistry = reg
            , adAdoptConsent    = Just CcWeb
            , adAgentDefs       = bAgentDefs backends
            , adSkills          = bSkills backends
            , adProviders       = pure knownProviders
            , adOllamaReadiness = noOllamaReadiness
            , adUiState         = error "adUiState: unused on the slash path"
            , adSend            = Just sendDeps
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
, adDownloadPromptBytes = 268435456
, adDownloadChunkBytes = 4194304, adMediaPreviewBytes = 33554432
, adDownloadAllowBlocked = False
, adHttpManager = Nothing
, adIconCache = Nothing
, adHealth = Nothing
, adPartCache = Nothing
    , adSecurityConfig = defaultSecurityConfig
    , adMkSessionExec = Nothing
            }
          app = apiApp deps
      -- Send /skill load seal-usage to the REQUEST session (not the active one).
      sendReq <- testPost ["api", "sessions", requestSidTxt, "send"]
        (A.encode (A.object [ "message" .= ("/skill load seal-usage" :: T.Text) ]))
      (status, body) <- runAppBody app sendReq
      status `shouldBe` 200
      -- The slash response is the echo line (the body lives in the transcript).
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) ->
          case KeyMap.lookup (Key.fromText "kind") o of
            Just (A.String k) -> k `shouldBe` "slash"
            _ -> expectationFailure "expected kind: slash"
        _ -> expectationFailure "expected JSON object"
      -- Read the REQUEST session's transcript back via the GET endpoint and
      -- assert it carries the SKILL_LOAD result entry (op.name = SKILL_LOAD
      -- with a result.body). This is the surface the frontend renders as the
      -- collapsible skill-load tool-call box.
      let transcriptReq = testRequest methodGet ["api", "sessions", requestSidTxt, "transcript"]
      (tStatus, tBody) <- runAppBody app transcriptReq
      tStatus `shouldBe` 200
      let entries = case A.decode tBody :: Maybe A.Value of
            Just (A.Array a) -> V.toList a
            _                -> []
      entries `shouldSatisfy` (not . null)
      let hasSkillLoad = any hasSkillLoadResult entries
      hasSkillLoad `shouldBe` True
      -- And the ACTIVE session's transcript must NOT carry the entry (it
      -- was not the target of the request).
      let activeTReq = testRequest methodGet ["api", "sessions", activeSidTxt, "transcript"]
      (_aStatus, aBody) <- runAppBody app activeTReq
      let activeEntries = case A.decode aBody :: Maybe A.Value of
            Just (A.Array a) -> V.toList a
            _                -> []
      any hasSkillLoadResult activeEntries `shouldBe` False


  -- ── WU-3: Machine CRUD API integration tests ─────────────────────────
  --
  -- Integration tests for the five new machine endpoints, exercising the
  -- full WAI router → handler → load/save cycle. Each test gets a fresh
  -- temp dir with its own machines.toml so assertions are isolated.
  --
  -- Pattern mirrors the /api/cron tests: a local helper builds a fresh
  -- ApiDeps against a temp home dir, writes an optional seed
  -- machines.toml, and calls the body with the assembled Application.

  let withMachineEnv :: Maybe T.Text -> (Application -> IO a) -> IO a
      withMachineEnv mSeed body =
        withSystemTempDirectory "seal-machine-crud" $ \tmp -> do
          let homeDir = tmp </> "home"
              stateDir = tmp </> "state"
              cacheDir = tmp </> "cache"
              paths = fakePaths
                { spHome = homeDir
                , spState = stateDir
                , spCache = cacheDir
                }
          createDirectoryIfMissing True homeDir
          createDirectoryIfMissing True (stateDir </> "sessions")
          for_ mSeed (TIO.writeFile (homeDir </> "machines.toml"))
          deps <- mkDepsFor paths
          body (apiApp deps)

      seedBuilder :: T.Text
      seedBuilder = T.unlines
        [ "[machines.builder]"
        , "host = \"builder.example.com\""
        , "user = \"seal\""
        , "port = 22"
        , "workspace = \"/srv/builder-ws\""
        ]

      seedBuilderDefault :: T.Text
      seedBuilderDefault = T.unlines
        [ "default = \"builder\""
        , "[machines.builder]"
        , "host = \"builder.example.com\""
        , "user = \"seal\""
        , "port = 22"
        , "workspace = \"/srv/builder-ws\""
        ]

      seedBuilderIdentity :: T.Text
      seedBuilderIdentity = T.unlines
        [ "[machines.builder]"
        , "host = \"builder.example.com\""
        , "user = \"seal\""
        , "port = 22"
        , "workspace = \"/srv/builder-ws\""
        , "identity = \"/home/seal/.ssh/builder_key\""
        ]

      -- A machine env with a working fake vault and a keys root, so key
      -- material lands under the temp home rather than the repo.
      withMachineVaultEnv :: Maybe T.Text -> Maybe [(T.Text, BS.ByteString)]
                          -> (Application -> SealPaths -> VaultRuntime -> IO a) -> IO a
      withMachineVaultEnv mSeed mSecrets body =
        withSystemTempDirectory "seal-machine-vault" $ \tmp -> do
          let homeDir = tmp </> "home"
              stateDir = tmp </> "state"
              paths = fakePaths
                { spHome = homeDir, spState = stateDir
                , spCache = tmp </> "cache"
                , spKeys = homeDir </> "keys" }
          createDirectoryIfMissing True homeDir
          createDirectoryIfMissing True (stateDir </> "sessions")
          for_ mSeed (TIO.writeFile (homeDir </> "machines.toml"))
          vaultRuntime <- makeFakeVaultRuntime (fromMaybe [] mSecrets)
          baseDeps <- mkDepsFor paths
          body (apiApp baseDeps { adVault = vaultRuntime }) paths vaultRuntime

      requiresSshKeygen :: IO ()
      requiresSshKeygen = do
        exe <- findExecutable "ssh-keygen"
        case exe of
          Nothing -> pendingWith "ssh-keygen not available in this environment"
          Just _  -> pure ()

      withKeygenVaultEnv :: Maybe T.Text -> Maybe [(T.Text, BS.ByteString)]
                         -> (Application -> SealPaths -> VaultRuntime -> IO a) -> IO a
      withKeygenVaultEnv mSeed mSecrets body = do
        requiresSshKeygen
        withMachineVaultEnv mSeed mSecrets body

      rightMachine :: T.Text -> Seal.Config.Machines.MachineName
      rightMachine raw = either (error . T.unpack) id (mkMachineName raw)

      pendingTokenOf :: BL.ByteString -> IO T.Text
      pendingTokenOf body = case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> case lookupK "pending_key" o of
          Just (A.String t) -> pure t
          other -> expectationFailure ("expected pending_key, got " <> show other) >> pure ""
        other -> expectationFailure ("expected object, got " <> show other) >> pure ""

  -- ── GET /api/machines/:name ──────────────────────────────────────────
  describe "GET /api/machines/:name (WU-3)" $ do

    it "returns 200 with config fields for a known machine" $
      withMachineEnv (Just seedBuilder) $ \app -> do
        (status, body) <- runAppBody app
          (testRequest methodGet ["api", "machines", "builder"])
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "name" o `shouldBe` Just (A.String "builder")
            lookupK "host" o `shouldBe` Just (A.String "builder.example.com")
            lookupK "user" o `shouldBe` Just (A.String "seal")
            lookupK "workspace" o `shouldBe` Just (A.String "/srv/builder-ws")
            case lookupK "port" o of
              Just (A.Number n) -> n `shouldBe` 22
              other -> expectationFailure ("expected port number, got " <> show other)
            lookupK "is_local" o `shouldBe` Just (A.Bool False)
          other -> expectationFailure ("expected object, got " <> show other)

    it "returns 404 for an unknown machine" $
      withMachineEnv (Just seedBuilder) $ \app -> do
        status <- runAppStatus app
          (testRequest methodGet ["api", "machines", "nope"])
        status `shouldBe` 404

    it "returns synthetic detail with is_local true for local" $
      withMachineEnv Nothing $ \app -> do
        (status, body) <- runAppBody app
          (testRequest methodGet ["api", "machines", "local"])
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "name" o `shouldBe` Just (A.String "local")
            lookupK "is_local" o `shouldBe` Just (A.Bool True)
            lookupK "host" o `shouldBe` Just (A.String "this machine")
          other -> expectationFailure ("expected object, got " <> show other)

  -- ── POST /api/machines ───────────────────────────────────────────────
  describe "POST /api/machines (WU-3)" $ do

    it "returns 201 with the created machine detail on happy path" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("builder.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "port" .= (22 :: Int)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 201
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "name" o `shouldBe` Just (A.String "builder")
            lookupK "host" o `shouldBe` Just (A.String "builder.example.com")
            lookupK "user" o `shouldBe` Just (A.String "seal")
            lookupK "workspace" o `shouldBe` Just (A.String "/srv/builder-ws")
          other -> expectationFailure ("expected object, got " <> show other)

    it "defaults port to 22 when not provided" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("builder.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 201
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> case lookupK "port" o of
            Just (A.Number n) -> n `shouldBe` 22
            other -> expectationFailure ("expected port number, got " <> show other)
          other -> expectationFailure ("expected object, got " <> show other)

    -- A remote-only install has no implicit `local` default, so the first
    -- machine has to become the default. Otherwise every session — new or
    -- already created with no machine recorded — resolves to NoMachineSelected.
    it "makes the first machine the default in a remote-only install" $
      withSystemTempDirectory "seal-machine-first-default" $ \tmp -> do
        let homeDir = tmp </> "home"
            paths = fakePaths
              { spHome = homeDir, spState = tmp </> "state"
              , spCache = tmp </> "cache", spKeys = homeDir </> "keys" }
        createDirectoryIfMissing True homeDir
        createDirectoryIfMissing True (tmp </> "state" </> "sessions")
        baseDeps <- mkDepsFor paths
        let deps = baseDeps
              { adSecurityConfig = defaultSecurityConfig
                  { scUntrustedExec = Just (UntrustedExecFileConfig False) } }
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("only" :: T.Text)
          , "host" .= ("only.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          ]))
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 201
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> lookupK "is_default" o `shouldBe` Just (A.Bool True)
          other -> expectationFailure ("expected object, got " <> show other)

    it "does not make a machine the default when local execution is allowed" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("builder.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 201
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> lookupK "is_default" o `shouldBe` Just (A.Bool False)
          other -> expectationFailure ("expected object, got " <> show other)

    it "returns 400 when host is missing" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "returns 400 when workspace is missing" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("builder.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "returns 400 when user is missing" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("builder.example.com" :: T.Text)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "returns 400 when name is missing" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "host" .= ("builder.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "returns 409 for a duplicate machine name" $
      withMachineEnv (Just seedBuilder) $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("other.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/other-ws" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 409

    it "returns 400 when host is a loopback address" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("127.0.0.1" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "returns 400 when host is localhost" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("localhost" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "returns 400 when name is \"default\"" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("default" :: T.Text)
          , "host" .= ("builder.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "returns 400 when name is \"local\"" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("local" :: T.Text)
          , "host" .= ("builder.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "returns 400 for an out-of-range port" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("builder.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "port" .= (99999 :: Int)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "persists the new machine to machines.toml" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("builder.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "port" .= (2222 :: Int)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        (status, _) <- runAppBody app req
        status `shouldBe` 201
        (gStatus, gBody) <- runAppBody app
          (testRequest methodGet ["api", "machines", "builder"])
        gStatus `shouldBe` 200
        case A.decode gBody :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "name" o `shouldBe` Just (A.String "builder")
            case lookupK "port" o of
              Just (A.Number n) -> n `shouldBe` 2222
              other -> expectationFailure ("expected port, got " <> show other)
          other -> expectationFailure ("expected object, got " <> show other)

  -- ── B15: the machine key field ────────────────────────────────────────
  describe "machine key (B15)" $ do

    -- Generating a key needs somewhere to put its passphrase. With the vault
    -- closed the ONLY acceptable outcome is a refusal: writing an unencrypted
    -- private key to disk instead would be the worst available downgrade in a
    -- security product.
    it "refuses to generate a key when the vault is closed" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("builder.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          , "key" .= ("" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 400
        -- The message must say why, and must not claim success.
        (A.decode body :: Maybe A.Value) `shouldSatisfy` maybe False (\v ->
          "vault" `T.isInfixOf` T.pack (show v))

    it "refuses to generate a key when the vault is closed, and leaves no keyfile behind" $
      withSystemTempDirectory "seal-machine-key" $ \tmp -> do
        let homeDir = tmp </> "home"
            paths = fakePaths
              { spHome = homeDir, spState = tmp </> "state"
              , spCache = tmp </> "cache", spKeys = homeDir </> "keys" }
        createDirectoryIfMissing True homeDir
        createDirectoryIfMissing True (tmp </> "state" </> "sessions")
        deps <- mkDepsFor paths
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("nokeyvault" :: T.Text)
          , "host" .= ("b.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "key" .= ("" :: T.Text)
          ]))
        status <- runAppStatus (apiApp deps) req
        status `shouldBe` 400
        -- Nothing was created under the machine key directory.
        let keyDir = homeDir </> "keys" </> "machines"
        exists <- doesDirectoryExist keyDir
        when exists (listDirectory keyDir >>= (`shouldBe` []))

    it "refuses a key path that is a relative path" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("relkey" :: T.Text)
          , "host" .= ("b.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "key" .= ("id_ed25519" :: T.Text)
          ]))
        (status, _) <- runAppBody app req
        status `shouldBe` 400

    it "refuses a key path whose file is not a key" $
      withMachineEnv Nothing $ \app -> do
        -- /etc/hosts exists, is readable, and is certainly not a private key.
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("notakey" :: T.Text)
          , "host" .= ("b.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "key" .= ("/etc/hosts" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 400
        (A.decode body :: Maybe A.Value) `shouldSatisfy` maybe False (\v ->
          "not a usable" `T.isInfixOf` T.pack (show v))

    it "refuses an encrypted key with no passphrase, using a code the client can act on" $
      withMachineEnv Nothing $ \app -> do
        -- An encrypted key we can make on the spot, so the test does not depend
        -- on one being present in the environment.
        keygenExe <- findExecutable "ssh-keygen"
        case keygenExe of
          Nothing -> pendingWith "ssh-keygen not available in this environment"
          Just _  -> pure ()
        withSystemTempDirectory "seal-enc-key" $ \tmp -> do
          let enc = tmp </> "seal-test-enc-key"
          _ <- readProcessWithExitCode "ssh-keygen" ["-t", "ed25519", "-N", "hunter2", "-f", enc, "-q"] ""
          req <- testPost ["api", "machines"] (A.encode (A.object
            [ "name" .= ("enckey" :: T.Text)
            , "host" .= ("b.example.com" :: T.Text)
            , "user" .= ("seal" :: T.Text)
            , "workspace" .= ("/srv/w" :: T.Text)
            , "key" .= T.pack enc
            ]))
          (status, body) <- runAppBody app req
          status `shouldBe` 400
          -- The code, not the sentence: the client asks for a passphrase on this.
          case A.decode body :: Maybe A.Value of
            Just (A.Object o) -> lookupK "code" o `shouldBe` Just (A.String "key_passphrase_required")
            other -> expectationFailure ("expected object, got " <> show other)

    it "a passphrase retry with an unchanged key field actually stores the passphrase" $
      withSystemTempDirectory "seal-machine-pass" $ \tmp -> do
        -- The loop this guards: the operator answers the passphrase prompt
        -- without editing the key field, so the patch carries key_passphrase but
        -- no key. The update path used to short-circuit on the absent key field
        -- and drop the answer, and the prompt came back forever.
        keygenExe <- findExecutable "ssh-keygen"
        case keygenExe of
          Nothing -> pendingWith "ssh-keygen not available in this environment"
          Just _  -> pure ()
        let enc = tmp </> "enc"
        _ <- readProcessWithExitCode "ssh-keygen" ["-t", "ed25519", "-N", "hunter2", "-f", enc, "-q"] ""
        let homeDir = tmp </> "home"
            paths = fakePaths
              { spHome = homeDir, spState = tmp </> "state"
              , spCache = tmp </> "cache", spKeys = homeDir </> "keys" }
        createDirectoryIfMissing True homeDir
        createDirectoryIfMissing True (tmp </> "state" </> "sessions")
        vaultRuntime <- makeFakeVaultRuntime []
        baseDeps <- mkDepsFor paths
        let deps = baseDeps { adVault = vaultRuntime }
        -- Store the machine with a non-encrypted key first (so the key field is
        -- not the thing being edited on the retry), then retry with only the
        -- passphrase for the encrypted path.
        TIO.writeFile (homeDir </> "machines.toml") (T.unlines
          [ "[machines.pass]"
          , "host = \"b.example.com\""
          , "user = \"seal\""
          , "workspace = \"/srv/w\""
          , "key = \"" <> T.pack enc <> "\""
          ])
        req <- testPut ["api", "machines", "pass"] (A.encode (A.object
          [ "key_passphrase" .= ("hunter2" :: T.Text) ]))
        status <- runAppStatus (apiApp deps) req
        status `shouldBe` 200
        mh <- readIORef (vrHandleRef vaultRuntime)
        case mh of
          Nothing -> expectationFailure "vault runtime unexpectedly empty"
          Just vh -> do
            ePass <- vhGet vh "machine-key-passphrase:pass"
            ePass `shouldBe` Right "hunter2"

    -- The bug this guards: Test connection on an encrypted key could never work
    -- after the machine was saved. Resolution demanded a passphrase be supplied
    -- again on every call, even though the vault already held one and there was
    -- no prompt on screen to give it through.
    it "reuses a stored passphrase instead of demanding one again" $
      withSystemTempDirectory "seal-machine-reuse" $ \tmp -> do
        keygenExe <- findExecutable "ssh-keygen"
        case keygenExe of
          Nothing -> pendingWith "ssh-keygen not available in this environment"
          Just _  -> pure ()
        let enc = tmp </> "enc"
        _ <- readProcessWithExitCode "ssh-keygen" ["-t", "ed25519", "-N", "hunter2", "-f", enc, "-q"] ""
        let homeDir = tmp </> "home"
            paths = fakePaths
              { spHome = homeDir, spState = tmp </> "state"
              , spCache = tmp </> "cache", spKeys = homeDir </> "keys" }
        createDirectoryIfMissing True homeDir
        createDirectoryIfMissing True (tmp </> "state" </> "sessions")
        -- The vault ALREADY has the passphrase, as it does after the machine was
        -- saved with one.
        vaultRuntime <- makeFakeVaultRuntime
          [("machine-key-passphrase:reuse", "hunter2")]
        baseDeps <- mkDepsFor paths
        let deps = baseDeps { adVault = vaultRuntime }
        TIO.writeFile (homeDir </> "machines.toml") (T.unlines
          [ "[machines.reuse]"
          , "host = \"b.example.com\""
          , "user = \"seal\""
          , "workspace = \"/srv/w\""
          , "key = \"" <> T.pack enc <> "\""
          ])
        -- A re-save that touches an unrelated field must not demand a passphrase.
        req <- testPut ["api", "machines", "reuse"] (A.encode (A.object
          [ "user" .= ("seal2" :: T.Text) ]))
        status <- runAppStatus (apiApp deps) req
        status `shouldBe` 200

    it "still asks for a passphrase when the vault has none for that machine" $
      withSystemTempDirectory "seal-machine-nopass" $ \tmp -> do
        keygenExe <- findExecutable "ssh-keygen"
        case keygenExe of
          Nothing -> pendingWith "ssh-keygen not available in this environment"
          Just _  -> pure ()
        let enc = tmp </> "enc"
        _ <- readProcessWithExitCode "ssh-keygen" ["-t", "ed25519", "-N", "hunter2", "-f", enc, "-q"] ""
        let homeDir = tmp </> "home"
            paths = fakePaths
              { spHome = homeDir, spState = tmp </> "state"
              , spCache = tmp </> "cache", spKeys = homeDir </> "keys" }
        createDirectoryIfMissing True homeDir
        createDirectoryIfMissing True (tmp </> "state" </> "sessions")
        vaultRuntime <- makeFakeVaultRuntime []
        baseDeps <- mkDepsFor paths
        let deps = baseDeps { adVault = vaultRuntime }
        TIO.writeFile (homeDir </> "machines.toml") (T.unlines
          [ "[machines.nopass]"
          , "host = \"b.example.com\""
          , "user = \"seal\""
          , "workspace = \"/srv/w\""
          , "key = \"" <> T.pack enc <> "\""
          ])
        req <- testPost ["api", "machines", "nopass", "test"] (A.encode (A.object []))
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 400
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> lookupK "code" o `shouldBe` Just (A.String "key_passphrase_required")
          other -> expectationFailure ("expected object, got " <> show other)

    -- The Add machine form tests the key it is about to add. The test handler
    -- merged host, user, port and workspace from the request but not `key`, so
    -- an unsaved machine was reached with ssh's defaults instead: a
    -- passphrase-protected key on screen was never touched, its passphrase was
    -- never asked for, and the machine "answered" through the agent.
    it "tests an unsaved machine with the key the form supplied" $
      withSystemTempDirectory "seal-machine-test-key" $ \tmp -> do
        let notAKey = tmp </> "not-a-key"
        TIO.writeFile notAKey "this is not a private key\n"
        let homeDir = tmp </> "home"
            paths = fakePaths
              { spHome = homeDir, spState = tmp </> "state"
              , spCache = tmp </> "cache", spKeys = homeDir </> "keys" }
        createDirectoryIfMissing True homeDir
        createDirectoryIfMissing True (tmp </> "state" </> "sessions")
        deps <- mkDepsFor paths
        req <- testPost ["api", "machines", "unsaved", "test"] (A.encode (A.object
          [ "host" .= ("127.0.0.1" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "key" .= T.pack notAKey
          ]))
        (status, body) <- runAppBody (apiApp deps) req
        -- The key is classified before any connection is attempted, so the
        -- answer is "that file is not a key", not a connectivity result.
        status `shouldBe` 400
        (A.decode body :: Maybe A.Value) `shouldSatisfy` maybe False (\v ->
          "not a usable" `T.isInfixOf` T.pack (show v))

    it "asks for an unsaved machine's encrypted key passphrase instead of falling back" $
      withSystemTempDirectory "seal-machine-test-enc" $ \tmp -> do
        keygenExe <- findExecutable "ssh-keygen"
        case keygenExe of
          Nothing -> pendingWith "ssh-keygen not available in this environment"
          Just _  -> pure ()
        let enc = tmp </> "enc"
        _ <- readProcessWithExitCode "ssh-keygen" ["-t", "ed25519", "-N", "hunter2", "-f", enc, "-q"] ""
        let homeDir = tmp </> "home"
            paths = fakePaths
              { spHome = homeDir, spState = tmp </> "state"
              , spCache = tmp </> "cache", spKeys = homeDir </> "keys" }
        createDirectoryIfMissing True homeDir
        createDirectoryIfMissing True (tmp </> "state" </> "sessions")
        vaultRuntime <- makeFakeVaultRuntime []
        baseDeps <- mkDepsFor paths
        let deps = baseDeps { adVault = vaultRuntime }
        req <- testPost ["api", "machines", "unsavedenc", "test"] (A.encode (A.object
          [ "host" .= ("127.0.0.1" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "key" .= T.pack enc
          ]))
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 400
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> lookupK "code" o `shouldBe` Just (A.String "key_passphrase_required")
          other -> expectationFailure ("expected object, got " <> show other)

    it "creates a machine with no key field at all (today's behaviour)" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("nokey" :: T.Text)
          , "host" .= ("b.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 201
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> lookupK "key" o `shouldBe` Just A.Null
          other -> expectationFailure ("expected object, got " <> show other)

    -- The positive path, end to end: a real ssh-keygen run, the passphrase
    -- landing in the vault, ciphertext on disk, and the PUBLIC half returned
    -- for display. This is the test that proves the port of generateDeployKey
    -- actually works rather than merely compiling.
    it "generates an encrypted keypair when the vault is open" $
      withSystemTempDirectory "seal-machine-generate" $ \tmp -> do
        keygenExe <- findExecutable "ssh-keygen"
        case keygenExe of
          Nothing -> pendingWith "ssh-keygen not available in this environment"
          Just _  -> pure ()
        let homeDir = tmp </> "home"
            paths = fakePaths
              { spHome = homeDir, spState = tmp </> "state"
              , spCache = tmp </> "cache", spKeys = homeDir </> "keys" }
        createDirectoryIfMissing True homeDir
        createDirectoryIfMissing True (tmp </> "state" </> "sessions")
        vaultRuntime <- makeFakeVaultRuntime []
        baseDeps <- mkDepsFor paths
        let deps = baseDeps { adVault = vaultRuntime }
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("genkey" :: T.Text)
          , "host" .= ("b.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "key" .= ("" :: T.Text)
          ]))
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 201
        -- The public half is returned so the operator can paste it.
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> case lookupK "key_public" o of
            Just (A.String pub) -> T.take 19 pub `shouldBe` "ecdsa-sha2-nistp384"
            other -> expectationFailure ("expected an ecdsa-sha2-nistp384 public key, got " <> show other)
          other -> expectationFailure ("expected object, got " <> show other)
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "key_seal_owned" o `shouldBe` Just (A.Bool True)
            lookupK "auth" o `shouldBe` Just A.Null
            lookupK "password_set" o `shouldBe` Just (A.Bool False)
          other -> expectationFailure ("expected object, got " <> show other)
        -- A ciphertext keyfile exists, at Seal's own path for the machine.
        let keyfile = homeDir </> "keys" </> "machines" </> "genkey"
            pubfile = keyfile <> ".pub"
        doesFileExist keyfile `shouldReturn` True
        -- `ssh-keygen -l` on the .pub must report nistp384, not nistp256. This
        -- is the assertion that fails on a `-t ecdsa` without `-b 384` key.
        (lEc, lOut, _) <- readProcessWithExitCode "ssh-keygen" ["-l", "-f", pubfile] ""
        lEc `shouldBe` ExitSuccess
        T.pack lOut `shouldSatisfy` T.isInfixOf "384"
        T.pack lOut `shouldSatisfy` T.isInfixOf "ECDSA"
        -- The passphrase went into the vault under the machine's key; decrypting
        -- the private half with it yields the same ecdsa-sha2-nistp384 blob.
        -- (Never `-y -P ''`: the key is encrypted, and that would just fail.)
        mh <- readIORef (vrHandleRef vaultRuntime)
        case mh of
          Nothing -> expectationFailure "vault runtime unexpectedly empty"
          Just vh -> do
            ePass <- vhGet vh "machine-key-passphrase:genkey"
            ePass `shouldSatisfy` either (const False) (not . BS.null)
            case ePass of
              Left _ -> pure ()
              Right bytes -> do
                let pass = TE.decodeUtf8 bytes
                (yEc, yOut, _) <- readProcessWithExitCode
                  "ssh-keygen" ["-y", "-P", T.unpack pass, "-f", keyfile] ""
                yEc `shouldBe` ExitSuccess
                T.take 19 (T.pack yOut) `shouldBe` "ecdsa-sha2-nistp384"

    it "never echoes a passphrase in the detail JSON" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("secretive" :: T.Text)
          , "host" .= ("b.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "key" .= ("/etc/hosts" :: T.Text)
          , "key_passphrase" .= ("hunter2" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        -- Refused (not a key), but whatever comes back must not carry the secret.
        status `shouldSatisfy` (>= 400)
        T.pack (show body) `shouldSatisfy` (not . T.isInfixOf "hunter2")

  -- ── Pending keys (WU-3) ──────────────────────────────────────────────
  describe "pending machine keys (WU-3)" $ do

    it "mints a pending key with an open vault and returns its public half" $
      withKeygenVaultEnv Nothing Nothing $ \app paths vault -> do
        req <- testPost ["api", "machines", "fresh", "key"] (A.encode (A.object []))
        (status, body) <- runAppBody app req
        status `shouldBe` 201
        token <- pendingTokenOf body
        T.length token `shouldBe` 32
        doesFileExist (pendingMachineKeyPath paths token) `shouldReturn` True
        doesFileExist (pendingMachineKeyPath paths token <> ".pub") `shouldReturn` True
        -- The machine's own key was not created.
        let machineKey = generatedKeyPath paths (rightMachine "fresh")
        doesFileExist machineKey `shouldReturn` False
        mh <- readIORef (vrHandleRef vault)
        case mh of
          Just vh -> vhGet vh (pendingPassphraseVaultKey token)
                       >>= \r -> r `shouldSatisfy` either (const False) (not . BS.null)
          Nothing -> expectationFailure "vault runtime unexpectedly empty"

    it "refuses to mint a pending key when the vault is closed" $
      withKeygenVaultEnv Nothing Nothing $ \app _paths vault -> do
        writeIORef (vrHandleRef vault) Nothing
        req <- testPost ["api", "machines", "fresh", "key"] (A.encode (A.object []))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "discards a pending key and its passphrase" $
      withKeygenVaultEnv Nothing Nothing $ \app paths vault -> do
        (_, body) <- runAppBody app =<< testPost ["api", "machines", "fresh", "key"] (A.encode (A.object []))
        token <- pendingTokenOf body
        req <- testDelete ["api", "machines", "fresh", "key", token]
        status <- runAppStatus app req
        status `shouldBe` 204
        doesFileExist (pendingMachineKeyPath paths token) `shouldReturn` False
        doesFileExist (pendingMachineKeyPath paths token <> ".pub") `shouldReturn` False
        mh <- readIORef (vrHandleRef vault)
        case mh of
          Just vh -> vhGet vh (pendingPassphraseVaultKey token)
                       >>= \r -> r `shouldSatisfy` either (const True) (const False)
          Nothing -> expectationFailure "vault runtime unexpectedly empty"

    it "refuses a malformed pending token on discard" $
      withMachineVaultEnv Nothing Nothing $ \app _ _ -> do
        req <- testDelete ["api", "machines", "fresh", "key", "../nope"]
        status <- runAppStatus app req
        status `shouldBe` 400

    it "promotes a pending key on Add" $
      withKeygenVaultEnv Nothing Nothing $ \app paths vault -> do
        (_, mintBody) <- runAppBody app =<< testPost ["api", "machines", "fresh", "key"]
          (A.encode (A.object []))
        token <- pendingTokenOf mintBody
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("fresh" :: T.Text)
          , "host" .= ("fresh.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "auth" .= ("generate" :: T.Text)
          , "pending_key" .= token
          ]))
        status <- runAppStatus app req
        status `shouldBe` 201
        let finalKey = generatedKeyPath paths (rightMachine "fresh")
        doesFileExist finalKey `shouldReturn` True
        doesFileExist (pendingMachineKeyPath paths token) `shouldReturn` False
        mh <- readIORef (vrHandleRef vault)
        case mh of
          Just vh -> vhGet vh (machinePassphraseVaultKey (rightMachine "fresh"))
                       >>= \r -> r `shouldSatisfy` either (const False) (not . BS.null)
          Nothing -> expectationFailure "vault runtime unexpectedly empty"

    it "promotes a pending key on PUT with only auth and pending_key" $
      withKeygenVaultEnv (Just seedBuilder) Nothing $ \app paths _ -> do
        (_, mintBody) <- runAppBody app =<< testPost ["api", "machines", "builder", "key"]
          (A.encode (A.object []))
        token <- pendingTokenOf mintBody
        req <- testPut ["api", "machines", "builder"] (A.encode (A.object
          [ "auth" .= ("generate" :: T.Text)
          , "pending_key" .= token
          ]))
        (status, _) <- runAppBody app req
        status `shouldBe` 200
        doesFileExist (generatedKeyPath paths (rightMachine "builder")) `shouldReturn` True
        doesFileExist (pendingMachineKeyPath paths token) `shouldReturn` False

    it "classifies an ed25519 file, a junk file and refuses a path under the Seal home" $
      withKeygenVaultEnv Nothing Nothing $ \app paths _ -> do
        let outside = takeDirectory (spHome paths)
        createDirectoryIfMissing True outside
        let probe = outside </> "probe"
        _ <- readProcessWithExitCode "ssh-keygen"
          ["-t", "ed25519", "-N", "", "-f", probe, "-q"] ""
        classifyReq <- testPost ["api", "machines", "key", "classify"]
          (A.encode (A.object ["key" .= T.pack probe]))
        (cStatus, cBody) <- runAppBody app classifyReq
        cStatus `shouldBe` 200
        case A.decode cBody :: Maybe A.Value of
          Just (A.Object o) -> lookupK "key_algorithm" o `shouldBe` Just (A.String "ssh-ed25519")
          other -> expectationFailure ("expected object, got " <> show other)
        let junk = outside </> "junk"
        TIO.writeFile junk "not a key\n"
        junkReq <- testPost ["api", "machines", "key", "classify"]
          (A.encode (A.object ["key" .= T.pack junk]))
        (_, junkBody) <- runAppBody app junkReq
        case A.decode junkBody :: Maybe A.Value of
          Just (A.Object o) -> lookupK "key_algorithm" o `shouldBe` Just A.Null
          other -> expectationFailure ("expected object, got " <> show other)
        let secret = spHome paths </> "secret"
        TIO.writeFile secret "x\n"
        secretReq <- testPost ["api", "machines", "key", "classify"]
          (A.encode (A.object ["key" .= T.pack secret]))
        secretStatus <- runAppStatus app secretReq
        secretStatus `shouldBe` 400

    it "auth 'none' clears the stored key config-first, deleting only Seal-owned files and its passphrase" $
      withKeygenVaultEnv Nothing Nothing $ \app paths vault -> do
        createReq <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("clearable" :: T.Text)
          , "host" .= ("c.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "key" .= ("" :: T.Text)
          ]))
        (createStatus, createBody) <- runAppBody app createReq
        createStatus `shouldBe` 201
        let mn = rightMachine "clearable"
            keyfile = generatedKeyPath paths mn
        doesFileExist keyfile `shouldReturn` True
        case A.decode createBody :: Maybe A.Value of
          Just (A.Object o) -> lookupK "key" o `shouldBe` Just (A.String (T.pack keyfile))
          other -> expectationFailure ("expected object, got " <> show other)
        clearReq <- testPut ["api", "machines", "clearable"]
          (A.encode (A.object ["auth" .= ("none" :: T.Text)]))
        (clearStatus, clearBody) <- runAppBody app clearReq
        clearStatus `shouldBe` 200
        case A.decode clearBody :: Maybe A.Value of
          Just (A.Object o) -> lookupK "key" o `shouldBe` Just A.Null
          other -> expectationFailure ("expected object, got " <> show other)
        doesFileExist keyfile `shouldReturn` False
        doesFileExist (keyfile <> ".pub") `shouldReturn` False
        mh <- readIORef (vrHandleRef vault)
        case mh of
          Just vh -> vhGet vh (machinePassphraseVaultKey mn)
                       >>= \r -> r `shouldSatisfy` either (const True) (const False)
          Nothing -> expectationFailure "vault runtime unexpectedly empty"

    it "reports key_seal_owned and the algorithm for a stored Seal-generated ed25519 key" $
      withKeygenVaultEnv Nothing Nothing $ \app paths _ -> do
        let keyfile = generatedKeyPath paths (rightMachine "legacy")
        createDirectoryIfMissing True (takeDirectory keyfile)
        _ <- readProcessWithExitCode "ssh-keygen"
          ["-t", "ed25519", "-N", "", "-f", keyfile, "-q"] ""
        TIO.writeFile (spHome paths </> "machines.toml") (T.unlines
          [ "[machines.legacy]"
          , "host = \"legacy.example.com\""
          , "user = \"seal\""
          , "workspace = \"/srv/w\""
          , "key = \"" <> T.pack keyfile <> "\""
          ])
        let req = testRequest methodGet ["api", "machines", "legacy"]
        (status, body) <- runAppBody app req
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "key_algorithm" o `shouldBe` Just (A.String "ssh-ed25519")
            lookupK "key_seal_owned" o `shouldBe` Just (A.Bool True)
          other -> expectationFailure ("expected object, got " <> show other)

    it "saves a password under the machine's vault key without echoing it" $
      withMachineVaultEnv Nothing Nothing $ \app _paths vault -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("pw" :: T.Text)
          , "host" .= ("pw.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "auth" .= ("password" :: T.Text)
          , "password" .= ("hunter2" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 201
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "auth" o `shouldBe` Just (A.String "password")
            lookupK "password_set" o `shouldBe` Just (A.Bool True)
          other -> expectationFailure ("expected object, got " <> show other)
        T.pack (show body) `shouldSatisfy` (not . T.isInfixOf "hunter2")
        mh <- readIORef (vrHandleRef vault)
        case mh of
          Just vh -> vhGet vh (machinePasswordVaultKey (rightMachine "pw"))
                       `shouldReturn` Right "hunter2"
          Nothing -> expectationFailure "vault runtime unexpectedly empty"

    it "an empty password on a password machine keeps the stored one" $
      withMachineVaultEnv Nothing Nothing $ \app _paths vault -> do
        void (runAppStatus app =<< testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("pw" :: T.Text), "host" .= ("pw.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text), "workspace" .= ("/srv/w" :: T.Text)
          , "auth" .= ("password" :: T.Text), "password" .= ("hunter2" :: T.Text)
          ])))
        req <- testPut ["api", "machines", "pw"] (A.encode (A.object
          [ "workspace" .= ("/srv/w2" :: T.Text)
          , "auth" .= ("password" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 200
        mh <- readIORef (vrHandleRef vault)
        case mh of
          Just vh -> vhGet vh (machinePasswordVaultKey (rightMachine "pw"))
                       `shouldReturn` Right "hunter2"
          Nothing -> expectationFailure "vault runtime unexpectedly empty"

    it "a non-empty password replaces the stored one" $
      withMachineVaultEnv Nothing Nothing $ \app _paths vault -> do
        void (runAppStatus app =<< testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("pw" :: T.Text), "host" .= ("pw.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text), "workspace" .= ("/srv/w" :: T.Text)
          , "auth" .= ("password" :: T.Text), "password" .= ("hunter2" :: T.Text)
          ])))
        req <- testPut ["api", "machines", "pw"] (A.encode (A.object
          [ "auth" .= ("password" :: T.Text)
          , "password" .= ("newpass" :: T.Text) ]))
        status <- runAppStatus app req
        status `shouldBe` 200
        mh <- readIORef (vrHandleRef vault)
        case mh of
          Just vh -> vhGet vh (machinePasswordVaultKey (rightMachine "pw"))
                       `shouldReturn` Right "newpass"
          Nothing -> expectationFailure "vault runtime unexpectedly empty"

    it "switching away from password forgets it but the save succeeds" $
      withMachineVaultEnv Nothing Nothing $ \app _paths vault -> do
        void (runAppStatus app =<< testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("pw" :: T.Text), "host" .= ("pw.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text), "workspace" .= ("/srv/w" :: T.Text)
          , "auth" .= ("password" :: T.Text), "password" .= ("hunter2" :: T.Text)
          ])))
        req <- testPut ["api", "machines", "pw"] (A.encode (A.object
          [ "auth" .= ("key" :: T.Text) ]))
        status <- runAppStatus app req
        status `shouldBe` 200
        mh <- readIORef (vrHandleRef vault)
        case mh of
          Just vh -> vhGet vh (machinePasswordVaultKey (rightMachine "pw"))
                       >>= \r -> r `shouldSatisfy` either (const True) (const False)
          Nothing -> expectationFailure "vault runtime unexpectedly empty"

    it "refuses to save a password when the vault is closed" $
      withMachineVaultEnv Nothing Nothing $ \app _paths vault -> do
        writeIORef (vrHandleRef vault) Nothing
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("pw" :: T.Text), "host" .= ("pw.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text), "workspace" .= ("/srv/w" :: T.Text)
          , "auth" .= ("password" :: T.Text), "password" .= ("hunter2" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "deleting a password machine forgets its password" $
      withMachineVaultEnv Nothing Nothing $ \app _paths vault -> do
        void (runAppStatus app =<< testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("pw" :: T.Text), "host" .= ("pw.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text), "workspace" .= ("/srv/w" :: T.Text)
          , "auth" .= ("password" :: T.Text), "password" .= ("hunter2" :: T.Text)
          ])))
        status <- runAppStatus app =<< testDelete ["api", "machines", "pw"]
        status `shouldBe` 204
        mh <- readIORef (vrHandleRef vault)
        case mh of
          Just vh -> vhGet vh (machinePasswordVaultKey (rightMachine "pw"))
                       >>= \r -> r `shouldSatisfy` either (const True) (const False)
          Nothing -> expectationFailure "vault runtime unexpectedly empty"

    it "keeps the stored key for an auth-less PUT that does not send one" $
      withMachineVaultEnv (Just seedBuilder) Nothing $ \app _ _ -> do
        req <- testPut ["api", "machines", "builder"] (A.encode (A.object
          [ "user" .= ("other" :: T.Text) ]))
        (status, _) <- runAppBody app req
        status `shouldBe` 200

  -- ── PUT /api/machines/:name ──────────────────────────────────────────
  describe "PUT /api/machines/:name (WU-3)" $ do

    it "returns 200 with updated detail on happy path" $
      withMachineEnv (Just seedBuilder) $ \app -> do
        req <- testPut ["api", "machines", "builder"] (A.encode (A.object
          [ "host" .= ("new-host.example.com" :: T.Text)
          , "user" .= ("newuser" :: T.Text)
          , "port" .= (2222 :: Int)
          , "workspace" .= ("/srv/new-ws" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "host" o `shouldBe` Just (A.String "new-host.example.com")
            lookupK "user" o `shouldBe` Just (A.String "newuser")
            lookupK "workspace" o `shouldBe` Just (A.String "/srv/new-ws")
            case lookupK "port" o of
              Just (A.Number n) -> n `shouldBe` 2222
              other -> expectationFailure ("expected port, got " <> show other)
          other -> expectationFailure ("expected object, got " <> show other)

    it "partial patch: only sent fields change, others preserved" $
      withMachineEnv (Just seedBuilder) $ \app -> do
        req <- testPut ["api", "machines", "builder"] (A.encode (A.object
          [ "host" .= ("new-host.example.com" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "host" o `shouldBe` Just (A.String "new-host.example.com")
            lookupK "user" o `shouldBe` Just (A.String "seal")
            lookupK "workspace" o `shouldBe` Just (A.String "/srv/builder-ws")
            case lookupK "port" o of
              Just (A.Number n) -> n `shouldBe` 22
              other -> expectationFailure ("expected port, got " <> show other)
          other -> expectationFailure ("expected object, got " <> show other)

    it "identity preservation: PUT does not clobber mfcIdentity" $
      withMachineEnv (Just seedBuilderIdentity) $ \app -> do
        req <- testPut ["api", "machines", "builder"] (A.encode (A.object
          [ "host" .= ("new-host.example.com" :: T.Text)
          ]))
        (status, _body) <- runAppBody app req
        status `shouldBe` 200
        -- The response never exposes identity (it's a secret). We verify
        -- by checking the list endpoint still shows builder as selectable,
        -- which requires a valid resolved target. The key safety property
        -- is that the PUT succeeded and the machine remains usable.
        (_, listBody) <- runAppBody app
          (testRequest methodGet ["api", "machines"])
        case A.decode listBody :: Maybe A.Value of
          Just (A.Object o) -> case lookupK "machines" o of
            Just (A.Array xs) -> do
              let entries = [ e
                           | A.Object e <- V.toList xs
                           , Just (A.String "builder") <- [lookupK "name" e]
                           ]
              case entries of
                [e] -> lookupK "selectable" e `shouldBe` Just (A.Bool True)
                _   -> expectationFailure "expected exactly one builder entry"
            other -> expectationFailure ("expected machines array, got " <> show other)
          other -> expectationFailure ("expected object, got " <> show other)

    it "returns 404 for an unknown machine" $
      withMachineEnv Nothing $ \app -> do
        req <- testPut ["api", "machines", "nope"] (A.encode (A.object
          [ "host" .= ("new-host.example.com" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 404

    it "returns 400 for local" $
      withMachineEnv Nothing $ \app -> do
        req <- testPut ["api", "machines", "local"] (A.encode (A.object
          [ "host" .= ("new-host.example.com" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "returns 400 when patching host to a loopback address" $
      withMachineEnv (Just seedBuilder) $ \app -> do
        req <- testPut ["api", "machines", "builder"] (A.encode (A.object
          [ "host" .= ("127.0.0.1" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

  -- ── DELETE /api/machines/:name ───────────────────────────────────────
  describe "DELETE /api/machines/:name (WU-3)" $ do

    it "returns 204 on happy path and removes the machine" $
      withMachineEnv (Just seedBuilder) $ \app -> do
        req <- testDelete ["api", "machines", "builder"]
        status <- runAppStatus app req
        status `shouldBe` 204
        gStatus <- runAppStatus app
          (testRequest methodGet ["api", "machines", "builder"])
        gStatus `shouldBe` 404

    it "returns 204 idempotently for a non-existent machine" $
      withMachineEnv Nothing $ \app -> do
        req <- testDelete ["api", "machines", "nope"]
        status <- runAppStatus app req
        status `shouldBe` 204

    it "delete-clears-default: deleting the default clears mcDefault" $
      withMachineEnv (Just seedBuilderDefault) $ \app -> do
        (_, beforeBody) <- runAppBody app
          (testRequest methodGet ["api", "machines"])
        let defaultBefore = case A.decode beforeBody :: Maybe A.Value of
              Just (A.Object o) -> lookupK "default" o
              _ -> Nothing
        defaultBefore `shouldBe` Just (A.String "builder")
        delReq <- testDelete ["api", "machines", "builder"]
        _ <- runAppStatus app delReq
        (_, afterBody) <- runAppBody app
          (testRequest methodGet ["api", "machines"])
        let defaultAfter = case A.decode afterBody :: Maybe A.Value of
              Just (A.Object o) -> lookupK "default" o
              _ -> Nothing
        defaultAfter `shouldBe` Just A.Null

    it "returns 400 for local" $
      withMachineEnv Nothing $ \app -> do
        req <- testDelete ["api", "machines", "local"]
        status <- runAppStatus app req
        status `shouldBe` 400

  -- ── PUT /api/machines/default ────────────────────────────────────────
  describe "PUT /api/machines/default (WU-3)" $ do

    it "sets the default machine (200)" $
      withMachineEnv (Just seedBuilder) $ \app -> do
        req <- testPut ["api", "machines", "default"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "ok" o `shouldBe` Just (A.Bool True)
            lookupK "default" o `shouldBe` Just (A.String "builder")
          other -> expectationFailure ("expected object, got " <> show other)

    it "clears the default with null (200)" $
      withMachineEnv (Just seedBuilderDefault) $ \app -> do
        req <- testPut ["api", "machines", "default"] (A.encode (A.object
          [ "name" .= A.Null
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "ok" o `shouldBe` Just (A.Bool True)
            lookupK "default" o `shouldBe` Just A.Null
          other -> expectationFailure ("expected object, got " <> show other)

    it "sets local as the default (200)" $
      withMachineEnv Nothing $ \app -> do
        req <- testPut ["api", "machines", "default"] (A.encode (A.object
          [ "name" .= ("local" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "ok" o `shouldBe` Just (A.Bool True)
            lookupK "default" o `shouldBe` Just (A.String "local")
          other -> expectationFailure ("expected object, got " <> show other)

    it "returns 400 for an unknown machine" $
      withMachineEnv Nothing $ \app -> do
        req <- testPut ["api", "machines", "default"] (A.encode (A.object
          [ "name" .= ("nope" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "clears default when name is absent from body (200)" $
      withMachineEnv (Just seedBuilderDefault) $ \app -> do
        req <- testPut ["api", "machines", "default"] (A.encode (A.object
          [ "other" .= ("irrelevant" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> lookupK "default" o `shouldBe` Just A.Null
          other -> expectationFailure ("expected object, got " <> show other)
  where
    -- | Predicate: a transcript-entry Value is a SKILL_LOAD result entry
    -- (the frontend's ChatArea.tsx renders these as a collapsible
    -- tool-call box). The frontend's @transcriptToMessages@ parses the
    -- @payload@ field (the rewritten, frontend-facing shape) — NOT @raw@
    -- — so the test asserts the @payload@ carries @op.name = "SKILL_LOAD"@
    -- AND a @result@ object with a @body@ string. (Before the fix,
    -- @rewritePayload@ dropped @input@/@result@ from Request-direction
    -- harness entries, so @payload@ had only @op@ and the box never
    -- rendered even though @raw@ carried the full payload.)
    hasSkillLoadResult :: A.Value -> Bool
    hasSkillLoadResult v =
      case v of
        A.Object o ->
          case KeyMap.lookup (Key.fromText "payload") o of
            -- The payload is now a JSON object (not a string) in the
            -- reconstructed path, so we pattern-match directly.
            Just (A.Object ro) ->
              case ( KeyMap.lookup (Key.fromText "op") ro
                   , KeyMap.lookup (Key.fromText "result") ro ) of
                ( Just (A.Object op)
                 , Just (A.Object res)
                 ) ->
                  case KeyMap.lookup (Key.fromText "name") op of
                    Just (A.String n) -> (n == "SKILL_LOAD" || n == "SKILL_MANAGE") && KeyMap.member (Key.fromText "body") res
                    _ -> False
                _ -> False
            -- Legacy path: payload may still be a string (teLineToFrontend
            -- decodes it to an object, but defensively handle a string).
            Just (A.String payloadTxt) ->
              case A.decode (BL.fromStrict (TE.encodeUtf8 payloadTxt)) :: Maybe A.Value of
                Just (A.Object ro') ->
                  case ( KeyMap.lookup (Key.fromText "op") ro'
                       , KeyMap.lookup (Key.fromText "result") ro' ) of
                    ( Just (A.Object op)
                     , Just (A.Object res)
                     ) ->
                      case KeyMap.lookup (Key.fromText "name") op of
                        Just (A.String n) -> (n == "SKILL_LOAD" || n == "SKILL_MANAGE") && KeyMap.member (Key.fromText "body") res
                        _ -> False
                    _ -> False
                _ -> False
            _ -> False
        _ -> False

-- | A session whose conversation holds one 1000-byte tool result, at
-- entry "2", and the gateway app serving it.
withBigToolResult :: (Application -> T.Text -> T.Text -> IO a) -> IO a
withBigToolResult act =
  withSystemTempDirectory "seal-api" $ \stateDir -> do
    let paths = fakePaths { spState = stateDir }
        sidTxt = "20260701-120000-042"
        sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
        sdir = sessionDir paths sid
        big = T.pack (take 1000 (cycle ['a' .. 'z']))
        conv = [ Message User [CbText "read it"]
               , Message Assistant [CbToolUse (ToolCallId "call_0") (OpName "FILE_READ") (A.object [])]
               , Message User [CbToolResult (ToolCallId "call_0") [TrpText big] False]
               , Message Assistant [CbText "done"]
               ]
    createDirectoryIfMissing True sdir
    BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (mconcat [A.encode m <> "\n" | m <- conv]))
    deps <- mkDepsFor paths
    act (apiApp deps) sidTxt big

-- | The first part of an entry's first tool result.
toolResultPart :: A.Value -> Maybe (KeyMap.KeyMap A.Value)
toolResultPart e = do
  A.Object eo <- Just e
  A.Object po <- lookupK "payload" eo
  A.Array ms <- lookupK "messages" po
  A.Object mo <- listToMaybe (V.toList ms)
  A.Array bs <- lookupK "content" mo
  A.Object bo <- listToMaybe (V.toList bs)
  A.Array ps <- lookupK "content" bo
  A.Object part <- listToMaybe (V.toList ps)
  pure part

-- | An app whose default agent is read from and written to a real
-- config.toml under @tmp@, seeded with one empty def per id. Returns the
-- app and the config path.
defaultAgentApp :: FilePath -> [T.Text] -> IO (Application, FilePath)
defaultAgentApp tmp ids = do
  let cfgRoot = tmp </> "config"
      cfgPath = cfgRoot </> "config.toml"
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
  forM_ ids $ \t -> case mkAgentDefId t of
    Right aid -> adbUpdate adb (AgentDef aid t "" (ModelId "") Nothing AllowAll Nothing Nothing Nothing Nothing now now (mkSystemSessionId "manual"))
    Left e -> expectationFailure (T.unpack e)
  let paths = fakePaths { spState = tmp, spConfig = cfgRoot }
      sr = SessionRuntime { srPaths = paths, srConfigPath = cfgPath, srActive = activeRef }
      deps = ApiDeps
        { adSessionRuntime = sr
        , adTabsHandle = tabsH
        , adHarnessRegistry = reg
        , adAdoptConsent = Just CcWeb
        , adAgentDefs = adb
        , adSkills = bSkills backends
        , adProviders = pure knownProviders
        , adOllamaReadiness = noOllamaReadiness
        , adUiState = uiState
        , adSend = Nothing
        , adDefaultAgent = do
            c <- loadRuntimeConfig cfgPath
            pure (case c of Right cfg -> rcDefaultAgent cfg; Left _ -> Nothing)
        , adBroker = Nothing
        , adTabCloseNotifier = noTabCloseNotifier
        , adRepoRegistry = fakeRepoRegistryHandle
        , adAgentRegistry = fakeAgentRegH
        , adConfigRepo = openConfigRepo "/tmp/nonexistent-seal-test"
        , adVault = fakeLockedVaultRuntime
        , adCanonicalOrigin = Nothing
        , adSetup = stubSetupDeps
        , adPaths = fakePaths
        , adWsHealth = pure (StreamHealth "up" 8081)
        , adAbortReg = testAbortReg
        , adCronStore = stubCronStore
        , adFileExplorer = mkFailClosedFileExplorer
        , adFileExplorerEnabled = False
        , adDownloadPromptBytes = 268435456
        , adDownloadChunkBytes = 4194304
        , adMediaPreviewBytes = 33554432
        , adDownloadAllowBlocked = False
        , adHttpManager = Nothing
        , adIconCache = Nothing
        , adHealth = Nothing
        , adPartCache = Nothing
        , adSecurityConfig = defaultSecurityConfig
        , adMkSessionExec = Nothing
        }
  pure (apiApp deps, cfgPath)
