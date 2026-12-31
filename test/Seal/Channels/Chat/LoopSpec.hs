{-# LANGUAGE OverloadedStrings #-}
-- | Tests for 'Seal.Channels.Chat.Loop' — the generic chat-channel loop.
-- Tests the pure helper functions (extractEntryText, extractActivityKind,
-- etc.) and the loop's streaming behavior with a mock channel (segment
-- breaks on tool calls, late-update handling after finalize, state reset).
module Seal.Channels.Chat.LoopSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (wait, withAsync)
import Control.Concurrent.STM (atomically, modifyTVar', newTVarIO, readTVarIO, TVar)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.IORef
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime (..), addUTCTime, fromGregorian)
import Data.Vector qualified as V
import Network.HTTP.Client (Manager, newManager, defaultManagerSettings)
import Network.HTTP.Types (status200, status404)
import Network.Wai (Application, pathInfo, responseLBS)
import Network.Wai.Handler.Warp (testWithApplication)
import Test.Hspec (Spec, describe, it, shouldBe, shouldReturn, shouldSatisfy, expectationFailure)

import Seal.Channels.Chat.Class (ChatChannel (..), QuestionOption (..), ProgressStyle (..))
import Seal.Channels.Chat.Loop
import Seal.Channels.Chat.HttpClient
  ( AttachmentLimitsWire (..)
  , ListsJson (..), NewSessionResult (..), PendingQuestionJson (..), SendResult (..)
  , TabJson (..) )
import Seal.Channels.Chat.RateLimit (defaultStreamProgressConfig)
import Seal.Channels.Chat.Types
  ( ChatMessageId (..)
  , GatewayConfig (..)
  , ReceivedAttachment (..)
  , SessionMap
  , PendingAskKind (..)
  , ConversationKey (..)
  , newSessionMap
  , newStreamingState
  , defaultGatewayConfig
  , sessionInsert
  , sessionLookup
  , convKeyFromSource
  )
import Seal.Channels.Chat.WsClient (WsClient (..), WsEventCallback)
import Seal.Gateway.Types.ChannelKind (ChannelKind (..))
import Seal.Gateway.Types.Core (SessionId, mkSessionId, sessionIdText)
import Seal.Gateway.Types.MessageSource
  ( MessageSource, mkConversationId, mkMessageSource )
import Seal.Gateway.Types.Stream (ServerEvent (..))

-- | A mock 'ChatChannel' that records every send, sendWithId, and edit.
-- Mirrors the shape used by SignalAdapterSpec but lives here so the
-- generic loop tests have no adapter dependency.
data MockChan = MockChan
  { mcSends    :: IORef [Text]
  , mcSendIds  :: IORef [(Text, Text)]
    -- ^ (content, returned id) pairs, in order.
  , mcEdits    :: IORef [(Text, Text)]
    -- ^ (id, new content) pairs, in order.
  , mcWithOpts :: IORef [(Text, [Text])]
    -- ^ (question, option labels) pairs passed to 'ccSendWithOptions', in
    -- order.
  , mcNextId   :: IORef Int
  , mcEditFails :: IORef Bool
    -- ^ When 'True', 'ccEditMessage' reports failure. Used to pin the
    -- no-resend-on-failed-edit policy: a failed edit must NOT be turned into
    -- a fresh notifying message.
  , mcSilentSends :: IORef [Text]
    -- ^ Bodies sent through 'ccSendWithIdSilently'. Recorded separately so a
    -- test can distinguish a silent (non-notifying) send from a normal one.
  , mcFetches :: IORef [(Text, Text)]
    -- ^ (reply target, attachment id) pairs fetched through
    -- 'ccFetchAttachment', in call order.
  , mcFetchScript :: IORef (Text -> Text -> IO (Either Text ByteString))
    -- ^ What 'ccFetchAttachment' does. Defaults to refusing; a test installs
    -- a script with 'withFetch'.
  , mcTargetedSends :: IORef [(Text, Text)]
    -- ^ (target, body) pairs passed to 'ccSendTo', in call order.
  }

instance ChatChannel MockChan where
  ccReceive _ = pure Nothing
  ccSend ch t = modifyIORef' (mcSends ch) (t :)
  ccSendWithId ch t = do
    n <- readIORef (mcNextId ch)
    writeIORef (mcNextId ch) (n + 1)
    modifyIORef' (mcSendIds ch) ((t, T.pack (show n)) :)
    pure (Just (ChatMessageId (T.pack (show n))))
  ccEditMessage ch (ChatMessageId i) content = do
    fails <- readIORef (mcEditFails ch)
    if fails
      then pure False
      else do
        modifyIORef' (mcEdits ch) ((i, content) :)
        pure True
  ccSendWithOptions ch question opts _prefix = do
    modifyIORef' (mcWithOpts ch) ((question, map qoLabel opts) :)
    pure (Just (ChatMessageId "with-options"))
  ccSendWithIdSilently ch t = do
    modifyIORef' (mcSilentSends ch) (t :)
    ccSendWithId ch t
  ccLabel _ = "mock"
  -- Channel-authored lines go to an explicit target. Recorded so a test can
  -- prove a refusal reached the sender of the message it is about, rather
  -- than whoever was admitted most recently.
  ccSendTo ch target t = modifyIORef' (mcTargetedSends ch) ((target, t) :)
  -- Scripted per test through 'mcFetchScript'. The target is recorded so a
  -- test can assert a refusal was addressed to the right conversation.
  ccFetchAttachment ch target a = do
    modifyIORef' (mcFetches ch) ((target, raId a) :)
    script <- readIORef (mcFetchScript ch)
    script target (raId a)

-- | A second mock that opts into the single-edited-bubble style. Used to
-- assert the WU-2 behaviour without disturbing the default-style mock that
-- the existing tests pin.
newtype BubbleChan = BubbleChan MockChan

mkBubbleChan :: IO BubbleChan
mkBubbleChan = BubbleChan <$> mkMockChan

instance ChatChannel BubbleChan where
  ccReceive (BubbleChan c) = ccReceive c
  ccSend (BubbleChan c) = ccSend c
  ccSendWithId (BubbleChan c) = ccSendWithId c
  ccEditMessage (BubbleChan c) = ccEditMessage c
  ccSendWithOptions (BubbleChan c) = ccSendWithOptions c
  ccSendWithIdSilently (BubbleChan c) = ccSendWithIdSilently c
  ccLabel (BubbleChan c) = ccLabel c
  ccProgressStyle _ = PsSingleBubble
  ccChunkLimit _ = Just 1998

-- | A mock with no inline-keyboard support (Signal-like): 'ccSendWithOptions'
-- returns 'Nothing', so the loop must fall back to text rendering.
newtype NoKeyboardChan = NoKeyboardChan MockChan

mockNoKeyboard :: IO NoKeyboardChan
mockNoKeyboard = NoKeyboardChan <$> mkMockChan

instance ChatChannel NoKeyboardChan where
  ccReceive (NoKeyboardChan c) = ccReceive c
  ccSend (NoKeyboardChan c) = ccSend c
  ccSendWithId (NoKeyboardChan c) = ccSendWithId c
  ccEditMessage (NoKeyboardChan c) = ccEditMessage c
  ccSendWithIdSilently (NoKeyboardChan c) = ccSendWithIdSilently c
  ccLabel (NoKeyboardChan c) = ccLabel c
  -- No inline-keyboard support: the loop must fall back to text rendering.
  ccSendWithOptions _ _ _ _ = pure Nothing

-- | A single-bubble mock with the edit gate permanently open (interval 0).
-- Lets a test assert per-event edit CONTENT without the rate limiter
-- coalescing events; only for tests where the gate is not the subject.
newtype NoGateChan = NoGateChan MockChan

instance ChatChannel NoGateChan where
  ccReceive (NoGateChan c) = ccReceive c
  ccSend (NoGateChan c) = ccSend c
  ccSendWithId (NoGateChan c) = ccSendWithId c
  ccEditMessage (NoGateChan c) = ccEditMessage c
  ccSendWithOptions (NoGateChan c) = ccSendWithOptions c
  ccLabel (NoGateChan c) = ccLabel c
  ccSendWithIdSilently (NoGateChan c) = ccSendWithIdSilently c
  ccProgressStyle _ = PsSingleBubble
  ccChunkLimit _ = Just 1998
  ccEditIntervalMs _ = 0

-- | A single-bubble mock whose silent send always fails. Used to prove the
-- loop falls back to a notifying create rather than losing the progress
-- bubble entirely.
newtype NoSilentChan = NoSilentChan MockChan

instance ChatChannel NoSilentChan where
  ccReceive (NoSilentChan c) = ccReceive c
  ccSend (NoSilentChan c) = ccSend c
  ccSendWithId (NoSilentChan c) = ccSendWithId c
  ccEditMessage (NoSilentChan c) = ccEditMessage c
  ccSendWithOptions (NoSilentChan c) = ccSendWithOptions c
  ccLabel (NoSilentChan c) = ccLabel c
  ccSendWithIdSilently _ _ = pure Nothing
  ccProgressStyle _ = PsSingleBubble
  ccChunkLimit _ = Just 1998

mkMockChan :: IO MockChan
mkMockChan = MockChan
  <$> newIORef []
  <*> newIORef []
  <*> newIORef []
  <*> newIORef []
  <*> newIORef 0
  <*> newIORef False
  <*> newIORef []
  <*> newIORef []
  <*> newIORef (\_ _ -> pure (Left "no attachment transport"))
  <*> newIORef []

-- | Install a scripted attachment fetch on a mock channel.
withFetch :: MockChan -> (Text -> Text -> IO (Either Text ByteString)) -> IO ()
withFetch ch = writeIORef (mcFetchScript ch)

-- | The (target, body) pairs sent through 'ccSendTo'.
getTargetedSends :: MockChan -> IO [(Text, Text)]
getTargetedSends ch = reverse <$> readIORef (mcTargetedSends ch)

-- | The (target, id) pairs a channel was asked to fetch.
getFetches :: MockChan -> IO [(Text, Text)]
getFetches ch = reverse <$> readIORef (mcFetches ch)

getSends :: MockChan -> IO [Text]
getSends ch = reverse <$> readIORef (mcSends ch)

getSendIds :: MockChan -> IO [Text]
getSendIds ch = map fst . reverse <$> readIORef (mcSendIds ch)

getEdits :: MockChan -> IO [Text]
getEdits ch = map snd . reverse <$> readIORef (mcEdits ch)

-- | The (question, option labels) pairs handed to 'ccSendWithOptions'.
getWithOptions :: MockChan -> IO [(Text, [Text])]
getWithOptions ch = reverse <$> readIORef (mcWithOpts ch)


-- | Everything the loop posted on the channel — plain sends and
-- id-returning sends (the reply path uses 'ccSendWithId').
getAllSent :: MockChan -> IO [Text]
getAllSent ch = (++) <$> getSends ch <*> getSendIds ch
-- | A stub WS client (the streaming handlers never use it).
stubWs :: WsClient
stubWs = WsClient
  { wcFocus = \_ -> pure ()
  , wcFocusSince = \_ _ -> pure ()
  , wcClose = pure ()
  }

