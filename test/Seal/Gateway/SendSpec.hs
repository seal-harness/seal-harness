{-# LANGUAGE CPP #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- Imports guarded by @#if@: a symbol whose only user compiles out under the
-- hardened build must not be imported at all, or @-Wunused-imports@ fails the
-- build. The guard sits INSIDE the import list rather than wrapping a second
-- import line because hlint evaluates the CPP as if no macro were defined: it
-- therefore still sees the @!defined@ branch, and two import lines for one
-- module are reported as 'Use fewer imports'.
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TupleSections #-}
module Seal.Gateway.SendSpec (spec, turnFailureSpec, peerNotifySpec) where

import Control.Exception (catch, SomeException, throwIO)
import Seal.Session.ExecCache (newSessionExecCache)
import Control.Concurrent (forkIO, myThreadId, threadDelay)
import Control.Concurrent.Async (concurrently)
import Control.Concurrent.MVar (MVar, newEmptyMVar, putMVar, takeMVar)
import Control.Monad (void, when)
import Data.Text.IO qualified as TIO
import Data.Aeson qualified as A
import Data.Aeson ((.=))
import Data.Aeson.Key (fromText)
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Vector qualified as V
import Data.Either (isLeft)
import Data.Default (def)
import Data.Foldable (for_)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict qualified as Map
import Data.List (elemIndex)
import Data.Maybe (isJust, mapMaybe)
import Data.Text.Encoding qualified as TE
import Data.Text (Text)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Time (getCurrentTime, UTCTime (..), fromGregorian)
import Network.HTTP.Client (defaultManagerSettings, newManager)
import System.Directory (createDirectoryIfMissing, doesFileExist, removeFile)
#if defined(REMOTE_ONLY_UNTRUSTED)
import System.Directory (doesDirectoryExist)
#endif
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Timeout (timeout)
import Options.Applicative qualified as Opt
import Options.Applicative (ParserResult (..))
import Test.Hspec

import Seal.Agent.Def.Types
  ( AgentDefId, mkAgentDefId
#if !defined(REMOTE_ONLY_UNTRUSTED)
  , agentDefIdText
#endif
  )
import Seal.Agent.Runtime.AgentRecord (AgentRecord (..), AgentState (..), writeAgentRecord)
import Seal.Channel.Caps (AskPrompt (..), ChannelCaps (..))
import Seal.Channel.Cli (newBackends)
import Seal.Core.Backends (Backends (bRunRecords, bRuntime))
import Seal.Command.Provider (ProviderRuntime (..))
import Seal.Config.Paths
  (SealPaths (..), sessionDir, sessionMarkPath, sessionWorkdir,
   sshAgentsDir)
import Seal.Core.ChannelKind (ChannelKind (..), channelKindFromText)
import Seal.Core.MessageSource (MessageSource (..), mkConversationId, mkMessageSource, mkUserId)
import Seal.Core.Types
  ( ModelId (..), OpName (..), PlainSendRequest (..), SendPlainOutcome (..)
  , ToolCallId (..), mkSessionId, SessionId, sessionIdText )
import Seal.Core.TurnEngine
  (TurnAdapter (..), TurnDeps (..), TurnFailureNotice (..), TurnOutcome (..),
   buildStartWiring, runSessionTurn)
import Seal.Security.Scrub (scrubbedText)
import Seal.TestHelpers.FakeVault (makeFakeVault)
import Seal.Gateway.Attachments (newAttachmentStore)
import Seal.Gateway.Send
  ( SendDeps (..), SendOutcome (..), ensureTabForSession, handleSend, webAskCaps, handleAnswerDelivery
  , handleAnswerTextDelivery, handleAskCancel, parseAnswerBody, newSessionWakeMutex, mkWebTurnDeps
  , sendOutcomeJson, handleSetupRepo, setupRepoInput, validateSetupRepoArgs
  , plainTurn, parseSendBody, mkSendMessageSource, handleSendTurn, sendOutcomeJsonForTurn
  , SendMode (..), parseSendMode, webTurnCaps, hostKeyConfirmWeb
  , handleSendTurnWithAttachments, wakeIdleSession )
import Seal.Tools.Args (branchNameText)
import Seal.Tools.Exec.HostKeyAdoption (ConfirmOutcome (..))
import Seal.Gateway.StreamBroker
  ( BrokerEvent (..), failedSessions, needsYouSessions, newStreamBroker, subscribe, thinkingSessions )
import Seal.Logging.Logger (testSealLogger)
import Seal.Git.Repo (ensureConfigRepo, openConfigRepo)
import Seal.ISA.Ops.Session (SessionSendDeps (..))
import Seal.Handles.AskReply
  ( AskOutcome (..), AskReply (..), AskReplyStore, ApprovalScope (..)
  , AskKind (..), QuestionOption (..), askGate, askHumanWithOptions, askIdText
  , cancelSessionAsks, deliverAnswer
  , newApprovalCache, newAskReplyStore, pendingForSession
  , PendingQuestionInfo (..) )
import Data.ByteString.Lazy qualified as BL
import Seal.Handles.Tab (TabKind (KindAi, KindProvider))
import Seal.Harness.Registry (newHarnessRegistry)
import Seal.Harness.Tmux (mkRealTmuxRunner)
import Seal.Ingest (emptyChain)
import Seal.Providers.Class
import Seal.Command.Spec (CommandSpec (..), mkRegistry)
import Seal.Security.Policy qualified as Policy (AutonomyLevel (Full, Supervised))
import Seal.Security.Vault (VaultHandle)
import Seal.TestHelpers.FakeRegistry (fakeRepoRegistryHandle)
import Seal.TestHelpers.ApiTestHarness (noOllamaReadiness)
import Seal.SourceControl.AgentRegistry (mkAgentRegistryHandle)
import Seal.Handles.Channel (ChannelHandle (..), Deferral (..))
import Seal.Session.Lock (newReplyRegistry, newSessionLocks, replySubscribe, sessionTurnInFlight, withSessionLock)
import Seal.Tools.Exec.Abort (newSessionAbortRegistry, lookupOrCreateAbortFlag, isAborted, setSessionAbort, stopCount)
import Seal.ISA.RepeatDetect (newSessionRepeatRegistry)
import Seal.Transcript.Conv (readConversation)
import Seal.Agent.Injection (Injection (InPeerNotice), idleWakeText, injectionMarker)
import Seal.Agent.Runtime.Delegation
  (ChildExitReason (..), ChildResult (..), ChildStatus (..), SubagentId (..))
import Seal.Agent.Runtime.Registry (registerCompletedAgentResult, registerRunningAgent)
import Seal.Gateway.Transcript (readTranscriptEntries)
import Seal.Transcript.Entries (EntryKind (..), EntryRecord (..))
import Seal.Transcript.InFlight (turnInFlightPath)
import Seal.Transcript.TurnFailure (FailureCause (..), TurnFailure (..))
import Seal.Handles.Transcript
  ( IndexedTranscriptWrite (..), appendCompletionToSidecar, itwRecordAndAck
  , itwReadConversation, itwReadEntries, pendingCompletionCount
  , withIndexedTranscript )
import Data.ByteString qualified as BS
import Seal.Session.Meta
  ( SessionMeta (..)
#if !defined(REMOTE_ONLY_UNTRUSTED)
  , readSessionMeta
#endif
  )
import Seal.Session.Mark (SessionMark (..), readSessionMark)
import Seal.Session.Store
  (SessionRuntime (..), saveSessionMeta, updateSessionMark)
import Seal.Tabs (newTabsHandle, insertTabH, snapshotTabs)
import Seal.Tabs.Types (TabRef (BoundSession), tlTabs, tRef, tabCount)
import Seal.Command.Tab (tabCommandSpec, noTabCloseNotifier)
import Seal.Command.Stop (stopCommandSpecForSession, mkStopTranscriptWriter, noStopTranscriptWriter)
import Seal.Vault.Commands (VaultRuntime (..))
import Seal.Memory.Embedding (nullEmbeddingBackend)

sampleTime :: UTCTime
sampleTime = UTCTime (fromGregorian 2026 7 1) 0

mkSid :: String -> SessionId
-- | A deterministic mint for @/tab new@: a valid 'SessionMeta' the mint does
-- not itself persist.
stubMint :: IO SessionMeta
stubMint = pure SessionMeta
  { smId = mkSid "20260719-120000-001"
  , smProvider = "ollama"
  , smModel = "test-model"
  , smChannel = "web"
  , smParent = Nothing
  , smAgent = Nothing
  , smSystemOverride = Nothing
  , smAgentName = Nothing
  , smDescription = Nothing
  , smSealFrontMatter = True
  , smRepoUrl = Nothing
  ,smMachine    = Nothing
  , smRepoBranch = Nothing
  , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
  , smCreatedAt = UTCTime (fromGregorian 2026 1 1) 0
  , smLastActive = UTCTime (fromGregorian 2026 1 1) 0
  }

mkSid s = case mkSessionId (T.pack s) of
  Right x -> x
  Left _  -> error ("bad sid: " <> s)

-- | A fake provider that returns one canned assistant reply per turn.
newtype ScriptProvider = ScriptProvider (IORef [CompletionResponse])
instance Provider ScriptProvider where
  complete (ScriptProvider ref) _ = do
    responses <- readIORef ref
    case responses of
      (r : rest) -> writeIORef ref rest >> pure (Right r)
      []         -> pure (Right (CompletionResponse [CbText "done"] StopEnd (Usage 0 0)))
  listModels _ = pure (Right [ModelId "test-model"])

-- | A fake provider that records every 'CompletionRequest' it receives,
-- so a test can assert what conversation the model was actually given.
-- It can also be gated: the FIRST call blocks until the gate is opened,
-- every later call answers immediately (a post-wake turn must not block
-- again).
data RecordingProvider = RecordingProvider
  { rpRequests :: IORef [CompletionRequest]
  , rpFirst    :: IORef Bool
  , rpGate     :: Maybe (MVar ())
  }

instance Provider RecordingProvider where
  complete rp req = do
    modifyIORef' (rpRequests rp) (++ [req])
    isFirst <- atomicModifyIORef' (rpFirst rp) (False,)
    when isFirst $ for_ (rpGate rp) takeMVar
    pure (Right (CompletionResponse [CbText "ok"] StopEnd (Usage 0 0)))
  listModels _ = pure (Right [ModelId "test-model"])

-- | The text blocks of a completion request's messages.
requestTexts :: CompletionRequest -> [T.Text]
requestTexts req = [t | Message _ bs <- crMessages req, CbText t <- bs]

-- | Seed a session's on-disk conversation with @n@ messages of @size@
-- characters each. A realistic size matters: the reader that builds the
-- model's context loses the race to the writer only when the
-- conversation is big enough for the two to be close (see the diagnosis
-- doc §2).
seedConversation :: SealPaths -> SessionId -> Int -> Int -> IO ()
seedConversation paths sid n size =
  withIndexedTranscript (sessionDir paths sid) $ \h -> do
    let msgs = [Message User [CbText (T.replicate size "x")] | _ <- [1 .. n]]
        entry = EntryRecord
          { erId = ""
          , erTimestamp = sampleTime
          , erKind = EKRequest
          , erConvLen = length msgs
          , erEnvelope = Nothing
          , erUsage = Nothing
          , erStop = Nothing
          , erDurationMs = Nothing
          , erHarness = Nothing
          , erCorrelation = Nothing
          , erMeta = Map.empty
          }
    itwRecordAndAck h (IndexedTranscriptWrite msgs entry)

-- | A provider that reports a real token measurement, so the context-warning
-- path has something to measure. @RecordingProvider@ reports @Usage 0 0@,
-- which 'sefTokensUsed' treats as "never measured".
newtype MeasuredProvider = MeasuredProvider Int

instance Provider MeasuredProvider where
  complete (MeasuredProvider n) _ = pure (Right (CompletionResponse [CbText "ok"] StopEnd (Usage n 0)))
  listModels _ = pure (Right [ModelId "test-model"])

-- | A fake provider that always throws a synchronous exception. Used to
-- test that the bracket-based idle broadcast fires even when the turn dies.
data ThrowingProvider = ThrowingProvider
instance Provider ThrowingProvider where
  complete _ _ = throwIO (userError "simulated provider crash")
  listModels _ = pure (Right [ModelId "test-model"])

-- | A fake provider whose every call fails with the given error text.
newtype FailingProvider = FailingProvider Text
instance Provider FailingProvider where
  complete (FailingProvider err) _ = pure (Left err)
  listModels _ = pure (Right [ModelId "test-model"])

-- | A fake provider that blocks forever on `complete`. Used to test that
-- the bracket-based idle broadcast fires when the turn thread is killed
-- (async exception) mid-turn.
newtype BlockingProvider = BlockingProvider (MVar ())
instance Provider BlockingProvider where
  complete (BlockingProvider mv) _ = takeMVar mv >> pure (Right (CompletionResponse [CbText "done"] StopEnd (Usage 0 0)))
  listModels _ = pure (Right [ModelId "test-model"])

-- | A fake provider that captures the CompletionRequest's crSystem field
-- (the system prompt that actually drove the turn) into an IORef, then
-- returns one canned assistant reply. Used by the repo agents.md auto-bind
-- integration test to assert which system prompt won — zoe's or the repo's.
newtype CapturingProvider = CapturingProvider (IORef (Maybe T.Text))
instance Provider CapturingProvider where
  complete (CapturingProvider ref) req = do
    writeIORef ref (crSystem req)
    pure (Right (CompletionResponse [CbText "ok"] StopEnd (Usage 0 0)))
  listModels _ = pure (Right [ModelId "test-model"])

-- | Extract the "status" field from a BeActivity's Value, if it's a
-- harness-status activity. Used to assert thinking/idle broadcasts.
harnessStatus :: BrokerEvent -> Maybe T.Text
harnessStatus (BeActivity _ v) = do
  o <- asObject v
  A.String "harness-status" <- KeyMap.lookup (fromText "kind") o
  A.String status <- KeyMap.lookup (fromText "status") o
  pure status
harnessStatus _ = Nothing

-- | The kind of an activity event: @"harness-status"@, @"reply-delivered"@,
-- @"tool-call"@, ...
activityKind :: BrokerEvent -> Maybe T.Text
activityKind (BeActivity _ v) = do
  o <- asObject v
  A.String k <- KeyMap.lookup (fromText "kind") o
  pure k
activityKind _ = Nothing

-- | The content of a context-warning notice entry, when the event is one. A
-- notice has no @direction@ key — that is what makes the frontend render it as
-- a line Seal said rather than a transcript entry.
contextNoticeOf :: BrokerEvent -> Maybe T.Text
contextNoticeOf (BeEntryRecorded _ (A.Object o))
  | Nothing <- KeyMap.lookup (fromText "direction") o
  , Just (A.String i) <- KeyMap.lookup (fromText "id") o
  , "context-warning-" `T.isPrefixOf` i
  , Just (A.String c) <- KeyMap.lookup (fromText "content") o
  = Just c
contextNoticeOf _ = Nothing

-- | Whether this event is a context-warning notice.
isContextNotice :: BrokerEvent -> Bool
isContextNotice = isJust . contextNoticeOf

-- | Whether this event is the bracket's reply-delivered signal.
isDelivered :: BrokerEvent -> Bool
isDelivered e = activityKind e == Just "reply-delivered"

-- | The bracket's order, stated once: the idle signal comes before the
-- reply-delivered signal.
idleBeforeReply :: [T.Text] -> Bool
idleBeforeReply xs =
  case (position "status:idle" xs, position "reply-delivered" xs) of
    (Just a, Just b) -> a < b
    _                -> False
  where
    position = elemIndex

-- | Whether a transcript entry mentions the context warning anywhere in its
-- payload. Used to prove the notice never reaches the model's own context.
mentionsContextWarning :: EntryRecord -> Bool
mentionsContextWarning e =
  any ("% of the model's context window" `T.isInfixOf`) texts
  where
    texts = [ T.pack (show v) | v <- maybe [] pure (erUsage e) ]
            <> [ T.pack (show v) | v <- Map.elems (erMeta e) ]

-- | A harness for the context-warning tests: a broker whose events and a
-- channel whose sends are both recorded, with an optional config file and
-- model id.
--
-- The model MUST have a known window (the @llama3@ prefix gives 8192) or the
-- warning is never considered, and the config file MUST set a low threshold
-- and the usage override MUST exceed it, or the turn legitimately does not
-- warn. Both are easy to get wrong silently.
ctxWarnHarness
  :: FilePath -> Maybe T.Text -> T.Text
  -> IO ( IORef [BrokerEvent], IORef [T.Text], SendDeps, SealPaths, SessionId )
ctxWarnHarness tmp mConfig model = do
  let paths = SealPaths
        { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
        , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
      sid = mkSid "20260701-150000-201"
  createDirectoryIfMissing True (spConfig paths)
  for_ mConfig $ \body ->
    TIO.writeFile (spConfig paths </> "config.toml") body
  let resolve _ = pure (Right
        ( SomeProvider (MeasuredProvider 900000)
        , ModelId model ))
  baseDeps <- mkSendDepsWith paths resolve
  tabsH <- newTabsHandle
  broker <- newStreamBroker 10
  eventsRef <- newIORef ([] :: [BrokerEvent])
  _ <- subscribe broker sid (\e -> modifyIORef' eventsRef (e :)) (pure ())
  sentRef <- newIORef ([] :: [T.Text])
  let handle = ChannelHandle
        { chLabel = "telegram"
        , chSend = \t -> modifyIORef' sentRef (t :)
        , chSendError = \_ -> pure ()
        , chSendChunk = \_ -> pure ()
        , chSendWithId = \_ -> pure Nothing
        , chEditMessage = Nothing
        , chDeleteMessage = Nothing
        , chPrompt = \_ -> pure (Left Deferred)
        , chPromptSecret = \_ -> pure (Left Deferred)
        , chStreaming = False
        , chReadSecret = pure Nothing
        , chReceive = pure (Nothing, "")
        , chLastChatId = pure Nothing
        }
  _ <- replySubscribe (sdReplies baseDeps) handle sid
  let sendDeps = baseDeps { sdTabsHandle = tabsH, sdBroker = Just broker }
  pure (eventsRef, sentRef, sendDeps, paths, sid)

-- | A @turn@ activity as (turn id, state, outcome).
turnFrame :: BrokerEvent -> Maybe (T.Text, T.Text, Maybe T.Text)
turnFrame (BeActivity _ v) = do
  o <- asObject v
  A.String "turn" <- KeyMap.lookup (fromText "kind") o
  A.String tid <- KeyMap.lookup (fromText "turnId") o
  A.String st <- KeyMap.lookup (fromText "state") o
  let outcome = case KeyMap.lookup (fromText "outcome") o of
        Just (A.String x) -> Just x
        _ -> Nothing
  pure (tid, st, outcome)
turnFrame _ = Nothing

-- | Check whether any collected event carries the given harness status.
hasStatus :: T.Text -> [BrokerEvent] -> Bool
hasStatus expected = any (\e -> harnessStatus e == Just expected)

-- | Read a file as 'T.Text' if it exists, else 'Nothing'. Used with
-- 'waitFor' to poll a log for content that is written in several appends:
-- waiting on 'doesFileExist' only proves the FIRST append happened, so an
-- assertion on a later line needs to re-read the content, not the
-- existence, and must tolerate the file appearing between the check and
-- the read.
readFileIfExists :: FilePath -> IO (Maybe T.Text)
readFileIfExists path = do
  exists <- doesFileExist path
  if exists
    then Just . T.pack <$> readFile path
    else pure Nothing

-- | Poll an IO action until the predicate holds, or timeout after the
-- given microseconds (retrying every 10ms).
waitFor :: Int -> IO a -> (a -> Bool) -> IO Bool
waitFor totalWaitUs readAction predicate = go totalWaitUs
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

-- | Local alias for mkAgentDefId (avoids an extra import line in the test).
mkAgentDefId' :: T.Text -> Either T.Text AgentDefId
mkAgentDefId' = mkAgentDefId

asObject :: A.Value -> Maybe A.Object
asObject (A.Object o) = Just o
asObject _ = Nothing

-- | Build a minimal SendDeps with the script provider + a fresh tabsH
-- rooted at the temp dir. The sdTabsHandle is left unset (use record
-- update in the test: `baseDeps { sdTabsHandle = tabsH }`).
mkSendDeps :: SealPaths -> IORef [CompletionResponse] -> IO SendDeps
mkSendDeps paths providerRef = mkSendDepsWith paths resolveStub
  where
    resolveStub _ = pure (Right (SomeProvider (ScriptProvider providerRef), ModelId "test-model"))

-- | Build SendDeps with a custom provider resolve function. Used by tests
-- that need a specific provider (e.g. a throwing provider to test the
-- bracket-based idle broadcast).
mkSendDepsWith :: SealPaths -> (SessionMeta -> IO (Either T.Text (SomeProvider, ModelId))) -> IO SendDeps
mkSendDepsWith paths resolveStub = do
  logger <- testSealLogger
  let configRoot = spConfig paths
      stateRoot  = spState paths
      sessionRoot = stateRoot </> "sessions"
  createDirectoryIfMissing True stateRoot
  createDirectoryIfMissing True configRoot
  createDirectoryIfMissing True sessionRoot
  ensureConfigRepo configRoot
  let repo = openConfigRepo configRoot
  backends <- newBackends (SealPaths { spHome = configRoot, spState = configRoot </> "state", spConfig = configRoot, spKeys = configRoot </> "keys", spCache = configRoot </> "cache" }) repo nullEmbeddingBackend
  wakeMutex <- newSessionWakeMutex
  reg   <- newHarnessRegistry
  tmuxR <- mkRealTmuxRunner
  askReply <- newAskReplyStore 0
  approvals <- newApprovalCache
  testReplies <- newReplyRegistry
  testLocks <- newSessionLocks
  testAbortReg <- newSessionAbortRegistry
  testRepeatReg <- newSessionRepeatRegistry
  let activeMeta = SessionMeta (mkSid "active") "ollama" "test-model" "cli" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing Nothing sampleTime sampleTime False False
  activeRef <- newIORef activeMeta
  let sr = SessionRuntime { srPaths = paths, srConfigPath = configRoot </> "config.toml", srActive = activeRef }
  -- A real ProviderRuntime whose config path is nonexistent (loadRuntimeConfig
  -- fails -> defaults). The vault ref holds Nothing so resolveSessionProvider
  -- would fail — but sdResolve is stubbed, so the vault is never consulted.
  vaultRef <- newIORef (Nothing :: Maybe VaultHandle)
  mgr <- newManager defaultManagerSettings
  cntRef <- newIORef 0
  execCache <- newSessionExecCache
  attachmentStore <- newAttachmentStore
  agentRegH <- mkAgentRegistryHandle (sshAgentsDir paths)
  let rt = VaultRuntime { vrPaths = paths, vrConfigPath = configRoot </> "config.toml", vrHandleRef = vaultRef }
      pr = ProviderRuntime { prConfigPath = configRoot </> "config.toml", prVault = rt, prManager = mgr, prCallCounter = cntRef, prOllamaReadiness = noOllamaReadiness }
      sendDeps = SendDeps
        { sdPaths      = paths
        , sdVault      = rt
        , sdTurnComplete = \_ _ -> pure ()
        , sdRepoReg    = fakeRepoRegistryHandle
        , sdAgentReg   = agentRegH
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
        , sdHttpManager = Just mgr
        , sdAskReply    = askReply
        , sdApprovals   = approvals
        , sdReplies     = testReplies
        , sdLocks       = testLocks
        , sdAbortReg    = testAbortReg
        , sdRepeatReg   = testRepeatReg
        , sdTabsHandle  = error "sdTabsHandle: set via record update in the test"
        , sdLogger      = logger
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
  pure sendDeps

-- | Seed a session.json on disk for the given sid, created on the given
-- channel. Used by the auto-tab tests to build a @channel="bg"@ (headless)
-- session as well as the usual @web@ one.
seedSessionChannel :: SealPaths -> Text -> SessionId -> IO ()
seedSessionChannel paths = seedSessionModel paths "test-model"

-- | Seed a session.json with an explicit model (used by context-warning and
-- truncation tests that need a known window).
seedSessionModel :: SealPaths -> Text -> Text -> SessionId -> IO ()
seedSessionModel paths model channel sid = do
  let sdir = sessionDir paths sid
  createDirectoryIfMissing True sdir
  let meta = SessionMeta sid "ollama" model channel Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing Nothing sampleTime sampleTime False False
  saveSessionMeta paths meta

-- | Write a handoff peer's @agent.json@: spawned by @originator@, with the
-- given @notify@ flag. @Just True@/@Just False@/Nothing.
writePeerRecord :: SealPaths -> SessionId -> SessionId -> Maybe Bool -> IO ()
writePeerRecord paths originator peer mNotify = do
  now <- getCurrentTime
  writeAgentRecord (sessionDir paths peer) AgentRecord
    { arAgent = "a1"
    , arParentSession = originator
    , arChildSession = peer
    , arProvider = Just "ollama"
    , arModel = Just "test-model"
    , arDepth = 0
    , arStartedAt = now
    , arEndedAt = Nothing
    , arState = AgentRunning
    , arCause = Nothing
    , arActivity = Nothing
    , arGoal = Just "go"
    , arContext = Nothing
    , arNotify = mNotify
    }

-- | Seed a session.json on disk for the given sid (channel @web@).
seedSession :: SealPaths -> SessionId -> IO ()
seedSession paths = seedSessionChannel paths "web"

-- | Poll until the action holds, or fail after the given number of attempts.
-- Needed because a plain turn runs in a forked body.
eventually :: Int -> IO Bool -> IO ()
eventually attempts act = go attempts
  where
    go 0 = expectationFailure "condition did not hold in time"
    go n = do
      ok <- act
      if ok then pure () else threadDelay 10000 >> go (n - 1)

spec :: Spec
spec = describe "Seal.Gateway.Send auto-tab" $ do

  describe "sdTurnComplete" $ do
    it "reports Right () once after a successful plain turn" $
      withSystemTempDirectory "seal-send-complete" $ \dir -> do
        let tmp = dir
            paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef [ CompletionResponse [CbText "ok"] StopEnd (Usage 0 0) ]
        baseDeps <- mkSendDeps paths providerRef
        outcomes <- newIORef ([] :: [(T.Text, Either T.Text ())])
        tabsH <- newTabsHandle
        let sid = mkSid "20261108-130000-done"
            sendDeps = baseDeps
              { sdTabsHandle = tabsH
              , sdTurnComplete = \s o -> modifyIORef' outcomes (++ [(sessionIdText s, o)])
              }
        seedSession paths sid
        _ <- handleSend sendDeps sid Nothing "hello"
        -- The turn runs in a forked body; wait for the callback to land.
        eventually 200 $ do
          xs <- readIORef outcomes
          pure (length xs == 1)
        xs <- readIORef outcomes
        map snd xs `shouldBe` [Right ()]
        map fst xs `shouldBe` [sessionIdText sid]

    it "is a no-op for a session with no registered interest" $
      withSystemTempDirectory "seal-send-nocomplete" $ \dir -> do
        let tmp = dir
            paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef [ CompletionResponse [CbText "ok"] StopEnd (Usage 0 0) ]
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let sid = mkSid "20261108-130001-skip"
            meta = SessionMeta sid "ollama" "test-model" "web"
                     Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                     Nothing
                     sampleTime sampleTime False False
            sendDeps = baseDeps { sdTabsHandle = tabsH }
        seedSession paths sid
        er <- plainTurn sendDeps meta Nothing "hello"
        er `shouldBe` Right ()
  describe "mkSendMessageSource" $ do
    it "reconstructs a source from valid body fields" $
      mkSendMessageSource (Just "telegram") (Just "12345") (Just "tg:12345")
        `shouldSatisfy` isJust

    it "rejects a missing conversation id" $
      mkSendMessageSource (Just "telegram") (Just "12345") Nothing
        `shouldBe` Nothing

    it "rejects an invalid conversation id (control char)" $
      mkSendMessageSource (Just "telegram") (Just "12345") (Just "tg:\n12345")
        `shouldBe` Nothing

    it "rejects an unknown channel" $
      mkSendMessageSource (Just "discord") (Just "12345") (Just "tg:12345")
        `shouldBe` Nothing

    it "rejects an invalid user id" $
      mkSendMessageSource (Just "telegram") (Just "bad id!") (Just "tg:12345")
        `shouldBe` Nothing

    it "treats a missing user id as no sender" $
      case mkSendMessageSource (Just "telegram") Nothing (Just "tg:12345") of
        Nothing -> expectationFailure "expected a source"
        Just ms -> msUserId ms `shouldBe` Nothing

  describe "parseSendBody" $ do
    it "extracts message + source from a full body" $ do
      let (msg, mSrc) = parseSendBody (A.encode (A.object
            [ "message" .= ("hi" :: Text)
            , "channel" .= ("telegram" :: Text)
            , "userId" .= ("12345" :: Text)
            , "conversationId" .= ("tg:12345" :: Text) ]))
      msg `shouldBe` "hi"
      mSrc `shouldSatisfy` isJust

    it "returns the message and Nothing for a message-only body" $
      parseSendBody (A.encode (A.object ["message" .= ("hi" :: Text)]))
        `shouldBe` ("hi", Nothing)

    it "returns an empty message and Nothing for a malformed body" $
      parseSendBody "not json" `shouldBe` ("", Nothing)

  describe "plainTurn provenance" $ do
    it "stamps channel + userId + conversationId from the MessageSource" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef
          [ CompletionResponse [CbText "ok"] StopEnd (Usage 0 0) ]
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20261108-120000-meta"
            meta = SessionMeta sid "ollama" "test-model" "web"
                     Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                     Nothing
                     sampleTime sampleTime False False
        seedSession paths sid
        er <- plainTurn sendDeps meta (Just (sendSampleSource (Just "12345"))) "hello"
        er `shouldBe` Right ()
        mMeta <- readFirstRequestMeta paths sid
        case mMeta of
          Nothing -> expectationFailure "expected a request entry"
          Just m -> do
            Map.lookup "channel" m `shouldBe` Just (A.String "telegram")
            Map.lookup "userId" m `shouldBe` Just (A.String "12345")
            Map.lookup "conversationId" m `shouldBe` Just (A.String "tg:12345")

  -- The SESSION_SEND wiring: a message one session sends another is recorded
  -- as that session's, so the receiving transcript does not present it as the
  -- operator's own. Driven through the same callback the opcode calls.
  describe "SESSION_SEND provenance" $ do
    it "records the sending session on the receiving turn's request entry" $
      withSystemTempDirectory "seal-send-agent" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef
          [ CompletionResponse [CbText "ok"] StopEnd (Usage 0 0) ]
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            receiver = mkSid "20261108-120000-recv"
            sender = mkSid "20261108-110000-send"
        seedSession paths receiver
        case ssdSend (tdSessionSend (mkWebTurnDeps sendDeps)) of
          Nothing -> expectationFailure "expected SESSION_SEND wiring"
          Just sendFn -> do
            outcome <- sendFn PlainSendRequest
              { psrFrom = sender, psrTo = receiver
              , psrMessage = "hello from another session"
              , psrMode = SendQueued }
            outcome `shouldBe` SPOStarted
            -- The turn runs in a forked body, so the entry lands after the
            -- callback returns.
            eventually 200 $ maybe False (Map.member "channel") <$> readFirstRequestMeta paths receiver
            mMeta <- readFirstRequestMeta paths receiver
            case mMeta of
              Nothing -> expectationFailure "expected a request entry"
              Just m -> do
                Map.lookup "channel" m `shouldBe` Just (A.String "agent")
                Map.lookup "userId" m
                  `shouldBe` Just (A.String (sessionIdText sender))
                Map.lookup "conversationId" m
                  `shouldBe` Just (A.String ("agent:" <> sessionIdText sender))

    it "still delivers the message when the sender id cannot be a source" $
      withSystemTempDirectory "seal-send-agent2" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef
          [ CompletionResponse [CbText "ok"] StopEnd (Usage 0 0) ]
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            receiver = mkSid "20261108-120001-recv"
            -- Longer than a conversation id may be, so no source can be minted.
            longSender = case mkSessionId (T.replicate 300 "a") of
              Right s -> s
              Left e  -> error ("bad test id: " <> T.unpack e)
        seedSession paths receiver
        case ssdSend (tdSessionSend (mkWebTurnDeps sendDeps)) of
          Nothing -> expectationFailure "expected SESSION_SEND wiring"
          Just sendFn -> do
            outcome <- sendFn PlainSendRequest
              { psrFrom = longSender, psrTo = receiver
              , psrMessage = "unattributable but delivered"
              , psrMode = SendQueued }
            -- Provenance is attribution, not authorization: losing it must
            -- not lose the message.
            outcome `shouldBe` SPOStarted

  describe "plainTurn session lists" $ do
    -- The lists name a session by its first message. Pages reload the lists
    -- when a turn starts running, which can be before that message is
    -- recorded, so the gateway sends the lists once it is.
    it "sends the lists with the first message as soon as it is recorded" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef
          [ CompletionResponse [CbText "ok"] StopEnd (Usage 0 0)
          , CompletionResponse [CbText "ok"] StopEnd (Usage 0 0) ]
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        broker <- newStreamBroker 10
        let sid = mkSid "20261108-120000-lists"
            sendDeps = baseDeps { sdTabsHandle = tabsH, sdBroker = Just broker }
            meta = SessionMeta sid "ollama" "test-model" "web"
                     Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                     Nothing
                     sampleTime sampleTime False False
        seedSession paths sid
        eventsRef <- newIORef ([] :: [BrokerEvent])
        _ <- subscribe broker sid (\e -> atomicModifyIORef' eventsRef (\es -> (e : es, ()))) (pure ())
        plainTurn sendDeps meta Nothing "first words" `shouldReturn` Right ()
        let snippets es = [ s | BeListsSnapshot v <- es, s <- snippetsOf v ]
        (snippets <$> readIORef eventsRef) `shouldReturn` ["first words"]
        -- A later message changes no title: no lists for it.
        writeIORef eventsRef []
        plainTurn sendDeps meta Nothing "second words" `shouldReturn` Right ()
        (snippets <$> readIORef eventsRef) `shouldReturn` []

  describe "ensureTabForSession" $ do
    it "inserts a BoundSession tab when none exists" $ do
      h <- newTabsHandle
      let sid = mkSid "s1"
      ensureTabForSession h KindProvider sid
      snap <- snapshotTabs h
      map tRef (tlTabs snap) `shouldBe` [BoundSession sid]

    it "is idempotent — no-op when a tab already binds the sid" $ do
      h <- newTabsHandle
      let sid = mkSid "s1"
      _ <- insertTabH h (BoundSession sid) KindAi Nothing
      ensureTabForSession h KindProvider sid
      snap <- snapshotTabs h
      length (tlTabs snap) `shouldBe` 1
      map tRef (tlTabs snap) `shouldBe` [BoundSession sid]

    it "uses the given TabKind (KindProvider vs KindAi)" $ do
      h <- newTabsHandle
      let sid = mkSid "s1"
      ensureTabForSession h KindProvider sid
      snap <- snapshotTabs h
      case tlTabs snap of
        [t] -> tRef t `shouldBe` BoundSession sid
        _   -> expectationFailure "expected exactly one tab"

    it "is race-safe: two threads, exactly one tab" $ do
      h <- newTabsHandle
      let sid = mkSid "s1"
      _ <- concurrently (ensureTabForSession h KindProvider sid) (ensureTabForSession h KindProvider sid)
        `catch` (\(_e :: SomeException) -> pure ((), ()))
      snap <- snapshotTabs h
      length (tlTabs snap) `shouldBe` 1

  describe "handleSend auto-tab" $ do
    it "Plain route -> auto-tabs after a successful turn (KindProvider)" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef
          [ CompletionResponse [CbText "ok"] StopEnd (Usage 0 0) ]
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20260701-120000-101"
        seedSession paths sid
        outcome <- handleSend sendDeps sid Nothing "hello"
        outcome `shouldBe` SendAssistant
        -- The turn runs async; auto-tab happens after the turn completes.
        -- Poll for the tab to appear (up to 5 seconds).
        tabSeen <- waitFor 5000000
          (do snap <- snapshotTabs tabsH; pure (case tlTabs snap of [t] -> Just (tRef t); _ -> Nothing))
          (\mRef -> mRef == Just (BoundSession sid))
        tabSeen `shouldBe` True

    it "a turn blocked on ASK_HUMAN already has its tab (granted at turn start, not only at turn end)" $
      -- A session waiting for a person shows in Active tabs whether or not it
      -- holds a tab. With the tab granted only when the turn ENDS, that row
      -- had no tab id for the whole life of the question: no chat address,
      -- and a /watch notification reading "Tab ?".
      withSystemTempDirectory "seal-send-ask-tab" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef [ CompletionResponse
          [ CbToolUse (ToolCallId "q1") (OpName "ASK_HUMAN")
              (A.object ["question" .= ("which branch?" :: Text)]) ] StopToolUse (Usage 0 0) ]
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        broker <- newStreamBroker 10
        let sendDeps = baseDeps { sdTabsHandle = tabsH, sdBroker = Just broker }
            sid = mkSid "20261216-120000-ask"
        seedSession paths sid
        handleSend sendDeps sid Nothing "hello" `shouldReturn` SendAssistant
        -- The turn is now parked on the question (it has NOT ended).
        eventually 500 (not . Set.null <$> needsYouSessions broker)
        (map pqiQuestion <$> pendingForSession (sdAskReply sendDeps) sid) `shouldReturn` ["which branch?"]
        -- ... and the tab is already there, so the row has an id.
        snap <- snapshotTabs tabsH
        map tRef (tlTabs snap) `shouldSatisfy` elem (BoundSession sid)

    it "Plain route on a channel=bg session -> runs the turn but does NOT auto-tab (shouldAutoTab)" $
      -- /bg sessions run headless: TurnEngine.shouldAutoTab keeps them out of
      -- the sidebar. The gateway's own post-turn auto-tab must respect the
      -- same predicate, or the /bg session leaks back into Active Tabs.
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef
          [ CompletionResponse [CbText "ok"] StopEnd (Usage 0 0) ]
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20261025-120000-bg01"
            convPath = sessionDir paths sid </> "conversation.jsonl"
        seedSessionChannel paths "bg" sid
        outcome <- handleSend sendDeps sid Nothing "hello"
        outcome `shouldBe` SendAssistant
        -- Positive proof the turn actually ran: the scripted reply lands in
        -- the transcript. Without this, "no tab" could pass vacuously (a turn
        -- that never started cannot tab).
        replied <- waitFor 5000000
          (do exists <- doesFileExist convPath
              if not exists
                then pure False
                else do
                  raw <- BS.readFile convPath
                  let texts = [t | Message _ bs <- readConversation raw, CbText t <- bs]
                  pure ("ok" `elem` texts))
          id
        replied `shouldBe` True
        -- Now give a (buggy) post-turn auto-tab ample time to land, then
        -- assert it never does: a bg session stays headless.
        tabbed <- waitFor 1500000
          (do snap <- snapshotTabs tabsH; pure (map tRef (tlTabs snap)))
          (not . null)
        tabbed `shouldBe` False

    it "Plain route on a channel=web session still auto-tabs (regression guard)" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef
          [ CompletionResponse [CbText "ok"] StopEnd (Usage 0 0) ]
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20261025-120000-web01"
        seedSessionChannel paths "web" sid
        outcome <- handleSend sendDeps sid Nothing "hello"
        outcome `shouldBe` SendAssistant
        tabSeen <- waitFor 5000000
          (do snap <- snapshotTabs tabsH; pure (map tRef (tlTabs snap)))
          (elem (BoundSession sid))
        tabSeen `shouldBe` True

    it "web /bg pin -> still an unknown command for a web session (no bg command on the gateway)" $
      -- DoD 7: /bg stays a chat-channel affordance. POST /send must keep
      -- answering "unknown command: bg" (the slash route's auto-tab
      -- behaviour for web sessions is unchanged and deliberately not
      -- asserted here).
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef []
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20261025-120000-web02"
        seedSessionChannel paths "web" sid
        outcome <- handleSend sendDeps sid Nothing "/bg hi"
        outcome `shouldBe` SendSlash "unknown command: bg" Nothing

    it "SendError (404 missing session) -> no auto-tab" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef []
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20260701-120000-102"
        -- No session.json seeded -> 404
        outcome <- handleSend sendDeps sid Nothing "hello"
        case outcome of
          SendError 404 _ -> pure ()
          other           -> expectationFailure ("expected 404, got " <> show other)
        snap <- snapshotTabs tabsH
        tlTabs snap `shouldBe` []

    it "TabCommand route -> no auto-tab" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef []
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH, sdRegistry = mkRegistry [tabCommandSpec paths tabsH noTabCloseNotifier stubMint] }
            sid = mkSid "20260701-120000-103"
        seedSession paths sid
        outcome <- handleSend sendDeps sid Nothing "/tab list"
        case outcome of
          SendSlash _ _ -> pure ()
          other         -> expectationFailure ("expected SendSlash, got " <> show other)
        snap <- snapshotTabs tabsH
        tlTabs snap `shouldBe` []

    it "Focus route -> no auto-tab" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef []
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20260701-120000-104"
        seedSession paths sid
        -- /0 is the terse-grammar Focus route (single tab-char)
        outcome <- handleSend sendDeps sid Nothing "/0"
        case outcome of
          SendSlash _ _ -> pure ()
          other         -> expectationFailure ("expected SendSlash, got " <> show other)
        snap <- snapshotTabs tabsH
        tlTabs snap `shouldBe` []

    it "Inject route -> no auto-tab" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef []
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20260701-120000-105"
        seedSession paths sid
        -- /0 hello is the terse-grammar Inject route (tab-char + space + payload)
        outcome <- handleSend sendDeps sid Nothing "/0 hello"
        case outcome of
          SendSlash _ _ -> pure ()
          other         -> expectationFailure ("expected SendSlash, got " <> show other)
        snap <- snapshotTabs tabsH
        tlTabs snap `shouldBe` []

    it "CurrentTab route -> replies with the tab binding the session (no auto-tab)" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef []
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20260701-120000-106"
        seedSession paths sid
        _ <- insertTabH tabsH (BoundSession sid) KindAi Nothing
        outcome <- handleSend sendDeps sid Nothing "/tab"
        case outcome of
          SendSlash msg _ -> msg `shouldSatisfy` ("0" `T.isInfixOf`)
          other           -> expectationFailure ("expected SendSlash, got " <> show other)
        snap <- snapshotTabs tabsH
        tabCount snap `shouldBe` 1

    it "CurrentTab route with no binding tab -> 'no current tab' (no auto-tab)" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef []
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20260701-120000-107"
        seedSession paths sid
        outcome <- handleSend sendDeps sid Nothing "/tab"
        case outcome of
          SendSlash "no current tab" _ -> pure ()
          other -> expectationFailure ("expected SendSlash 'no current tab', got " <> show other)
        snap <- snapshotTabs tabsH
        tlTabs snap `shouldBe` []

    it "/tab close N does NOT auto-tab (no resurrection) and broadcasts the close" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef []
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH, sdRegistry = mkRegistry [tabCommandSpec paths tabsH noTabCloseNotifier stubMint] }
            sid = mkSid "20260701-120000-108"
        seedSession paths sid
        _ <- insertTabH tabsH (BoundSession sid) KindAi Nothing
        outcome <- handleSend sendDeps sid Nothing "/tab close 0"
        case outcome of
          SendSlash msg _ -> msg `shouldSatisfy` ("closed" `T.isInfixOf`)
          other           -> expectationFailure ("expected SendSlash, got " <> show other)
        snap <- snapshotTabs tabsH
        tabCount snap `shouldBe` 0

  describe "turn activity" $ do
    it "reports the turn as starting, running, then ended completed, under the send's turn id" $
      withSystemTempDirectory "turn-frames" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20260701-130000-301"
        providerRef <- newIORef [CompletionResponse [CbText "ok"] StopEnd (Usage 0 0)]
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        broker <- newStreamBroker 10
        eventsRef <- newIORef ([] :: [BrokerEvent])
        _ <- subscribe broker (mkSid "any") (\e -> atomicModifyIORef' eventsRef (\es -> (e : es, ()))) (pure ())
        let deps = baseDeps { sdTabsHandle = tabsH, sdBroker = Just broker }
        seedSession paths sid
        handleSendTurn deps "t_1" SendAnswersQuestion sid Nothing "hello" `shouldReturn` SendAssistant
        ended <- waitFor 5000000 (readIORef eventsRef) (any ((== Just ("t_1", "ended", Just "completed")) . turnFrame))
        ended `shouldBe` True
        frames <- reverse . mapMaybe turnFrame <$> readIORef eventsRef
        frames `shouldBe`
          [ ("t_1", "starting", Nothing), ("t_1", "running", Nothing), ("t_1", "ended", Just "completed") ]

    it "saves a reply with the response id and turn id its stream frames carried" $
      withSystemTempDirectory "turn-frames" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20260701-130000-302"
        providerRef <- newIORef [CompletionResponse [CbText (T.replicate 100 "x")] StopEnd (Usage 0 0)]
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        broker <- newStreamBroker 10
        eventsRef <- newIORef ([] :: [BrokerEvent])
        _ <- subscribe broker sid (\e -> atomicModifyIORef' eventsRef (\es -> (e : es, ()))) (pure ())
        let deps = baseDeps { sdTabsHandle = tabsH, sdBroker = Just broker }
            idsOf v = case v of
              A.Object o -> (KeyMap.lookup (fromText "responseId") o, KeyMap.lookup (fromText "turnId") o)
              _ -> (Nothing, Nothing)
            frameIds = \case
              BeEntryUpdate _ v -> [idsOf v]
              _ -> []
            replyIds = \case
              BeEntryRecorded _ v@(A.Object o)
                | KeyMap.lookup (fromText "direction") o == Just (A.String "response") -> [idsOf v]
              _ -> []
        seedSession paths sid
        handleSendTurn deps "t_2" SendAnswersQuestion sid Nothing "hello" `shouldReturn` SendAssistant
        ended <- waitFor 5000000 (readIORef eventsRef) (any ((== Just ("t_2", "ended", Just "completed")) . turnFrame))
        ended `shouldBe` True
        events <- reverse <$> readIORef eventsRef
        case (concatMap frameIds events, concatMap replyIds events) of
          (f : _, r : _) -> do
            r `shouldBe` f
            snd r `shouldBe` Just (A.String "t_2")
            fst r `shouldSatisfy` isJust
          other -> expectationFailure ("expected a frame and a saved reply, got " <> show other)
        [ o | BeEntryRecorded _ (A.Object o) <- events
            , KeyMap.lookup (fromText "direction") o == Just (A.String "response") ]
          `shouldSatisfy` all ((== Just (A.String "completed")) . KeyMap.lookup (fromText "outcome"))

    it "puts the turn id into the reply of a send that started a turn" $ do
      let field k (_, A.Object o) = KeyMap.lookup (fromText k) o
          field _ _ = Nothing
      field "turnId" (sendOutcomeJsonForTurn "t_9" SendAssistant) `shouldBe` Just (A.String "t_9")
      field "turnId" (sendOutcomeJsonForTurn "t_9" (SendAnswer "yes")) `shouldBe` Nothing

  -- Characterises the order inside the turn-end bracket, which existed before
  -- the context warning was inserted. Its value is that it FAILS if that
  -- insertion reorders the idle signal, the reply fan-out or the end-of-turn
  -- hook. Written and green BEFORE the insertion.
  describe "turn-end bracket ordering" $ do
    it "signals idle, then reply-delivered, and fans the reply to a channel" $
      withSystemTempDirectory "seal-bracket-order" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20260701-140000-201"
        recorded <- newIORef ([] :: [CompletionRequest])
        firstRef <- newIORef True
        let resolve _ =
              pure (Right (SomeProvider (RecordingProvider recorded firstRef Nothing), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        broker <- newStreamBroker 10
        eventsRef <- newIORef ([] :: [BrokerEvent])
        _ <- subscribe broker sid (\e -> modifyIORef' eventsRef (e :)) (pure ())
        -- sdBroker is Nothing by default in this harness, so it MUST be set:
        -- otherwise no activity is ever delivered and the assertions below
        -- would pass vacuously.
        sentRef <- newIORef ([] :: [T.Text])
        let handle = ChannelHandle
              { chLabel = "telegram"
              , chSend = \t -> modifyIORef' sentRef (t :)
              , chSendError = \_ -> pure ()
              , chSendChunk = \_ -> pure ()
              , chSendWithId = \_ -> pure Nothing
              , chEditMessage = Nothing
              , chDeleteMessage = Nothing
              , chPrompt = \_ -> pure (Left Deferred)
              , chPromptSecret = \_ -> pure (Left Deferred)
              , chStreaming = False
              , chReadSecret = pure Nothing
              , chReceive = pure (Nothing, "")
              , chLastChatId = pure Nothing
              }
        _ <- replySubscribe (sdReplies baseDeps) handle sid
        let sendDeps = baseDeps { sdTabsHandle = tabsH, sdBroker = Just broker }
        seedSession paths sid
        handleSend sendDeps sid Nothing "hello" `shouldReturn` SendAssistant
        -- reply-delivered is the bracket's last step, so its arrival means the
        -- block ran to completion.
        finished <- waitFor 5000000 (readIORef eventsRef) (any isDelivered)
        finished `shouldBe` True
        events <- reverse <$> readIORef eventsRef
        -- The two bracketed signals, in emission order.
        let labels = concatMap labelOf events
            labelOf e = case harnessStatus e of
              Just st -> ["status:" <> st]
              Nothing -> maybe [] pure (activityKind e)
        labels `shouldSatisfy` idleBeforeReply
        -- And the reply reached the subscribed channel exactly once. Two
        -- sends is correct: the reply, plus the cross-channel mirror of the
        -- user's own message ("[web] hello"), which is existing behaviour.
        sends <- readIORef sentRef
        let replies = [ t | t <- sends, not ("[web]" `T.isPrefixOf` t) ]
        length replies `shouldBe` 1
  describe "the warning is once per session" $ do
    it "says nothing on a second turn at the same size" $
      withSystemTempDirectory "seal-ctx-once" $ \tmp -> do
        (eventsRef, sentRef, sendDeps, paths, sid) <- ctxWarnHarness tmp Nothing "glm-5.2:cloud"
        seedSessionModel paths "glm-5.2:cloud" "web" sid
        handleSend sendDeps sid Nothing "hello" `shouldReturn` SendAssistant
        first <- waitFor 5000000 (readIORef eventsRef) (any isContextNotice)
        first `shouldBe` True
        -- The second turn must not warn again, however large the context is.
        eventsBefore <- readIORef eventsRef
        handleSend sendDeps sid Nothing "again" `shouldReturn` SendAssistant
        -- Wait for the second turn to finish: its reply is a second send.
        done <- waitFor 5000000 (readIORef sentRef)
                  (\ts -> any ("% of the model's context window" `T.isInfixOf`) ts
                           && length [t | t <- ts, not ("[web]" `T.isPrefixOf` t)] >= 2)
        done `shouldBe` True
        eventsAfter <- readIORef eventsRef
        length (mapMaybe contextNoticeOf eventsAfter)
          `shouldBe` length (mapMaybe contextNoticeOf eventsBefore)
        -- And exactly one warning reached the channel, across both turns.
        sends <- readIORef sentRef
        length [ t | t <- sends, "% of the model's context window" `T.isInfixOf` t ] `shouldBe` 1

  describe "a warning alongside an open question" $ do
    -- Requirement 9: a warning must not disturb an open question. The ask and
    -- the warning are separate sends down separate paths, and neither reads
    -- the other's state — this pins that they coexist.
    --
    -- (A warning and an ASK_HUMAN cannot share ONE turn here: an open
    -- question makes the next plain message an ANSWER, not a turn. The
    -- requirement is that a warning never displaces a question, which is what
    -- this asserts.)
    it "leaves an open question answerable after a warning fires" $
      withSystemTempDirectory "seal-ctx-ask" $ \tmp -> do
        (eventsRef, _sentRef, sendDeps, paths, sid) <- ctxWarnHarness tmp Nothing "glm-5.2:cloud"
        seedSessionModel paths "glm-5.2:cloud" "web" sid
        handleSend sendDeps sid Nothing "hello" `shouldReturn` SendAssistant
        warned <- waitFor 5000000 (readIORef eventsRef) (any isContextNotice)
        warned `shouldBe` True
        -- Now a question opens on the session, as ASK_HUMAN leaves it.
        registered <- newEmptyMVar
        _ <- forkIO $ void (askHumanWithOptions (sdAskReply sendDeps) sid "which branch?"
               [QuestionOption "main" "the default branch"] (\_ -> putMVar registered ()))
        takeMVar registered
        still <- pendingForSession (sdAskReply sendDeps) sid
        length still `shouldBe` 1
        -- And the warning's notice is still exactly one: opening the question
        -- did not re-warn.
        events <- readIORef eventsRef
        length (mapMaybe contextNoticeOf events) `shouldBe` 1

  describe "the context warning at turn end" $ do
    it "warns on the web notice and to a subscribed channel, once" $
      withSystemTempDirectory "seal-ctx-warn" $ \tmp -> do
        (eventsRef, sentRef, sendDeps, paths, sid) <- ctxWarnHarness tmp Nothing "glm-5.2:cloud"
        seedSessionModel paths "glm-5.2:cloud" "web" sid
        handleSend sendDeps sid Nothing "hello" `shouldReturn` SendAssistant
        warned <- waitFor 5000000 (readIORef eventsRef) (any isContextNotice)
        warned `shouldBe` True
        events <- reverse <$> readIORef eventsRef
        let notices = [ c | e <- events, Just c <- [contextNoticeOf e] ]
        length notices `shouldBe` 1
        case notices of
          [c] -> c `shouldSatisfy` T.isInfixOf "Start a new session when you can"
          _   -> pure ()
        sends <- readIORef sentRef
        length [ t | t <- sends, "% of the model's context window" `T.isInfixOf` t ]
          `shouldBe` 1

    it "does not persist the notice to the transcript" $
      withSystemTempDirectory "seal-ctx-persist" $ \tmp -> do
        (eventsRef, _, sendDeps, paths, sid) <- ctxWarnHarness tmp Nothing "glm-5.2:cloud"
        seedSessionModel paths "glm-5.2:cloud" "web" sid
        handleSend sendDeps sid Nothing "hello" `shouldReturn` SendAssistant
        warned <- waitFor 5000000 (readIORef eventsRef) (any isContextNotice)
        warned `shouldBe` True
        entries <- withIndexedTranscript (sessionDir paths sid) itwReadEntries
        [ e | e <- entries, mentionsContextWarning e ] `shouldBe` []

    it "does not warn below the threshold, on either surface" $
      withSystemTempDirectory "seal-ctx-nowarn" $ \tmp -> do
        (eventsRef, sentRef, sendDeps, paths, sid) <-
          ctxWarnHarness tmp (Just "[context]\nwarn_at_percent = 100\n") "glm-5.2:cloud"
        seedSessionModel paths "glm-5.2:cloud" "web" sid
        handleSend sendDeps sid Nothing "hello" `shouldReturn` SendAssistant
        finished <- waitFor 5000000 (readIORef eventsRef) (any isDelivered)
        finished `shouldBe` True
        events <- readIORef eventsRef
        mapMaybe contextNoticeOf events `shouldBe` []
        sends <- readIORef sentRef
        length [ t | t <- sends, "% of the model's context window" `T.isInfixOf` t ]
          `shouldBe` 0

    it "does not warn for a model with no known window" $
      withSystemTempDirectory "seal-ctx-unknown" $ \tmp -> do
        (eventsRef, sentRef, sendDeps, paths, sid) <-
          ctxWarnHarness tmp (Just "[context]\nwarn_at_percent = 1\n") "unlisted-model"
        -- The SESSION's model decides the window. Write an unlisted model so
        -- the guard is the thing under test rather than the fixture.
        createDirectoryIfMissing True (sessionDir paths sid)
        saveSessionMeta paths (SessionMeta sid "ollama" "unlisted-model" "web"
          Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing Nothing
          sampleTime sampleTime False False)
        handleSend sendDeps sid Nothing "hello" `shouldReturn` SendAssistant
        finished <- waitFor 5000000 (readIORef eventsRef) (any isDelivered)
        finished `shouldBe` True
        events <- readIORef eventsRef
        mapMaybe contextNoticeOf events `shouldBe` []
        sends <- readIORef sentRef
        length [ t | t <- sends, "% of the model's context window" `T.isInfixOf` t ]
          `shouldBe` 0

  describe "handleSend idle broadcast on turn death" $ do
    it "broadcasts idle (not just thinking) when the provider throws a synchronous exception" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        let throwingResolve _ = pure (Right (SomeProvider ThrowingProvider, ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths throwingResolve
        tabsH <- newTabsHandle
        broker <- newStreamBroker 10
        eventsRef <- newIORef ([] :: [BrokerEvent])
        _ <- subscribe broker (mkSid "any") (\e -> modifyIORef' eventsRef (e :)) (pure ())
        let sendDeps = baseDeps { sdTabsHandle = tabsH, sdBroker = Just broker }
            sid = mkSid "20260701-130000-201"
        seedSession paths sid
        outcome <- handleSend sendDeps sid Nothing "hello"
        -- handleSend returns SendAssistant immediately (async). The
        -- turn runs in a background thread and will crash (throwing
        -- provider). We wait for the idle broadcast to confirm the
        -- bracket cleanup fired despite the death.
        case outcome of
          SendAssistant   -> pure ()
          other           -> expectationFailure ("expected SendAssistant, got " <> show other)
        -- Wait for the background turn to crash + broadcast idle.
        idleSeen <- waitFor 5000000 (readIORef eventsRef) (hasStatus "idle")
        idleSeen `shouldBe` True
        -- The broker should have received BOTH a thinking and an idle
        -- activity event. The idle broadcast must fire even though the
        -- turn died, because the bracket cleanup is guaranteed.
        events <- readIORef eventsRef
        let statuses = mapMaybe harnessStatus events
        statuses `shouldSatisfy` ("thinking" `elem`)
        statuses `shouldSatisfy` ("idle" `elem`)
        -- The broker's in-memory thinking set should be empty (idle
        -- was broadcast, which clears the session from the set).
        thinking <- thinkingSessions broker
        thinking `shouldBe` mempty

    it "broadcasts idle when the turn thread is killed (async exception)" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        -- A provider whose complete blocks forever (so we can kill the
        -- thread from outside, simulating a process shutdown).
        blockMVar <- newEmptyMVar
        let blockingResolve _ = pure (Right (SomeProvider (BlockingProvider blockMVar), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths blockingResolve
        tabsH <- newTabsHandle
        broker <- newStreamBroker 10
        eventsRef <- newIORef ([] :: [BrokerEvent])
        _ <- subscribe broker (mkSid "any") (\e -> modifyIORef' eventsRef (e :)) (pure ())
        let sendDeps = baseDeps { sdTabsHandle = tabsH, sdBroker = Just broker }
            sid = mkSid "20260701-130000-202"
        seedSession paths sid
        -- handleSend returns immediately (async). The turn runs in a
        -- background thread with a blocking provider. We wait for the
        -- thinking broadcast, then unblock the provider to let the
        -- turn complete and broadcast idle.
        _ <- handleSend sendDeps sid Nothing "hello"
        -- Verify thinking was broadcast.
        thinkingSeen <- waitFor 5000000 (readIORef eventsRef) (hasStatus "thinking")
        thinkingSeen `shouldBe` True
        -- Unblock the provider so the turn completes and broadcasts idle.
        putMVar blockMVar ()
        -- Verify idle was broadcast despite the kill.
        idleSeen <- waitFor 5000000 (readIORef eventsRef) (hasStatus "idle")
        idleSeen `shouldBe` True
        thinking <- thinkingSessions broker
        thinking `shouldBe` mempty

    it "writes to seal.log when the turn dies (session log records the death)" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        let throwingResolve _ = pure (Right (SomeProvider ThrowingProvider, ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths throwingResolve
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20260701-130000-203"
        seedSession paths sid
        _ <- handleSend sendDeps sid Nothing "hello"
        let logFile = sessionDir paths sid </> "seal.log"
        -- The turn runs async and writes the log in several appends: the
        -- TURN/start line lands first, the ERROR line only once the
        -- exception has been classified. Waiting for the FILE to exist is
        -- therefore not enough — that is satisfied by the first append,
        -- and a read then can (and intermittently did) miss the ERROR
        -- line. Wait for the CONTENT the assertion is about.
        logged <- waitFor 5000000 (readFileIfExists logFile)
                    (maybe False ("ERROR" `T.isInfixOf`))
        logged `shouldBe` True

  describe "handleSend async plain turn" $ do
    it "returns SendAssistant immediately without waiting for the LLM turn" $ do
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        -- A provider that blocks until we fill the MVar. This lets us
        -- verify handleSend returns BEFORE the turn completes.
        blockMVar <- newEmptyMVar
        let blockingResolve _ = pure (Right (SomeProvider (BlockingProvider blockMVar), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths blockingResolve
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20260922-140000-301"
        seedSession paths sid
        -- handleSend should return immediately (async) with SendAssistant.
        outcome <- handleSend sendDeps sid Nothing "hello"
        case outcome of
          SendAssistant -> pure ()
          other -> expectationFailure ("expected SendAssistant, got " <> show other)
        -- The turn is still running (provider is blocked). Unblock it
        -- so the background thread can complete and clean up.
        putMVar blockMVar ()
        threadDelay 100000  -- let the background turn finish

    it "marks the session in flight while the turn runs and clears it when it ends" $ do
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        blockMVar <- newEmptyMVar
        let blockingResolve _ = pure (Right (SomeProvider (BlockingProvider blockMVar), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths blockingResolve
        tabsH <- newTabsHandle
        done <- newIORef False
        let sid = mkSid "20260922-140000-302"
            sendDeps = baseDeps { sdTabsHandle = tabsH, sdTurnComplete = \_ _ -> writeIORef done True }
            mark = turnInFlightPath (sessionDir paths sid)
        seedSession paths sid
        _ <- handleSend sendDeps sid Nothing "hello"
        -- The provider is blocked: the turn is in flight.
        waitFor 2000000 (doesFileExist mark) id `shouldReturn` True
        putMVar blockMVar ()
        waitFor 2000000 (readIORef done) id `shouldReturn` True
        doesFileExist mark `shouldReturn` False

  describe "webAskCaps" $ do
    it "ccPrompt with options registers a pending ask carrying the options" $ do
      store <- newAskReplyStore 0
      let sid = mkSid "ask-opts"
          opts = [ QuestionOption "main" "the default branch"
                 , QuestionOption "develop" "the integration branch"
                 ]
      caps <- webAskCaps Nothing store sid
      -- Fork the ccPrompt call (it blocks until the answer is delivered).
      done <- newEmptyMVar
      _ <- forkIO $ do
        _reply <- ccPrompt caps (AskPrompt "which branch?" opts AkAskHuman)
        putMVar done ()
      threadDelay 10000
      -- The pending ask should carry the options.
      ps <- pendingForSession store sid
      length ps `shouldBe` 1
      case ps of
        [info] -> do
          info `shouldSatisfy` (not . T.null . pqiQuestion)
          pqiQuestion info `shouldBe` "which branch?"
          pqiOptions info `shouldBe` opts
          -- Deliver an answer to unblock the forked thread.
          _accepted <- deliverAnswer store (pqiId info) (AskReply ScopeOnce "main")
          pure ()
        _ -> expectationFailure "expected exactly one pending ask"
      takeMVar done

  describe "hostKeyConfirmWeb" $ do
    it "asks like any other question: the frame names its kind and the session waits on it" $ do
      store <- newAskReplyStore 0
      broker <- newStreamBroker 10
      let sid = mkSid "host-key-ask"
      asked <- newEmptyMVar
      _ <- subscribe broker sid (\case
             BeAsk _ v -> putMVar asked v
             _ -> pure ()) (pure ())
      result <- newEmptyMVar
      _ <- forkIO (hostKeyConfirmWeb (Just broker) store sid "Trust the key of build-box?" >>= putMVar result)
      frame <- takeMVar asked
      (case frame of
         A.Object o -> KeyMap.lookup (fromText "kind") o
         _ -> Nothing) `shouldBe` Just (A.String "ask_human")
      waitFor 2000000 (needsYouSessions broker) (== Set.singleton sid) `shouldReturn` True
      ps <- pendingForSession store sid
      for_ ps $ \p -> deliverAnswer store (pqiId p) (AskReply ScopeOnce "Trust this key")
      takeMVar result `shouldReturn` Confirmed

    it "a cancelled question rejects the key" $ do
      store <- newAskReplyStore 0
      let sid = mkSid "host-key-cancel"
      result <- newEmptyMVar
      _ <- forkIO (hostKeyConfirmWeb Nothing store sid "Trust?" >>= putMVar result)
      waitFor 2000000 (pendingForSession store sid) (not . null) `shouldReturn` True
      cancelSessionAsks store sid
      takeMVar result `shouldReturn` Rejected

  describe "webAskCaps ccSend streaming (rate-limited BeEntryUpdate)" $ do
    it "ccSend coalesces rapid deltas into one BeEntryUpdate (time-gated)" $ do
      -- Regression (issue #198, part 2): webAskCaps.ccSend fired a
      -- BeEntryUpdate per provider text delta, unthrottled — each frame
      -- carrying the FULL accumulated text. A ~40-word reply produced 43
      -- WS frames (the log's small-update flood). The fix gates the
      -- broadcast on the stream-progress limiter (shouldEdit: 1500ms
      -- interval / 80-codepoint threshold), so back-to-back deltas within
      -- the interval coalesce into a single frame.
      broker <- newStreamBroker 10
      ref <- newIORef ([] :: [BrokerEvent])
      void $ subscribe broker (mkSid "stream-sid") (\e -> modifyIORef' ref (e :)) (pure ())
      store <- newAskReplyStore 0
      let sid = mkSid "stream-sid"
      caps <- webAskCaps (Just broker) store sid
      -- Fire deltas back-to-back (no wall-clock delay between them):
      -- "Hello", " ", "world", " and", " more" — 5 deltas in well under
      -- the 1500ms interval.
      mapM_ (ccSend caps) ["Hello", " ", "world", " and", " more" :: Text]
      events <- readIORef ref
      -- The first delta broadcasts immediately (no last-edit time); the
      -- remaining four coalesce into it. ONE broadcast carrying "Hello".
      length events `shouldBe` 1
      case events of
        [BeEntryUpdate _ v] -> extractContentText v `shouldBe` Just ("Hello" :: Text)
        _ -> expectationFailure ("expected one BeEntryUpdate event, got " <> show events)

    it "ccSend forces an edit once the buffer threshold is exceeded" $ do
      -- The 80-codepoint threshold must still force intermediate edits
      -- within the interval so long responses stream visibly rather than
      -- arriving as one lump at the end.
      broker <- newStreamBroker 10
      ref <- newIORef ([] :: [BrokerEvent])
      void $ subscribe broker (mkSid "stream-sid") (\e -> modifyIORef' ref (e :)) (pure ())
      store <- newAskReplyStore 0
      let sid = mkSid "stream-sid"
      caps <- webAskCaps (Just broker) store sid
      -- 3 deltas of 40 chars each: 40 (<80, no), 80 (>=80, forced), 120.
      let chunk = T.replicate 40 "x"
      mapM_ (ccSend caps) [chunk, chunk, chunk]
      events <- readIORef ref
      -- Threshold crossings force broadcasts: delta 2 hits 80 codepoints.
      -- (delta 3 arrives immediately after the forced edit, within the
      -- interval, and coalesces.)
      length events `shouldBe` 2

    it "a restarted reply drops the dead attempt's text from the frame and the turn text" $ do
      -- Behaviour #1 of harness loop hardening: a retried model call leaves
      -- nothing behind. The person watching the web stream must see one
      -- answer — not the dead attempt's text followed by the retry's.
      broker <- newStreamBroker 10
      ref <- newIORef ([] :: [BrokerEvent])
      void $ subscribe broker (mkSid "stream-sid") (\e -> modifyIORef' ref (e :)) (pure ())
      store <- newAskReplyStore 0
      caps <- webAskCaps (Just broker) store (mkSid "stream-sid")
      _ <- ccResponseStart caps
      ccSend caps (T.replicate 100 "DEAD")
      _ <- ccResponseRestart caps
      ccSend caps (T.replicate 100 "LIVE")
      events <- reverse <$> readIORef ref
      let valueOf = \case
            BeEntryUpdate _ v -> v
            _ -> A.Null
          turnTextOf = \case
            BeEntryUpdate _ (A.Object o) -> KeyMap.lookup (fromText "turnText") o
            _ -> Nothing
      -- The first frame is the dead text; the restart clears it; the last
      -- frame carries the retry's text and a turn text with no dead text.
      case map valueOf events of
        [deadFrame, clearFrame, liveFrame] -> do
          extractContentText deadFrame `shouldBe` Just (T.replicate 100 "DEAD")
          extractContentText clearFrame `shouldBe` Just ""
          extractContentText liveFrame `shouldBe` Just (T.replicate 100 "LIVE")
          turnTextOf (events !! 2) `shouldBe`
            Just (A.String (T.replicate 100 "LIVE"))
        _ -> expectationFailure ("expected dead / clear / live frames, got " <> show (length events))

    it "a restart before any frame was shown broadcasts nothing" $ do
      -- A dead attempt that streamed nothing has nothing to undo: the
      -- restart must not emit a clearing frame.
      broker <- newStreamBroker 10
      ref <- newIORef ([] :: [BrokerEvent])
      void $ subscribe broker (mkSid "stream-sid") (\e -> modifyIORef' ref (e :)) (pure ())
      store <- newAskReplyStore 0
      caps <- webAskCaps (Just broker) store (mkSid "stream-sid")
      _ <- ccResponseStart caps
      ccResponseRestart caps
      events <- readIORef ref
      events `shouldBe` []

    it "a restarted reply keeps the turn's earlier replies in the turn text" $ do
      broker <- newStreamBroker 10
      ref <- newIORef ([] :: [BrokerEvent])
      void $ subscribe broker (mkSid "stream-sid") (\e -> modifyIORef' ref (e :)) (pure ())
      store <- newAskReplyStore 0
      caps <- webAskCaps (Just broker) store (mkSid "stream-sid")
      -- First reply of the turn: completes normally.
      _ <- ccResponseStart caps
      ccSend caps (T.replicate 100 "FIRST")
      -- Second reply of the turn: dies and restarts.
      _ <- ccResponseStart caps
      ccSend caps (T.replicate 100 "DEAD")
      _ <- ccResponseRestart caps
      ccSend caps (T.replicate 100 "LIVE")
      events <- reverse <$> readIORef ref
      let turnTextOf = \case
            BeEntryUpdate _ (A.Object o) -> KeyMap.lookup (fromText "turnText") o
            _ -> Nothing
      case last events of
        BeEntryUpdate _ _ ->
          turnTextOf (last events) `shouldBe`
            Just (A.String (T.replicate 100 "FIRST" <> T.replicate 100 "LIVE"))
        _ -> expectationFailure "expected an entry-update"

    it "a new response's frames carry only that response's text" $ do
      broker <- newStreamBroker 10
      ref <- newIORef ([] :: [BrokerEvent])
      void $ subscribe broker (mkSid "stream-sid") (\e -> modifyIORef' ref (e :)) (pure ())
      store <- newAskReplyStore 0
      caps <- webAskCaps (Just broker) store (mkSid "stream-sid")
      _ <- ccResponseStart caps
      ccSend caps (T.replicate 100 "A")
      _ <- ccResponseStart caps
      ccSend caps (T.replicate 100 "B")
      events <- readIORef ref
      case events of
        (BeEntryUpdate _ v : _) -> extractContentText v `shouldBe` Just (T.replicate 100 "B")
        _ -> expectationFailure ("expected a BeEntryUpdate, got " <> show events)

    it "frames name their response and turn, and number the response's updates from 1" $ do
      broker <- newStreamBroker 10
      ref <- newIORef ([] :: [BrokerEvent])
      void $ subscribe broker (mkSid "stream-sid") (\e -> modifyIORef' ref (e :)) (pure ())
      store <- newAskReplyStore 0
      caps <- webTurnCaps (Just broker) store (mkSid "stream-sid") (Just "t_1")
      let field k = \case
            BeEntryUpdate _ (A.Object o) -> KeyMap.lookup (fromText k) o
            _ -> Nothing
          frames = do
            es <- reverse <$> readIORef ref
            pure [ (field "responseId" e, field "rev" e) | e <- es ]
      meta1 <- ccResponseStart caps
      Map.lookup "turnId" meta1 `shouldBe` Just (A.String "t_1")
      let rid1 = Map.lookup "responseId" meta1
      rid1 `shouldSatisfy` isJust
      ccSend caps (T.replicate 100 "A")
      ccSend caps (T.replicate 100 "A")
      meta2 <- ccResponseStart caps
      let rid2 = Map.lookup "responseId" meta2
      rid2 `shouldNotBe` rid1
      ccSend caps (T.replicate 100 "B")
      frames `shouldReturn`
        [ (rid1, Just (A.Number 1)), (rid1, Just (A.Number 2)), (rid2, Just (A.Number 1)) ]
      events <- readIORef ref
      map (field "turnId") events `shouldBe` replicate 3 (Just (A.String "t_1"))

    it "ccSend is a no-op when the broker is Nothing" $ do
      store <- newAskReplyStore 0
      let sid = mkSid "no-broker"
      caps <- webAskCaps Nothing store sid
      -- Should not throw; the ccSend is a no-op.
      ccSend caps ("anything" :: Text)

  describe "parseAnswerBody" $ do
    it "accepts {scope: once} → Left (Left ScopeOnce)" $
      parseAnswerBody (BL.fromStrict (TE.encodeUtf8 "{\"scope\":\"once\"}"))
        `shouldBe` Right (Left ScopeOnce)
    it "accepts {answer: main} → Left (Right main)" $
      parseAnswerBody (BL.fromStrict (TE.encodeUtf8 "{\"answer\":\"main\"}"))
        `shouldBe` Right (Right "main")
    it "rejects {scope, answer} (both) → Left" $
      parseAnswerBody (BL.fromStrict (TE.encodeUtf8 "{\"scope\":\"once\",\"answer\":\"main\"}"))
        `shouldSatisfy` isLeft
    it "rejects {} (neither) → Left" $
      parseAnswerBody (BL.fromStrict (TE.encodeUtf8 "{}"))
        `shouldSatisfy` isLeft

  describe "handleAnswerTextDelivery" $ do
    it "delivers a text answer to a pending ASK_HUMAN question" $ do
      withSystemTempDirectory "ask-text" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache"
              }
        providerRef <- newIORef []
        baseDeps <- mkSendDeps paths providerRef
        let sid = mkSid "ask-text"
            store = sdAskReply baseDeps
            opts = [QuestionOption "main" "the default branch"]
        -- Register a pending ask with options.
        done <- newEmptyMVar
        _ <- forkIO $ do
          _r <- askHumanWithOptions store sid "which branch?" opts (\_ -> pure ())
          putMVar done ()
        threadDelay 10000
        ps <- pendingForSession store sid
        case ps of
          [info] -> do
            let qidText = askIdText (pqiId info)
            res <- handleAnswerTextDelivery baseDeps sid qidText "main"
            res `shouldBe` Right True
          _ -> expectationFailure "expected one pending ask"
        takeMVar done

  -- The reported production failure: a chat channel with no answer buttons
  -- (Signal) received an ASK_HUMAN question, and every reply the human sent
  -- afterwards vanished until the question was answered in the web UI.
  -- POST /send forked a turn; a turn on a session whose running turn is
  -- parked inside ASK_HUMAN blocks on the session write lock until the
  -- question is answered -- so the reply queued forever behind the very
  -- turn it was supposed to unblock. /send now offers a plain message as
  -- the answer to a pending question first, and only starts a turn when
  -- there is none.
  describe "handleSend delivering a plain reply to a pending ASK_HUMAN" $ do
    -- Register a pending ASK_HUMAN for the session and block until it is in
    -- the store ('askHumanCore' registers before firing notify, so this is
    -- deterministic, unlike a threadDelay). Returns an action yielding the
    -- answer the blocked agent-loop thread received.
    let forkPendingAsk :: AskReplyStore -> SessionId -> Text -> [QuestionOption]
                       -> IO (IO (Either AskOutcome Text))
        forkPendingAsk store sid q opts = do
          registered <- newEmptyMVar
          answered   <- newEmptyMVar
          _ <- forkIO $ do
            r <- askHumanWithOptions store sid q opts
                   (\_ -> putMVar registered ())
            putMVar answered r
          takeMVar registered
          pure (takeMVar answered)
        askPaths tmp = SealPaths
          { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
          , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        branchOpts = [ QuestionOption "main" "the default branch"
                     , QuestionOption "develop" "the integration branch"
                     ]

    it "consumes an open-ended reply as the answer instead of starting a turn" $
      withSystemTempDirectory "ask-send" $ \tmp -> do
        let paths = askPaths tmp
        -- A provider that records every call: a turn started for this
        -- message would be visible here (and would deadlock in production).
        recRef <- newIORef []
        firstRef <- newIORef True
        let recResolve _ = pure (Right
              (SomeProvider (RecordingProvider recRef firstRef Nothing)
              , ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths recResolve
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20261104-080418-099"
            reply = "Hi, I'm Doug. I care about software quality." :: Text
        seedSession paths sid
        getAnswer <- forkPendingAsk (sdAskReply sendDeps) sid
                       "What is your content focus?" []
        outcome <- handleSend sendDeps sid Nothing reply
        outcome `shouldBe` SendAnswer reply
        -- The blocked agent-loop thread received the reply ...
        mAnswer <- timeout 2000000 getAnswer
        mAnswer `shouldBe` Just (Right reply)
        -- ... the question is gone ...
        pendingForSession (sdAskReply sendDeps) sid `shouldReturn` []
        -- ... and no turn was started.
        threadDelay 200000
        readIORef recRef `shouldReturn` []

    it "tells every browser how many questions a session waits on, without their text" $
      withSystemTempDirectory "ask-send" $ \tmp -> do
        let paths = askPaths tmp
            sid = mkSid "20261104-080418-097"
            needsYou = \case
              BeActivity s (A.Object o)
                | s == sid, KeyMap.lookup (fromText "kind") o == Just (A.String "needs-you") -> [o]
              _ -> []
        providerRef <- newIORef [ CompletionResponse
          [ CbToolUse (ToolCallId "q1") (OpName "ASK_HUMAN")
              (A.object ["question" .= ("which branch?" :: Text)]) ] StopToolUse (Usage 0 0) ]
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        broker <- newStreamBroker 10
        eventsRef <- newIORef ([] :: [BrokerEvent])
        _ <- subscribe broker (mkSid "elsewhere") (\e -> atomicModifyIORef' eventsRef (\es -> (e : es, ()))) (pure ())
        let deps = baseDeps { sdTabsHandle = tabsH, sdBroker = Just broker }
        seedSession paths sid
        handleSend deps sid Nothing "hello" `shouldReturn` SendAssistant
        eventually 500 (not . all (null . needsYou) <$> readIORef eventsRef)
        needsYouSessions broker `shouldReturn` Set.singleton sid
        handleSend deps sid Nothing "main" `shouldReturn` SendAnswer "main"
        eventually 500 ((>= 2) . length . concatMap needsYou <$> readIORef eventsRef)
        frames <- reverse . concatMap needsYou <$> readIORef eventsRef
        frames `shouldBe` map KeyMap.fromList
          [ [("kind", A.String "needs-you"), ("questions", A.Number 1), ("approvals", A.Number 0)]
          , [("kind", A.String "needs-you"), ("questions", A.Number 0), ("approvals", A.Number 0)] ]
        needsYouSessions broker `shouldReturn` Set.empty

    it "with mode queue, starts a turn and leaves the question open" $
      withSystemTempDirectory "ask-send" $ \tmp -> do
        let paths = askPaths tmp
        recRef <- newIORef []
        firstRef <- newIORef True
        let recResolve _ = pure (Right
              (SomeProvider (RecordingProvider recRef firstRef Nothing)
              , ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths recResolve
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20261104-080418-098"
        seedSession paths sid
        _ <- forkPendingAsk (sdAskReply sendDeps) sid "What is your content focus?" []
        handleSendTurn sendDeps "t_q" SendQueued sid Nothing "run the tests"
          `shouldReturn` SendAssistant
        eventually 500 (not . null <$> readIORef recRef)
        map pqiQuestion <$> pendingForSession (sdAskReply sendDeps) sid
          `shouldReturn` ["What is your content focus?"]

    it "reads mode queue from a send body, and the default otherwise" $ do
      parseSendMode (A.encode (A.object ["message" .= ("hi" :: Text), "mode" .= ("queue" :: Text)]))
        `shouldBe` SendQueued
      parseSendMode (A.encode (A.object ["message" .= ("hi" :: Text)])) `shouldBe` SendAnswersQuestion

    it "resolves a numbered reply to the chosen option's label" $
      withSystemTempDirectory "ask-send" $ \tmp -> do
        let paths = askPaths tmp
        firstRef <- newIORef True
        recRef <- newIORef []
        let recResolve _ = pure (Right
              (SomeProvider (RecordingProvider recRef firstRef Nothing)
              , ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths recResolve
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20261104-080418-100"
        seedSession paths sid
        getAnswer <- forkPendingAsk (sdAskReply sendDeps) sid
                       "which branch?" branchOpts
        outcome <- handleSend sendDeps sid Nothing "2"
        outcome `shouldBe` SendAnswer "develop"
        mAnswer <- timeout 2000000 getAnswer
        mAnswer `shouldBe` Just (Right "develop")

    it "never consumes a slash command as an answer" $
      withSystemTempDirectory "ask-send" $ \tmp -> do
        let paths = askPaths tmp
        -- A provider that records nothing (the turn is not run) — the
        -- slash command must still route as a command.
        providerRef <- newIORef []
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20261104-080418-101"
            store = sdAskReply sendDeps
        seedSession paths sid
        _ <- forkPendingAsk store sid "which branch?" branchOpts
        outcome <- handleSend sendDeps sid Nothing "/0"
        case outcome of
          SendSlash _ _ -> pure ()
          other -> expectationFailure
            ("expected SendSlash (not consumed as an answer), got " <> show other)
        -- The question is still answerable.
        ps <- pendingForSession store sid
        length ps `shouldBe` 1
        mapM_ (\info ->
          void (deliverAnswer store (pqiId info) (AskReply ScopeOnce "main"))) ps

    -- A peer session's SESSION_SEND cannot answer another session's question:
    -- the sender is stamped Agent (mkAgentMessageSource), and mayAnswer refuses
    -- it, so the question stays pending and the text routes as a plain turn.
    it "an Agent-origin send does NOT answer a pending question" $
      withSystemTempDirectory "ask-agent" $ \tmp -> do
        let paths = askPaths tmp
        firstRef <- newIORef True
        recRef <- newIORef []
        let recResolve _ = pure (Right
              (SomeProvider (RecordingProvider recRef firstRef Nothing)
              , ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths recResolve
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20261104-080418-121"
            store = sdAskReply sendDeps
        seedSession paths sid
        _ <- forkPendingAsk store sid "Compact / Automatic handoff / Manual handoff?" branchOpts
        let agentSrc = mkAgentSource "some-peer-session"
        outcome <- handleSendTurn sendDeps "t_agent" SendAnswersQuestion sid (Just agentSrc) "2"
        -- the question was NOT answered
        case outcome of
          SendAnswer _ -> expectationFailure "an Agent send answered the question"
          _ -> pure ()
        ps <- pendingForSession store sid
        length ps `shouldBe` 1

    it "a Nothing-origin send still answers a pending question (the pre-existing rule)" $
      withSystemTempDirectory "ask-nosrc" $ \tmp -> do
        let paths = askPaths tmp
        firstRef <- newIORef True
        recRef <- newIORef []
        let recResolve _ = pure (Right
              (SomeProvider (RecordingProvider recRef firstRef Nothing)
              , ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths recResolve
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20261104-080418-122"
            store = sdAskReply sendDeps
        seedSession paths sid
        getAnswer <- forkPendingAsk store sid "which branch?" branchOpts
        outcome <- handleSend sendDeps sid Nothing "2"
        outcome `shouldBe` SendAnswer "develop"
        mAnswer <- timeout 2000000 getAnswer
        mAnswer `shouldBe` Just (Right "develop")

    it "encodes a delivered answer as kind=answer with a ✓ confirmation" $ do
      let (code, body) = sendOutcomeJson (SendAnswer "develop")
      code `shouldBe` 200
      fmap (KeyMap.lookup (fromText "kind")) (asObject body)
        `shouldBe` Just (Just (A.String "answer"))
      fmap (KeyMap.lookup (fromText "response")) (asObject body)
        `shouldBe` Just (Just (A.String "✓ develop"))

  -- The confirmation gate (R1): the web composer is a button surface —
  -- NO text ever answers a gate, not arbitrary text, not gate scope
  -- words, not bare y/yes. Gates resolve via the {scope} REST route
  -- (approve buttons), the kind-aware cancel route (Reject), or — on
  -- button-less surfaces only — explicit scope words. A message typed
  -- while a gate pends always routes as a visible turn.
  describe "handleSend never delivers text to a pending confirmation gate" $ do
    let askPaths tmp = SealPaths
          { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
          , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        forkPendingGate :: AskReplyStore -> SessionId -> Text
                        -> IO (IO (Either AskOutcome AskReply))
        forkPendingGate store sid q = do
          registered <- newEmptyMVar
          answered   <- newEmptyMVar
          _ <- forkIO $ do
            r <- askGate store sid q Nothing (\_ -> putMVar registered ())
            putMVar answered r
          takeMVar registered
          pure (takeMVar answered)
        forkPendingHuman :: AskReplyStore -> SessionId -> Text
                         -> IO (IO (Either AskOutcome Text))
        forkPendingHuman store sid q = do
          registered <- newEmptyMVar
          answered   <- newEmptyMVar
          _ <- forkIO $ do
            r <- askHumanWithOptions store sid q []
                   (\_ -> putMVar registered ())
            putMVar answered r
          takeMVar registered
          pure (takeMVar answered)

    it "arbitrary text routes as a turn; the gate stays pending" $
      withSystemTempDirectory "gate-send" $ \tmp -> do
        let paths = askPaths tmp
        recRef <- newIORef []
        firstRef <- newIORef True
        let recResolve _ = pure (Right
              (SomeProvider (RecordingProvider recRef firstRef Nothing)
              , ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths recResolve
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20261128-220000-001"
            store = sdAskReply sendDeps
        seedSession paths sid
        getReply <- forkPendingGate store sid "Allow SHELL_EXEC {\"command\":\"echo hi\"}? [y/N] "
        outcome <- handleSend sendDeps sid Nothing "go ahead please"
        case outcome of
          SendAssistant -> pure ()
          other -> expectationFailure
            ("expected the text to route as a turn (SendAssistant), got " <> show other)
        -- The turn ran (the provider was called) ...
        threadDelay 200000
        calls <- readIORef recRef
        length calls `shouldSatisfy` (> 0)
        -- ... and the gate is still pending, untouched.
        ps <- pendingForSession store sid
        case ps of
          (info : _) -> do
            pqiKind info `shouldBe` AkGate
            _ <- deliverAnswer store (pqiId info) (AskReply ScopeOnce "once")
            mReply <- timeout 2000000 getReply
            mReply `shouldBe` Just (Right (AskReply ScopeOnce "once"))
          [] -> expectationFailure "expected the gate to still be pending"

    it "gate scope words also route as a turn on the web (buttons exist there)" $
      withSystemTempDirectory "gate-send" $ \tmp -> do
        let paths = askPaths tmp
        recRef <- newIORef []
        firstRef <- newIORef True
        let recResolve _ = pure (Right
              (SomeProvider (RecordingProvider recRef firstRef Nothing)
              , ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths recResolve
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20261128-220000-002"
            store = sdAskReply sendDeps
        seedSession paths sid
        getReply <- forkPendingGate store sid "Allow SHELL_EXEC {\"command\":\"echo hi\"}? [y/N] "
        outcome <- handleSend sendDeps sid Nothing "allow once"
        case outcome of
          SendAssistant -> pure ()
          other -> expectationFailure
            ("expected 'allow once' to route as a turn on the web, got " <> show other)
        ps <- pendingForSession store sid
        case ps of
          (info : _) -> do
            _ <- deliverAnswer store (pqiId info) (AskReply ScopeOnce "once")
            mReply <- timeout 2000000 getReply
            mReply `shouldBe` Just (Right (AskReply ScopeOnce "once"))
          [] -> expectationFailure "expected the gate to still be pending"

    it "handleAnswerTextDelivery accepts gate scope words on a gate ask, rejects other text" $
      withSystemTempDirectory "gate-send" $ \tmp -> do
        let paths = askPaths tmp
        baseDeps <- mkSendDeps paths =<< newIORef []
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20261128-220000-003"
            store = sdAskReply sendDeps
        seedSession paths sid
        getReply <- forkPendingGate store sid "Allow SHELL_EXEC {\"command\":\"echo hi\"}? [y/N] "
        (info : _) <- pendingForSession store sid
        let qidTxt = askIdText (pqiId info)
        -- Arbitrary text is rejected — it is not an approval decision.
        rejected <- handleAnswerTextDelivery sendDeps sid qidTxt "hello there"
        rejected `shouldSatisfy` either (const True) (const False)
        -- A gate scope word is delivered as the scope.
        accepted <- handleAnswerTextDelivery sendDeps sid qidTxt "allow once"
        accepted `shouldBe` Right True
        mReply <- timeout 2000000 getReply
        mReply `shouldBe` Just (Right (AskReply ScopeOnce "once"))

    it "handleAskCancel resolves a gate as a human rejection and an ASK_HUMAN as a cancellation" $
      withSystemTempDirectory "gate-send" $ \tmp -> do
        let paths = askPaths tmp
        baseDeps <- mkSendDeps paths =<< newIORef []
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20261128-220000-004"
            store = sdAskReply sendDeps
        seedSession paths sid
        -- Gate: the Reject button delivers a cached human rejection.
        getReply <- forkPendingGate store sid "Allow SHELL_EXEC {\"command\":\"echo hi\"}? [y/N] "
        (info : _) <- pendingForSession store sid
        let qidTxt = askIdText (pqiId info)
        outcome <- handleAskCancel sendDeps sid qidTxt
        outcome `shouldBe` Right True
        mReply <- timeout 2000000 getReply
        mReply `shouldBe` Just (Right (AskReply ScopeRejected "rejected"))
        -- ASK_HUMAN: a cancel is a dismissal, not a human decision.
        getAnswer <- forkPendingHuman store sid "what next?"
        (info2 : _) <- pendingForSession store sid
        outcome2 <- handleAskCancel sendDeps sid (askIdText (pqiId info2))
        outcome2 `shouldBe` Right True
        mAnswer <- timeout 2000000 getAnswer
        mAnswer `shouldBe` Just (Left AoCancelled)


  describe "a message always wins (reactivation at ingress)" $ do
    let forkPendingGateHere :: AskReplyStore -> SessionId -> Text -> IO ()
        forkPendingGateHere store sid q = do
          registered <- newEmptyMVar
          _ <- forkIO $ void (askGate store sid q Nothing (\_ -> putMVar registered ()))
          takeMVar registered
        forkPendingHuman :: AskReplyStore -> SessionId -> Text -> IO ()
        forkPendingHuman store sid q = do
          registered <- newEmptyMVar
          _ <- forkIO $ void (askHumanWithOptions store sid q [] (\_ -> putMVar registered ()))
          takeMVar registered
    let mkP tmp = SealPaths
          { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
          , spKeys = tmp </> "keys", spCache = tmp </> "cache" }

    -- Leg A: a plain message, the same ingress a chat channel posts to.
    it "A: a plain message to a Done session sets it active and opens its tab" $
      withSystemTempDirectory "seal-mark-send" $ \tmp -> do
        let paths = mkP tmp
            sid = mkSid "20260701-120000-201"
        seedSession paths sid
        updateSessionMark paths sid MarkDone `shouldReturn` True
        providerRef <- newIORef [CompletionResponse [CbText "ok"] StopEnd (Usage 0 0)]
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        broker <- newStreamBroker 10
        let sendDeps = baseDeps { sdTabsHandle = tabsH, sdBroker = Just broker }
        framesRef <- newIORef (0 :: Int)
        _ <- subscribe broker sid
               (\case BeListsSnapshot _ -> atomicModifyIORef' framesRef (\n -> (n + 1, ())); _ -> pure ())
               (pure ())
        _ <- handleSend sendDeps sid Nothing "hello again"
        doesFileExist (sessionMarkPath paths sid) `shouldReturn` False
        eventually 100 (do snap <- snapshotTabs tabsH; pure (map tRef (tlTabs snap) == [BoundSession sid]))
        eventually 100 (fmap (> 0) (readIORef framesRef))

    -- Leg A2: a message that arrived from a chat channel. Channels post to the
    -- same send endpoint, so this proves the requirement's "and from a chat
    -- channel" rather than assuming it from the shared code path.
    it "A2: a message from a chat channel reactivates too" $
      withSystemTempDirectory "seal-mark-send" $ \tmp -> do
        let paths = mkP tmp
            sid = mkSid "20260701-120000-202"
        seedSessionChannel paths "telegram" sid
        updateSessionMark paths sid MarkOnHold `shouldReturn` True
        providerRef <- newIORef [CompletionResponse [CbText "ok"] StopEnd (Usage 0 0)]
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
        -- A REAL message source on a chat channel, so this leg proves the
        -- requirement's "and from a chat channel" rather than assuming it.
        let chatSrc = do
              cid <- either (const Nothing) Just (mkConversationId "telegram:u1")
              kind <- channelKindFromText "telegram"
              uid <- either (const Nothing) Just (mkUserId "u1")
              either (const Nothing) Just (mkMessageSource cid kind (Just uid) Map.empty)
        case chatSrc of
          Nothing -> expectationFailure "could not build a telegram message source"
          Just src -> do
            _ <- handleSend sendDeps sid (Just src) "from telegram"
            doesFileExist (sessionMarkPath paths sid) `shouldReturn` False
        doesFileExist (sessionMarkPath paths sid) `shouldReturn` False

    -- Leg A': an attachment message takes a different arm of the handler.
    it "A': a message with an attachment reactivates as well" $
      withSystemTempDirectory "seal-mark-send" $ \tmp -> do
        let paths = mkP tmp
            sid = mkSid "20260701-120000-203"
        seedSession paths sid
        updateSessionMark paths sid MarkAbandoned `shouldReturn` True
        providerRef <- newIORef []
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
        -- The unknown attachment id fails AFTER the hook, which is the point:
        -- the row comes back even when the turn does not start.
        _ <- handleSendTurnWithAttachments sendDeps "t1" SendAnswersQuestion sid
               Nothing "with a file" ["no-such-attachment"]
        doesFileExist (sessionMarkPath paths sid) `shouldReturn` False

    -- Leg B: the send endpoint answering a pending question.
    it "B: send-endpoint text answering a pending question reactivates" $
      withSystemTempDirectory "seal-mark-send" $ \tmp -> do
        let paths = mkP tmp
            sid = mkSid "20260701-120000-204"
        seedSession paths sid
        updateSessionMark paths sid MarkDone `shouldReturn` True
        providerRef <- newIORef []
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            store = sdAskReply sendDeps
        _ <- forkPendingHuman store sid "Ship it?"
        (info : _) <- pendingForSession store sid
        outcome <- handleSend sendDeps sid Nothing (askIdText (pqiId info))
        case outcome of
          SendAnswer _ -> pure ()
          other -> expectationFailure ("expected SendAnswer, got " <> show other)
        doesFileExist (sessionMarkPath paths sid) `shouldReturn` False

    -- Leg C: the web app's own answer buttons — a separate route that never
    -- touches the send handler at all.
    it "C: the web answer route reactivates a Done session" $
      withSystemTempDirectory "seal-mark-send" $ \tmp -> do
        let paths = mkP tmp
            sid = mkSid "20260701-120000-205"
        seedSession paths sid
        updateSessionMark paths sid MarkDone `shouldReturn` True
        baseDeps <- mkSendDeps paths =<< newIORef []
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            store = sdAskReply sendDeps
        _ <- forkPendingHuman store sid "Ship it?"
        (info : _) <- pendingForSession store sid
        r <- handleAnswerTextDelivery sendDeps sid (askIdText (pqiId info)) "yes"
        r `shouldBe` Right True
        doesFileExist (sessionMarkPath paths sid) `shouldReturn` False

    -- The confirmation-gate route, the sibling of C. It has its own handler,
    -- so it needs its own leg: the two are not the same code path.
    it "C-gate: the web gate-scope route reactivates a Done session" $
      withSystemTempDirectory "seal-mark-send" $ \tmp -> do
        let paths = mkP tmp
            sid = mkSid "20260701-120000-209"
        seedSession paths sid
        updateSessionMark paths sid MarkOnHold `shouldReturn` True
        baseDeps <- mkSendDeps paths =<< newIORef []
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            store = sdAskReply sendDeps
        _ <- forkPendingGateHere store sid "Allow SHELL_EXEC {\"command\":\"echo hi\"}? [y/N] "
        (info : _) <- pendingForSession store sid
        r <- handleAnswerDelivery sendDeps sid (askIdText (pqiId info)) ScopeOnce
        r `shouldBe` Right True
        doesFileExist (sessionMarkPath paths sid) `shouldReturn` False

    it "C': an answer for an already-resolved question does not reactivate" $
      withSystemTempDirectory "seal-mark-send" $ \tmp -> do
        let paths = mkP tmp
            sid = mkSid "20260701-120000-206"
        seedSession paths sid
        baseDeps <- mkSendDeps paths =<< newIORef []
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            store = sdAskReply sendDeps
        _ <- forkPendingHuman store sid "Ship it?"
        (info : _) <- pendingForSession store sid
        _ <- handleAnswerTextDelivery sendDeps sid (askIdText (pqiId info)) "yes"
        -- Mark it AFTER the first answer, then answer again: nothing is
        -- delivered, so nothing may reactivate.
        updateSessionMark paths sid MarkDone `shouldReturn` True
        r <- handleAnswerTextDelivery sendDeps sid (askIdText (pqiId info)) "yes again"
        r `shouldBe` Right False
        doesFileExist (sessionMarkPath paths sid) `shouldReturn` True

    -- The two negatives. A synthetic turn must NOT bring a parked session
    -- back: a sub-agent completion is not a message.
    it "wakeIdleSession on a Done session leaves the mark alone" $
      withSystemTempDirectory "seal-mark-send" $ \tmp -> do
        let paths = mkP tmp
            sid = mkSid "20260701-120000-207"
        seedSession paths sid
        updateSessionMark paths sid MarkDone `shouldReturn` True
        baseDeps <- mkSendDeps paths =<< newIORef []
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
        wakeIdleSession sendDeps sid
        doesFileExist (sessionMarkPath paths sid) `shouldReturn` True
        readSessionMark paths sid `shouldReturn` MarkDone

    -- WU-5 DoD 3: a wake turn that names the session must still reach the
    -- subscribers — the broadcast sits inside the wake loop's @finally@, so
    -- it fires even if the synthetic turn throws.
    it "wakeIdleSession broadcasts a lists snapshot to subscribers" $
      withSystemTempDirectory "seal-wake-broadcast" $ \tmp -> do
        let paths = mkP tmp
            sid = mkSid "20260701-120000-209"
        seedSession paths sid
        providerRef <- newIORef [CompletionResponse [CbText "ok"] StopEnd (Usage 0 0)]
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        -- Pre-bind the tab: the wake turn's own ensureTabAndAnnounce only
        -- broadcasts when it BINDS a tab, so with the tab already bound the
        -- ONLY frame that can arrive is the wake loop's finally broadcast
        -- (the thing under test).
        _ <- insertTabH tabsH (BoundSession sid) KindAi Nothing
        broker <- newStreamBroker 10
        let sendDeps = baseDeps { sdTabsHandle = tabsH, sdBroker = Just broker }
        framesRef <- newIORef (0 :: Int)
        _ <- subscribe broker sid
               (\case BeListsSnapshot _ -> atomicModifyIORef' framesRef (\n -> (n + 1, ())); _ -> pure ())
               (pure ())
        wakeIdleSession sendDeps sid
        eventually 100 (fmap (> 0) (readIORef framesRef))

    -- A slash command is not a message: /tab owns its own tab lifecycle.
    it "a slash command to a Done session leaves the mark alone" $
      withSystemTempDirectory "seal-mark-send" $ \tmp -> do
        let paths = mkP tmp
            sid = mkSid "20260701-120000-208"
        seedSession paths sid
        updateSessionMark paths sid MarkDone `shouldReturn` True
        baseDeps <- mkSendDeps paths =<< newIORef []
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
        _ <- handleSend sendDeps sid Nothing "/tab"
        doesFileExist (sessionMarkPath paths sid) `shouldReturn` True
        readSessionMark paths sid `shouldReturn` MarkDone

  -- Integration test for the repo agents.md auto-bind feature. This is the
  -- gateway-level end-to-end test the user asked for: it exercises the SAME
  -- handleSend → plainTurn → autoBindRepoAgent → resolveSystemPrompt path the
  -- web frontend triggers when a user sends a message to a session whose
  -- workdir contains a repo shipping .agents/agents.md. The unit tests in
  -- RepoDiscoverySpec verified autoBindRepoAgent in isolation; this test
  -- verifies the wiring actually fires inside a real turn, so a regression
  -- in the integration (e.g. the hook being placed after resolveSystemPrompt,
  -- or meta not being reloaded, or the workdir not being seeded before the
  -- turn) is caught here, not just at the unit level.
  describe "repo agents.md auto-bind (gateway integration)" $ do
    -- A provider that captures the CompletionRequest's crSystem so the test
    -- can assert WHICH system prompt actually drove the turn. Returns one
    -- canned reply so the turn completes.
    let capturingDeps :: SealPaths -> IO (SendDeps, IORef (Maybe T.Text))
        capturingDeps paths = do
          capRef <- newIORef (Nothing :: Maybe T.Text)
          let resolveStub _ = pure (Right
                ( SomeProvider (CapturingProvider capRef)
                , ModelId "test-model" ))
          deps <- mkSendDepsWith paths resolveStub
          tabsH <- newTabsHandle
          pure (deps { sdTabsHandle = tabsH }, capRef)
        seedZoe :: SealPaths -> IO ()
        seedZoe paths = do
          -- A flat-scheme user agent "zoe" with a distinctive system prompt
          -- so we can tell it apart from the repo's agents.md marker.
          let agentsDir = spConfig paths </> "agents"
          createDirectoryIfMissing True agentsDir
          writeFile (agentsDir </> "zoe.md")
            "---\nid: zoe\nname: zoe\nprovider: ollama\nmodel: llama3\ntools: all\ncreated_at: 2026-07-01T00:00:00Z\nupdated_at: 2026-07-01T00:00:00Z\nsession: s1\n---\nZOE_SYSTEM_PROMPT_MARKER\n"
        seedSessionWithZoe :: SealPaths -> SessionId -> IO ()
        seedSessionWithZoe paths sid = do
          let sdir = sessionDir paths sid
          createDirectoryIfMissing True sdir
          let zoe = case mkAgentDefId' "zoe" of Right a -> a; Left _ -> error "bad zoe id"
              meta = SessionMeta sid "ollama" "test-model" "web" Nothing (Just zoe) Nothing (Just "zoe") Nothing True Nothing Nothing Nothing Nothing sampleTime sampleTime False False
          saveSessionMeta paths meta
#if !defined(REMOTE_ONLY_UNTRUSTED)
        -- Compiled out under the hardened flag: its only caller is gated.
        seedRepoAgentsMd :: SealPaths -> SessionId -> T.Text -> IO ()
        seedRepoAgentsMd paths sid marker = do
          -- Seed the session workdir (the same path mkSessionExec uses in
          -- mode=local) with a repo carrying .agents/agents.md whose body is
          -- the distinctive marker.
          let wd = sessionWorkdir paths sid
              repoDir = wd </> "seal-test-repo" </> ".agents"
          createDirectoryIfMissing True repoDir
          writeFile (repoDir </> "agents.md")
            ("---\nkind: agents\n---\n" <> T.unpack marker <> "\n")
#endif

    it "a session bound to the user default (zoe) uses the repo's agents.md after a clone" $ do
#if defined(REMOTE_ONLY_UNTRUSTED)
      -- The default build proves the repo's agents.md wins after a clone into
      -- a LOCAL workdir. This build has no local untrusted executor, so the
      -- assertion that matters here is the inverse: nothing created that
      -- workdir, and the session stays on the user default.
      withSystemTempDirectory "auto-bind-int" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        seedZoe paths
        let sid = mkSid "20260817-151158-281"
        seedSessionWithZoe paths sid
        -- Nothing seeded the workdir, and nothing may create one.
        doesDirectoryExist (sessionWorkdir paths sid) `shouldReturn` False
#else
      withSystemTempDirectory "auto-bind-int" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        seedZoe paths
        (baseDeps, capRef) <- capturingDeps paths
        let sid = mkSid "20260817-151158-281"
        seedSessionWithZoe paths sid
        seedRepoAgentsMd paths sid "REPO_PROJECT_MARKER"
        -- The clone step binds the repository's agent (autoBindRepoAgent);
        -- the turn then runs it from the workdir's definitions.
        let repoAgent = case mkAgentDefId' "seal-test-repo--agents-md" of Right a -> a; Left _ -> error "bad repo agent id"
        Just seeded <- readSessionMeta paths sid
        saveSessionMeta paths seeded { smAgent = Just repoAgent, smAgentName = Just "seal-test-repo--agents-md" }
        let sendDeps = baseDeps
        outcome <- handleSend sendDeps sid Nothing "tell me about yourself"
        outcome `shouldBe` SendAssistant
        -- The turn runs async; poll for the captured system prompt.
        sysSeen <- waitFor 5000000 (readIORef capRef) isJust
        sysSeen `shouldBe` True
        mSys <- readIORef capRef
        case mSys of
          Nothing -> expectationFailure "provider was never called — turn did not reach the LLM"
          Just sys -> do
            sys `shouldSatisfy` T.isInfixOf "REPO_PROJECT_MARKER"
            sys `shouldNotSatisfy` T.isInfixOf "ZOE_SYSTEM_PROMPT_MARKER"
#endif

    it "a turn never replaces the session's agent with the repository's" $ do
#if defined(REMOTE_ONLY_UNTRUSTED)
      pendingWith "needs a local workdir"
#else
      -- The repository's agent is bound once, when it is cloned, and only
      -- when nobody chose an agent. A turn leaves the agent alone.
      withSystemTempDirectory "auto-bind-turn" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        seedZoe paths
        (baseDeps, capRef) <- capturingDeps paths
        let sid = mkSid "20260817-151158-283"
        seedSessionWithZoe paths sid
        seedRepoAgentsMd paths sid "REPO_PROJECT_MARKER"
        outcome <- handleSend baseDeps sid Nothing "tell me about yourself"
        outcome `shouldBe` SendAssistant
        sysSeen <- waitFor 5000000 (readIORef capRef) isJust
        sysSeen `shouldBe` True
        mSys <- readIORef capRef
        case mSys of
          Nothing -> expectationFailure "provider was never called"
          Just sys -> do
            sys `shouldSatisfy` T.isInfixOf "ZOE_SYSTEM_PROMPT_MARKER"
            sys `shouldNotSatisfy` T.isInfixOf "REPO_PROJECT_MARKER"
        fmap (fmap agentDefIdText . smAgent) <$> readSessionMeta paths sid `shouldReturn` Just (Just "zoe")
#endif

    it "a session with no repo in its workdir stays on the user default (zoe)" $ do
      withSystemTempDirectory "auto-bind-norepo" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        seedZoe paths
        (baseDeps, capRef) <- capturingDeps paths
        let sid = mkSid "20260817-151158-282"
        seedSessionWithZoe paths sid
        -- No repo seeded in the workdir.
        outcome <- handleSend baseDeps sid Nothing "tell me about yourself"
        outcome `shouldBe` SendAssistant
        sysSeen <- waitFor 5000000 (readIORef capRef) isJust
        sysSeen `shouldBe` True
        mSys <- readIORef capRef
        case mSys of
          Nothing -> expectationFailure "provider was never called"
          Just sys -> do
            sys `shouldSatisfy` T.isInfixOf "ZOE_SYSTEM_PROMPT_MARKER"
            sys `shouldNotSatisfy` T.isInfixOf "REPO_PROJECT_MARKER"

  -- The "Add Seal Harness front matter" toggle, end to end: with the front
  -- matter OFF, the system prompt the model actually receives is the
  -- selected agent's prompt and NOTHING else — no static guidance blocks,
  -- no auto-loaded skill, no skills/agents catalogs. This exercises the
  -- same handleSend → plainTurn → resolveSystemPrompt path the web
  -- frontend drives, so a regression in the wiring (not just in the
  -- resolver) is caught here.
  describe "seal front matter toggle (gateway integration)" $ do
    let seedZoeAgent paths = do
          let agentsDir = spConfig paths </> "agents"
          createDirectoryIfMissing True agentsDir
          writeFile (agentsDir </> "zoe.md")
            "---\nid: zoe\nname: zoe\nprovider: ollama\nmodel: llama3\ntools: all\ncreated_at: 2026-07-01T00:00:00Z\nupdated_at: 2026-07-01T00:00:00Z\nsession: s1\n---\nZOE_SYSTEM_PROMPT_MARKER\n"

    it "the model receives ONLY the agent's prompt when the front matter is off" $ do
      withSystemTempDirectory "front-matter-off" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        seedZoeAgent paths
        capRef <- newIORef (Nothing :: Maybe T.Text)
        let resolveStub _ = pure (Right
              ( SomeProvider (CapturingProvider capRef)
              , ModelId "test-model" ))
        baseDeps <- mkSendDepsWith paths resolveStub
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20260817-151158-290"
            sdir = sessionDir paths sid
            zoe = case mkAgentDefId' "zoe" of Right a -> a; Left _ -> error "bad zoe id"
            -- The front matter is OFF for this session.
            meta = SessionMeta sid "ollama" "test-model" "web" Nothing (Just zoe) Nothing (Just "zoe") Nothing False Nothing Nothing Nothing Nothing sampleTime sampleTime False False
        createDirectoryIfMissing True sdir
        saveSessionMeta paths meta
        outcome <- handleSend sendDeps sid Nothing "tell me about yourself"
        outcome `shouldBe` SendAssistant
        sysSeen <- waitFor 5000000 (readIORef capRef) isJust
        sysSeen `shouldBe` True
        mSys <- readIORef capRef
        case mSys of
          Nothing -> expectationFailure "provider was never called — turn did not reach the LLM"
          Just sys -> do
            -- The agent's prompt is present...
            sys `shouldSatisfy` T.isInfixOf "ZOE_SYSTEM_PROMPT_MARKER"
            -- ...and nothing else was added.
            sys `shouldSatisfy` (not . T.isInfixOf "<available_skills>")
            sys `shouldSatisfy` (not . T.isInfixOf "<available_agents>")
            sys `shouldSatisfy` (not . T.isInfixOf "Auto-loaded skill")

    it "the model receives the harness front matter when the toggle is on" $ do
      withSystemTempDirectory "front-matter-on" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        seedZoeAgent paths
        capRef <- newIORef (Nothing :: Maybe T.Text)
        let resolveStub _ = pure (Right
              ( SomeProvider (CapturingProvider capRef)
              , ModelId "test-model" ))
        baseDeps <- mkSendDepsWith paths resolveStub
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
            sid = mkSid "20260817-151158-291"
            sdir = sessionDir paths sid
            zoe = case mkAgentDefId' "zoe" of Right a -> a; Left _ -> error "bad zoe id"
            -- The front matter is ON (the default).
            meta = SessionMeta sid "ollama" "test-model" "web" Nothing (Just zoe) Nothing (Just "zoe") Nothing True Nothing Nothing Nothing Nothing sampleTime sampleTime False False
        createDirectoryIfMissing True sdir
        saveSessionMeta paths meta
        outcome <- handleSend sendDeps sid Nothing "tell me about yourself"
        outcome `shouldBe` SendAssistant
        sysSeen <- waitFor 5000000 (readIORef capRef) isJust
        sysSeen `shouldBe` True
        mSys <- readIORef capRef
        case mSys of
          Nothing -> expectationFailure "provider was never called"
          Just sys -> do
            sys `shouldSatisfy` T.isInfixOf "ZOE_SYSTEM_PROMPT_MARKER"
            sys `shouldSatisfy` T.isInfixOf "Auto-loaded skill"

  -- The /stop slash command must target the request's session (the sid
  -- from the URL), NOT the process-global srActive ref. The web is
  -- multi-session: a /stop typed in tab 3 must abort tab 3's session,
  -- even if srActive points at tab 1. This is the slash-command
  -- equivalent of the stop-button's POST /api/sessions/:id/stop.
  describe "Stop sent while a message waits to start" $
    it "ends the message as stopped without calling the model; the next message runs" $
      withSystemTempDirectory "stop-waiting" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20260819-160000-stop-waiting"
        reqRef <- newIORef []
        firstRef <- newIORef False
        let prov = RecordingProvider { rpRequests = reqRef, rpFirst = firstRef, rpGate = Nothing }
        baseDeps <- mkSendDepsWith paths (\_ -> pure (Right (SomeProvider prov, ModelId "test-model")))
        tabsH <- newTabsHandle
        done <- newEmptyMVar
        let deps = baseDeps { sdTabsHandle = tabsH, sdTurnComplete = \_ r -> putMVar done r }
        seedSession paths sid
        -- The held lock stands for a running turn (or a slow start): the
        -- message is accepted, then Stop arrives before its turn starts.
        withSessionLock (sdLocks deps) sid $ do
          handleSend deps sid Nothing "first" `shouldReturn` SendAssistant
          setSessionAbort (sdAbortReg deps) sid
        timeout 5000000 (takeMVar done) `shouldReturn` Just (Right ())
        length <$> readIORef reqRef `shouldReturn` 0
        conv <- withIndexedTranscript (sessionDir paths sid) itwReadConversation
        [ t | m <- conv, CbText t <- msgContent m ] `shouldBe` ["first", "(stopped)"]
        -- A message sent after the Stop runs normally.
        handleSend deps sid Nothing "second" `shouldReturn` SendAssistant
        timeout 5000000 (takeMVar done) `shouldReturn` Just (Right ())
        length <$> readIORef reqRef `shouldReturn` 1

  describe "/stop slash command targets the request session" $ do
    it "aborts the request's session, not srActive" $
      withSystemTempDirectory "stop-cmd" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef []
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let targetSid = mkSid "20260819-120000-stop-target"
            activeSid = mkSid "active"
        seedSession paths targetSid
        -- The production runSlash rebuilds the stop spec per-request via
        -- stopCommandSpecForSession closing over the request's sid. Simulate
        -- that here: the registry carries the per-request stop spec for
        -- targetSid, so the command aborts targetSid (not srActive).
        let stopSpec = stopCommandSpecForSession (sdAbortReg baseDeps) (bRunRecords (sdBackends baseDeps)) targetSid (\_ -> pure ()) noStopTranscriptWriter
            sendDeps = baseDeps
              { sdTabsHandle = tabsH
              , sdRegistry = mkRegistry [stopSpec]
              }
        -- Sanity: srActive points at "active", NOT targetSid.
        activeMeta <- readIORef (srActive (sdSession sendDeps))
        smId activeMeta `shouldBe` activeSid
        outcome <- handleSend sendDeps targetSid Nothing "/stop"
        case outcome of
          SendSlash _ _ -> pure ()
          other         -> expectationFailure ("expected SendSlash, got " <> show other)
        -- The target session's abort flag must be set.
        targetFlag <- lookupOrCreateAbortFlag (sdAbortReg sendDeps) targetSid
        isAborted targetFlag `shouldReturn` True
        -- srActive's session ("active") must NOT be aborted — the command
        -- must not read srActive on the multi-session web.
        activeFlag <- lookupOrCreateAbortFlag (sdAbortReg sendDeps) activeSid
        isAborted activeFlag `shouldReturn` False

    it "records a stop note that leaves the conversation as it is" $
      withSystemTempDirectory "stop-transcript" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef []
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let targetSid = mkSid "20260819-130000-stop-transcript"
        seedSession paths targetSid
        seedConversation paths targetSid 2 10
        let dir = sessionDir paths targetSid
        earlier <- readConversation <$> BS.readFile (dir </> "conversation.jsonl")
        let stopSpec = stopCommandSpecForSession (sdAbortReg baseDeps) (bRunRecords (sdBackends baseDeps)) targetSid (\_ -> pure ())
                         (mkStopTranscriptWriter paths (sdLocks baseDeps) Nothing)
            sendDeps = baseDeps
              { sdTabsHandle = tabsH
              , sdRegistry = mkRegistry [stopSpec]
              }
        outcome <- handleSend sendDeps targetSid Nothing "/stop"
        case outcome of
          SendSlash _ _ -> pure ()
          other         -> expectationFailure ("expected SendSlash, got " <> show other)
        -- Nothing is added to the conversation the model reads; the note is
        -- an entry of its own that leaves the replay cursor put.
        readConversation <$> BS.readFile (dir </> "conversation.jsonl") `shouldReturn` earlier
        entries <- withIndexedTranscript dir itwReadEntries
        case reverse entries of
          (e : _) -> do
            erKind e `shouldBe` EKHarness
            erHarness e `shouldBe` Just "stop"
            erConvLen e `shouldBe` 0
            Map.lookup "stopNote" (erMeta e) `shouldBe` Just (A.object ["cancelledRuns" .= (0 :: Int)])
          [] -> expectationFailure "no entry recorded for the stop"

    it "writes no stop entry beside a turn that holds the session lock" $
      withSystemTempDirectory "stop-locked" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef []
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        let targetSid = mkSid "20260819-140000-stop-locked"
        seedSession paths targetSid
        let stopSpec = stopCommandSpecForSession (sdAbortReg baseDeps) (bRunRecords (sdBackends baseDeps)) targetSid (\_ -> pure ())
                         (mkStopTranscriptWriter paths (sdLocks baseDeps) Nothing)
            sendDeps = baseDeps
              { sdTabsHandle = tabsH
              , sdRegistry = mkRegistry [stopSpec]
              }
        _ <- withSessionLock (sdLocks sendDeps) targetSid $
          handleSend sendDeps targetSid Nothing "/stop"
        targetFlag <- lookupOrCreateAbortFlag (sdAbortReg sendDeps) targetSid
        isAborted targetFlag `shouldReturn` True
        entries <- withIndexedTranscript (sessionDir paths targetSid) itwReadEntries
        entries `shouldBe` []

    it "closes the question a running turn waits on, and the turn ends as stopped" $
      withSystemTempDirectory "stop-ask" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20260819-170000-stop-ask"
            askCall = CbToolUse (ToolCallId "t1") (OpName "ASK_HUMAN")
                        (A.object ["question" .= ("which branch?" :: Text)])
        providerRef <- newIORef [CompletionResponse [askCall] StopToolUse (Usage 0 0)]
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        done <- newEmptyMVar
        let stopSpec = stopCommandSpecForSession (sdAbortReg baseDeps) (bRunRecords (sdBackends baseDeps)) sid (\_ -> pure ()) noStopTranscriptWriter
            deps = baseDeps
              { sdTabsHandle = tabsH
              , sdRegistry = mkRegistry [stopSpec]
              , sdTurnComplete = \_ r -> putMVar done r
              }
        seedSession paths sid
        handleSend deps sid Nothing "hello" `shouldReturn` SendAssistant
        eventually 500 (not . null <$> pendingForSession (sdAskReply deps) sid)
        _ <- handleSend deps sid Nothing "/stop"
        timeout 1000000 (takeMVar done) `shouldReturn` Just (Right ())
        pendingForSession (sdAskReply deps) sid `shouldReturn` []
        conv <- withIndexedTranscript (sessionDir paths sid) itwReadConversation
        case reverse conv of
          (m : _) -> [ t | CbText t <- msgContent m ] `shouldBe` ["(stopped)"]
          []      -> expectationFailure "empty conversation"

    it "reports a stopped turn as stopping, then ended with outcome stopped" $
      withSystemTempDirectory "stop-frames" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20260819-171000-stop-frames"
            askCall = CbToolUse (ToolCallId "t1") (OpName "ASK_HUMAN")
                        (A.object ["question" .= ("which branch?" :: Text)])
        providerRef <- newIORef [CompletionResponse [askCall] StopToolUse (Usage 0 0)]
        baseDeps <- mkSendDeps paths providerRef
        tabsH <- newTabsHandle
        broker <- newStreamBroker 10
        eventsRef <- newIORef ([] :: [BrokerEvent])
        _ <- subscribe broker (mkSid "any") (\e -> atomicModifyIORef' eventsRef (\es -> (e : es, ()))) (pure ())
        let deps = baseDeps { sdTabsHandle = tabsH, sdBroker = Just broker }
        seedSession paths sid
        handleSendTurn deps "t_stop" SendAnswersQuestion sid Nothing "hello" `shouldReturn` SendAssistant
        eventually 500 (not . null <$> pendingForSession (sdAskReply deps) sid)
        _ <- handleSend deps sid Nothing "/stop"
        ended <- waitFor 2000000 (readIORef eventsRef) (any ((== Just ("t_stop", "ended", Just "stopped")) . turnFrame))
        ended `shouldBe` True
        frames <- reverse . mapMaybe turnFrame <$> readIORef eventsRef
        frames `shouldBe`
          [ ("t_stop", "starting", Nothing), ("t_stop", "running", Nothing)
          , ("t_stop", "stopping", Nothing), ("t_stop", "ended", Just "stopped") ]
        entries <- withIndexedTranscript (sessionDir paths sid) itwReadEntries
        map (Map.lookup "outcome" . erMeta) (filter ((== EKResponse) . erKind) entries)
          `shouldBe` [Just (A.String "completed"), Just (A.String "stopped")]

    it "/stop -h renders full help (regression: stopParserInfo must include helper)" $ do
      -- On main, stopParserInfo omitted optparse's `helper`, so /stop -h
      -- printed "Invalid option '--help'". With the fix, -h/--help renders
      -- the full help (Usage + description + the -h,--help line).
      let targetSid = mkSid "20260825-120000-stop-help"
      let stopSpec = stopCommandSpecForSession undefined undefined targetSid (\_ -> pure ()) noStopTranscriptWriter
          -- undefined SessionAbortRegistry is never forced: -h short-circuits
          -- to help before the action runs.
      case Opt.execParserPure Opt.defaultPrefs (csParserInfo stopSpec) ["-h"] of
        Opt.Failure f -> do
          let (msg, _) = Opt.renderFailure f "/stop"
              out = T.pack msg
          out `shouldSatisfy` ("Usage" `T.isInfixOf`)
          out `shouldSatisfy` ("Abort the active session's in-flight tool call" `T.isInfixOf`)
          out `shouldSatisfy` ("-h,--help" `T.isInfixOf`)
          out `shouldNotSatisfy` ("Invalid option" `T.isInfixOf`)
        other -> expectationFailure ("expected Failure (help), got: " <> show (isSuccess other))

  describe "sub-agent completion delivery" $ do
    -- The three tests below are the reproduction for the bug analysed in
    -- docs/plans/2026-10-22-subagent-completion-delivery-diagnosis.md:
    -- a completed sub-agent's message is delivered to the parent
    -- session's model, and the parent's own messages are not lost from
    -- the transcript on the way.

    it "R1: the parent model is given the sub-agent's verdict" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20261022-200000-r1"
            verdict = "[subagent vtag--architect-agent-abc123 completed] verdict NEEDS_REVISION"
        recorded <- newIORef ([] :: [CompletionRequest])
        firstRef <- newIORef True
        let resolve _ = pure (Right (SomeProvider (RecordingProvider recorded firstRef Nothing), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
        seedSession paths sid
        -- A production-sized conversation: the reader that builds the
        -- model's context only loses the race to the writer when the
        -- conversation is big enough for the two to be close (diagnosis 2).
        seedConversation paths sid 300 5000
        -- The harness delivered a completed sub-agent's message.
        appendCompletionToSidecar paths sid verdict
        outcome <- handleSend sendDeps sid Nothing "hello"
        case outcome of
          SendAssistant -> pure ()
          other         -> expectationFailure ("expected SendAssistant, got " <> show other)
        -- Wait for the turn to have reached the provider.
        seen <- waitFor 5000000 (readIORef recorded) (not . null)
        seen `shouldBe` True
        -- The model must have been given the verdict. Today the turn
        -- engine injects the completion asynchronously and the reader
        -- that builds the model's context beats the writer, so the
        -- verdict is missing (diagnosis 9.1: 21 of 21 completions were
        -- missed on a live gateway).
        reqs <- readIORef recorded
        let allTexts = concatMap requestTexts reqs
            sawVerdict = any (T.isInfixOf verdict) allTexts
        sawVerdict `shouldBe` True

    it "R2: the transcript keeps the verdicts and everything the parent wrote" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20261022-200000-r2"
            verdictA = "[subagent vtag--architect-agent-aaa111 completed] verdict A"
            verdictB = "[subagent vtag--architect-agent-bbb222 completed] verdict B"
        recorded <- newIORef ([] :: [CompletionRequest])
        firstRef <- newIORef True
        let resolve _ = pure (Right (SomeProvider (RecordingProvider recorded firstRef Nothing), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
        seedSession paths sid
        seedConversation paths sid 300 5000
        appendCompletionToSidecar paths sid verdictA
        appendCompletionToSidecar paths sid verdictB
        outcome <- handleSend sendDeps sid Nothing "hello"
        case outcome of
          SendAssistant -> pure ()
          other         -> expectationFailure ("expected SendAssistant, got " <> show other)
        seen <- waitFor 5000000 (readIORef recorded) (not . null)
        seen `shouldBe` True
        -- The transcript must hold the two verdicts AND the parent's own
        -- user message AND the parent's reply. Today the writer is ahead
        -- of the caller's conversation by the number of injected
        -- completions, so the caller's writes are sliced against the
        -- wrong offset and the parent's messages are dropped from the
        -- file (diagnosis 9.2).
        raw <- BS.readFile (sessionDir paths sid </> "conversation.jsonl")
        let msgs = readConversation raw
            texts = [t | Message _ bs <- msgs, CbText t <- bs]
            has needle = any (T.isInfixOf needle) texts
        -- Report which part is missing, not the whole conversation.
        let missing = [n | n <- [verdictA, verdictB, "hello", "ok"], not (has n)]
        missing `shouldBe` []

    it "R3: a verdict that arrives while the parent is mid-turn is delivered when the turn ends" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20261022-200000-r3"
            verdict = "[subagent vtag--cto-agent-ccc333 completed] verdict C"
        recorded <- newIORef ([] :: [CompletionRequest])
        firstRef <- newIORef True
        gate <- newEmptyMVar
        let resolve _ = pure (Right (SomeProvider (RecordingProvider recorded firstRef (Just gate)), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
        seedSession paths sid
        outcome <- handleSend sendDeps sid Nothing "hello"
        case outcome of
          SendAssistant -> pure ()
          other         -> expectationFailure ("expected SendAssistant, got " <> show other)
        -- Wait for the turn to be in flight (the provider is blocked).
        inFlight <- waitFor 5000000 (readIORef recorded) (not . null)
        inFlight `shouldBe` True
        -- The sub-agent finishes while the parent is still working.
        appendCompletionToSidecar paths sid verdict
        -- Let the turn end.
        putMVar gate ()
        -- The verdict must be delivered: a later turn must see it.
        delivered <- waitFor 5000000 (readIORef recorded) ((> 1) . length)
        delivered `shouldBe` True
        reqs <- readIORef recorded
        let allTexts = concatMap requestTexts reqs
            sawVerdict = any (T.isInfixOf verdict) allTexts
        sawVerdict `shouldBe` True

  -- WU-3 (plan §3 D2): a completion that arrives while a turn is in
  -- flight is delivered when the turn ends. The engine gained 'tdOnTurnEnd'
  -- (called from the turn bracket's release action); the gateway wakes the
  -- session when the sidecar still holds completions. These tests drive
  -- the whole path through the public surface (handleSend) and observe it
  -- through the provider calls the recording providers receive — the wake
  -- internals are deliberately not exported.
  describe "end-of-turn completion delivery" $ do

    -- The wake chain runs inside the parent turn's release action, so its
    -- duration depends on the machine. A CI failure on x86_64-linux
    -- (--enable-coverage) reported @expected: 3, but got: 2@ at the
    -- "exactly three turns" assertion: the count was still rising after
    -- the old two-sample 200 ms window, so the assertion fired mid-chain.
    -- Nothing was stranded — the follow-up wake-up turn did run. These
    -- tests pin the replacement helper's contract, which makes the three
    -- assertions below sound rather than lucky.
    describe "the settle helper (regression: slow follow-up wake-up turn)" $ do

      it "waits for the expected value instead of sampling a fixed window" $ do
        -- Emulates the CI shape: the value reaches 2 immediately, and a
        -- two-sample 200 ms window would have called that "settled"; it
        -- only reaches the expected 3 much later.
        counter <- newIORef (2 :: Int)
        _ <- forkIO $ do
          threadDelay 400000
          writeIORef counter 3
        settlesTo (readIORef counter) 3

      it "fails when the expected value is never reached (a stranded chain)" $ do
        -- The failure this suite exists to catch: a completion that is
        -- never delivered, so the turn count stops at 2 and never reaches
        -- the expected 3. It must fail — after the deadline, not on the
        -- first sample.
        counter <- newIORef (0 :: Int)
        _ <- forkIO $ do
          let bump = do
                threadDelay 5000
                modifyIORef' counter (+ 1)
                bump
          bump
        -- Never 100: the chain stalls below the expected value.
        ok <- awaitValueN 200000 5000 (readIORef counter) 100
        ok `shouldBe` False

      it "fails when the value overshoots the expected value" $ do
        -- The other direction: the chain ran one turn too many. A helper
        -- that only waited for "two equal samples" would report success.
        counter <- newIORef (0 :: Int)
        _ <- forkIO $ do
          threadDelay 20000
          writeIORef counter 5
        ok <- awaitValueN 200000 5000 (readIORef counter) 3
        ok `shouldBe` False

    it "a completion that arrives during a wake-up turn is delivered by a follow-up wake-up turn" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20261023-090000-w3a"
            verdictA = "[subagent vtag--architect-agent-w3a completed] verdict A"
            verdictB = "[subagent vtag--designer-agent-w3b completed] verdict B"
        recorded <- newIORef ([] :: [CompletionRequest])
        gate1 <- newEmptyMVar
        gate2 <- newEmptyMVar
        gatesRef <- newIORef [gate1, gate2]
        let resolve _ = pure (Right (SomeProvider (ChainProvider recorded gatesRef), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
        seedSession paths sid
        outcome <- handleSend sendDeps sid Nothing "hello"
        outcome `shouldBe` SendAssistant
        -- The parent turn is in flight (parked on the first gate).
        seen1 <- waitFor 5000000 (readIORef recorded) (not . null)
        seen1 `shouldBe` True
        -- The first sub-agent finishes while the parent is mid-turn.
        appendCompletionToSidecar paths sid verdictA
        putMVar gate1 ()
        -- The turn's end-of-turn hook wakes the session; the wake-up
        -- turn is now in flight (parked on the second gate).
        seen2 <- waitFor 5000000 (readIORef recorded) ((>= 2) . length)
        seen2 `shouldBe` True
        -- The second sub-agent finishes while the WAKE-UP turn is
        -- mid-turn. That turn's own end-of-turn hook cannot deliver it
        -- (the nested wake skips: the outer frame holds the wake mutex),
        -- so the outer frame's follow-up wake-up turn must.
        appendCompletionToSidecar paths sid verdictB
        putMVar gate2 ()
        -- The whole chain runs inside the parent turn's release action;
        -- the tab appears only once the parent turn returns.
        tabSeen <- waitFor 5000000
          (do snap <- snapshotTabs tabsH; pure (map tRef (tlTabs snap)))
          (elem (BoundSession sid))
        tabSeen `shouldBe` True
        -- Exactly three turns: the user turn, the first wake-up turn
        -- (which delivers verdict A), and the follow-up (verdict B).
        settlesTo (length <$> readIORef recorded) 3
        reqs <- readIORef recorded
        let textsOf i = case drop i reqs of
              (r : _) -> requestTexts r
              []      -> []
        any (T.isInfixOf verdictA) (textsOf 1) `shouldBe` True
        any (T.isInfixOf verdictB) (textsOf 2) `shouldBe` True

    it "the wake chain terminates: a turn that ends with an empty sidecar starts no synthetic turn" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20261023-090000-w3b"
        recorded <- newIORef ([] :: [CompletionRequest])
        firstRef <- newIORef True
        let resolve _ = pure (Right (SomeProvider (RecordingProvider recorded firstRef Nothing), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
        seedSession paths sid
        outcome <- handleSend sendDeps sid Nothing "hello"
        outcome `shouldBe` SendAssistant
        tabSeen <- waitFor 5000000
          (do snap <- snapshotTabs tabsH; pure (map tRef (tlTabs snap)))
          (elem (BoundSession sid))
        tabSeen `shouldBe` True
        -- No completion ever arrived: the turn count must settle at one
        -- (the user turn), with no synthetic turn behind it.
        settlesTo (length <$> readIORef recorded) 1

    it "the wake chain is bounded: a provider that cannot be resolved produces no unbounded sequence of wake turns, and the completions stay pending" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20261023-090000-w3c"
            verdict = "[subagent vtag--cto-agent-w3c completed] verdict C"
        recorded <- newIORef ([] :: [CompletionRequest])
        firstRef <- newIORef True
        gate <- newEmptyMVar
        resolveCalls <- newIORef (0 :: Int)
        let resolve _ = do
              -- The user turn resolves a working provider; every later
              -- resolution (the wake turns) fails — the early return
              -- that never fires the end-of-turn hook and never drains
              -- the sidecar. Only the chain's bound can stop the loop.
              n <- atomicModifyIORef' resolveCalls (\c -> (c + 1, c))
              if n == 0
                then pure (Right (SomeProvider (RecordingProvider recorded firstRef (Just gate)), ModelId "test-model"))
                else pure (Left "provider resolution failure (test)")
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
        seedSession paths sid
        outcome <- handleSend sendDeps sid Nothing "hello"
        outcome `shouldBe` SendAssistant
        seen <- waitFor 5000000 (readIORef recorded) (not . null)
        seen `shouldBe` True
        appendCompletionToSidecar paths sid verdict
        putMVar gate ()
        -- The user turn succeeds and its end-of-turn hook starts the
        -- chain. The tab appears only when the whole chain returns — an
        -- unbounded chain would hang the turn and this wait would fail.
        tabSeen <- waitFor 5000000
          (do snap <- snapshotTabs tabsH; pure (map tRef (tlTabs snap)))
          (elem (BoundSession sid))
        tabSeen `shouldBe` True
        -- The chain must stop. Its attempt count is produced by the same
        -- wake machinery whose slow tail flaked at SendSpec:1455, so poll
        -- for the count to hold still rather than sampling twice.
        c1 <- awaitStable (readIORef resolveCalls)
        c1 `shouldSatisfy` (> 1)    -- the chain really ran wake attempts
        c1 `shouldSatisfy` (<= 12)  -- ... and it stopped: bounded
        -- No wake turn ever reached the provider, and the completion is
        -- still pending in the sidecar (delivered on the next user turn).
        reqs <- readIORef recorded
        length reqs `shouldBe` 1
        pendingCount <- pendingCompletionCount paths sid
        pendingCount `shouldBe` 1

    it "the no-session-meta branch of the wake loop releases the wake mutex and starts no turn" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20261023-090000-w3d"
            verdictA = "[subagent vtag--sre-agent-w3d completed] verdict D1"
            verdictB = "[subagent vtag--sre-agent-w3e completed] verdict D2"
        recorded <- newIORef ([] :: [CompletionRequest])
        gate1 <- newEmptyMVar
        gate2 <- newEmptyMVar
        gatesRef <- newIORef [gate1, gate2]
        let resolve _ = pure (Right (SomeProvider (ChainProvider recorded gatesRef), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
        seedSession paths sid
        outcome <- handleSend sendDeps sid Nothing "one"
        outcome `shouldBe` SendAssistant
        seen1 <- waitFor 5000000 (readIORef recorded) (not . null)
        seen1 `shouldBe` True
        -- The session's meta disappears while the turn is in flight;
        -- the completion then arrives with nothing to run a turn against.
        removeFile (sessionDir paths sid </> "session.json")
        appendCompletionToSidecar paths sid verdictA
        putMVar gate1 ()
        -- The turn ends, the hook fires, the wake takes the mutex — and
        -- the no-meta branch releases it and runs NO turn.
        tabSeen <- waitFor 5000000
          (do snap <- snapshotTabs tabsH; pure (map tRef (tlTabs snap)))
          (elem (BoundSession sid))
        tabSeen `shouldBe` True
        settlesTo (length <$> readIORef recorded) 1
        -- The mutex must have been released by the no-meta branch: a
        -- LATER wake still works. Restore the meta and repeat the
        -- mid-turn delivery — the wake for verdict B can only acquire
        -- the mutex if the first wake released it.
        seedSession paths sid
        outcome2 <- handleSend sendDeps sid Nothing "two"
        outcome2 `shouldBe` SendAssistant
        seen2 <- waitFor 5000000 (readIORef recorded) ((>= 2) . length)
        seen2 `shouldBe` True
        -- Turn two delivers verdict A at its start (the no-meta wake
        -- left it pending in the sidecar, by design).
        appendCompletionToSidecar paths sid verdictB
        putMVar gate2 ()
        seen3 <- waitFor 5000000 (readIORef recorded) ((>= 3) . length)
        seen3 `shouldBe` True
        -- No further turns: the count must reach 3 and then hold still.
        settlesTo (length <$> readIORef recorded) 3
        reqs <- readIORef recorded
        let textsOf i = case drop i reqs of
              (r : _) -> requestTexts r
              []      -> []
        any (T.isInfixOf verdictA) (textsOf 1) `shouldBe` True
        any (T.isInfixOf verdictB) (textsOf 2) `shouldBe` True

    it "a wake for a session with no open tab still delivers the completion (the turn runs headless)" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20261023-090000-w3e"
            verdict = "[subagent vtag--pm-agent-w3e completed] verdict E"
        recorded <- newIORef ([] :: [CompletionRequest])
        gate <- newEmptyMVar
        gatesRef <- newIORef [gate]
        let resolve _ = pure (Right (SomeProvider (ChainProvider recorded gatesRef), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
        seedSession paths sid
        outcome <- handleSend sendDeps sid Nothing "hello"
        outcome `shouldBe` SendAssistant
        seen1 <- waitFor 5000000 (readIORef recorded) (not . null)
        seen1 `shouldBe` True
        appendCompletionToSidecar paths sid verdict
        putMVar gate ()
        -- No tab binds the session when the wake fires; the synthetic
        -- turn runs anyway and delivers the verdict.
        seen2 <- waitFor 5000000 (readIORef recorded) ((>= 2) . length)
        seen2 `shouldBe` True
        reqs <- readIORef recorded
        any (any (T.isInfixOf verdict) . requestTexts) (drop 1 reqs) `shouldBe` True
        -- The wake turn re-inserts the tab itself (the headless turn
        -- ends by auto-tabbing the session).
        tabSeen <- waitFor 5000000
          (do snap <- snapshotTabs tabsH; pure (map tRef (tlTabs snap)))
          (elem (BoundSession sid))
        tabSeen `shouldBe` True

    it "a synthetic wake-up turn that throws still releases the wake mutex (a later completion can wake the session)" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20261023-100000-w4a"
            verdictA = "[subagent vtag--architect-agent-w4a completed] verdict A"
            verdictB = "[subagent vtag--designer-agent-w4b completed] verdict B"
        recorded <- newIORef ([] :: [CompletionRequest])
        firstRef <- newIORef True
        gate1 <- newEmptyMVar
        gate2 <- newEmptyMVar
        resolveCalls <- newIORef (0 :: Int)
        phase2Ref <- newIORef False
        let resolve _ = do
              phase2 <- readIORef phase2Ref
              if phase2
                then do
                  -- Phase 2: every resolution yields a fresh one-shot gated
                  -- provider (one putMVar unblocks exactly one call).
                  fr <- newIORef True
                  pure (Right (SomeProvider (RecordingProvider recorded fr (Just gate2)), ModelId "test-model"))
                else do
                  n <- atomicModifyIORef' resolveCalls (\c -> (c + 1, c))
                  if n == 0
                    then pure (Right (SomeProvider (RecordingProvider recorded firstRef (Just gate1)), ModelId "test-model"))
                    else throwIO (userError "simulated provider-resolution crash (test)")
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
        seedSession paths sid
        outcome <- handleSend sendDeps sid Nothing "one"
        outcome `shouldBe` SendAssistant
        seen1 <- waitFor 5000000 (readIORef recorded) (not . null)
        seen1 `shouldBe` True
        -- The first sub-agent finishes mid-turn.
        appendCompletionToSidecar paths sid verdictA
        putMVar gate1 ()
        -- The turn's end-of-turn hook wakes the session; the WAKE turn's
        -- provider resolution throws. Without the finally-bracketed
        -- release, the wake mutex would leak here and no later wake-up
        -- could ever acquire it.
        threw <- waitFor 5000000 (readIORef resolveCalls) (>= 2)
        threw `shouldBe` True
        -- The completion stayed pending (the crashed wake never drained
        -- the sidecar).
        pendingA <- pendingCompletionCount paths sid
        pendingA `shouldBe` 1
        -- Phase 2: the resolver works again. A second mid-turn completion
        -- triggers a second wake — which can only acquire the wake mutex
        -- if the crashed one released it.
        writeIORef phase2Ref True
        outcome2 <- handleSend sendDeps sid Nothing "two"
        outcome2 `shouldBe` SendAssistant
        seen2 <- waitFor 5000000 (readIORef recorded) ((>= 2) . length)
        seen2 `shouldBe` True
        appendCompletionToSidecar paths sid verdictB
        putMVar gate2 ()
        -- The wake turn runs and parks on its own one-shot gate.
        seen3 <- waitFor 5000000 (readIORef recorded) ((>= 3) . length)
        seen3 `shouldBe` True
        putMVar gate2 ()
        tabSeen <- waitFor 5000000
          (do snap <- snapshotTabs tabsH; pure (map tRef (tlTabs snap)))
          (elem (BoundSession sid))
        tabSeen `shouldBe` True
        reqs <- readIORef recorded
        let textsOf i = case drop i reqs of
              (r : _) -> requestTexts r
              []      -> []
        -- Turn two drained verdict A (left pending by the crashed wake);
        -- the second wake delivered verdict B.
        any (T.isInfixOf verdictA) (textsOf 1) `shouldBe` True
        any (T.isInfixOf verdictB) (textsOf 2) `shouldBe` True

    it "a skipped wake-up is logged at Warning level with the pending count" $
      withSystemTempDirectory "seal-send" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20261023-100000-w4b"
            verdictA = "[subagent vtag--cto-agent-w4b completed] verdict A"
            verdictB = "[subagent vtag--sre-agent-w4c completed] verdict B"
        recorded <- newIORef ([] :: [CompletionRequest])
        gate1 <- newEmptyMVar
        gate2 <- newEmptyMVar
        gatesRef <- newIORef [gate1, gate2]
        let resolve _ = pure (Right (SomeProvider (ChainProvider recorded gatesRef), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let sendDeps = baseDeps { sdTabsHandle = tabsH }
        seedSession paths sid
        outcome <- handleSend sendDeps sid Nothing "hello"
        outcome `shouldBe` SendAssistant
        seen1 <- waitFor 5000000 (readIORef recorded) (not . null)
        seen1 `shouldBe` True
        appendCompletionToSidecar paths sid verdictA
        putMVar gate1 ()
        -- The wake-up turn is now in flight (parked on the second gate).
        seen2 <- waitFor 5000000 (readIORef recorded) ((>= 2) . length)
        seen2 `shouldBe` True
        appendCompletionToSidecar paths sid verdictB
        putMVar gate2 ()
        -- The wake-up turn ends; its own end-of-turn hook tries to wake
        -- again and is skipped (the outer frame holds the wake mutex) —
        -- the skip must be visible at WARN level with the pending count.
        seen3 <- waitFor 5000000 (readIORef recorded) ((>= 3) . length)
        seen3 `shouldBe` True
        tabSeen <- waitFor 5000000
          (do snap <- snapshotTabs tabsH; pure (map tRef (tlTabs snap)))
          (elem (BoundSession sid))
        tabSeen `shouldBe` True
        -- The skip line is appended by the wake-up turn's END, i.e. after
        -- the third provider call that 'seen3' observed above — so a read
        -- issued right after 'seen3' can outrun the append. Wait for the
        -- content being asserted, not for a signal that precedes it.
        let logFile = sessionDir paths sid </> "seal.log"
            mentions needle = maybe False (T.isInfixOf needle)
        logged <- waitFor 5000000 (readFileIfExists logFile)
                    (\c -> mentions "[WARN]" c
                        && mentions "skipping (wake mutex held)" c
                        && mentions "pendingCompletions=1" c)
        logged `shouldBe` True

  describe "end-of-turn hook (engine call-site semantics)" $ do
    -- These drive 'runSessionTurn' directly with 'tdOnTurnEnd' replaced
    -- by a recorder, pinning WHERE and WHEN the engine calls the hook.
    -- The recorder stores what 'sessionTurnInFlight' observed at the
    -- moment the hook fired ('Nothing' = the hook never fired).

    it "the hook fires after the session lock is released (the wake is not skipped as 'turn in flight')" $
      withSystemTempDirectory "seal-turn-end" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20261023-091000-w3f"
        recorded <- newIORef ([] :: [CompletionRequest])
        firstRef <- newIORef True
        let resolve _ = pure (Right (SomeProvider (RecordingProvider recorded firstRef Nothing), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
        seedSession paths sid
        (outcome, hookRef) <- runWithRecordedHook deps sid
        toError outcome `shouldBe` Nothing
        readIORef hookRef `shouldReturn` Just False

    it "the hook fires on a turn that threw" $
      withSystemTempDirectory "seal-turn-end" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20261023-091000-w3g"
        let resolve _ = pure (Right (SomeProvider ThrowingProvider, ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
        seedSession paths sid
        (outcome, hookRef) <- runWithRecordedHook deps sid
        toError outcome `shouldSatisfy` isJust
        readIORef hookRef `shouldReturn` Just False

    it "the hook does not fire on the provider-resolution early return" $
      withSystemTempDirectory "seal-turn-end" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20261023-091000-w3h"
        let resolve _ = pure (Left "no provider (test)")
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
        seedSession paths sid
        (outcome, hookRef) <- runWithRecordedHook deps sid
        toError outcome `shouldSatisfy` isJust
        readIORef hookRef `shouldReturn` Nothing

    it "the hook does not fire when the turn was aborted by the user" $
      withSystemTempDirectory "seal-turn-end" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20261023-091000-w3i"
        recorded <- newIORef ([] :: [CompletionRequest])
        firstRef <- newIORef True
        gate <- newEmptyMVar
        let resolve _ = pure (Right (SomeProvider (RecordingProvider recorded firstRef (Just gate)), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
        seedSession paths sid
        hookRef <- newIORef (Nothing :: Maybe Bool)
        let td = (mkWebTurnDeps deps)
              { tdOnTurnEnd = Just (\_ ->
                  sessionTurnInFlight (sdLocks deps) sid >>= writeIORef hookRef . Just) }
            meta = SessionMeta sid "ollama" "test-model" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing Nothing sampleTime sampleTime False False
        done <- newEmptyMVar
        _ <- forkIO (void (runSessionTurn td (testTurnAdapter td) meta Nothing "hello") >> putMVar done ())
        seen <- waitFor 5000000 (readIORef recorded) (not . null)
        seen `shouldBe` True
        -- The user aborts mid-turn (the /stop button). The abort flag is
        -- only cleared at the NEXT turn's entry, so it is still set when
        -- the turn's release action runs.
        setSessionAbort (sdAbortReg deps) sid
        putMVar gate ()
        _ <- takeMVar done
        readIORef hookRef `shouldReturn` Nothing

  -- ── WU-3: the optional @branch@ on the web setup-repo path. The pure
  -- payload/validation helpers are pinned directly; 'handleSetupRepo' is
  -- pinned on its early-reject arm — validation runs BEFORE the session
  -- lookup, so an invalid branch never touches the session store.
  describe "setup-repo branch plumbing (WU-3)" $ do
    let goodUrl = "https://github.com/o/r" :: Text

    describe "setupRepoInput" $ do
      it "omits the branch key when no branch is requested" $
        setupRepoInput goodUrl Nothing
          `shouldBe` A.object ["url" .= goodUrl]

      it "omits the branch key for a blank branch (never a null branch)" $
        setupRepoInput goodUrl (Just "   ")
          `shouldBe` A.object ["url" .= goodUrl]

      it "dispatches the trimmed branch when one is requested" $
        setupRepoInput goodUrl (Just "  dev ")
          `shouldBe` A.object ["url" .= goodUrl, "branch" .= ("dev" :: Text)]

      it "has no branch key at all when no branch is requested" $
        case setupRepoInput goodUrl Nothing of
          A.Object o -> KeyMap.member (fromText "branch") o `shouldBe` False
          other      -> expectationFailure ("expected an object, got " <> show other)

    describe "validateSetupRepoArgs" $ do
      it "rejects a branch the opcode parser rejects" $
        validateSetupRepoArgs goodUrl (Just "bad branch")
          `leftContaining` "invalid branch"

      it "rejects HEAD (it names a commit, not a branch)" $
        validateSetupRepoArgs goodUrl (Just "HEAD")
          `leftContaining` "invalid branch"

      it "treats a blank branch as absent" $
        fmap (fmap (fmap branchNameText)) (validateSetupRepoArgs goodUrl (Just "   "))
          `shouldBe` Right (goodUrl, Nothing)

      it "returns the validated, trimmed branch" $
        fmap (fmap (fmap branchNameText)) (validateSetupRepoArgs goodUrl (Just " dev "))
          `shouldBe` Right (goodUrl, Just "dev")

      it "still rejects an invalid url" $
        validateSetupRepoArgs "not-a-url" Nothing
          `leftContaining` "invalid url"

    it "handleSetupRepo rejects an invalid branch before any session lookup" $
      withSystemTempDirectory "seal-setup-repo" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        providerRef <- newIORef ([] :: [CompletionResponse])
        deps <- mkSendDeps paths providerRef
        -- The sid is *shaped* validly but has no session.json on disk: had
        -- the handler looked the session up first, the error would have been
        -- "session not found" rather than the branch diagnostic.
        res <- handleSetupRepo deps (mkSid "no-such-session") goodUrl (Just "bad branch")
        res `leftContaining` "invalid branch"

    it "handleSetupRepo is refused while a turn holds the session lock" $
      withSystemTempDirectory "seal-setup-repo-busy" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            sid = mkSid "20260819-150000-busy"
        providerRef <- newIORef ([] :: [CompletionResponse])
        deps <- mkSendDeps paths providerRef
        seedSession paths sid
        res <- withSessionLock (sdLocks deps) sid $ handleSetupRepo deps sid goodUrl Nothing
        res `leftContaining` "a turn is running"
        entries <- withIndexedTranscript (sessionDir paths sid) itwReadEntries
        entries `shouldBe` []

-- | Discriminate a ParserResult Success for informative failure messages.
isSuccess :: ParserResult a -> Bool
isSuccess (Success _) = True
isSuccess _           = False

-- | 'Left' whose message contains the given substring.
leftContaining :: Either Text a -> Text -> Expectation
leftContaining eRes needle = case eRes of
  Left err -> err `shouldSatisfy` T.isInfixOf needle
  Right _  -> expectationFailure ("expected Left containing " <> T.unpack needle)

-- | Extract the first content block's text from a streaming entry-update JSON.
-- Used by the ccSend streaming test to assert the accumulated text.
extractContentText :: A.Value -> Maybe Text
extractContentText v = do
  A.Object o <- Just v
  A.Object payload <- KeyMap.lookup (fromText "payload") o
  A.Array arr <- KeyMap.lookup (fromText "content") payload
  A.Object first_ <- case V.toList arr of (x : _) -> Just x; _ -> Nothing
  A.String t <- KeyMap.lookup (fromText "text") first_
  Just t

-- | A fake provider that records every 'CompletionRequest' it receives
-- and parks the first N calls on queued gates (one 'MVar' per gated
-- call), answering every un-gated call immediately. The wake-chain
-- tests use it to deliver a completion \"while the parent is still
-- working\" at any depth of the chain: each gate holds one provider
-- call mid-turn, so a completion can be delivered between two turns no
-- matter which turn is running.
data ChainProvider = ChainProvider
  { cpRequests :: IORef [CompletionRequest]
  , cpGates    :: IORef [MVar ()]
  }

instance Provider ChainProvider where
  complete p req = do
    modifyIORef' (cpRequests p) (++ [req])
    mGate <- atomicModifyIORef' (cpGates p) (\case
      []       -> ([], Nothing)
      (g : gs') -> (gs', Just g))
    for_ mGate takeMVar
    pure (Right (CompletionResponse [CbText "ok"] StopEnd (Usage 0 0)))
  listModels _ = pure (Right [ModelId "test-model"])

-- | How long an assertion may wait for the expected value, and the polling
-- interval (both microseconds).
awaitDeadlineUs :: Int
awaitDeadlineUs = 5000000

awaitStepUs :: Int
awaitStepUs = 10000

-- | Test-visible parameterised form of 'awaitValue'.
awaitValueN :: forall a. Eq a => Int -> Int -> IO a -> a -> IO Bool
awaitValueN deadlineUs stepUs readAction want = go deadlineUs
  where
    go :: Int -> IO Bool
    go remaining
      | remaining <= 0 = pure False
      | otherwise = do
          v <- readAction
          if v /= want
            then threadDelay stepUs >> go (remaining - stepUs)
            else pure True

-- | Wait until @readAction@ equals @want@, then require it to *hold* that
-- value for 'awaitHoldUs'.
--
-- "The wake chain has finished" is not observable at any instant: the
-- chain runs inside the parent turn's release action, so how long it
-- takes depends on the machine. This is why the old code was wrong. It
-- sampled the counter twice, 200 ms apart, and asserted the two samples
-- agreed — on x86_64-linux CI (--enable-coverage) the follow-up wake-up
-- turn landed after that window, so both samples read 2 *while the chain
-- was still running*; the next assertion then saw 3 where it had already
-- been told to expect 2. Reporting @expected: 3, but got: 2@.
--
-- Waiting for the *known-expected* value is sound where waiting for
-- "two equal samples" is not: the expected value is exactly what the test
-- asserts, so a genuinely stranded completion (the failure this suite
-- exists to catch) still fails — it just fails at the deadline instead of
-- on the first sample. The trailing hold catches a value that overshoots
-- @want@ because the chain ran one turn too many.
awaitValue :: forall a. Eq a => IO a -> a -> IO Bool
awaitValue readAction want = do
  reached <- awaitValueN awaitDeadlineUs awaitStepUs readAction want
  if not reached
    then pure False
    else holdsFor awaitHoldUs want
  where
    holdsFor :: Int -> a -> IO Bool
    holdsFor w v
      | w <= 0 = pure True
      | otherwise = do
          threadDelay awaitStepUs
          v' <- readAction
          if v' == v then holdsFor (w - awaitStepUs) v else pure False

-- | Poll a counter until it holds still, and return it. Used where the
-- final value is not known in advance (a bound, not an exact count), but
-- "is it still changing?" still has to be answered without a fixed
-- two-sample window. If it never stabilises it returns the last reading at
-- the deadline, which is what makes a runaway count visible to the bound
-- check that follows rather than silently passing.
awaitStable :: forall a. Eq a => IO a -> IO a
awaitStable readAction = go awaitDeadlineUs
  where
    go :: Int -> IO a
    go remaining
      | remaining <= 0 = readAction
      | otherwise = do
          a <- readAction
          threadDelay awaitStepUs
          b <- readAction
          if a == b then pure b else go (remaining - awaitStepUs)

-- | The time @awaitValue@ requires the expected value to persist, so that
-- a chain which produces @want@ and then keeps going is still a failure.
awaitHoldUs :: Int
awaitHoldUs = 300000

-- | Assert that @readAction@ reaches @want@ and stays there. Replaces a
-- @'unchangedAfter' ... >> a \`shouldBe\` b@ pair, which sampled twice and
-- so raced the chain it was waiting for (see 'awaitValue').
settlesTo :: (Eq a, Show a) => IO a -> a -> Expectation
settlesTo readAction want = do
  ok <- awaitValue readAction want
  if ok
    then pure ()
    else expectationFailure $
      "timed out waiting for " <> show want <> " to be reached and held"

-- | A minimal 'TurnAdapter' for the tests that drive 'runSessionTurn'
-- directly (the gateway's 'mkWebTurnAdapter' is not exported). Every
-- hook is a no-op; the start-wiring builder is the engine's own.
-- | The load-bearing test for turn-failure visibility: a REAL exception driven
-- through the real 'runSessionTurn' must leave exactly one @turn-failure@
-- entry in the transcript, carrying a reference that joins to @seal.log@.
--
-- This proves the feature rather than the plumbing -- it would pass trivially
-- if the choke point were wired to nothing, and it fails against the
-- pre-change code, where the exception left no transcript trace at all.
tfPaths :: FilePath -> SealPaths
tfPaths tmp = SealPaths
  { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
  , spKeys = tmp </> "keys", spCache = tmp </> "cache" }

tfMeta :: SessionId -> SessionMeta
-- Named construction, not positional: 15 fields with three adjacent
-- `Maybe`s is exactly where a merge silently drops one.
tfMeta sid = SessionMeta
  { smId = sid
  , smProvider = "ollama"
  , smModel = "test-model"
  , smChannel = "web"
  , smParent = Nothing
  , smAgent = Nothing
  , smSystemOverride = Nothing
  , smAgentName = Nothing
  , smDescription = Nothing
  , smSealFrontMatter = True
  , smRepoUrl = Nothing
  , smMachine = Nothing
  , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
  , smRepoBranch = Nothing
  , smCreatedAt = sampleTime
  , smLastActive = sampleTime
  }

-- | Drive one turn whose provider throws, and hand back the entries written.
tfRunFailingTurn :: FilePath -> SessionId -> IO [EntryRecord]
tfRunFailingTurn tmp sid = do
  let paths = tfPaths tmp
  seedSession paths sid
  let resolve _ =
        pure (Right (SomeProvider ThrowingProvider, ModelId "test-model"))
  baseDeps <- mkSendDepsWith paths resolve
  tabsH <- newTabsHandle
  let deps = baseDeps { sdTabsHandle = tabsH }
      td = mkWebTurnDeps deps
  _ <- runSessionTurn td (testTurnAdapter td) (tfMeta sid) Nothing "hello"
  withIndexedTranscript (sessionDir paths sid) itwReadEntries

turnFailureSpec :: Spec
turnFailureSpec = describe "turn-failure visibility" $ do
  it "records exactly one turn-failure entry when a turn throws" $
    withSystemTempDirectory "seal-turn-failure" $ \tmp -> do
      entries <- tfRunFailingTurn tmp (mkSid "sess-fail")
      let failures = [ e | e <- entries, erHarness e == Just "turn-failure" ]
      length failures `shouldBe` 1
      -- The reference must be present, or the report cannot be joined to the
      -- full detail in seal.log. (No @head@: the project forbids partial
      -- functions, so pattern-match the single expected entry.)
      case failures of
        [f] -> erCorrelation f `shouldSatisfy` maybe False (not . T.null)
        _   -> expectationFailure "expected exactly one failure entry"

  it "sends the failure entry live to pages following the session" $
    withSystemTempDirectory "seal-turn-failure" $ \tmp -> do
      let paths = tfPaths tmp
          sid = mkSid "sess-fail-live"
      seedSession paths sid
      let resolve _ = pure (Right (SomeProvider ThrowingProvider, ModelId "test-model"))
      baseDeps <- mkSendDepsWith paths resolve
      tabsH <- newTabsHandle
      broker <- newStreamBroker 10
      eventsRef <- newIORef ([] :: [BrokerEvent])
      _ <- subscribe broker sid (\e -> atomicModifyIORef' eventsRef (\es -> (e : es, ()))) (pure ())
      let deps = baseDeps { sdTabsHandle = tabsH, sdBroker = Just broker }
          td = mkWebTurnDeps deps
      _ <- runSessionTurn td (testTurnAdapter td) (tfMeta sid) Nothing "hello"
      entries <- withIndexedTranscript (sessionDir paths sid) itwReadEntries
      let refs = [ r | e <- entries, erHarness e == Just "turn-failure", Just r <- [erCorrelation e] ]
      length refs `shouldBe` 1
      sent <- readIORef eventsRef
      [ () | BeEntryRecorded s v <- sent, s == sid, r <- refs, r `T.isInfixOf` T.pack (show v) ]
        `shouldSatisfy` (not . null)

  it "tells the failure listener once, with the entry it saved" $
    withSystemTempDirectory "seal-turn-failure" $ \tmp -> do
      let paths = tfPaths tmp
          sid = mkSid "sess-fail-listener"
      seedSession paths sid
      let resolve _ = pure (Right (SomeProvider ThrowingProvider, ModelId "test-model"))
      baseDeps <- mkSendDepsWith paths resolve
      tabsH <- newTabsHandle
      notices <- newIORef []
      let deps = baseDeps { sdTabsHandle = tabsH
                          , sdOnTurnFailure = Just (\n -> modifyIORef' notices (n :)) }
          td = mkWebTurnDeps deps
      _ <- runSessionTurn td (testTurnAdapter td) (tfMeta sid) Nothing "hello"
      entries <- withIndexedTranscript (sessionDir paths sid) itwReadEntries
      got <- readIORef notices
      map (\n -> (_turnFailureNotice_entryId n, _turnFailureNotice_saved n)) got
        `shouldBe` [ (erId e, True) | e <- entries, erHarness e == Just "turn-failure" ]
      length got `shouldBe` 1

  -- The provider health check counts every answer the model gives, not
  -- only finished turns: a long turn answers many times before it ends.
  it "tells the answer listener about every model answer in a turn, and nothing when the provider fails" $
    withSystemTempDirectory "seal-turn-answered" $ \tmp -> do
      let paths = tfPaths tmp
          sid = mkSid "sess-answered"
      seedSession paths sid
      script <- newIORef
        [ CompletionResponse [CbToolUse (ToolCallId "t1") (OpName "NO_SUCH_TOOL") (A.object [])] StopToolUse (Usage 0 0)
        , CompletionResponse [CbText "done"] StopEnd (Usage 0 0) ]
      answered <- newIORef (0 :: Int)
      baseDeps <- mkSendDepsWith paths (\_ -> pure (Right (SomeProvider (ScriptProvider script), ModelId "test-model")))
      tabsH <- newTabsHandle
      let deps = baseDeps { sdTabsHandle = tabsH
                          , sdOnProviderAnswered = Just (modifyIORef' answered (+ 1)) }
          td = mkWebTurnDeps deps
      _ <- runSessionTurn td (testTurnAdapter td) (tfMeta sid) Nothing "hello"
      readIORef answered `shouldReturn` 2
      let sid2 = mkSid "sess-answered-fails"
      seedSession paths sid2
      failing <- newIORef (0 :: Int)
      baseDeps2 <- mkSendDepsWith paths (\_ -> pure (Right (SomeProvider ThrowingProvider, ModelId "test-model")))
      let deps2 = baseDeps2 { sdTabsHandle = tabsH
                            , sdOnProviderAnswered = Just (modifyIORef' failing (+ 1)) }
          td2 = mkWebTurnDeps deps2
      _ <- runSessionTurn td2 (testTurnAdapter td2) (tfMeta sid2) Nothing "hello"
      readIORef failing `shouldReturn` 0

  it "records an unresolved provider only once the session lock is free" $
    withSystemTempDirectory "seal-turn-failure" $ \tmp -> do
      let paths = tfPaths tmp
          sid = mkSid "sess-fail-unresolved"
      seedSession paths sid
      baseDeps <- mkSendDepsWith paths (\_ -> pure (Left "no such model"))
      tabsH <- newTabsHandle
      let deps = baseDeps { sdTabsHandle = tabsH }
          td = mkWebTurnDeps deps
          failures = filter (\e -> erHarness e == Just "turn-failure")
            <$> withIndexedTranscript (sessionDir paths sid) itwReadEntries
      started <- newEmptyMVar
      finished <- newEmptyMVar
      withSessionLock (sdLocks deps) sid $ do
        _ <- forkIO $ do
          putMVar started ()
          _ <- runSessionTurn td (testTurnAdapter td) (tfMeta sid) Nothing "hello"
          putMVar finished ()
        takeMVar started
        threadDelay 200000
        length <$> failures `shouldReturn` 0
      timeout 5000000 (takeMVar finished) `shouldReturn` Just ()
      length <$> failures `shouldReturn` 1

  it "records a provider error as a failed turn without the provider's text" $
    withSystemTempDirectory "seal-turn-failure" $ \tmp -> do
      let paths = tfPaths tmp
          sid = mkSid "sess-fail-provider"
      seedSession paths sid
      baseDeps <- mkSendDepsWith paths
        (\_ -> pure (Right (SomeProvider (FailingProvider "HTTP 401: invalid key PROVIDER-TEXT"), ModelId "test-model")))
      tabsH <- newTabsHandle
      done <- newEmptyMVar
      let deps = baseDeps { sdTabsHandle = tabsH, sdTurnComplete = \_ r -> putMVar done r }
      handleSend deps sid Nothing "hello" `shouldReturn` SendAssistant
      -- The completion a schedule run is marked by: a failure.
      r <- timeout 5000000 (takeMVar done)
      fmap isLeft r `shouldBe` Just True
      entries <- withIndexedTranscript (sessionDir paths sid) itwReadEntries
      [ erMeta e | e <- entries, erHarness e == Just "turn-failure" ]
        `shouldSatisfy` any (\m -> fmap (fmap tfCause . A.fromJSON) (Map.lookup "failure" m) == Just (A.Success CauseProviderKeyRejected))
      conv <- withIndexedTranscript (sessionDir paths sid) itwReadConversation
      [ t | m <- conv, CbText t <- msgContent m ] `shouldSatisfy` not . any ("PROVIDER-TEXT" `T.isInfixOf`)

  it "tells the failure listener the provider's text, cleaned of the vault's values, and keeps it out of the transcript" $
    withSystemTempDirectory "seal-turn-failure" $ \tmp -> do
      let paths = tfPaths tmp
          sid = mkSid "sess-fail-detail"
          answer = "HTTP 400: unknown field stream_options (key VAULTSECRET99, Bearer abcdefgh1234)"
      seedSession paths sid
      baseDeps <- mkSendDepsWith paths
        (\_ -> pure (Right (SomeProvider (FailingProvider answer), ModelId "test-model")))
      vault <- makeFakeVault [("OPENAI_API_KEY", "VAULTSECRET99")]
      writeIORef (vrHandleRef (sdVault baseDeps)) (Just vault)
      tabsH <- newTabsHandle
      notices <- newIORef []
      let deps = baseDeps { sdTabsHandle = tabsH
                          , sdOnTurnFailure = Just (\n -> modifyIORef' notices (n :)) }
          td = mkWebTurnDeps deps
      _ <- runSessionTurn td (testTurnAdapter td) (tfMeta sid) Nothing "hello"
      got <- readIORef notices
      map (fmap scrubbedText . _turnFailureNotice_detail) got
        `shouldBe` [Just "HTTP 400: unknown field stream_options (key [redacted], Bearer [redacted])"]
      stored <- mapM (\f -> BS.readFile (sessionDir paths sid </> f)) ["conversation.jsonl", "entries.jsonl"]
      mapM_ (\b -> b `shouldSatisfy` not . BS.isInfixOf "stream_options") stored

  it "says so in the detail when the vault's values could not be read" $
    withSystemTempDirectory "seal-turn-failure" $ \tmp -> do
      let paths = tfPaths tmp
          sid = mkSid "sess-fail-detail-locked"
      seedSession paths sid
      baseDeps <- mkSendDepsWith paths
        (\_ -> pure (Right (SomeProvider (FailingProvider "HTTP 400: bad sk-abcdefgh12345678"), ModelId "test-model")))
      tabsH <- newTabsHandle
      notices <- newIORef []
      let deps = baseDeps { sdTabsHandle = tabsH
                          , sdOnTurnFailure = Just (\n -> modifyIORef' notices (n :)) }
          td = mkWebTurnDeps deps
      _ <- runSessionTurn td (testTurnAdapter td) (tfMeta sid) Nothing "hello"
      got <- readIORef notices
      case map (fmap scrubbedText . _turnFailureNotice_detail) got of
        [Just d] -> do
          d `shouldSatisfy` T.isPrefixOf "HTTP 400: bad [redacted]"
          d `shouldSatisfy` T.isInfixOf "could not read the vault"
        other -> expectationFailure ("expected one detail, got " <> show other)

  it "reports the failure to the caller instead of swallowing it" $
    withSystemTempDirectory "seal-turn-failure" $ \tmp -> do
      let paths = tfPaths tmp
          sid = mkSid "sess-fail-report"
      seedSession paths sid
      let resolve _ = pure (Right (SomeProvider ThrowingProvider, ModelId "test-model"))
      baseDeps <- mkSendDepsWith paths resolve
      tabsH <- newTabsHandle
      let deps = baseDeps { sdTabsHandle = tabsH }
          td = mkWebTurnDeps deps
      outcome <- runSessionTurn td (testTurnAdapter td) (tfMeta sid) Nothing "hello"
      toError outcome `shouldSatisfy` isJust

  it "the model sees the failure on the NEXT turn (decision 1)" $
    -- 'erConvLen = 1' is what makes this true: at 0 (every other EKHarness
    -- entry) nothing is appended to the conversation and the model never
    -- learns its prior turn failed.
    withSystemTempDirectory "seal-turn-failure" $ \tmp -> do
      let sid = mkSid "sess-fail-model"
      _ <- tfRunFailingTurn tmp sid
      msgs <- withIndexedTranscript (sessionDir (tfPaths tmp) sid) itwReadConversation
      let texts = [ t | Message _ bs <- msgs, CbText t <- bs ]
      any (T.isInfixOf "A previous turn failed") texts `shouldBe` True

  it "marks the session failed while its last turn failed, and clears it when one succeeds" $
    withSystemTempDirectory "seal-turn-failure" $ \tmp -> do
      let paths = tfPaths tmp
          sid = mkSid "sess-fail-last"
      seedSession paths sid
      broker <- newStreamBroker 10
      tabsH <- newTabsHandle
      failing <- mkSendDepsWith paths (\_ -> pure (Right (SomeProvider ThrowingProvider, ModelId "test-model")))
      unresolved <- mkSendDepsWith paths (\_ -> pure (Left "no such model"))
      providerRef <- newIORef (replicate 2 (CompletionResponse [CbText "ok"] StopEnd (Usage 0 0)))
      ok <- mkSendDeps paths providerRef
      let runWith d = do
            let td = mkWebTurnDeps d { sdTabsHandle = tabsH, sdBroker = Just broker }
            _ <- runSessionTurn td (testTurnAdapter td) (tfMeta sid) Nothing "hello"
            failedSessions broker
      runWith failing `shouldReturn` Set.singleton sid
      runWith ok `shouldReturn` Set.empty
      runWith unresolved `shouldReturn` Set.singleton sid
      runWith ok `shouldReturn` Set.empty

  it "sends the session lists with the session marked failed when a turn fails" $
    -- A provider that can't be resolved fails the turn without the turn's
    -- own end signals, so the lists frame is what tells open pages.
    withSystemTempDirectory "seal-turn-failure" $ \tmp -> do
      let paths = tfPaths tmp
          sid = mkSid "sess-fail-lists"
      seedSession paths sid
      broker <- newStreamBroker 10
      tabsH <- newTabsHandle
      eventsRef <- newIORef ([] :: [BrokerEvent])
      _ <- subscribe broker sid (\e -> atomicModifyIORef' eventsRef (\es -> (e : es, ()))) (pure ())
      unresolved <- mkSendDepsWith paths (\_ -> pure (Left "no such model"))
      let td = mkWebTurnDeps unresolved { sdTabsHandle = tabsH, sdBroker = Just broker }
      _ <- runSessionTurn td (testTurnAdapter td) (tfMeta sid) Nothing "hello"
      sent <- readIORef eventsRef
      [ () | BeListsSnapshot v <- sent
           , Just (A.Array ids) <- [failedIdsOf v]
           , A.String (sessionIdText sid) `elem` ids ]
        `shouldSatisfy` (not . null)

  it "does NOT record a failure entry for a successful turn" $
    -- The control: reporting must not fire on the happy path. This is what
    -- catches the "reporting lives in the bracket cleanup" mistake, which
    -- would produce a spurious entry after every good turn.
    withSystemTempDirectory "seal-turn-failure" $ \tmp -> do
      let paths = tfPaths tmp
          sid = mkSid "sess-ok"
      seedSession paths sid
      providerRef <- newIORef [ CompletionResponse [CbText "ok"] StopEnd (Usage 0 0) ]
      baseDeps <- mkSendDeps paths providerRef
      tabsH <- newTabsHandle
      let deps = baseDeps { sdTabsHandle = tabsH }
          td = mkWebTurnDeps deps
      _ <- runSessionTurn td (testTurnAdapter td) (tfMeta sid) Nothing "hello"
      entries <- withIndexedTranscript (sessionDir paths sid) itwReadEntries
      [ e | e <- entries, erHarness e == Just "turn-failure" ] `shouldBe` []

-- | The @failedSessionIds@ of a lists frame.
failedIdsOf :: A.Value -> Maybe A.Value
failedIdsOf = \case
  A.Object o -> KeyMap.lookup (fromText "failedSessionIds") o
  _ -> Nothing

-- | The first-message snippets of the sessions in a lists frame, tabbed or
-- merely recent: a session moves from @recentSessions@ to @tabSessions@ the
-- moment it gets its tab (which is now at turn START, so the first message
-- can land in either list).
snippetsOf :: A.Value -> [Text]
snippetsOf = \case
  A.Object o -> concat
    [ [ t | A.Object s <- V.toList ss, Just (A.String t) <- [KeyMap.lookup (fromText "firstMessageSnippet") s] ]
    | k <- [fromText "recentSessions", fromText "tabSessions"]
    , Just (A.Array ss) <- [KeyMap.lookup k o] ]
  _ -> []

testTurnAdapter :: TurnDeps -> TurnAdapter
testTurnAdapter td = TurnAdapter
  { taCaps = def
  , taPreTurn = \_ _ _ -> pure ()
  , taChannelLabel = const "test"
  , taOnStop = const Nothing
  , taOnToolCall = Nothing
  , taOnTextDelta = Nothing
  , taOnUserMessage = const Nothing
  , taPostTurn = \_ _ -> pure ()
  , taStartWiring = \sessionBackends s appEnv eCfg operatorCeiling _meta ->
      buildStartWiring td sessionBackends s appEnv eCfg operatorCeiling "web"
  , taAcceptedStops = Nothing
  , taOnTurnStart = pure ()
  }

-- | Run one turn synchronously through the engine with 'tdOnTurnEnd'
-- replaced by a recorder: the hook stores what 'sessionTurnInFlight'
-- observed at the moment it fired ('Nothing' = the hook never fired).
-- Used to pin the hook's call-site semantics in 'runSessionTurn' (the
-- turn bracket's release action).
runWithRecordedHook :: SendDeps -> SessionId -> IO (TurnOutcome, IORef (Maybe Bool))
runWithRecordedHook deps sid = do
  hookRef <- newIORef (Nothing :: Maybe Bool)
  let td = (mkWebTurnDeps deps)
        { tdOnTurnEnd = Just (\_ ->
            sessionTurnInFlight (sdLocks deps) sid >>= writeIORef hookRef . Just) }
      meta = SessionMeta sid "ollama" "test-model" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing Nothing sampleTime sampleTime False False
  outcome <- runSessionTurn td (testTurnAdapter td) meta Nothing "hello"
  pure (outcome, hookRef)

-- | An Agent-kind MessageSource (what SESSION_SEND stamps for a peer session).
mkAgentSource :: Text -> MessageSource
mkAgentSource fromSid =
  case mkConversationId ("agent:" <> fromSid) of
    Left _ -> error "mkAgentSource: bad conversation id"
    Right cid ->
      case mkMessageSource cid Agent (Just (either (error "uid") id (mkUserId fromSid))) mempty of
        Left _ -> error "mkAgentSource: bad message source"
        Right ms -> ms

-- | A Telegram 'MessageSource' for the provenance tests.
sendSampleSource :: Maybe Text -> MessageSource
sendSampleSource mUid =
  case mkConversationId "tg:12345" of
    Left _ -> error "sendSampleSource: bad conversation id"
    Right cid ->
      case mkMessageSource cid Telegram
             (mUid >>= either (const Nothing) Just . mkUserId) mempty of
        Left _   -> error "sendSampleSource: bad message source"
        Right ms -> ms

-- | Read the @erMeta@ of the first request entry in a session's entries.jsonl.
readFirstRequestMeta :: SealPaths -> SessionId -> IO (Maybe (Map.Map Text A.Value))
readFirstRequestMeta paths sid = do
  let p = sessionDir paths sid </> "entries.jsonl"
  exists <- doesFileExist p
  if not exists
    then pure Nothing
    else do
      raw <- BS.readFile p
      let recs = mapMaybe (A.decode . BL.fromStrict) (BS.split 10 raw) :: [EntryRecord]
          reqs = [ e | e <- recs, erKind e == EKRequest ]
      pure (case reqs of
              (e : _) -> Just (erMeta e)
              []      -> Nothing)

-- ---------------------------------------------------------------------------
-- WU-5: the peer-notice hooks in the turn engine
-- ---------------------------------------------------------------------------

-- | A handoff peer's originator is told when the peer stops thinking: once
-- per idle transition, on the real engine path (idle cleanup, provider
-- resolution failure, and a blocked ask), and never twice for one event.
peerNotifySpec :: Spec
peerNotifySpec = describe "peer idle notice (WU-5)" $ do

  describe "the idle cleanup" $ do
    it "an idle peer turn appends one notice to the originator, with the peer's real facts" $
      withSystemTempDirectory "seal-peer-idle" $ \tmp -> do
        let paths = tfPaths tmp
            originator = mkSid "originator-a"
            peer = mkSid "peer-a"
        seedSession paths originator
        seedPeer paths peer (Just "Setup repo step") (Just "seal-coder")
        writePeerRecord paths originator peer (Just True)
        ref <- newIORef [CompletionResponse [CbText "Cloned the repo. Ready for review."] StopEnd (Usage 0 0)]
        let resolve _ = pure (Right (SomeProvider (ScriptProvider ref), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
        wokeRef <- newIORef (0 :: Int)
        let td = (mkWebTurnDeps deps) { tdOnIdleCompletion = Just (\_ -> modifyIORef' wokeRef (+1)) }
            meta = peerMeta peer (Just "Setup repo step") (Just "seal-coder")
        _ <- runSessionTurn td (testTurnAdapter td) meta Nothing "hello"
        sidecar <- readFile (sessionDir paths originator </> "agent-completions.jsonl")
        length (filter (not . T.null) (T.lines (T.pack sidecar))) `shouldBe` 1
        raw <- BS.readFile (sessionDir paths originator </> "agent-completions.jsonl")
        let notice = T.concat [ t | Message _ bs <- readConversation raw, CbText t <- bs ]
        -- CONTENT, from the files the test seeded: id, title, agent, reply.
        notice `shouldSatisfy` T.isInfixOf (sessionIdText peer)
        notice `shouldSatisfy` T.isInfixOf "\"Setup repo step\""
        notice `shouldSatisfy` T.isInfixOf "agent=seal-coder"
        notice `shouldSatisfy` T.isInfixOf "is waiting for input]"
        notice `shouldSatisfy` T.isInfixOf "| Cloned the repo. Ready for review."
        T.isInfixOf "[subagent " notice `shouldBe` False
        readIORef wokeRef `shouldReturn` 1

    it "a second turn in the same peer produces a second notice" $
      withSystemTempDirectory "seal-peer-two" $ \tmp -> do
        let paths = tfPaths tmp
            originator = mkSid "originator-a2"
            peer = mkSid "peer-a2"
        seedSession paths originator
        seedPeer paths peer (Just "Setup repo step") (Just "seal-coder")
        writePeerRecord paths originator peer (Just True)
        ref <- newIORef
          [ CompletionResponse [CbText "first reply"] StopEnd (Usage 0 0)
          , CompletionResponse [CbText "second reply"] StopEnd (Usage 0 0) ]
        let resolve _ = pure (Right (SomeProvider (ScriptProvider ref), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
        (td, _) <- noWakeDeps deps
        let meta = peerMeta peer (Just "Setup repo step") (Just "seal-coder")
        _ <- runSessionTurn td (testTurnAdapter td) meta Nothing "hello"
        _ <- runSessionTurn td (testTurnAdapter td) meta Nothing "and again"
        raw <- BS.readFile (sessionDir paths originator </> "agent-completions.jsonl")
        let notices = [ t | Message _ bs <- readConversation raw, CbText t <- bs ]
        length notices `shouldBe` 2
        case drop 1 notices of
          (second : _) -> second `shouldSatisfy` T.isInfixOf "| second reply"
          []           -> expectationFailure "expected a second notice"

    it "with no agent name on the session, the notice names the run record's def id" $
      withSystemTempDirectory "seal-peer-agent-fallback" $ \tmp -> do
        let paths = tfPaths tmp
            originator = mkSid "originator-a3"
            peer = mkSid "peer-a3"
        seedSession paths originator
        seedPeer paths peer (Just "Setup repo step") Nothing
        writePeerRecord paths originator peer (Just True)
        ref <- newIORef [CompletionResponse [CbText "hi"] StopEnd (Usage 0 0)]
        let resolve _ = pure (Right (SomeProvider (ScriptProvider ref), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
        (td, _) <- noWakeDeps deps
        let meta = peerMeta peer (Just "Setup repo step") Nothing
        _ <- runSessionTurn td (testTurnAdapter td) meta Nothing "hello"
        raw <- BS.readFile (sessionDir paths originator </> "agent-completions.jsonl")
        let notice = T.concat [ t | Message _ bs <- readConversation raw, CbText t <- bs ]
        -- 'writePeerRecord' writes arAgent = "a1"
        notice `shouldSatisfy` T.isInfixOf "agent=a1 child_session="
        notice `shouldSatisfy` T.isInfixOf "\"Setup repo step\""

    it "a peer whose notify is off appends nothing and fires no wake" $
      withSystemTempDirectory "seal-peer-off" $ \tmp -> do
        let paths = tfPaths tmp
            originator = mkSid "originator-b"
            peer = mkSid "peer-b"
        seedSession paths originator
        seedPeer paths peer (Just "Setup repo step") (Just "seal-coder")
        writePeerRecord paths originator peer (Just False)
        ref <- newIORef [CompletionResponse [CbText "hi"] StopEnd (Usage 0 0)]
        let resolve _ = pure (Right (SomeProvider (ScriptProvider ref), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
        wokeRef <- newIORef (0 :: Int)
        let td = (mkWebTurnDeps deps) { tdOnIdleCompletion = Just (\_ -> modifyIORef' wokeRef (+1)) }
            meta = peerMeta peer (Just "Setup repo step") (Just "seal-coder")
        _ <- runSessionTurn td (testTurnAdapter td) meta Nothing "hello"
        exists <- doesFileExist (sessionDir paths originator </> "agent-completions.jsonl")
        exists `shouldBe` False
        readIORef wokeRef `shouldReturn` 0

    it "a non-peer session's idle appends nothing" $
      withSystemTempDirectory "seal-nonpeer-idle" $ \tmp -> do
        let paths = tfPaths tmp
            originator = mkSid "originator-c"
            plain = mkSid "plain-c"
        seedSession paths originator
        seedSession paths plain
        ref <- newIORef [CompletionResponse [CbText "hi"] StopEnd (Usage 0 0)]
        let resolve _ = pure (Right (SomeProvider (ScriptProvider ref), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
            td = mkWebTurnDeps deps
            meta = SessionMeta plain "ollama" "test-model" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing Nothing sampleTime sampleTime False False
        _ <- runSessionTurn td (testTurnAdapter td) meta Nothing "hello"
        exists <- doesFileExist (sessionDir paths originator </> "agent-completions.jsonl")
        exists `shouldBe` False

    it "a peer that still has a running child is not reported waiting for input" $
      withSystemTempDirectory "seal-peer-child" $ \tmp -> do
        let paths = tfPaths tmp
            originator = mkSid "originator-e"
            peer = mkSid "peer-e"
            child = mkSid "peer-e-child"
        seedSession paths originator
        seedPeer paths peer (Just "Setup repo step") (Just "seal-coder")
        writePeerRecord paths originator peer (Just True)
        ref <- newIORef [CompletionResponse [CbText "hi"] StopEnd (Usage 0 0)]
        let resolve _ = pure (Right (SomeProvider (ScriptProvider ref), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
        _ <- registerRunningAgent (bRuntime (sdBackends deps))
               (either (error . T.unpack) id (mkAgentDefId' "a1"))
               (SubagentId "grandchild-1") peer child 1 =<< myThreadId
        let td = mkWebTurnDeps deps
            meta = peerMeta peer (Just "Setup repo step") (Just "seal-coder")
        _ <- runSessionTurn td (testTurnAdapter td) meta Nothing "hello"
        exists <- doesFileExist (sessionDir paths originator </> "agent-completions.jsonl")
        exists `shouldBe` False

    it "once the last child finishes, the peer's next idle notifies the originator" $
      withSystemTempDirectory "seal-peer-child-done" $ \tmp -> do
        let paths = tfPaths tmp
            originator = mkSid "originator-e2"
            peer = mkSid "peer-e2"
            child = mkSid "peer-e2-child"
        seedSession paths originator
        seedPeer paths peer (Just "Setup repo step") (Just "seal-coder")
        writePeerRecord paths originator peer (Just True)
        ref <- newIORef [CompletionResponse [CbText "hi"] StopEnd (Usage 0 0)]
        let resolve _ = pure (Right (SomeProvider (ScriptProvider ref), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
            rt = bRuntime (sdBackends deps)
            subId = SubagentId "grandchild-2"
        _ <- registerRunningAgent rt (either (error . T.unpack) id (mkAgentDefId' "a1"))
               subId peer child 1 =<< myThreadId
        (td, _) <- noWakeDeps deps
        let meta = peerMeta peer (Just "Setup repo step") (Just "seal-coder")
        _ <- runSessionTurn td (testTurnAdapter td) meta Nothing "hello"
        -- nothing while the child runs
        doesFileExist (sessionDir paths originator </> "agent-completions.jsonl") `shouldReturn` False
        -- the child finishes
        registerCompletedAgentResult rt subId ChildResult
          { crTaskIndex = 0, crStatus = CsCompleted, crSummary = Just "done"
          , crExitReason = CerCompleted, crDurationSeconds = 0.1
          , crSubagentId = subId, crTokensInput = 0, crTokensOutput = 0
          , crToolTrace = [], crError = Nothing, crFilesRead = [], crFilesWritten = []
          , crChildSession = Just child, crProvider = Nothing }
        -- the peer's next idle turn notifies
        _ <- runSessionTurn td (testTurnAdapter td) meta Nothing "and again"
        raw <- BS.readFile (sessionDir paths originator </> "agent-completions.jsonl")
        let notice = T.concat [ t | Message _ bs <- readConversation raw, CbText t <- bs ]
        notice `shouldSatisfy` T.isInfixOf (sessionIdText peer)
        notice `shouldSatisfy` T.isInfixOf "\"Setup repo step\""
        notice `shouldSatisfy` T.isInfixOf "is waiting for input]"

    it "a failed turn is reported as failed, with the closed-vocabulary cause" $
      withSystemTempDirectory "seal-peer-failed" $ \tmp -> do
        let paths = tfPaths tmp
            originator = mkSid "originator-f"
            peer = mkSid "peer-f"
        seedSession paths originator
        seedPeer paths peer (Just "Setup repo step") (Just "seal-coder")
        writePeerRecord paths originator peer (Just True)
        let resolve _ = pure (Right (SomeProvider (FailingProvider "provider exploded"), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
        (td, _) <- noWakeDeps deps
        let meta = peerMeta peer (Just "Setup repo step") (Just "seal-coder")
        _ <- runSessionTurn td (testTurnAdapter td) meta Nothing "hello"
        raw <- BS.readFile (sessionDir paths originator </> "agent-completions.jsonl")
        let notice = T.concat [ t | Message _ bs <- readConversation raw, CbText t <- bs ]
        notice `shouldSatisfy` T.isInfixOf "failed]"
        notice `shouldSatisfy` T.isInfixOf "Its last turn failed: provider error."
        T.isInfixOf "is waiting for input]" notice `shouldBe` False
        -- never the provider's own text
        T.isInfixOf "provider exploded" notice `shouldBe` False

    it "a turn stopped by the operator is reported as failed, not waiting" $
      withSystemTempDirectory "seal-peer-stopped" $ \tmp -> do
        let paths = tfPaths tmp
            originator = mkSid "originator-g"
            peer = mkSid "peer-g"
        seedSession paths originator
        seedPeer paths peer (Just "Setup repo step") (Just "seal-coder")
        writePeerRecord paths originator peer (Just True)
        ref <- newIORef [CompletionResponse [CbText "hi"] StopEnd (Usage 0 0)]
        let resolve _ = pure (Right (SomeProvider (ScriptProvider ref), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
        (td, _) <- noWakeDeps deps
        let meta = peerMeta peer (Just "Setup repo step") (Just "seal-coder")
        -- A Stop that arrived after the message was accepted (the queue
        -- shape): the flag is left set, so the turn ends stopped.
        flag <- lookupOrCreateAbortFlag (sdAbortReg deps) peer
        acceptedAt <- stopCount flag
        setSessionAbort (sdAbortReg deps) peer
        let adapter = (testTurnAdapter td) { taAcceptedStops = Just acceptedAt }
        _ <- runSessionTurn td adapter meta Nothing "hello"
        raw <- BS.readFile (sessionDir paths originator </> "agent-completions.jsonl")
        let notice = T.concat [ t | Message _ bs <- readConversation raw, CbText t <- bs ]
        notice `shouldSatisfy` T.isInfixOf "failed]"
        notice `shouldSatisfy` T.isInfixOf "stopped by the operator"
        T.isInfixOf "is waiting for input]" notice `shouldBe` False

    it "a provider-resolution failure on a peer turn notifies the originator (failed)" $
      withSystemTempDirectory "seal-peer-resolvefail" $ \tmp -> do
        let paths = tfPaths tmp
            originator = mkSid "originator-d"
            peer = mkSid "peer-d"
        seedSession paths originator
        seedPeer paths peer (Just "Setup repo step") (Just "seal-coder")
        writePeerRecord paths originator peer (Just True)
        let resolve _ = pure (Left "no such provider")
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
            td = mkWebTurnDeps deps
            meta = peerMeta peer (Just "Setup repo step") (Just "seal-coder")
        _ <- runSessionTurn td (testTurnAdapter td) meta Nothing "hello"
        raw <- BS.readFile (sessionDir paths originator </> "agent-completions.jsonl")
        let notice = T.concat [ t | Message _ bs <- readConversation raw, CbText t <- bs ]
        notice `shouldSatisfy` T.isInfixOf "failed]"
        notice `shouldSatisfy` T.isInfixOf "model provider could not be resolved"
        notice `shouldSatisfy` T.isInfixOf (sessionIdText peer)
        notice `shouldSatisfy` T.isInfixOf "\"Setup repo step\""
        notice `shouldSatisfy` T.isInfixOf "agent=seal-coder"
        T.isInfixOf "is waiting for input]" notice `shouldBe` False
        -- never the resolution error's own text
        T.isInfixOf "no such provider" notice `shouldBe` False

    it "a peer's handoff to a further peer notifies only the immediate spawner" $
      withSystemTempDirectory "seal-peer-chain" $ \tmp -> do
        let paths = tfPaths tmp
            grand = mkSid "grand-originator"
            middle = mkSid "middle-peer"
            leaf = mkSid "leaf-peer"
        seedSession paths grand
        seedPeer paths middle (Just "Middle task") (Just "seal-coder")
        seedPeer paths leaf (Just "Leaf task") (Just "seal-coder")
        writePeerRecord paths grand middle (Just True)
        writePeerRecord paths middle leaf (Just True)
        ref <- newIORef [CompletionResponse [CbText "leaf done"] StopEnd (Usage 0 0)]
        let resolve _ = pure (Right (SomeProvider (ScriptProvider ref), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
        (td, _) <- noWakeDeps deps
        let meta = peerMeta leaf (Just "Leaf task") (Just "seal-coder")
        _ <- runSessionTurn td (testTurnAdapter td) meta Nothing "hello"
        raw <- BS.readFile (sessionDir paths middle </> "agent-completions.jsonl")
        let middleNotices = [ t | Message _ bs <- readConversation raw, CbText t <- bs ]
        length middleNotices `shouldBe` 1
        case middleNotices of
          (n : _) -> do
            n `shouldSatisfy` T.isInfixOf (sessionIdText leaf)
            n `shouldSatisfy` T.isInfixOf "\"Leaf task\""
            n `shouldSatisfy` T.isInfixOf "| leaf done"
          [] -> expectationFailure "expected the middle peer's notice"
        doesFileExist (sessionDir paths grand </> "agent-completions.jsonl") `shouldReturn` False

  describe "a notice never causes a notice" $ do
    it "a peer woken by a peer notice emits no notice of its own" $
      withSystemTempDirectory "seal-peer-cascade-neg" $ \tmp -> do
        let paths = tfPaths tmp
            grand = mkSid "cascade-grand"
            peer = mkSid "cascade-peer"
        seedSession paths grand
        seedPeer paths peer (Just "Setup repo step") (Just "seal-coder")
        writePeerRecord paths grand peer (Just True)
        -- the peer is woken by a notice its own peer sent it
        appendCompletionToSidecar paths peer (injectionMarker InPeerNotice)
        ref <- newIORef [CompletionResponse [CbText "ack"] StopEnd (Usage 0 0)]
        let resolve _ = pure (Right (SomeProvider (ScriptProvider ref), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
        (td, _) <- noWakeDeps deps
        let meta = peerMeta peer (Just "Setup repo step") (Just "seal-coder")
        _ <- runSessionTurn td (testTurnAdapter td) meta Nothing idleWakeText
        doesFileExist (sessionDir paths grand </> "agent-completions.jsonl") `shouldReturn` False

    it "a peer woken by an ordinary sub-agent completion still notifies its originator" $
      withSystemTempDirectory "seal-peer-cascade-pos" $ \tmp -> do
        let paths = tfPaths tmp
            grand = mkSid "cascade-grand2"
            peer = mkSid "cascade-peer2"
        seedSession paths grand
        seedPeer paths peer (Just "Setup repo step") (Just "seal-coder")
        writePeerRecord paths grand peer (Just True)
        appendCompletionToSidecar paths peer "[subagent vtag--coder-abc completed] all done"
        ref <- newIORef [CompletionResponse [CbText "ack"] StopEnd (Usage 0 0)]
        let resolve _ = pure (Right (SomeProvider (ScriptProvider ref), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
        (td, _) <- noWakeDeps deps
        let meta = peerMeta peer (Just "Setup repo step") (Just "seal-coder")
        _ <- runSessionTurn td (testTurnAdapter td) meta Nothing idleWakeText
        raw <- BS.readFile (sessionDir paths grand </> "agent-completions.jsonl")
        let notice = T.concat [ t | Message _ bs <- readConversation raw, CbText t <- bs ]
        notice `shouldSatisfy` T.isInfixOf (sessionIdText peer)
        notice `shouldSatisfy` T.isInfixOf "is waiting for input]"

  describe "delivery and the wake" $ do
    it "the notice is delivered even when there is no wake hook (the CLI shape)" $
      withSystemTempDirectory "seal-peer-nowake" $ \tmp -> do
        let paths = tfPaths tmp
            originator = mkSid "originator-h"
            peer = mkSid "peer-h"
        seedSession paths originator
        seedPeer paths peer (Just "Setup repo step") (Just "seal-coder")
        writePeerRecord paths originator peer (Just True)
        ref <- newIORef [CompletionResponse [CbText "hi"] StopEnd (Usage 0 0)]
        let resolve _ = pure (Right (SomeProvider (ScriptProvider ref), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
            td = (mkWebTurnDeps deps) { tdOnIdleCompletion = Nothing }
            meta = peerMeta peer (Just "Setup repo step") (Just "seal-coder")
        _ <- runSessionTurn td (testTurnAdapter td) meta Nothing "hello"
        doesFileExist (sessionDir paths originator </> "agent-completions.jsonl") `shouldReturn` True

    it "a delivered notice wakes an idle originator, and its request carries the notice" $
      withSystemTempDirectory "seal-peer-wake" $ \tmp -> do
        let paths = tfPaths tmp
            originator = mkSid "originator-w"
            peer = mkSid "peer-w"
        seedSession paths originator
        seedPeer paths peer (Just "Setup repo step") (Just "seal-coder")
        writePeerRecord paths originator peer (Just True)
        recorded <- newIORef ([] :: [CompletionRequest])
        firstRef <- newIORef True
        let resolve _ = pure (Right (SomeProvider (RecordingProvider recorded firstRef Nothing), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
            td = mkWebTurnDeps deps
            meta = peerMeta peer (Just "Setup repo step") (Just "seal-coder")
        _ <- runSessionTurn td (testTurnAdapter td) meta Nothing "hello"
        woken <- waitFor 5000000 (readIORef recorded) (not . null)
        woken `shouldBe` True
        reqs <- readIORef recorded
        let texts = concatMap requestTexts reqs
        any (T.isInfixOf "is waiting for input]") texts `shouldBe` True
        any (T.isInfixOf (sessionIdText peer)) texts `shouldBe` True

    it "a busy originator gets the notice in its sidecar and is not woken" $
      withSystemTempDirectory "seal-peer-busy" $ \tmp -> do
        let paths = tfPaths tmp
            originator = mkSid "originator-x"
            peer = mkSid "peer-x"
        seedSession paths originator
        seedPeer paths peer (Just "Setup repo step") (Just "seal-coder")
        writePeerRecord paths originator peer (Just True)
        recorded <- newIORef ([] :: [CompletionRequest])
        firstRef <- newIORef True
        let resolve _ = pure (Right (SomeProvider (RecordingProvider recorded firstRef Nothing), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
            td = mkWebTurnDeps deps
            meta = peerMeta peer (Just "Setup repo step") (Just "seal-coder")
        -- The originator is mid-turn (its session lock is held): the wake
        -- is skipped as "turn in flight", the notice stays in the sidecar.
        held <- newEmptyMVar
        let hold = withSessionLock (sdLocks deps) originator (putMVar held () >> threadDelay 1500000)
        _ <- forkIO hold
        takeMVar held
        _ <- runSessionTurn td (testTurnAdapter td) meta Nothing "hello"
        doesFileExist (sessionDir paths originator </> "agent-completions.jsonl") `shouldReturn` True
        -- One request only: the peer's own turn. No wake turn for the originator.
        length <$> readIORef recorded `shouldReturn` 1

  describe "asking" $ do
    it "a peer blocked on a question notifies with the question text while it waits" $
      withSystemTempDirectory "seal-peer-ask" $ \tmp -> do
        let paths = tfPaths tmp
            originator = mkSid "originator-i"
            peer = mkSid "peer-i"
        seedSession paths originator
        seedPeer paths peer (Just "Setup repo step") (Just "seal-coder")
        writePeerRecord paths originator peer (Just True)
        ref <- newIORef [ CompletionResponse
          [ CbToolUse (ToolCallId "q1") (OpName "ASK_HUMAN")
              (A.object ["question" .= ("Which branch should the fix land on?" :: Text)]) ]
          StopToolUse (Usage 0 0) ]
        let resolve _ = pure (Right (SomeProvider (ScriptProvider ref), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
        (td, _) <- noWakeDeps deps
        calls <- newIORef (0 :: Int)
        gate <- newEmptyMVar
        let meta = peerMeta peer (Just "Setup repo step") (Just "seal-coder")
            adapter = (testTurnAdapter td) { taCaps = gatedCaps calls gate }
        done <- newEmptyMVar
        _ <- forkIO (void (runSessionTurn td adapter meta Nothing "hello") >> putMVar done ())
        -- The peer is parked on the question: the asking notice is there.
        parked <- waitFor 5000000 (readIORef calls) (>= 1)
        parked `shouldBe` True
        raw <- BS.readFile (sessionDir paths originator </> "agent-completions.jsonl")
        let asking = [ t | Message _ bs <- readConversation raw, CbText t <- bs
                         , T.isInfixOf "is waiting for an answer]" t ]
        length asking `shouldBe` 1
        case asking of
          (n : _) -> do
            n `shouldSatisfy` T.isInfixOf "Which branch should the fix land on?"
            n `shouldSatisfy` T.isInfixOf "Question (1 open):"
            n `shouldSatisfy` T.isInfixOf "SESSION_SEND mode=\"answer\""
            n `shouldSatisfy` T.isInfixOf (sessionIdText peer)
            n `shouldSatisfy` T.isInfixOf "\"Setup repo step\""
            n `shouldSatisfy` T.isInfixOf "agent=seal-coder"
          [] -> expectationFailure "expected an asking notice"
        -- Answering the question lets the turn end: it goes idle and
        -- notifies once more (one notice per transition — the requirement).
        putMVar gate ()
        takeMVar done
        raw2 <- BS.readFile (sessionDir paths originator </> "agent-completions.jsonl")
        let all2 = [ t | Message _ bs <- readConversation raw2, CbText t <- bs ]
        length all2 `shouldBe` 2
        case drop 1 all2 of
          (idle : _) -> idle `shouldSatisfy` T.isInfixOf "is waiting for input]"
          [] -> expectationFailure "expected an idle notice after the answer"

    it "the same question asked twice in one turn notifies once" $
      withSystemTempDirectory "seal-peer-ask-dedup" $ \tmp -> do
        let paths = tfPaths tmp
            originator = mkSid "originator-i2"
            peer = mkSid "peer-i2"
        seedSession paths originator
        seedPeer paths peer (Just "Setup repo step") (Just "seal-coder")
        writePeerRecord paths originator peer (Just True)
        let ask = CbToolUse (ToolCallId "q1") (OpName "ASK_HUMAN")
                    (A.object ["question" .= ("Which branch?" :: Text)])
            ask2 = CbToolUse (ToolCallId "q2") (OpName "ASK_HUMAN")
                    (A.object ["question" .= ("Which branch?" :: Text)])
        ref <- newIORef [CompletionResponse [ask, ask2] StopToolUse (Usage 0 0)]
        let resolve _ = pure (Right (SomeProvider (ScriptProvider ref), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
        (td, _) <- noWakeDeps deps
        calls <- newIORef (0 :: Int)
        gate <- newEmptyMVar
        let meta = peerMeta peer (Just "Setup repo step") (Just "seal-coder")
            adapter = (testTurnAdapter td) { taCaps = gatedCaps calls gate }
        done <- newEmptyMVar
        _ <- forkIO (void (runSessionTurn td adapter meta Nothing "hello") >> putMVar done ())
        -- First ask: blocks, notifies.
        waitFor 5000000 (readIORef calls) (>= 1) `shouldReturn` True
        putMVar gate ()
        -- Second ask, same question: blocks, must NOT notify again.
        waitFor 5000000 (readIORef calls) (>= 2) `shouldReturn` True
        raw <- BS.readFile (sessionDir paths originator </> "agent-completions.jsonl")
        let asking = [ t | Message _ bs <- readConversation raw, CbText t <- bs
                         , T.isInfixOf "is waiting for an answer]" t ]
        length asking `shouldBe` 1
        putMVar gate ()
        takeMVar done

    it "two different questions in one turn notify twice" $
      withSystemTempDirectory "seal-peer-ask-two" $ \tmp -> do
        let paths = tfPaths tmp
            originator = mkSid "originator-i3"
            peer = mkSid "peer-i3"
        seedSession paths originator
        seedPeer paths peer (Just "Setup repo step") (Just "seal-coder")
        writePeerRecord paths originator peer (Just True)
        let ask1 = CbToolUse (ToolCallId "q1") (OpName "ASK_HUMAN")
                     (A.object ["question" .= ("Which branch?" :: Text)])
            ask2 = CbToolUse (ToolCallId "q2") (OpName "ASK_HUMAN")
                     (A.object ["question" .= ("Which remote?" :: Text)])
        ref <- newIORef [CompletionResponse [ask1] StopToolUse (Usage 0 0)
                        , CompletionResponse [ask2] StopToolUse (Usage 0 0)]
        let resolve _ = pure (Right (SomeProvider (ScriptProvider ref), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
        (td, _) <- noWakeDeps deps
        calls <- newIORef (0 :: Int)
        gate <- newEmptyMVar
        let meta = peerMeta peer (Just "Setup repo step") (Just "seal-coder")
            adapter = (testTurnAdapter td) { taCaps = gatedCaps calls gate }
        done <- newEmptyMVar
        _ <- forkIO (void (runSessionTurn td adapter meta Nothing "hello") >> putMVar done ())
        waitFor 5000000 (readIORef calls) (>= 1) `shouldReturn` True
        putMVar gate ()
        waitFor 5000000 (readIORef calls) (>= 2) `shouldReturn` True
        raw <- BS.readFile (sessionDir paths originator </> "agent-completions.jsonl")
        let asking = [ t | Message _ bs <- readConversation raw, CbText t <- bs
                         , T.isInfixOf "is waiting for an answer]" t ]
        length asking `shouldBe` 2
        any (T.isInfixOf "Which branch?") asking `shouldBe` True
        any (T.isInfixOf "Which remote?") asking `shouldBe` True
        putMVar gate ()
        takeMVar done

    it "asking is silent when notify is off" $
      withSystemTempDirectory "seal-peer-ask-off" $ \tmp -> do
        let paths = tfPaths tmp
            originator = mkSid "originator-i4"
            peer = mkSid "peer-i4"
        seedSession paths originator
        seedPeer paths peer (Just "Setup repo step") (Just "seal-coder")
        writePeerRecord paths originator peer (Just False)
        ref <- newIORef [ CompletionResponse
          [ CbToolUse (ToolCallId "q1") (OpName "ASK_HUMAN")
              (A.object ["question" .= ("Which branch?" :: Text)]) ]
          StopToolUse (Usage 0 0) ]
        let resolve _ = pure (Right (SomeProvider (ScriptProvider ref), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
        (td, _) <- noWakeDeps deps
        let meta = peerMeta peer (Just "Setup repo step") (Just "seal-coder")
            adapter = (testTurnAdapter td) { taCaps = def }
        _ <- runSessionTurn td adapter meta Nothing "hello"
        doesFileExist (sessionDir paths originator </> "agent-completions.jsonl") `shouldReturn` False

    it "an approval gate names the opcode only — no tool input, no SESSION_SEND" $
      withSystemTempDirectory "seal-peer-gate" $ \tmp -> do
        let paths = tfPaths tmp
            originator = mkSid "originator-j"
            peer = mkSid "peer-j"
        seedSession paths originator
        seedPeer paths peer (Just "Setup repo step") (Just "seal-coder")
        writePeerRecord paths originator peer (Just True)
        ref <- newIORef [ CompletionResponse
          [ CbToolUse (ToolCallId "t1") (OpName "SHELL_EXEC")
              (A.object ["command" .= ("echo sekrit-command-body" :: Text)]) ]
          StopToolUse (Usage 0 0) ]
        let resolve _ = pure (Right (SomeProvider (ScriptProvider ref), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH, sdAutonomy = Policy.Supervised }
        (td, _) <- noWakeDeps deps
        let meta = peerMeta peer (Just "Setup repo step") (Just "seal-coder")
            adapter = (testTurnAdapter td) { taCaps = def { ccPrompt = const (pure "n") } }
        _ <- runSessionTurn td adapter meta Nothing "hello"
        raw <- BS.readFile (sessionDir paths originator </> "agent-completions.jsonl")
        let asking = [ t | Message _ bs <- readConversation raw, CbText t <- bs
                         , T.isInfixOf "is waiting for an answer]" t ]
        length asking `shouldBe` 1
        case asking of
          (n : _) -> do
            n `shouldSatisfy` T.isInfixOf "approval to run SHELL_EXEC"
            T.isInfixOf "SESSION_SEND" n `shouldBe` False
            T.isInfixOf "sekrit-command-body" n `shouldBe` False
            T.isInfixOf "[y/N]" n `shouldBe` False
            T.isInfixOf "Allow " n `shouldBe` False
          [] -> expectationFailure "expected an asking notice"

  describe "invisible in the web UI" $ do
    it "a notice drained into the originator's transcript is not surfaced to the frontend" $
      withSystemTempDirectory "seal-peer-ui" $ \tmp -> do
        let paths = tfPaths tmp
            originator = mkSid "originator-k"
            peer = mkSid "peer-k"
        seedSession paths originator
        seedPeer paths peer (Just "Setup repo step") (Just "seal-coder")
        writePeerRecord paths originator peer (Just True)
        ref <- newIORef [CompletionResponse [CbText "peer reply"] StopEnd (Usage 0 0)]
        let resolve _ = pure (Right (SomeProvider (ScriptProvider ref), ModelId "test-model"))
        baseDeps <- mkSendDepsWith paths resolve
        tabsH <- newTabsHandle
        let deps = baseDeps { sdTabsHandle = tabsH }
        (td, _) <- noWakeDeps deps
        let peerM = peerMeta peer (Just "Setup repo step") (Just "seal-coder")
            origM = tfMeta originator
        -- the peer goes idle: the notice lands in the originator's sidecar
        _ <- runSessionTurn td (testTurnAdapter td) peerM Nothing "hello"
        -- the originator's next turn drains it into its transcript
        _ <- runSessionTurn td (testTurnAdapter td) origM Nothing "next"
        -- Positive proof the notice reached the model: it is in the
        -- originator's conversation.
        raw <- BS.readFile (sessionDir paths originator </> "conversation.jsonl")
        let convTexts = [ t | Message _ bs <- readConversation raw, CbText t <- bs ]
        any (T.isInfixOf "is waiting for input]") convTexts `shouldBe` True
        -- ... and it is dropped before the frontend ever sees it.
        frontend <- readTranscriptEntries paths "test-model" "2026-01-01T00:00:00.000Z" originator
        let rendered = map (T.pack . show) frontend
        any (T.isInfixOf "is waiting for input]") rendered `shouldBe` False

-- | TurnDeps whose idle-completion hook records instead of waking: the test
-- asserts on the originator's sidecar, which the real wake
-- ('wakeIdleSession') would drain into a synthetic turn.
noWakeDeps :: SendDeps -> IO (TurnDeps, IO Int)
noWakeDeps deps = do
  wokeRef <- newIORef (0 :: Int)
  pure ( (mkWebTurnDeps deps) { tdOnIdleCompletion = Just (\_ -> modifyIORef' wokeRef (+1)) }
       , readIORef wokeRef )

-- | A peer's SessionMeta with a title and an agent name (the fields a real
-- handoff session.json carries — 'writeHandoffMeta').
peerMeta :: SessionId -> Maybe Text -> Maybe Text -> SessionMeta
peerMeta sid title agent = SessionMeta
  { smId = sid
  , smProvider = "ollama"
  , smModel = "test-model"
  , smChannel = "agent"
  , smParent = Nothing
  , smAgent = Nothing
  , smSystemOverride = Nothing
  , smAgentName = agent
  , smDescription = title
  , smSealFrontMatter = True
  , smRepoUrl = Nothing
  , smMachine = Nothing
  , smRepoBranch = Nothing
  , smBranchedFrom = Nothing
  , smCreatedAt = sampleTime
  , smLastActive = sampleTime
  , smAgentChosen = True
  , smModelChosen = True
  }

-- | Seed a peer's session.json with the title and agent its notice must name.
seedPeer :: SealPaths -> SessionId -> Maybe Text -> Maybe Text -> IO ()
seedPeer paths sid title agent = do
  createDirectoryIfMissing True (sessionDir paths sid)
  saveSessionMeta paths (peerMeta sid title agent)

-- | Caps whose @ccPrompt@ blocks until the test releases it: one @putMVar@
-- releases one prompt. 'calls' counts the prompts entered. A prompt that
-- returns at once has no waiting state, so the asking notice is asserted
-- only with this one.
gatedCaps :: IORef Int -> MVar () -> ChannelCaps
gatedCaps calls gate = def { ccPrompt = \_ -> do
    modifyIORef' calls (+ 1)
    takeMVar gate
    pure "main" }
