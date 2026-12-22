{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiSendSpec (spec) where

import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Maybe (mapMaybe)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Vector qualified as V
import Network.HTTP.Client (defaultManagerSettings, newManager)
import Network.HTTP.Types (methodGet)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Seal.Agent.Def.Backend (noneBackend)
import Seal.Channel.Cli (Backends (..), newBackends)
import Seal.Command.Provider (ProviderRuntime (..))
import Seal.Command.Spec (mkRegistry)
import Seal.Command.Skill (skillCommandSpec)
import Seal.Config.Paths (SealPaths (..), sessionContextTruncationPromptedPath, sessionDir)
import Seal.Config.Security (defaultSecurityConfig)
import Seal.Core.Types (ModelId (..), SessionId, mkSessionId)
import Seal.Gateway.API
import Seal.Gateway.Setup (stubSetupDeps)
import Seal.Gateway.Attachments (newAttachmentStore)
import Seal.Gateway.Send (SendDeps (..), SendOutcome (..), sendOutcomeJson, webCallDispatcher, mkWebTurnDeps, newSessionWakeMutex)
import Seal.Gateway.Stream (StreamHealth (..))
import Seal.Git.Repo (ensureConfigRepo, openConfigRepo)
import Seal.Harness.Registry (newHarnessRegistry)
import Seal.Harness.Tmux (mkRealTmuxRunner)
import Seal.Handles.AskReply (newApprovalCache, newAskReplyStore)
import Seal.Ingest (emptyChain)
import Seal.Providers.Class (ContentBlock (..), SomeProvider (..), CompletionResponse (..), StopReason (..), Usage (..))
import Seal.Providers.Registry (knownProviders)
import Seal.Security.Adoption (ConsentChannel (..))
import Seal.Security.Policy qualified as Policy (AutonomyLevel (Full))
import Seal.Session.ExecCache (newSessionExecCache)
import Seal.Security.Vault (VaultHandle (..))
import Seal.TestHelpers.FakeVault (fakeLockedVaultRuntime)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (SessionRuntime (..), claimContextTruncationPrompt, saveSessionMeta)
import Seal.TestHelpers.ApiTestHarness (noOllamaReadiness)
import Seal.Session.Lock (newSessionLocks, newReplyRegistry, replySubscribe)
import Seal.Tools.Exec.FileExplorer (mkFailClosedFileExplorer)
import qualified Seal.Skills.Backend as Skill (noneBackend)
import Seal.Handles.Channel (ChannelHandle (..))
import Seal.Command.Tab (noTabCloseNotifier)
import Seal.Tabs (newTabsHandle)
import Seal.Vault.Commands (VaultRuntime (..))
import Seal.Web.UiState (newUiStateHandle)
import Seal.Logging.Logger (testSealLogger)
import Seal.Memory.Embedding (nullEmbeddingBackend)
import Seal.Gateway.ApiFixtures

-- | Mark a fixture session as already asked the truncation prompt (keeps
-- unrelated llama3.2 turns from blocking on the 2-minute prompt timeout).
markTruncationPrompted :: SealPaths -> SessionId -> IO ()
markTruncationPrompted paths sid = do
  _ <- claimContextTruncationPrompt paths sid
  exists <- doesFileExist (sessionContextTruncationPromptedPath paths sid)
  if exists then pure () else error ("markTruncationPrompted: marker missing for " <> show sid)

spec :: Spec
spec = do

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
    , adSecurityConfig = pure (Right defaultSecurityConfig)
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
    , adSecurityConfig = pure (Right defaultSecurityConfig)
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
          -- Existing test: mark the session as already asked so llama3.2's
          -- per-turn truncation does not block on the new prompt.
          case mkSessionId sidTxt of
            Left _ -> expectationFailure "tabs/new returned an invalid session id"
            Right sid' -> markTruncationPrompted paths sid'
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
            , adSecurityConfig = pure (Right defaultSecurityConfig)
            , adMkSessionExec = Nothing
            , adAgentRegistry    = fakeAgentRegH
            }
          app = apiApp deps
      -- Persist the session so handleSend's loadSessionMeta finds it.
      saveSessionMeta paths meta0
      markTruncationPrompted paths (smId meta0)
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
      markTruncationPrompted paths requestSid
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
    , adSecurityConfig = pure (Right defaultSecurityConfig)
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
      markTruncationPrompted paths activeSid
      markTruncationPrompted paths requestSid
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
    , adSecurityConfig = pure (Right defaultSecurityConfig)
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