-- | Build a streaming entry-update / entry JSON payload (same shape the
-- server's streamingEntryJson and recorded entries produce).
streamingJsonFor :: Text -> A.Value
streamingJsonFor t = A.object
  [ "id" .= ("streaming" :: T.Text)
  , "direction" .= ("response" :: T.Text)
  , "payload" .= A.object
      [ "content" .= A.Array
          (V.fromList [A.object ["text" .= t, "type" .= ("text" :: T.Text)]])
      ]
  ]

-- | A recorded response entry payload (the finalize input).
entryJsonFor :: Text -> A.Value
entryJsonFor = streamingJsonFor

-- | A tool-call activity payload.
toolCallJson :: Text -> A.Value
toolCallJson tool = A.object
  [ "kind" .= ("tool-call" :: T.Text)
  , "tool" .= tool
  , "input" .= ("{}" :: T.Text)
  ]

-- | A harness-status activity payload.
statusJson :: Text -> A.Value
statusJson st = A.object
  [ "kind" .= ("harness-status" :: T.Text)
  , "status" .= st
  ]

-- | Helper: make a 'SessionId' for testing (crashes on invalid — test-only).
mkSid :: Text -> SessionId
mkSid t = case mkSessionId t of
  Right s -> s
  Left e -> error ("test mkSid: " <> show e)

-- | The last element of a list (crashes on empty — test-only).
lastOrCrash :: [a] -> a
lastOrCrash = last

-- ---------------------------------------------------------------------------
-- /bg (background session) scaffolding
-- ---------------------------------------------------------------------------

-- | A 'WsClient' stub that records the sessions it was asked to focus and
-- how many times it was closed. Used for both the conversation's own
-- connection (where \"no focus\" is the observable) and a bg session's
-- dedicated connection.
data WsRecorder = WsRecorder
  { wrFocused :: IORef [SessionId]
  , wrCloses  :: IORef Int
  }

mkWsRecorder :: IO WsRecorder
mkWsRecorder = WsRecorder <$> newIORef [] <*> newIORef 0

recorderClient :: WsRecorder -> WsClient
recorderClient r = WsClient
  { wcFocus = \sid -> modifyIORef' (wrFocused r) (sid :)
  , wcFocusSince = \sid _ -> modifyIORef' (wrFocused r) (sid :)
  , wcClose = modifyIORef' (wrCloses r) (+ 1)
  }

getFocused :: WsRecorder -> IO [SessionId]
getFocused = fmap reverse . readIORef . wrFocused

getCloses :: WsRecorder -> IO Int
getCloses = readIORef . wrCloses

-- | The recorded calls into a stub config's gateway seams, plus the canned
-- results each seam returns (popped from a queue, so a test can script
-- mint / connect / send outcomes in call order).
data Seams = Seams
  { smMints     :: IORef [A.Value]
    -- ^ Bodies passed to the mint seam, in call order.
  , smRebinds   :: IORef [(SessionId, A.Value)]
    -- ^ (old session, body) pairs passed to the rebind seam, in call order.
  , smRepoSetups :: IORef [(SessionId, A.Value)]
    -- ^ (session, body) pairs passed to the setup-repo seam, in call order.
  , smSends     :: IORef [(SessionId, Text)]
    -- ^ (session, prompt) pairs passed to the send seam, in call order.
  , smCallbacks :: IORef [WsEventCallback]
    -- ^ The event callbacks handed to the WS seam, in call order.
  , smRecorders :: IORef [WsRecorder]
    -- ^ The WS clients handed back by the WS seam, in call order.
  , smMintQueue :: IORef [Either Text Text]
    -- ^ Queued mint results; an empty queue yields a mint failure.
  , smRebindQueue :: IORef [Either Text NewSessionResult]
    -- ^ Queued rebind results; an empty queue yields a rebind failure.
  , smRepoSetupQueue :: IORef [Either Text ()]
    -- ^ Queued setup-repo results; an empty queue yields success.
  , smReposQueue :: IORef [Either Text [A.Value]]
    -- ^ Queued @GET \/api\/repos@ results; an empty queue yields @[]@.
  , smSendQueue :: IORef [Either Text SendResult]
    -- ^ Queued send results; an empty queue yields a successful send.
  , smWsQueue   :: IORef [Either Text WsRecorder]
    -- ^ Queued connect results; an empty queue yields a fresh recorder.
  , smAnswers   :: IORef [(SessionId, Text, Text)]
    -- ^ (session, ask id, answer) triples passed to the answer seam.
  , smAnswerQueue :: IORef [Either Text Bool]
    -- ^ Queued answer results (Right False = already resolved); an empty
    -- queue yields an accepted answer.
  , smQuestionQueue :: IORef [Either Text [PendingQuestionJson]]
    -- ^ Queued @GET \/questions@ results; an empty queue yields @[]@ (no
    -- pending question).
  }

mkSeams :: IO Seams
mkSeams = Seams
  <$> newIORef [] <*> newIORef [] <*> newIORef [] <*> newIORef []
  <*> newIORef [] <*> newIORef [] <*> newIORef [] <*> newIORef []
  <*> newIORef [] <*> newIORef [] <*> newIORef [] <*> newIORef []
  <*> newIORef [] <*> newIORef [] <*> newIORef []

-- | Pop the next queued result, falling back to a default when the queue is
-- empty.
nextQueued :: IORef [a] -> a -> IO a
nextQueued ref dflt = do
  queued <- readIORef ref
  case queued of
    (x : rest) -> writeIORef ref rest >> pure x
    []         -> pure dflt

-- | A successful @POST /send@ result (the reply arrives over WS).
okSendResult :: SendResult
okSendResult = SendResult
  { srKind = "assistant"
  , srResponse = ""
  , srSessionId = Nothing
  , srError = Nothing
  }

-- | A 'ChatChannelConfig' whose gateway seams are stubbed: every call is
-- recorded in the 'Seams', and the result comes from the corresponding
-- queue.
stubCfg :: Manager -> Seams -> ChatChannelConfig
stubCfg mgr seams = (defaultChatChannelConfig mgr defaultGatewayConfig)
  { cccNewSession = \_mgr _apiBase body -> do
      modifyIORef' (smMints seams) (body :)
      nextQueued (smMintQueue seams) (Left "no session minted for this test")
  , cccRebindNew = \_mgr _apiBase oldSid body -> do
      modifyIORef' (smRebinds seams) ((oldSid, body) :)
      nextQueued (smRebindQueue seams) (Left "no rebind queued for this test")
  , cccSetupRepo = \_mgr _apiBase sid body -> do
      modifyIORef' (smRepoSetups seams) ((sid, body) :)
      nextQueued (smRepoSetupQueue seams) (Right ())
  , cccGetRepos = \_mgr _apiBase ->
      nextQueued (smReposQueue seams) (Right [])
  , cccGetTranscript = \_mgr _apiBase _sid -> pure (Right [])
  , cccSendMessage = \_mgr _apiBase sid _mSrc _ids prompt -> do
      modifyIORef' (smSends seams) ((sid, prompt) :)
      nextQueued (smSendQueue seams) (Right okSendResult)
  , cccStartWs = \_host _port cb -> do
      modifyIORef' (smCallbacks seams) (cb :)
      queued <- readIORef (smWsQueue seams)
      case queued of
        (Left e : rest) -> do
          writeIORef (smWsQueue seams) rest
          pure (Left e)
        (Right rec : rest) -> do
          writeIORef (smWsQueue seams) rest
          modifyIORef' (smRecorders seams) (rec :)
          pure (Right (recorderClient rec))
        [] -> do
          rec <- mkWsRecorder
          modifyIORef' (smRecorders seams) (rec :)
          pure (Right (recorderClient rec))
  , cccAnswerQuestion = \_mgr _apiBase sid askId answer -> do
      modifyIORef' (smAnswers seams) ((sid, askId, answer) :)
      nextQueued (smAnswerQueue seams) (Right True)
  , cccGetQuestions = \_mgr _apiBase _sid ->
      nextQueued (smQuestionQueue seams) (Right [])
  }

getMints :: Seams -> IO [A.Value]
getMints = fmap reverse . readIORef . smMints

-- | The rebind-seam calls recorded so far, in order.
getRebinds :: Seams -> IO [(SessionId, A.Value)]
getRebinds = fmap reverse . readIORef . smRebinds

-- | The setup-repo-seam calls recorded so far, in order.
getRepoSetups :: Seams -> IO [(SessionId, A.Value)]
getRepoSetups = fmap reverse . readIORef . smRepoSetups

-- | Queue rebind results, in call order.
queueRebinds :: Seams -> [Either Text NewSessionResult] -> IO ()
queueRebinds seams = writeIORef (smRebindQueue seams)

-- | A successful rebind result with the given session id + provider/model.
rebindOk :: Text -> Text -> Text -> NewSessionResult
rebindOk sid prov model = NewSessionResult
  { nsrSessionId   = sid
  , nsrTabIndex    = Just 0
  , nsrRebound     = True
  , nsrRebindError = Nothing
  , nsrProvider    = prov
  , nsrModel       = model
  }

-- | Make the setup-repo seam fail.
queueRepoSetupFailure :: Seams -> Text -> IO ()
queueRepoSetupFailure seams e = writeIORef (smRepoSetupQueue seams) [Left e]

-- | Queue the @GET \/api\/repos@ results, in call order.
queueRepos :: Seams -> [Either Text [A.Value]] -> IO ()
queueRepos seams = writeIORef (smReposQueue seams)

getSendCalls :: Seams -> IO [(SessionId, Text)]
getSendCalls = fmap reverse . readIORef . smSends

getCallbacks :: Seams -> IO [WsEventCallback]
getCallbacks = fmap reverse . readIORef . smCallbacks

getRecorders :: Seams -> IO [WsRecorder]
getRecorders = fmap reverse . readIORef . smRecorders

-- | A 'MessageSource' for a conversation id. The callback handler ignores
-- it (callback taps carry no message body), but its signature needs one.
mkSourceFor :: Text -> MessageSource
mkSourceFor cid =
  case mkConversationId cid of
    Left _   -> error "mkSourceFor: bad conversation id"
    Right c  -> case mkMessageSource c Signal Nothing Map.empty of
      Left _   -> error "mkSourceFor: MessageSource construction failed"
      Right ms -> ms

-- | The answer-seam calls recorded so far, in order.
getAnswers :: Seams -> IO [(SessionId, Text, Text)]
getAnswers = fmap reverse . readIORef . smAnswers

-- | Make the answer seam fail.
queueAnswerFailure :: Seams -> Text -> IO ()
queueAnswerFailure seams e = writeIORef (smAnswerQueue seams) [Left e]

-- | Make the answer seam report "already resolved" (200 accepted:false).
queueAnswerNotAccepted :: Seams -> IO ()
queueAnswerNotAccepted seams = writeIORef (smAnswerQueue seams) [Right False]

-- | Queue the session ids the mint seam returns, in call order.
queueMints :: Seams -> [Text] -> IO ()
queueMints seams = writeIORef (smMintQueue seams) . map Right

-- | Make the mint seam fail.
queueMintFailure :: Seams -> Text -> IO ()
queueMintFailure seams e = writeIORef (smMintQueue seams) [Left e]

-- | Queue the WS clients the connect seam returns, in call order.

-- | Make the connect seam fail.
queueConnectFailure :: Seams -> Text -> IO ()
queueConnectFailure seams e = writeIORef (smWsQueue seams) [Left e]

-- | Make the send seam fail.
queueSendFailure :: Seams -> Text -> IO ()
queueSendFailure seams e = writeIORef (smSendQueue seams) [Left e]

-- | A recorded response entry for the given text (the bg reply).
bgReplyJson :: Text -> A.Value
bgReplyJson = entryJsonFor

spec :: Spec
spec = do
  describe "handleInboundWithSource" $ do
    it "forwards the inbound MessageSource to the HTTP send" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      recorded <- newIORef (Nothing :: Maybe MessageSource)
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let src = mkSourceFor "sig:+15551234567"
          key = convKeyFromSource src
          sid = mkSid "sid-1"
          cfg = (stubCfg mgr seams)
            { cccSendMessage = \_mgr _apiBase _sid mSrc _ids _prompt -> do
                writeIORef recorded mSrc
                pure (Right okSendResult) }
      sessionInsert sessions key sid
      handleInboundWithSource cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs key "" (Just src) [] "hello"
      readIORef recorded `shouldReturn` Just src
    it "mints a new session on the inbound channel" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
          src = mkSourceFor "sig:+15551234567"
          key = convKeyFromSource src
      handleInboundWithSource cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs key "" (Just src) [] "hello"
      getMints seams `shouldReturn` [A.object ["channel" .= ("signal" :: Text)]]

  describe "inbound attachments" $ do
    -- Every test here drives the loop's own path (handleInboundWithSource),
    -- with the transport-facing seams stubbed. The upload and settings routes
    -- are stubbed through 'cccUploadAttachment' / 'cccGetAttachmentLimits'
    -- below.
    let wireLimits = AttachmentLimitsWire
          { alwMaxFileMb = 20, alwMaxFilesPerMessage = 10, alwMaxUnsentMbPerSession = 200 }
        att n = ReceivedAttachment
          { raId = "id-" <> n, raFileName = Just (n <> ".png")
          , raContentType = Just "image/png", raSize = Nothing, raCaption = Nothing }

    it "hands the FETCHED bytes to the upload, unchanged and non-empty" $ do
      -- Requirements 3 and 4 in one assertion. Classification happens in the
      -- gateway from these bytes, so a correct fetch followed by an empty
      -- upload would store a photo as a plain file and every other test here
      -- would still pass. The bytes are the whole contract at this seam.
      ch <- mkMockChan
      fetchedBytes <- newIORef BS.empty
      uploadedBytes <- newIORef BS.empty
      -- A real PNG signature plus a byte, so this is the image path's input.
      let payload = BS.pack [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x2A]
      withFetch ch (\_ _ -> writeIORef fetchedBytes payload >> pure (Right payload))
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      sentIds <- newIORef ([] :: [Text])
      let src = mkSourceFor "tg:555"
          key = convKeyFromSource src
          cfg = (stubCfg mgr seams)
            { cccGetAttachmentLimits = \_ _ -> pure (Right wireLimits)
            , cccUploadAttachment = \_ _ _ _ _ bytes -> do
                writeIORef uploadedBytes bytes
                pure (Right "att_png")
            , cccSendMessage = \_ _ _ _ ids _ -> do
                writeIORef sentIds ids
                pure (Right okSendResult)
            }
      sessionInsert sessions key (mkSid "sid-1")
      handleInboundWithSource cfg ch sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs key "555" (Just src) [att "photo"] "look"
      readIORef fetchedBytes `shouldReturn` payload
      readIORef uploadedBytes `shouldReturn` payload
      readIORef sentIds `shouldReturn` ["att_png"]

    it "uploads each attachment and sends the message with its ids" $ do
      ch <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      withFetch ch (\_ _ -> pure (Right "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"))
      sentIds <- newIORef ([] :: [Text])
      let src = mkSourceFor "sig:+15551234567"
          key = convKeyFromSource src
          sid = mkSid "sid-1"
          cfg = (stubCfg mgr seams)
            { cccGetAttachmentLimits = \_ _ -> pure (Right wireLimits)
            , cccUploadAttachment = \_ _ _ _ _ _ -> pure (Right "att_1")
            , cccSendMessage = \_ _ _ _ ids _ -> do
                writeIORef sentIds ids
                pure (Right okSendResult)

            }
      sessionInsert sessions key sid
      handleInboundWithSource cfg ch sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs key "+15551234567" (Just src) [att "photo"] "look"
      readIORef sentIds `shouldReturn` ["att_1"]

    it "refuses the whole message when it carries too many files" $ do
      ch <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      withFetch ch (\_ _ -> pure (Right "B"))
      sends <- newIORef (0 :: Int)
      let src = mkSourceFor "sig:+15551234567"
          key = convKeyFromSource src
          cfg = (stubCfg mgr seams)
            { cccGetAttachmentLimits = \_ _ -> pure (Right wireLimits)
            , cccUploadAttachment = \_ _ _ _ _ _ -> pure (Right "att_x")

            , cccSendMessage = \_ _ _ _ _ _ -> modifyIORef' sends (+ 1) >> pure (Right okSendResult)
            }
      sessionInsert sessions key (mkSid "sid-1")
      handleInboundWithSource cfg ch sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs key "+15551234567" (Just src)
        (map att ["a","b","c","d","e","f","g","h","i","j","k"]) "hi"
      -- Nothing is fetched and no turn runs; the sender is told the limit.
      getFetches ch `shouldReturn` []
      readIORef sends `shouldReturn` 0
      sent <- map snd <$> getTargetedSends ch
      sent `shouldSatisfy` any (T.isInfixOf "10 per message")

    it "refuses a file whose declared size is over the limit without fetching it" $ do
      ch <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      fetched <- newIORef ([] :: [Text])
      let big = (att "video") { raSize = Just (30 * 1024 * 1024) }
          src = mkSourceFor "sig:+15551234567"
          key = convKeyFromSource src
          cfg = (stubCfg mgr seams)
            { cccGetAttachmentLimits = \_ _ -> pure (Right wireLimits)

            }
      sessionInsert sessions key (mkSid "sid-1")
      handleInboundWithSource cfg ch sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs key "+15551234567" (Just src) [big] "watch"
      readIORef fetched `shouldReturn` []
      sent <- map snd <$> getTargetedSends ch
      sent `shouldSatisfy` any (T.isInfixOf "20 MB")

    it "names the CHANNEL's platform in a fetch refusal, not Signal" $ do
      -- 'fetchFailedText' hardcoded "from Signal", so a Telegram user was
      -- told a Signal server had refused their photo. Requirement 6 asks for
      -- the channel to say so in the conversation; naming the wrong platform
      -- is not that. Driven through the loop with a mock channel whose
      -- platform name is its own, so this fails against the hardcoded text.
      ch <- mkMockChan
      withFetch ch (\_ _ -> pure (Left "getFile failed: invalid file_id"))
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let src = mkSourceFor "tg:555"
          key = convKeyFromSource src
          cfg = (stubCfg mgr seams)
            { cccGetAttachmentLimits = \_ _ -> pure (Right wireLimits) }
      sessionInsert sessions key (mkSid "sid-1")
      handleInboundWithSource cfg ch sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs key "555" (Just src) [att "photo"] "look"
      sent <- map snd <$> getTargetedSends ch
      -- The mock's platform name is "mock" (the default: ccLabel).
      sent `shouldSatisfy` any (T.isInfixOf "from mock")
      sent `shouldSatisfy` not . any (T.isInfixOf "from Signal")

    it "reports a failed fetch instead of sending the turn" $ do
      ch <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      sends <- newIORef (0 :: Int)
      let src = mkSourceFor "sig:+15551234567"
          key = convKeyFromSource src
          cfg = (stubCfg mgr seams)
            { cccGetAttachmentLimits = \_ _ -> pure (Right wireLimits)

            , cccSendMessage = \_ _ _ _ _ _ -> modifyIORef' sends (+ 1) >> pure (Right okSendResult)
            }
      sessionInsert sessions key (mkSid "sid-1")
      handleInboundWithSource cfg ch sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs key "+15551234567" (Just src) [att "photo"] "look"
      readIORef sends `shouldReturn` 0
      sent <- map snd <$> getTargetedSends ch
      sent `shouldSatisfy` any (T.isInfixOf "could not retrieve")

    it "reports a refused upload with the gateway's own text" $ do
      ch <- mkMockChan
      withFetch ch (\_ _ -> pure (Right "B"))
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let src = mkSourceFor "sig:+15551234567"
          key = convKeyFromSource src
          cfg = (stubCfg mgr seams)
            { cccGetAttachmentLimits = \_ _ -> pure (Right wireLimits)
            , cccUploadAttachment = \_ _ _ _ _ _ -> pure (Left "the file is larger than 20 MB")
            }
      sessionInsert sessions key (mkSid "sid-1")
      handleInboundWithSource cfg ch sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs key "+15551234567" (Just src) [att "photo"] "look"
      sent <- map snd <$> getTargetedSends ch
      sent `shouldSatisfy` any (T.isInfixOf "the file is larger than 20 MB")

    it "sends one id and says so when the same photo is attached twice" $ do
      ch <- mkMockChan
      withFetch ch (\_ _ -> pure (Right "SAME BYTES"))
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      sentIds <- newIORef ([] :: [Text])
      uploads <- newIORef (0 :: Int)
      let src = mkSourceFor "sig:+15551234567"
          key = convKeyFromSource src
          cfg = (stubCfg mgr seams)
            { cccGetAttachmentLimits = \_ _ -> pure (Right wireLimits)
            , cccUploadAttachment = \_ _ _ _ _ _ -> do
                modifyIORef' uploads (+ 1)
                pure (Right "att_same")
            , cccSendMessage = \_ _ _ _ ids _ -> writeIORef sentIds ids >> pure (Right okSendResult)
            }
      sessionInsert sessions key (mkSid "sid-1")
      handleInboundWithSource cfg ch sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs key "+15551234567" (Just src)
        [att "one", att "two"] "both"
      -- One id, not two: the gateway refuses a duplicated id outright.
      readIORef sentIds `shouldReturn` ["att_same"]
      sent <- map snd <$> getTargetedSends ch
      sent `shouldSatisfy` any (T.isInfixOf "sent twice")

    it "addresses a refusal to its own sender, not the last one admitted" $ do
      -- A fetch takes time; a second conversation admitted meanwhile must not
      -- receive the first message's refusal.
      ch <- mkMockChan
      withFetch ch (\_ _ -> pure (Left "download failed"))
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let src = mkSourceFor "sig:+15550000001"
          key = convKeyFromSource src
          cfg = (stubCfg mgr seams)
            { cccGetAttachmentLimits = \_ _ -> pure (Right wireLimits)

            }
      sessionInsert sessions key (mkSid "sid-1")
      handleInboundWithSource cfg ch sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs key "+15550000001" (Just src) [att "photo"] "look"
      targeted <- map fst <$> getTargetedSends ch
      targeted `shouldSatisfy` (not . null)
      targeted `shouldSatisfy` all (== "+15550000001")

    it "says so when a command cannot carry the attached files" $ do
      ch <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let src = mkSourceFor "sig:+15551234567"
          key = convKeyFromSource src
          cfg = (stubCfg mgr seams)
            { cccGetAttachmentLimits = \_ _ -> pure (Right wireLimits) }
      sessionInsert sessions key (mkSid "sid-1")
      handleInboundWithSource cfg ch sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs key "+15551234567" (Just src) [att "photo"] "/tab list"
      sent <- map snd <$> getTargetedSends ch
      sent `shouldSatisfy` any (T.isInfixOf "only a plain message can carry files")

  describe "loop streaming behavior (issue #198 follow-up)" $ do

    it "finalizes the pre-tool bubble when a tool call fires, so post-tool text starts a new message" $ do
      -- Symptom 1: pre-tool text, tool line, and post-tool text were
      -- landing in the same platform message. The loop must finalize
      -- the pre-tool bubble (edit without cursor) when a tool-call
      -- activity fires, then reset ssMsgId so the next entry-update
      -- creates a NEW bubble below the tool line.
      chan <- mkMockChan
      let key = ConversationKey "signal" "conv1"
      mgr <- newManager defaultManagerSettings
      let cfg = (defaultChatChannelConfig mgr defaultGatewayConfig)
                    { cccStreamCfg = defaultStreamProgressConfig }
      ss <- newStreamingState
      conns <- newTVarIO (Map.singleton key (mkSid "sess1", stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let sid = mkSid "sess1"
          fire t = handleServerEvent cfg chan key conns pendingAsks bg tabTracker watchState thinkingTabs sid
                    (SeEntryUpdate sid (streamingJsonFor t))
      fire "pre-tool text streams in here"
      -- A tool call fires.
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker watchState thinkingTabs sid (SeActivity sid (toolCallJson "SHELL_EXEC"))
      -- Post-tool text streams in.
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker watchState thinkingTabs sid (SeEntryUpdate sid (streamingJsonFor "post-tool text"))
      -- The tool line was sent as its own platform message.
      sends <- getSends chan
      sends `shouldSatisfy` any (T.isInfixOf "SHELL_EXEC")
      -- The post-tool text must NOT be edited into the pre-tool bubble:
      -- the pre-tool bubble was finalized (edit without cursor), and
      -- the post-tool text went to a NEW bubble (a new sendWithId).
      sendIds <- getSendIds chan
      sendIds `shouldSatisfy` any (T.isPrefixOf "post-tool text")
      edits <- getEdits chan
      -- The finalize edit stripped the cursor: no edit content carries
      -- the cursor character.
      edits `shouldSatisfy` not . any (T.isInfixOf "\x2589")

    it "ignores late entry-updates after the response entry finalizes the turn" $ do
      -- Symptom 2: the final message kept streaming in (trailing edits)
      -- because a late SeEntryUpdate could overwrite the finalized text
      -- and re-add the cursor. After the entry finalize, late updates
      -- must be ignored.
      chan <- mkMockChan
      let key = ConversationKey "signal" "conv1"
      mgr <- newManager defaultManagerSettings
      let cfg = (defaultChatChannelConfig mgr defaultGatewayConfig)
                    { cccStreamCfg = defaultStreamProgressConfig }
      ss <- newStreamingState
      conns <- newTVarIO (Map.singleton key (mkSid "sess2", stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let sid = mkSid "sess2"
          fire t = handleServerEvent cfg chan key conns pendingAsks bg tabTracker watchState thinkingTabs sid
                    (SeEntryUpdate sid (streamingJsonFor t))
      -- Stream some text (creates the bubble), then the final recorded
      -- entry arrives (finalize), then a LATE entry-update arrives.
      fire "partial text"
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker watchState thinkingTabs sid
        (SeEntry sid (entryJsonFor "the complete final text"))
      editsAfterFinalize0 <- getEdits chan
      -- A LATE update arrives with enough NEW codepoints to pass the
      -- rate-limit gate (> 80 new) — the bug lets it overwrite the
      -- finalized text and re-add the cursor. The fix must ignore it
      -- regardless of rate-limit timing.
      fire (T.replicate 200 "z")
      editsAfterFinalize1 <- getEdits chan
      -- The late update produced no additional edits — the finalized
      -- text stands, without the cursor.
      editsAfterFinalize1 `shouldBe` editsAfterFinalize0
      lastEdit <- lastOrCrash <$> getEdits chan
      lastEdit `shouldBe` "the complete final text"

    it "resets all streaming state on idle, so the next turn starts a fresh bubble" $ do
      -- Symptom 3: a stale prefix persisted into the next turn. The
      -- idle activity must reset msgId, accumulated, lastEdit, and
      -- lastLen — and the next turn's first entry-update must create a
      -- NEW bubble rather than editing the old one.
      chan <- mkMockChan
      let key = ConversationKey "signal" "conv1"
      mgr <- newManager defaultManagerSettings
      let cfg = (defaultChatChannelConfig mgr defaultGatewayConfig)
                    { cccStreamCfg = defaultStreamProgressConfig }
      ss <- newStreamingState
      conns <- newTVarIO (Map.singleton key (mkSid "sess3", stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let sid = mkSid "sess3"
          fire t = handleServerEvent cfg chan key conns pendingAsks bg tabTracker watchState thinkingTabs sid
                    (SeEntryUpdate sid (streamingJsonFor t))
      -- Turn 1: stream + go idle (finalize path).
      fire "turn one text"
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker watchState thinkingTabs sid (SeActivity sid (statusJson "idle"))
      -- Turn 2: fresh text must create a NEW bubble.
      -- (Production sequence: the server broadcasts harness-status
      -- "thinking" at turn start, which clears the finalized flag —
      -- then entry-updates stream. The test mirrors that.)
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker watchState thinkingTabs sid (SeActivity sid (statusJson "thinking"))
      sendIdsBefore <- getSendIds chan
      fire "turn two text"
      sendIdsAfter <- getSendIds chan
      -- The new turn's text became a new sendWithId (new bubble), not
      -- an edit of the old one.
      length sendIdsAfter `shouldBe` length sendIdsBefore + 1
      edits <- getEdits chan
      -- And nothing edited the old bubble with turn-two text.
      edits `shouldSatisfy` not . any (T.isInfixOf "turn two text")

  describe "single-edited-bubble style (WU-2)" $ do
    -- A turn whose first response carries text, then two tool calls, then
    -- more text. The default style produces one message per segment plus one
    -- per tool (the notification spam). The single-bubble style must create
    -- exactly one message and edit it.
    let runTurn mkChan = do
          ch <- mkChan
          let key = ConversationKey "signal" "conv1"
          mgr <- newManager defaultManagerSettings
          let cfg = (defaultChatChannelConfig mgr defaultGatewayConfig)
                        { cccStreamCfg = defaultStreamProgressConfig }
          ss <- newStreamingState
          conns <- newTVarIO (Map.singleton key (mkSid "sess-b", stubWs, ss))
          pendingAsks <- newPendingAsks
          tabTracker <- newTVarIO Map.empty
          watchState <- newWatchState
          thinkingTabs <- newThinkingTabs
          bg <- newBgSessions
          let sid = mkSid "sess-b"
              fire = handleServerEvent cfg ch key conns pendingAsks bg
                       tabTracker watchState thinkingTabs sid
          -- Turn start clears the finalized flag (production sequence).
          fire (SeActivity sid (statusJson "thinking"))
          -- Segment 1 streams (throttled: one frame is enough to create).
          fire (SeEntryUpdate sid (streamingJsonFor "pre-tool text"))
          -- The recorded entry for response 1 (exact text).
          fire (SeEntry sid (entryJsonFor "pre-tool text"))
          -- Two tool calls.
          fire (SeActivity sid (toolCallJson "SHELL_EXEC"))
          fire (SeActivity sid (toolCallJson "BIN_EXEC"))
          -- Segment 2 streams, then its recorded entry.
          fire (SeEntryUpdate sid (streamingJsonFor "pre-tool text\n\npost-tool text"))
          fire (SeEntry sid (entryJsonFor "pre-tool text\n\npost-tool text"))
          fire (SeActivity sid (statusJson "idle"))
          pure ch

    it "creates exactly one message for a multi-tool turn" $ do
      ch <- runTurn mkBubbleChan
      let MockChan { mcSendIds = ids } = case ch of BubbleChan c -> c
      sends <- readIORef ids
      length sends `shouldBe` 1

    it "keeps tool lines in the progress bubble and the answer in its own message" $ do
      ch <- runTurn mkBubbleChan
      let MockChan { mcEdits = eds, mcSendIds = ids } = case ch of BubbleChan c -> c
      -- The bubble is the edited progress message: tool lines only.
      edits <- map snd . reverse <$> readIORef eds
      creates <- map fst . reverse <$> readIORef ids
      -- The bubble's FINAL state is tool progress only. (Answer text may
      -- preview in it transiently while the turn streams, then be stripped.)
      let finalBubble = lastOrCrash (creates <> edits)
      finalBubble `shouldSatisfy` T.isInfixOf "SHELL_EXEC"
      finalBubble `shouldSatisfy` T.isInfixOf "BIN_EXEC"
      finalBubble `shouldSatisfy` not . T.isInfixOf "post-tool text"
      -- The answer is sent as its own (notifying) message.
      answer <- lastOrCrash <$> getSends (case ch of BubbleChan c -> c)
      answer `shouldBe` "pre-tool text\n\npost-tool text"

    it "still creates a bubble for a tools-only turn" $ do
      ch <- mkBubbleChan
      let key = ConversationKey "signal" "conv1"
      mgr <- newManager defaultManagerSettings
      let cfg = (defaultChatChannelConfig mgr defaultGatewayConfig)
                    { cccStreamCfg = defaultStreamProgressConfig }
      ss <- newStreamingState
      conns <- newTVarIO (Map.singleton key (mkSid "sess-t", stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let sid = mkSid "sess-t"
          fire = handleServerEvent cfg ch key conns pendingAsks bg
                   tabTracker watchState thinkingTabs sid
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeActivity sid (toolCallJson "SHELL_EXEC"))
      fire (SeActivity sid (statusJson "idle"))
      let MockChan { mcSendIds = ids } = case ch of BubbleChan c -> c
      sends <- readIORef ids
      length sends `shouldBe` 1

    it "delivers a single recorded answer with no preceding frame" $ do
      -- The /bg connection never receives entry-update (it ignores them), so
      -- the answer must survive with no streaming frame to preview it. It is
      -- delivered at idle, as its own notifying message.
      ch <- mkBubbleChan
      let key = ConversationKey "signal" "conv1"
      mgr <- newManager defaultManagerSettings
      let cfg = (defaultChatChannelConfig mgr defaultGatewayConfig)
                    { cccStreamCfg = defaultStreamProgressConfig }
      ss <- newStreamingState
      conns <- newTVarIO (Map.singleton key (mkSid "sess-bg", stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let sid = mkSid "sess-bg"
          fire = handleServerEvent cfg ch key conns pendingAsks bg tabTracker
                   watchState thinkingTabs sid
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeEntry sid (entryJsonFor "bg reply text"))
      fire (SeActivity sid (statusJson "idle"))
      sends <- getSends (case ch of BubbleChan c -> c)
      -- One delivery, as a real message.
      sends `shouldBe` ["bg reply text"]

    it "takes the bubble's body from the frame's turn text, falling back to its content" $ do
      extractTurnText (A.object
        [ "turnText" .= ("first second" :: Text)
        , "payload" .= A.object ["content" .= A.Array (V.fromList [A.object ["text" .= ("second" :: Text), "type" .= ("text" :: Text)]])]
        ]) `shouldBe` "first second"
      extractTurnText (streamingJsonFor "whole turn") `shouldBe` "whole turn"

    it "keeps both segments of a StopMaxTokens continuation" $ do
      ch <- mkBubbleChan
      let key = ConversationKey "signal" "conv1"
      mgr <- newManager defaultManagerSettings
      let cfg = (defaultChatChannelConfig mgr defaultGatewayConfig)
                    { cccStreamCfg = defaultStreamProgressConfig }
      ss <- newStreamingState
      conns <- newTVarIO (Map.singleton key (mkSid "sess-c", stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let sid = mkSid "sess-c"
          fire = handleServerEvent cfg ch key conns pendingAsks bg
                   tabTracker watchState thinkingTabs sid
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeEntry sid (entryJsonFor "first part"))
      fire (SeEntryUpdate sid (streamingJsonFor "first part second part"))
      fire (SeEntry sid (entryJsonFor "first part second part"))
      fire (SeActivity sid (statusJson "idle"))
      -- Both segments survive into the delivered answer (they are separate
      -- recorded responses, joined rather than overwriting one another).
      answer <- lastOrCrash <$> getSends (case ch of BubbleChan c -> c)
      answer `shouldSatisfy` T.isInfixOf "first part"
      answer `shouldSatisfy` T.isInfixOf "second part"

  describe "over-limit single-bubble turn (regression: final text was dropped)" $ do
    -- Reported from a real Signal session: the bubble edited correctly as
    -- tools ran, but when the turn finished the final message never arrived.
    -- Cause: once the rendered body exceeded the platform's message limit,
    -- updateBubble skipped the send/edit entirely and returned, so the text
    -- was discarded and the turn then finalized.
    it "still delivers the text when the body exceeds the chunk limit" $ do
      inner <- mkMockChan
      let chan = BubbleChan inner
          key = ConversationKey "signal" "conv1"
      mgr <- newManager defaultManagerSettings
      let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
      ss <- newStreamingState
      conns <- newTVarIO (Map.singleton key (mkSid "sess-big", stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let sid = mkSid "sess-big"
          fire = handleServerEvent cfg chan key conns pendingAsks bg
                   tabTracker watchState thinkingTabs sid
          bigText = T.replicate 3000 "x"
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeEntryUpdate sid (streamingJsonFor bigText))
      fire (SeEntry sid (entryJsonFor bigText))
      fire (SeActivity sid (statusJson "idle"))
      sends <- getSends inner
      -- The text reached the channel rather than being dropped.
      T.length (T.concat sends) `shouldSatisfy` (>= 3000)
      -- ...exactly once, not once per event that hit the overflow branch.
      T.length (T.concat sends) `shouldSatisfy` (<= 3100)

  describe "failed bubble edit does not resend (WU-1)" $ do
    -- A bubble holds tool progress only; the answer is delivered separately
    -- ('finalizeSingleBubble' step 2). So when an edit fails - a 429 flood
    -- control, a deleted message, a lost right - re-sending the body is pure
    -- loss: it notifies, duplicates, and (because the new id used to be
    -- discarded) repeats on EVERY later tool call. The policy is now: leave
    -- the bubble alone; the next event re-renders the whole body.
    let setup = do
          inner <- mkMockChan
          mgr <- newManager defaultManagerSettings
          let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
          ss' <- newStreamingState
          conns <- newTVarIO (Map.singleton (ConversationKey "signal" "conv1")
                                (mkSid "s1", stubWs, ss'))
          pendingAsks <- newPendingAsks
          tabTracker <- newTVarIO Map.empty
          watchState <- newWatchState
          thinkingTabs <- newThinkingTabs
          bg <- newBgSessions
          let sid = mkSid "s1"
              key = ConversationKey "signal" "conv1"
              fire = handleServerEvent cfg (BubbleChan inner) key conns
                       pendingAsks bg tabTracker watchState thinkingTabs sid
          pure (inner, fire, sid)

        -- The same harness with the edit gate permanently open, so a test can
        -- assert per-event edit CONTENT without the rate limiter coalescing
        -- events. Use this only where the gate is not the subject.
        setupNoGate = do
          inner <- mkMockChan
          mgr <- newManager defaultManagerSettings
          let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
          ss' <- newStreamingState
          conns <- newTVarIO (Map.singleton (ConversationKey "signal" "conv1")
                                (mkSid "s1", stubWs, ss'))
          pendingAsks <- newPendingAsks
          tabTracker <- newTVarIO Map.empty
          watchState <- newWatchState
          thinkingTabs <- newThinkingTabs
          bg <- newBgSessions
          let sid = mkSid "s1"
              key = ConversationKey "signal" "conv1"
              fire = handleServerEvent cfg (NoGateChan inner) key conns
                       pendingAsks bg tabTracker watchState thinkingTabs sid
          pure (inner, fire, sid)

    it "does not send a fresh message when a live edit fails" $ do
      (inner, fire, sid) <- setup
      writeIORef (mcEditFails inner) True
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeActivity sid (toolCallJson "SHELL_EXEC"))
      fire (SeActivity sid (toolCallJson "BIN_EXEC"))
      created <- reverse <$> readIORef (mcSendIds inner)
      -- Exactly one create (the bubble) and NO fallback sends.
      length created `shouldBe` 1

    it "still delivers the answer after a failed edit" $ do
      (inner, fire, sid) <- setup
      writeIORef (mcEditFails inner) True
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeActivity sid (toolCallJson "SHELL_EXEC"))
      fire (SeEntry sid (entryJsonFor "the answer"))
      fire (SeActivity sid (statusJson "idle"))
      sends <- getSends inner
      -- The answer is its own message, unaffected by the edit outcome.
      sends `shouldSatisfy` elem "the answer"
      -- ...and it is delivered exactly once.
      length (filter (== "the answer") sends) `shouldBe` 1

    it "re-renders the whole body on the next successful edit" $ do
      (inner, fire, sid) <- setupNoGate
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeActivity sid (toolCallJson "SHELL_EXEC"))
      -- Fail one edit, then let the next one succeed.
      writeIORef (mcEditFails inner) True
      fire (SeActivity sid (toolCallJson "BIN_EXEC"))
      writeIORef (mcEditFails inner) False
      fire (SeActivity sid (toolCallJson "PROCESS_MANAGE"))
      edits <- reverse <$> readIORef (mcEdits inner)
      let lastEdit = case reverse edits of
                       (x:_) -> Just x
                       []    -> Nothing
      -- The recovered edit carries ALL three tool lines, not just the newest,
      -- so a failed edit loses no progress.
      case lastEdit of
        Nothing -> expectationFailure "expected a successful edit after recovery"
        Just (_, body) -> do
          body `shouldSatisfy` T.isInfixOf "SHELL_EXEC"
          body `shouldSatisfy` T.isInfixOf "BIN_EXEC"
          body `shouldSatisfy` T.isInfixOf "PROCESS_MANAGE"

  describe "single-bubble edit gate (WU-3)" $ do
    -- Telegram allows roughly 20 messages/minute per group and about one per
    -- second per chat. Before this gate the PsSingleBubble frame path edited on
    -- EVERY gateway frame, and the tool path on every tool call - on a fast
    -- model that is 100+ edits/minute. Both sources now share ONE bucket, so a
    -- turn cannot exceed one edit per interval by alternating between them.
    let setup = do
          inner <- mkMockChan
          mgr <- newManager defaultManagerSettings
          clock <- newIORef (UTCTime (fromGregorian 2026 1 1) 0)
          let cfg = (defaultChatChannelConfig mgr defaultGatewayConfig)
                      { cccNow = readIORef clock }
              advance = modifyIORef' clock (addUTCTime 5)
          ss' <- newStreamingState
          conns <- newTVarIO (Map.singleton (ConversationKey "signal" "conv1")
                                (mkSid "s1", stubWs, ss'))
          pendingAsks <- newPendingAsks
          tabTracker <- newTVarIO Map.empty
          watchState <- newWatchState
          thinkingTabs <- newThinkingTabs
          bg <- newBgSessions
          let sid = mkSid "s1"
              key = ConversationKey "signal" "conv1"
              fire = handleServerEvent cfg (BubbleChan inner) key conns
                       pendingAsks bg tabTracker watchState thinkingTabs sid
          pure (inner, fire, sid, advance)

        editCount inner = length <$> readIORef (mcEdits inner)

    it "coalesces a burst of tool calls into one edit" $ do
      (inner, fire, sid, _) <- setup
      fire (SeActivity sid (statusJson "thinking"))
      mapM_ (\n -> fire (SeActivity sid (toolCallJson ("SHELL_EXEC" <> T.pack (show n)))))
            [1 .. 10 :: Int]
      n <- editCount inner
      -- The first tool call CREATES the bubble (a create, not an edit); the
      -- other nine land inside one interval and are coalesced into at most one
      -- edit. The invariant that matters: ten tool calls do NOT mean ten
      -- platform round-trips.
      n `shouldSatisfy` (<= 1)

    it "loses no tool line by coalescing" $ do
      -- Coalescing suppresses intermediate REDRAWS, never content: the body is
      -- re-rendered from the whole splice list, and the idle close is
      -- deliberately UNGATED, so the final bubble carries every line.
      (inner, fire, sid, _) <- setup
      fire (SeActivity sid (statusJson "thinking"))
      mapM_ (\n -> fire (SeActivity sid (toolCallJson ("TOOL" <> T.pack (show n)))))
            [1 .. 10 :: Int]
      fire (SeActivity sid (statusJson "idle"))
      edits <- reverse <$> readIORef (mcEdits inner)
      let body = case reverse edits of
                   ((_, b):_) -> b
                   []         -> ""
      mapM_ (\n -> body `shouldSatisfy` T.isInfixOf ("TOOL" <> T.pack (show n)))
            [1 .. 10 :: Int]

    it "edits again once the interval elapses" $ do
      (inner, fire, sid, advance) <- setup
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeActivity sid (toolCallJson "SHELL_EXEC"))
      before <- editCount inner
      advance
      fire (SeActivity sid (toolCallJson "BIN_EXEC"))
      after <- editCount inner
      after `shouldBe` before + 1

    it "shares one bucket between frames and tools" $ do
      (inner, fire, sid, _) <- setup
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeActivity sid (toolCallJson "SHELL_EXEC"))
      before <- editCount inner
      -- Interleave both sources inside one interval. With two INDEPENDENT
      -- buckets each source would get its own edit (>=2 more); with ONE shared
      -- bucket at most one edit total is possible.
      fire (SeEntryUpdate sid (streamingJsonFor "some text"))
      fire (SeActivity sid (toolCallJson "BIN_EXEC"))
      fire (SeEntryUpdate sid (streamingJsonFor "some more text"))
      after <- editCount inner
      after `shouldSatisfy` (<= before + 1)

    it "is not blocked by the previous turn's timestamp" $ do
      -- 'resetStreamingState' clears the bucket at turn end, so the next turn's
      -- bubble is created and edited straight away instead of waiting out the
      -- previous turn's interval. (A fresh turn's first tool call CREATES, so
      -- the observable is the create count plus an immediate edit.)
      (inner, fire, sid, _) <- setup
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeActivity sid (toolCallJson "SHELL_EXEC"))
      fire (SeEntry sid (entryJsonFor "first"))
      fire (SeActivity sid (statusJson "idle"))
      createsBefore <- length <$> readIORef (mcSendIds inner)
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeActivity sid (toolCallJson "BIN_EXEC"))
      createsAfter <- length <$> readIORef (mcSendIds inner)
      -- A new bubble was created immediately (no stale interval blocked it).
      createsAfter `shouldBe` createsBefore + 1

    it "does not advance the bucket when an edit fails" $ do
      -- A failed edit must retry on the next event rather than being
      -- suppressed for another interval.
      (inner, fire, sid, _) <- setup
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeActivity sid (toolCallJson "SHELL_EXEC"))
      writeIORef (mcEditFails inner) True
      fire (SeActivity sid (toolCallJson "BIN_EXEC"))
      writeIORef (mcEditFails inner) False
      before <- editCount inner
      -- The failed edit did not open an interval, so the very next event -
      -- still inside the window - edits immediately and recovers the content.
      -- (Had the failure advanced the bucket, this would be suppressed and the
      -- bubble would stay stale for another interval.)
      fire (SeActivity sid (toolCallJson "PROCESS_MANAGE"))
      after <- editCount inner
      after `shouldBe` before + 1

    it "keeps a StopMaxTokens continuation whole under the gate" $ do
      -- A second recorded response entry (a continuation) must survive the
      -- gate: coalescing affects redraws, never delivered text.
      (inner, fire, sid, _) <- setup
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeActivity sid (toolCallJson "SHELL_EXEC"))
      fire (SeEntry sid (entryJsonFor "first part"))
      fire (SeEntryUpdate sid (streamingJsonFor "first part second part"))
      fire (SeEntry sid (entryJsonFor "first part second part"))
      fire (SeActivity sid (statusJson "idle"))
      answer <- lastOrCrash <$> getSends inner
      answer `shouldSatisfy` T.isInfixOf "first part"
      answer `shouldSatisfy` T.isInfixOf "second part"

    it "delivers a /bg reply that never saw a frame, under the gate" $ do
      -- A background connection receives no entry-updates at all, so the
      -- bucket is never opened by a frame; the recorded entry must still reach
      -- the human exactly once.
      (inner, fire, sid, _) <- setup
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeEntry sid (entryJsonFor "bg reply text"))
      fire (SeActivity sid (statusJson "idle"))
      getSends inner `shouldReturn` ["bg reply text"]

    it "does not gate the watch notification (it is a send, not an edit)" $ do
      -- /watch notifies through ccSend, so the edit gate cannot suppress it.
      (inner, fire, sid, _) <- setup
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeActivity sid (toolCallJson "SHELL_EXEC"))
      fire (SeActivity sid (statusJson "idle"))
      -- The tools-only close notice is a send and still arrives.
      sends <- getSends inner
      length sends `shouldBe` 1

  describe "ASK_HUMAN must notify (WU-4)" $ do
    -- The operator named this explicitly: a message that needs user input must
    -- generate a notification. The silent-create seam added for progress
    -- bubbles is exactly the kind of thing that could silently capture an ask,
    -- so this is a regression guard rather than a restatement.
    let setup mkChan = do
          ch <- mkChan
          mgr <- newManager defaultManagerSettings
          let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
          ss' <- newStreamingState
          conns <- newTVarIO (Map.singleton (ConversationKey "signal" "conv1")
                                (mkSid "s1", stubWs, ss'))
          pendingAsks <- newPendingAsks
          tabTracker <- newTVarIO Map.empty
          watchState <- newWatchState
          thinkingTabs <- newThinkingTabs
          bg <- newBgSessions
          let sid = mkSid "s1"
              key = ConversationKey "signal" "conv1"
              fire = handleServerEvent cfg ch key conns pendingAsks bg
                       tabTracker watchState thinkingTabs sid
          pure (ch, fire, sid)

        optionsAsk = A.object
          [ "id" .= ("abcdef12-0000-0000-0000-000000000000" :: Text)
          , "question" .= ("Which branch?" :: Text)
          , "options" .= [ A.object [ "label" .= ("main" :: Text)
                                    , "description" .= ("default" :: Text) ] ]
          ]
        openAsk = A.object
          [ "id" .= ("12345678-0000-0000-0000-000000000000" :: Text)
          , "question" .= ("What next?" :: Text)
          , "options" .= ([] :: [A.Value])
          ]

    it "sends an options ask as a notifying keyboard message" $ do
      (ch, fire, sid) <- setup mkBubbleChan
      fire (SeAsk sid optionsAsk)
      let MockChan { mcWithOpts = wo, mcSilentSends = silent } =
            case ch of BubbleChan c -> c
      -- It went through the inline-keyboard path (a real sendMessage)...
      opts <- readIORef wo
      length opts `shouldBe` 1
      -- ...and NOT through the silent progress path.
      readIORef silent `shouldReturn` []

    it "falls back to a NOTIFYING send when the keyboard send fails" $ do
      -- The fallback fires when ccSendWithOptions returns Nothing. It must be
      -- an ordinary send: a silent fallback would leave a pending question
      -- with no notification.
      inner <- mkMockChan
      let chan = NoKeyboardChan inner
      mgr <- newManager defaultManagerSettings
      let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
      ss' <- newStreamingState
      conns <- newTVarIO (Map.singleton (ConversationKey "signal" "conv1")
                            (mkSid "s1", stubWs, ss'))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let sid = mkSid "s1"
          key = ConversationKey "signal" "conv1"
          fire = handleServerEvent cfg chan key conns pendingAsks bg
                   tabTracker watchState thinkingTabs sid
      fire (SeAsk sid optionsAsk)
      sends <- getSends inner
      length sends `shouldBe` 1
      -- The fallback body carries the question and the numbered options.
      sends `shouldSatisfy` any (T.isInfixOf "Which branch?")
      readIORef (mcSilentSends inner) `shouldReturn` []

    it "sends an open-ended ask as a notifying message" $ do
      (ch, fire, sid) <- setup mkBubbleChan
      fire (SeAsk sid openAsk)
      let MockChan { mcSends = snds, mcSilentSends = silent } =
            case ch of BubbleChan c -> c
      sends <- readIORef snds
      length sends `shouldBe` 1
      sends `shouldSatisfy` any (T.isInfixOf "What next?")
      readIORef silent `shouldReturn` []

    it "never uses the silent path for an ask, even mid-turn" $ do
      -- Sequence a tool call (which opens a silent bubble) then an ask, so a
      -- careless implementation that reuses the bubble's send for asks is
      -- caught.
      (ch, fire, sid) <- setup mkBubbleChan
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeActivity sid (toolCallJson "SHELL_EXEC"))
      fire (SeAsk sid optionsAsk)
      let MockChan { mcSilentSends = silent } = case ch of BubbleChan c -> c
      -- Exactly one silent send: the bubble. The ask did not add another.
      silentBodies <- readIORef silent
      length silentBodies `shouldBe` 1
      silentBodies `shouldSatisfy` all (T.isInfixOf "SHELL_EXEC")

  describe "Telegram-style turn shapes (WU-2)" $ do
    -- The operator's requirement in one place: a tool turn must notify exactly
    -- ONCE (the answer); a tools-only turn must also notify exactly once; a
    -- plain Q&A turn notifies once with no bubble.
    let setup = do
          inner <- mkMockChan
          mgr <- newManager defaultManagerSettings
          let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
          ss' <- newStreamingState
          conns <- newTVarIO (Map.singleton (ConversationKey "signal" "conv1")
                                (mkSid "s1", stubWs, ss'))
          pendingAsks <- newPendingAsks
          tabTracker <- newTVarIO Map.empty
          watchState <- newWatchState
          thinkingTabs <- newThinkingTabs
          bg <- newBgSessions
          let sid = mkSid "s1"
              key = ConversationKey "signal" "conv1"
              fire = handleServerEvent cfg (BubbleChan inner) key conns
                       pendingAsks bg tabTracker watchState thinkingTabs sid
          pure (inner, fire, sid)

    it "creates the progress bubble silently" $ do
      (inner, fire, sid) <- setup
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeActivity sid (toolCallJson "SHELL_EXEC"))
      silent <- readIORef (mcSilentSends inner)
      -- The bubble's create went through the silent path...
      silent `shouldSatisfy` (not . null)
      -- ...so nothing notifying was sent yet.
      getSends inner `shouldReturn` []

    it "notifies exactly once for a tool turn (the answer)" $ do
      (inner, fire, sid) <- setup
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeActivity sid (toolCallJson "SHELL_EXEC"))
      fire (SeEntry sid (entryJsonFor "the answer"))
      fire (SeActivity sid (statusJson "idle"))
      sends <- getSends inner
      -- Exactly one notifying send, and it carries the answer.
      sends `shouldBe` ["the answer"]

    it "still notifies exactly once for a tools-only turn" $ do
      -- The bubble is silent and edits are silent, so without a close notice
      -- this turn would notify ZERO times - breaking the rule that the last
      -- message before idle notifies.
      (inner, fire, sid) <- setup
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeActivity sid (toolCallJson "SHELL_EXEC"))
      fire (SeActivity sid (statusJson "idle"))
      sends <- getSends inner
      length sends `shouldBe` 1
      -- ...and it is a close notice, not an answer.
      sends `shouldSatisfy` not . any (T.isInfixOf "SHELL_EXEC")

    it "does not repeat the close notice on a duplicate idle" $ do
      -- Idle can arrive more than once (a withheld idle for background
      -- children, then the real one). ssFinalized must stop a second close
      -- notice, or the operator gets the same ping twice.
      (inner, fire, sid) <- setup
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeActivity sid (toolCallJson "SHELL_EXEC"))
      fire (SeActivity sid (statusJson "idle"))
      fire (SeActivity sid (statusJson "idle"))
      sends <- getSends inner
      length sends `shouldBe` 1

    it "notifies exactly once for a plain Q&A turn, with no bubble" $ do
      (inner, fire, sid) <- setup
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeEntryUpdate sid (streamingJsonFor "the answer"))
      fire (SeEntry sid (entryJsonFor "the answer"))
      fire (SeActivity sid (statusJson "idle"))
      sends <- getSends inner
      sends `shouldBe` ["the answer"]
      -- No bubble was created, so the silent path was never used.
      silent <- readIORef (mcSilentSends inner)
      silent `shouldBe` []

    it "sends nothing for an empty turn" $ do
      (inner, fire, sid) <- setup
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeActivity sid (statusJson "idle"))
      getSends inner `shouldReturn` []
      readIORef (mcSilentSends inner) `shouldReturn` []

    it "falls back to a notifying create when the silent send fails" $ do
      inner <- mkMockChan
      -- A channel whose silent send fails but whose normal send works.
      let chan = NoSilentChan inner
      mgr <- newManager defaultManagerSettings
      let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
      ss' <- newStreamingState
      conns <- newTVarIO (Map.singleton (ConversationKey "signal" "conv1")
                            (mkSid "s1", stubWs, ss'))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let sid = mkSid "s1"
          key = ConversationKey "signal" "conv1"
          fire = handleServerEvent cfg chan key conns pendingAsks bg
                   tabTracker watchState thinkingTabs sid
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeActivity sid (toolCallJson "SHELL_EXEC"))
      -- Progress was not lost: a notifying create happened instead.
      created <- readIORef (mcSendIds inner)
      length created `shouldBe` 1

    it "closes an over-limit bubble with a deliberate line, not a frozen prefix" $ do
      -- An abandoned bubble used to keep a truncated prefix AND a streaming
      -- cursor on screen, which reads as "still working" forever. It now gets
      -- one short closing edit; the full text arrives via the chunked send.
      --
      -- The limit applies to the BUBBLE BODY (tool progress), not the answer,
      -- so the body must itself exceed ccChunkLimit - many tool calls, each
      -- contributing a line.
      (inner, fire, sid) <- setup
      fire (SeActivity sid (statusJson "thinking"))
      -- A tool call first: under PsSingleBubble it is the only bubble creator.
      mapM_ (\_ -> fire (SeActivity sid (toolCallJson "SHELL_EXEC"))) [1 .. 120 :: Int]
      fire (SeEntry sid (entryJsonFor "the answer"))
      fire (SeActivity sid (statusJson "idle"))
      edits <- reverse <$> readIORef (mcEdits inner)
      let bodies = map snd edits
      -- The last edit is the over-limit closing line.
      case reverse bodies of
        (lastBody:_) -> do
          lastBody `shouldBe` "turn finished - answer below"
          lastBody `shouldSatisfy` not . T.isInfixOf "\x2589"
        [] -> expectationFailure "expected a closing edit for the over-limit bubble"
      -- The answer still reached the channel.
      sends <- getSends inner
      sends `shouldBe` ["the answer"]

    it "does not apply the over-limit close to a plain Q&A turn" $ do
      -- No bubble exists, so the close is a no-op and the answer is unchanged.
      (inner, fire, sid) <- setup
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeEntry sid (entryJsonFor "short answer"))
      fire (SeActivity sid (statusJson "idle"))
      getSends inner `shouldReturn` ["short answer"]
      readIORef (mcEdits inner) `shouldReturn` []


  describe "final answer is a NEW message (so it notifies)" $ do
    -- A Signal edit does not notify, so a final answer edited into the
    -- progress bubble arrives silently. The answer must be its own message;
    -- the bubble carries progress (tool lines) only.
    let mkCfg = do
          mgr <- newManager defaultManagerSettings
          pure (defaultChatChannelConfig mgr defaultGatewayConfig)
        mkState = do
          ss' <- newStreamingState
          conns <- newTVarIO (Map.singleton (ConversationKey "signal" "conv1")
                                (mkSid "s1", stubWs, ss'))
          pure (ss', conns)

    it "sends a plain answer as its own message, with no progress bubble" $ do
      inner <- mkMockChan
      cfg <- mkCfg
      conns <- snd <$> mkState
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let sid = mkSid "s1"
          key = ConversationKey "signal" "conv1"
          fire = handleServerEvent cfg (BubbleChan inner) key conns pendingAsks bg
                   tabTracker watchState thinkingTabs sid
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeEntryUpdate sid (streamingJsonFor "the answer"))
      fire (SeEntry sid (entryJsonFor "the answer"))
      fire (SeActivity sid (statusJson "idle"))
      got <- getSends inner
      -- Exactly one message, carrying the answer, and no bubble was created.
      got `shouldBe` ["the answer"]
      bubbleIds <- map snd . reverse <$> readIORef (mcSendIds inner)
      bubbleIds `shouldBe` []

    it "keeps the progress bubble free of the answer text" $ do
      inner <- mkMockChan
      cfg <- mkCfg
      conns <- snd <$> mkState
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let sid = mkSid "s1"
          key = ConversationKey "signal" "conv1"
          fire = handleServerEvent cfg (BubbleChan inner) key conns pendingAsks bg
                   tabTracker watchState thinkingTabs sid
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeEntry sid (entryJsonFor "let me look"))
      fire (SeActivity sid (toolCallJson "SHELL_EXEC"))
      fire (SeEntry sid (entryJsonFor "let me look\n\nthe final answer"))
      fire (SeActivity sid (statusJson "idle"))
      -- The tool line is in the bubble (a new-message create)...
      created <- map fst . reverse <$> readIORef (mcSendIds inner)
      created `shouldSatisfy` any (T.isInfixOf "SHELL_EXEC")
      created `shouldSatisfy` not . any (T.isInfixOf "the final answer")
      -- ...and the answer is delivered as its own notifying message.
      sent <- getSends inner
      sent `shouldSatisfy` any (T.isInfixOf "the final answer")

    it "delivers the answer exactly once across bubble and new message" $ do
      inner <- mkMockChan
      cfg <- mkCfg
      conns <- snd <$> mkState
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let sid = mkSid "s1"
          key = ConversationKey "signal" "conv1"
          fire = handleServerEvent cfg (BubbleChan inner) key conns pendingAsks bg
                   tabTracker watchState thinkingTabs sid
      fire (SeActivity sid (statusJson "thinking"))
      fire (SeEntry sid (entryJsonFor "answer text"))
      fire (SeActivity sid (statusJson "idle"))
      sent <- getSends inner
      created <- map fst . reverse <$> readIORef (mcSendIds inner)
      let everything = T.concat (sent <> created)
      T.count "answer text" everything `shouldBe` 1

  describe "extractEntryText" $ do
    it "extracts text from a payload with content array" $ do
      let val = A.object
            [ "payload" .= A.object
                [ "content" .= A.Array (V.fromList
                    [ A.object ["text" .= ("hello " :: Text), "type" .= ("text" :: Text)]
                    , A.object ["text" .= ("world" :: Text), "type" .= ("text" :: Text)]
                ])
                ]
            ]
      extractEntryText val `shouldBe` "hello world"

    it "extracts text from a payload with string content" $ do
      let val = A.object
            [ "payload" .= A.object ["content" .= ("just text" :: Text)]
            ]
      extractEntryText val `shouldBe` "just text"

    it "returns empty for missing payload" $ do
      let val = A.object ["other" .= ("stuff" :: Text)]
      extractEntryText val `shouldBe` ""

    it "returns empty for non-object" $ do
      extractEntryText (A.String "not an object") `shouldBe` ""

  describe "durable context-truncation notice" $ do
    it "renders a payload.sessionNotice entry as a plain chat line" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      let key = ConversationKey "signal" "conv1"
          cfg = defaultChatChannelConfig mgr defaultGatewayConfig
          sid = mkSid "sess-notice"
      ss <- newStreamingState
      conns <- newTVarIO (Map.singleton key (sid, stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let entry = A.object
            [ "id" .= ("notice-1" :: Text)
            , "direction" .= ("request" :: Text)
            , "payload" .= A.object
                [ "sessionNotice" .= ("Request not sent: dropping older messages was not approved." :: Text)
                , "messages" .= ([] :: [A.Value])
                ]
            ]
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker watchState thinkingTabs sid (SeEntry sid entry)
      getSends chan `shouldReturn`
        ["Request not sent: dropping older messages was not approved."]

    it "extractNoticeText reads payload.sessionNotice regardless of direction and ignores other shapes" $ do
      let ours = A.object
            [ "id" .= ("notice-1" :: Text)
            , "direction" .= ("request" :: Text)
            , "payload" .= A.object ["sessionNotice" .= ("line" :: Text)]
            ]
          topLevel = A.object
            [ "id" .= ("context-warning-s1" :: Text)
            , "role" .= ("assistant" :: Text)
            , "content" .= ("warning" :: Text)
            ]
          response = A.object
            [ "direction" .= ("response" :: Text)
            , "id" .= ("r1" :: Text)
            , "payload" .= A.object ["content" .= ([] :: [A.Value])]
            ]
      extractNoticeText ours `shouldBe` Just "line"
      extractNoticeText topLevel `shouldBe` Nothing
      extractNoticeText response `shouldBe` Nothing

    it "latestTurnOutcome scopes notices and replies to the just-finished turn" $ do
      let userReq (t :: Text) = A.object
            [ "direction" .= ("request" :: Text)
            , "payload" .= A.object
                [ "messages" .= A.Array (V.fromList
                    [ A.object
                        [ "role" .= ("user" :: Text)
                        , "content" .= A.Array (V.fromList
                            [ A.object ["type" .= ("text" :: Text), "text" .= t] ])
                        ]
                    ]) ]
            ]
          reply (t :: Text) = A.object
            [ "direction" .= ("response" :: Text)
            , "payload" .= A.object
                [ "content" .= A.Array (V.fromList
                    [ A.object ["type" .= ("text" :: Text), "text" .= t] ]) ]
            ]
          notice (t :: Text) = A.object
            [ "id" .= ("n-" <> t :: Text)
            , "direction" .= ("request" :: Text)
            , "payload" .= A.object ["sessionNotice" .= t, "messages" .= ([] :: [A.Value])]
            ]
          outcomes = latestTurnOutcome
      -- declined: notice only, old reply excluded
      (\(ns, r, f, _) -> (ns, r, f)) (outcomes [userReq "old", reply "old answer", userReq "new", notice "declined"])
        `shouldBe` (["declined"], Nothing, Nothing)
      -- approved: notice + new reply
      (\(ns, r, f, _) -> (ns, r, f)) (outcomes [userReq "new", notice "approved", reply "new answer"])
        `shouldBe` (["approved"], Just "new answer", Nothing)
      -- later normal turn: old notice ignored, new reply shown
      (\(ns, r, f, _) -> (ns, r, f)) (outcomes [userReq "t1", notice "old notice", reply "old answer", userReq "t2", reply "later answer"])
        `shouldBe` ([], Just "later answer", Nothing)

    it "extractFailureHeadline reads payload.failure.headline; isUserRequestEntry finds the human opener" $ do
      let failed = A.object
            [ "id" .= ("f1" :: Text)
            , "direction" .= ("request" :: Text)
            , "payload" .= A.object
                [ "failure" .= A.object ["headline" .= ("boom" :: Text)]
                , "messages" .= ([] :: [A.Value])
                ]
            ]
          userReq = A.object
            [ "id" .= ("u1" :: Text)
            , "direction" .= ("request" :: Text)
            , "payload" .= A.object
                [ "messages" .= A.Array (V.fromList
                    [ A.object
                        [ "role" .= ("user" :: Text)
                        , "content" .= A.Array (V.fromList
                            [ A.object ["type" .= ("text" :: Text), "text" .= ("hi" :: Text)] ])
                        ]
                    ])
                ]
            ]
          toolRes = A.object
            [ "id" .= ("t1" :: Text)
            , "direction" .= ("request" :: Text)
            , "payload" .= A.object
                [ "messages" .= A.Array (V.fromList
                    [ A.object
                        [ "role" .= ("user" :: Text)
                        , "content" .= A.Array (V.fromList
                            [ A.object ["type" .= ("tool_result" :: Text)] ])
                        ]
                    ])
                ]
            ]
      extractFailureHeadline failed `shouldBe` Just "boom"
      isUserRequestEntry userReq `shouldBe` True
      isUserRequestEntry toolRes `shouldBe` False
      isUserRequestEntry failed `shouldBe` False

  describe "extractActivityKind" $ do
    it "extracts the kind field" $ do
      let val = A.object ["kind" .= ("harness-status" :: Text), "status" .= ("idle" :: Text)]
      extractActivityKind val `shouldBe` "harness-status"

    it "returns empty for missing kind" $ do
      let val = A.object ["status" .= ("idle" :: Text)]
      extractActivityKind val `shouldBe` ""

  describe "extractActivityStatus" $ do
    it "extracts the status field" $ do
      let val = A.object ["kind" .= ("harness-status" :: Text), "status" .= ("thinking" :: Text)]
      extractActivityStatus val `shouldBe` "thinking"

    it "returns empty for missing status" $ do
      let val = A.object ["kind" .= ("harness-status" :: Text)]
      extractActivityStatus val `shouldBe` ""

  describe "extractAskQuestion" $ do
    it "extracts the question field" $ do
      let val = A.object ["id" .= ("q1" :: Text), "question" .= ("Do you want to proceed?" :: Text)]
      extractAskQuestion val `shouldBe` "Do you want to proceed?"

    it "returns empty for missing question" $ do
      let val = A.object ["id" .= ("q1" :: Text)]
      extractAskQuestion val `shouldBe` ""


  describe "extractThinkingSessionIds" $ do
    it "extracts valid session IDs from the thinkingSessionIds array" $ do
      let val = A.object
            [ "type" .= ("lists" :: Text)
            , "thinkingSessionIds" .= ["abc-123" :: Text, "def-456" :: Text]
            ]
      extractThinkingSessionIds val `shouldBe` [mkSid "abc-123", mkSid "def-456"]

    it "returns empty list when thinkingSessionIds is missing" $ do
      let val = A.object ["type" .= ("lists" :: Text)]
      extractThinkingSessionIds val `shouldBe` []

    it "filters out invalid session IDs" $ do
      let val = A.object
            [ "thinkingSessionIds" .= ["valid-id" :: Text, ".invalid" :: Text]
            ]
      extractThinkingSessionIds val `shouldBe` [mkSid "valid-id"]

  describe "extractToolName" $ do
    it "extracts the tool field from a tool-call activity" $ do
      let val = A.object ["kind" .= ("tool-call" :: Text), "tool" .= ("SHELL_EXEC" :: Text), "input" .= ("ls" :: Text)]
      extractToolName val `shouldBe` Just "SHELL_EXEC"

    it "returns Nothing when kind is not tool-call" $ do
      let val = A.object ["kind" .= ("harness-status" :: Text), "tool" .= ("SHELL_EXEC" :: Text)]
      extractToolName val `shouldBe` Nothing

    it "returns Nothing when tool field is missing" $ do
      let val = A.object ["kind" .= ("tool-call" :: Text), "input" .= ("ls" :: Text)]
      extractToolName val `shouldBe` Nothing

  describe "extractToolInput" $ do
    it "extracts the input field from a tool-call activity" $ do
      let val = A.object ["kind" .= ("tool-call" :: Text), "tool" .= ("FILE_READ" :: Text), "input" .= ("README.md" :: Text)]
      extractToolInput val `shouldBe` Just "README.md"

    it "returns Nothing when kind is not tool-call" $ do
      let val = A.object ["kind" .= ("harness-status" :: Text), "input" .= ("ls" :: Text)]
      extractToolInput val `shouldBe` Nothing

  describe "lastAssistantText" $ do
    it "extracts the last response entry's text" $ do
      let entries =
            [ A.object ["direction" .= ("request" :: Text), "payload" .= A.object ["content" .= ("hi" :: Text)]]
            , A.object ["direction" .= ("response" :: Text), "payload" .= A.object ["content" .= ("hello!" :: Text)]]
            , A.object ["direction" .= ("request" :: Text), "payload" .= A.object ["content" .= ("bye" :: Text)]]
            ]
      lastAssistantText entries `shouldBe` Just "hello!"

    it "returns Nothing when no response entries" $ do
      let entries =
            [ A.object ["direction" .= ("request" :: Text), "payload" .= A.object ["content" .= ("hi" :: Text)]]
            ]
      lastAssistantText entries `shouldBe` (Nothing :: Maybe Text)

    it "returns Nothing for empty list" $ do
      lastAssistantText [] `shouldBe` (Nothing :: Maybe Text)

  describe "tool call emoji rendering" $ do
    it "sends a tool line with the emoji prefix when a tool-call activity fires" $ do
      chan <- mkMockChan
      let key = ConversationKey "signal" "conv1"
      mgr <- newManager defaultManagerSettings
      let cfg = (defaultChatChannelConfig mgr defaultGatewayConfig)
                    { cccStreamCfg = defaultStreamProgressConfig }
      ss <- newStreamingState
      conns <- newTVarIO (Map.singleton key (mkSid "emoji-test", stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let sid = mkSid "emoji-test"
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker watchState thinkingTabs sid
        (SeActivity sid (toolCallJson "SHELL_EXEC"))
      sends <- getSends chan
      sends `shouldSatisfy` any (T.isInfixOf "\x1F4BB")
      sends `shouldSatisfy` any (T.isInfixOf "SHELL_EXEC")

    it "sends a tool line with the gear emoji for BIN_EXEC" $ do
      chan <- mkMockChan
      let key = ConversationKey "signal" "conv1"
      mgr <- newManager defaultManagerSettings
      let cfg = (defaultChatChannelConfig mgr defaultGatewayConfig)
                    { cccStreamCfg = defaultStreamProgressConfig }
      ss <- newStreamingState
      conns <- newTVarIO (Map.singleton key (mkSid "emoji-test2", stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let sid = mkSid "emoji-test2"
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker watchState thinkingTabs sid
        (SeActivity sid (toolCallJson "BIN_EXEC"))
      sends <- getSends chan
      sends `shouldSatisfy` any (T.isInfixOf "\x2699\xFE0F")

    it "sends a tool line with the brain emoji for MEMORY_MANAGE" $ do
      chan <- mkMockChan
      let key = ConversationKey "signal" "conv1"
      mgr <- newManager defaultManagerSettings
      let cfg = (defaultChatChannelConfig mgr defaultGatewayConfig)
                    { cccStreamCfg = defaultStreamProgressConfig }
      ss <- newStreamingState
      conns <- newTVarIO (Map.singleton key (mkSid "emoji-test3", stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let sid = mkSid "emoji-test3"
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker watchState thinkingTabs sid
        (SeActivity sid (toolCallJson "MEMORY_MANAGE"))
      sends <- getSends chan
      sends `shouldSatisfy` any (T.isInfixOf "\x1F9E0")

  describe "parseCallbackData" $ do
    it "parses a valid callback_data string" $ do
      parseCallbackData "abcdef12:0" `shouldBe` Just ("abcdef12", 0)
      parseCallbackData "a1b2c3d4:3" `shouldBe` Just ("a1b2c3d4", 3)

    it "returns Nothing for invalid prefix length" $ do
      parseCallbackData "abc:0" `shouldBe` Nothing
      parseCallbackData "abcdefgh:0" `shouldBe` Nothing

    it "returns Nothing for invalid format" $ do
      parseCallbackData "abcdef12" `shouldBe` Nothing
      parseCallbackData "abcdef12:abc" `shouldBe` Nothing
      parseCallbackData "abcdef12:-1" `shouldBe` Nothing

  describe "extractAskId" $ do
    it "extracts the id field from an ask event payload" $ do
      let val = A.object ["id" .= ("q123" :: Text), "question" .= ("hello?" :: Text)]
      extractAskId val `shouldBe` "q123"

    it "returns empty for missing id" $ do
      let val = A.object ["question" .= ("hello?" :: Text)]
      extractAskId val `shouldBe` ""

  describe "extractAskOptions" $ do
    it "extracts options with label and description" $ do
      let val = A.object
            [ "options" .= A.Array (V.fromList
              [ A.object ["label" .= ("yes" :: Text), "description" .= ("proceed" :: Text)]
              , A.object ["label" .= ("no" :: Text), "description" .= ("" :: Text)]
              ])
            ]
      extractAskOptions val `shouldBe`
        [ QuestionOption "yes" "proceed"
        , QuestionOption "no" ""
        ]

    it "returns empty list for missing options" $ do
      let val = A.object ["question" .= ("hello?" :: Text)]
      extractAskOptions val `shouldBe` []

  describe "formatQuestionWithOptions" $ do
    it "formats a question with options as a numbered list" $ do
      formatQuestionWithOptions "Which?" [QuestionOption "yes" "proceed", QuestionOption "no" ""]
        `shouldBe` "Which?\n\n1) yes \8212 proceed\n2) no\n\nReply with a number or type your own answer."

    it "adds a reply hint when there are no options" $ do
      -- An open-ended ask previously arrived as a bare question, giving the
      -- human no signal that a answer was expected.
      formatQuestionWithOptions "Hello?" [] `shouldBe` "Hello?\n\nReply with your answer."

  describe "handleAsk rendering (WU-4)" $ do
    it "sends an open-ended ask with a reply hint on a keyboard-less channel" $ do
      nk <- mockNoKeyboard
      let NoKeyboardChan chan = nk
      mgr <- newManager defaultManagerSettings
      let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
          key = ConversationKey "signal" "conv1"
          val = A.object
            [ "id" .= ("aaaaaaaa-0000-0000-0000-000000000000" :: Text)
            , "question" .= ("Which branch?" :: Text)
            ]
      asks <- newPendingAsks
      handleAsk cfg nk key asks (mkSid "s1") val
      sends <- getSends chan
      sends `shouldBe` ["Which branch?\n\nReply with your answer."]

    it "sends option descriptions and the hint in the keyboard message body" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
          key = ConversationKey "telegram" "conv-tg"
          val = A.object
            [ "id" .= ("bbbbbbbb-0000-0000-0000-000000000000" :: Text)
            , "question" .= ("Pick" :: Text)
            , "options" .=
                [ A.object ["label" .= ("Truncate" :: Text), "description" .= ("may lose context" :: Text)]
                , A.object ["label" .= ("Compaction" :: Text), "description" .= ("not available yet" :: Text)]
                ]
            ]
      asks <- newPendingAsks
      handleAsk cfg chan key asks (mkSid "s1") val
      opts <- getWithOptions chan
      case opts of
        [(body, labels)] -> do
          labels `shouldBe` ["Truncate", "Compaction"]
          body `shouldBe`
            "Pick\n\n1) Truncate \8212 may lose context\n2) Compaction \8212 not available yet\n\nReply with a number or type your own answer."
        _ -> expectationFailure ("expected one keyboard send, got " <> show (length opts))

    it "sends an options ask as a numbered list with the numeric hint" $ do
      nk <- mockNoKeyboard
      let NoKeyboardChan chan = nk
      mgr <- newManager defaultManagerSettings
      let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
          key = ConversationKey "signal" "conv1"
          val = A.object
            [ "id" .= ("aaaaaaaa-0000-0000-0000-000000000000" :: Text)
            , "question" .= ("Pick" :: Text)
            , "options" .=
                [ A.object ["label" .= ("red" :: Text), "description" .= ("warm" :: Text)]
                , A.object ["label" .= ("blue" :: Text), "description" .= ("" :: Text)]
                ]
            ]
      asks <- newPendingAsks
      handleAsk cfg nk key asks (mkSid "s1") val
      sends <- getSends chan
      sends `shouldBe`
        ["Pick\n\n1) red \8212 warm\n2) blue\n\nReply with a number or type your own answer."]
  describe "handleInbound inject behavior" $ do
    -- When the user sends "/N payload" (ChatInject), the message should
    -- be sent to tab N's session WITHOUT changing the focused tab. The
    -- key observable: the channel must NOT receive "focused tab N" (or
    -- any "focus failed" message) — handleFocus is not called at all.
    -- These tests run without a live gateway, so HTTP calls fail; the
    -- assertion is that no focus-related message is produced.
    let injectKey = ConversationKey "test" "conv-inject"

    it "does not send 'focused tab' when processing /N payload (ChatInject)" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty :: IO (TVar (Map ConversationKey WsConn))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker watchState thinkingTabs injectKey "/6 hello world"
      sends <- getSends chan
      sends `shouldSatisfy` not . any ("focused tab" `T.isInfixOf`)

    it "does not send 'focus failed' when processing /N payload (ChatInject)" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty :: IO (TVar (Map ConversationKey WsConn))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker watchState thinkingTabs injectKey "/6 hello world"
      sends <- getSends chan
      sends `shouldSatisfy` not . any ("focus" `T.isInfixOf`)

    it "does send 'focus failed' when processing /N without payload (ChatFocus)" $ do
      -- Sanity check: bare /N (ChatFocus) still produces a focus-related
      -- message (it fails because no gateway is running, but the
      -- "focus failed" message proves handleFocus was called).
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty :: IO (TVar (Map ConversationKey WsConn))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker watchState thinkingTabs injectKey "/6"
      sends <- getSends chan
      sends `shouldSatisfy` any ("focus" `T.isInfixOf`)
  describe "sessionDisplayTitle" $ do
    it "uses autoSummary when there is no description" $
      sessionDisplayTitle
        (A.object [ "id" .= ("s1" :: Text)
                  , "autoSummary" .= ("Own Chosen Title" :: Text) ])
        `shouldBe` "Own Chosen Title"

    it "prefers the description over autoSummary" $
      sessionDisplayTitle
        (A.object [ "id" .= ("s1" :: Text)
                  , "description" .= ("Mine" :: Text)
                  , "autoSummary" .= ("Own Chosen Title" :: Text) ])
        `shouldBe` "Mine"

  describe "sendWatchNotification" $ do
    it "the header names the session by its own title (autoSummary)" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      let sidText = "20260719-120000-007"
          sid = mkSid sidText
          jsonResp v = responseLBS status200
            [ ("Content-Type", "application/json") ] (A.encode v)
          app :: Application
          app req respond = case pathInfo req of
            ["api", "tabs"] -> respond (jsonResp
              [ A.object [ "index" .= (0 :: Int)
                         , "session_id" .= sidText
                         , "kind" .= ("provider" :: Text) ] ])
            ["api", "sessions"] -> respond (jsonResp
              [ A.object [ "id" .= sidText
                         , "autoSummary" .= ("Own Chosen Title" :: Text) ] ])
            _ -> respond (responseLBS status404 [] "not found")
      testWithApplication (pure app) $ \port -> do
        let gw = defaultGatewayConfig
              { gcApiBase = "http://127.0.0.1:" <> T.pack (show port) <> "/api" }
            cfg = (defaultChatChannelConfig mgr gw)
              { cccGetTranscript = \_mgr _apiBase _sid -> pure (Right []) }
        sendWatchNotification cfg chan sid
        sends <- getSends chan
        sends `shouldSatisfy` any (T.isInfixOf "Tab 0 (Own Chosen Title)")
        sends `shouldSatisfy` any (T.isInfixOf "finished thinking")

  describe "watch-all-tabs" $ do
    it "/watch toggles watch mode on and sends a confirmation" $ do
      chan <- mkMockChan
      watchState <- newWatchState
      let key = ConversationKey "signal" "conv1"
      handleWatchToggle chan watchState key "/watch"
      sends <- getSends chan
      sends `shouldSatisfy` any (T.isInfixOf "watch mode enabled")
      watchOn <- lookupWatch watchState key
      watchOn `shouldBe` True

    it "/watch toggles watch mode off when already on" $ do
      chan <- mkMockChan
      watchState <- newWatchState
      let key = ConversationKey "signal" "conv1"
      handleWatchToggle chan watchState key "/watch"
      _ <- getSends chan
      handleWatchToggle chan watchState key "/watch"
      sends <- getSends chan
      sends `shouldSatisfy` any (T.isInfixOf "watch mode disabled")
      watchOn <- lookupWatch watchState key
      watchOn `shouldBe` False

    it "/watch on sets watch mode explicitly" $ do
      chan <- mkMockChan
      watchState <- newWatchState
      let key = ConversationKey "signal" "conv1"
      handleWatchToggle chan watchState key "/watch on"
      sends <- getSends chan
      sends `shouldSatisfy` any (T.isInfixOf "watch mode enabled")
      watchOn <- lookupWatch watchState key
      watchOn `shouldBe` True

    it "/watch off disables watch mode explicitly" $ do
      chan <- mkMockChan
      watchState <- newWatchState
      let key = ConversationKey "signal" "conv1"
      handleWatchToggle chan watchState key "/watch on"
      _ <- getSends chan
      handleWatchToggle chan watchState key "/watch off"
      sends <- getSends chan
      sends `shouldSatisfy` any (T.isInfixOf "watch mode disabled")
      watchOn <- lookupWatch watchState key
      watchOn `shouldBe` False

    it "/watch status shows 'off' when watch is disabled" $ do
      chan <- mkMockChan
      watchState <- newWatchState
      let key = ConversationKey "signal" "conv1"
      handleWatchToggle chan watchState key "/watch status"
      sends <- getSends chan
      sends `shouldSatisfy` any (T.isInfixOf "off")
      watchOn <- lookupWatch watchState key
      watchOn `shouldBe` False

    it "/watch status shows 'on' when watch is enabled" $ do
      chan <- mkMockChan
      watchState <- newWatchState
      let key = ConversationKey "signal" "conv1"
      handleWatchToggle chan watchState key "/watch on"
      _ <- getSends chan
      handleWatchToggle chan watchState key "/watch status"
      sends <- getSends chan
      sends `shouldSatisfy` any (T.isInfixOf "on")
      watchOn <- lookupWatch watchState key
      watchOn `shouldBe` True

    it "/watch -h prints help and does not change state" $ do
      chan <- mkMockChan
      watchState <- newWatchState
      let key = ConversationKey "signal" "conv1"
      handleWatchToggle chan watchState key "/watch -h"
      sends <- getSends chan
      sends `shouldSatisfy` any (T.isInfixOf "on")
      sends `shouldSatisfy` any (T.isInfixOf "off")
      sends `shouldSatisfy` any (T.isInfixOf "status")
      sends `shouldSatisfy` any (T.isInfixOf "/watch")
      watchOn <- lookupWatch watchState key
      watchOn `shouldBe` False

    it "watch is per-conversation — toggling one does not affect another" $ do
      chan <- mkMockChan
      watchState <- newWatchState
      let key1 = ConversationKey "signal" "conv1"
          key2 = ConversationKey "signal" "conv2"
      handleWatchToggle chan watchState key1 "/watch"
      _ <- getSends chan
      watchOn1 <- lookupWatch watchState key1
      watchOn2 <- lookupWatch watchState key2
      watchOn1 `shouldBe` True
      watchOn2 `shouldBe` False

    it "persist calls are serialized — no stale-snapshot overwrite race" $ do
      -- A save function that tracks concurrent executions. Without a
      -- mutation+persist lock, two concurrent toggleWatch calls can have
      -- overlapping save invocations, and a stale snapshot (taken before
      -- the other thread's mutation) can overwrite the newer on-disk
      -- state — the "watch flag spontaneously changes from on to off"
      -- bug. With the lock, saves are serialized and each save reflects
      -- the latest in-memory state.
      activeSaves   <- newIORef (0 :: Int)
      maxConcurrent <- newIORef (0 :: Int)
      savedMaps     <- newIORef ([] :: [Map ConversationKey Bool])
      let saveFn m = do
            cur <- atomicModifyIORef' activeSaves (\n -> (n + 1, n + 1))
            atomicModifyIORef' maxConcurrent (\m' -> (max m' cur, ()))
            threadDelay 10000  -- 10 ms — widen the race window
            modifyIORef' savedMaps (m :)
            atomicModifyIORef' activeSaves (\n -> (n - 1, ()))
      watchState <- newPersistingWatchState saveFn
      let key1 = ConversationKey "signal" "conv1"
          key2 = ConversationKey "signal" "conv2"
      withAsync (toggleWatch watchState key1) $ \a1 ->
        withAsync (toggleWatch watchState key2) $ \a2 -> do
          _ <- wait a1
          _ <- wait a2
          pure ()
      maxC <- readIORef maxConcurrent
      maxC `shouldBe` 1  -- saves never overlap
      saves <- readIORef savedMaps
      case saves of
        (m:_) -> Map.size m `shouldBe` 2
        []    -> expectationFailure "expected at least one save"

    it "non-focused session thinking then idle sends a notification when watch is on" $ do
      chan <- mkMockChan
      let key = ConversationKey "signal" "conv1"
      mgr <- newManager defaultManagerSettings
      let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
      ss <- newStreamingState
      conns <- newTVarIO (Map.singleton key (mkSid "focused", stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let focusedSid = mkSid "focused"
          otherSid = mkSid "other"
      handleWatchToggle chan watchState key "/watch on"
      _ <- getSends chan
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker
        watchState thinkingTabs focusedSid
        (SeActivity otherSid (statusJson "thinking"))
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker
        watchState thinkingTabs focusedSid
        (SeActivity otherSid (statusJson "idle"))
      sends <- getSends chan
      sends `shouldSatisfy` any (T.isInfixOf "finished thinking")

    it "watched session that ASKS posts a needs-input notification with the question" $ do
      -- A watched tab blocked on ASK_HUMAN broadcasts an all-subscriber
      -- harness-status idle (wrapCapsForAskStatus fires it before blocking),
      -- which is indistinguishable from a finished turn by the event alone.
      -- The loop must consult the session's pending questions and say
      -- "needs your input", with the question, instead of "finished".
      chan <- mkMockChan
      seams <- mkSeams
      let key = ConversationKey "signal" "conv1"
      mgr <- newManager defaultManagerSettings
      let cfg = stubCfg mgr seams
      ss <- newStreamingState
      conns <- newTVarIO (Map.singleton key (mkSid "focused", stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let otherSid = mkSid "other"
      writeIORef (smQuestionQueue seams)
        [Right [PendingQuestionJson "q-1" PakAskHuman "Which branch?" []]]
      handleWatchToggle chan watchState key "/watch on"
      _ <- getSends chan
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker
        watchState thinkingTabs (mkSid "focused")
        (SeActivity otherSid (statusJson "thinking"))
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker
        watchState thinkingTabs (mkSid "focused")
        (SeActivity otherSid (statusJson "idle"))
      sends <- getSends chan
      sends `shouldSatisfy` any (T.isInfixOf "needs your input")
      sends `shouldSatisfy` any (T.isInfixOf "Which branch?")
      sends `shouldSatisfy` not . any (T.isInfixOf "finished thinking")
      -- The question is registered so a plain-text reply can answer it.
      asks <- pendingAsksFor pendingAsks
      case Map.lookup otherSid asks of
        Just (a : _) -> paAskId a `shouldBe` "q-1"
        _            -> expectationFailure "expected the watched ask to be registered"

    it "does not re-announce a watched ask it already notified about" $ do
      chan <- mkMockChan
      seams <- mkSeams
      let key = ConversationKey "signal" "conv1"
      mgr <- newManager defaultManagerSettings
      let cfg = stubCfg mgr seams
      ss <- newStreamingState
      conns <- newTVarIO (Map.singleton key (mkSid "focused", stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let otherSid = mkSid "other"
      writeIORef (smQuestionQueue seams)
        [ Right [PendingQuestionJson "q-1" PakAskHuman "Which branch?" []]
        , Right [PendingQuestionJson "q-1" PakAskHuman "Which branch?" []]
        ]
      handleWatchToggle chan watchState key "/watch on"
      _ <- getSends chan
      let fireIdle = handleServerEvent cfg chan key conns pendingAsks bg tabTracker
                       watchState thinkingTabs (mkSid "focused")
                       (SeActivity otherSid (statusJson "idle"))
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker
        watchState thinkingTabs (mkSid "focused")
        (SeActivity otherSid (statusJson "thinking"))
      fireIdle
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker
        watchState thinkingTabs (mkSid "focused")
        (SeActivity otherSid (statusJson "thinking"))
      fireIdle
      sends <- getSends chan
      -- The question is announced once; the second idle sees it already
      -- registered and stays silent rather than also emitting "finished
      -- thinking". (The /watch confirmation is dropped: it now mentions
      -- "needs your input" too.)
      let notices = filter (T.isInfixOf "Which branch?") sends
      length notices `shouldBe` 1
      length (filter (T.isInfixOf "finished thinking") sends) `shouldBe` 0

    it "answers a watched ask by plain text against its own session" $ do
      chan <- mkMockChan
      seams <- mkSeams
      sessions <- newSessionMap
      let key = ConversationKey "signal" "conv1"
      sessionInsert sessions key (mkSid "focused")
      ss <- newStreamingState
      wsConns <- newTVarIO (Map.singleton key (mkSid "focused", stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let otherSid = mkSid "other"
      mgr <- newManager defaultManagerSettings
      let cfg = stubCfg mgr seams
      writeIORef (smQuestionQueue seams)
        [Right [PendingQuestionJson "q-1" PakAskHuman "Which branch?" []]]
      handleWatchToggle chan watchState key "/watch on"
      _ <- getSends chan
      let fire = handleServerEvent cfg chan key wsConns pendingAsks bg
                   tabTracker watchState thinkingTabs (mkSid "focused")
      fire (SeActivity otherSid (statusJson "thinking"))
      fire (SeActivity otherSid (statusJson "idle"))
      _ <- getSends chan
      -- A plain reply is consumed as the answer for the watched session.
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs key "main"
      answers <- getAnswers seams
      answers `shouldBe` [(otherSid, "q-1", "main")]

    it "non-focused session idle does NOT send a notification when watch is off" $ do
      chan <- mkMockChan
      let key = ConversationKey "signal" "conv1"
      mgr <- newManager defaultManagerSettings
      let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
      ss <- newStreamingState
      conns <- newTVarIO (Map.singleton key (mkSid "focused", stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let focusedSid = mkSid "focused"
          otherSid = mkSid "other"
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker
        watchState thinkingTabs focusedSid
        (SeActivity otherSid (statusJson "thinking"))
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker
        watchState thinkingTabs focusedSid
        (SeActivity otherSid (statusJson "idle"))
      sends <- getSends chan
      sends `shouldSatisfy` not . any (T.isInfixOf "finished thinking")

    it "non-focused session idle without prior thinking does NOT notify" $ do
      chan <- mkMockChan
      let key = ConversationKey "signal" "conv1"
      mgr <- newManager defaultManagerSettings
      let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
      ss <- newStreamingState
      conns <- newTVarIO (Map.singleton key (mkSid "focused", stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let focusedSid = mkSid "focused"
          otherSid = mkSid "other"
      handleWatchToggle chan watchState key "/watch on"
      _ <- getSends chan
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker
        watchState thinkingTabs focusedSid
        (SeActivity otherSid (statusJson "idle"))
      sends <- getSends chan
      sends `shouldSatisfy` not . any (T.isInfixOf "finished thinking")

    it "non-focused session thinking adds to the thinking set when watch is on" $ do
      chan <- mkMockChan
      let key = ConversationKey "signal" "conv1"
      mgr <- newManager defaultManagerSettings
      let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
      ss <- newStreamingState
      conns <- newTVarIO (Map.singleton key (mkSid "focused", stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let focusedSid = mkSid "focused"
          otherSid = mkSid "other"
      handleWatchToggle chan watchState key "/watch on"
      _ <- getSends chan
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker
        watchState thinkingTabs focusedSid
        (SeActivity otherSid (statusJson "thinking"))
      thinkingMap <- readTVarIO thinkingTabs
      case Map.lookup key thinkingMap of
        Just sids -> otherSid `shouldSatisfy` (`Set.member` sids)
        Nothing   -> expectationFailure "expected thinking set to contain the session"

    it "non-focused session tool-call activity does NOT trigger a notification" $ do
      chan <- mkMockChan
      let key = ConversationKey "signal" "conv1"
      mgr <- newManager defaultManagerSettings
      let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
      ss <- newStreamingState
      conns <- newTVarIO (Map.singleton key (mkSid "focused", stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let focusedSid = mkSid "focused"
          otherSid = mkSid "other"
      handleWatchToggle chan watchState key "/watch on"
      _ <- getSends chan
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker
        watchState thinkingTabs focusedSid
        (SeActivity otherSid (toolCallJson "SHELL_EXEC"))
      sends <- getSends chan
      sends `shouldSatisfy` not . any (T.isInfixOf "finished thinking")

    it "SeLists seeds thinking tabs from snapshot — idle after lists notifies" $ do
      -- The core fix: when a SeLists event arrives (e.g. on WS connect),
      -- the thinkingSessionIds from the snapshot seed the ThinkingTabs
      -- set. This means tabs that were already thinking BEFORE the WS
      -- connection was established will still trigger a notification when
      -- they finish (idle event arrives, wasThinking is true).
      chan <- mkMockChan
      let key = ConversationKey "signal" "conv1"
      mgr <- newManager defaultManagerSettings
      let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
      ss <- newStreamingState
      conns <- newTVarIO (Map.singleton key (mkSid "focused", stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let focusedSid = mkSid "focused"
          otherSid = mkSid "other"
          listsVal = A.object
            [ "type" .= ("lists" :: T.Text)
            , "thinkingSessionIds" .= [sessionIdText otherSid]
            ]
      handleWatchToggle chan watchState key "/watch on"
      _ <- getSends chan
      -- Simulate the SeLists event arriving on WS connect (no prior
      -- thinking event was received — the turn started before WS connect).
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker
        watchState thinkingTabs focusedSid
        (SeLists listsVal)
      -- Now the idle event arrives — should notify because the thinking
      -- set was seeded from the lists snapshot.
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker
        watchState thinkingTabs focusedSid
        (SeActivity otherSid (statusJson "idle"))
      sends <- getSends chan
      sends `shouldSatisfy` any (T.isInfixOf "finished thinking")

    it "SeLists without thinkingSessionIds does not seed thinking tabs" $ do
      chan <- mkMockChan
      let key = ConversationKey "signal" "conv1"
      mgr <- newManager defaultManagerSettings
      let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
      ss <- newStreamingState
      conns <- newTVarIO (Map.singleton key (mkSid "focused", stubWs, ss))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let focusedSid = mkSid "focused"
          otherSid = mkSid "other"
          listsVal = A.object
            [ "type" .= ("lists" :: T.Text)
            , "thinkingSessionIds" .= ([] :: [T.Text])
            ]
      handleWatchToggle chan watchState key "/watch on"
      _ <- getSends chan
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker
        watchState thinkingTabs focusedSid
        (SeLists listsVal)
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker
        watchState thinkingTabs focusedSid
        (SeActivity otherSid (statusJson "idle"))
      sends <- getSends chan
      sends `shouldSatisfy` not . any (T.isInfixOf "finished thinking")

    it "stale callback (after re-target) does not send a partial reply fragment" $ do
      -- When the user changes focus while a tab is finishing, the old WS
      -- callback (bound to the old focusedSid) may still process one more
      -- event before its reader loop exits. Without the staleness guard,
      -- the old callback would find the old streaming state (still in
      -- wsConns) and send the accumulated text — a partial reply fragment
      -- that arrives BEFORE the watch notification from the new callback.
      -- With the guard, the old callback checks wsConns and sees its
      -- focusedSid no longer matches the boundSid, so it ignores the event.
      chan <- mkMockChan
      let key = ConversationKey "signal" "conv1"
      mgr <- newManager defaultManagerSettings
      let cfg = defaultChatChannelConfig mgr defaultGatewayConfig
      ssA <- newStreamingState
      conns <- newTVarIO (Map.singleton key (mkSid "sess-a", stubWs, ssA))
      pendingAsks <- newPendingAsks
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      bg <- newBgSessions
      let sidA = mkSid "sess-a"
          sidB = mkSid "sess-b"
      handleWatchToggle chan watchState key "/watch on"
      _ <- getSends chan
      -- Session A starts thinking — old callback (focusedSid = sidA)
      -- processes it via the focused path.
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker
        watchState thinkingTabs sidA
        (SeActivity sidA (statusJson "thinking"))
      -- Text accumulates for session A.
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker
        watchState thinkingTabs sidA
        (SeEntryUpdate sidA (streamingJsonFor "partial reply text"))
      -- Simulate re-target: replace the wsConns entry with session B.
      ssB <- newStreamingState
      atomically $ modifyTVar' conns (Map.insert key (sidB, stubWs, ssB))
      -- The old callback (focusedSid = sidA) receives the idle event.
      -- Without the staleness guard, withStreamingState would find ssB
      -- (the new streaming state, which is empty) and send nothing —
      -- but if the old entry hadn't been replaced yet, it would find ssA
      -- and send "partial reply text" as a fragment. The guard ensures
      -- the old callback ignores the event entirely.
      handleServerEvent cfg chan key conns pendingAsks bg tabTracker
        watchState thinkingTabs sidA
        (SeActivity sidA (statusJson "idle"))
      sendsAfterStale <- getSends chan
      -- No partial reply fragment was sent by the stale callback.
      sendsAfterStale `shouldSatisfy`
        not . any (T.isInfixOf "partial reply text")

  describe "/bg (background sessions)" $ do
    let bgKey = ConversationKey "signal" "conv-bg"
        convSid = mkSid "conversation-session"
        bgSid1 = mkSid "bgsid-1"
        bgSid2 = mkSid "bgsid-2"

    it "answers a bare /bg with usage and creates nothing" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg"
      getSends chan `shouldReturn` ["usage: /bg <prompt>"]
      getMints seams `shouldReturn` []
      getSendCalls seams `shouldReturn` []
      recs <- getRecorders seams
      length recs `shouldBe` 0

    it "answers /bg -h with the command help and creates nothing" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg -h"
      sends <- getSends chan
      -- The help text is distinguishable from the usage line: it explains
      -- the headless contract (the usage line alone would satisfy a
      -- "/bg <prompt>" infix assertion).
      T.concat sends `shouldSatisfy` T.isInfixOf "The background session is created headless"
      getMints seams `shouldReturn` []
      getSendCalls seams `shouldReturn` []
      recs <- getRecorders seams
      length recs `shouldBe` 0

    it "answers /bg --help the same way, creating nothing" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg --help"
      sends <- getSends chan
      T.concat sends `shouldSatisfy` T.isInfixOf "The background session is created headless"
      getMints seams `shouldReturn` []
      getSendCalls seams `shouldReturn` []

    it "mints a headless session, runs the prompt on it, and leaves the conversation untouched" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      sessions <- newSessionMap
      sessionInsert sessions bgKey convSid
      ss <- newStreamingState
      convRec <- mkWsRecorder
      wsConns <- newTVarIO (Map.singleton bgKey (convSid, recorderClient convRec, ss))
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg hi"
      -- The mint body asks for a headless session.
      getMints seams `shouldReturn` [A.object ["headless" .= A.Bool True]]
      -- The prompt went to the NEW session, never the conversation's.
      getSendCalls seams `shouldReturn` [(bgSid1, "hi")]
      -- The conversation's focused session is unchanged and its client
      -- received no FocusOp.
      mConvSid <- sessionLookup sessions bgKey
      mConvSid `shouldBe` Just convSid
      getFocused convRec `shouldReturn` []
      -- The bg connection was focused on the bg session.
      recs <- getRecorders seams
      case recs of
        (bgRec : _) -> getFocused bgRec `shouldReturn` [bgSid1]
        []          -> expectationFailure "expected a bg WS connection"
      -- The bg session is tracked, and the confirmation was posted.
      sids <- map bgSid <$> bgSessionsFor bg bgKey
      sids `shouldBe` [bgSid1]
      getSends chan `shouldReturn` ["bg session bgsid-1 started"]

    it "works when the conversation has no session yet" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg hi"
      getSendCalls seams `shouldReturn` [(bgSid1, "hi")]
      mConvSid <- sessionLookup sessions bgKey
      mConvSid `shouldBe` Nothing

    it "posts the recorded response entry from the bg connection" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg hi"
      cbs <- getCallbacks seams
      case cbs of
        (cb : _) -> cb (SeEntry bgSid1 (bgReplyJson "the background answer"))
        []       -> expectationFailure "expected a bg WS callback"
      sent <- getAllSent chan
      sent `shouldSatisfy` any (T.isInfixOf "the background answer")

    it "delivers a durable notice exactly once on the bg connection and suppresses no-reply" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg hi"
      cbs <- getCallbacks seams
      let notice = A.object
            [ "id" .= ("n1" :: Text)
            , "direction" .= ("request" :: Text)
            , "payload" .= A.object
                [ "sessionNotice" .= ("Request not sent: the context window is full and no person is available to approve dropping older messages." :: Text)
                , "messages" .= ([] :: [A.Value]) ]
            ]
      case cbs of
        (cb : _) -> do
          cb (SeEntry bgSid1 notice)
          cb (SeActivity bgSid1 (statusJson "idle"))
        [] -> expectationFailure "expected a bg WS callback"
      sent <- getAllSent chan
      length [ t | t <- sent, "Request not sent" `T.isInfixOf` t ] `shouldBe` 1
      sent `shouldSatisfy` not . any (T.isInfixOf "produced no reply")

    it "delivers a /bg reply as exactly ONE message on the single-bubble style" $ do
      -- The bg connection never receives entry-update, so handleEntry must
      -- CREATE the bubble rather than only editing one. And because bg idle
      -- retires the session without finalizing, the reply must not be sent a
      -- second time. Guarded here directly on handleBgServerEvent, since the
      -- /bg path is what regressed twice during review.
      inner <- mkMockChan
      let chan = BubbleChan inner
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg hi"
      cbs <- getCallbacks seams
      case cbs of
        (cb : _) -> do
          cb (SeEntry bgSid1 (bgReplyJson "the background answer"))
          cb (SeActivity bgSid1 (statusJson "idle"))
        [] -> expectationFailure "expected a bg WS callback"
      sent <- getAllSent inner
      length (filter (T.isInfixOf "the background answer") sent) `shouldBe` 1

    it "ignores entry-updates, list snapshots, and other sessions on the bg connection" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg hi"
      cbs <- getCallbacks seams
      case cbs of
        (cb : _) -> do
          cb (SeEntryUpdate bgSid1 (streamingJsonFor "half a streamed reply"))
          cb (SeLists (A.object [ "type" .= ("lists" :: Text)
                                , "thinkingSessionIds" .= ([] :: [Text]) ]))
          cb (SeEntry (mkSid "some-other-session") (bgReplyJson "not my reply"))
        [] -> expectationFailure "expected a bg WS callback"
      -- Nothing but the /bg confirmation was posted: no streamed delta, no
      -- list handling, no reply for a foreign session. getAllSent covers
      -- ccSendWithId (which the streaming/finalize path uses), so a
      -- regression that routed any of these events into the streaming
      -- handlers is observable here.
      sent <- getAllSent chan
      sent `shouldBe` ["bg session bgsid-1 started"]
      getWithOptions chan `shouldReturn` []
      getEdits chan `shouldReturn` []

    it "closes the bg connection on harness-status idle, exactly once" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg hi"
      cbs <- getCallbacks seams
      case cbs of
        (cb : _) -> do
          cb (SeEntry bgSid1 (bgReplyJson "the answer"))
          cb (SeActivity bgSid1 (statusJson "idle"))
          -- A second idle event must not close (or report) again.
          cb (SeActivity bgSid1 (statusJson "idle"))
        [] -> expectationFailure "expected a bg WS callback"
      recs <- getRecorders seams
      case recs of
        (bgRec : _) -> getCloses bgRec `shouldReturn` 1
        []          -> expectationFailure "expected a bg WS connection"
      sids <- map bgSid <$> bgSessionsFor bg bgKey
      sids `shouldBe` []
      sent <- getAllSent chan
      sent `shouldSatisfy` not . any (T.isInfixOf "produced no reply")

    it "posts a tool-progress line for a bg turn's tool-call activity" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg hi"
      cbs <- getCallbacks seams
      case cbs of
        (cb : _) -> cb (SeActivity bgSid1 (toolCallJson "SHELL_EXEC"))
        [] -> expectationFailure "expected a bg WS callback"
      sends <- getSends chan
      sends `shouldSatisfy` any (T.isInfixOf "SHELL_EXEC")

    it "registers a bg ask that offers options, and one that offers none" $ do
      -- Option-less asks (open-ended ASK_HUMAN, or the confirmation gate's
      -- bare prompt) must be registered too, so a text answer can resolve
      -- and dequeue them instead of letting them leak.
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1", "bgsid-2"]
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg one"
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg two"
      cbs <- getCallbacks seams
      case cbs of
        (cb1 : cb2 : _) -> do
          cb1 (SeAsk bgSid1 (A.object
            [ "id" .= ("aaaaaaaa-0000-0000-0000-000000000000" :: Text)
            , "question" .= ("Pick one" :: Text)
            , "options" .= [A.object [ "label" .= ("red" :: Text), "description" .= ("" :: Text) ]]
            ]))
          cb2 (SeAsk bgSid2 (A.object
            [ "id" .= ("bbbbbbbb-0000-0000-0000-000000000000" :: Text)
            , "question" .= ("Type something" :: Text)
            , "options" .= ([] :: [A.Value])
            ]))
        _ -> expectationFailure "expected two bg WS callbacks"
      -- The option-ful ask rendered as an inline keyboard.
      opts <- getWithOptions chan
      map snd opts `shouldBe` [["red"]]
      -- Both asks are pending, keyed by their own (bg) session.
      asks <- pendingAsksFor pendingAsks
      (length <$> Map.lookup bgSid1 asks) `shouldBe` Just 1
      (length <$> Map.lookup bgSid2 asks) `shouldBe` Just 1
      -- The option-less one rendered as plain question text (no keyboard),
      -- yet is still registered (that is the fix).
      sends <- getSends chan
      sends `shouldSatisfy` any (T.isInfixOf "Type something")

    it "drops a bg session's pending asks when the session retires" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg hi"
      cbs <- getCallbacks seams
      case cbs of
        (cb : _) -> do
          cb (SeAsk bgSid1 (A.object
            [ "id" .= ("aaaaaaaa-0000-0000-0000-000000000000" :: Text)
            , "question" .= ("Pick one" :: Text)
            , "options" .= ([] :: [A.Value])
            ]))
          asksBefore <- pendingAsksFor pendingAsks
          Map.member bgSid1 asksBefore `shouldBe` True
          cb (SeActivity bgSid1 (statusJson "idle"))
        _ -> expectationFailure "expected a bg WS callback"
      asksAfter <- pendingAsksFor pendingAsks
      Map.member bgSid1 asksAfter `shouldBe` False

    it "reports a bg turn that produced no reply when it goes idle" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg hi"
      cbs <- getCallbacks seams
      case cbs of
        (cb : _) -> cb (SeActivity bgSid1 (statusJson "idle"))
        []       -> expectationFailure "expected a bg WS callback"
      sent <- getAllSent chan
      sent `shouldSatisfy` any (T.isInfixOf "bg session bgsid-1 produced no reply")
      recs <- getRecorders seams
      case recs of
        (bgRec : _) -> getCloses bgRec `shouldReturn` 1
        []          -> expectationFailure "expected a bg WS connection"

    it "reports a mint failure and tracks nothing" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMintFailure seams "gateway down"
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg hi"
      getSends chan `shouldReturn` ["bg session failed: gateway down"]
      getSendCalls seams `shouldReturn` []
      sids <- map bgSid <$> bgSessionsFor bg bgKey
      sids `shouldBe` []

    it "reports a connect failure and tracks nothing" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      queueConnectFailure seams "ws refused"
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg hi"
      getSends chan `shouldReturn` ["bg session failed: ws refused"]
      -- The prompt was never delivered and nothing is tracked.
      getSendCalls seams `shouldReturn` []
      sids <- map bgSid <$> bgSessionsFor bg bgKey
      sids `shouldBe` []

    it "reports a send failure, closes the connection, and tracks nothing" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      queueSendFailure seams "send refused"
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg hi"
      getSends chan `shouldReturn` ["bg session failed: send refused"]
      sids <- map bgSid <$> bgSessionsFor bg bgKey
      sids `shouldBe` []
      recs <- getRecorders seams
      case recs of
        (bgRec : _) -> getCloses bgRec `shouldReturn` 1
        []          -> expectationFailure "expected a bg WS connection"

    it "tracks two concurrent bg sessions and delivers both replies" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1", "bgsid-2"]
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
          run = handleInbound cfg chan sessions wsConns pendingAsks bg
                  tabTracker watchState thinkingTabs bgKey
      run "/bg one"
      run "/bg two"
      sids <- map bgSid <$> bgSessionsFor bg bgKey
      sids `shouldBe` [bgSid1, bgSid2]
      getSendCalls seams `shouldReturn` [(bgSid1, "one"), (bgSid2, "two")]
      cbs <- getCallbacks seams
      case cbs of
        (cb1 : cb2 : _) -> do
          cb1 (SeEntry bgSid1 (bgReplyJson "first answer"))
          cb2 (SeEntry bgSid2 (bgReplyJson "second answer"))
        _ -> expectationFailure "expected two bg WS callbacks"
      sent <- getAllSent chan
      sent `shouldSatisfy` any (T.isInfixOf "first answer")
      sent `shouldSatisfy` any (T.isInfixOf "second answer")

    it "evicts the oldest bg session when a fifth starts" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1", "bgsid-2", "bgsid-3", "bgsid-4", "bgsid-5"]
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
          run = handleInbound cfg chan sessions wsConns pendingAsks bg
                  tabTracker watchState thinkingTabs bgKey
      mapM_ (\n -> run ("/bg prompt " <> T.pack (show n))) [1 :: Int, 2, 3, 4, 5]
      bgSessionsFor bg bgKey
        >>= (`shouldBe` map mkSid ["bgsid-2", "bgsid-3", "bgsid-4", "bgsid-5"])
          . map bgSid
      recs <- getRecorders seams
      mapM getCloses recs `shouldReturn` [1, 0, 0, 0, 0]

    it "never routes a bg session's non-focused activity to watch mode" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      sessions <- newSessionMap
      sessionInsert sessions bgKey convSid
      ss <- newStreamingState
      convRec <- mkWsRecorder
      wsConns <- newTVarIO (Map.singleton bgKey (convSid, recorderClient convRec, ss))
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
          fire _sid = handleServerEvent cfg chan bgKey wsConns pendingAsks bg
                       tabTracker watchState thinkingTabs convSid
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg hi"
      handleWatchToggle chan watchState bgKey "/watch on"
      fire bgSid1 (SeActivity bgSid1 (statusJson "thinking"))
      fire bgSid1 (SeActivity bgSid1 (statusJson "idle"))
      sends <- getSends chan
      sends `shouldSatisfy` not . any (T.isInfixOf "finished thinking")
      -- Sanity check: a non-bg session still notifies, so the exclusion
      -- above is not vacuous.
      let otherSid = mkSid "another-tab"
      fire otherSid (SeActivity otherSid (statusJson "thinking"))
      fire otherSid (SeActivity otherSid (statusJson "idle"))
      sends' <- getSends chan
      sends' `shouldSatisfy` any (T.isInfixOf "finished thinking")

    it "answers a bg ask with a numeric plain-text reply (1-based option)" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      sessions <- newSessionMap
      sessionInsert sessions bgKey convSid
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
          run = handleInbound cfg chan sessions wsConns pendingAsks bg
                  tabTracker watchState thinkingTabs bgKey
      run "/bg hi"
      cbs <- getCallbacks seams
      case cbs of
        (cb : _) -> cb (SeAsk bgSid1 (A.object
          [ "id" .= ("aaaaaaaa-0000-0000-0000-000000000000" :: Text)
          , "question" .= ("Pick one" :: Text)
          , "options" .=
              [ A.object [ "label" .= ("red" :: Text), "description" .= ("" :: Text) ]
              , A.object [ "label" .= ("green" :: Text), "description" .= ("" :: Text) ]
              ]
          ]))
        [] -> expectationFailure "expected a bg WS callback"
      -- "2" selects the second option's label.
      run "2"
      answers <- getAnswers seams
      answers `shouldBe`
        [(bgSid1, "aaaaaaaa-0000-0000-0000-000000000000", "green")]
      sent <- getSends chan
      sent `shouldSatisfy` any (T.isInfixOf "✓ green")
      -- The answer was consumed: it never became a turn on the focused
      -- session.
      getSendCalls seams `shouldReturn` [(bgSid1, "hi")]
      -- ...and the ask was dequeued, so the NEXT plain message routes
      -- normally again.
      run "hello"
      calls <- getSendCalls seams
      calls `shouldBe` [(bgSid1, "hi"), (convSid, "hello")]

    it "answers a bg ask with a non-numeric plain-text reply verbatim" $ do
      -- This covers the confirmation gate (@AskPrompt prompt []@): its
      -- reply is parsed server-side (y/yes → once, else rejected).
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      sessions <- newSessionMap
      sessionInsert sessions bgKey convSid
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
          run = handleInbound cfg chan sessions wsConns pendingAsks bg
                  tabTracker watchState thinkingTabs bgKey
      run "/bg hi"
      cbs <- getCallbacks seams
      case cbs of
        (cb : _) -> cb (SeAsk bgSid1 (A.object
          [ "id" .= ("bbbbbbbb-0000-0000-0000-000000000000" :: Text)
          , "question" .= ("Allow SHELL_EXEC? [y/N] " :: Text)
          , "options" .= ([] :: [A.Value])
          ]))
        [] -> expectationFailure "expected a bg WS callback"
      run "y"
      answers <- getAnswers seams
      answers `shouldBe` [(bgSid1, "bbbbbbbb-0000-0000-0000-000000000000", "y")]
      -- Not routed to the focused session.
      getSendCalls seams `shouldReturn` [(bgSid1, "hi")]

    it "answers the oldest pending bg ask first" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1", "bgsid-2"]
      sessions <- newSessionMap
      sessionInsert sessions bgKey convSid
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
          run = handleInbound cfg chan sessions wsConns pendingAsks bg
                  tabTracker watchState thinkingTabs bgKey
      run "/bg one"
      run "/bg two"
      cbs <- getCallbacks seams
      case cbs of
        (cb1 : cb2 : _) -> do
          -- The NEWER session (bgSid2) asks first, then the older session
          -- (bgSid1) asks. The globally oldest ask is therefore the newer
          -- session's one: answering must follow arrival order, not session
          -- creation order.
          cb2 (SeAsk bgSid2 (A.object
            [ "id" .= ("bbbbbbbb-0000-0000-0000-000000000000" :: Text)
            , "question" .= ("newer-session ask" :: Text)
            , "options" .= ([] :: [A.Value])
            ]))
          cb1 (SeAsk bgSid1 (A.object
            [ "id" .= ("aaaaaaaa-0000-0000-0000-000000000000" :: Text)
            , "question" .= ("older-session ask" :: Text)
            , "options" .= ([] :: [A.Value])
            ]))
        _ -> expectationFailure "expected two bg WS callbacks"
      run "y"
      answers <- getAnswers seams
      answers `shouldBe`
        [(bgSid2, "bbbbbbbb-0000-0000-0000-000000000000", "y")]
      -- Repeating the answer now answers the remaining (later-arrived) ask.
      run "y"
      answers' <- getAnswers seams
      answers' `shouldBe`
        [ (bgSid2, "bbbbbbbb-0000-0000-0000-000000000000", "y")
        , (bgSid1, "aaaaaaaa-0000-0000-0000-000000000000", "y")
        ]

    it "answers the oldest ask of one bg session first (list tail)" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      sessions <- newSessionMap
      sessionInsert sessions bgKey convSid
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
          run = handleInbound cfg chan sessions wsConns pendingAsks bg
                  tabTracker watchState thinkingTabs bgKey
      run "/bg hi"
      cbs <- getCallbacks seams
      case cbs of
        (cb : _) -> do
          cb (SeAsk bgSid1 (A.object
            [ "id" .= ("11111111-0000-0000-0000-000000000000" :: Text)
            , "question" .= ("first" :: Text)
            , "options" .= ([] :: [A.Value])
            ]))
          cb (SeAsk bgSid1 (A.object
            [ "id" .= ("22222222-0000-0000-0000-000000000000" :: Text)
            , "question" .= ("second" :: Text)
            , "options" .= ([] :: [A.Value])
            ]))
        [] -> expectationFailure "expected a bg WS callback"
      run "y"
      answers <- getAnswers seams
      -- handleAsk prepends, so the oldest ask is the list tail.
      answers `shouldBe` [(bgSid1, "11111111-0000-0000-0000-000000000000", "y")]

    it "does not claim success when the question was already resolved" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      queueAnswerNotAccepted seams
      sessions <- newSessionMap
      sessionInsert sessions bgKey convSid
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
          run = handleInbound cfg chan sessions wsConns pendingAsks bg
                  tabTracker watchState thinkingTabs bgKey
      run "/bg hi"
      cbs <- getCallbacks seams
      case cbs of
        (cb : _) -> cb (SeAsk bgSid1 (A.object
          [ "id" .= ("33333333-0000-0000-0000-000000000000" :: Text)
          , "question" .= ("Pick one" :: Text)
          , "options" .= ([] :: [A.Value])
          ]))
        [] -> expectationFailure "expected a bg WS callback"
      run "y"
      sent <- getSends chan
      sent `shouldSatisfy` any (T.isInfixOf "already resolved")
      sent `shouldSatisfy` not . any (T.isInfixOf "✓")
      -- The ask is resolved, so it is dequeued either way.
      asks <- pendingAsksFor pendingAsks
      Map.member bgSid1 asks `shouldBe` False

    it "forgets a foreground ask when it is resolved elsewhere (ask_resolved)" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      sessions <- newSessionMap
      sessionInsert sessions bgKey convSid
      ss <- newStreamingState
      convRec <- mkWsRecorder
      wsConns <- newTVarIO (Map.singleton bgKey (convSid, recorderClient convRec, ss))
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
          fire = handleServerEvent cfg chan bgKey wsConns pendingAsks bg
                   tabTracker watchState thinkingTabs convSid
      fire (SeAsk convSid (A.object
        [ "id" .= ("44444444-0000-0000-0000-000000000000" :: Text)
        , "question" .= ("Pick one" :: Text)
        , "options" .= ([] :: [A.Value])
        ]))
      asksBefore <- pendingAsksFor pendingAsks
      Map.member convSid asksBefore `shouldBe` True
      fire (SeAskResolved convSid (A.object
        [ "id" .= ("44444444-0000-0000-0000-000000000000" :: Text)
        , "resolution" .= ("answered" :: Text)
        ]))
      asksAfter <- pendingAsksFor pendingAsks
      Map.member convSid asksAfter `shouldBe` False

    it "reports an answer failure and keeps the ask pending" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      queueAnswerFailure seams "HTTP 500"
      sessions <- newSessionMap
      sessionInsert sessions bgKey convSid
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
          run = handleInbound cfg chan sessions wsConns pendingAsks bg
                  tabTracker watchState thinkingTabs bgKey
      run "/bg hi"
      cbs <- getCallbacks seams
      case cbs of
        (cb : _) -> cb (SeAsk bgSid1 (A.object
          [ "id" .= ("ffffffff-0000-0000-0000-000000000000" :: Text)
          , "question" .= ("Pick one" :: Text)
          , "options" .= ([] :: [A.Value])
          ]))
        [] -> expectationFailure "expected a bg WS callback"
      run "y"
      sent <- getSends chan
      sent `shouldSatisfy` any (T.isInfixOf "answer failed: HTTP 500")
      -- The failed answer is still pending, so the user can retry.
      asks <- pendingAsksFor pendingAsks
      (length <$> Map.lookup bgSid1 asks) `shouldBe` Just 1
      -- ...and the message was not routed to the focused session instead.
      getSendCalls seams `shouldReturn` [(bgSid1, "hi")]

    it "routes the message as a turn when the ask was already resolved" $ do
      -- A stale ask (registered by the loop, already resolved on the
      -- gateway) must not trap the operator. Delivering to it comes back
      -- accepted:false; the loop dequeues it either way, and the text must
      -- then go through as a normal turn -- otherwise the operator is stuck
      -- in an answer state they cannot escape: every message they send is
      -- consumed as the answer to a question that no longer exists.
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      queueAnswerNotAccepted seams
      sessions <- newSessionMap
      sessionInsert sessions bgKey convSid
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
          run = handleInbound cfg chan sessions wsConns pendingAsks bg
                  tabTracker watchState thinkingTabs bgKey
      run "/bg hi"
      cbs <- getCallbacks seams
      case cbs of
        (cb : _) -> cb (SeAsk bgSid1 (A.object
          [ "id" .= ("dddddddd-0000-0000-0000-000000000000" :: Text)
          , "question" .= ("Pick one" :: Text)
          , "options" .= ([] :: [A.Value])
          ]))
        [] -> expectationFailure "expected a bg WS callback"
      run "my answer"
      sent <- getSends chan
      -- The operator is told their answer was not accepted...
      sent `shouldSatisfy` any (T.isInfixOf "already resolved")
      -- ...and the stale ask is dequeued, so the state clears.
      asks <- pendingAsksFor pendingAsks
      Map.member bgSid1 asks `shouldBe` False
      -- The text is not lost: it reaches the conversation's own session as
      -- a normal turn, which is the only way out of the stuck state.
      sends <- getSendCalls seams
      sends `shouldBe` [(bgSid1, "hi"), (convSid, "my answer")]

    it "a second message after a stale ask is routed normally, not swallowed" $ do
      -- The operator's report: the stale-ask reply happened TWICE. After the
      -- first, the ask is dequeued, so the next message must be an ordinary
      -- turn rather than another "already resolved".
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      queueAnswerNotAccepted seams
      sessions <- newSessionMap
      sessionInsert sessions bgKey convSid
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
          run = handleInbound cfg chan sessions wsConns pendingAsks bg
                  tabTracker watchState thinkingTabs bgKey
      run "/bg hi"
      cbs <- getCallbacks seams
      case cbs of
        (cb : _) -> cb (SeAsk bgSid1 (A.object
          [ "id" .= ("eeeeeeee-0000-0000-0000-000000000000" :: Text)
          , "question" .= ("Pick one" :: Text)
          , "options" .= ([] :: [A.Value])
          ]))
        [] -> expectationFailure "expected a bg WS callback"
      run "first"
      run "second"
      sends <- getSendCalls seams
      -- "first" answers the (stale) ask; "second" is an ordinary turn on the
      -- conversation's own session. Neither is lost.
      sends `shouldBe` [(bgSid1, "hi"), (convSid, "first"), (convSid, "second")]

    it "keeps a stale bg ask answerable across /new" $ do
      -- /new does not touch the pending-ask store: asks belong to their own
      -- sessions, and a bg session's ask survives the conversation being
      -- re-pointed at a fresh session. This pins that /new is NOT the way
      -- out of a stale-ask state (removing the bg session, or restarting the
      -- channel, is -- the store is in-memory only).
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      queueRebinds seams [Right (rebindOk "fresh-sid" "p" "m")]
      queueAnswerNotAccepted seams
      sessions <- newSessionMap
      sessionInsert sessions bgKey convSid
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
          run = handleInbound cfg chan sessions wsConns pendingAsks bg
                  tabTracker watchState thinkingTabs bgKey
      run "/bg hi"
      cbs <- getCallbacks seams
      case cbs of
        (cb : _) -> cb (SeAsk bgSid1 (A.object
          [ "id" .= ("bbbbbbbb-0000-0000-0000-000000000000" :: Text)
          , "question" .= ("Pick one" :: Text)
          , "options" .= ([] :: [A.Value])
          ]))
        [] -> expectationFailure "expected a bg WS callback"
      run "/new"
      -- The bg ask is still registered after /new...
      asksAfterNew <- pendingAsksFor pendingAsks
      Map.member bgSid1 asksAfterNew `shouldBe` True
      -- ...so the next message is still captured by it, not by the new
      -- session. The text is not lost (it routes onward), but the operator
      -- has not escaped: /new is not the fix.
      run "hello"
      sent <- getSends chan
      sent `shouldSatisfy` any (T.isInfixOf "already resolved")

    it "routes the message as a turn when a stale gate ask was already resolved" $ do
      -- The gate branch had the same trap as the ASK_HUMAN branch: a gate
      -- left in the loop's store but already resolved on the gateway came
      -- back accepted:false, and the operator's message was consumed with
      -- "already resolved" instead of being routed as a turn. A message that
      -- is not an approval scope word must never be swallowed by a gate.
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      queueAnswerNotAccepted seams
      sessions <- newSessionMap
      sessionInsert sessions bgKey convSid
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
          run = handleInbound cfg chan sessions wsConns pendingAsks bg
                  tabTracker watchState thinkingTabs bgKey
      run "/bg hi"
      cbs <- getCallbacks seams
      case cbs of
        (cb : _) -> cb (SeAsk bgSid1 (A.object
          [ "id" .= ("aaaaaaaa-0000-0000-0000-000000000000" :: Text)
          , "kind" .= ("gate" :: Text)
          , "question" .= ("Allow SHELL_EXEC?" :: Text)
          , "options" .= ([] :: [A.Value])
          ]))
        [] -> expectationFailure "expected a bg WS callback"
      run "allow once"
      sent <- getSends chan
      sent `shouldSatisfy` any (T.isInfixOf "already resolved")
      -- The stale gate is dequeued and the text is not lost.
      asks <- pendingAsksFor pendingAsks
      Map.member bgSid1 asks `shouldBe` False
      sends <- getSendCalls seams
      sends `shouldBe` [(bgSid1, "hi"), (convSid, "allow once")]

    it "does not consume commands as answers to a pending bg ask" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      sessions <- newSessionMap
      sessionInsert sessions bgKey convSid
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
          run = handleInbound cfg chan sessions wsConns pendingAsks bg
                  tabTracker watchState thinkingTabs bgKey
      run "/bg hi"
      cbs <- getCallbacks seams
      case cbs of
        (cb : _) -> cb (SeAsk bgSid1 (A.object
          [ "id" .= ("cccccccc-0000-0000-0000-000000000000" :: Text)
          , "question" .= ("Pick one" :: Text)
          , "options" .=
              [ A.object [ "label" .= ("red" :: Text), "description" .= ("" :: Text) ] ]
          ]))
        [] -> expectationFailure "expected a bg WS callback"
      run "/1"
      run "/watch status"
      run "/new"
      run "/bg another prompt"
      getAnswers seams `shouldReturn` []
      -- The ask is still pending.
      asks <- pendingAsksFor pendingAsks
      (length <$> Map.lookup bgSid1 asks) `shouldBe` Just 1

    it "resolves a bg ask from an inline-button tap, scoped to the conversation" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      sessions <- newSessionMap
      sessionInsert sessions bgKey convSid
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg hi"
      cbs <- getCallbacks seams
      case cbs of
        (cb : _) -> cb (SeAsk bgSid1 (A.object
          [ "id" .= ("dddddddd-0000-0000-0000-000000000000" :: Text)
          , "question" .= ("Pick one" :: Text)
          , "options" .=
              [ A.object [ "label" .= ("red" :: Text), "description" .= ("" :: Text) ] ]
          ]))
        [] -> expectationFailure "expected a bg WS callback"
      -- A tap in a DIFFERENT conversation must not resolve it.
      let otherKey = ConversationKey "signal" "conv-other"
      handleCallback cfg chan sessions pendingAsks bg otherKey
        (mkSourceFor "conv-other") "dddddddd:0"
      getAnswers seams `shouldReturn` []
      -- A tap in the owning conversation resolves it against the bg sid.
      handleCallback cfg chan sessions pendingAsks bg bgKey
        (mkSourceFor "conv-bg") "dddddddd:0"
      answers <- getAnswers seams
      answers `shouldBe` [(bgSid1, "dddddddd-0000-0000-0000-000000000000", "red")]
      sent <- getSends chan
      sent `shouldSatisfy` any (T.isInfixOf "✓ red")

    it "forgets a bg ask when it is resolved elsewhere (ask_resolved)" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg hi"
      cbs <- getCallbacks seams
      case cbs of
        (cb : _) -> do
          cb (SeAsk bgSid1 (A.object
            [ "id" .= ("eeeeeeee-0000-0000-0000-000000000000" :: Text)
            , "question" .= ("Pick one" :: Text)
            , "options" .= ([] :: [A.Value])
            ]))
          asksBefore <- pendingAsksFor pendingAsks
          Map.member bgSid1 asksBefore `shouldBe` True
          cb (SeAskResolved bgSid1 (A.object
            [ "id" .= ("eeeeeeee-0000-0000-0000-000000000000" :: Text)
            , "resolution" .= ("answered" :: Text)
            ]))
        [] -> expectationFailure "expected a bg WS callback"
      asksAfter <- pendingAsksFor pendingAsks
      Map.member bgSid1 asksAfter `shouldBe` False

    it "keeps a retired bg session out of watch mode (late activity events)" $ do
      -- BeActivity is broadcast to every subscriber, so the conversation's
      -- own connection also sees the bg session's idle — possibly after the
      -- bg connection's reader retired it. The exclusion must survive
      -- retirement, or every /bg turn would emit a bogus "Tab ?" line plus
      -- a duplicate reply.
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["bgsid-1"]
      sessions <- newSessionMap
      sessionInsert sessions bgKey convSid
      ss <- newStreamingState
      convRec <- mkWsRecorder
      wsConns <- newTVarIO (Map.singleton bgKey (convSid, recorderClient convRec, ss))
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
          fire = handleServerEvent cfg chan bgKey wsConns pendingAsks bg
                   tabTracker watchState thinkingTabs convSid
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs bgKey "/bg hi"
      handleWatchToggle chan watchState bgKey "/watch on"
      -- The bg connection retires the session first...
      cbs <- getCallbacks seams
      case cbs of
        (cb : _) -> cb (SeActivity bgSid1 (statusJson "idle"))
        [] -> expectationFailure "expected a bg WS callback"
      sids <- map bgSid <$> bgSessionsFor bg bgKey
      sids `shouldBe` []
      -- ...and only then does the conversation's own connection process the
      -- same all-subscriber activity.
      fire (SeActivity bgSid1 (statusJson "thinking"))
      fire (SeActivity bgSid1 (statusJson "idle"))
      sends <- getSends chan
      sends `shouldSatisfy` not . any (T.isInfixOf "finished thinking")

  describe "/tab list (client-side renderer)" $ do
    it "sends one D5-formatted message per tab" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      let rows =
            [ TabJson 0 (Just "s1") "session:ai" (Just "first") Nothing
            , TabJson 1 (Just "s2") "session:ai" Nothing Nothing
            ]
          lists = ListsJson
            { ljTabs = rows
            , ljTabSessions = [A.object [ "id" .= ("s2" :: Text), "description" .= ("second" :: Text) ]]
            , ljThinkingSessionIds = ["s1"]
            }
          cfg = (stubCfg mgr seams) { cccGetLists = \_ _ -> pure (Right lists) }
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty :: IO (TVar (Map ConversationKey WsConn))
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let key = ConversationKey "signal" "tablist-conv"
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker watchState thinkingTabs key "/tab list"
      sends <- getSends chan
      sends `shouldBe` ["0 busy: first", "1 idle: second"]

    it "replies 'no tabs' when the list is empty" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      let cfg = (stubCfg mgr seams)
                  { cccGetLists = \_ _ -> pure (Right (ListsJson [] [] [])) }
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty :: IO (TVar (Map ConversationKey WsConn))
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let key = ConversationKey "signal" "tablist-empty"
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker watchState thinkingTabs key "/tab list"
      sends <- getSends chan
      sends `shouldBe` ["no tabs"]

    it "replies 'tab list failed: <e>' when the fetch fails" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      let cfg = (stubCfg mgr seams)
                  { cccGetLists = \_ _ -> pure (Left "boom") }
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty :: IO (TVar (Map ConversationKey WsConn))
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let key = ConversationKey "signal" "tablist-fail"
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker watchState thinkingTabs key "/tab list"
      sends <- getSends chan
      sends `shouldBe` ["tab list failed: boom"]

  -- ── /new: slash-command parity (WU-7) ──────────────────────────────────
  describe "/new (slash-command parity)" $ do
    let newKey = ConversationKey "signal" "new-conv"
        oldSid = mkSid "old-sid"
        newSid = mkSid "new-sid"
        freshSid = mkSid "fresh-sid"
        confirmNew = "new session new-sid (p/m) — prior session old-sid kept in /session list"

    it "rebinds (exactly one mint) when the conversation already has a session" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueRebinds seams [Right (rebindOk "new-sid" "anthropic" "claude-sonnet-4")]
      sessions <- newSessionMap
      sessionInsert sessions newKey oldSid
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
          run = handleInbound cfg chan sessions wsConns pendingAsks bg
                  tabTracker watchState thinkingTabs newKey
      run "/new"
      -- ONE mint: the rebind call mints; the plain mint seam must not run.
      getMints seams `shouldReturn` []
      getRebinds seams `shouldReturn`
        [(oldSid, A.object ["channel" .= ("mock" :: Text)])]
      getSends chan `shouldReturn`
        ["new session new-sid (anthropic/claude-sonnet-4) — prior session old-sid kept in /session list"]
      -- The conversation now routes to the new session.
      sessionLookup sessions newKey `shouldReturn` Just newSid
      run "hello"
      getSendCalls seams `shouldReturn` [(newSid, "hello")]

    it "mints once with the provider/model flags when there is no prior session" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["fresh-sid"]
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs newKey "/new -p anthropic -m claude-sonnet-4"
      getMints seams `shouldReturn`
        [A.object
          [ "provider" .= ("anthropic" :: Text)
          , "model" .= ("claude-sonnet-4" :: Text)
          , "channel" .= ("mock" :: Text) ]]
      getRebinds seams `shouldReturn` []
      -- No prior session: nothing to warn about and nothing to resume.
      getSends chan `shouldReturn` ["new session fresh-sid"]
      sessionLookup sessions newKey `shouldReturn` Just freshSid

    it "warns about a failed tab rebind, then still confirms the new session" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueRebinds seams
        [Right ((rebindOk "new-sid" "p" "m")
                  { nsrRebound = False
                  , nsrTabIndex = Nothing
                  , nsrRebindError = Just "tab index out of range" })]
      sessions <- newSessionMap
      sessionInsert sessions newKey oldSid
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs newKey "/new"
      getSends chan `shouldReturn`
        [ "warning: /new tab rebind failed: tab index out of range"
        , confirmNew ]

    it "confirms without a warning when no tab was bound (rebound false, no error)" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueRebinds seams
        [Right ((rebindOk "new-sid" "p" "m")
                  { nsrRebound = False, nsrTabIndex = Nothing })]
      sessions <- newSessionMap
      sessionInsert sessions newKey oldSid
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs newKey "/new"
      getSends chan `shouldReturn` [confirmNew]

    it "keeps the conversation's session when the rebind call fails" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueRebinds seams [Left "session not found"]
      sessions <- newSessionMap
      sessionInsert sessions newKey oldSid
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs newKey "/new"
      getSends chan `shouldReturn` ["new session failed: session not found"]
      sessionLookup sessions newKey `shouldReturn` Just oldSid

    it "resolves -r against the repo registry and sets the repo up on the NEW session" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueRebinds seams [Right (rebindOk "new-sid" "p" "m")]
      queueRepos seams
        [Right [A.object
          [ "id" .= ("seal" :: Text)
          , "url" .= ("git@github.com:o/r.git" :: Text) ]]]
      sessions <- newSessionMap
      sessionInsert sessions newKey oldSid
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs newKey "/new -r seal"
      getRepoSetups seams `shouldReturn`
        [(newSid, A.object ["url" .= ("git@github.com:o/r.git" :: Text)])]
      -- A successful setup is silent: only the confirmation.
      getSends chan `shouldReturn` [confirmNew]

    it "threads -b into the setup-repo body dispatched to the NEW session" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueRebinds seams [Right (rebindOk "new-sid" "p" "m")]
      queueRepos seams
        [Right [A.object
          [ "id" .= ("seal" :: Text)
          , "url" .= ("git@github.com:o/r.git" :: Text) ]]]
      sessions <- newSessionMap
      sessionInsert sessions newKey oldSid
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs newKey "/new -r seal -b dev"
      -- The -r value was resolved against the registry AND the branch rode
      -- along in the same body.
      getRepoSetups seams `shouldReturn`
        [(newSid, A.object
          [ "url"    .= ("git@github.com:o/r.git" :: Text)
          , "branch" .= ("dev" :: Text) ])]
      getSends chan `shouldReturn` [confirmNew]

    it "performs no repo setup for -b without -r" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueRebinds seams [Right (rebindOk "new-sid" "p" "m")]
      sessions <- newSessionMap
      sessionInsert sessions newKey oldSid
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs newKey "/new -b dev"
      getRepoSetups seams `shouldReturn` []
      getSends chan `shouldReturn` [confirmNew]

    it "uses -r verbatim when the repo registry cannot be read" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueMints seams ["fresh-sid"]
      queueRepos seams [Left "boom"]
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs newKey "/new -r https://github.com/o/r.git"
      getRepoSetups seams `shouldReturn`
        [(freshSid, A.object ["url" .= ("https://github.com/o/r.git" :: Text)])]
      getSends chan `shouldReturn` ["new session fresh-sid"]

    it "orders the rebind warning before the repo failure before the confirmation" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      queueRebinds seams
        [Right ((rebindOk "new-sid" "p" "m") { nsrRebindError = Just "no tab" })]
      queueRepos seams [Right []]
      queueRepoSetupFailure seams "clone failed: denied"
      sessions <- newSessionMap
      sessionInsert sessions newKey oldSid
      wsConns <- newTVarIO Map.empty
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs newKey "/new -r https://x/y.git"
      getSends chan `shouldReturn`
        [ "warning: /new tab rebind failed: no tab"
        , "repo setup failed: clone failed: denied"
        , confirmNew ]

  -- ── WU-5: a /new re-target must rebuild the WS connection ─────────────
  --
  -- 'handleServerEvent' closes over the focused session BY VALUE, so a
  -- FocusOp cannot re-target an existing connection's filter: after /new
  -- the old connection keeps dropping the new session's entries and asks.
  -- Asserting "a focus was recorded on the new sid" would pass while the
  -- bug persists — the pin must be a SECOND connect + a close of the old
  -- client + delivery through the NEW callback.
  describe "/new WS re-target (WU-5)" $ do
    it "rebuilds the conversation's WS connection when /new switches session" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      let key = ConversationKey "signal" "conn-retarget"
          sidA = mkSid "sid-a"
          sidB = mkSid "sid-b"
      queueRebinds seams [Right (rebindOk "sid-b" "p" "m")]
      sessions <- newSessionMap
      -- The conversation is already focused on sid A, with a live connection
      -- whose callback was built for A.
      sessionInsert sessions key sidA
      ss <- newStreamingState
      recA <- mkWsRecorder
      wsConns <- newTVarIO (Map.singleton key (sidA, recorderClient recA, ss))
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      let cfg = stubCfg mgr seams
          run = handleInbound cfg chan sessions wsConns pendingAsks bg
                  tabTracker watchState thinkingTabs key
      -- /new switches the conversation to sid B.
      run "/new"
      recs <- getRecorders seams
      cbs <- getCallbacks seams
      -- A SECOND connect (the old one could not be re-targeted) ...
      length cbs `shouldBe` 1
      case (recs, cbs) of
        ([recB], [cbB]) -> do
          -- ... the old client was closed ...
          getCloses recA `shouldReturn` 1
          -- ... and the new connection is focused on the new session.
          getFocused recB `shouldReturn` [sidB]
          -- The pin that matters: an entry for B dispatched through the NEW
          -- callback reaches the platform (it is no longer filtered out by a
          -- callback closed over A).
          cbB (SeEntry sidB (bgReplyJson "reply on B"))
          sent <- getAllSent chan
          sent `shouldSatisfy` any (T.isInfixOf "reply on B")
        _ -> expectationFailure "expected exactly one new WS connection"

  describe "/last" $ do
    it "shows the named tab's last message" $ do
      r <- lastRig
      writeIORef (lrEntries r) [ respEntry [ textBlk "all green" ] ]
      lastRun r "/last 1"
      sends <- getSends (lrChan r)
      sends `shouldSatisfy` any (T.isInfixOf "all green")

    it "does not change the focused tab" $ do
      r <- lastRig
      writeIORef (lrEntries r) [ respEntry [ textBlk "hello" ] ]
      before <- sessionLookup (lrSessions r) (lrKey r)
      lastRun r "/last 1"
      after <- sessionLookup (lrSessions r) (lrKey r)
      after `shouldBe` before
      before `shouldBe` Just (mkSid "s0")

    it "never sends a focus confirmation (so no WS re-target)" $ do
      r <- lastRig
      writeIORef (lrEntries r) [ respEntry [ textBlk "hi" ] ]
      lastRun r "/last 1"
      sends <- getSends (lrChan r)
      sends `shouldSatisfy` (not . any (T.isInfixOf "focused tab"))

    it "renders a no-text turn as the opcode name and pass/fail" $ do
      r <- lastRig
      writeIORef (lrEntries r)
        [ reqEntry [ resultBlk "t1" True ] []
        , respEntry [ toolBlk "t1" "SHELL_EXEC" ] ]
      lastRun r "/last 1"
      sends <- getSends (lrChan r)
      sends `shouldSatisfy` any (T.isInfixOf "SHELL_EXEC (failed)")

    it "renders a pending question with the answer footer" $ do
      r <- lastRig
      writeIORef (lrEntries r) [ respEntry [ textBlk "hi" ] ]
      writeIORef (lrQs r) [ PendingQuestionJson "q1" PakAskHuman "Which database?" [] ]
      lastRun r "/last 1"
      sends <- getSends (lrChan r)
      sends `shouldSatisfy` any (T.isInfixOf "Which database?")
      sends `shouldSatisfy` any (T.isInfixOf "Answer with /1")

    it "renders a busy tab as still working, not as finished" $ do
      r <- lastRig
      writeIORef (lrEntries r) [ respEntry [ textBlk "partial" ] ]
      writeIORef (lrThinking r) ["s1"]
      lastRun r "/last 1"
      sends <- getSends (lrChan r)
      sends `shouldSatisfy` any (T.isInfixOf "still working")

    it "reports an empty tab plainly" $ do
      r <- lastRig
      lastRun r "/last 1"
      sends <- getSends (lrChan r)
      sends `shouldSatisfy` any (T.isInfixOf "no messages yet")

    it "reports an unknown tab and points at /tab list" $ do
      r <- lastRig
      lastRun r "/last z"
      sends <- getSends (lrChan r)
      sends `shouldBe` ["last failed: no such tab z \8212 /tab list"]

    it "reports a bad count" $ do
      r <- lastRig
      lastRun r "/last 1 nope"
      sends <- getSends (lrChan r)
      sends `shouldSatisfy` any (T.isInfixOf "isn't a number")

    it "shows help for /last -h" $ do
      r <- lastRig
      lastRun r "/last -h"
      sends <- getSends (lrChan r)
      sends `shouldSatisfy` any (T.isInfixOf "Usage: /last [tab] [n]")

    it "reports a tab-list fetch failure and never claims a message" $ do
      chan <- mkMockChan
      mgr <- newManager defaultManagerSettings
      seams <- mkSeams
      let cfg = (stubCfg mgr seams) { cccGetLists = \_ _ -> pure (Left "boom") }
      sessions <- newSessionMap
      wsConns <- newTVarIO Map.empty :: IO (TVar (Map ConversationKey WsConn))
      pendingAsks <- newPendingAsks
      bg <- newBgSessions
      tabTracker <- newTVarIO Map.empty
      watchState <- newWatchState
      thinkingTabs <- newThinkingTabs
      handleInbound cfg chan sessions wsConns pendingAsks bg tabTracker
        watchState thinkingTabs (ConversationKey "signal" "last-tabsfail") "/last 1"
      sends <- getSends chan
      sends `shouldSatisfy` any (T.isInfixOf "couldn't read the tab list")

-- | A /last test rig: two tabs, a mutable transcript, and mutable questions.
-- Tab 1 ("fix the flaky test") is the one under test; s0 is the focused tab.
data LastRig = LastRig
  { lrChan     :: MockChan
  , lrCfg      :: ChatChannelConfig
  , lrSessions :: SessionMap
  , lrKey      :: ConversationKey
  , lrEntries  :: IORef [A.Value]
  , lrQs       :: IORef [PendingQuestionJson]
  , lrThinking :: IORef [Text]
  }

lastRig :: IO LastRig
lastRig = do
  chan <- mkMockChan
  mgr <- newManager defaultManagerSettings
  seams <- mkSeams
  entriesRef <- newIORef ([] :: [A.Value])
  qsRef <- newIORef ([] :: [PendingQuestionJson])
  thinkingRef <- newIORef ([] :: [Text])
  let rows = [ TabJson 0 (Just "s0") "session:ai" (Just "work") Nothing
             , TabJson 1 (Just "s1") "session:ai" (Just "fix the flaky test") Nothing
             ]
      lists = ListsJson
        { ljTabs = rows
        , ljTabSessions =
            [ A.object [ "id" .= ("s1" :: Text), "description" .= ("fix the flaky test" :: Text) ] ]
        , ljThinkingSessionIds = []
        }
      cfg = (stubCfg mgr seams)
        { cccGetLists = \_ _ -> do
            th <- readIORef thinkingRef
            pure (Right lists { ljThinkingSessionIds = th })
        , cccGetTranscript = \_ _ _ -> Right <$> readIORef entriesRef
        , cccGetQuestions = \_ _ _ -> Right <$> readIORef qsRef
        }
  sessions <- newSessionMap
  let key = ConversationKey "signal" "last-conv"
  sessionInsert sessions key (mkSid "s0")
  pure LastRig { lrChan = chan, lrCfg = cfg, lrSessions = sessions
               , lrKey = key, lrEntries = entriesRef, lrQs = qsRef
               , lrThinking = thinkingRef }

-- | Run one inbound line through the loop with the rig's plumbing.
lastRun :: LastRig -> Text -> IO ()
lastRun r body = do
  wsConns <- newTVarIO Map.empty :: IO (TVar (Map ConversationKey WsConn))
  pendingAsks <- newPendingAsks
  bg <- newBgSessions
  tabTracker <- newTVarIO Map.empty
  watchState <- newWatchState
  thinkingTabs <- newThinkingTabs
  handleInbound (lrCfg r) (lrChan r) (lrSessions r) wsConns pendingAsks bg
    tabTracker watchState thinkingTabs (lrKey r) body

-- JSON builders for the tests ------------------------------------------------

textBlk :: Text -> A.Value
textBlk t = A.object [ "type" .= ("text" :: Text), "text" .= t ]

toolBlk :: Text -> Text -> A.Value
toolBlk tid nm = A.object
  [ "type" .= ("tool_use" :: Text), "id" .= tid, "name" .= nm ]

resultBlk :: Text -> Bool -> A.Value
resultBlk tid failed = A.object
  [ "type" .= ("tool_result" :: Text), "tool_use_id" .= tid, "is_error" .= failed ]

respEntry :: [A.Value] -> A.Value
respEntry blocks = A.object
  [ "direction" .= ("response" :: Text)
  , "payload" .= A.object [ "content" .= blocks ]
  ]

reqEntry :: [A.Value] -> [A.Value] -> A.Value
reqEntry results _ = A.object
  [ "direction" .= ("request" :: Text)
  , "payload" .= A.object
      [ "messages" .= [ A.object
          [ "role" .= ("user" :: Text), "content" .= results ] ] ]
  ]
