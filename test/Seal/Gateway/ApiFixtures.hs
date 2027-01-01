{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE PatternSynonyms #-}
module Seal.Gateway.ApiFixtures
  ( testAbortReg
  , testRepeatReg
  , ScriptProvider (..)
  , fakeAgentRegH
  , fakePaths
  , stubHandle
  , fakeMeta
  , bodyCode
  , bodyError
  , bodyField
  , lookupK
  , isJustArray
  , testRequest
  , testRequestWithQuery
  , testPost
  , testPut
  , testDelete
  , testWithBody
  , runAppStatus
  , userConvLine
  , runAppBody
  , runAppBodyHeaders
  , respStatusBody
  , mkCaptureScribe
  , withCaptureGlobalLogger
  , mkDepsFor
  , withRebindNewEnv
  , zoeIdForTest
  , zoeDef
  , decodedObject
  , sidFromRebindResponse
  , readSessionMeta
  , menuSpec
  , mkDepsWithHealth
  , healthField
  , postSessionNewIn
  , postSessionNewMeta
  , withMachineSessionEnv
  , machineOfNewSession
  , mkFakeRepoRegistryHandle
  , mkProviderTestDeps
  , fakeRepoRegistryHandle
  , mkCorruptRepoRegistryHandle
  , waitForPoll
  , stubCronStore
  , withChangeCapture
  , replyObject
  , textAt
  , detailsOf
  , withListsCapture
  , markMeta
  , markOf
  , withBigToolResult
  , toolResultPart
  , defaultAgentApp
  ) where

import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Concurrent (threadDelay)
import Control.Monad (forM_)
import Data.Foldable (toList)
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Builder qualified as BSB
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.Maybe (listToMaybe)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time (UTCTime(..), fromGregorian)
import Data.Vector qualified as V
import Network.HTTP.Types (Header, methodDelete, methodGet, methodPost, methodPut, statusCode)
import Network.Wai
  ( Application, Request, defaultRequest, pathInfo, requestMethod, responseStatus
  , queryString, setRequestBodyChunks )
import Network.Wai.Internal (Response (..), ResponseReceived (..))
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.IO.Unsafe (unsafePerformIO)
import Test.Hspec
import Seal.Agent.Def.Backend (AgentDefBackend, noneBackend, adbUpdate)
import Seal.Agent.Def.Types (AgentDef (..), AgentDefId, mkAgentDefId)
import Seal.Channel.Cli (Backends (..), newBackends)
import Seal.Command.Spec (Availability (..), CommandGroup (..), CommandName (..), CommandSpec (..), commandAction)
import Seal.Config.File (RuntimeConfig (..), loadRuntimeConfig, saveRuntimeConfig)
import Seal.Config.Paths (SealPaths (..), sessionDir, sessionMetaPath, sshAgentsDir)
import Seal.Config.Machines (machineNameText)
import Seal.Config.Security (defaultSecurityConfig)
import Seal.Core.AllowList (AllowList (..))
import Seal.Core.Types
  ( ModelId (..), SessionId, mkSystemSessionId, mkSessionId, sessionIdText
  , ToolCallId (..), OpName (..) )
import Seal.Gateway.API
import Seal.Gateway.Setup (stubSetupDeps)
import Seal.Gateway.Stream (StreamHealth (..))
import Seal.Gateway.StreamBroker (newStreamBroker, subscribe)
import Seal.Gateway.Types.Stream (BrokerEvent (..), ChangedArea (..))
import Seal.Git.Repo (ensureConfigRepo, openConfigRepo)
import Seal.Cron.Store (CronStore (..))
import Seal.Harness.Registry (newHarnessRegistry)
import Seal.Providers.Class (ContentBlock (..), pattern Message, Role (..), ToolResultPart (..), Provider (..), CompletionResponse (..), StopReason (..), Usage (..))
import Seal.Providers.Registry (knownProviders)
import Seal.Security.Adoption (ConsentChannel (..))
import Seal.TestHelpers.FakeVault (fakeLockedVaultRuntime)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (SessionRuntime (..))
import Seal.TestHelpers.ApiTestHarness (noOllamaReadiness)
import Options.Applicative (info)
import Seal.Tools.Exec.Abort (SessionAbortRegistry, newSessionAbortRegistry)
import Seal.Tools.Exec.FileExplorer (mkFailClosedFileExplorer)
import Seal.ISA.RepeatDetect (SessionRepeatRegistry, newSessionRepeatRegistry)
import qualified Seal.Skills.Backend as Skill (noneBackend)
import Seal.SourceControl.Registry (RepoRegistryHandle (..))
import Seal.SourceControl.AgentRegistry (AgentRegistryHandle, mkAgentRegistryHandle)
import Seal.Handles.Channel (ChannelHandle (..), Deferral (..))
import Seal.Command.Tab (noTabCloseNotifier)
import Seal.Tabs (newTabsHandle)
import Seal.Util.StrictIO (decodeFileStrict)
import Seal.Vault.Commands (VaultRuntime (..))
import Seal.Web.UiState (newUiStateHandle)
import Katip (Severity (..), Scribe (..), Verbosity (V2), jsonFormat, permitItem)
import Seal.Logging.Global (setGlobalLogger, unsetGlobalLogger)
import Seal.Logging.Logger (closeSealLogger, newSealLoggerWithScribe)
import Seal.Memory.Embedding (nullEmbeddingBackend)

testAbortReg :: SessionAbortRegistry
testAbortReg = unsafePerformIO newSessionAbortRegistry
{-# NOINLINE testAbortReg #-}

testRepeatReg :: SessionRepeatRegistry
testRepeatReg = unsafePerformIO newSessionRepeatRegistry
{-# NOINLINE testRepeatReg #-}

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

fakePaths :: SealPaths
fakePaths = SealPaths
  { spHome = "", spState = "", spConfig = "", spKeys = "" , spCache = ""}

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

bodyCode :: BL.ByteString -> Maybe T.Text
bodyCode = bodyField "code"

bodyError :: BL.ByteString -> Maybe T.Text
bodyError = bodyField "error"

bodyField :: T.Text -> BL.ByteString -> Maybe T.Text
bodyField k body = case A.decode body of
  Just (A.Object o) | Just (A.String t) <- lookupK k o -> Just t
  _ -> Nothing

lookupK :: T.Text -> KeyMap.KeyMap A.Value -> Maybe A.Value
lookupK key = KeyMap.lookup (Key.fromText key)

isJustArray :: Maybe A.Value -> Bool
isJustArray (Just (A.Array _)) = True
isJustArray _                  = False

testRequest :: BC.ByteString -> [T.Text] -> Request
testRequest mth path = defaultRequest
  { requestMethod = mth
  , pathInfo = path
  }

testRequestWithQuery :: [T.Text] -> [(BC.ByteString, Maybe BC.ByteString)] -> Request
testRequestWithQuery path qs = defaultRequest
  { requestMethod = methodGet
  , pathInfo = path
  , queryString = qs
  }

testPost :: [T.Text] -> BL.ByteString -> IO Request
testPost = testWithBody methodPost

testPut :: [T.Text] -> BL.ByteString -> IO Request
testPut = testWithBody methodPut

testDelete :: [T.Text] -> IO Request
testDelete path = pure (defaultRequest { requestMethod = methodDelete, pathInfo = path })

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

runAppStatus :: Application -> Request -> IO Int
runAppStatus app req = do
  mv <- newEmptyMVar
  _rr <- app req (\resp -> putMVar mv (statusCode (responseStatus resp)) >> pure ResponseReceived)
  takeMVar mv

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

respStatusBody :: Response -> (Int, BL.ByteString)
respStatusBody resp =
  ( statusCode (responseStatus resp)
  , case resp of
      ResponseBuilder _ _ b -> BSB.toLazyByteString b
      _                     -> BL.fromStrict BC.empty
  )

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

zoeIdForTest :: AgentDefId
zoeIdForTest = case mkAgentDefId "zoe" of
  Right x -> x
  Left _  -> error "zoe id"

zoeDef :: AgentDef
zoeDef = AgentDef zoeIdForTest "zoe" "" (ModelId "") Nothing AllowAll
           Nothing Nothing Nothing Nothing now now (mkSystemSessionId "manual")
  where
    now = UTCTime (fromGregorian 2026 7 1) 0

decodedObject :: BL.ByteString -> IO (KeyMap.KeyMap A.Value)
decodedObject body = case A.decode body :: Maybe A.Value of
  Just (A.Object o) -> pure o
  other             -> error ("expected a JSON object, got: " <> show other)

sidFromRebindResponse :: BL.ByteString -> IO SessionId
sidFromRebindResponse body = do
  o <- decodedObject body
  case lookupK "session_id" o of
    Just (A.String s) -> case mkSessionId s of
      Right sid -> pure sid
      Left e    -> error ("invalid session_id in response: " <> T.unpack e)
    other -> error ("expected a session_id string, got: " <> show other)

readSessionMeta :: SealPaths -> SessionId -> IO SessionMeta
readSessionMeta paths sid = do
  mMeta <- decodeFileStrict (sessionMetaPath paths sid)
  case mMeta of
    Just m  -> pure m
    Nothing -> error ("expected session.json on disk for " <> T.unpack (sessionIdText sid))

menuSpec :: T.Text -> T.Text -> CommandSpec
menuSpec nm syn = CommandSpec
  { csName         = CommandName nm
  , csAliases      = [CommandName (nm <> "-alias")]
  , csGroup        = GroupGeneral
  , csSynopsis     = syn
  , csParserInfo   = info (pure (commandAction (\_ -> pure ()))) mempty
  , csAvailability = AlwaysAvailable
  }

mkDepsWithHealth :: SealPaths -> StreamHealth -> IO ApiDeps
mkDepsWithHealth paths health = do
  deps <- mkDepsFor paths
  pure deps { adWsHealth = pure health }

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

mkFakeRepoRegistryHandle :: IO RepoRegistryHandle
mkFakeRepoRegistryHandle = pure fakeRepoRegistryHandle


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


fakeRepoRegistryHandle :: RepoRegistryHandle
fakeRepoRegistryHandle = RepoRegistryHandle
  { rrhList   = pure (Right [])
  , rrhMutate = \_ -> pure (Right ())
  }

mkCorruptRepoRegistryHandle :: IO RepoRegistryHandle
mkCorruptRepoRegistryHandle = pure RepoRegistryHandle
  { rrhList   = pure (Left "corrupt repos.toml: parse error")
  , rrhMutate = \_ -> pure (Right ())
  }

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

withChangeCapture :: ApiDeps -> IO (ApiDeps, IO [ChangedArea])
withChangeCapture deps = do
  broker <- newStreamBroker 10
  ref <- newIORef []
  let sid = case mkSessionId "changes" of Right s -> s; Left _ -> error "sid"
  _ <- subscribe broker sid (\case BeChanged a -> modifyIORef' ref (a :); _ -> pure ()) (pure ())
  pure (deps { adBroker = Just broker }, reverse <$> readIORef ref)


replyObject :: BL.ByteString -> KeyMap.KeyMap A.Value
replyObject b = case A.decode b of
  Just (A.Object o) -> o
  _ -> KeyMap.empty

textAt :: T.Text -> KeyMap.KeyMap A.Value -> Maybe T.Text
textAt k o = case lookupK k o of
  Just (A.String t) -> Just t
  _ -> Nothing

detailsOf :: BL.ByteString -> KeyMap.KeyMap A.Value
detailsOf b = case lookupK "details" (replyObject b) of
  Just (A.Object o) -> o
  _ -> KeyMap.empty

withListsCapture :: ApiDeps -> IO (ApiDeps, IO Int)
withListsCapture deps = do
  broker <- newStreamBroker 10
  ref <- newIORef (0 :: Int)
  let sid = case mkSessionId "lists-capture" of Right s -> s; Left _ -> error "sid"
  _ <- subscribe broker sid (\case BeListsSnapshot _ -> modifyIORef' ref (+ 1); _ -> pure ()) (pure ())
  pure (deps { adBroker = Just broker }, readIORef ref)

markMeta :: SessionId -> SessionMeta
markMeta s = SessionMeta s "anthropic" "claude-sonnet-4" "web"
  Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing Nothing
  (UTCTime (fromGregorian 2026 7 1) 0) (UTCTime (fromGregorian 2026 7 1) 0) False False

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
        , adPreviewOrigin = Nothing
        , adDownloadPromptBytes = 268435456
        , adDownloadChunkBytes = 4194304
        , adMediaPreviewBytes = 33554432
        , adDownloadAllowBlocked = False
        , adHttpManager = Nothing
        , adIconCache = Nothing
        , adHealth = Nothing
        , adPartCache = Nothing
        , adSecurityConfig = pure (Right defaultSecurityConfig)
        , adMkSessionExec = Nothing
        }
  pure (apiApp deps, cfgPath)
