{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.LoopSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Exception (try)
import Control.Monad (when)
import Control.Monad.IO.Class (liftIO)
import Data.Time (getCurrentTime)
import Data.Aeson (Value (..), object, (.=))
import Data.Aeson qualified as A
import Data.Map qualified as Map
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Char8 qualified as BS8
import Data.ByteString.Lazy qualified as BL
import Data.IORef
import Data.Maybe (mapMaybe, fromJust, fromMaybe, isJust, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import System.IO.Unsafe (unsafePerformIO)
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import qualified Data.Vector as V

import Seal.Agent.ContextChoice
  ( ChoiceAnswer (..), contextTooLargeWarning
  , noticeAutoHandoff, noticeCompact, noticeHandoffFailed, noticeManualHandoff
  , noticeNoChoice, noticeUnattended )
import Seal.Channel.Caps (AskPrompt (..), ChannelCaps (..))
import Data.Default (def)
import Seal.Core.ChannelKind (ChannelKind (..))
import Seal.Core.MessageSource (MessageSource, mkConversationId, mkMessageSource, mkUserId)
import Seal.Core.Types
import Seal.Handles.AskReply
  (newApprovalCache, noPromptReply, sentinelTimedOut)
import Seal.Handles.Transcript
  ( fakeIndexedTranscript, withIndexedTranscript, IndexedTranscriptWrite (..)
  , itwRecordAndAck, itwReadConversation, recordSessionNoticeEntry
  , IndexedTranscriptHandle )
import Seal.ISA.Opcode
import Seal.ISA.Registry
import Seal.ISA.Ops.Shell (shellExecOp)
import Seal.Providers.Class
import Seal.Security.Policy (AutonomyLevel (..), SecurityPolicy (..), AllowList (..))
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Transcript.Conv (readConversation)
import Seal.Transcript.Entries (EnvelopeDelta (..), EntryRecord (..), EntryKind (..))
import Seal.Transcript.Reconstruct (reconstruct)
import Seal.Transcript.ToolTally (ToolTally (..), sumTallies, tallyFromMeta)
import Seal.Transcript.TurnFailure (FailureCause (..), ProviderFailed (..))
import Seal.Transcript.Types (Direction (..), TranscriptEntry (..))
import Seal.Logging.Logger (testSealLogger)
import Seal.Types.App (App, runApp)
import Seal.Types.Config (defaultConfig)
import Seal.Types.Env (mkEnv)
import Seal.Tools.OutputTransform (defaultTransform)
import Seal.Tools.OutputLog (OutputLogDir (..))
import Seal.Agent.Env
import Seal.Tools.Exec.UIO.Internal (mkTestUIOEnv)
import Seal.SourceControl.Clone (stubCloneDeps)
import Seal.Tools.Exec.Abort (AbortFlag, newAbortFlag, setAbort)
import Seal.ISA.RepeatDetect
  (RepeatTrack, newRepeatTrack, repeatWarnNote, repeatBlockedMessage)
import Seal.Tools.Exec.UntrustedIO
  ( UntrustedIO (..), mkRemoteUntrustedIOStub )
import Seal.Agent.StreamTimeout (StreamTimeoutConfig (..), defaultStreamTimeoutConfig)
import Seal.Tools.Timeout (defaultToolTimeoutConfig)
import Seal.Agent.Loop
import Seal.Agent.VccCompaction (defaultVccConfig)

-- | A shared test abort flag (top-level, created once via unsafePerformIO).
-- Test turns clear it at runTurn entry; no test relies on abort behavior
-- (they all run non-aborting opcodes), so a single shared flag is fine.
testAbortFlag :: AbortFlag
testAbortFlag = unsafePerformIO newAbortFlag
{-# NOINLINE testAbortFlag #-}

-- | A shared test repeat track (top-level, created once via
-- unsafePerformIO). None of the pre-existing loop tests dispatch an
-- opcode in 'Seal.ISA.RepeatDetect.repeatScope' (SESSION_MANAGE /
-- SESSION_GET), so a single shared track is behaviorally inert for them;
-- the repeat-detection tests below build their own fresh tracks.
testRepeatTrack :: RepeatTrack
testRepeatTrack = unsafePerformIO newRepeatTrack
{-# NOINLINE testRepeatTrack #-}

-- | A provider that returns a scripted list of responses, one per call.
newtype ScriptProvider = ScriptProvider (IORef [CompletionResponse])

instance Provider ScriptProvider where
  listModels _ = pure (Right [])
  complete (ScriptProvider ref) _ = do
    rs <- readIORef ref
    case rs of
      (x:xs) -> writeIORef ref xs >> pure (Right x)
      [] -> pure (Right (CompletionResponse [CbText "done"] StopEnd (Usage 0 0)))

-- | A provider that returns a scripted list of responses, one per call,
-- and records the messages of every request it is given. Lets a test
-- assert what the model actually saw on each request of a turn.
newtype RecordingProvider = RecordingProvider (IORef [CompletionResponse], IORef [[Message]])

instance Provider RecordingProvider where
  listModels _ = pure (Right [])
  complete (RecordingProvider (scriptRef, seenRef)) req = do
    modifyIORef' seenRef (++ [crMessages req])
    rs <- readIORef scriptRef
    case rs of
      (x:xs) -> writeIORef scriptRef xs >> pure (Right x)
      [] -> pure (Right (CompletionResponse [CbText "done"] StopEnd (Usage 0 0)))

-- | A provider that returns a scripted list of responses (one per call)
-- and counts how many times it was called. Used to assert the loop does
-- not recurse into a second LLM call after a mid-turn abort.
newtype ScriptProviderCounting = ScriptProviderCounting (IORef Int, IORef [CompletionResponse])

instance Provider ScriptProviderCounting where
  listModels _ = pure (Right [])
  complete (ScriptProviderCounting (countRef, scriptRef)) _ = do
    modifyIORef' countRef (+ 1)
    rs <- readIORef scriptRef
    case rs of
      (x:xs) -> writeIORef scriptRef xs >> pure (Right x)
      [] -> pure (Right (CompletionResponse [CbText "done"] StopEnd (Usage 0 0)))

-- | A provider for the VCC long-turn test: every main request emits a tool
-- call to HUGE_OP until the count runs out; the summarizer request (ToolNone)
-- returns a valid LLM checkpoint.
newtype VccFallbackProvider = VccFallbackProvider (IORef Int)

instance Provider VccFallbackProvider where
  listModels _ = pure (Right [])
  complete (VccFallbackProvider ref) req
    | crToolChoice req == ToolNone =
        pure (Right (CompletionResponse
          [CbText "<state_snapshot><objective>summarized goal</objective><next_step>continue</next_step></state_snapshot>"]
          StopEnd (Usage 0 0)))
    | otherwise = do
        n <- readIORef ref
        if n < 20
          then do
            writeIORef ref (n + 1)
            pure (Right (CompletionResponse
              [CbToolUse (ToolCallId ("huge-" <> T.pack (show n))) (OpName "HUGE_OP") (object [])]
              StopToolUse (Usage 0 0)))
          else pure (Right (CompletionResponse [CbText "done"] StopEnd (Usage 0 0)))

-- | A provider that always fails with a fixed error message.
newtype FailingProvider = FailingProvider Text

instance Provider FailingProvider where
  listModels _ = pure (Right [])
  complete (FailingProvider err) _ = pure (Left err)

-- | A provider that always fails with a fixed error message and counts calls.
-- Used to assert no retries happen on non-retryable errors.
newtype CountingFailProvider = CountingFailProvider (IORef Int, Text)

instance Provider CountingFailProvider where
  listModels _ = pure (Right [])
  complete (CountingFailProvider (ref, err)) _ = do
    modifyIORef' ref (+ 1)
    pure (Left err)

-- | A provider that fails the first @n@ calls with the given error, then
-- succeeds with the scripted response. Used to verify retry behavior: the
-- turn loop retries transient provider errors with exponential backoff.
newtype FlakyProvider = FlakyProvider (IORef (Int, CompletionResponse, Text))

instance Provider FlakyProvider where
  listModels _ = pure (Right [])
  complete (FlakyProvider ref) _ = do
    (n, ok, err) <- readIORef ref
    if n <= 0
      then pure (Right ok)
      else do
        writeIORef ref (n - 1, ok, err)
        pure (Left err)

-- | A provider whose stream emits one text chunk at a fixed interval for a
-- fixed number of chunks, then finishes. Used to pin the stream watchdog's
-- core invariant (#369): an ACTIVELY-STREAMING response is never killed by
-- the idle window, however long it runs overall.
newtype TrickleProvider = TrickleProvider (Int, Int)  -- (interval μs, chunk count)

instance Provider TrickleProvider where
  listModels _ = pure (Right [])
  complete _ _ = pure (Right (CompletionResponse [CbText "done"] StopEnd (Usage 0 0)))
  streamComplete (TrickleProvider (intervalUs, n)) _ k = go n
    where
      go 0 = do
        _ <- k (StreamDone StopEnd (Usage 0 0))
        pure (Right (StreamOutcome StopEnd (Usage 0 0)))
      go i = do
        _ <- k (StreamTextChunk "x")
        threadDelay intervalUs
        go (i - 1)

-- | A provider whose stream emits one chunk and then goes silent forever —
-- an open connection that never sends again. The watchdog must kill it at
-- the idle window with the truthful stall message.
data StallProvider = StallProvider

instance Provider StallProvider where
  listModels _ = pure (Right [])
  complete _ _ = pure (Right (CompletionResponse [CbText "done"] StopEnd (Usage 0 0)))
  streamComplete StallProvider _ k = do
    _ <- k (StreamTextChunk "x")
    let wait :: IO (Either Text StreamOutcome)
        wait = threadDelay 1_000_000 >> wait
    wait

-- | A minimal env for the stream-watchdog integration tests. The watchdog
-- windows default to the compiled-in ones; each test overrides
-- 'aeStreamTimeout' via record update.
watchdogEnv
  :: SomeProvider -> IndexedTranscriptHandle -> IORef Bool -> IO AgentEnv
watchdogEnv prov h stopFanoutDoneRef = do
  approvals <- newApprovalCache
  pure AgentEnv
    { aeProvider = prov
    , aeProviderLabel = "ollama"
    , aeModel = ModelId "m"
    , aeSystem = Nothing
    , aeRegistry = mkRegistry []
    , aeTranscript = h
    , aeBackend = localBackend
    , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
    , aeCaps = def
    , aeSession = either (error "sid") id (mkSessionId "s1")
    , aeMaxTurns = 8
    , aeChannel = "test"
    , aeMessageSource = Nothing
    , aeAutonomy = Full
    , aeApprovals = approvals
    , aeDebugRequestsPath = Nothing
    , aeDebugResponsePath = Nothing
    , aeOnEntry = pure ()
    , aeMaxModelRetries = 3
    , aeRetryBaseDelayMs = 1000
    , aeOnUserMessage = Nothing
    , aeOnStop = Nothing
    , aeStopFanoutDone = stopFanoutDoneRef
    , aeOnToolCall = \_ _ -> pure ()
    , aeOnTextDelta = Nothing
    , aeOnDemandSchemas = False
    , aeVccCompaction = Nothing
    , aeLogPath = Nothing
    , aeAbortFlag = testAbortFlag
    , aeRepeatTrack = testRepeatTrack
    , aeToolTimeout = defaultToolTimeoutConfig
    , aeOutputLogDir = Nothing
    , aeOutputTransform = defaultTransform
    , aeStreamTimeout = defaultStreamTimeoutConfig
    }

-- | A provider that always returns a truncated (StopMaxTokens) response and
-- counts how many times it was called. Used to verify the continuation
-- retry cap (1 initial + 3 continuations = 4 calls, then give-up).
newtype CountingTruncProvider = CountingTruncProvider (IORef Int)

instance Provider CountingTruncProvider where
  listModels _ = pure (Right [])
  complete (CountingTruncProvider ref) _ = do
    modifyIORef' ref (+ 1)
    pure (Right (CompletionResponse [CbText "partial"] StopMaxTokens (Usage 1 100)))

-- | A provider that captures each CompletionRequest it receives (for
-- inspecting crMessages after the turn) and returns a scripted response.
newtype CapturingProvider = CapturingProvider (IORef [CompletionRequest], IORef [CompletionResponse])

instance Provider CapturingProvider where
  listModels _ = pure (Right [])
  complete (CapturingProvider (reqRef, scriptRef)) req = do
    modifyIORef' reqRef (++ [req])
    rs <- readIORef scriptRef
    case rs of
      (x:xs) -> writeIORef scriptRef xs >> pure (Right x)
      [] -> pure (Right (CompletionResponse [CbText "done"] StopEnd (Usage 0 0)))

-- | A provider that streams the given text chunks, then sets the abort
-- flag (as a Stop would) and hangs until the loop cancels it.
data PartialStreamProvider = PartialStreamProvider AbortFlag [Text]

instance Provider PartialStreamProvider where
  listModels _ = pure (Right [])
  complete _ _ = pure (Left "not used")
  streamComplete (PartialStreamProvider flag chunks) _ k = do
    mapM_ (k . StreamTextChunk) chunks
    setAbort flag
    threadDelay 5000000
    pure (Left "should have been cancelled")

-- | Run one turn against 'PartialStreamProvider'; the conversation, the
-- entries, what the arrival channel was sent, what the fan-out got, and
-- whether the stop fan-out counted as done.
runStoppedStream :: [Text] -> IO ([Message], [EntryRecord], [Text], [Text], Bool)
runStoppedStream chunks = do
  (_, conv, entries, sent, fanned, done) <- runStreamTurn (\flag -> SomeProvider (PartialStreamProvider flag chunks))
  pure (conv, entries, sent, fanned, done)

-- | A provider that, on its first attempt, streams the given events and
-- then fails with a transient error; every later attempt streams the
-- second list and finishes normally. Used to pin that a retried model call
-- leaves the dead attempt's text and tool calls behind.
data DyingThenLiveStreamProvider = DyingThenLiveStreamProvider
  (IORef Int) [StreamEvent] [StreamEvent]

instance Provider DyingThenLiveStreamProvider where
  listModels _ = pure (Right [])
  complete _ _ = pure (Left "not used")
  streamComplete (DyingThenLiveStreamProvider ref dead live) _ k = do
    n <- readIORef ref
    writeIORef ref (n + 1)
    if n == 0
      then do
        mapM_ k dead
        pure (Left "HTTP 503: upstream unavailable")
      else do
        mapM_ k live
        pure (Right (StreamOutcome StopEnd (Usage 1 2)))

-- | A provider that streams the given text chunks, then reports that the
-- reply broke off (the connection dropped midway).
newtype BrokenStreamProvider = BrokenStreamProvider [Text]

instance Provider BrokenStreamProvider where
  listModels _ = pure (Right [])
  complete _ _ = pure (Left "not used")
  streamComplete (BrokenStreamProvider chunks) _ k = do
    mapM_ (k . StreamTextChunk) chunks
    pure (Left "the reply from http://127.0.0.1:9/v1 broke off before it finished")

-- | Run one turn against a streaming provider; how the turn ended, the
-- conversation, the entries, what the arrival channel was sent, what the
-- stop fan-out got, and whether the stop fan-out counted as done.
runStreamTurn
  :: (AbortFlag -> SomeProvider)
  -> IO (Either ProviderFailed (), [Message], [EntryRecord], [Text], [Text], Bool)
runStreamTurn = runStreamTurnWith id

-- | 'runStreamTurn' with the channel caps adjusted (e.g. to observe
-- 'ccResponseRestart').
runStreamTurnWith
  :: (ChannelCaps -> ChannelCaps)
  -> (AbortFlag -> SomeProvider)
  -> IO (Either ProviderFailed (), [Message], [EntryRecord], [Text], [Text], Bool)
runStreamTurnWith = runStreamTurnReg []

-- | 'runStreamTurnWith' against a registry holding the given opcodes.
runStreamTurnReg
  :: [Opcode] -> (ChannelCaps -> ChannelCaps) -> (AbortFlag -> SomeProvider)
  -> IO (Either ProviderFailed (), [Message], [EntryRecord], [Text], [Text], Bool)
runStreamTurnReg ops tweakCaps mkProvider = do
  approvals <- newApprovalCache
  sent <- newIORef ([] :: [Text])
  fanned <- newIORef ([] :: [Text])
  abortFlag <- newAbortFlag
  (h, readState) <- fakeIndexedTranscript
  stopFanoutDoneRef <- newIORef False
  let env = AgentEnv
        { aeProvider = mkProvider abortFlag
        , aeProviderLabel = "ollama"
        , aeStreamTimeout = defaultStreamTimeoutConfig
        , aeModel = ModelId "m"
        , aeSystem = Nothing
        , aeRegistry = mkRegistry ops
        , aeTranscript = h
        , aeBackend = localBackend
        , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
        , aeCaps = tweakCaps (def { ccSend = \t -> modifyIORef' sent (++ [t]), ccStreaming = True })
        , aeSession = either (error "sid") id (mkSessionId "s1")
        , aeMaxTurns = 8
        , aeChannel = "test"
        , aeMessageSource = Nothing
        , aeAutonomy = Full
        , aeApprovals = approvals
        , aeDebugRequestsPath = Nothing
        , aeDebugResponsePath = Nothing
        , aeOnEntry = pure ()
        , aeMaxModelRetries = 3
        , aeRetryBaseDelayMs = 1000
        , aeOnUserMessage = Nothing
        , aeOnStop = Just (\t -> modifyIORef' fanned (++ [t]))
        , aeStopFanoutDone = stopFanoutDoneRef
        , aeOnToolCall = \_ _ -> pure ()
        , aeOnTextDelta = Nothing
        , aeOnDemandSchemas = False
        , aeVccCompaction = Nothing
        , aeLogPath = Nothing
        , aeAbortFlag = abortFlag
        , aeRepeatTrack = testRepeatTrack
        , aeToolTimeout = defaultToolTimeoutConfig
        , aeOutputLogDir = Nothing
        , aeOutputTransform = defaultTransform
        }
  ended <- try (runTestApp (runTurn env "hello"))
  (conv, entries) <- readState
  (,,,,,) ended conv entries <$> readIORef sent <*> readIORef fanned <*> readIORef stopFanoutDoneRef

runTestApp :: App a -> IO a
runTestApp act = do
  logger <- testSealLogger
  env <- mkEnv logger defaultConfig
  runApp env act

-- | The tool-result blocks (error flag + parts) from the final captured
-- request: the last provider call of a turn sees every tool result fed
-- back during the turn, so these are the results the model observed.
lastRequestToolResults :: [CompletionRequest] -> [(Bool, [ToolResultPart])]
lastRequestToolResults reqs = case reverse reqs of
  (lastReq : _) ->
    [ (cbIsError b, cbParts b)
    | b <- concatMap msgContent (crMessages lastReq)
    , CbToolResult{} <- pure b ]
  [] -> []

-- | Matches the failure the loop throws for a provider error with this cause.
providerFailed :: FailureCause -> Selector ProviderFailed
providerFailed cause (ProviderFailed c _) = c == cause

spec :: Spec
spec = describe "Seal.Agent.Loop" $ do
  describe "requestMeta" $ do
    it "stamps the source's channel, conversation id, and user id" $ do
      let ms = requestMetaSampleSource (Just "12345")
      Map.lookup "channel" (requestMeta "web" (Just ms))
        `shouldBe` Just (String "telegram")
      Map.lookup "conversationId" (requestMeta "web" (Just ms))
        `shouldBe` Just (String "tg:12345")
      Map.lookup "userId" (requestMeta "web" (Just ms))
        `shouldBe` Just (String "12345")

    it "falls back to the arrival channel and stamps no id without a source" $
      requestMeta "cli" Nothing `shouldBe` Map.fromList [("channel", String "cli")]

    it "omits userId when the source carried no sender id" $ do
      let ms = requestMetaSampleSource Nothing
      Map.lookup "userId" (requestMeta "web" (Just ms)) `shouldBe` Nothing
      Map.lookup "conversationId" (requestMeta "web" (Just ms))
        `shouldBe` Just (String "tg:12345")

  describe "message origin" $ do
    -- The gap this closes: the agent must be able to tell several senders
    -- apart in a group chat. entries.jsonl's erMeta only describes the
    -- CURRENT turn's arrival, which is not what the model reads — it reads
    -- conversation.jsonl. So the origin rides on the message itself (and is
    -- persisted with it), and the loop renders it into the request text.
    it "records the origin with the conversation line and tags the request" $
      withSystemTempDirectory "seal-loop-origin" $ \dir -> do
        approvals <- newApprovalCache
        reqRef <- newIORef ([] :: [CompletionRequest])
        scriptRef <- newIORef
          [ CompletionResponse [CbText "hi back"] StopEnd (Usage 1 2) ]
        stopFanoutDoneRef <- newIORef False
        withIndexedTranscript dir $ \h -> do
          let env = AgentEnv
                { aeProvider = SomeProvider (CapturingProvider (reqRef, scriptRef))
                , aeProviderLabel = "ollama"
                , aeModel = ModelId "m"
                , aeSystem = Nothing
                , aeRegistry = mkRegistry []
                , aeTranscript = h
                , aeBackend = localBackend
                , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                , aeCaps = def
                , aeSession = either (error "sid") id (mkSessionId "s1")
                , aeMaxTurns = 8
                , aeChannel = "telegram"
                , aeMessageSource = Just (requestMetaSampleSource (Just "12345"))
                , aeAutonomy = Full
                , aeApprovals = approvals
                , aeDebugRequestsPath = Nothing
                , aeDebugResponsePath = Nothing
                , aeOnEntry = pure ()
                , aeMaxModelRetries = 3
                , aeRetryBaseDelayMs = 1000
                , aeOnUserMessage = Nothing
                , aeOnStop = Nothing
                , aeStopFanoutDone = stopFanoutDoneRef
                , aeOnToolCall = \_ _ -> pure ()
                , aeOnTextDelta = Nothing
                , aeOnDemandSchemas = False
                , aeVccCompaction = Nothing
                , aeLogPath = Nothing
                , aeAbortFlag = testAbortFlag
                , aeRepeatTrack = testRepeatTrack
                , aeToolTimeout = defaultToolTimeoutConfig
                , aeOutputLogDir = Nothing
                , aeOutputTransform = defaultTransform
                , aeStreamTimeout = defaultStreamTimeoutConfig
                }
          runTestApp (runTurn env "hi")
        -- What the model reads: the tag in front of the user's words.
        reqs <- readIORef reqRef
        let sentUserTexts = [ t
                            | req <- take 1 reqs
                            , m <- crMessages req
                            , CbText t <- msgContent m ]
        sentUserTexts `shouldBe` ["[telegram:12345] hi"]
        -- What the transcript keeps: clean text + the structured origin.
        raw <- BS8.readFile (dir </> "conversation.jsonl")
        case BS8.lines raw of
          [] -> expectationFailure "conversation.jsonl is empty"
          (firstLine : _) ->
            case A.eitherDecodeStrict firstLine :: Either String Message of
              Left e  -> expectationFailure ("bad conversation line: " <> e)
              Right m -> do
                msgContent m `shouldBe` [CbText "hi"]
                msgOrigin m `shouldBe`
                  Just (MessageOrigin "telegram" (Just "12345") (Just "tg:12345") Nothing Nothing)

  describe "stripToolCallXml" $ do
    it "removes a complete <invoke> block" $ do
      let input = "before<invoke name=\"FILE_READ\"></invoke>after"
          result = stripToolCallXml input
      result `shouldBe` "beforeafter"

    it "strips orphan param tags WITHOUT leaving the bare key/value text" $ do
      -- The garbled-text bug: when the model emits arg_key/arg_value tags
      -- without a surrounding <invoke> block, stripping just the tags
      -- leaves the bare key/value text concatenated (garbled output).
      -- The fix must strip the entire key+value span.
      let input = "<arg_key>binary</arg_key><arg_value>git</arg_value><arg_key>args</arg_key><arg_value>[\"fetch\"]</arg_value><arg_key>cwd</arg_key><arg_value>seal-harness</arg_value>"
          result = stripToolCallXml input
      result `shouldBe` ""

    it "strips orphan closing tags when opening arg_key is missing (session 20261007 crash)" $ do
      -- The model emitted a tool call as XML but the opening arg_key tag
      -- was missing (or stripped by a prior step). The text is:
      --   limit</arg_key><arg_value>15</arg_value>
      -- Without the fix, this passes through as garbled text.
      let input = "limit</arg_key><arg_value>15</arg_value>"
          result = stripToolCallXml input
      result `shouldBe` ""

    it "leaves normal prose untouched" $
      stripToolCallXml "hello world" `shouldBe` "hello world"

    it "strips a trailing partial invoke opener (truncation cut)" $ do
      let input = "some text<invoke na"
          result = stripToolCallXml input
      result `shouldBe` "some text"

  it "dispatches a tool call then emits the final text" $ do
    approvals <- newApprovalCache
    sent <- newIORef ([] :: [Text])
    ran <- newIORef (0 :: Int)
    let caps = def
                 { ccSend = \t -> modifyIORef' sent (++ [t]) }
        stubOp = TrustedOpcode (OpName "PING") Trusted "p" (object []) (object [])
                    (const (Right ())) False
                    (\_ _ -> do
                      liftIO (modifyIORef' ran (+ 1))
                      pure (OpResult [TrpText "pong"] False Null))
        script =
          [ CompletionResponse
              [CbToolUse (ToolCallId "t1") (OpName "PING") (object [])]
              StopToolUse
              (Usage 0 0)
          , CompletionResponse [CbText "all done"] StopEnd (Usage 0 0)
          ]
    ref <- newIORef script
    (h, _) <- fakeIndexedTranscript
    stopFanoutDoneRef <- newIORef False
    let env = AgentEnv
                { aeProvider = SomeProvider (ScriptProvider ref)
                , aeProviderLabel = "ollama"
                , aeModel = ModelId "m"
                , aeSystem = Nothing
                , aeRegistry = mkRegistry [stubOp]
                , aeTranscript = h
                , aeBackend = localBackend
                , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                , aeCaps = caps
                , aeSession = either (error "sid") id (mkSessionId "s1")
                , aeMaxTurns = 8
                , aeChannel = "test"
                , aeMessageSource = Nothing
                , aeAutonomy = Full
                , aeApprovals = approvals
                , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                , aeOnDemandSchemas = False
                , aeVccCompaction = Nothing
                , aeLogPath = Nothing
                , aeAbortFlag = testAbortFlag
                , aeRepeatTrack = testRepeatTrack
                , aeToolTimeout = defaultToolTimeoutConfig
                , aeOutputLogDir = Nothing
                , aeOutputTransform = defaultTransform
                , aeStreamTimeout = defaultStreamTimeoutConfig
                }
    runTestApp (runTurn env "hello")
    readIORef ran `shouldReturn` 1
    -- Streaming: the final text "all done" is sent as a delta (no prefix).
    readIORef sent `shouldReturn` ["all done"]

  it "writes the conversation + entries to the indexed transcript" $ do
    approvals <- newApprovalCache
    sent <- newIORef ([] :: [Text])
    let caps = def
                 { ccSend = \t -> modifyIORef' sent (++ [t]) }
        script =
          [ CompletionResponse [CbText "reply"] StopEnd (Usage 1 2) ]
    ref <- newIORef script
    (h, readState) <- fakeIndexedTranscript
    stopFanoutDoneRef <- newIORef False
    let env = AgentEnv
                { aeProvider = SomeProvider (ScriptProvider ref)
                , aeProviderLabel = "ollama"
                , aeModel = ModelId "m"
                , aeSystem = Nothing
                , aeRegistry = mkRegistry []
                , aeTranscript = h
                , aeBackend = localBackend
                , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                , aeCaps = caps
                , aeSession = either (error "sid") id (mkSessionId "s1")
                , aeMaxTurns = 8
                , aeChannel = "test"
                , aeMessageSource = Nothing
                , aeAutonomy = Full
                , aeApprovals = approvals
                , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                , aeOnDemandSchemas = False
                , aeVccCompaction = Nothing
                , aeLogPath = Nothing
                , aeAbortFlag = testAbortFlag
                , aeRepeatTrack = testRepeatTrack
                , aeToolTimeout = defaultToolTimeoutConfig
                , aeOutputLogDir = Nothing
                , aeOutputTransform = defaultTransform
                , aeStreamTimeout = defaultStreamTimeoutConfig
                }
    runTestApp (runTurn env "hi")
    (msgs, entries) <- readState
    -- conversation.jsonl: user "hi" + assistant "reply" (2 lines)
    length msgs `shouldBe` 2
    -- entries.jsonl: one Request (user) + one Response (assistant) = 2 entries
    length entries `shouldBe` 2
    -- the response entry carries usage
    case drop 1 entries of
      [resp] -> erUsage resp `shouldBe` Just (Usage 1 2)
      _      -> expectationFailure "expected exactly one response entry"

  -- Regression: a second turn must load the prior conversation from disk so
  -- the model sees the full history, and the indexed transcript writer's diff-based
  -- appender never duplicates messages. Before the fix, runTurn started each
  -- turn with only the new user message, so (a) the model answered as if it
  -- was a fresh chat (ignoring all prior turns) and (b) the writer's diff
  -- against the on-disk conversation failed (the incoming list was not a
  -- prefix-extension of the on-disk list) and the fallback re-appended the
  -- whole incoming list every iteration, corrupting conversation.jsonl with
  -- duplicate user + assistant lines.
  it "a second turn loads the prior conversation, no duplication" $
    withSystemTempDirectory "seal-loop" $ \dir -> do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      let caps = def
                   { ccSend = \t -> modifyIORef' sent (++ [t]) }
          -- Two scripted responses: turn 1 replies "hi back"; turn 2 replies
          -- "ok". The script is consumed top-to-bottom across both turns.
          script1 = [ CompletionResponse [CbText "hi back"] StopEnd (Usage 1 2) ]
          script2 = [ CompletionResponse [CbText "ok"]      StopEnd (Usage 3 4) ]
      ref <- newIORef (script1 ++ script2)
      withIndexedTranscript dir $ \h -> do
        stopFanoutDoneRef <- newIORef False
        let mkEnv' = AgentEnv
                      { aeProvider = SomeProvider (ScriptProvider ref)
                      , aeProviderLabel = "ollama"
                      , aeModel = ModelId "m"
                      , aeSystem = Nothing
                      , aeRegistry = mkRegistry []
                      , aeTranscript = h
                      , aeBackend = localBackend
                      , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                      , aeCaps = caps
                      , aeSession = either (error "sid") id (mkSessionId "s1")
                      , aeMaxTurns = 8
                      , aeChannel = "test"
                      , aeMessageSource = Nothing
                      , aeAutonomy = Full
                      , aeApprovals = approvals
                      , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                      , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                      , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                      , aeOnDemandSchemas = False
                      , aeVccCompaction = Nothing
                      , aeLogPath = Nothing
                      , aeAbortFlag = testAbortFlag
                      , aeRepeatTrack = testRepeatTrack
                      , aeToolTimeout = defaultToolTimeoutConfig
                      , aeOutputLogDir = Nothing
                      , aeOutputTransform = defaultTransform
                      , aeStreamTimeout = defaultStreamTimeoutConfig
                      }
        runTestApp (runTurn mkEnv' "hi")
        runTestApp (runTurn mkEnv' "how are you")
      -- The on-disk conversation.jsonl must contain exactly 4 lines:
      --   user "hi", assistant "hi back", user "how are you", assistant "ok"
      -- Before the fix it contained 9+ lines with duplicate user messages.
      convContents <- BS8.readFile (dir </> "conversation.jsonl")
      length (BS8.lines convContents) `shouldBe` 4
      -- The second request entry's convLen must be 3 (the prior 2 lines +
      -- the new user message), confirming the model saw the full history.
      -- (The provider also received the full history: assert that turn 2
      -- observed the prior conversation by checking the final assistant
      -- text is "ok" and nothing was duplicated into the output.)
      readIORef sent `shouldReturn` ["hi back", "ok"]

  -- Debug-transcript: when aeDebugRequestsPath is set, each LLM request is
  -- written in full (including the complete message history) to requests.jsonl,
  -- one line per request. This lets us verify the model actually received the
  -- full conversation history (the bug hypothesis: the indexed transcript storage format's
  -- reconstruction was only surfacing the latest message, not the history).
  it "writes the full CompletionRequest to requests.jsonl when aeDebugRequestsPath is set" $
    withSystemTempDirectory "seal-loop-debug" $ \dir -> do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      let caps = def
                   { ccSend = \t -> modifyIORef' sent (++ [t]) }
          script1 = [ CompletionResponse [CbText "hi back"] StopEnd (Usage 1 2) ]
          script2 = [ CompletionResponse [CbText "ok"]      StopEnd (Usage 3 4) ]
      ref <- newIORef (script1 ++ script2)
      let reqPath = dir </> "requests.jsonl"
      withIndexedTranscript dir $ \h -> do
        stopFanoutDoneRef <- newIORef False
        let mkEnv' = AgentEnv
                      { aeProvider = SomeProvider (ScriptProvider ref)
                      , aeProviderLabel = "ollama"
                      , aeModel = ModelId "m"
                      , aeSystem = Nothing
                      , aeRegistry = mkRegistry []
                      , aeTranscript = h
                      , aeBackend = localBackend
                      , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                      , aeCaps = caps
                      , aeSession = either (error "sid") id (mkSessionId "s1")
                      , aeMaxTurns = 8
                      , aeChannel = "test"
                      , aeMessageSource = Nothing
                      , aeAutonomy = Full
                      , aeApprovals = approvals
                      , aeDebugRequestsPath = Just reqPath
                  , aeDebugResponsePath = Nothing                      , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                      , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                      , aeOnDemandSchemas = False
                      , aeVccCompaction = Nothing
                      , aeLogPath = Nothing
                      , aeAbortFlag = testAbortFlag
                      , aeRepeatTrack = testRepeatTrack
                      , aeToolTimeout = defaultToolTimeoutConfig
                      , aeOutputLogDir = Nothing
                      , aeOutputTransform = defaultTransform
                      , aeStreamTimeout = defaultStreamTimeoutConfig
                      }
        runTestApp (runTurn mkEnv' "hi")
        runTestApp (runTurn mkEnv' "how are you")
      -- requests.jsonl has one line per provider call. Each line is the full
      -- CompletionRequest JSON. Turn 1 sends 1 message (user "hi"); turn 2
      -- sends 3 messages (user "hi", assistant "hi back", user "how are you").
      reqContents <- BS8.readFile reqPath
      let reqLines = BS8.lines reqContents
      length reqLines `shouldBe` 2
      -- Decode each line as a CompletionRequest and check crMessages length.
      let decodeReq bs = case A.eitherDecodeStrict bs :: Either String CompletionRequest of
            Right r  -> r
            Left e   -> error ("failed to decode request line: " <> e)
          reqs = map decodeReq reqLines
      -- Turn 1: the model sees just the new user message.
      case reqs of
        (req1 : _) -> length (crMessages req1) `shouldBe` 1
        []         -> expectationFailure "expected at least one request line"
      -- Turn 2: the model sees the full history (prior 2 + new user message).
      -- This is the key assertion — if the indexed transcript format was not feeding
      -- history, this would be 1 instead of 3.
      case drop 1 reqs of
        [req2] -> length (crMessages req2) `shouldBe` 3
        _      -> expectationFailure "expected exactly two request lines"

  -- Verification: the reconstructed Request payloads (from conversation.jsonl
  -- + entries.jsonl) carry ONLY the new messages added at each turn (the
  -- delta), NOT the cumulative conversation history. This is the contract
  -- of the indexed transcript delta format: the on-disk conversation.jsonl already
  -- stores each message exactly once, and re-embedding the full history into
  -- every request entry would be O(N²) in the conversation length. The
  -- separate debug requests.jsonl file (captured via the debug flag) still
  -- records the full CompletionRequest sent to the provider (the complete
  -- history, for provider-replay debugging); the reconstructed transcript
  -- entries are the user-facing view, which shows what was newly sent at
  -- each turn.
  it "reconstructed request payloads match the requests.jsonl debug file" $
    withSystemTempDirectory "seal-loop-recon" $ \dir -> do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      let caps = def
                   { ccSend = \t -> modifyIORef' sent (++ [t]) }
          script1 = [ CompletionResponse [CbText "hi back"] StopEnd (Usage 1 2) ]
          script2 = [ CompletionResponse [CbText "ok"]      StopEnd (Usage 3 4) ]
      ref <- newIORef (script1 ++ script2)
      let reqPath = dir </> "requests.jsonl"
      withIndexedTranscript dir $ \h -> do
        stopFanoutDoneRef <- newIORef False
        let mkEnv' = AgentEnv
                      { aeProvider = SomeProvider (ScriptProvider ref)
                      , aeProviderLabel = "ollama"
                      , aeModel = ModelId "m"
                      , aeSystem = Nothing
                      , aeRegistry = mkRegistry []
                      , aeTranscript = h
                      , aeBackend = localBackend
                      , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                      , aeCaps = caps
                      , aeSession = either (error "sid") id (mkSessionId "s1")
                      , aeMaxTurns = 8
                      , aeChannel = "test"
                      , aeMessageSource = Nothing
                      , aeAutonomy = Full
                      , aeApprovals = approvals
                      , aeDebugRequestsPath = Just reqPath
                  , aeDebugResponsePath = Nothing                      , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                      , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                      , aeOnDemandSchemas = False
                      , aeVccCompaction = Nothing
                      , aeLogPath = Nothing
                      , aeAbortFlag = testAbortFlag
                      , aeRepeatTrack = testRepeatTrack
                      , aeToolTimeout = defaultToolTimeoutConfig
                      , aeOutputLogDir = Nothing
                      , aeOutputTransform = defaultTransform
                      , aeStreamTimeout = defaultStreamTimeoutConfig
                      }
        runTestApp (runTurn mkEnv' "hi")
        runTestApp (runTurn mkEnv' "how are you")
      -- Read back the indexed transcript format + the debug requests file.
      convBs <- BS8.readFile (dir </> "conversation.jsonl")
      entriesBs <- BS8.readFile (dir </> "entries.jsonl")
      reqBs <- BS8.readFile reqPath
      let conv = readConversation convBs
          evs = mapMaybe (A.decode . BL.fromStrict) (BS8.lines entriesBs) :: [EntryRecord]
          reconstructed = reconstruct conv evs
          reqEntries = [te | te <- reconstructed, teDirection te == Request]
          -- Extract the messages array length from each reconstructed Request
          -- payload. The payload is a JSON object with a "messages" key whose
          -- value is an array of Message objects.
          extractMsgCount te =
            case tePayload te of
              A.Object o -> case KeyMap.lookup (Key.fromText "messages") o of
                Just (A.Array arr) -> V.length arr
                _ -> 0
              _ -> 0
          reconMsgCounts = map extractMsgCount reqEntries
          -- Decode the debug requests.jsonl lines and extract message counts.
          -- The debug file captures the FULL CompletionRequest (with the
          -- complete conversation history) — that's what the provider
          -- received on the wire.
          decodeReq bs = case A.eitherDecodeStrict bs :: Either String CompletionRequest of
            Right r  -> r
            Left _   -> error "failed to decode request line"
          debugReqs = map decodeReq (BS8.lines reqBs)
          debugMsgCounts = map (length . crMessages) debugReqs
      -- The number of reconstructed Request entries must match the number of
      -- debug requests (one per provider call).
      length reconMsgCounts `shouldBe` length debugMsgCounts
      -- Each reconstructed request carries ONLY the delta (the new messages
      -- added at that turn), NOT the cumulative history. Turn 1 adds 1
      -- message ("hi"); turn 2 adds 1 message ("how are you"). The debug
      -- file captures the full history (1, then 2) — the reconstructed
      -- entries carry the deltas (1, 1).
      reconMsgCounts `shouldBe` [1, 1]
      -- The debug file captures the FULL CompletionRequest (with the
      -- complete conversation history) — that's what the provider
      -- received on the wire. Turn 1 sends 1 message ("hi"); turn 2
      -- sends 3 messages (user "hi" + assistant "hi back" + user "how
      -- are you").
      debugMsgCounts `shouldBe` [1, 3]

  -- -----------------------------------------------------------------------
  -- Human-confirmation gate (Supervised autonomy)
  -- -----------------------------------------------------------------------

  describe "human-confirmation gate" $ do
    let mkRecordUntrustedIO :: IO (IORef Bool, UntrustedIO)
        mkRecordUntrustedIO = do
          ran <- newIORef False
          let uio = mkRemoteUntrustedIOStub
                { uioShellExec = \_sink _ _ -> do
                    writeIORef ran True
                    pure (Right "executed")
                }
          pure (ran, uio)
        shellScript :: [CompletionResponse]
        shellScript =
          [ CompletionResponse
              [CbToolUse (ToolCallId "t1") (OpName "SHELL_EXEC") (object ["command" .= ("echo hi" :: Text)])]
              StopToolUse
              (Usage 0 0)
          , CompletionResponse [CbText "done"] StopEnd (Usage 0 0)
          ]

    it "Supervised + 'once' reply → the opcode executes, not cached" $ do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      prompts <- newIORef ([] :: [Text])
      (ran, uio) <- mkRecordUntrustedIO
      let caps = def
                   { ccSend = \t -> modifyIORef' sent (++ [t])
                   , ccPrompt = \ap -> modifyIORef' prompts (++ [apQuestion ap]) >> pure "once"
                   , ccPromptSecret = \_ -> pure "" }
          wsRoot = WorkspaceRoot "/ws"
          policy = SecurityPolicy AllowAll Supervised
          reg = mkRegistry [shellExecOp wsRoot policy []]
      ref <- newIORef shellScript
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = reg
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv uio stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Supervised
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = Nothing
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "run echo hi")
      readIORef ran `shouldReturn` True

    it "Supervised + 'rejected' reply → the opcode is denied, not executed" $ do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      prompts <- newIORef ([] :: [Text])
      (ran, uio) <- mkRecordUntrustedIO
      let caps = def
                   { ccSend = \t -> modifyIORef' sent (++ [t])
                   , ccPrompt = \ap -> modifyIORef' prompts (++ [apQuestion ap]) >> pure "rejected"
                   , ccPromptSecret = \_ -> pure "" }
          wsRoot = WorkspaceRoot "/ws"
          policy = SecurityPolicy AllowAll Supervised
          reg = mkRegistry [shellExecOp wsRoot policy []]
      ref <- newIORef shellScript
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = reg
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv uio stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Supervised
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = Nothing
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "run echo hi")
      readIORef ran `shouldReturn` False

    it "Full autonomy → no prompt, the opcode executes" $ do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      prompts <- newIORef ([] :: [Text])
      (ran, uio) <- mkRecordUntrustedIO
      let caps = def
                   { ccSend = \t -> modifyIORef' sent (++ [t])
                   , ccPrompt = \ap -> modifyIORef' prompts (++ [apQuestion ap]) >> pure "irrelevant"
                   , ccPromptSecret = \_ -> pure "" }
          wsRoot = WorkspaceRoot "/ws"
          policy = SecurityPolicy AllowAll Full
          reg = mkRegistry [shellExecOp wsRoot policy []]
      ref <- newIORef shellScript
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = reg
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv uio stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = Nothing
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "run echo hi")
      readIORef ran `shouldReturn` True
      readIORef prompts `shouldReturn` ([] :: [Text])

    it "Supervised + Trusted opcode → no prompt, the opcode executes" $ do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      prompts <- newIORef ([] :: [Text])
      ran <- newIORef (0 :: Int)
      let caps = def
                   { ccSend = \t -> modifyIORef' sent (++ [t])
                   , ccPrompt = \ap -> modifyIORef' prompts (++ [apQuestion ap]) >> pure "rejected"
                   , ccPromptSecret = \_ -> pure "" }
          stubOp = TrustedOpcode (OpName "PING") Trusted "p" (object []) (object [])
                     (const (Right ())) False
                     (\_ _ -> do
                       liftIO (modifyIORef' ran (+ 1))
                       pure (OpResult [TrpText "pong"] False Null))
          script =
            [ CompletionResponse
                [CbToolUse (ToolCallId "t1") (OpName "PING") (object [])]
                StopToolUse
                (Usage 0 0)
            , CompletionResponse [CbText "all done"] StopEnd (Usage 0 0)
            ]
      ref <- newIORef script
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let reg = mkRegistry [stubOp]
          env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = reg
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Supervised
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = Nothing
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "ping")
      readIORef ran `shouldReturn` 1
      readIORef prompts `shouldReturn` ([] :: [Text])

    it "Supervised + 'y' reply (CLI readline) → the opcode executes" $ do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      prompts <- newIORef ([] :: [Text])
      (ran, uio) <- mkRecordUntrustedIO
      let caps = def
                   { ccSend = \t -> modifyIORef' sent (++ [t])
                   , ccPrompt = \ap -> modifyIORef' prompts (++ [apQuestion ap]) >> pure "y"
                   , ccPromptSecret = \_ -> pure "" }
          wsRoot = WorkspaceRoot "/ws"
          policy = SecurityPolicy AllowAll Supervised
          reg = mkRegistry [shellExecOp wsRoot policy []]
      ref <- newIORef shellScript
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = reg
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv uio stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Supervised
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = Nothing
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "run echo hi")
      readIORef ran `shouldReturn` True

    it "Supervised + child no-prompt sentinel → truthful policy deny, one prompt, not executed" $ do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      prompts <- newIORef ([] :: [Text])
      (ran, uio) <- mkRecordUntrustedIO
      let caps = def
                   { ccSend = \t -> modifyIORef' sent (++ [t])
                   , ccPrompt = \ap -> modifyIORef' prompts (++ [apQuestion ap]) >> pure noPromptReply
                   , ccPromptSecret = \_ -> pure "" }
          wsRoot = WorkspaceRoot "/ws"
          policy = SecurityPolicy AllowAll Supervised
          reg = mkRegistry [shellExecOp wsRoot policy []]
      ref <- newIORef shellScript
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = reg
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv uio stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Supervised
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = Nothing
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "run echo hi")
      readIORef ran `shouldReturn` False
      -- The sentinel denies immediately — no re-prompt loop.
      ps <- readIORef prompts
      length ps `shouldBe` 1

    it "Supervised + timed-out sentinel → truthful deny, one prompt, not executed" $ do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      prompts <- newIORef ([] :: [Text])
      (ran, uio) <- mkRecordUntrustedIO
      let caps = def
                   { ccSend = \t -> modifyIORef' sent (++ [t])
                   , ccPrompt = \ap -> modifyIORef' prompts (++ [apQuestion ap]) >> pure sentinelTimedOut
                   , ccPromptSecret = \_ -> pure "" }
          wsRoot = WorkspaceRoot "/ws"
          policy = SecurityPolicy AllowAll Supervised
          reg = mkRegistry [shellExecOp wsRoot policy []]
      ref <- newIORef shellScript
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = reg
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv uio stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Supervised
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = Nothing
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "run echo hi")
      readIORef ran `shouldReturn` False
      ps <- readIORef prompts
      length ps `shouldBe` 1

    it "Supervised + unrecognized replies → truthful no-answer deny after gateRePromptLimit prompts; never recorded or cached as a rejection" $
      withSystemTempDirectory "seal-gate" $ \dir -> do
        approvals <- newApprovalCache
        sent <- newIORef ([] :: [Text])
        prompts <- newIORef ([] :: [Text])
        (ran, uio) <- mkRecordUntrustedIO
        let caps = def
                     { ccSend = \t -> modifyIORef' sent (++ [t])
                     , ccPrompt = \ap -> modifyIORef' prompts (++ [apQuestion ap]) >> pure "go ahead"
                     , ccPromptSecret = \_ -> pure "" }
            wsRoot = WorkspaceRoot "/ws"
            policy = SecurityPolicy AllowAll Supervised
            reg = mkRegistry [shellExecOp wsRoot policy []]
        ref <- newIORef shellScript
        withIndexedTranscript dir $ \h -> do
          stopFanoutDoneRef <- newIORef False
          let env = AgentEnv
                      { aeProvider = SomeProvider (ScriptProvider ref)
                      , aeProviderLabel = "ollama"
                      , aeModel = ModelId "m"
                      , aeSystem = Nothing
                      , aeRegistry = reg
                      , aeTranscript = h
                      , aeBackend = localBackend
                      , aeUIOEnv = mkTestUIOEnv uio stubCloneDeps
                      , aeCaps = caps
                      , aeSession = either (error "sid") id (mkSessionId "s1")
                      , aeMaxTurns = 8
                      , aeChannel = "test"
                      , aeMessageSource = Nothing
                      , aeAutonomy = Supervised
                      , aeApprovals = approvals
                      , aeDebugRequestsPath = Nothing
                      , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                      , aeMaxModelRetries = 3
                      , aeRetryBaseDelayMs = 1000
                      , aeOnUserMessage = Nothing
                        , aeOnStop = Nothing
                        , aeStopFanoutDone = stopFanoutDoneRef
                        , aeOnToolCall = \_ _ -> pure ()
                        , aeOnTextDelta = Nothing
                      , aeOnDemandSchemas = False
                      , aeVccCompaction = Nothing
                      , aeLogPath = Nothing
                      , aeAbortFlag = testAbortFlag
                      , aeRepeatTrack = testRepeatTrack
                      , aeToolTimeout = defaultToolTimeoutConfig
                      , aeOutputLogDir = Nothing
                      , aeOutputTransform = defaultTransform
                      , aeStreamTimeout = defaultStreamTimeoutConfig
                      }
          runTestApp (runTurn env "run echo hi")
          -- Not cached as a rejection: a second turn prompts again (the
          -- denial must not short-circuit like a human rejection).
          writeIORef ref shellScript
          runTestApp (runTurn env "run echo hi again")
        readIORef ran `shouldReturn` False
        ps <- readIORef prompts
        length ps `shouldBe` (2 * gateRePromptLimit)
        -- The recorded evidence is a truthful non-human denial — no
        -- approval scope is written for it.
        entriesBs <- BS8.readFile (dir </> "entries.jsonl")
        let evs = mapMaybe (A.decode . BL.fromStrict) (BS8.lines entriesBs) :: [EntryRecord]
            denialMetas = [ m | e <- evs, let m = erMeta e, Map.member "denial" m ]
        case denialMetas of
          ms | length ms == 2 -> mapM_
               (\m -> do
                  Map.member "approval" m `shouldBe` False
                  case Map.lookup "denial" m of
                    Just (A.Object o) ->
                      case KeyMap.lookup (Key.fromText "reason") o of
                        Just (A.String r) -> r `shouldBe` "no_answer"
                        _ -> expectationFailure "denial.reason missing"
                    _ -> expectationFailure "denial payload is not an object")
               ms
          _ -> expectationFailure
            ("expected two denial-evidence entries (one per turn), got " <> show (length denialMetas))
        -- The model-visible deny text names the opcode truthfully.
        convBs <- BS8.readFile (dir </> "conversation.jsonl")
        let conv = readConversation convBs
            resultTexts = [ t | Message _ blocks <- conv
                         , CbToolResult _ parts _ <- blocks, TrpText t <- parts ]
        case resultTexts of
          (t : _) -> t `shouldSatisfy` ("no answer given" `T.isInfixOf`)
          [] -> expectationFailure "expected a tool result carrying the deny text"

    it "Supervised + explicit rejection → cached: a second turn does not prompt again" $ do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      prompts <- newIORef ([] :: [Text])
      (ran, uio) <- mkRecordUntrustedIO
      let caps = def
                   { ccSend = \t -> modifyIORef' sent (++ [t])
                   , ccPrompt = \ap -> modifyIORef' prompts (++ [apQuestion ap]) >> pure "rejected"
                   , ccPromptSecret = \_ -> pure "" }
          wsRoot = WorkspaceRoot "/ws"
          policy = SecurityPolicy AllowAll Supervised
          reg = mkRegistry [shellExecOp wsRoot policy []]
      ref <- newIORef shellScript
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = reg
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv uio stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Supervised
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = Nothing
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "run echo hi")
      readIORef ran `shouldReturn` False
      ps1 <- readIORef prompts
      length ps1 `shouldBe` 1
      -- Cached as a human rejection: the second turn short-circuits with
      -- NO new prompt (flagged decision 1: sticky reject).
      writeIORef ref shellScript
      runTestApp (runTurn env "run echo hi again")
      readIORef ran `shouldReturn` False
      ps2 <- readIORef prompts
      length ps2 `shouldBe` 1

  -- ── Session log (seal.log) ──────────────────────────────────────────────

  it "logs turn start and end to seal.log when aeLogPath is set" $
    withSystemTempDirectory "seal-log" $ \logDir -> do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      let caps = def
                   { ccSend = \t -> modifyIORef' sent (++ [t]) }
          script = [ CompletionResponse [CbText "hello"] StopEnd (Usage 0 0) ]
      ref <- newIORef script
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let logPath = Just (logDir </> "seal.log")
          env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = mkRegistry []
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = logPath
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "hi")
      doesFileExist (fromJust logPath) `shouldReturn` True
      content <- readFile (fromJust logPath)
      content `shouldContain` "[TURN]"
      content `shouldContain` "start"
      content `shouldContain` "end"

  it "logs provider errors to seal.log" $
    withSystemTempDirectory "seal-log" $ \logDir -> do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      let caps = def
                   { ccSend = \t -> modifyIORef' sent (++ [t]) }
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let logPath = Just (logDir </> "seal.log")
          env = AgentEnv
                  { aeProvider = SomeProvider (FailingProvider "connection refused")
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = mkRegistry []
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = logPath
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "hi") `shouldThrow` providerFailed CauseProviderError
      doesFileExist (fromJust logPath) `shouldReturn` True
      content <- readFile (fromJust logPath)
      content `shouldContain` "[ERROR]"
      content `shouldContain` "provider error"
      content `shouldContain` "connection refused"
      -- The turn start should also be logged (the error happens after start).
      content `shouldContain` "start"

  -- A provider error fails the turn: the loop throws, and the turn engine
  -- records the failure with a fixed sentence. The provider's own text is
  -- never saved as a reply or sent to a channel.
  it "fails the turn on a provider error and saves none of the provider's text" $ do
    approvals <- newApprovalCache
    sent <- newIORef ([] :: [Text])
    let caps = def
                 { ccSend = \t -> modifyIORef' sent (++ [t]) }
    (h, readState) <- fakeIndexedTranscript
    stopFanoutDoneRef <- newIORef False
    let env = AgentEnv
                { aeProvider = SomeProvider (FailingProvider "could not reach Ollama at http://localhost:11434")
                , aeProviderLabel = "ollama"
                , aeModel = ModelId "m"
                , aeSystem = Nothing
                , aeRegistry = mkRegistry []
                , aeTranscript = h
                , aeBackend = localBackend
                , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                , aeCaps = caps
                , aeSession = either (error "sid") id (mkSessionId "s1")
                , aeMaxTurns = 8
                , aeChannel = "test"
                , aeMessageSource = Nothing
                , aeAutonomy = Full
                , aeApprovals = approvals
                , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                , aeOnDemandSchemas = False
                , aeVccCompaction = Nothing
                , aeLogPath = Nothing
                , aeAbortFlag = testAbortFlag
                , aeRepeatTrack = testRepeatTrack
                , aeToolTimeout = defaultToolTimeoutConfig
                , aeOutputLogDir = Nothing
                , aeOutputTransform = defaultTransform
                , aeStreamTimeout = defaultStreamTimeoutConfig
                }
    runTestApp (runTurn env "hi") `shouldThrow` providerFailed CauseProviderUnreachable
    (msgs, entries) <- readState
    -- Only the user's message: no assistant reply carries the error.
    map msgRole msgs `shouldBe` [User]
    map erKind entries `shouldBe` [EKRequest]
    sentMsgs <- readIORef sent
    sentMsgs `shouldSatisfy` not . any ("could not reach Ollama" `T.isInfixOf`)

  -- Retry: a transient provider error (transport failure / rate limit / 5xx)
  -- is retried twice with exponential backoff. A provider that fails twice
  -- then succeeds yields the successful response, not the error.
  it "retries a transient provider error twice then succeeds" $ do
    approvals <- newApprovalCache
    sent <- newIORef ([] :: [Text])
    let caps = def
                 { ccSend = \t -> modifyIORef' sent (++ [t]) }
    (h, _) <- fakeIndexedTranscript
    -- Fail the first 2 calls (transport-style error), then succeed.
    ref <- newIORef (2 :: Int, CompletionResponse [CbText "recovered"] StopEnd (Usage 1 1), "could not reach Ollama at http://localhost:11434")
    stopFanoutDoneRef <- newIORef False
    let env = AgentEnv
                { aeProvider = SomeProvider (FlakyProvider ref)
                , aeProviderLabel = "ollama"
                , aeModel = ModelId "m"
                , aeSystem = Nothing
                , aeRegistry = mkRegistry []
                , aeTranscript = h
                , aeBackend = localBackend
                , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                , aeCaps = caps
                , aeSession = either (error "sid") id (mkSessionId "s1")
                , aeMaxTurns = 8
                , aeChannel = "test"
                , aeMessageSource = Nothing
                , aeAutonomy = Full
                , aeApprovals = approvals
                , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                , aeOnDemandSchemas = False
                , aeVccCompaction = Nothing
                , aeLogPath = Nothing
                , aeAbortFlag = testAbortFlag
                , aeRepeatTrack = testRepeatTrack
                , aeToolTimeout = defaultToolTimeoutConfig
                , aeOutputLogDir = Nothing
                , aeOutputTransform = defaultTransform
                , aeStreamTimeout = defaultStreamTimeoutConfig
                }
    runTestApp (runTurn env "hi")
    -- The turn recovered: the user sees the successful reply, not the error.
    sentMsgs <- readIORef sent
    sentMsgs `shouldSatisfy` any ("recovered" `T.isInfixOf`)
    sentMsgs `shouldNotSatisfy` any ("provider error" `T.isInfixOf`)

  -- The stream watchdog (#369): two windows raced against the provider
  -- stream. The idle window only ever kills a SILENT stream; an active
  -- stream runs to the total cap. Both kill kinds surface as
  -- "provider error: …" with a truthful, evidence-bearing body — unlike
  -- the flat 5-minute timeout this replaces, which killed every response
  -- longer than five minutes and reported it as "no data".
  describe "stream watchdog" $ do
    it "an actively-streaming response outlasting the idle window completes" $ do
      (h, readState) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      env <- watchdogEnv (SomeProvider (TrickleProvider (20_000, 25))) h stopFanoutDoneRef
      let slow = env { aeStreamTimeout =
                        StreamTimeoutConfig { stcIdleSeconds = 0.15, stcTotalSeconds = 30 } }
      runTestApp (runTurn slow "hi")
      (msgs, _) <- readState
      length msgs `shouldBe` 2
      [CbText txt] <- pure (msgContent (msgs !! 1))
      -- All 25 chunks arrived (the full stream) — no watchdog kill at all.
      txt `shouldBe` T.replicate 25 "x"

    it "a stalled stream is killed at the idle window with a truthful message" $ do
      (h, readState) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      env <- watchdogEnv (SomeProvider StallProvider) h stopFanoutDoneRef
      let stalling = env { aeStreamTimeout =
                             StreamTimeoutConfig { stcIdleSeconds = 0.15, stcTotalSeconds = 30 } }
      -- The kill fails the turn as a timeout; the evidence rides on the
      -- failure for the failure listener, not into the transcript.
      ended <- try (runTestApp (runTurn stalling "hi"))
      (msgs, _) <- readState
      map msgRole msgs `shouldBe` [User]
      case ended of
        Left (ProviderFailed cause detail) -> do
          cause `shouldBe` CauseProviderTimeout
          let txt = fromMaybe "" detail
          txt `shouldSatisfy` ("stream stalled: no data from ollama/m for 0.15s" `T.isInfixOf`)
          txt `shouldSatisfy` ("1 chunk" `T.isInfixOf`)
          txt `shouldSatisfy` ("the provider connection is open but silent" `T.isInfixOf`)
        Right () -> expectationFailure "a stalled stream must fail the turn"

    it "a never-finishing stream is killed by the total cap while still receiving" $ do
      (h, readState) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      env <- watchdogEnv (SomeProvider (TrickleProvider (10_000, 1000))) h stopFanoutDoneRef
      let endless = env { aeStreamTimeout =
                           StreamTimeoutConfig { stcIdleSeconds = 100, stcTotalSeconds = 0.3 } }
      ended <- try (runTestApp (runTurn endless "hi"))
      (msgs, _) <- readState
      map msgRole msgs `shouldBe` [User]
      case ended of
        Left (ProviderFailed cause detail) -> do
          cause `shouldBe` CauseProviderTimeout
          let txt = fromMaybe "" detail
          txt `shouldSatisfy`
            ("stream reached the 0.3s total cap while still receiving from ollama/m" `T.isInfixOf`)
          txt `shouldSatisfy` ("raise [stream_timeout] total_seconds" `T.isInfixOf`)
        Right () -> expectationFailure "a never-finishing stream must fail the turn"

  -- Retry: a non-retryable error (auth / bad request) fails immediately
  -- without burning retries. A provider that always returns a 401-style
  -- error yields the error on the first attempt.
  it "does NOT retry a non-retryable (401) provider error" $ do
    approvals <- newApprovalCache
    sent <- newIORef ([] :: [Text])
    callCount <- newIORef (0 :: Int)
    let caps = def
                 { ccSend = \t -> modifyIORef' sent (++ [t]) }
    (h, _) <- fakeIndexedTranscript
    -- A provider that counts calls and always returns a 401 auth error.
    stopFanoutDoneRef <- newIORef False
    let countingAuthFail = SomeProvider (CountingFailProvider (callCount, "Ollama rejected the credential (HTTP 401) — check the key with /provider add ollama"))
        env = AgentEnv
                { aeProvider = countingAuthFail
                , aeProviderLabel = "ollama"
                , aeModel = ModelId "m"
                , aeSystem = Nothing
                , aeRegistry = mkRegistry []
                , aeTranscript = h
                , aeBackend = localBackend
                , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                , aeCaps = caps
                , aeSession = either (error "sid") id (mkSessionId "s1")
                , aeMaxTurns = 8
                , aeChannel = "test"
                , aeMessageSource = Nothing
                , aeAutonomy = Full
                , aeApprovals = approvals
                , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                , aeOnDemandSchemas = False
                , aeVccCompaction = Nothing
                , aeLogPath = Nothing
                , aeAbortFlag = testAbortFlag
                , aeRepeatTrack = testRepeatTrack
                , aeToolTimeout = defaultToolTimeoutConfig
                , aeOutputLogDir = Nothing
                , aeOutputTransform = defaultTransform
                , aeStreamTimeout = defaultStreamTimeoutConfig
                }
    runTestApp (runTurn env "hi") `shouldThrow` providerFailed CauseProviderKeyRejected
    -- The provider was called exactly once (no retries).
    readIORef callCount `shouldReturn` 1

  it "does NOT write seal.log when aeLogPath is Nothing" $
    withSystemTempDirectory "seal-log" $ \logDir -> do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      let caps = def
                   { ccSend = \t -> modifyIORef' sent (++ [t]) }
          script = [ CompletionResponse [CbText "hello"] StopEnd (Usage 0 0) ]
      ref <- newIORef script
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = mkRegistry []
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = Nothing
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "hi")
      doesFileExist (logDir </> "seal.log") `shouldReturn` False


  -- ── New WU-1 logging tests ─────────────────────────────────────────────

  it "logs model response summary to seal.log" $
    withSystemTempDirectory "seal-log" $ \logDir -> do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      let caps = def { ccSend = \t -> modifyIORef' sent (++ [t]) }
          script = [ CompletionResponse [CbText "hello world"] StopEnd (Usage 10 5) ]
      ref <- newIORef script
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let logPath = Just (logDir </> "seal.log")
          env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = mkRegistry []
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                  , aeOnStop = Nothing
                  , aeStopFanoutDone = stopFanoutDoneRef
                  , aeOnToolCall = \_ _ -> pure ()
                  , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = logPath
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "hi")
      content <- readFile (fromJust logPath)
      content `shouldContain` "[DEBUG]"
      content `shouldContain` "model response:"
      content `shouldContain` "stop=StopEnd"
      content `shouldContain` "textLen=11"

  it "logs stream result to seal.log" $
    withSystemTempDirectory "seal-log" $ \logDir -> do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      let caps = def { ccSend = \t -> modifyIORef' sent (++ [t]) }
          script = [ CompletionResponse [CbText "ok"] StopEnd (Usage 0 0) ]
      ref <- newIORef script
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let logPath = Just (logDir </> "seal.log")
          env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = mkRegistry []
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                  , aeOnStop = Nothing
                  , aeStopFanoutDone = stopFanoutDoneRef
                  , aeOnToolCall = \_ _ -> pure ()
                  , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = logPath
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "hi")
      content <- readFile (fromJust logPath)
      content `shouldContain` "stream result: success"

  it "logs degenerate response warning to seal.log" $
    withSystemTempDirectory "seal-log" $ \logDir -> do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      let caps = def { ccSend = \t -> modifyIORef' sent (++ [t]) }
          script = [ CompletionResponse [] StopEnd (Usage 0 0) ]
      ref <- newIORef script
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let logPath = Just (logDir </> "seal.log")
          env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = mkRegistry []
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 0
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                  , aeOnStop = Nothing
                  , aeStopFanoutDone = stopFanoutDoneRef
                  , aeOnToolCall = \_ _ -> pure ()
                  , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = logPath
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "hi") `shouldThrow` providerFailed CauseUnusableResponse
      content <- readFile (fromJust logPath)
      content `shouldContain` "[WARN]"
      content `shouldContain` "degenerate response"


  it "logs tool dispatch to seal.log when a tool call is executed" $
    withSystemTempDirectory "seal-log" $ \logDir -> do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      let caps = def { ccSend = \t -> modifyIORef' sent (++ [t]) }
          stubOp = TrustedOpcode (OpName "PING") Trusted "p" (object []) (object [])
                     (const (Right ())) False
                     (\_ _ -> pure (OpResult [TrpText "pong"] False Null))
          script = [ CompletionResponse
                       [CbToolUse (ToolCallId "t1") (OpName "PING") (object [])]
                       StopToolUse (Usage 0 0)
                   , CompletionResponse [CbText "done"] StopEnd (Usage 0 0)
                   ]
      ref <- newIORef script
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let logPath = Just (logDir </> "seal.log")
          env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = mkRegistry [stubOp]
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                  , aeOnStop = Nothing
                  , aeStopFanoutDone = stopFanoutDoneRef
                  , aeOnToolCall = \_ _ -> pure ()
                  , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = logPath
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "hi")
      content <- readFile (fromJust logPath)
      content `shouldContain` "tool dispatch:"
      content `shouldContain` "PING"
      content `shouldContain` "result=ok"


  -- ── New WU-1 logging tests ─────────────────────────────────────────────

  it "logs model response summary to seal.log" $
    withSystemTempDirectory "seal-log" $ \logDir -> do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      let caps = def { ccSend = \t -> modifyIORef' sent (++ [t]) }
          script = [ CompletionResponse [CbText "hello world"] StopEnd (Usage 10 5) ]
      ref <- newIORef script
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let logPath = Just (logDir </> "seal.log")
          env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = mkRegistry []
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                  , aeOnStop = Nothing
                  , aeStopFanoutDone = stopFanoutDoneRef
                  , aeOnToolCall = \_ _ -> pure ()
                  , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = logPath
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "hi")
      content <- readFile (fromJust logPath)
      content `shouldContain` "[DEBUG]"
      content `shouldContain` "model response:"
      content `shouldContain` "stop=StopEnd"
      content `shouldContain` "textLen=11"

  it "logs stream result to seal.log" $
    withSystemTempDirectory "seal-log" $ \logDir -> do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      let caps = def { ccSend = \t -> modifyIORef' sent (++ [t]) }
          script = [ CompletionResponse [CbText "ok"] StopEnd (Usage 0 0) ]
      ref <- newIORef script
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let logPath = Just (logDir </> "seal.log")
          env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = mkRegistry []
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                  , aeOnStop = Nothing
                  , aeStopFanoutDone = stopFanoutDoneRef
                  , aeOnToolCall = \_ _ -> pure ()
                  , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = logPath
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "hi")
      content <- readFile (fromJust logPath)
      content `shouldContain` "stream result: success"

  it "logs degenerate response warning to seal.log" $
    withSystemTempDirectory "seal-log" $ \logDir -> do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      let caps = def { ccSend = \t -> modifyIORef' sent (++ [t]) }
          script = [ CompletionResponse [] StopEnd (Usage 0 0) ]
      ref <- newIORef script
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let logPath = Just (logDir </> "seal.log")
          env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = mkRegistry []
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                  , aeOnStop = Nothing
                  , aeStopFanoutDone = stopFanoutDoneRef
                  , aeOnToolCall = \_ _ -> pure ()
                  , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = logPath
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "hi")
      content <- readFile (fromJust logPath)
      content `shouldContain` "[WARN]"
      content `shouldContain` "degenerate response"


  it "logs tool dispatch to seal.log when a tool call is executed" $
    withSystemTempDirectory "seal-log" $ \logDir -> do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      let caps = def { ccSend = \t -> modifyIORef' sent (++ [t]) }
          stubOp = TrustedOpcode (OpName "PING") Trusted "p" (object []) (object [])
                     (const (Right ())) False
                     (\_ _ -> pure (OpResult [TrpText "pong"] False Null))
          script = [ CompletionResponse
                       [CbToolUse (ToolCallId "t1") (OpName "PING") (object [])]
                       StopToolUse (Usage 0 0)
                   , CompletionResponse [CbText "done"] StopEnd (Usage 0 0)
                   ]
      ref <- newIORef script
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let logPath = Just (logDir </> "seal.log")
          env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = mkRegistry [stubOp]
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                  , aeOnStop = Nothing
                  , aeStopFanoutDone = stopFanoutDoneRef
                  , aeOnToolCall = \_ _ -> pure ()
                  , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = logPath
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "hi")
      content <- readFile (fromJust logPath)
      content `shouldContain` "tool dispatch:"
      content `shouldContain` "PING"
      content `shouldContain` "result=ok"


  -- ── WU-2: debug response logging tests ─────────────────────────────────

  it "writes responses.jsonl when aeDebugResponsePath is set" $
    withSystemTempDirectory "seal-debug-resp" $ \dir -> do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      let caps = def { ccSend = \t -> modifyIORef' sent (++ [t]) }
          script = [ CompletionResponse [CbText "hello"] StopEnd (Usage 5 3) ]
      ref <- newIORef script
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let respPath = Just (dir </> "responses.jsonl")
          env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = mkRegistry []
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = respPath
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnEntry = pure ()
                  , aeOnUserMessage = Nothing
                  , aeOnStop = Nothing
                  , aeStopFanoutDone = stopFanoutDoneRef
                  , aeOnToolCall = \_ _ -> pure ()
                  , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = Nothing
                  }
      runTestApp (runTurn env "hi")
      doesFileExist (fromJust respPath) `shouldReturn` True
      content <- readFile (fromJust respPath)
      content `shouldContain` "streamEvents"
      content `shouldContain` "aggregated"
      content `shouldContain` "StopEnd"

  it "does NOT write responses.jsonl when aeDebugResponsePath is Nothing" $
    withSystemTempDirectory "seal-debug-resp" $ \dir -> do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      let caps = def { ccSend = \t -> modifyIORef' sent (++ [t]) }
          script = [ CompletionResponse [CbText "hello"] StopEnd (Usage 0 0) ]
      ref <- newIORef script
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = mkRegistry []
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnEntry = pure ()
                  , aeOnUserMessage = Nothing
                  , aeOnStop = Nothing
                  , aeStopFanoutDone = stopFanoutDoneRef
                  , aeOnToolCall = \_ _ -> pure ()
                  , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = Nothing
                  }
      runTestApp (runTurn env "hi")
      doesFileExist (dir </> "responses.jsonl") `shouldReturn` False


  -- ── WU-3: retry logic tests ─────────────────────────────────────────────

  it "retries degenerate response and succeeds on second attempt" $
    withSystemTempDirectory "seal-retry" $ \dir -> do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      let caps = def { ccSend = \t -> modifyIORef' sent (++ [t]) }
          -- First response is degenerate, second is normal
          script = [ CompletionResponse [] StopEnd (Usage 0 0)
                   , CompletionResponse [CbText "recovered"] StopEnd (Usage 1 1)
                   ]
      ref <- newIORef script
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let logPath = Just (dir </> "seal.log")
          env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = mkRegistry []
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing
                  , aeOnEntry = pure ()
                  , aeOnUserMessage = Nothing
                  , aeOnStop = Nothing
                  , aeStopFanoutDone = stopFanoutDoneRef
                  , aeOnToolCall = \_ _ -> pure ()
                  , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = logPath
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1
                  }
      runTestApp (runTurn env "hi")
      sentMsgs <- readIORef sent
      sentMsgs `shouldSatisfy` any ("recovered" `T.isInfixOf`)
      content <- readFile (fromJust logPath)
      content `shouldContain` "retry attempt 1/3"
      content `shouldContain` "degenerate response"

  it "fails the turn after retry exhaustion" $
    withSystemTempDirectory "seal-retry" $ \dir -> do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      let caps = def { ccSend = \t -> modifyIORef' sent (++ [t]) }
          -- All responses are degenerate
          script = replicate 5 (CompletionResponse [] StopEnd (Usage 0 0))
      ref <- newIORef script
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let logPath = Just (dir </> "seal.log")
          env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = mkRegistry []
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing
                  , aeOnEntry = pure ()
                  , aeOnUserMessage = Nothing
                  , aeOnStop = Nothing
                  , aeStopFanoutDone = stopFanoutDoneRef
                  , aeOnToolCall = \_ _ -> pure ()
                  , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = logPath
                  , aeMaxModelRetries = 2
                  , aeRetryBaseDelayMs = 1
                  }
      runTestApp (runTurn env "hi") `shouldThrow` providerFailed CauseUnusableResponse
      content <- readFile (fromJust logPath)
      content `shouldContain` "retry exhausted"
      content `shouldContain` "retry attempt 1/2"
      content `shouldContain` "retry attempt 2/2"

  it "logs the max-turns stop to seal.log" $
    withSystemTempDirectory "seal-log" $ \logDir -> do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      let caps = def
                   { ccSend = \t -> modifyIORef' sent (++ [t]) }
          -- A tool-use loop that never terminates: each response calls PING,
          -- so the loop runs until aeMaxTurns is hit.
          stubOp = TrustedOpcode (OpName "PING") Trusted "p" (object []) (object [])
                     (const (Right ())) False
                     (\_ _ -> pure (OpResult [TrpText "pong"] False Null))
          script = replicate 20 (CompletionResponse
                                   [CbToolUse (ToolCallId "t1") (OpName "PING") (object [])]
                                   StopToolUse (Usage 0 0))
      ref <- newIORef script
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let logPath = Just (logDir </> "seal.log")
          env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = mkRegistry [stubOp]
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 2
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = logPath
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "loop")
      content <- readFile (fromJust logPath)
      content `shouldContain` "[WARN]"
      content `shouldContain` "too many tool turns"
      -- The user-visible message (via ccSend) includes the limit + guidance.
      sentMsgs <- readIORef sent
      sentMsgs `shouldSatisfy` any ("2-turn limit" `T.isInfixOf`)
      sentMsgs `shouldSatisfy` any ("max_turns" `T.isInfixOf`)

  -- ── StopMaxTokens handling ──────────────────────────────────────────────

  -- ── Blocking opcode (ASK_HUMAN) turn-counter reset ──────────────────────

  -- When a blocking opcode (ASK_HUMAN) is dispatched, the human's reply is
  -- new information — equivalent to a new user message. The turn counter
  -- must reset to aeMaxTurns after the blocking opcode completes, so the
  -- turns spent building up to the question don't count against the
  -- post-answer budget. Without the reset, a session that used 85 of 90
  -- turns before asking the human would have only 5 turns left to act on
  -- the answer.
  it "resets the turn counter after a blocking opcode (ASK_HUMAN) completes" $ do
    approvals <- newApprovalCache
    sent <- newIORef ([] :: [Text])
    let caps = def
                 { ccSend = \t -> modifyIORef' sent (++ [t]) }
        -- A blocking opcode that simulates ASK_HUMAN: returns immediately
        -- with a fixed reply. The toBlocking flag is True so the dispatcher
        -- treats it as a blocking opcode.
        askOp = TrustedOpcode (OpName "ASK_HUMAN") Trusted "ask"
                  (object ["question" .= ("continue?" :: Text)])
                  (object [])
                  (const (Right ()))
                  True  -- blocking
                  (\_ _ -> pure (OpResult [TrpText "yes proceed"] False Null))
        -- Script: 8 tool calls (to burn through turns), then ASK_HUMAN,
        -- then 2 more tool calls, then a final text response.
        -- With maxTurns=10 and NO reset: 8 pre-ask + 1 ask + 1 post-ask
        -- = 10 → hits the limit before the final text.
        -- With reset: the counter restarts at 10 after ASK_HUMAN, so the
        -- 2 post-ask tool calls + final text complete within budget.
        stubOp = TrustedOpcode (OpName "PING") Trusted "p" (object []) (object [])
                   (const (Right ())) False
                   (\_ _ -> pure (OpResult [TrpText "pong"] False Null))
        script =
          -- 8 PING calls
          [ CompletionResponse
              [CbToolUse (ToolCallId (T.pack ("t" <> show n))) (OpName "PING") (object [])]
              StopToolUse (Usage 0 0)
          | n <- [(1 :: Int)..8]
          ] <>
          -- ASK_HUMAN
          [ CompletionResponse
              [CbToolUse (ToolCallId "ask") (OpName "ASK_HUMAN")
                  (object ["question" .= ("continue?" :: Text)])]
              StopToolUse (Usage 0 0)
          ] <>
          -- 2 more PING calls
          [ CompletionResponse
              [CbToolUse (ToolCallId (T.pack ("t" <> show n))) (OpName "PING") (object [])]
              StopToolUse (Usage 0 0)
          | n <- [(9 :: Int)..10]
          ] <>
          -- Final text
          [ CompletionResponse [CbText "finished after human input"] StopEnd (Usage 0 0)
          ]
    ref <- newIORef script
    (h, _) <- fakeIndexedTranscript
    stopFanoutDoneRef <- newIORef False
    let env = AgentEnv
                { aeProvider = SomeProvider (ScriptProvider ref)
                , aeProviderLabel = "ollama"
                , aeModel = ModelId "m"
                , aeSystem = Nothing
                , aeRegistry = mkRegistry [stubOp, askOp]
                , aeTranscript = h
                , aeBackend = localBackend
                , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                , aeCaps = caps
                , aeSession = either (error "sid") id (mkSessionId "s1")
                , aeMaxTurns = 10
                , aeChannel = "test"
                , aeMessageSource = Nothing
                , aeAutonomy = Full
                , aeApprovals = approvals
                , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                , aeOnUserMessage = Nothing
                , aeOnStop = Nothing
                , aeStopFanoutDone = stopFanoutDoneRef
                , aeOnToolCall = \_ _ -> pure ()
                , aeOnTextDelta = Nothing
                , aeOnDemandSchemas = False
                , aeVccCompaction = Nothing
                , aeLogPath = Nothing
                , aeAbortFlag = testAbortFlag
                , aeRepeatTrack = testRepeatTrack
                , aeToolTimeout = defaultToolTimeoutConfig
                , aeOutputLogDir = Nothing
                , aeOutputTransform = defaultTransform
                , aeStreamTimeout = defaultStreamTimeoutConfig
                }
    runTestApp (runTurn env "start")
    sentMsgs <- readIORef sent
    -- The final text should be delivered — if the counter didn't reset,
    -- the loop would hit the 10-turn limit after the 2 post-ask PINGs
    -- (8 pre + 1 ask + 2 post = 11 > 10) and never reach the final text.
    sentMsgs `shouldSatisfy` any ("finished after human input" `T.isInfixOf`)

  -- A turn that ends while its question is open (the gateway restarted, or
  -- the dispatch threw) leaves the tool use without a result on disk.
  -- Providers refuse such a request, so the next turn closes it in what it
  -- sends — and only there: the transcript keeps what happened.
  it "a later turn sends an error result for a question left open, and the transcript keeps no result" $
    withSystemTempDirectory "seal-loop-open-ask" $ \dir -> do
      approvals <- newApprovalCache
      reqRef <- newIORef ([] :: [CompletionRequest])
      scriptRef <- newIORef
        [ CompletionResponse
            [CbToolUse (ToolCallId "ask1") (OpName "ASK_HUMAN")
                (object ["question" .= ("Proceed?" :: Text)])]
            StopToolUse (Usage 0 0)
        , CompletionResponse [CbText "hello again"] StopEnd (Usage 0 0)
        ]
      stopFanoutDoneRef <- newIORef False
      let askOp = TrustedOpcode (OpName "ASK_HUMAN") Trusted "ask"
                    (object []) (object []) (const (Right ())) True
                    (\_ _ -> liftIO (ioError (userError "the gateway went away")))
      withIndexedTranscript dir $ \h -> do
        let env = AgentEnv
              { aeProvider = SomeProvider (CapturingProvider (reqRef, scriptRef))
              , aeProviderLabel = "ollama"
              , aeStreamTimeout = defaultStreamTimeoutConfig
              , aeModel = ModelId "m"
              , aeSystem = Nothing
              , aeRegistry = mkRegistry [askOp]
              , aeTranscript = h
              , aeBackend = localBackend
              , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
              , aeCaps = def
              , aeSession = either (error "sid") id (mkSessionId "s1")
              , aeMaxTurns = 8
              , aeChannel = "test"
              , aeMessageSource = Nothing
              , aeAutonomy = Full
              , aeApprovals = approvals
              , aeDebugRequestsPath = Nothing
              , aeDebugResponsePath = Nothing
              , aeOnEntry = pure ()
              , aeMaxModelRetries = 3
              , aeRetryBaseDelayMs = 1000
              , aeOnUserMessage = Nothing
              , aeOnStop = Nothing
              , aeStopFanoutDone = stopFanoutDoneRef
              , aeOnToolCall = \_ _ -> pure ()
              , aeOnTextDelta = Nothing
              , aeOnDemandSchemas = False
              , aeVccCompaction = Nothing
              , aeLogPath = Nothing
              , aeAbortFlag = testAbortFlag
              , aeRepeatTrack = testRepeatTrack
              , aeToolTimeout = defaultToolTimeoutConfig
              , aeOutputLogDir = Nothing
              , aeOutputTransform = defaultTransform
              }
        first <- try (runTestApp (runTurn env "start")) :: IO (Either IOError ())
        first `shouldSatisfy` either (const True) (const False)
        runTestApp (runTurn env "hello")
      reqs <- readIORef reqRef
      case reqs of
        [_, second] ->
          [ (i, ps, e) | m <- crMessages second, CbToolResult (ToolCallId i) ps e <- msgContent m ]
            `shouldBe` [("ask1", [TrpText "The turn ended before this tool finished."], True)]
        other -> expectationFailure ("expected two requests, got " <> show (length other))
      conv <- readConversation <$> BS8.readFile (dir </> "conversation.jsonl")
      [ () | m <- conv, CbToolResult{} <- msgContent m ] `shouldBe` []

  -- ── StopMaxTokens handling (continued) ──────────────────────────────────

  -- A truncated text response (StopMaxTokens, no tool calls) must trigger an
  -- auto-continuation: the loop appends the partial text + a synthetic
  -- continuation prompt and re-requests. The model "resumes" and emits the
  -- final text, which the user sees as the reply.
  it "auto-continues when a text response is truncated (StopMaxTokens)" $ do
    approvals <- newApprovalCache
    sent <- newIORef ([] :: [Text])
    let caps = def
                 { ccSend = \t -> modifyIORef' sent (++ [t]) }
        script =
          [ CompletionResponse [CbText "partial"] StopMaxTokens (Usage 1 100)
          , CompletionResponse [CbText " done"] StopEnd (Usage 1 50)
          ]
    ref <- newIORef script
    (h, _) <- fakeIndexedTranscript
    stopFanoutDoneRef <- newIORef False
    let env = AgentEnv
                { aeProvider = SomeProvider (ScriptProvider ref)
                , aeProviderLabel = "ollama"
                , aeModel = ModelId "m"
                , aeSystem = Nothing
                , aeRegistry = mkRegistry []
                , aeTranscript = h
                , aeBackend = localBackend
                , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                , aeCaps = caps
                , aeSession = either (error "sid") id (mkSessionId "s1")
                , aeMaxTurns = 8
                , aeChannel = "test"
                , aeMessageSource = Nothing
                , aeAutonomy = Full
                , aeApprovals = approvals
                , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                , aeOnDemandSchemas = False
                , aeVccCompaction = Nothing
                , aeLogPath = Nothing
                , aeAbortFlag = testAbortFlag
                , aeRepeatTrack = testRepeatTrack
                , aeToolTimeout = defaultToolTimeoutConfig
                , aeOutputLogDir = Nothing
                , aeOutputTransform = defaultTransform
                , aeStreamTimeout = defaultStreamTimeoutConfig
                }
    runTestApp (runTurn env "hi")
    -- The user sees the resumed final text ("done"), not just "partial".
    sentMsgs <- readIORef sent
    sentMsgs `shouldSatisfy` any ("done" `T.isInfixOf`)

  -- A truncated EMPTY response (StopMaxTokens, content=[] — the model spent
  -- all tokens on an incomplete tool-call block that produced zero complete
  -- blocks). This is exactly session 3's symptom. Auto-continue must still
  -- fire and give the model another chance, rather than silently halting
  -- with an empty reply.
  it "auto-continues when a truncated response yields no content blocks" $ do
    approvals <- newApprovalCache
    sent <- newIORef ([] :: [Text])
    let caps = def
                 { ccSend = \t -> modifyIORef' sent (++ [t]) }
        script =
          [ CompletionResponse [] StopMaxTokens (Usage 1 4096)
          , CompletionResponse [CbText "recovered"] StopEnd (Usage 1 50)
          ]
    ref <- newIORef script
    (h, _) <- fakeIndexedTranscript
    stopFanoutDoneRef <- newIORef False
    let env = AgentEnv
                { aeProvider = SomeProvider (ScriptProvider ref)
                , aeProviderLabel = "ollama"
                , aeModel = ModelId "m"
                , aeSystem = Nothing
                , aeRegistry = mkRegistry []
                , aeTranscript = h
                , aeBackend = localBackend
                , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                , aeCaps = caps
                , aeSession = either (error "sid") id (mkSessionId "s1")
                , aeMaxTurns = 8
                , aeChannel = "test"
                , aeMessageSource = Nothing
                , aeAutonomy = Full
                , aeApprovals = approvals
                , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                , aeOnDemandSchemas = False
                , aeVccCompaction = Nothing
                , aeLogPath = Nothing
                , aeAbortFlag = testAbortFlag
                , aeRepeatTrack = testRepeatTrack
                , aeToolTimeout = defaultToolTimeoutConfig
                , aeOutputLogDir = Nothing
                , aeOutputTransform = defaultTransform
                , aeStreamTimeout = defaultStreamTimeoutConfig
                }
    runTestApp (runTurn env "hi")
    sentMsgs <- readIORef sent
    sentMsgs `shouldSatisfy` any ("recovered" `T.isInfixOf`)

  -- After 3 continuation retries the loop gives up and surfaces a truncation
  -- notice to the user (instead of silently shipping an empty/partial reply).
  -- The notice must mention "truncated" so the user knows the turn failed.
  it "surfaces a truncation notice after 3 failed continuation attempts" $ do
    approvals <- newApprovalCache
    sent <- newIORef ([] :: [Text])
    let caps = def
                 { ccSend = \t -> modifyIORef' sent (++ [t]) }
        -- Every response is truncated — the loop retries 3 times then gives
        -- up. 1 initial + 3 continuations = 4 scripted responses consumed.
        script = replicate 4 (CompletionResponse [CbText "partial"] StopMaxTokens (Usage 1 100))
    ref <- newIORef script
    (h, _) <- fakeIndexedTranscript
    stopFanoutDoneRef <- newIORef False
    let env = AgentEnv
                { aeProvider = SomeProvider (ScriptProvider ref)
                , aeProviderLabel = "ollama"
                , aeModel = ModelId "m"
                , aeSystem = Nothing
                , aeRegistry = mkRegistry []
                , aeTranscript = h
                , aeBackend = localBackend
                , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                , aeCaps = caps
                , aeSession = either (error "sid") id (mkSessionId "s1")
                , aeMaxTurns = 8
                , aeChannel = "test"
                , aeMessageSource = Nothing
                , aeAutonomy = Full
                , aeApprovals = approvals
                , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                , aeOnDemandSchemas = False
                , aeVccCompaction = Nothing
                , aeLogPath = Nothing
                , aeAbortFlag = testAbortFlag
                , aeRepeatTrack = testRepeatTrack
                , aeToolTimeout = defaultToolTimeoutConfig
                , aeOutputLogDir = Nothing
                , aeOutputTransform = defaultTransform
                , aeStreamTimeout = defaultStreamTimeoutConfig
                }
    runTestApp (runTurn env "hi")
    sentMsgs <- readIORef sent
    sentMsgs `shouldSatisfy` any ("truncated" `T.isInfixOf`)
    sentMsgs `shouldSatisfy` any ("continuation attempts" `T.isInfixOf`)

  -- The continuation retries must be bounded — verify the loop does NOT
  -- loop forever on persistent truncation. With 4 scripted truncated
  -- responses (1 initial + 3 retries) and maxTurns=8, the loop must stop
  -- after consuming exactly 4 provider calls (not 8).
  it "stops after exactly 3 continuation retries on persistent truncation" $ do
    approvals <- newApprovalCache
    sent <- newIORef ([] :: [Text])
    calls <- newIORef (0 :: Int)
    let caps = def
                 { ccSend = \t -> modifyIORef' sent (++ [t]) }
        -- A provider that always truncates and counts calls.
        countingTrunc = SomeProvider (CountingTruncProvider calls)
    (h, _) <- fakeIndexedTranscript
    stopFanoutDoneRef <- newIORef False
    let env = AgentEnv
                { aeProvider = countingTrunc
                , aeProviderLabel = "ollama"
                , aeModel = ModelId "m"
                , aeSystem = Nothing
                , aeRegistry = mkRegistry []
                , aeTranscript = h
                , aeBackend = localBackend
                , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                , aeCaps = caps
                , aeSession = either (error "sid") id (mkSessionId "s1")
                , aeMaxTurns = 8
                , aeChannel = "test"
                , aeMessageSource = Nothing
                , aeAutonomy = Full
                , aeApprovals = approvals
                , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                , aeOnDemandSchemas = False
                , aeVccCompaction = Nothing
                , aeLogPath = Nothing
                , aeAbortFlag = testAbortFlag
                , aeRepeatTrack = testRepeatTrack
                , aeToolTimeout = defaultToolTimeoutConfig
                , aeOutputLogDir = Nothing
                , aeOutputTransform = defaultTransform
                , aeStreamTimeout = defaultStreamTimeoutConfig
                }
    runTestApp (runTurn env "hi")
    -- 1 initial + 3 continuations = 4 calls total, then the loop gives up.
    readIORef calls `shouldReturn` 4

  -- A truncated response followed by a tool call: after auto-continue, the
  -- model emits a tool call (not final text). The loop must dispatch the
  -- tool and continue, proving the continuation counter doesn't break the
  -- tool-call path.
  it "auto-continue then tool call: continuation feeds into the tool loop" $ do
    approvals <- newApprovalCache
    sent <- newIORef ([] :: [Text])
    ran <- newIORef (0 :: Int)
    let caps = def
                 { ccSend = \t -> modifyIORef' sent (++ [t]) }
        stubOp = TrustedOpcode (OpName "PING") Trusted "p" (object []) (object [])
                    (const (Right ())) False
                    (\_ _ -> do
                      liftIO (modifyIORef' ran (+ 1))
                      pure (OpResult [TrpText "pong"] False Null))
        script =
          [ CompletionResponse [CbText "let me check"] StopMaxTokens (Usage 1 100)
          , CompletionResponse
              [CbToolUse (ToolCallId "t1") (OpName "PING") (object [])]
              StopToolUse (Usage 1 50)
          , CompletionResponse [CbText "all done"] StopEnd (Usage 1 50)
          ]
    ref <- newIORef script
    (h, _) <- fakeIndexedTranscript
    stopFanoutDoneRef <- newIORef False
    let env = AgentEnv
                { aeProvider = SomeProvider (ScriptProvider ref)
                , aeProviderLabel = "ollama"
                , aeModel = ModelId "m"
                , aeSystem = Nothing
                , aeRegistry = mkRegistry [stubOp]
                , aeTranscript = h
                , aeBackend = localBackend
                , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                , aeCaps = caps
                , aeSession = either (error "sid") id (mkSessionId "s1")
                , aeMaxTurns = 8
                , aeChannel = "test"
                , aeMessageSource = Nothing
                , aeAutonomy = Full
                , aeApprovals = approvals
                , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                , aeOnDemandSchemas = False
                , aeVccCompaction = Nothing
                , aeLogPath = Nothing
                , aeAbortFlag = testAbortFlag
                , aeRepeatTrack = testRepeatTrack
                , aeToolTimeout = defaultToolTimeoutConfig
                , aeOutputLogDir = Nothing
                , aeOutputTransform = defaultTransform
                , aeStreamTimeout = defaultStreamTimeoutConfig
                }
    runTestApp (runTurn env "ping")
    readIORef ran `shouldReturn` 1
    sentMsgs <- readIORef sent
    sentMsgs `shouldSatisfy` any ("all done" `T.isInfixOf`)

  -- ── Streamed text sanitization (leaked tool-call XML) ───────────────────
  --
  -- Regression for sessions 20260831-162314-870 / 20260831-162806-923: some
  -- provider stacks occasionally emit a tool call as XML in the TEXT stream
  -- (e.g. <invoke "FILE_READ">...</invoke>) alongside the structured
  -- tool_calls chunk. When that text is recorded verbatim as a CbText block,
  -- the transcript and the frontend display half-parsed tool syntax and
  -- subsequent turns feed the leaked markup back to the model.

  it "aggregateStreamEvents strips a complete leaked invoke block" $ do
    let xml = "<invoke \"FILE_READ\"><arg_key>path</arg_key><arg_value>a.hs</arg_value></invoke>"
        evs = [StreamTextChunk xml, StreamDone StopEnd (Usage 1 2)]
        resp = aggregateStreamEvents evs (StreamOutcome StopEnd (Usage 1 2))
    resp `shouldBe` CompletionResponse [CbText ""] StopEnd (Usage 1 2)

  it "aggregateStreamEvents strips orphan tool-call tags but keeps prose" $ do
    let evs = [ StreamTextChunk "I'll check the file now. "
              , StreamTextChunk "</invoke>"
              , StreamDone StopEnd (Usage 1 2)
              ]
        resp = aggregateStreamEvents evs (StreamOutcome StopEnd (Usage 1 2))
    resp `shouldBe` CompletionResponse [CbText "I'll check the file now. "] StopEnd (Usage 1 2)

  it "aggregateStreamEvents drops a trailing partial tag (truncation tail)" $ do
    let evs = [ StreamTextChunk "Reading the config now. <invoke \"FILE_RE"
              , StreamDone StopMaxTokens (Usage 1 99)
              ]
        resp = aggregateStreamEvents evs (StreamOutcome StopMaxTokens (Usage 1 99))
    resp `shouldBe` CompletionResponse [CbText "Reading the config now. "] StopMaxTokens (Usage 1 99)

  it "aggregateStreamEvents leaves ordinary prose with '<' untouched" $ do
    let evs = [ StreamTextChunk "5 < 6 and x <invoke-ish nonsense stays"
              , StreamDone StopEnd (Usage 1 2)
              ]
        resp = aggregateStreamEvents evs (StreamOutcome StopEnd (Usage 1 2))
    resp `shouldBe` CompletionResponse [CbText "5 < 6 and x <invoke-ish nonsense stays"] StopEnd (Usage 1 2)

  it "aggregateStreamEvents strips <tool_call> blocks in text" $ do
    let xml = "<tool_call>{\"name\": \"FILE_READ\"}</tool_call>"
        evs = [StreamTextChunk ("pre " <> xml <> " post"), StreamDone StopEnd (Usage 1 2)]
        resp = aggregateStreamEvents evs (StreamOutcome StopEnd (Usage 1 2))
    resp `shouldBe` CompletionResponse [CbText "pre  post"] StopEnd (Usage 1 2)

  -- After a StopMaxTokens auto-continuation, the prior partial text must be
  -- present in the on-disk conversation (the model resumes from it), and
  -- the resumed text must also be recorded.
  it "turn after StopMaxTokens keeps the prior partial text in conversation" $ do
    approvals <- newApprovalCache
    sent <- newIORef ([] :: [Text])
    let caps = def
                 { ccSend = \t -> modifyIORef' sent (++ [t]) }
        script =
          [ CompletionResponse [CbText "partial"] StopMaxTokens (Usage 1 100)
          , CompletionResponse [CbText " done"] StopEnd (Usage 1 50)
          ]
    ref <- newIORef script
    (h, readBack) <- fakeIndexedTranscript
    stopFanoutDoneRef <- newIORef False
    let env = AgentEnv
                { aeProvider = SomeProvider (ScriptProvider ref)
                , aeProviderLabel = "ollama"
                , aeModel = ModelId "m"
                , aeSystem = Nothing
                , aeRegistry = mkRegistry []
                , aeTranscript = h
                , aeBackend = localBackend
                , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                , aeCaps = caps
                , aeSession = either (error "sid") id (mkSessionId "s1")
                , aeMaxTurns = 8
                , aeChannel = "test"
                , aeMessageSource = Nothing
                , aeAutonomy = Full
                , aeApprovals = approvals
                , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                , aeOnUserMessage = Nothing
                , aeOnStop = Nothing
                , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                , aeOnDemandSchemas = False
                , aeVccCompaction = Nothing
                , aeLogPath = Nothing
                , aeAbortFlag = testAbortFlag
                , aeRepeatTrack = testRepeatTrack
                , aeToolTimeout = defaultToolTimeoutConfig
                , aeOutputLogDir = Nothing
                , aeOutputTransform = defaultTransform
                , aeStreamTimeout = defaultStreamTimeoutConfig
                }
    runTestApp (runTurn env "hi")
    (conv, _) <- readBack
    let assistantTexts = [ t | Message Assistant blocks <- conv, CbText t <- blocks ]
    assistantTexts `shouldSatisfy` any ("partial" `T.isInfixOf`)
    assistantTexts `shouldSatisfy` any ("done" `T.isInfixOf`)

  -- The synthetic continuation prompt entry (EKRequest) must be marked
  -- internal via erMeta so the frontend hides it from the chat view.
  it "marks the StopMaxTokens continuation entry as internal" $ do
    approvals <- newApprovalCache
    sent <- newIORef ([] :: [Text])
    let caps = def
                 { ccSend = \t -> modifyIORef' sent (++ [t]) }
        script =
          [ CompletionResponse [CbText "partial"] StopMaxTokens (Usage 1 100)
          , CompletionResponse [CbText " done"] StopEnd (Usage 1 50)
          ]
    ref <- newIORef script
    (h, readBack) <- fakeIndexedTranscript
    stopFanoutDoneRef <- newIORef False
    let env = AgentEnv
                { aeProvider = SomeProvider (ScriptProvider ref)
                , aeProviderLabel = "ollama"
                , aeModel = ModelId "m"
                , aeSystem = Nothing
                , aeRegistry = mkRegistry []
                , aeTranscript = h
                , aeBackend = localBackend
                , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                , aeCaps = caps
                , aeSession = either (error "sid") id (mkSessionId "s1")
                , aeMaxTurns = 8
                , aeChannel = "test"
                , aeMessageSource = Nothing
                , aeAutonomy = Full
                , aeApprovals = approvals
                , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                , aeOnUserMessage = Nothing
                , aeOnStop = Nothing
                , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                , aeOnDemandSchemas = False
                , aeVccCompaction = Nothing
                , aeLogPath = Nothing
                , aeAbortFlag = testAbortFlag
                , aeRepeatTrack = testRepeatTrack
                , aeToolTimeout = defaultToolTimeoutConfig
                , aeOutputLogDir = Nothing
                , aeOutputTransform = defaultTransform
                , aeStreamTimeout = defaultStreamTimeoutConfig
                }
    runTestApp (runTurn env "hi")
    (_, entries) <- readBack
    -- 3 entries: Request (user "hi"), Response (partial), Request (continuation)
    -- The continuation request entry must have internal=true in erMeta.
    let contEntries = [ e | e <- entries, erKind e == EKRequest, isNothing (erEnvelope e) ]
    length contEntries `shouldSatisfy` (>= 1)
    case contEntries of
     (contEntry : _) -> Map.lookup "internal" (erMeta contEntry) `shouldBe` Just (Bool True)
     []              -> expectationFailure "expected at least one continuation request entry"

  -- The truncation event must be logged to seal.log when aeLogPath is set.
  it "logs StopMaxTokens continuation to seal.log" $
    withSystemTempDirectory "seal-log" $ \logDir -> do
      approvals <- newApprovalCache
      sent <- newIORef ([] :: [Text])
      let caps = def
                   { ccSend = \t -> modifyIORef' sent (++ [t]) }
          script =
            [ CompletionResponse [CbText "partial"] StopMaxTokens (Usage 1 100)
            , CompletionResponse [CbText " done"] StopEnd (Usage 1 50)
            ]
      ref <- newIORef script
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let logPath = Just (logDir </> "seal.log")
          env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = mkRegistry []
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = logPath
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "hi")
      doesFileExist (fromJust logPath) `shouldReturn` True
      content <- readFile (fromJust logPath)
      content `shouldContain` "truncated"
      content `shouldContain` "continuation"

  -- When a tool call is aborted mid-flight (the user clicked stop, set the
  -- abort flag), the loop must terminate the turn immediately instead of
  -- feeding the aborted tool result back to the LLM and continuing. Without
  -- this guard the turn keeps running — the LLM emits a follow-up response
  -- and the tab stays "thinking" until that response completes, so the
  -- user-visible stop button appears to do nothing.
  describe "a reply stopped while it streams" $ do
    it "keeps the text received so far as one stopped response" $ do
      (conv, entries, sent, fanned, fanoutDone) <- runStoppedStream ["Hello ", "wor"]
      [ t | Message Assistant bs <- conv, CbText t <- bs ] `shouldBe` ["Hello wor"]
      [ Map.lookup "outcome" (erMeta e) | e <- entries, erKind e == EKResponse ]
        `shouldBe` [Just (String "stopped")]
      -- Chat channels get the partial text with the stop marked, once.
      fanned `shouldBe` ["Hello wor\n\n(stopped)"]
      fanoutDone `shouldBe` True
      -- Nothing reaches the arrival channel after the reply is saved: the
      -- streamed text only.
      sent `shouldBe` ["Hello ", "wor"]
      childStopKind "Hello wor\n\n(stopped)" `shouldBe` Just CskAbort

    it "keeps \"(stopped)\" when no text arrived" $ do
      (conv, _, sent, fanned, _) <- runStoppedStream []
      [ t | Message Assistant bs <- conv, CbText t <- bs ] `shouldBe` ["(stopped)"]
      fanned `shouldBe` ["(stopped)"]
      sent `shouldBe` []

  describe "a reply that broke off while it streamed" $ do
    it "keeps the text received so far, then fails the turn" $ do
      (ended, conv, entries, sent, fanned, _) <- runStreamTurn (const (SomeProvider (BrokenStreamProvider ["Hello ", "wor"])))
      either (\(ProviderFailed c _) -> Just c) (const Nothing) ended `shouldBe` Just CauseReplyBrokeOff
      [ t | Message Assistant bs <- conv, CbText t <- bs ] `shouldBe` ["Hello wor"]
      [ Map.lookup "outcome" (erMeta e) | e <- entries, erKind e == EKResponse ]
        `shouldBe` [Just (String "broke-off")]
      sent `shouldBe` ["Hello ", "wor"]
      -- Not a stop: the chat fan-out of a stopped reply is not used.
      fanned `shouldBe` []

    it "saves no reply when nothing had arrived" $ do
      (ended, conv, entries, _, _, _) <- runStreamTurn (const (SomeProvider (BrokenStreamProvider [])))
      either (\(ProviderFailed c _) -> Just c) (const Nothing) ended `shouldBe` Just CauseReplyBrokeOff
      map msgRole conv `shouldBe` [User]
      [ () | e <- entries, erKind e == EKResponse ] `shouldBe` []

  -- Behaviour #1 of harness loop hardening: a retried model call leaves
  -- nothing behind. The retry must not append to the dead attempt's
  -- accumulator — the transcript holds one assistant message with only the
  -- attempt that finished, and no tool call from a dead attempt is
  -- dispatched. The channel is told the reply restarts so its live preview
  -- drops the dead text.
  describe "a retried model call leaves nothing behind" $ do
    let deadText = [StreamTextChunk "DEAD-ATTEMPT ", StreamTextChunk "text"]
        liveText = [ StreamTextChunk "live ", StreamTextChunk "answer"
                   , StreamDone StopEnd (Usage 1 2) ]

    it "the transcript holds only what the successful attempt produced" $ do
      ref <- newIORef (0 :: Int)
      (ended, conv, entries, _, fanned, _) <-
        runStreamTurn (const (SomeProvider (DyingThenLiveStreamProvider ref deadText liveText)))
      either (\(ProviderFailed c _) -> Just c) (const Nothing) ended `shouldBe` Nothing
      -- One assistant message, carrying the retry's text only.
      [ t | Message Assistant bs <- conv, CbText t <- bs ] `shouldBe` ["live answer"]
      [ t | Message Assistant bs <- conv, CbText t <- bs ]
        `shouldSatisfy` not . any ("DEAD" `T.isInfixOf`)
      -- One response entry for the call, and it holds no dead text.
      length [ () | e <- entries, erKind e == EKResponse ] `shouldBe` 1
      -- The reply the channel is handed is the retry's text, once.
      fanned `shouldBe` ["ollama/m> live answer"]

    it "a tool call that arrived before the stream died is neither dispatched nor kept" $ do
      ran <- newIORef (0 :: Int)
      let touchOp = TrustedOpcode (OpName "TOUCH") Trusted "counts dispatches"
                      (object []) (object [])
                      (const (Right ())) False
                      (\_ _ -> do
                         liftIO (modifyIORef' ran (+ 1))
                         pure (OpResult [TrpText "ran"] False Null))
          deadCall = [ StreamToolStart (ToolCallId "t1") (OpName "TOUCH")
                     , StreamToolEnd (ToolCallId "t1") (OpName "TOUCH") (object [])
                     , StreamTextChunk "dead" ]
          liveAnswer = [ StreamTextChunk "all done"
                       , StreamDone StopEnd (Usage 1 2) ]
      ref <- newIORef (0 :: Int)
      (ended, conv, _, _, _, _) <-
        runStreamTurnReg [touchOp] id
          (const (SomeProvider (DyingThenLiveStreamProvider ref deadCall liveAnswer)))
      either (\(ProviderFailed c _) -> Just c) (const Nothing) ended `shouldBe` Nothing
      readIORef ran `shouldReturn` 0
      [ () | Message Assistant bs <- conv, CbToolUse{} <- bs ] `shouldBe` []
      [ t | Message Assistant bs <- conv, CbText t <- bs ] `shouldBe` ["all done"]

    it "tells the channel the reply restarts, once per retry" $ do
      restarts <- newIORef (0 :: Int)
      ref <- newIORef (0 :: Int)
      _ <- runStreamTurnWith
             (\c -> c { ccResponseRestart = modifyIORef' restarts (+ 1) })
             (const (SomeProvider (DyingThenLiveStreamProvider ref deadText liveText)))
      readIORef restarts `shouldReturn` 1

    it "does not restart the reply when the first attempt succeeds" $ do
      restarts <- newIORef (0 :: Int)
      ref <- newIORef (1 :: Int)
      _ <- runStreamTurnWith
             (\c -> c { ccResponseRestart = modifyIORef' restarts (+ 1) })
             (const (SomeProvider (DyingThenLiveStreamProvider ref deadText liveText)))
      readIORef restarts `shouldReturn` 0

  it "stops the turn when a tool call is aborted" $ do
    approvals <- newApprovalCache
    sent <- newIORef ([] :: [Text])
    providerCalls <- newIORef (0 :: Int)
    -- A provider that counts calls. Script: first a tool call, then a
    -- text "all done". If the abort guard works, only the first call
    -- fires; the second is never consumed.
    let script =
          [ CompletionResponse
              [CbToolUse (ToolCallId "t1") (OpName "SELFSTOP") (object [])]
              StopToolUse
              (Usage 0 0)
          , CompletionResponse [CbText "all done"] StopEnd (Usage 0 0)
          ]
    scriptRef <- newIORef script
    let countingScript = ScriptProviderCounting (providerCalls, scriptRef)
    -- The tool sets the session's abort flag during its run (simulating the
    -- /stop endpoint racing the in-flight tool call).
    abortFlag <- newAbortFlag
    let caps = def
                 { ccSend = \t -> modifyIORef' sent (++ [t]) }
        selfStopOp = TrustedOpcode (OpName "SELFSTOP") Trusted "sets the abort flag"
                        (object []) (object [])
                        (const (Right ())) False
                        (\_ _ -> do
                           liftIO (setAbort abortFlag)
                           pure (OpResult [TrpText "stopped"] False Null))
    (h, _) <- fakeIndexedTranscript
    stopFanoutDoneRef <- newIORef False
    let env = AgentEnv
                { aeProvider = SomeProvider countingScript
                , aeProviderLabel = "ollama"
                , aeModel = ModelId "m"
                , aeSystem = Nothing
                , aeRegistry = mkRegistry [selfStopOp]
                , aeTranscript = h
                , aeBackend = localBackend
                , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                , aeCaps = caps
                , aeSession = either (error "sid") id (mkSessionId "s1")
                , aeMaxTurns = 8
                , aeChannel = "test"
                , aeMessageSource = Nothing
                , aeAutonomy = Full
                , aeApprovals = approvals
                , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing                , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                , aeOnUserMessage = Nothing
                , aeOnStop = Nothing
                , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure ()
                    , aeOnTextDelta = Nothing
                , aeOnDemandSchemas = False
                , aeVccCompaction = Nothing
                , aeLogPath = Nothing
                , aeAbortFlag = abortFlag
                , aeRepeatTrack = testRepeatTrack
                , aeToolTimeout = defaultToolTimeoutConfig
                , aeOutputLogDir = Nothing
                , aeOutputTransform = defaultTransform
                , aeStreamTimeout = defaultStreamTimeoutConfig
                }
    runTestApp (runTurn env "hello")
    -- The provider must be called exactly once (the tool-call turn). The
    -- second scripted response ("all done") must NOT be consumed — the
    -- abort guard terminates the loop before recursing into `go`.
    providerCallCount <- readIORef providerCalls
    providerCallCount `shouldBe` 1
    -- The "(stopped)" message must be sent to the channel so the user
    -- sees a clean stop.
    sentMsgs <- readIORef sent
    sentMsgs `shouldSatisfy` any ("(stopped)" `T.isInfixOf`)
    -- The "all done" follow-up must NOT be sent.
    sentMsgs `shouldSatisfy` not . any ("all done" `T.isInfixOf`)

  -- W3: Context compaction integration tests
  describe "context compaction" $ do
    let summaryReply = CompletionResponse
          [CbText "<state_snapshot><objective>summarized goal</objective><next_step>continue</next_step></state_snapshot>"]
          StopEnd (Usage 0 0)
        bigUser = textMsg User (T.replicate 40000 "x")
        priorMsgs = replicate 12 bigUser
        seedPrior h msgs = do
          now <- getCurrentTime
          let entry = EntryRecord
                { erId = ""
                , erTimestamp = now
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
        seedAnchored h msgs usage = do
          now <- getCurrentTime
          let reqEntry = EntryRecord
                { erId = ""
                , erTimestamp = now
                , erKind = EKRequest
                , erConvLen = length msgs
                , erEnvelope = Just (EnvelopeDelta
                    (Just (ModelId "deepseek-v4")) (Just Nothing)
                    (Just []) (Just ToolAuto) (Just defaultMaxTokens))
                , erUsage = Nothing
                , erStop = Nothing
                , erDurationMs = Nothing
                , erHarness = Nothing
                , erCorrelation = Nothing
                , erMeta = Map.empty
                }
              respEntry = reqEntry
                { erKind = EKResponse
                , erConvLen = length msgs + 1
                , erEnvelope = Nothing
                , erUsage = Just usage
                }
          itwRecordAndAck h (IndexedTranscriptWrite msgs reqEntry)
          itwRecordAndAck h (IndexedTranscriptWrite msgs respEntry)
        -- | A compaction env whose caps answer the context-window choice with
        -- the given reply and record every notice sentence into the returned
        -- IORef. Default reply: "Compact" (the pre-existing cases assume the
        -- person approved compaction).
        mkCompactionEnvWith h reqRef scriptRef answer notices = do
          approvals <- newApprovalCache
          stopRef <- newIORef False
          pure AgentEnv
            { aeProvider = SomeProvider (CapturingProvider (reqRef, scriptRef))
            , aeProviderLabel = "ollama"
            , aeModel = ModelId "gpt-4o-mini"
            , aeSystem = Nothing
            , aeRegistry = mkRegistry []
            , aeTranscript = h
            , aeBackend = localBackend
            , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
            , aeCaps = def
                { ccContextChoice = \_ -> pure answer
                , ccContextNotice = \sentence -> modifyIORef' notices (++ [sentence])
                }
            , aeSession = either (error "sid") id (mkSessionId "s1")
            , aeMaxTurns = 8
            , aeChannel = "test"
            , aeMessageSource = Nothing
            , aeAutonomy = Full
            , aeApprovals = approvals
            , aeDebugRequestsPath = Nothing
            , aeDebugResponsePath = Nothing
            , aeOnEntry = pure ()
            , aeMaxModelRetries = 3
            , aeRetryBaseDelayMs = 1000
            , aeOnUserMessage = Nothing
            , aeOnStop = Nothing
            , aeStopFanoutDone = stopRef
            , aeOnToolCall = \_ _ -> pure ()
            , aeOnTextDelta = Nothing
            , aeOnDemandSchemas = False
            , aeVccCompaction = Nothing
            , aeLogPath = Nothing
            , aeAbortFlag = testAbortFlag
            , aeRepeatTrack = testRepeatTrack
            , aeToolTimeout = defaultToolTimeoutConfig
            , aeOutputLogDir = Nothing
            , aeOutputTransform = defaultTransform
            , aeStreamTimeout = defaultStreamTimeoutConfig
            }

        mkCompactionEnv h reqRef scriptRef = do
          notices <- newIORef ([] :: [Text])
          env <- mkCompactionEnvWith h reqRef scriptRef (ChoiceReply "Compact") notices
          pure (env, notices)

    it "summarizes older history into a checkpoint and records it as EKCompaction" $ do
      reqRef <- newIORef ([] :: [CompletionRequest])
      scriptRef <- newIORef [summaryReply, summaryReply, summaryReply,
                             CompletionResponse [CbText "done"] StopEnd (Usage 0 0)]
      (h, readBack) <- fakeIndexedTranscript
      seedPrior h priorMsgs
      (env, _notices) <- mkCompactionEnv h reqRef scriptRef
      runTestApp (runTurn env "hello")
      reqs <- readIORef reqRef
      reqs `shouldSatisfy` (not . null)
      let summaryReq = case reqs of (r : _) -> r; [] -> error "no request"
          mainReq = case reverse reqs of (r : _) -> r; [] -> error "no request"
      crTools summaryReq `shouldBe` []
      crToolChoice summaryReq `shouldBe` ToolNone
      crMaxTokens summaryReq `shouldSatisfy` (> 0)
      let msgsOut = crMessages mainReq
      any (any (\case CbText t -> "conversation checkpoint" `T.isInfixOf` t; _ -> False) . msgContent) msgsOut
        `shouldBe` True
      any (any (\case CbText t -> "summarized goal" `T.isInfixOf` t; _ -> False) . msgContent) msgsOut
        `shouldBe` True
      length msgsOut `shouldSatisfy` (< length priorMsgs + 2)
      (_, entries) <- readBack
      let comps = [ e | e <- entries, erKind e == EKCompaction ]
      comps `shouldSatisfy` ((== 1) . length)
      case comps of
        [ce] -> do
          Map.lookup "checkpoint.summary" (erMeta ce) `shouldSatisfy` isJust
          Map.lookup "checkpoint.folded" (erMeta ce) `shouldSatisfy` isJust
          Map.lookup "checkpoint.keptFrom" (erMeta ce) `shouldSatisfy` isJust
        _ -> pure ()
      conv <- itwReadConversation h
      length conv `shouldBe` length priorMsgs + 2

    it "uses the deterministic VCC summary with no summarizer call when enabled" $ do
      reqRef <- newIORef ([] :: [CompletionRequest])
      scriptRef <- newIORef [CompletionResponse [CbText "done"] StopEnd (Usage 0 0)]
      (h, readBack) <- fakeIndexedTranscript
      seedPrior h priorMsgs
      (env0, _notices) <- mkCompactionEnv h reqRef scriptRef
      let env = env0 { aeVccCompaction = Just defaultVccConfig }
      runTestApp (runTurn env "hello")
      reqs <- readIORef reqRef
      case reqs of
        [mainReq] -> do
          let texts = [t | Message _ blocks <- crMessages mainReq, CbText t <- blocks]
          any ("conversation checkpoint" `T.isInfixOf`) texts `shouldBe` True
          any ("[User Messages]" `T.isInfixOf`) texts `shouldBe` True
        _ -> expectationFailure
          ("expected one main request and no summarizer call, got " <> show (length reqs))
      (_, entries) <- readBack
      [e | e <- entries, erKind e == EKCompaction] `shouldSatisfy` ((== 1) . length)

    it "compacts an oversized single turn with a tool-pair-safe tail" $ do
      reqRef <- newIORef ([] :: [CompletionRequest])
      callsRef <- newIORef (0 :: Int)
      scriptRef <- newIORef []
      let hugeOp = TrustedOpcode (OpName "HUGE_OP") Trusted "huge output" (object []) (object [])
            (const (Right ())) False
            (\_ _ -> pure (OpResult [TrpText (T.replicate 30000 "x")] False Null))
      (h, readBack) <- fakeIndexedTranscript
      seedPrior h priorMsgs
      (env0, _notices) <- mkCompactionEnv h reqRef scriptRef
      let env = env0
            { aeProvider = SomeProvider (VccFallbackProvider callsRef)
            , aeMaxTurns = 40
            , aeVccCompaction = Just defaultVccConfig
            , aeRegistry = mkRegistry [hugeOp]
            }
      runTestApp (runTurn env "hello")
      (conv, entries) <- readBack
      length conv `shouldSatisfy` (> 0)
      let comps = [e | e <- entries, erKind e == EKCompaction]
      comps `shouldSatisfy` (not . null)
      any (\ce -> case Map.lookup "checkpoint.summary" (erMeta ce) of
                     Just (String t) -> not (T.null t)
                     _ -> False) comps `shouldBe` True

    it "starts the next turn from the same checkpoint without re-summarizing" $ do
      reqRef <- newIORef ([] :: [CompletionRequest])
      scriptRef <- newIORef [summaryReply, summaryReply, summaryReply,
                             CompletionResponse [CbText "done"] StopEnd (Usage 0 0)]
      (h, _) <- fakeIndexedTranscript
      seedPrior h priorMsgs
      (env, _notices) <- mkCompactionEnv h reqRef scriptRef
      runTestApp (runTurn env "hello")
      beforeCount <- length <$> readIORef reqRef
      writeIORef scriptRef [CompletionResponse [CbText "done2"] StopEnd (Usage 0 0)]
      runTestApp (runTurn env "again")
      reqs <- readIORef reqRef
      let secondReqs = drop beforeCount reqs
      case secondReqs of
        [r] -> do
          let texts = [ t | Message _ blocks <- crMessages r, CbText t <- blocks ]
          any ("conversation checkpoint" `T.isInfixOf`) texts `shouldBe` True
          length (crMessages r) `shouldSatisfy` (< length priorMsgs + 3)
        _ -> expectationFailure ("expected one follow-up request, got " <> show (length secondReqs))

    it "does not compact for an unknown model under the default window" $ do
      reqRef <- newIORef ([] :: [CompletionRequest])
      scriptRef <- newIORef [CompletionResponse [CbText "done"] StopEnd (Usage 0 0)]
      (h, _) <- fakeIndexedTranscript
      let smallPrior = replicate 5 (textMsg User (T.replicate 4000 "x"))
      seedPrior h smallPrior
      (env0, _notices) <- mkCompactionEnv h reqRef scriptRef
      let env = env0 { aeModel = ModelId "some-unknown-model" }
      runTestApp (runTurn env "hello")
      reqs <- readIORef reqRef
      case reqs of
        [mainReq] -> length (crMessages mainReq) `shouldBe` 6
        _ -> expectationFailure ("expected one request, got " <> show (length reqs))

    it "asks before compacting: no request is made until the person chooses" $ do
      reqRef <- newIORef ([] :: [CompletionRequest])
      scriptRef <- newIORef [summaryReply, summaryReply, summaryReply,
                             CompletionResponse [CbText "done"] StopEnd (Usage 0 0)]
      asked <- newIORef (0 :: Int)
      (h, _) <- fakeIndexedTranscript
      seedPrior h priorMsgs
      notices <- newIORef ([] :: [Text])
      env0 <- mkCompactionEnvWith h reqRef scriptRef (ChoiceReply "Compact") notices
      let env = env0 { aeCaps = (aeCaps env0)
                { ccContextChoice = \_ -> modifyIORef' asked (+ 1) >> pure (ChoiceReply "Compact") } }
      runTestApp (runTurn env "hello")
      readIORef asked `shouldReturn` 1
      reqs <- readIORef reqRef
      reqs `shouldSatisfy` (not . null)
      -- the summary request and the main request both came after the prompt
      length reqs `shouldSatisfy` (>= 2)
      readIORef notices `shouldReturn` [noticeCompact]

    it "no choice sends no request and records the notice" $ do
      reqRef <- newIORef ([] :: [CompletionRequest])
      scriptRef <- newIORef [CompletionResponse [CbText "done"] StopEnd (Usage 0 0)]
      (h, _) <- fakeIndexedTranscript
      seedPrior h priorMsgs
      notices <- newIORef ([] :: [Text])
      env <- mkCompactionEnvWith h reqRef scriptRef (ChoiceReply "") notices
      runTestApp (runTurn env "hello")
      readIORef reqRef `shouldReturn` []
      readIORef notices `shouldReturn` [noticeNoChoice]

    it "Manual handoff sends no request and records noticeManualHandoff" $ do
      reqRef <- newIORef ([] :: [CompletionRequest])
      scriptRef <- newIORef [CompletionResponse [CbText "done"] StopEnd (Usage 0 0)]
      (h, _) <- fakeIndexedTranscript
      seedPrior h priorMsgs
      notices <- newIORef ([] :: [Text])
      env <- mkCompactionEnvWith h reqRef scriptRef (ChoiceReply "Manual handoff") notices
      runTestApp (runTurn env "hello")
      readIORef reqRef `shouldReturn` []
      readIORef notices `shouldReturn` [noticeManualHandoff]

    it "Automatic handoff calls the handoff callback and sends no request" $ do
      reqRef <- newIORef ([] :: [CompletionRequest])
      scriptRef <- newIORef [CompletionResponse [CbText "done"] StopEnd (Usage 0 0)]
      (h, _) <- fakeIndexedTranscript
      seedPrior h priorMsgs
      notices <- newIORef ([] :: [Text])
      goals <- newIORef ([] :: [Text])
      env0 <- mkCompactionEnvWith h reqRef scriptRef (ChoiceReply "Automatic handoff") notices
      let env = env0 { aeCaps = (aeCaps env0)
                { ccContextHandoff = \g -> modifyIORef' goals (++ [g]) >> pure (Just "new-session") } }
      runTestApp (runTurn env "hello")
      readIORef reqRef `shouldReturn` []
      readIORef goals `shouldReturn` ["Continue the work from session s1: hello"]
      readIORef notices `shouldReturn` [noticeAutoHandoff "new-session"]

    it "a failed automatic handoff records noticeHandoffFailed" $ do
      reqRef <- newIORef ([] :: [CompletionRequest])
      scriptRef <- newIORef [CompletionResponse [CbText "done"] StopEnd (Usage 0 0)]
      (h, _) <- fakeIndexedTranscript
      seedPrior h priorMsgs
      notices <- newIORef ([] :: [Text])
      env0 <- mkCompactionEnvWith h reqRef scriptRef (ChoiceReply "Automatic handoff") notices
      let env = env0 { aeCaps = (aeCaps env0) { ccContextHandoff = \_ -> pure Nothing } }
      runTestApp (runTurn env "hello")
      readIORef reqRef `shouldReturn` []
      readIORef notices `shouldReturn` [noticeHandoffFailed]

    it "the unattended caps (ChoiceNoPerson) refuse and fail with CauseContextTooLarge" $ do
      reqRef <- newIORef ([] :: [CompletionRequest])
      scriptRef <- newIORef [CompletionResponse [CbText "done"] StopEnd (Usage 0 0)]
      (h, _) <- fakeIndexedTranscript
      seedPrior h priorMsgs
      notices <- newIORef ([] :: [Text])
      env <- mkCompactionEnvWith h reqRef scriptRef ChoiceNoPerson notices
      r <- try (runTestApp (runTurn env "hello")) :: IO (Either ProviderFailed ())
      case r of
        Left (ProviderFailed cause _) -> cause `shouldBe` CauseContextTooLarge
        Right () -> expectationFailure "expected the turn to fail for an unattended session"
      readIORef reqRef `shouldReturn` []
      readIORef notices `shouldReturn` [noticeUnattended]

    it "a later request asks again (no once-per-session mark)" $ do
      -- Nothing was compacted (no-choice ends both turns), so both turns are
      -- still too large: the question is asked on each one.
      reqRef <- newIORef ([] :: [CompletionRequest])
      scriptRef <- newIORef (replicate 2 (CompletionResponse [CbText "ok"] StopEnd (Usage 0 0)))
      asked <- newIORef (0 :: Int)
      (h, _) <- fakeIndexedTranscript
      seedPrior h priorMsgs
      notices <- newIORef ([] :: [Text])
      env0 <- mkCompactionEnvWith h reqRef scriptRef (ChoiceReply "") notices
      let env = env0 { aeCaps = (aeCaps env0)
                { ccContextChoice = \_ -> modifyIORef' asked (+ 1) >> pure (ChoiceReply "") } }
      runTestApp (runTurn env "hello")
      runTestApp (runTurn env "again")
      askedCount <- readIORef asked
      askedCount `shouldSatisfy` (>= 2)

    it "a tool iteration inside a turn with a FAILED compaction does not ask again" $ do
      -- The summarizer's replies are junk (one per chunk, the chunk count is
      -- not pinned here), so nothing is folded and the request goes out
      -- uncompacted. `due` is therefore still True when the tool call's result
      -- re-enters the loop in the SAME turn: the per-turn latch must keep the
      -- question to one.
      reqRef <- newIORef ([] :: [CompletionRequest])
      -- A failed compaction aborts on the FIRST summarizer chunk, so the
      -- script is: 1) the summarizer's junk reply, 2) the main request's tool
      -- call (which re-enters the loop), 3) the final answer.
      scriptRef <- newIORef
        [ CompletionResponse [CbText "junk"] StopEnd (Usage 0 0)
        , CompletionResponse
            [CbToolUse (ToolCallId "t1") (OpName "HARNESS_LIST") (object [])]
            StopToolUse (Usage 0 0)
        , CompletionResponse [CbText "done"] StopEnd (Usage 0 0)
        ]
      asked <- newIORef (0 :: Int)
      (h, _) <- fakeIndexedTranscript
      seedPrior h (take 10 priorMsgs)
      notices <- newIORef ([] :: [Text])
      env0 <- mkCompactionEnvWith h reqRef scriptRef (ChoiceReply "Compact") notices
      let env = env0
            { aeCaps = (aeCaps env0)
                { ccContextChoice = \_ -> modifyIORef' asked (+ 1) >> pure (ChoiceReply "Compact") }
            , aeRegistry = mkRegistry
                [ TrustedOpcode (OpName "HARNESS_LIST") Trusted "g" (object []) (object [])
                    (const (Right ())) False (\_ _ -> pure (OpResult [TrpText "[]"] False Null)) ] }
      runTestApp (runTurn env "hello")
      readIORef asked `shouldReturn` 1

    it "a failed summarization records no compact notice (nothing was summarised)" $ do
      -- The summarizer replies with junk, so the checkpoint is rejected and the
      -- uncompacted view is sent. The "summarised for the request just sent"
      -- line must not claim a compaction that did not happen.
      reqRef <- newIORef ([] :: [CompletionRequest])
      scriptRef <- newIORef
        [ CompletionResponse [CbText "junk"] StopEnd (Usage 0 0)
        , CompletionResponse [CbText "done"] StopEnd (Usage 0 0)
        ]
      (h, _) <- fakeIndexedTranscript
      seedPrior h (take 10 priorMsgs)
      notices <- newIORef ([] :: [Text])
      env <- mkCompactionEnvWith h reqRef scriptRef (ChoiceReply "Compact") notices
      runTestApp (runTurn env "hello")
      readIORef notices `shouldReturn` []

    it "a tool iteration inside one turn does not ask again" $ do
      -- The main request calls a tool, so the loop re-enters goWithRetry in
      -- the same turn: the person is asked once for this turn.
      reqRef <- newIORef ([] :: [CompletionRequest])
      scriptRef <- newIORef
        ( replicate 3 summaryReply
        ++ [ CompletionResponse
               [CbToolUse (ToolCallId "t1") (OpName "HARNESS_LIST") (object [])]
               StopToolUse (Usage 0 0)
           , CompletionResponse [CbText "done"] StopEnd (Usage 0 0)
           ] )
      asked <- newIORef (0 :: Int)
      (h, _) <- fakeIndexedTranscript
      seedPrior h priorMsgs
      notices <- newIORef ([] :: [Text])
      env0 <- mkCompactionEnvWith h reqRef scriptRef (ChoiceReply "Compact") notices
      let env = env0
            { aeCaps = (aeCaps env0)
                { ccContextChoice = \_ -> modifyIORef' asked (+ 1) >> pure (ChoiceReply "Compact") }
            , aeRegistry = mkRegistry
                [ TrustedOpcode (OpName "HARNESS_LIST") Trusted "g" (object []) (object [])
                    (const (Right ())) False (\_ _ -> pure (OpResult [TrpText "[]"] False Null)) ] }
      runTestApp (runTurn env "hello")
      askedCount <- readIORef asked
      askedCount `shouldBe` 1

    it "after a no-choice, three later too-large turns each emit the warning" $ do
      reqRef <- newIORef ([] :: [CompletionRequest])
      scriptRef <- newIORef (replicate 4 (CompletionResponse [CbText "ok"] StopEnd (Usage 0 0)))
      (h, _) <- fakeIndexedTranscript
      seedPrior h priorMsgs
      notices <- newIORef ([] :: [Text])
      env0 <- mkCompactionEnvWith h reqRef scriptRef (ChoiceReply "") notices
      -- The notice is durable: ccContextNotice writes the transcript entry the
      -- next turn's contextBlocked reads (this is what TurnEngine's noticeWriter does).
      let env = env0 { aeCaps = (aeCaps env0)
                { ccContextNotice = \sentence -> do
                    modifyIORef' notices (++ [sentence])
                    recordSessionNoticeEntry h sentence } }
      -- turn 1 records the no-choice (writes noticeNoChoice)
      runTestApp (runTurn env "one")
      -- three later turns each warn again (still too large → still due)
      runTestApp (runTurn env "two")
      runTestApp (runTurn env "three")
      runTestApp (runTurn env "four")
      ns <- readIORef notices
      length (filter (== contextTooLargeWarning) ns) `shouldBe` 3

    it "a retried request inside one turn emits the warning only once" $ do
      -- A degenerate response makes goWithRetry re-enter in the same turn while
      -- still due; the per-turn latch keeps the warning to one,
      reqRef <- newIORef ([] :: [CompletionRequest])
      scriptRef <- newIORef [CompletionResponse [CbText "x"] StopEnd (Usage 0 0)]
      (h, _) <- fakeIndexedTranscript
      seedPrior h priorMsgs
      notices <- newIORef ([] :: [Text])
      env0 <- mkCompactionEnvWith h reqRef scriptRef (ChoiceReply "") notices
      let env = env0 { aeCaps = (aeCaps env0)
                { ccContextNotice = \sentence -> do
                    modifyIORef' notices (++ [sentence])
                    recordSessionNoticeEntry h sentence } }
      -- turn 1: no-choice (records noticeNoChoice)
      runTestApp (runTurn env "one")
      -- turn 2: a degenerate response (no text, no tools) forces a retry in the
      -- same turn → goWithRetry re-enters while still due
      writeIORef scriptRef
        [ CompletionResponse [] StopEnd (Usage 0 0)
        , CompletionResponse [CbText "done"] StopEnd (Usage 0 0)
        ]
      writeIORef notices []
      runTestApp (runTurn env "again")
      ns <- readIORef notices
      length (filter (== contextTooLargeWarning) ns) `shouldBe` 1

    it "an anchored measurement keeps a huge-thinking session from prompting" $ do
      reqRef <- newIORef ([] :: [CompletionRequest])
      scriptRef <- newIORef [CompletionResponse [CbText "done"] StopEnd (Usage 0 0)]
      asked <- newIORef (0 :: Int)
      (h, _) <- fakeIndexedTranscript
      seedAnchored h [Message Assistant [CbThinking (T.replicate (800000 * 4) "x")]]
        (Usage 260000 500)
      notices <- newIORef ([] :: [Text])
      env0 <- mkCompactionEnvWith h reqRef scriptRef (ChoiceReply "Compact") notices
      let env = env0
            { aeModel = ModelId "deepseek-v4"
            , aeCaps = (aeCaps env0)
                { ccContextChoice = \_ -> modifyIORef' asked (+ 1) >> pure (ChoiceReply "Compact") } }
      runTestApp (runTurn env "hello")
      readIORef asked `shouldReturn` 0
      reqs <- readIORef reqRef
      length reqs `shouldBe` 1

    it "a response measurement refreshes the anchor in the same turn" $ do
      reqRef <- newIORef ([] :: [CompletionRequest])
      scriptRef <- newIORef
        [ CompletionResponse
            [CbToolUse (ToolCallId "t1") (OpName "HARNESS_LIST") (object [])]
            StopToolUse (Usage 800000 10)
        , CompletionResponse [CbText "done"] StopEnd (Usage 0 0)
        ]
      asked <- newIORef (0 :: Int)
      (h, _) <- fakeIndexedTranscript
      seedPrior h [textMsg User "prior"]
      notices <- newIORef ([] :: [Text])
      env0 <- mkCompactionEnvWith h reqRef scriptRef (ChoiceReply "Compact") notices
      let env = env0
            { aeModel = ModelId "deepseek-v4"
            , aeRegistry = mkRegistry
                [ TrustedOpcode (OpName "HARNESS_LIST") Trusted "g" (object []) (object [])
                    (const (Right ())) False (\_ _ -> pure (OpResult [TrpText "[]"] False Null)) ]
            , aeCaps = (aeCaps env0)
                { ccContextChoice = \_ -> modifyIORef' asked (+ 1) >> pure (ChoiceReply "Compact") } }
      runTestApp (runTurn env "hello")
      readIORef asked `shouldReturn` 1

    it "a zero-input response leaves the previous anchor in place" $ do
      reqRef <- newIORef ([] :: [CompletionRequest])
      scriptRef <- newIORef
        [ CompletionResponse
            [CbToolUse (ToolCallId "t1") (OpName "HARNESS_LIST") (object [])]
            StopToolUse (Usage 0 500)
        , CompletionResponse [CbText "done"] StopEnd (Usage 0 0)
        ]
      asked <- newIORef (0 :: Int)
      (h, _) <- fakeIndexedTranscript
      let prior = [textMsg User "prior"]
      seedAnchored h prior (Usage 260000 500)
      notices <- newIORef ([] :: [Text])
      env0 <- mkCompactionEnvWith h reqRef scriptRef (ChoiceReply "Compact") notices
      let env = env0
            { aeModel = ModelId "deepseek-v4"
            , aeRegistry = mkRegistry
                [ TrustedOpcode (OpName "HARNESS_LIST") Trusted "g" (object []) (object [])
                    (const (Right ())) False (\_ _ -> pure (OpResult [TrpText "[]"] False Null)) ]
            , aeCaps = (aeCaps env0)
                { ccContextChoice = \_ -> modifyIORef' asked (+ 1) >> pure (ChoiceReply "Compact") } }
      runTestApp (runTurn env "hello")
      readIORef asked `shouldReturn` 0
      reqs <- readIORef reqRef
      length reqs `shouldBe` 2

    it "a later turn whose request fits emits no warning" $ do
      reqRef <- newIORef ([] :: [CompletionRequest])
      scriptRef <- newIORef [summaryReply, CompletionResponse [CbText "done"] StopEnd (Usage 0 0)]
      (h, _) <- fakeIndexedTranscript
      seedPrior h priorMsgs
      notices <- newIORef ([] :: [Text])
      env <- mkCompactionEnvWith h reqRef scriptRef (ChoiceReply "") notices
      runTestApp (runTurn env "one")
      -- a small turn that fits the window
      writeIORef scriptRef [CompletionResponse [CbText "ok"] StopEnd (Usage 0 0)]
      let smallEnv = env { aeModel = ModelId "gpt-4o-mini" }
      runTestApp (runTurn smallEnv "tiny")
      ns <- readIORef notices
      length (filter (== contextTooLargeWarning) ns) `shouldBe` 0

  -- ── No-progress repeat detection (session reads, WU4) ─────────────
  describe "the tool-call tally" $ do
    it "records ok and failed on the results entry: one tool works, one fails" $ do
      approvals <- newApprovalCache
      reqRef <- newIORef ([] :: [CompletionRequest])
      let caps = def
          goodOp = TrustedOpcode (OpName "HARNESS_LIST") Trusted "g" (object []) (object [])
                      (const (Right ())) False
                      (\_ _ -> pure (OpResult [TrpText "[]"] False Null))
          badOp = TrustedOpcode (OpName "NO_SUCH_TOOL") Trusted "b" (object []) (object [])
                      (const (Right ())) False
                      (\_ _ -> pure (OpResult [TrpText "OpNotFound"] True Null))
          script =
            [ CompletionResponse
                [ CbToolUse (ToolCallId "t1") (OpName "HARNESS_LIST") (object [])
                , CbToolUse (ToolCallId "t2") (OpName "NO_SUCH_TOOL") (object []) ]
                StopToolUse (Usage 0 0)
            , CompletionResponse [CbText "all done"] StopEnd (Usage 0 0)
            ]
      scriptRef <- newIORef script
      (h, readState) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
            { aeProvider = SomeProvider (CapturingProvider (reqRef, scriptRef))
            , aeProviderLabel = "ollama"
            , aeModel = ModelId "m"
            , aeSystem = Nothing
            , aeRegistry = mkRegistry [goodOp, badOp]
            , aeTranscript = h
            , aeBackend = localBackend
            , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
            , aeCaps = caps
            , aeSession = either (error "sid") id (mkSessionId "s1")
            , aeMaxTurns = 8
            , aeChannel = "test"
            , aeMessageSource = Nothing
            , aeAutonomy = Full
            , aeApprovals = approvals
            , aeDebugRequestsPath = Nothing
            , aeDebugResponsePath = Nothing
            , aeOnEntry = pure ()
            , aeMaxModelRetries = 3
            , aeRetryBaseDelayMs = 1000
            , aeOnUserMessage = Nothing
            , aeOnStop = Nothing
            , aeStopFanoutDone = stopFanoutDoneRef
            , aeOnToolCall = \_ _ -> pure ()
            , aeOnTextDelta = Nothing
            , aeOnDemandSchemas = False
            , aeVccCompaction = Nothing
            , aeLogPath = Nothing
            , aeAbortFlag = testAbortFlag
            , aeRepeatTrack = testRepeatTrack
            , aeToolTimeout = defaultToolTimeoutConfig
            , aeOutputLogDir = Nothing
            , aeOutputTransform = defaultTransform
            , aeStreamTimeout = defaultStreamTimeoutConfig
            }
      runTestApp (runTurn env "go")
      (_, entries) <- readState
      -- The tally rides the request entry that carries the results.
      let totals = [ t | e <- entries, Just t <- [tallyFromMeta (erMeta e)] ]
      sumTallies totals `shouldBe` Just (ToolTally 1 1)

    it "records the tool-call id on the invocation entry (issue #477)" $ do
      -- The transcript viewer pairs a call's machine with the tool_use that
      -- asked for it by this id: the loop must pass the REAL id, not Nothing.
      approvals <- newApprovalCache
      reqRef <- newIORef ([] :: [CompletionRequest])
      let caps = def
          pingOp = TrustedOpcode (OpName "PING") Trusted "p" (object []) (object [])
                     (const (Right ())) False
                     (\_ _ -> pure (OpResult [TrpText "pong"] False Null))
          script =
            [ CompletionResponse [CbToolUse (ToolCallId "call_abc") (OpName "PING") (object [])] StopToolUse (Usage 0 0)
            , CompletionResponse [CbText "all done"] StopEnd (Usage 0 0) ]
      scriptRef <- newIORef script
      (h, readState) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
            { aeProvider = SomeProvider (CapturingProvider (reqRef, scriptRef))
            , aeProviderLabel = "ollama"
            , aeModel = ModelId "m"
            , aeSystem = Nothing
            , aeRegistry = mkRegistry [pingOp]
            , aeTranscript = h
            , aeBackend = localBackend
            , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
            , aeCaps = caps
            , aeSession = either (error "sid") id (mkSessionId "s1")
            , aeMaxTurns = 8
            , aeChannel = "test"
            , aeMessageSource = Nothing
            , aeAutonomy = Full
            , aeApprovals = approvals
            , aeDebugRequestsPath = Nothing
            , aeDebugResponsePath = Nothing
            , aeOnEntry = pure ()
            , aeMaxModelRetries = 3
            , aeRetryBaseDelayMs = 1000
            , aeOnUserMessage = Nothing
            , aeOnStop = Nothing
            , aeStopFanoutDone = stopFanoutDoneRef
            , aeOnToolCall = \_ _ -> pure ()
            , aeOnTextDelta = Nothing
            , aeOnDemandSchemas = False
            , aeVccCompaction = Nothing
            , aeLogPath = Nothing
            , aeAbortFlag = testAbortFlag
            , aeRepeatTrack = testRepeatTrack
            , aeOutputLogDir = Nothing
            , aeOutputTransform = defaultTransform
            , aeToolTimeout = defaultToolTimeoutConfig
            , aeStreamTimeout = defaultStreamTimeoutConfig
            }
      runTestApp (runTurn env "go")
      (_, entries) <- readState
      let ids = [ t | e <- entries, Just (String t) <- [Map.lookup "callId" (erMeta e)] ]
      ids `shouldBe` ["call_abc"]

    it "records no tally when the only tool is ASK_HUMAN" $ do
      approvals <- newApprovalCache
      reqRef <- newIORef ([] :: [CompletionRequest])
      let caps = def
          askOp = TrustedOpcode (OpName "ASK_HUMAN") Trusted "q" (object []) (object [])
                    (const (Right ())) True
                    (\_ _ -> pure (OpResult [TrpText "Blue"] False Null))
          script =
            [ CompletionResponse [CbToolUse (ToolCallId "t1") (OpName "ASK_HUMAN") (object [])] StopToolUse (Usage 0 0)
            , CompletionResponse [CbText "all done"] StopEnd (Usage 0 0) ]
      scriptRef <- newIORef script
      (h, readState) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
            { aeProvider = SomeProvider (CapturingProvider (reqRef, scriptRef))
            , aeProviderLabel = "ollama"
            , aeModel = ModelId "m"
            , aeSystem = Nothing
            , aeRegistry = mkRegistry [askOp]
            , aeTranscript = h
            , aeBackend = localBackend
            , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
            , aeCaps = caps
            , aeSession = either (error "sid") id (mkSessionId "s1")
            , aeMaxTurns = 8
            , aeChannel = "test"
            , aeMessageSource = Nothing
            , aeAutonomy = Full
            , aeApprovals = approvals
            , aeDebugRequestsPath = Nothing
            , aeDebugResponsePath = Nothing
            , aeOnEntry = pure ()
            , aeMaxModelRetries = 3
            , aeRetryBaseDelayMs = 1000
            , aeOnUserMessage = Nothing
            , aeOnStop = Nothing
            , aeStopFanoutDone = stopFanoutDoneRef
            , aeOnToolCall = \_ _ -> pure ()
            , aeOnTextDelta = Nothing
            , aeOnDemandSchemas = False
            , aeVccCompaction = Nothing
            , aeLogPath = Nothing
            , aeAbortFlag = testAbortFlag
            , aeRepeatTrack = testRepeatTrack
            , aeToolTimeout = defaultToolTimeoutConfig
            , aeOutputLogDir = Nothing
            , aeOutputTransform = defaultTransform
            , aeStreamTimeout = defaultStreamTimeoutConfig
            }
      runTestApp (runTurn env "ask")
      (_, entries) <- readState
      let stored = [ t | e <- entries, Just t <- [tallyFromMeta (erMeta e)] ]
      stored `shouldBe` []
      -- and no entry carries the key at all
      [ () | e <- entries, Map.member "toolCalls" (erMeta e) ] `shouldBe` []

    it "counts a repeat-blocked call as failed" $ do
      approvals <- newApprovalCache
      reqRef <- newIORef ([] :: [CompletionRequest])
      let caps = def
          spyOp = TrustedOpcode (OpName "SESSION_MANAGE") Trusted "spy" (object []) (object [])
                    (const (Right ())) False
                    (\_ _ -> pure (OpResult [TrpText "session data"] False Null))
          identInput = object ["action" .= ("get" :: Text), "session_id" .= ("20261022-174851-823" :: Text)]
          script = [ CompletionResponse [CbToolUse (ToolCallId tid) (OpName "SESSION_MANAGE") identInput] StopToolUse (Usage 0 0)
                   | tid <- ["t1", "t2", "t3", "t4"] ]
                   <> [ CompletionResponse [CbText "all done"] StopEnd (Usage 0 0) ]
      scriptRef <- newIORef script
      freshTrack <- newRepeatTrack
      (h, readState) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
            { aeProvider = SomeProvider (CapturingProvider (reqRef, scriptRef))
            , aeProviderLabel = "ollama"
            , aeModel = ModelId "m"
            , aeSystem = Nothing
            , aeRegistry = mkRegistry [spyOp]
            , aeTranscript = h
            , aeBackend = localBackend
            , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
            , aeCaps = caps
            , aeSession = either (error "sid") id (mkSessionId "s1")
            , aeMaxTurns = 8
            , aeChannel = "test"
            , aeMessageSource = Nothing
            , aeAutonomy = Full
            , aeApprovals = approvals
            , aeDebugRequestsPath = Nothing
            , aeDebugResponsePath = Nothing
            , aeOnEntry = pure ()
            , aeMaxModelRetries = 3
            , aeRetryBaseDelayMs = 1000
            , aeOnUserMessage = Nothing
            , aeOnStop = Nothing
            , aeStopFanoutDone = stopFanoutDoneRef
            , aeOnToolCall = \_ _ -> pure ()
            , aeOnTextDelta = Nothing
            , aeOnDemandSchemas = False
            , aeVccCompaction = Nothing
            , aeLogPath = Nothing
            , aeAbortFlag = testAbortFlag
            , aeRepeatTrack = freshTrack
            , aeToolTimeout = defaultToolTimeoutConfig
            , aeOutputLogDir = Nothing
            , aeOutputTransform = defaultTransform
            , aeStreamTimeout = defaultStreamTimeoutConfig
            }
      runTestApp (runTurn env "read the session")
      (_, entries) <- readState
      let totals = [ t | e <- entries, Just t <- [tallyFromMeta (erMeta e)] ]
      -- four calls: three ok, one blocked (failed)
      sumTallies totals `shouldBe` Just (ToolTally 3 1)

    it "counts a denied call as failed" $ do
      approvals <- newApprovalCache
      reqRef <- newIORef ([] :: [CompletionRequest])
      sent <- newIORef ([] :: [Text])
      let caps = def { ccSend = \t -> modifyIORef' sent (++ [t]) }
          -- An opcode whose authorize refuses: dispatch returns Denied, which
          -- the loop turns into an error result.
          deniedOp = TrustedOpcode (OpName "SHELL_EXEC") Trusted "x" (object []) (object [])
                       (const (Left "SHELL_EXEC denied by policy")) False
                       (\_ _ -> pure (OpResult [] False Null))
          script =
            [ CompletionResponse [CbToolUse (ToolCallId "t1") (OpName "SHELL_EXEC") (object [])] StopToolUse (Usage 0 0)
            , CompletionResponse [CbText "all done"] StopEnd (Usage 0 0) ]
      scriptRef <- newIORef script
      (h, readState) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
            { aeProvider = SomeProvider (CapturingProvider (reqRef, scriptRef))
            , aeProviderLabel = "ollama"
            , aeModel = ModelId "m"
            , aeSystem = Nothing
            , aeRegistry = mkRegistry [deniedOp]
            , aeTranscript = h
            , aeBackend = localBackend
            , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
            , aeCaps = caps
            , aeSession = either (error "sid") id (mkSessionId "s1")
            , aeMaxTurns = 8
            , aeChannel = "test"
            , aeMessageSource = Nothing
            , aeAutonomy = Full
            , aeApprovals = approvals
            , aeDebugRequestsPath = Nothing
            , aeDebugResponsePath = Nothing
            , aeOnEntry = pure ()
            , aeMaxModelRetries = 3
            , aeRetryBaseDelayMs = 1000
            , aeOnUserMessage = Nothing
            , aeOnStop = Nothing
            , aeStopFanoutDone = stopFanoutDoneRef
            , aeOnToolCall = \_ _ -> pure ()
            , aeOnTextDelta = Nothing
            , aeOnDemandSchemas = False
            , aeVccCompaction = Nothing
            , aeLogPath = Nothing
            , aeAbortFlag = testAbortFlag
            , aeRepeatTrack = testRepeatTrack
            , aeToolTimeout = defaultToolTimeoutConfig
            , aeOutputLogDir = Nothing
            , aeOutputTransform = defaultTransform
            , aeStreamTimeout = defaultStreamTimeoutConfig
            }
      runTestApp (runTurn env "go")
      (_, entries) <- readState
      let totals = [ t | e <- entries, Just t <- [tallyFromMeta (erMeta e)] ]
      sumTallies totals `shouldBe` Just (ToolTally 0 1)

    it "an aborted turn counts the call that completed, not the one interrupted" $ do
      approvals <- newApprovalCache
      reqRef <- newIORef ([] :: [CompletionRequest])
      abortFlag <- newAbortFlag
      calls <- newIORef (0 :: Int)
      let caps = def
          -- Deterministic: the abort flag is set by the pre-dispatch hook just
          -- before the SECOND call runs. The first call completes and returns
          -- a result; the second sees the flag already set
          -- (check-before-attempt) and reports ToolAborted — never came back.
          okOp = TrustedOpcode (OpName "HARNESS_LIST") Trusted "g" (object []) (object [])
                   (const (Right ())) False
                   (\_ _ -> pure (OpResult [TrpText "[]"] False Null))
          script =
            [ CompletionResponse
                [ CbToolUse (ToolCallId "t1") (OpName "HARNESS_LIST") (object [])
                , CbToolUse (ToolCallId "t2") (OpName "HARNESS_LIST") (object []) ]
                StopToolUse (Usage 0 0)
            , CompletionResponse [CbText "all done"] StopEnd (Usage 0 0)
            ]
      scriptRef <- newIORef script
      (h, readState) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
            { aeProvider = SomeProvider (CapturingProvider (reqRef, scriptRef))
            , aeProviderLabel = "ollama"
            , aeModel = ModelId "m"
            , aeSystem = Nothing
            , aeRegistry = mkRegistry [okOp]
            , aeTranscript = h
            , aeBackend = localBackend
            , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
            , aeCaps = caps
            , aeSession = either (error "sid") id (mkSessionId "s1")
            , aeMaxTurns = 8
            , aeChannel = "test"
            , aeMessageSource = Nothing
            , aeAutonomy = Full
            , aeApprovals = approvals
            , aeDebugRequestsPath = Nothing
            , aeDebugResponsePath = Nothing
            , aeOnEntry = pure ()
            , aeMaxModelRetries = 3
            , aeRetryBaseDelayMs = 1000
            , aeOnUserMessage = Nothing
            , aeOnStop = Nothing
            , aeStopFanoutDone = stopFanoutDoneRef
            , aeOnToolCall = \_ _ -> do
                -- Fires before each dispatch: set the flag just before the 2nd.
                n <- readIORef calls
                writeIORef calls (n + 1)
                when (n == 1) (setAbort abortFlag)
            , aeOnTextDelta = Nothing
            , aeOnDemandSchemas = False
            , aeVccCompaction = Nothing
            , aeLogPath = Nothing
            , aeAbortFlag = abortFlag
            , aeRepeatTrack = testRepeatTrack
            , aeToolTimeout = defaultToolTimeoutConfig
            , aeOutputLogDir = Nothing
            , aeOutputTransform = defaultTransform
            , aeStreamTimeout = defaultStreamTimeoutConfig
            }
      runTestApp (runTurn env "go")
      (_, entries) <- readState
      let totals = [ t | e <- entries, Just t <- [tallyFromMeta (erMeta e)] ]
      -- the completed call counts; the interrupted one is not counted at all
      sumTallies totals `shouldBe` Just (ToolTally 1 0)

  describe "repeat detection (session reads)" $ do
    it "four identical SESSION_MANAGE calls: 2nd/3rd carry the warn note, 4th is blocked and never dispatched" $ do
      approvals <- newApprovalCache
      spyCount <- newIORef (0 :: Int)
      reqRef <- newIORef ([] :: [CompletionRequest])
      let caps = def
          -- A spy SESSION_MANAGE: Trusted (skips the confirmation gate),
          -- run increments the spy counter. The repeat detector must let
          -- the 1st-3rd through and block the 4th BEFORE dispatch.
          spyOp = TrustedOpcode (OpName "SESSION_MANAGE") Trusted "spy session read"
                      (object []) (object [])
                      (const (Right ())) False
                      (\_ _ -> do
                         liftIO (modifyIORef' spyCount (+ 1))
                         pure (OpResult [TrpText "session data"] False Null))
          identInput = object ["action" .= ("get" :: Text), "session_id" .= ("20261022-174851-823" :: Text)]
          script =
            [ CompletionResponse
                [CbToolUse (ToolCallId tid) (OpName "SESSION_MANAGE") identInput]
                StopToolUse (Usage 0 0)
            | tid <- ["t1", "t2", "t3", "t4"]
            ] <>
            [ CompletionResponse [CbText "all done"] StopEnd (Usage 0 0) ]
          scriptRef = unsafePerformIO (newIORef script)
      freshTrack <- newRepeatTrack
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
            { aeProvider = SomeProvider (CapturingProvider (reqRef, scriptRef))
            , aeProviderLabel = "ollama"
            , aeModel = ModelId "m"
            , aeSystem = Nothing
            , aeRegistry = mkRegistry [spyOp]
            , aeTranscript = h
            , aeBackend = localBackend
            , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
            , aeCaps = caps
            , aeSession = either (error "sid") id (mkSessionId "s1")
            , aeMaxTurns = 8
            , aeChannel = "test"
            , aeMessageSource = Nothing
            , aeAutonomy = Full
            , aeApprovals = approvals
            , aeDebugRequestsPath = Nothing
            , aeDebugResponsePath = Nothing
            , aeOnEntry = pure ()
            , aeMaxModelRetries = 3
            , aeRetryBaseDelayMs = 1000
            , aeOnUserMessage = Nothing
            , aeOnStop = Nothing
            , aeStopFanoutDone = stopFanoutDoneRef
            , aeOnToolCall = \_ _ -> pure ()
            , aeOnTextDelta = Nothing
            , aeOnDemandSchemas = False
            , aeVccCompaction = Nothing
            , aeLogPath = Nothing
            , aeAbortFlag = testAbortFlag
            , aeRepeatTrack = freshTrack
            , aeToolTimeout = defaultToolTimeoutConfig
            , aeOutputLogDir = Nothing
            , aeOutputTransform = defaultTransform
            , aeStreamTimeout = defaultStreamTimeoutConfig
            }
      runTestApp (runTurn env "read the session")
      -- The spy ran exactly 3 times: the blocked 4th never dispatched.
      readIORef spyCount `shouldReturn` 3
      -- The final request's messages carry all four tool results in order.
      reqs <- readIORef reqRef
      length reqs `shouldBe` 5
      let results = lastRequestToolResults reqs
      results `shouldSatisfy` (== 4) . length
      case results of
        [r1, r2, r3, r4] -> do
          -- 1st: unchanged result.
          r1 `shouldBe` (False, [TrpText "session data"])
          -- 2nd + 3rd: the warn note is PREPENDED to the result parts.
          r2 `shouldBe` (False, [TrpText repeatWarnNote, TrpText "session data"])
          r3 `shouldBe` (False, [TrpText repeatWarnNote, TrpText "session data"])
          -- 4th: blocked — an actionable error, op never dispatched.
          r4 `shouldBe` (True, [TrpText (repeatBlockedMessage (OpName "SESSION_MANAGE"))])
        _ -> expectationFailure ("expected 4 tool results, got " <> show (length results))

    it "four DISTINCT SESSION_MANAGE inputs never warn or block" $ do
      approvals <- newApprovalCache
      spyCount <- newIORef (0 :: Int)
      reqRef <- newIORef ([] :: [CompletionRequest])
      let caps = def
          spyOp = TrustedOpcode (OpName "SESSION_MANAGE") Trusted "spy session read"
                      (object []) (object [])
                      (const (Right ())) False
                      (\_ _ -> do
                         liftIO (modifyIORef' spyCount (+ 1))
                         pure (OpResult [TrpText "session data"] False Null))
          script =
            [ CompletionResponse
                [CbToolUse (ToolCallId tid) (OpName "SESSION_MANAGE")
                   (object ["action" .= ("get" :: Text), "offset" .= (i :: Int)])]
                StopToolUse (Usage 0 0)
            | (tid, i) <- zip ["t1", "t2", "t3", "t4"] [1 ..]
            ] <>
            [ CompletionResponse [CbText "all done"] StopEnd (Usage 0 0) ]
          scriptRef = unsafePerformIO (newIORef script)
      freshTrack <- newRepeatTrack
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
            { aeProvider = SomeProvider (CapturingProvider (reqRef, scriptRef))
            , aeProviderLabel = "ollama"
            , aeModel = ModelId "m"
            , aeSystem = Nothing
            , aeRegistry = mkRegistry [spyOp]
            , aeTranscript = h
            , aeBackend = localBackend
            , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
            , aeCaps = caps
            , aeSession = either (error "sid") id (mkSessionId "s1")
            , aeMaxTurns = 8
            , aeChannel = "test"
            , aeMessageSource = Nothing
            , aeAutonomy = Full
            , aeApprovals = approvals
            , aeDebugRequestsPath = Nothing
            , aeDebugResponsePath = Nothing
            , aeOnEntry = pure ()
            , aeMaxModelRetries = 3
            , aeRetryBaseDelayMs = 1000
            , aeOnUserMessage = Nothing
            , aeOnStop = Nothing
            , aeStopFanoutDone = stopFanoutDoneRef
            , aeOnToolCall = \_ _ -> pure ()
            , aeOnTextDelta = Nothing
            , aeOnDemandSchemas = False
            , aeVccCompaction = Nothing
            , aeLogPath = Nothing
            , aeAbortFlag = testAbortFlag
            , aeRepeatTrack = freshTrack
            , aeToolTimeout = defaultToolTimeoutConfig
            , aeOutputLogDir = Nothing
            , aeOutputTransform = defaultTransform
            , aeStreamTimeout = defaultStreamTimeoutConfig
            }
      runTestApp (runTurn env "read the session")
      -- All four dispatched; no notes, no blocks.
      readIORef spyCount `shouldReturn` 4
      reqs <- readIORef reqRef
      length reqs `shouldBe` 5
      let results = lastRequestToolResults reqs
      results `shouldBe` replicate 4 (False, [TrpText "session data"])

    it "a spy SESSION_MANAGE with no repeat-scope op is untracked: four identical PING calls all dispatch" $ do
      -- Out-of-scope ops must see ZERO behavior change from the detector.
      approvals <- newApprovalCache
      spyCount <- newIORef (0 :: Int)
      reqRef <- newIORef ([] :: [CompletionRequest])
      let caps = def
          spyOp = TrustedOpcode (OpName "PING") Trusted "spy ping"
                      (object []) (object [])
                      (const (Right ())) False
                      (\_ _ -> do
                         liftIO (modifyIORef' spyCount (+ 1))
                         pure (OpResult [TrpText "pong"] False Null))
          script =
            [ CompletionResponse
                [CbToolUse (ToolCallId tid) (OpName "PING") (object [])]
                StopToolUse (Usage 0 0)
            | tid <- ["t1", "t2", "t3", "t4"]
            ] <>
            [ CompletionResponse [CbText "all done"] StopEnd (Usage 0 0) ]
          scriptRef = unsafePerformIO (newIORef script)
      freshTrack <- newRepeatTrack
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
            { aeProvider = SomeProvider (CapturingProvider (reqRef, scriptRef))
            , aeProviderLabel = "ollama"
            , aeModel = ModelId "m"
            , aeSystem = Nothing
            , aeRegistry = mkRegistry [spyOp]
            , aeTranscript = h
            , aeBackend = localBackend
            , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
            , aeCaps = caps
            , aeSession = either (error "sid") id (mkSessionId "s1")
            , aeMaxTurns = 8
            , aeChannel = "test"
            , aeMessageSource = Nothing
            , aeAutonomy = Full
            , aeApprovals = approvals
            , aeDebugRequestsPath = Nothing
            , aeDebugResponsePath = Nothing
            , aeOnEntry = pure ()
            , aeMaxModelRetries = 3
            , aeRetryBaseDelayMs = 1000
            , aeOnUserMessage = Nothing
            , aeOnStop = Nothing
            , aeStopFanoutDone = stopFanoutDoneRef
            , aeOnToolCall = \_ _ -> pure ()
            , aeOnTextDelta = Nothing
            , aeOnDemandSchemas = False
            , aeVccCompaction = Nothing
            , aeLogPath = Nothing
            , aeAbortFlag = testAbortFlag
            , aeRepeatTrack = freshTrack
            , aeToolTimeout = defaultToolTimeoutConfig
            , aeOutputLogDir = Nothing
            , aeOutputTransform = defaultTransform
            , aeStreamTimeout = defaultStreamTimeoutConfig
            }
      runTestApp (runTurn env "ping repeatedly")
      readIORef spyCount `shouldReturn` 4
      reqs <- readIORef reqRef
      let results = lastRequestToolResults reqs
      results `shouldBe` replicate 4 (False, [TrpText "pong"])

  -- ── Fallback XML tool call parser ────────────────────────────────
  describe "parseXmlToolCalls (fallback for GLM XML tool calls)" $ do
    it "extracts a tool call from a proper invoke block with name attribute" $ do
      let xml = T.pack "\60invoke name=\"FILE_READ\"\62\60arg_key\62path\60/arg_key\62\60arg_value\62some_file.hs\60/arg_value\62\60/invoke\62"
          evs = [StreamTextChunk xml, StreamDone StopEnd (Usage 1 2)]
          resp = aggregateStreamEvents evs (StreamOutcome StopEnd (Usage 1 2))
          blocks = rsContent resp
          -- Should contain a CbToolUse block with name=FILE_READ
          toolUses = [b | b <- blocks, case b of CbToolUse{} -> True; _ -> False]
      length toolUses `shouldBe` 1
      case toolUses of
        (CbToolUse _ (OpName n) _) : _ -> n `shouldBe` "FILE_READ"
        _ -> expectationFailure "expected a CbToolUse block"

    it "extracts path argument from invoke block params" $ do
      let xml = T.pack "\60invoke name=\"FILE_READ\"\62\60arg_key\62path\60/arg_key\62\60arg_value\62some_file.hs\60/arg_value\62\60/invoke\62"
          evs = [StreamTextChunk xml, StreamDone StopEnd (Usage 1 2)]
          resp = aggregateStreamEvents evs (StreamOutcome StopEnd (Usage 1 2))
      case [b | b <- rsContent resp, case b of CbToolUse{} -> True; _ -> False] of
        (CbToolUse _ _ args) : _ -> do
         case args of
           A.Object o ->
             case KeyMap.lookup (Key.fromText "path") o of
               Just (A.String p) -> p `shouldBe` "some_file.hs"
               other -> expectationFailure ("expected path=some_file.hs, got " <> show other)
           _ -> expectationFailure "expected Object args"
        _ -> expectationFailure "expected a CbToolUse block"

    it "returns empty text after extracting a tool call from invoke block" $ do
      let xml = T.pack "\60invoke name=\"FILE_READ\"\62\60arg_key\62path\60/arg_key\62\60arg_value\62some_file.hs\60/arg_value\62\60/invoke\62"
          evs = [StreamTextChunk xml, StreamDone StopEnd (Usage 1 2)]
          resp = aggregateStreamEvents evs (StreamOutcome StopEnd (Usage 1 2))
          texts = [t | CbText t <- rsContent resp]
      -- The invoke block is fully stripped; text should be empty
      texts `shouldBe` [""]

    it "preserves prose before and after an invoke block" $ do
      let xml = T.pack ("Reading file now. " ++ "\60invoke name=\"FILE_READ\"\62\60arg_key\62path\60/arg_key\62\60arg_value\62some_file.hs\60/arg_value\62\60/invoke\62" ++ " Done.")
          evs = [StreamTextChunk xml, StreamDone StopEnd (Usage 1 2)]
          resp = aggregateStreamEvents evs (StreamOutcome StopEnd (Usage 1 2))
          texts = [t | CbText t <- rsContent resp]
          tools = [b | b <- rsContent resp, case b of CbToolUse{} -> True; _ -> False]
      length tools `shouldBe` 1
      case texts of
        [t] -> do
          T.isPrefixOf "Reading file now." t `shouldBe` True
          T.isSuffixOf "Done." t `shouldBe` True
        _ -> expectationFailure ("expected one CbText block, got " <> show (length texts))


    it "tag character codes produce correct strings" $ do
      -- Verify that toEnum-based construction matches hex-escape strings
      let akOpenCode = T.pack [toEnum 60, toEnum 97, toEnum 114, toEnum 103, toEnum 95, toEnum 107, toEnum 101, toEnum 121, toEnum 62]
          akOpenLit = T.pack "\60arg_key\62"
      akOpenCode `shouldBe` akOpenLit
      let akCloseCode = T.pack [toEnum 60, toEnum 47, toEnum 97, toEnum 114, toEnum 103, toEnum 95, toEnum 107, toEnum 101, toEnum 121, toEnum 62]
          akCloseLit = T.pack "\60/arg_key\62"
      akCloseCode `shouldBe` akCloseLit
      let avOpenCode = T.pack [toEnum 60, toEnum 97, toEnum 114, toEnum 103, toEnum 95, toEnum 118, toEnum 97, toEnum 108, toEnum 117, toEnum 101, toEnum 62]
          avOpenLit = T.pack "\60arg_value\62"
      avOpenCode `shouldBe` avOpenLit
      let avCloseCode = T.pack [toEnum 60, toEnum 47, toEnum 97, toEnum 114, toEnum 103, toEnum 95, toEnum 118, toEnum 97, toEnum 108, toEnum 117, toEnum 101, toEnum 62]
          avCloseLit = T.pack "\60/arg_value\62"
      avCloseCode `shouldBe` avCloseLit

    it "findAllInvokeCalls directly extracts tool call from invoke block" $ do
      let xml = T.pack "\60invoke name=\"FILE_READ\"\62\60arg_key\62path\60/arg_key\62\60arg_value\62some_file.hs\60/arg_value\62\60/invoke\62"
          calls = findAllInvokeCalls 0 xml
      length calls `shouldBe` 1
      case calls of
        (CbToolUse _ (OpName n) args) : _ -> do
          n `shouldBe` "FILE_READ"
          case args of
            A.Object o -> case KeyMap.lookup (Key.fromText "path") o of
              Just (A.String p) -> p `shouldBe` "some_file.hs"
              _ -> expectationFailure "path not found in args"
            _ -> expectationFailure "args is not an Object"
        _ -> expectationFailure "no calls found"

    it "does NOT extract from invoke blocks without name attribute" $ do
      -- <invoke "FILE_READ"> without name= should be stripped, not parsed
      let xml = T.pack "\60invoke \"FILE_READ\"\62\60arg_key\62path\60/arg_key\62\60arg_value\62a.hs\60/arg_value\62\60/invoke\62"
          evs = [StreamTextChunk xml, StreamDone StopEnd (Usage 1 2)]
          resp = aggregateStreamEvents evs (StreamOutcome StopEnd (Usage 1 2))
          tools = [b | b <- rsContent resp, case b of CbToolUse{} -> True; _ -> False]
      tools `shouldBe` []

  -- ── Mid-turn sub-agent completion delivery ─────────────────────────────
  --
  -- A background sub-agent's completion is appended to
  -- @<sessionDir>/agent-completions.jsonl@ by the gateway. It used to be
  -- drained only at the START of a turn ('Seal.Core.TurnEngine.runTurnBody'),
  -- so a completion that arrived while a turn was already running had to
  -- wait for the next turn. When the parent is mid-turn for a long time
  -- (polling with a sleep, say) the model never learns its child finished
  -- and keeps waiting — the stranding in session 20261204-040229-700, and
  -- cause 1 in docs/plans/2026-10-22-subagent-completion-delivery-diagnosis.md.
  --
  -- The loop's drain point is the action 'runTurnWithCompletions' takes: the
  -- turn engine passes 'readAndClearCompletions', which returns the pending
  -- messages and empties the sidecar. The loop calls it before every model
  -- request, so a completion lands in the very next request of the turn
  -- that is already running.
  describe "mid-turn sub-agent completions" $ do

    it "a completion arriving mid-turn reaches the model in the next request" $ do
      approvals <- newApprovalCache
      seen <- newIORef ([] :: [[Message]])
      -- The completion arrives WHILE the tool call runs — the shape of the
      -- incident session, where the parent was inside a long `sleep` when
      -- its three reviewers finished. Nothing may be delivered mid-call
      -- (the turn is held by the opcode); it must arrive in the very next
      -- request of the SAME turn.
      pendingRef <- newIORef ([] :: [Message])
      let enqueueCompletion =
            writeIORef pendingRef [Message User [CbText "[subagent cto completed] status=CsCompleted"]]
          caps = def { ccSend = \_ -> pure () }
          stubOp = TrustedOpcode (OpName "PING") Trusted "p" (object []) (object [])
                     (const (Right ())) False
                    (\_ _ -> do
                       liftIO enqueueCompletion
                       pure (OpResult [TrpText "pong"] False Null))
          script =
            [ CompletionResponse
                [CbToolUse (ToolCallId "t1") (OpName "PING") (object [])]
                StopToolUse (Usage 0 0)
            , CompletionResponse [CbText "all done"] StopEnd (Usage 0 0)
            ]
      ref <- newIORef script
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
                  { aeProvider = SomeProvider (RecordingProvider (ref, seen))
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = mkRegistry [stubOp]
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing
                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                  , aeOnStop = Nothing
                  , aeStopFanoutDone = stopFanoutDoneRef
                  , aeOnToolCall = \_ _ -> pure ()
                  , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = Nothing
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      let drain = do
            cs <- readIORef pendingRef
            writeIORef pendingRef []
            pure cs
      runTestApp (runTurnWithCompletions env drain "hello" [])
      reqs <- readIORef seen
      -- The turn made two model requests: the first is what woke the loop,
      -- the second follows the tool result. The completion must be in the
      -- SECOND one — it arrived mid-turn and there is no third request.
      length reqs `shouldBe` 2
      case reqs of
        [firstReq, secondReq] -> do
          let textsOf = [ t | Message User blocks <- secondReq, CbText t <- blocks ]
              isCompletion t = "cto completed" `T.isInfixOf` t
          -- Not in the request already in flight when it arrived ...
          ([ t | Message User blocks <- firstReq, CbText t <- blocks ])
            `shouldSatisfy` not . any isCompletion
          -- ... and exactly once in the next.
          length (filter isCompletion textsOf) `shouldBe` 1
        other -> expectationFailure ("expected 2 requests, got " <> show (length other))
      -- The sidecar was drained: a third drain yields nothing.
      readIORef pendingRef `shouldReturn` []

    -- The turn engine already drains the sidecar once, at turn start, and
    -- records a durable @subagent-completion@ entry for what it finds. The
    -- loop's drain runs on the very first @go@ of the same turn, so the two
    -- must not both deliver the same completion.
    it "delivers a completion drained by the turn engine exactly once" $ do
      approvals <- newApprovalCache
      seen <- newIORef ([] :: [[Message]])
      pendingRef <- newIORef
        ([Message User [CbText "[subagent pm completed] status=CsCompleted"]] :: [Message])
      let caps = def { ccSend = \_ -> pure () }
          script = [ CompletionResponse [CbText "done"] StopEnd (Usage 0 0) ]
      ref <- newIORef script
      (h, _) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
                  { aeProvider = SomeProvider (RecordingProvider (ref, seen))
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "m"
                  , aeSystem = Nothing
                  , aeRegistry = mkRegistry []
                  , aeTranscript = h
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeCaps = caps
                  , aeSession = either (error "sid") id (mkSessionId "s1")
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                  , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing
                  , aeOnEntry = pure ()
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnUserMessage = Nothing
                  , aeOnStop = Nothing
                  , aeStopFanoutDone = stopFanoutDoneRef
                  , aeOnToolCall = \_ _ -> pure ()
                  , aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = Nothing
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
          drain = do
            cs <- readIORef pendingRef
            writeIORef pendingRef []
            pure cs
      runTestApp (runTurnWithCompletions env drain "hello" [])
      reqs <- readIORef seen
      case reqs of
        [r] ->
          length [ () | Message User blocks <- r
                       , CbText t <- blocks
                       , "pm completed" `T.isInfixOf` t ] `shouldBe` 1
        other -> expectationFailure ("expected 1 request, got " <> show (length other))

  describe "tool output logs" $ do
    it "writes a logged call to 000001.log and prepends the reference line" $
      withSystemTempDirectory "seal-output-log" $ \dir -> do
        approvals <- newApprovalCache
        let uio = mkRemoteUntrustedIOStub
              { uioShellExec = \_sink _ _ -> pure (Right "hello world") }
            caps = def
            wsRoot = WorkspaceRoot dir
            policy = SecurityPolicy AllowAll Full
            reg = mkRegistry [shellExecOp wsRoot policy []]
        ref <- newIORef
          [ CompletionResponse
              [CbToolUse (ToolCallId "t1") (OpName "SHELL_EXEC") (object ["command" .= ("echo hi" :: Text)])]
              StopToolUse (Usage 0 0)
          , CompletionResponse [CbText "done"] StopEnd (Usage 0 0)
          ]
        withIndexedTranscript dir $ \h -> do
          stopRef <- newIORef False
          let env = AgentEnv
                { aeProvider = SomeProvider (ScriptProvider ref)
                , aeProviderLabel = "ollama"
                , aeModel = ModelId "m"
                , aeSystem = Nothing
                , aeRegistry = reg
                , aeTranscript = h
                , aeBackend = localBackend
                , aeUIOEnv = mkTestUIOEnv uio stubCloneDeps
                , aeCaps = caps
                , aeSession = either (error "sid") id (mkSessionId "s1")
                , aeMaxTurns = 8
                , aeChannel = "test"
                , aeMessageSource = Nothing
                , aeAutonomy = Full
                , aeApprovals = approvals
                , aeDebugRequestsPath = Nothing
                , aeDebugResponsePath = Nothing
                , aeOnEntry = pure ()
                , aeMaxModelRetries = 3
                , aeRetryBaseDelayMs = 1000
                , aeOnUserMessage = Nothing
                , aeOnStop = Nothing
                , aeStopFanoutDone = stopRef
                , aeOnToolCall = \_ _ -> pure ()
                , aeOnTextDelta = Nothing
                , aeOnDemandSchemas = False
                , aeVccCompaction = Nothing
                , aeLogPath = Nothing
                , aeAbortFlag = testAbortFlag
                , aeRepeatTrack = testRepeatTrack
                , aeToolTimeout = defaultToolTimeoutConfig
                , aeOutputLogDir = Just (OutputLogDir (dir </> "tool-output"))
                , aeOutputTransform = defaultTransform
                , aeStreamTimeout = defaultStreamTimeoutConfig
                }
          runTestApp (runTurn env "run echo hi")
        readFile (dir </> "tool-output" </> "000001.log")
          `shouldReturn` "hello world"
        convBs <- BS8.readFile (dir </> "conversation.jsonl")
        let conv = readConversation convBs
            resultTexts = [ t | Message _ blocks <- conv
                         , CbToolResult _ parts _ <- blocks, TrpText t <- parts ]
        case resultTexts of
          (t : _) -> t `shouldBe` "[output \x2192 000001.log, 11 bytes]\nhello world"
          [] -> expectationFailure "expected a tool result carrying the reference line"

    it "keeps the whole output in the log while truncating the inline result" $
      withSystemTempDirectory "seal-output-log-big" $ \dir -> do
        approvals <- newApprovalCache
        let big = T.replicate 60000 "x"
            uio = mkRemoteUntrustedIOStub
              { uioShellExec = \_sink _ _ -> pure (Right big) }
            caps = def
            wsRoot = WorkspaceRoot dir
            policy = SecurityPolicy AllowAll Full
            reg = mkRegistry [shellExecOp wsRoot policy []]
        ref <- newIORef
          [ CompletionResponse
              [CbToolUse (ToolCallId "t1") (OpName "SHELL_EXEC") (object ["command" .= ("echo hi" :: Text)])]
              StopToolUse (Usage 0 0)
          , CompletionResponse [CbText "done"] StopEnd (Usage 0 0)
          ]
        withIndexedTranscript dir $ \h -> do
          stopRef <- newIORef False
          let env = AgentEnv
                { aeProvider = SomeProvider (ScriptProvider ref)
                , aeProviderLabel = "ollama"
                , aeModel = ModelId "m"
                , aeSystem = Nothing
                , aeRegistry = reg
                , aeTranscript = h
                , aeBackend = localBackend
                , aeUIOEnv = mkTestUIOEnv uio stubCloneDeps
                , aeCaps = caps
                , aeSession = either (error "sid") id (mkSessionId "s1")
                , aeMaxTurns = 8
                , aeChannel = "test"
                , aeMessageSource = Nothing
                , aeAutonomy = Full
                , aeApprovals = approvals
                , aeDebugRequestsPath = Nothing
                , aeDebugResponsePath = Nothing
                , aeOnEntry = pure ()
                , aeMaxModelRetries = 3
                , aeRetryBaseDelayMs = 1000
                , aeOnUserMessage = Nothing
                , aeOnStop = Nothing
                , aeStopFanoutDone = stopRef
                , aeOnToolCall = \_ _ -> pure ()
                , aeOnTextDelta = Nothing
                , aeOnDemandSchemas = False
                , aeVccCompaction = Nothing
                , aeLogPath = Nothing
                , aeAbortFlag = testAbortFlag
                , aeRepeatTrack = testRepeatTrack
                , aeToolTimeout = defaultToolTimeoutConfig
                , aeOutputLogDir = Just (OutputLogDir (dir </> "tool-output"))
                , aeOutputTransform = defaultTransform
                , aeStreamTimeout = defaultStreamTimeoutConfig
                }
          runTestApp (runTurn env "run echo hi")
        logged <- readFile (dir </> "tool-output" </> "000001.log")
        length logged `shouldBe` 60000
        convBs <- BS8.readFile (dir </> "conversation.jsonl")
        let conv = readConversation convBs
            resultTexts = [ t | Message _ blocks <- conv
                         , CbToolResult _ parts _ <- blocks, TrpText t <- parts ]
        case resultTexts of
          (t : _) -> do
            t `shouldSatisfy` ("[output \x2192 000001.log, 60000 bytes]" `T.isPrefixOf`)
            t `shouldSatisfy` ("output truncated" `T.isInfixOf`)
          [] -> expectationFailure "expected a tool result carrying the reference line"

-- | A Telegram 'MessageSource' for the requestMeta tests.
requestMetaSampleSource :: Maybe Text -> MessageSource
requestMetaSampleSource mUid =
  case mkConversationId "tg:12345" of
    Left _ -> error "requestMeta test: bad conversation id"
    Right cid ->
      case mkMessageSource cid Telegram
             (mUid >>= either (const Nothing) Just . mkUserId) mempty of
        Left _   -> error "requestMeta test: bad message source"
        Right ms -> ms
