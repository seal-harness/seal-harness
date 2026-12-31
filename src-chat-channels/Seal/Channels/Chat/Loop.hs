{-# LANGUAGE OverloadedStrings #-}
-- | The generic chat-channel main loop. Handles routing (@/N@ focus, slash
-- commands, plain text), WS focus + streaming, HTTP send, session tracking,
module Seal.Channels.Chat.Loop
  ( runChatChannel
  , ChatChannelConfig (..)
  , defaultChatChannelConfig
    -- * WS connections (for testing)
  , WsConn
    -- * Event handlers (for testing)
  , handleInbound
  , handleInboundWithSource
  , handleFocus
  , handleServerEvent
  , handleCallback
  , handleAsk
    -- * Pending asks (for testing)
  , PendingAsk (..)
  , PendingAsks
  , newPendingAsks
  , pendingAsksFor
    -- * Background sessions (for testing)
  , BgSession (..)
  , BgSessions
  , newBgSessions
  , bgSessionsFor
  , bgOwnsSession
    -- * Pure helpers (for testing)
  , extractEntryText
  , extractNoticeText
  , extractFailureHeadline
  , isUserRequestEntry
  , latestTurnOutcome
  , extractTurnText
  , extractActivityKind
  , extractDirection
  , extractActivityStatus
  , extractToolName
  , extractToolInput
  , extractAskQuestion
  , extractAskId
  , extractAskOptions
  , extractThinkingSessionIds
  , lastAssistantText
  , formatQuestionWithOptions
  , parseCallbackData
    -- * Watch-all-tabs (for testing)
  , WatchState
  , ThinkingTabs
  , newWatchState
  , newThinkingTabs
  , handleWatchToggle
  , handleWatchActivity
  , lookupWatch
  , toggleWatch
  , newPersistingWatchState
  , seedWatchState
  , snapshotWatch
    -- * Watch notifications and the session display title (for testing)
  , sessionDisplayTitle
  , sendWatchNotification
  ) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.STM (TVar, atomically, newTVarIO, modifyTVar', readTVar, readTVarIO, writeTVar)
import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Exception (SomeException, catch)
import Control.Monad (when, unless, void)
import Data.Foldable (for_)
import Data.List (partition)
import Data.Aeson (Value, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Crypto.Hash (Digest, SHA256 (..), hashWith)
import Data.ByteString qualified as BS
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, listToMaybe, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Vector qualified as V
import Data.Char (isControl, isDigit)
import Data.Text qualified as T
import Data.Time (UTCTime, diffUTCTime, getCurrentTime)
import System.IO (hPutStrLn, stderr)
import Network.HTTP.Client (Manager)

import Seal.Channels.Chat.Class (ChatChannel (..), QuestionOption (..), ProgressStyle (..))
import Seal.Channels.Chat.HttpClient
  (httpSendWithAttachments, httpGetTabs, httpUploadAttachment,
   httpGetAttachmentLimits, AttachmentLimitsWire (..), httpGetSessions, httpNewSession, httpGetTranscript, httpAnswerQuestion,
   httpGetLists, httpRebindNew, httpSetupRepo, httpGetRepos, httpGetQuestions,
   rebindBody, mintBody, setupRepoBody,
   SendResult (..), TabJson (..), ListsJson (..), NewSessionResult (..),
   PendingQuestionJson (..))
import Seal.Channels.Chat.Bubble (bubbleText, formatAsk)
import Seal.Channels.Chat.TabRender (renderTabListRow, tabListRows)
import Seal.Channels.Chat.RateLimit
  (StreamProgressConfig (..), defaultStreamProgressConfig,
   shouldEdit, addCursor, stripCursor)
import Seal.Channels.Chat.Route
  (ChatRoute (..), route, parseTabFocus)
import Seal.Channels.Chat.Types
  (InboundMessage (..), ReceivedAttachment (..), ConversationKey (..), PendingAskKind (..),
   convKeyFromSource, SessionMap, newSessionMap, sessionLookup,
   sessionInsert, GatewayConfig (..), StreamingState (..),
   newStreamingState, pendingAskKindFromText, resetStreamingState)
import Seal.Channels.Chat.LastRender
  ( LastArgs (..)
  , LastError (..)
  , LastView (..)
  , PendingQuestion (..)
  , ResolveInput (..)
  , TabHeading (..)
  , assistantItems
  , mostRecentToolLine
  , isLastHelpArg
  , isLegacyPayload
  , lastHelp
  , parseLastArgs
  , renderLast
  , renderLastError
  , resolveLast
  , singleLine
  , viewTag
  )
import Seal.Channels.Chat.TabRender (nameOf)
import Seal.Channels.Chat.ToolRender
  (formatToolLine)
import Seal.Channels.Chat.WsClient
  (WsClient (..), WsEventCallback, startWsClient)

import Seal.Gateway.Types.Core
  (SessionId, mkSessionId, sessionIdText)
import Seal.Gateway.Types.Stream (ServerEvent (..))
import Seal.Gateway.Types.MessageSource (MessageSource)
import Seal.Gateway.Types.Tab (TabIndex, mkTabIndex, tabIndexToInt, tabIndexToText)
import Seal.Gateway.Types.NewArgs
  (NewArgs (..), parseNewArgs, renderNewSessionConfirmation)

-- | A pending ASK_HUMAN question tracked by the loop: the ask id text +
-- the offered options (so the callback handler can resolve a button index
-- to the option label). Keyed by session id + ask id prefix.
data PendingAsk = PendingAsk
  { paAskId :: !Text
  , paKind :: !PendingAskKind
    -- ^ 'PakGate' for the confirmation gate; 'PakAskHuman' otherwise. A
    -- gate accepts only explicit approval scope words — anything else must
    -- route as a normal message, never as an approval decision. Old
    -- servers without the kind field decode as 'PakAskHuman'.
  , paOptions :: ![QuestionOption]
  , paWatched :: !Bool
    -- ^ Registered by the @\/watch@ path for a NON-focused session, rather
    -- than by 'handleAsk' for the focused one. Such an ask is answerable by
    -- plain text from this conversation even though the conversation is not
    -- focused on its session.
  , paSeq :: !Int
    -- ^ Registration order. Gives a total order across the conversation's
    -- sessions, which the per-session lists cannot provide (each list is
    -- newest-first, but there is no global insertion order). A plain-text
    -- answer goes to the earliest-registered ask.
  }

-- | The pending-asks store: session id → list of pending asks (newest
-- first), plus a monotonic registration counter so asks raised on different
-- sessions can still be ordered. Thread-safe via 'TVar's.
data PendingAsks = PendingAsks
  { paStore :: TVar (Map SessionId [PendingAsk])
  , paNext  :: TVar Int
  }

-- | Create an empty pending-asks store.
newPendingAsks :: IO PendingAsks
newPendingAsks = PendingAsks <$> newTVarIO Map.empty <*> newTVarIO 0

-- | Snapshot of the store, keyed by session. Used by tests.
pendingAsksFor :: PendingAsks -> IO (Map SessionId [PendingAsk])
pendingAsksFor = readTVarIO . paStore

-- | Per-conversation watch-all-tabs toggle state. When 'True' for a
-- conversation, the channel receives a notification every time any
-- non-focused tab finishes thinking (harness-status transitions from
-- @thinking@ to @idle@). Thread-safe via 'TVar'.
data WatchState = WatchState
  { wsVar  :: TVar (Map ConversationKey Bool)
  , wsSave :: Maybe (IO ())
  -- ^ The save action (snapshots the TVar and writes to disk). Called
  -- inside the 'wsLock' critical section so the snapshot is consistent
  -- with the mutation.
  , wsLock :: MVar ()
  -- ^ Serializes the mutation+persist sequence so a stale snapshot from
  -- one thread cannot overwrite a newer on-disk write from another.
  -- Without this lock, concurrent toggles from Signal + Telegram (which
  -- share one 'WatchState') can lose state after a restart.
  }

-- | Create a new empty watch-state map (watch mode off for all
-- conversations).
newWatchState :: IO WatchState
newWatchState = do
  tv <- newTVarIO Map.empty
  lock <- newMVar ()
  pure (WatchState tv Nothing lock)

-- | Create a persisting watch-state store. The supplied save function is
-- called after every mutation (snapshotting the full current map, so the
-- last writer wins with a consistent view). Mirrors
-- 'Seal.Channels.Cursor.newPersistingCursorStore'.
newPersistingWatchState :: (Map ConversationKey Bool -> IO ()) -> IO WatchState
newPersistingWatchState saveFn = do
  tv <- newTVarIO Map.empty
  lock <- newMVar ()
  let ws = WatchState tv (Just (saveAction ws)) lock
      saveAction s = saveFn =<< snapshotWatch s
  pure ws

-- | Replace the store's map in one STM transaction. Used at boot to seed
-- the in-memory store from the persisted @watch_state.json@. Does NOT
-- persist (the caller is loading FROM disk).
seedWatchState :: WatchState -> Map ConversationKey Bool -> IO ()
seedWatchState ws m = atomically (writeTVar (wsVar ws) m)

-- | Snapshot the current map. Used by the save action.
snapshotWatch :: WatchState -> IO (Map ConversationKey Bool)
snapshotWatch ws = readTVarIO (wsVar ws)

-- | Look up whether watch mode is enabled for a conversation. 'False'
-- when the conversation has no entry (the default).
lookupWatch :: WatchState -> ConversationKey -> IO Bool
lookupWatch ws key = fromMaybe False . Map.lookup key <$> readTVarIO (wsVar ws)

-- | Toggle watch mode for a conversation. Returns the new state.
toggleWatch :: WatchState -> ConversationKey -> IO Bool
toggleWatch ws key = do
  -- Hold the lock through mutation+persist so no concurrent thread can
  -- mutate the TVar between our snapshot and our save (which would let a
  -- stale snapshot overwrite a newer on-disk write).
  withMVar (wsLock ws) $ \_ -> do
    newVal <- atomically $ do
      m <- readTVar (wsVar ws)
      let v = not (fromMaybe False (Map.lookup key m))
      writeTVar (wsVar ws) (Map.insert key v m)
      pure v
    persistWatch ws
    pure newVal

-- | Run the persist action (if any) after a successful mutation. A save
-- failure is logged to stderr and swallowed — the in-memory store stays
-- authoritative within the session; the next successful mutation will
-- retry the save (writing the full current map, so a missed save
-- self-heals). Mirrors 'Seal.Channels.Cursor.persistCursor'.
persistWatch :: WatchState -> IO ()
persistWatch ws =
  case wsSave ws of
    Nothing  -> pure ()
    Just act -> act `catch` \e ->
      dbg ("[watch] watch_state.json save failed: " <> T.pack (show (e :: SomeException)))

-- | Per-conversation set of non-focused sessions currently in a thinking
-- turn. Used to detect the thinking→idle transition so a watch
-- notification is sent exactly once per completed turn (not on every
-- idle activity for a session that was never thinking). Thread-safe via
-- 'TVar'.
type ThinkingTabs = TVar (Map ConversationKey (Set SessionId))

-- | Create a new empty thinking-tabs map.
newThinkingTabs :: IO ThinkingTabs
newThinkingTabs = newTVarIO Map.empty

-- | One live background (@/bg@) session owned by a conversation.
--
-- A bg session is a freshly minted, headless session (no tab) plus the
-- dedicated WS connection focused on it. The conversation's own
-- connection, focused session, and tab tracking are never involved.
data BgSession = BgSession
  { bgSid       :: !SessionId
    -- ^ The minted headless session the prompt runs on.
  , bgWs        :: !WsClient
    -- ^ The dedicated WS connection focused on 'bgSid'. Closing it is the
    -- only way to stop receiving that session's events.
  }

-- | The per-conversation background-session store. Each conversation's
-- list is in creation order (oldest first) so the per-conversation cap can
-- evict the oldest session when a new one is started. Thread-safe via
-- 'TVar'.
--
-- The store also remembers the session ids this conversation has owned for
-- a bounded window after they are retired ('bsKnown'). That memory is what
-- keeps a bg turn out of the watch-all-tabs path: 'BeActivity' is broadcast
-- to every subscriber, so the conversation's own connection receives
-- @harness-status idle@ / @tool-call@ for the bg session too -- possibly
-- after the bg connection's reader has already retired it. Without the
-- memory those late events would be classified as "not a bg session" and
-- produce a bogus "Tab ?" watch notification plus a duplicate reply.
data BgSessions = BgSessions
  { bsLive  :: TVar (Map ConversationKey [BgSession])
  , bsKnown :: TVar (Map ConversationKey [SessionId])
  }

-- | How many retired bg session ids a conversation remembers for the watch
-- exclusion. Bounded so a long-lived conversation cannot grow without
-- limit; the window only has to outlive one turn's activity broadcasts.
maxKnownBgSids :: Int
maxKnownBgSids = 32

-- | Create a new empty background-session store.
newBgSessions :: IO BgSessions
newBgSessions = BgSessions <$> newTVarIO Map.empty <*> newTVarIO Map.empty

-- | The conversation's live background sessions, oldest first.
bgSessionsFor :: BgSessions -> ConversationKey -> IO [BgSession]
bgSessionsFor bgs key =
  fromMaybe [] . Map.lookup key <$> readTVarIO (bsLive bgs)

-- | Does @sid@ belong to one of this conversation's background sessions
-- (live, or retired within the remembered window)? Used to keep bg turns
-- out of the watch-all-tabs path.
bgOwnsSession :: BgSessions -> ConversationKey -> SessionId -> IO Bool
bgOwnsSession bgs key sid =
  elem sid . fromMaybe [] . Map.lookup key <$> readTVarIO (bsKnown bgs)

-- | Register a background session at the end of its conversation's list
-- (creation order) and remember its id for the watch exclusion.
bgInsert :: BgSessions -> ConversationKey -> BgSession -> IO ()
bgInsert bgs key sess = do
  atomically (modifyTVar' (bsLive bgs)
    (Map.insertWith (flip (++)) key [sess]))
  atomically (modifyTVar' (bsKnown bgs)
    (Map.insertWith (\new old -> take maxKnownBgSids (new ++ filter (`notElem` new) old))
       key [bgSid sess]))

-- | Untrack a background session. Returns the session when it was tracked,
-- 'Nothing' when it was already gone (so retirements are idempotent).
-- Retiring does NOT forget the session id (see 'bsKnown'): late activity
-- events for it still must stay out of the watch path.
bgRemove :: BgSessions -> ConversationKey -> SessionId -> IO (Maybe BgSession)
bgRemove bgs key sid = atomically $ do
  let tv = bsLive bgs
  m <- readTVar tv
  let sessions = fromMaybe [] (Map.lookup key m)
      (dropped, kept) = partition ((== sid) . bgSid) sessions
      m' = case kept of
             [] -> Map.delete key m
             _  -> Map.insert key kept m
  writeTVar tv m'
  pure (case dropped of
          (s : _) -> Just s
          []      -> Nothing)

-- | Drop every pending ask registered for a session. A retired bg session
-- can no longer be answered, so its asks must not accumulate (or be
-- resolvable by a later button tap).
dropPendingAsks :: PendingAsks -> SessionId -> IO ()
dropPendingAsks pendingAsks sid =
  atomically (modifyTVar' (paStore pendingAsks) (Map.delete sid))

-- | A conversation's WS connection: the session its callback was built for,
-- the client, and the streaming state.
--
-- The bound session is part of the value because 'handleServerEvent' closes
-- over the focused session **by value**: a connection built for session A
-- keeps filtering for A however many FocusOps arrive. Re-targeting a
-- conversation therefore requires closing the connection and rebuilding it
-- (see 'ensureWsConn').
type WsConn = (SessionId, WsClient, StreamingState)

-- | Configuration for the generic loop.
data ChatChannelConfig = ChatChannelConfig
  { cccGateway     :: GatewayConfig
    -- ^ The gateway connection config (HTTP + WS endpoints).
  , cccStreamCfg   :: StreamProgressConfig
    -- ^ Rate-limiting config for streaming edits.
  , cccHttpManager :: Manager
    -- ^ The shared HTTP manager for gateway API calls.
  , cccNewSession :: Manager -> Text -> Value -> IO (Either Text Text)
    -- ^ @POST /api/sessions/new@. The seam the @/bg@ handler uses to mint
  , cccNow :: IO UTCTime
    -- ^ The clock the edit gate reads. Default 'getCurrentTime'. Tests
    -- override it with an advanceable clock so "once the interval elapses" is
    -- assertable without a real delay.
  , cccGetTranscript :: Manager -> Text -> SessionId -> IO (Either Text [Value])
    -- ^ @GET …\/transcript@. The seam @\/last@ and the focus block use, so
    -- both are testable against a stub; the default is 'httpGetTranscript'.
    -- Deliberately takes NO limit: /last reuses the same unbounded read
    -- 'sendLastReply' already performed on every /b, so it adds no new cost.
  , cccGetLists :: Manager -> Text -> IO (Either Text ListsJson)
    -- ^ @GET /api/lists@. The seam @/tab list@ uses to render rows; the
    -- default is 'httpGetLists'.
    -- the headless session; the default is 'httpNewSession'.
  , cccRebindNew :: Manager -> Text -> SessionId -> Value -> IO (Either Text NewSessionResult)
    -- ^ @POST /api/sessions/:id/new@ — mint a fresh session and rebind the
    -- tab bound to the given session, in ONE call. This is the seam @/new@
    -- uses when the conversation already has a session; the default is
    -- 'httpRebindNew'. Calling this *and* 'cccNewSession' would mint two
    -- sessions.
  , cccSetupRepo :: Manager -> Text -> SessionId -> Value -> IO (Either Text ())
    -- ^ @POST /api/sessions/:id/setup-repo@. The seam @/new -r@ uses to clone
    -- the repo into the NEW session's workdir; the default is 'httpSetupRepo'.
  , cccGetRepos :: Manager -> Text -> IO (Either Text [Value])
    -- ^ @GET /api/repos@. The seam @/new -r@ uses to resolve a registered
    -- repo id to its URL; the default is 'httpGetRepos'.
  , cccSendMessage :: Manager -> Text -> SessionId -> Maybe MessageSource -> [Text] -> Text -> IO (Either Text SendResult)
    -- ^ @POST /api/sessions/:id/send@. The seam the @/bg@ handler uses to
    -- deliver the prompt; the default is 'httpSend'.
  , cccStartWs :: Text -> Int -> WsEventCallback -> IO (Either Text WsClient)
    -- ^ Connect a WS client. The seam the @/bg@ handler uses for the bg
    -- session's dedicated connection; the default is 'startWsClient'.
  , cccGetQuestions :: Manager -> Text -> SessionId -> IO (Either Text [PendingQuestionJson])
    -- ^ @GET /api/sessions/:id/questions@. The seam @\/watch@ uses to tell
    -- a session that is waiting for input apart from one that merely
    -- finished: both surface as a @harness-status idle@ activity event. The
    -- default is 'httpGetQuestions'.
  , cccGetAttachmentLimits :: Manager -> Text -> IO (Either Text AttachmentLimitsWire)
    -- ^ @GET /api/settings/attachments@. The seam the attachment pre-check
    -- uses; the default is 'httpGetAttachmentLimits'. A failure is not fatal
    -- (the built-in defaults apply and the gateway still enforces the real
    -- ones), which is why this is 'Either' rather than a queue that must be
    -- primed.
  , cccUploadAttachment :: Manager -> Text -> SessionId -> Text -> Text -> BS.ByteString
      -> IO (Either Text Text)
    -- ^ @POST /api/sessions/:id/attachments@. The seam that stores one file in
    -- the session's working copy and returns its id; the default is
    -- 'httpUploadAttachment'.
  , cccAnswerQuestion :: Manager -> Text -> SessionId -> Text -> Text -> IO (Either Text Bool)
    -- ^ @POST /api/sessions/:id/questions/:qid/answer@. The seam used to
    -- answer a pending ask (text answer or button tap); the default is
    -- 'httpAnswerQuestion'. 'Right False' means the question was already
    -- answered/cancelled/unknown (the endpoint still returns 200), so the
    -- ask is resolved either way but the answer was not the one accepted.
  }

-- | Default config with sensible defaults.
defaultChatChannelConfig :: Manager -> GatewayConfig -> ChatChannelConfig
defaultChatChannelConfig mgr gw = ChatChannelConfig
  { cccGateway = gw
  , cccStreamCfg = defaultStreamProgressConfig
  , cccHttpManager = mgr
  , cccNewSession = httpNewSession
  , cccRebindNew = httpRebindNew
  , cccSetupRepo = httpSetupRepo
  , cccGetRepos = httpGetRepos
  , cccSendMessage = \m base sid mSrc ids body ->
      httpSendWithAttachments ids m base sid mSrc body
  , cccStartWs = startWsClient (gcWsSecure gw) (gcTlsCert gw) Nothing
  , cccGetAttachmentLimits = httpGetAttachmentLimits
  , cccUploadAttachment = httpUploadAttachment
  , cccAnswerQuestion = httpAnswerQuestion
  , cccGetQuestions = httpGetQuestions
  , cccGetTranscript = httpGetTranscript
  , cccGetLists = httpGetLists
  , cccNow = getCurrentTime
  }

-- | Debug log to stderr.
dbg :: Text -> IO ()
dbg msg = hPutStrLn stderr ("[chat-channel] " <> T.unpack msg)

-- | Run the generic chat-channel loop. Blocks until the channel's
-- 'ccReceive' returns EOF. Each conversation gets its own WS connection
-- for streaming.
runChatChannel :: ChatChannel c => ChatChannelConfig -> c -> WatchState -> IO ()
runChatChannel cfg chan watchState = do
  sessions <- newSessionMap
  -- Map of conversation keys to their WS client + streaming state.
  wsConns <- newTVarIO Map.empty :: IO (TVar (Map ConversationKey WsConn))
  pendingAsks <- newPendingAsks
  tabTracker <- newTVarIO Map.empty :: IO (TVar (Map ConversationKey (SessionId, [TabJson])))
  thinkingTabs <- newThinkingTabs
  bgSessions <- newBgSessions
  loop sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs
  where
    loop sessions wsConns pendingAsks bgSessions tabTracker ws tt = do
      mMsg <- ccReceive chan
      case mMsg of
        Nothing -> pure ()  -- EOF
        Just im@(InboundMessage src body mCbData _atts _replyTo) -> do
          dbg ("received: " <> body)
          let key = convKeyFromSource src
          case mCbData of
            Just cbData -> do
              -- Callback query (button tap): resolve to a pending ask,
              -- answer via HTTP, acknowledge, and remove keyboard.
              handleCallback cfg chan sessions pendingAsks bgSessions key src cbData
            Nothing ->
              -- Regular text message: route normally.
              handleInboundWithSource cfg chan sessions wsConns pendingAsks bgSessions tabTracker ws tt
                                      key (imReplyTo im) (Just src) (imAttachments im) body
          loop sessions wsConns pendingAsks bgSessions tabTracker ws tt

-- | 'handleInbound' with no channel provenance (for the tests and any caller
-- that has no 'MessageSource'). The live loop calls
-- 'handleInboundWithSource' with the inbound message's source.
handleInbound
  :: ChatChannel c
  => ChatChannelConfig -> c -> SessionMap
  -> TVar (Map ConversationKey WsConn)
  -> PendingAsks
  -> BgSessions
  -> TVar (Map ConversationKey (SessionId, [TabJson]))
  -> WatchState
  -> ThinkingTabs
  -> ConversationKey -> Text
  -> IO ()
handleInbound cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key =
  handleInboundWithSource cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs
                          key "" Nothing []

-- | Handle one inbound message with its authenticated channel provenance:
-- resolve the session, route, and dispatch. The source (when present) rides
-- along to the HTTP send so the gateway stamps the channel + user id into the
-- turn's transcript metadata.
handleInboundWithSource
  :: ChatChannel c
  => ChatChannelConfig -> c -> SessionMap
  -> TVar (Map ConversationKey WsConn)
  -> PendingAsks
  -> BgSessions
  -> TVar (Map ConversationKey (SessionId, [TabJson]))
  -> WatchState
  -> ThinkingTabs
  -> ConversationKey -> Text -> Maybe MessageSource -> [ReceivedAttachment] -> Text
  -> IO ()
handleInboundWithSource cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs
                        key replyTo mSrc attachments body = do
  let apiBase = gcApiBase (cccGateway cfg)
      mgr = cccHttpManager cfg
  -- Intercept /watch (and /watch on|off) before normal routing — it
  -- toggles per-conversation loop state, not a gateway command.
  if isWatchCommand body
    then do
      dbg ("[watch] /watch command received, key=" <> ckConv key)
      handleWatchToggle chan watchState key body
      -- When watch mode is turned ON, ensure a WS connection exists so
      -- the channel receives BeActivity events for all tabs. Without
      -- this, /watch as the first message would enable watch mode but
      -- never receive any events (no WS connection = no event source).
      watchOn <- lookupWatch watchState key
      dbg ("[watch] watchOn=" <> (if watchOn then "true" else "false") <> ", ensuring WS conn")
      when watchOn $
        void (resolveSession cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key)
    else do
      -- Exactly one route can carry files: a plain message, which 'sendPlain'
      -- handles. Every other route — a focus, an inject, a slash or tab
      -- command, /new, /bg, /last, an unparseable command — runs unchanged
      -- and says it ignored the files, because silence is not an acceptable
      -- outcome on any path (requirement 6). The /watch interceptor above
      -- reports its own, since it returns before reaching here.
      let noticeIfIgnored = unless (null attachments) $
            ccSendTo chan replyTo (notAttachedText (length attachments))
      case parseTabFocus body of
        Just idx -> do
          noticeIfIgnored
          handleFocus cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key idx
        Nothing -> case route body of
          Right (ChatFocus idx) -> do
            noticeIfIgnored
            handleFocus cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key idx
          Right (ChatInject idx payload) -> do
            noticeIfIgnored
            -- Send the payload to the target tab's session WITHOUT changing
            -- the focused tab (no FocusOp, no "focused tab N" confirmation).
            handleInject cfg chan mSrc idx payload
          Right ChatCurrentTab -> do
            noticeIfIgnored
            -- Send the current tab info via HTTP (the gateway routes /tab).
            mSid <- sessionLookup sessions key
            case mSid of
              Just sid -> do
                eResult <- cccSendMessage cfg mgr apiBase sid Nothing [] "/tab"
                case eResult of
                  Right sr -> ccSend chan (srResponse sr)
                  Left e -> ccSend chan ("error: " <> e)
              Nothing -> ccSend chan "no current tab"
          Right (ChatNewSession args) -> do
            noticeIfIgnored
            -- Create a new session via HTTP, update the session map.
            handleNewSession cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key args
          Right (ChatBackground prompt) -> do
            noticeIfIgnored
            -- Run the prompt in a freshly minted headless session. The
            -- conversation's focused session and tab list are untouched.
            handleBackground cfg chan pendingAsks bgSessions key mSrc prompt
          Right (ChatSlash _cmd) -> do
            noticeIfIgnored
            sendSlash cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key mSrc body
          Right (ChatTabCommand _) -> do
            noticeIfIgnored
            -- Tab commands go through the HTTP API (the gateway routes them).
            sendSlash cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key mSrc body
          Right ChatTabList -> do
            noticeIfIgnored
            handleTabList cfg chan
          Right (ChatLast args) -> do
            noticeIfIgnored
            mSid <- sessionLookup sessions key
            handleLast cfg chan mSid key args
          Right (ChatPlain text) -> do
            -- A plain message answers a pending ask from one of this
            -- conversation's background sessions, if there is one. Checked
            -- here (not before routing) so a /command is never consumed as an
            -- answer.
            -- (A plain message for the conversation's own session is forwarded
            -- to the gateway, which answers that session's pending ask itself —
            -- see 'answerPendingBgAsk'.)
            -- A message carrying files is never an answer to a pending
            -- question: a caption-less photo has an empty body, and handing ""
            -- to the answer path would resolve that question with a blank
            -- answer and drop the photo. The turn starts; the question stays
            -- open for the human's next text.
            consumed <- if null attachments
                          then answerPendingBgAsk cfg chan pendingAsks bgSessions key text
                          else pure False
            unless consumed $
              sendPlain cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs
                        key replyTo mSrc attachments text
          Left _ -> do
            noticeIfIgnored
            ccSend chan "error: invalid command"

-- | Handle a focus command: resolve the tab index to a session id via
-- @GET /api/tabs@, send a @FocusOp@ over WS, send "focused tab N" to the
-- platform, and optionally send the last assistant reply.
handleFocus
  :: ChatChannel c
  => ChatChannelConfig -> c -> SessionMap
  -> TVar (Map ConversationKey WsConn)
  -> PendingAsks
  -> BgSessions
  -> TVar (Map ConversationKey (SessionId, [TabJson]))
  -> WatchState
  -> ThinkingTabs
  -> ConversationKey -> TabIndex
  -> IO ()
handleFocus cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key idx = do
  let apiBase = gcApiBase (cccGateway cfg)
      mgr = cccHttpManager cfg
  eTabs <- httpGetTabs mgr apiBase
  case eTabs of
    Left e -> ccSend chan ("focus failed: " <> e)
    Right tabs ->
      case [ t | t <- tabs, tjIndex t == tabIndexToInt idx ] of
        [] -> ccSend chan "focus failed: tab index out of range"
        (tab : _) ->
          case tjSessionId tab of
            Nothing -> ccSend chan "focus failed: tab has no session"
            Just sidText -> case mkSessionId sidText of
              Left _ -> ccSend chan "focus failed: invalid session id"
              Right sid -> do
                -- Update the session map so subsequent messages route here.
                sessionInsert sessions key sid
                -- Track the focused session + current tab list for tab-close detection.
                atomically (modifyTVar' tabTracker (Map.insert key (sid, tabs)))
                -- Ensure a WS connection exists for this conversation.
                ensureWsConn cfg chan wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key sid
                -- Send "focused tab N" confirmation.
                ccSend chan ("focused tab " <> tabIndexToText idx)
                -- Then the same block /last would give for this tab, so the
                -- user lands knowing what state it is in. LastEmpty and a
                -- fetch failure stay silent: the focus succeeded, and a
                -- trailing "last failed:" would read as a failed focus.
                sendFocusBlock cfg chan idx sid

-- | Handle an inject command (@\/N payload@): resolve the tab index to a
-- session id via @GET /api/tabs@, then send the payload to that session
-- via @POST /api/sessions/:id/send@. Unlike 'handleFocus', this does NOT
-- change the focused tab, send a FocusOp over WS, update the session map,
-- send a "focused tab N" confirmation, or send the last assistant reply.
-- The payload is delivered to the target session; any response will be
-- visible when the user later focuses on that tab.
handleInject
  :: ChatChannel c
  => ChatChannelConfig -> c -> Maybe MessageSource -> TabIndex -> Text
  -> IO ()
handleInject cfg chan mSrc idx payload = do
  let apiBase = gcApiBase (cccGateway cfg)
      mgr = cccHttpManager cfg
  eTabs <- httpGetTabs mgr apiBase
  case eTabs of
    Left e -> ccSend chan ("inject failed: " <> e)
    Right tabs ->
      case [ t | t <- tabs, tjIndex t == tabIndexToInt idx ] of
        [] -> ccSend chan "inject failed: tab index out of range"
        (tab : _) ->
          case tjSessionId tab of
            Nothing -> ccSend chan "inject failed: tab has no session"
            Just sidText -> case mkSessionId sidText of
              Left _ -> ccSend chan "inject failed: invalid session id"
              Right sid -> do
                -- Send the payload to the target session via HTTP.
                -- Do NOT update the session map, send a FocusOp, or
                -- send a focus confirmation — the current focused tab
                -- is unchanged.
                eResult <- cccSendMessage cfg mgr apiBase sid mSrc [] payload
                case eResult of
                  Right sr | srKind sr == "error" -> ccSend chan (fromMaybe "error" (srError sr))
                  Right sr | not (T.null (srResponse sr)) -> ccSend chan (srResponse sr)
                  -- An answer-shaped payload that produced an empty reply
                  -- means no question was waiting: the text was taken as a
                  -- fresh prompt instead. Staying silent here (the old
                  -- behaviour) leaves the user believing they answered a
                  -- question that has since expired.
                  Right sr | srKind sr == "assistant"
                          , isAnswerShaped payload ->
                      ccSend chan ("/last " <> tabIndexToText idx
                                   <> " has no question waiting \8212 that message started a new turn")
                  Right _ -> pure ()  -- assistant response comes via WS
                  Left e -> ccSend chan ("error: " <> e)

-- | Could this injected payload plausibly be an answer to a question?
--
-- Narrow on purpose: a short, whitespace-free token (a number, @yes@, @no@). A
-- real prompt with no reply yet is also an empty @assistant@ response, and must
-- stay silent as it always has.
isAnswerShaped :: Text -> Bool
isAnswerShaped t =
  let s = T.strip t
  in not (T.null s) && T.length s <= 16 && not (T.any (== ' ') s)

-- | The usage line for a bare (or blank-prompt) @/bg@.
bgUsage :: Text
bgUsage = "usage: /bg <prompt>"

-- | The help text for @/bg@, rendered in the same style as 'watchHelp'.
bgHelp :: Text
bgHelp = T.unlines
  [ "Run a prompt in a fresh background session and post the reply here"
  , ""
  , "Usage: /bg <prompt>"
  , ""
  , "The background session is created headless: it never appears in Active"
  , "Tabs, and this conversation's focused session is left untouched. The"
  , "reply — and any question the turn asks — is posted to this conversation."
  , ""
  , "Options:"
  , "  -h, --help  Show this help"
  ]

-- | Is the @/bg@ argument the help flag?
isBgHelpArg :: Text -> Bool
isBgHelpArg arg = T.strip arg `elem` ["-h", "--help"]

-- | The short form of a session id used in @/bg@ confirmations — the same
-- 12-character prefix the session list renders.
shortSessionId :: SessionId -> Text
shortSessionId = T.take 12 . sessionIdText

-- | The maximum number of live background sessions a conversation may hold
-- at once. Bounds the connection leak when a bg turn never reports @idle@
-- (a provider-resolution failure never enters the turn bracket, and a
-- subscription refused by the broker's subscriber cap delivers nothing).
maxBgSessions :: Int
maxBgSessions = 4

-- | Handle @/bg <prompt>@: mint a headless session (no tab), open a
-- dedicated WS connection focused on it, register it, and run the prompt on
-- it. The reply is posted back to this conversation by
-- 'handleBgServerEvent'; the conversation's focused session, session map,
-- and tab tracking are never touched.
--
-- A blank prompt answers 'bgUsage' and creates nothing; @-h@ / @--help@
-- answers 'bgHelp' and creates nothing. Every failure (mint, connect, send)
-- closes whatever it opened, untracks the session, drops its pending asks,
-- and reports on the channel.
handleBackground
  :: ChatChannel c
  => ChatChannelConfig -> c -> PendingAsks -> BgSessions
  -> ConversationKey -> Maybe MessageSource -> Text
  -> IO ()
handleBackground cfg chan pendingAsks bgSessions key mSrc prompt
  | T.null (T.strip prompt) = ccSend chan bgUsage
  | isBgHelpArg prompt      = ccSend chan bgHelp
  | otherwise               = do
      let apiBase = gcApiBase (cccGateway cfg)
          mgr = cccHttpManager cfg
          gwCfg = cccGateway cfg
      -- (a) mint a headless session, (b) validate its id.
      eMinted <- cccNewSession cfg mgr apiBase (A.object ["headless" .= A.Bool True])
      case eMinted >>= mkSessionId of
        Left e -> ccSend chan ("bg session failed: " <> e)
        Right bgSid -> do
          -- (c) per-session streaming state + delivery flag.
          ss <- newStreamingState
          delivered <- newIORef (False, False)
          let callback =
                handleBgServerEvent cfg chan key pendingAsks bgSessions bgSid ss delivered
          -- (d) the dedicated connection for the bg session.
          eWs <- cccStartWs cfg (gcHost gwCfg) (gcWsPort gwCfg) callback
          case eWs of
            Left e -> ccSend chan ("bg session failed: " <> e)
            Right ws -> do
              -- (e) focus before registering or sending, so no turn event
              -- can arrive for an untracked session (which would leak the
              -- connection and skip the watch exclusion).
              wcFocus ws bgSid
              evictOldestBgSession pendingAsks bgSessions key
              bgInsert bgSessions key BgSession { bgSid = bgSid, bgWs = ws }
              -- (f) run the prompt on the bg session (never on the
              -- conversation's session) and confirm.
              eSent <- cccSendMessage cfg mgr apiBase bgSid mSrc [] prompt
              case eSent of
                Right sr | srKind sr /= "error" ->
                  ccSend chan ("bg session " <> shortSessionId bgSid <> " started")
                failure -> do
                  _ <- bgRemove bgSessions key bgSid
                  wcClose ws
                  dropPendingAsks pendingAsks bgSid
                  ccSend chan ("bg session failed: " <> bgSendFailure failure)
  where
    bgSendFailure (Left e)   = e
    bgSendFailure (Right sr) = fromMaybe "send failed" (srError sr)

-- | Enforce the per-conversation cap: when the conversation already holds
-- 'maxBgSessions' live bg sessions, retire the oldest one so a further
-- session can start.
evictOldestBgSession :: PendingAsks -> BgSessions -> ConversationKey -> IO ()
evictOldestBgSession pendingAsks bgSessions key = do
  existing <- bgSessionsFor bgSessions key
  when (length existing >= maxBgSessions) $
    case existing of
      (oldest : _) -> void (retireBgSession pendingAsks bgSessions key (bgSid oldest))
      []           -> pure ()

-- | Retire one background session: close its WS connection, untrack it, and
-- drop its pending asks. Returns 'True' when it was still tracked, so a
-- repeated @idle@ is a no-op.
retireBgSession
  :: PendingAsks -> BgSessions -> ConversationKey -> SessionId -> IO Bool
retireBgSession pendingAsks bgSessions key sid = do
  mSess <- bgRemove bgSessions key sid
  for_ mSess (wcClose . bgWs)
  dropPendingAsks pendingAsks sid
  pure (isJust mSess)

-- | The WS event handler for a background session's dedicated connection.
-- Acts only on events for 'bgSid':
--
-- * a @response@ 'SeEntry' — post the recorded reply to the conversation and
--   mark it delivered. Token deltas are deliberately not streamed for bg
--   turns (pre-regression parity: the reply arrives on the recorded entry).
-- * 'SeAsk' — render the question on the conversation (and register it as
--   pending, so a button tap can answer it).
-- * @tool-call@ activity — post the tool-progress line.
-- * @harness-status@ @idle@ — retire the session (close, untrack, drop its
--   asks) and report a turn that produced no reply.
-- * everything else (entry-updates, list snapshots, replay markers, other
--   sessions) — ignored.
handleBgServerEvent
  :: ChatChannel c
  => ChatChannelConfig -> c -> ConversationKey -> PendingAsks -> BgSessions
  -> SessionId -> StreamingState -> IORef (Bool, Bool) -> ServerEvent -> IO ()
handleBgServerEvent cfg chan key pendingAsks bgSessions bgSid ss delivered ev =
  case ev of
    SeEntry sid val
      | sid == bgSid -> case extractNoticeText val of
          Just notice -> do
            ccSend chan notice
            writeIORef delivered (True, True)
          Nothing -> case extractFailureHeadline val of
            Just headline -> do
              (_d, failed) <- readIORef delivered
              unless failed $
                ccSend chan ("bg session " <> shortSessionId bgSid <> " failed: " <> headline)
              writeIORef delivered (True, True)
            Nothing
              | extractDirection val == "response"
              , not (T.null (extractEntryText val)) -> do
                  handleEntry cfg chan ss val
                  modifyIORef' delivered (\(_, f) -> (True, f))
              | otherwise -> pure ()
    SeAsk sid val
      | sid == bgSid -> handleAsk cfg chan key pendingAsks sid val
    SeAskResolved _ val -> forgetAskByPrefix pendingAsks (extractAskId val)
    SeActivity sid val
      | sid == bgSid -> case extractActivityKind val of
          "tool-call" -> handleToolCallActivity cfg chan ss val
          "turn-error" -> do
            (_d, failed) <- readIORef delivered
            unless failed $ for_ (extractActivityHeadline val) $ \headline ->
              ccSend chan ("bg session " <> shortSessionId bgSid <> " failed: " <> headline)
            writeIORef delivered (True, True)
          "harness-status"
            | extractActivityStatus val == "idle" -> do
                -- The close trigger is harness-status idle only (not
                -- reply-delivered, which also fires at every turn end when
                -- sub-agent children keep the session thinking).
                wasTracked <- retireBgSession pendingAsks bgSessions key bgSid
                when wasTracked $ do
                  (wasDelivered, wasFailed) <- readIORef delivered
                  if wasDelivered
                    then unless wasFailed $ do
                      -- The reply was accumulated by 'handleEntry' but bg
                      -- idle retires the session WITHOUT going through
                      -- 'handleHarnessStatus', so nothing else would deliver
                      -- it: the single-bubble style never writes the answer
                      -- into the bubble (it must arrive as its own notifying
                      -- message). Send it here.
                      answer <- stripCursorText (cccStreamCfg cfg)
                                  <$> readIORef (ssAccumulated ss)
                      unless (T.null (T.strip answer)) $ ccSend chan answer
                    else ccSend chan ("bg session " <> shortSessionId bgSid
                                      <> " produced no reply")
          _ -> pure ()
    _ -> pure ()

-- | Ensure a WS connection exists for the conversation. If one exists,
-- send a FocusOp to change focus. If not, start a new WS connection with
-- the streaming event handler and send a FocusOp.
--
-- A connection is only reusable for the session it was built for.
-- 'handleServerEvent' closes over the focused session **by value**, so a
-- FocusOp cannot re-target the filter: an existing connection focused on
-- session A keeps dropping session B's entries and asks. Re-targeting
-- therefore closes the old connection and builds a new one whose callback
-- is bound to the new session.
ensureWsConn
  :: ChatChannel c
  => ChatChannelConfig -> c
  -> TVar (Map ConversationKey WsConn)
  -> PendingAsks
  -> BgSessions
  -> TVar (Map ConversationKey (SessionId, [TabJson]))
  -> WatchState
  -> ThinkingTabs
  -> ConversationKey -> SessionId
  -> IO ()
ensureWsConn cfg chan wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key sid = do
  conns <- readTVarIO wsConns
  dbg ("[watch] ensureWsConn key=" <> ckConv key <> " hasConn=" <> (case Map.lookup key conns of Just _ -> "true"; Nothing -> "false"))
  case Map.lookup key conns of
    Just (boundSid, ws, _)
      | boundSid == sid -> wcFocus ws sid  -- already connected; just change focus
      -- Re-target: the callback closed over 'boundSid' by value, so a
      -- FocusOp alone would leave this conversation deaf to 'sid'.
      | otherwise -> do
          atomically (modifyTVar' wsConns (Map.delete key))
          wcClose ws
          dbg ("[watch] ensureWsConn re-target " <> sessionIdText boundSid
               <> " -> " <> sessionIdText sid)
          connectWs
    Nothing -> do
      connectWs
  where
    -- Start a new WS connection whose event handler is bound to 'sid'.
    connectWs = do
      let gwCfg = cccGateway cfg
          callback = handleServerEvent cfg chan key wsConns pendingAsks
            bgSessions tabTracker watchState thinkingTabs sid
      eWs <- cccStartWs cfg (gcHost gwCfg) (gcWsPort gwCfg) callback
      case eWs of
        Left e -> dbg ("[watch] WS connect FAILED: " <> e)
        Right ws -> do
          ss <- newStreamingState
          atomically (modifyTVar' wsConns (Map.insert key (sid, ws, ss)))
          wcFocus ws sid

-- | The WS event handler: processes streaming events for one conversation.
-- Creates/edits/finalizes platform messages from entry-update/entry/activity
-- events.
handleServerEvent
  :: ChatChannel c
  => ChatChannelConfig -> c -> ConversationKey
  -> TVar (Map ConversationKey WsConn)
  -> PendingAsks
  -> BgSessions
  -> TVar (Map ConversationKey (SessionId, [TabJson]))
  -> WatchState
  -> ThinkingTabs
  -> SessionId -> ServerEvent -> IO ()
handleServerEvent cfg chan key wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs focusedSid ev = do
  -- Staleness guard: when the WS connection for this conversation has been
  -- re-targeted to a different session (the user changed focus via /N or
  -- sent a message that created a new session), this callback is stale —
  -- its 'focusedSid' no longer matches the 'boundSid' in 'wsConns'. A
  -- stale callback must not process events: the old streaming state has
  -- been replaced, and processing events here would send messages from
  -- the wrong session's accumulated text (e.g. a partial reply fragment
  -- arriving before the watch notification from the new connection).
  conns <- readTVarIO wsConns
  let isCurrent = case Map.lookup key conns of
        Just (boundSid, _, _) -> boundSid == focusedSid
        Nothing -> False
  when isCurrent $ case ev of
    SeEntryUpdate sid val
      | sid == focusedSid ->
          withStreamingState wsConns key (\ss -> handleEntryUpdate cfg chan ss val)
    SeEntry sid val
      | sid == focusedSid ->
          withStreamingState wsConns key (\ss -> handleEntry cfg chan ss val)
    SeActivity sid val
      | sid == focusedSid -> do
          dbg ("[watch] SeActivity focused sid=" <> sessionIdText sid <> " kind=" <> extractActivityKind val <> " status=" <> extractActivityStatus val)
          withStreamingState wsConns key (\ss -> handleActivity cfg chan ss val)
      | otherwise         -> do
          -- A background session's activity arrives on that session's own
          -- WS connection, but it can also be broadcast to this one. It
          -- must never reach the watch-all-tabs path: a bg turn is tracked
          -- by 'handleBgServerEvent', and a watch notification would emit
          -- a bogus "Tab ?" line plus a duplicate reply for every bg turn.
          isBg <- bgOwnsSession bgSessions key sid
          dbg ("[watch] SeActivity non-focused sid=" <> sessionIdText sid <> " focusedSid=" <> sessionIdText focusedSid <> " kind=" <> extractActivityKind val <> " status=" <> extractActivityStatus val <> " bg=" <> (if isBg then "true" else "false"))
          unless isBg $
            handleWatchActivity cfg chan key pendingAsks watchState thinkingTabs focusedSid sid val
    -- Tool-call events are BeActivity with kind="tool-call", broadcast
    -- by the server's aeOnToolCall hook. They arrive as SeActivity.
    -- handleActivity dispatches on kind internally.
    SeAsk sid val
      | sid == focusedSid -> handleAsk cfg chan key pendingAsks sid val
    -- A question answered/cancelled/timed out elsewhere (the web UI) is no
    -- longer answerable from this channel.
    SeAskResolved _ val -> forgetAskByPrefix pendingAsks (extractAskId val)
    SeLists val -> handleLists cfg chan key tabTracker watchState thinkingTabs val
    _ -> pure ()  -- ignore events for other sessions or irrelevant types

-- | Run an action with the conversation's streaming state, if it has a WS
-- connection (and therefore a state) at all.
withStreamingState
  :: TVar (Map ConversationKey WsConn)
  -> ConversationKey
  -> (StreamingState -> IO ())
  -> IO ()
withStreamingState wsConns key act = do
  conns <- readTVarIO wsConns
  for_ (Map.lookup key conns) (\(_, _, ss) -> act ss)

-- | Check whether the inbound body is a @/watch@ command (bare @/watch@,
-- or @/watch on@ / @/watch off@ / @/watch status@ / @/watch -h@). Pure.
isWatchCommand :: Text -> Bool
isWatchCommand body =
  case T.words (T.toLower (T.strip body)) of
    ["/watch"]           -> True
    ["/watch", "on"]     -> True
    ["/watch", "off"]    -> True
    ["/watch", "status"] -> True
    ["/watch", "-h"]     -> True
    _                    -> False

-- | Handle the @/watch@ slash command: toggle (or set) watch-all-tabs
-- mode for the conversation and send a confirmation to the platform.
-- @/watch@ toggles; @/watch on@ and @/watch off@ set explicitly;
-- @/watch status@ prints the current state; @/watch -h@ prints help.
handleWatchToggle
  :: ChatChannel c => c -> WatchState -> ConversationKey -> Text -> IO ()
handleWatchToggle chan watchState key body =
  case T.words (T.toLower body) of
    ["/watch", "on"]  -> setWatch True
    ["/watch", "off"] -> setWatch False
    ["/watch", "status"] -> do
      cur <- lookupWatch watchState key
      ccSend chan (watchStatusMsg cur)
    ["/watch", "-h"] -> ccSend chan watchHelp
    _ -> do  -- bare /watch — toggle
      cur <- lookupWatch watchState key
      dbg ("[watch] toggle: currently " <> (if cur then "on" else "off"))
      newVal <- toggleWatch watchState key
      ccSend chan (watchConfirm newVal)
  where
    setWatch v = do
      -- Hold the lock through mutation+persist (same reason as
      -- 'toggleWatch').
      withMVar (wsLock watchState) $ \_ -> do
        atomically (modifyTVar' (wsVar watchState) (Map.insert key v))
        persistWatch watchState
      ccSend chan (watchConfirm v)

-- | The confirmation message for a watch-mode change.
watchConfirm :: Bool -> Text
watchConfirm True =
  "watch mode enabled — you will be notified when a tab needs your input or finishes thinking"
watchConfirm False =
  "watch mode disabled"

-- | The status message for the current watch-mode state.
watchStatusMsg :: Bool -> Text
watchStatusMsg True  = "watch mode is on"
watchStatusMsg False = "watch mode is off"

-- | The help text for @/watch@, rendered in the same style as the
-- optparse-applicative help used by all other slash commands.
watchHelp :: Text
watchHelp = T.unlines
  [ "Toggle watch-all-tabs notifications for this conversation"
  , ""
  , "Usage: /watch [on|off|status]"
  , ""
  , "Available commands:"
  , "  on          Enable watch mode — notify when a tab needs input or finishes"
  , "  off         Disable watch mode"
  , "  status      Show the current watch mode state"
  , ""
  , "Options:"
  , "  -h          Show this help"
  , ""
  , "With no subcommand, /watch toggles the current state."
  ]

-- | Handle a @harness-status@ activity event for a non-focused session.
-- When watch mode is enabled for the conversation:
--
-- * @thinking@ — record the session as thinking (so we can detect the
--   transition to @idle@).
-- * @idle@ — if the session was previously thinking, remove it from the
--   thinking set and send a \"tab finished thinking\" notification with
--   the last assistant reply.
--
-- When watch mode is disabled, this is a no-op.
handleWatchActivity
  :: ChatChannel c
  => ChatChannelConfig -> c -> ConversationKey
  -> PendingAsks -> WatchState -> ThinkingTabs
  -> SessionId -> SessionId -> Value -> IO ()
handleWatchActivity cfg chan key pendingAsks watchState thinkingTabs _focusedSid sid val = do
  watchOn <- lookupWatch watchState key
  dbg ("[watch] handleWatchActivity sid=" <> sessionIdText sid <> " watchOn=" <> (if watchOn then "true" else "false"))
  when watchOn $ do
    let kind = extractActivityKind val
    dbg ("[watch] kind=" <> kind <> " status=" <> extractActivityStatus val)
    case kind of
      "harness-status" -> do
        let status = extractActivityStatus val
        case status of
          "thinking" -> do
            dbg ("[watch] adding to thinking set: sid=" <> sessionIdText sid)
            atomically (modifyTVar' thinkingTabs (Map.insertWith Set.union key (Set.singleton sid)))
          "idle" -> do
            wasThinking <- atomically $ do
              m <- readTVar thinkingTabs
              case Map.lookup key m of
                Just sids | sid `Set.member` sids -> do
                  let sids' = Set.delete sid sids
                  writeTVar thinkingTabs (if Set.null sids' then Map.delete key m else Map.insert key sids' m)
                  pure True
                _ -> pure False
            dbg ("[watch] idle received, wasThinking=" <> (if wasThinking then "true" else "false") <> " sid=" <> sessionIdText sid)
            when wasThinking $
              notifyWatchCompletion cfg chan pendingAsks sid
          _ -> pure ()
      _ -> pure ()

-- | A non-focused watched session just went idle. That single activity event
-- covers two very different situations, and the activity itself cannot tell
-- them apart:
--
-- * the turn finished normally, or
-- * the turn is blocked waiting for an ASK_HUMAN answer.
--
-- The gateway broadcasts @idle@ /before/ it blocks on the prompt
-- ('wrapCapsForAskStatus'), so a question may also be registered a moment
-- after the event. Ask the gateway for the session's pending questions, with a
-- short bounded re-check to cover that ordering, then send the one
-- notification that matches.
--
-- The pending-ask store doubles as the dedupe: a question already registered
-- for this session has been announced, so a later idle must not announce it
-- again. It is cleared by the normal resolve paths
-- ('SeAskResolved' -> 'forgetAskByPrefix', 'answerAsk' -> 'forgetAsk').
notifyWatchCompletion
  :: ChatChannel c
  => ChatChannelConfig -> c -> PendingAsks -> SessionId -> IO ()
notifyWatchCompletion cfg chan pendingAsks sid = do
  mQ <- pollForQuestion cfg sid 5
  case mQ of
    Just q -> do
      known <- asksFor pendingAsks sid
      unless (any ((== pqjId q) . paAskId) known) $ do
        -- Register the question so a plain-text reply can answer it: the
        -- gateway's focus filter means a non-focused ask never reaches
        -- 'handleAsk', which is what normally registers one.
        registerWatchedAsk pendingAsks sid q
        header <- watchHeader cfg sid "needs your input"
        ccSend chan (header <> ":\n" <> formatAsk (pqjQuestion q) (decodeOptions q))
    Nothing ->
      sendWatchNotification cfg chan sid

-- | Poll the session's pending questions up to @n@ times, 100 ms apart, and
-- return the oldest if one appears. Bounded so a watched idle cannot stall the
-- WS reader for long. Any transport failure counts as "no question" (the
-- notification is then the ordinary finished one), matching
-- 'sendWatchNotification''s tolerance for gateway failures.
pollForQuestion
  :: ChatChannelConfig -> SessionId -> Int -> IO (Maybe PendingQuestionJson)
pollForQuestion cfg sid = go
  where
    mgr = cccHttpManager cfg
    apiBase = gcApiBase (cccGateway cfg)
    go 0 = pure Nothing
    go k = do
      eQs <- cccGetQuestions cfg mgr apiBase sid
      case eQs of
        Right (q : _) -> pure (Just q)
        _ -> do
          threadDelay 100_000
          go (k - 1 :: Int)

-- | The pending asks registered for one session.
asksFor :: PendingAsks -> SessionId -> IO [PendingAsk]
asksFor pendingAsks sid =
  fromMaybe [] . Map.lookup sid <$> readTVarIO (paStore pendingAsks)

-- | Register a question discovered by the watch path, so a plain-text reply can
-- answer it. Mirrors 'handleAsk''s registration (newest first, monotonic
-- sequence number).
registerWatchedAsk :: PendingAsks -> SessionId -> PendingQuestionJson -> IO ()
registerWatchedAsk pendingAsks sid q = do
  seqNo <- atomically $ do
    n <- readTVar (paNext pendingAsks)
    writeTVar (paNext pendingAsks) (n + 1)
    pure n
  let entry = PendingAsk
        { paAskId = pqjId q
        , paKind = pqjKind q
        , paOptions = decodeOptions q
        , paWatched = True
        , paSeq = seqNo
        }
  atomically (modifyTVar' (paStore pendingAsks) (Map.insertWith (++) sid [entry]))

-- | Decode a watched question's option objects with the same decoder the
-- @ask@ event uses, so rendering and numeric-answer resolution agree.
decodeOptions :: PendingQuestionJson -> [QuestionOption]
decodeOptions q = extractAskOptions (A.object ["options" .= A.Array (V.fromList (pqjOptions q))])

-- | The @\"Tab N (title)\"@ prefix for a watch notification, resolved from the
-- gateway. Falls back to @?@ / the session id when a lookup fails, so a
-- notification is never dropped just because a gateway call did.
watchHeader :: ChatChannelConfig -> SessionId -> Text -> IO Text
watchHeader cfg sid suffix = do
  let mgr = cccHttpManager cfg
      apiBase = gcApiBase (cccGateway cfg)
      sidText = sessionIdText sid
  tabIdx <- do
    eTabs <- httpGetTabs mgr apiBase
    pure $ case eTabs of
      Right tabs -> case [ t | t <- tabs, tjSessionId t == Just sidText ] of
        (t : _) -> case mkTabIndex (tjIndex t) of
          Right idx -> tabIndexToText idx
          Left _    -> T.pack (show (tjIndex t))
        [] -> "?"
      Left _ -> "?"
  title <- do
    eSessions <- httpGetSessions mgr apiBase
    pure $ case eSessions of
      Right sessions -> case [ s | s <- sessions, sessionJsonId s == Just sidText ] of
        (s : _) -> sessionDisplayTitle s
        []      -> sidText
      Left _ -> sidText
  pure ("\x1F4D4 Tab " <> tabIdx <> " (" <> title <> ") " <> suffix)

-- | Send a \"tab finished thinking\" notification to the channel. Fetches
-- the tab list (to resolve the tab label) and the transcript (to get the
-- last assistant reply). If either fetch fails, the notification is still
-- sent with whatever information is available — the notification must not
-- be silently dropped just because a gateway call failed.
sendWatchNotification
  :: ChatChannel c
  => ChatChannelConfig -> c -> SessionId -> IO ()
sendWatchNotification cfg chan sid = do
  let apiBase = gcApiBase (cccGateway cfg)
      mgr = cccHttpManager cfg
      sidText = sessionIdText sid
  dbg ("[watch] sendWatchNotification sid=" <> sidText)
  -- Resolve the tab index (for the "Tab N" prefix) from GET /api/tabs,
  -- and the session display title (the same label the web frontend's
  -- sidebar shows) from GET /api/sessions. The title cascade mirrors
  -- the frontend's sessionDisplayTitle: description, autoSummary,
  -- firstMessageSnippet, agent, short id.
  tabIdx <- do
    eTabs <- httpGetTabs mgr apiBase
    case eTabs of
      Right tabs ->
        case [ t | t <- tabs, tjSessionId t == Just sidText ] of
          (t : _) -> pure (case mkTabIndex (tjIndex t) of
            Right idx -> tabIndexToText idx
            Left _    -> T.pack (show (tjIndex t)))
          []      -> pure "?"
      Left _ -> pure "?"
  sessionTitle <- do
    eSessions <- httpGetSessions mgr apiBase
    case eSessions of
      Right sessions ->
        case [ s | s <- sessions, sessionJsonId s == Just sidText ] of
          (s : _) -> pure (sessionDisplayTitle s)
          []      -> pure sidText
      Left _ -> pure sidText
  -- One fetch serves both the reply and the tool line. The reply is still
  -- rendered by 'lastAssistantText' (T.concat), unchanged, so the pre-existing
  -- watch assertions hold byte for byte; the tool line is only consulted when
  -- there is no text.
  eEntries <- cccGetTranscript cfg mgr apiBase sid
  let entries = either (const []) id eEntries
      (notices, mReply, mFailure, turnEntries) = latestTurnOutcome entries
      mTool = mostRecentToolLine (assistantItems turnEntries)
  dbg ("[watch] notification tabIdx=" <> tabIdx <> " sessionTitle=" <> sessionTitle <> " hasReply=" <> (case mReply of Just _ -> "true"; Nothing -> "false"))
  let header = "\x1F4D4 Tab " <> tabIdx <> " (" <> sessionTitle <> ") finished thinking"
      noticeLine = T.intercalate "\n"
  case (notices, mReply, mFailure) of
    (ns@(_:_), Just reply, _) | not (T.null reply) ->
      ccSend chan (header <> ":\n" <> noticeLine ns <> "\n\n" <> reply)
    (ns@(_:_), _, _) -> ccSend chan (header <> ":\n" <> noticeLine ns)
    ([], Just reply, _) | not (T.null reply) -> ccSend chan (header <> ":\n" <> reply)
    ([], Nothing, Just headline) -> ccSend chan (header <> ":\nTurn failed \8212 " <> headline)
    _ -> case mTool of
      Just line -> ccSend chan (header <> ":\n" <> line)
      Nothing -> ccSend chan (header <> ":\nno reply and no tool ran \8212 /last " <> tabIdx)

-- | Extract the @id@ field from a session info JSON object (from
-- @GET /api/sessions@). Returns 'Nothing' when the field is missing or
-- not a string. Pure.
sessionJsonId :: Value -> Maybe Text
sessionJsonId (A.Object o) = asText =<< KeyMap.lookup (Key.fromText "id") o
sessionJsonId _ = Nothing

-- | Derive the display title from a session info JSON object, mirroring
-- the web frontend's @sessionDisplayTitle@ cascade:
-- @description -> autoSummary -> firstMessageSnippet -> agent -> short id@.
-- Pure.
sessionDisplayTitle :: Value -> Text
sessionDisplayTitle val =
  case val of
    A.Object o ->
      fromMaybe (shortId o) (firstNonEmpty
        [ asText =<< KeyMap.lookup (Key.fromText "description") o
        , asText =<< KeyMap.lookup (Key.fromText "auto_summary") o
        , asText =<< KeyMap.lookup (Key.fromText "autoSummary") o
        , asText =<< KeyMap.lookup (Key.fromText "first_message_snippet") o
        , asText =<< KeyMap.lookup (Key.fromText "firstMessageSnippet") o
        , asText =<< KeyMap.lookup (Key.fromText "agent") o
        ])
    _ -> "?"
  where
    firstNonEmpty = foldr (\m acc -> case m of
      Just t | not (T.null t) -> Just t
      _                       -> acc) Nothing
    shortId o =
      maybe "?" (T.take 12)
        (asText =<< KeyMap.lookup (Key.fromText "id") o)


-- | Handle an @entry-update@ event: create or edit the streaming bubble.
handleEntryUpdate
  :: ChatChannel c
  => ChatChannelConfig -> c -> StreamingState -> Value -> IO ()
handleEntryUpdate cfg chan ss val = do
  let streamCfg = cccStreamCfg cfg
      text = extractEntryText val
      turnText = extractTurnText val
  unless (T.null text) $ do
    -- Post-finalize guard (issue #198 follow-up): a late
    -- entry-update can arrive AFTER the turn's recorded entry
    -- (the server's streaming path and the post-turn broadcast
    -- are unsynchronized). Editing now would overwrite the
    -- finalized text and re-add the cursor. Ignore updates
    -- entirely while the turn is finalized.
    finalized <- readIORef (ssFinalized ss)
    unless finalized $ do
      -- The separate-messages style treats the accumulator as the live text
      -- of the bubble it is growing, so it tracks the newest frame. The
      -- single-bubble style must NOT: its accumulator holds the recorded
      -- answers (the text of the NOTIFYING final message), and a frame
      -- previews the same response, so writing it here duplicates the answer.
      when (ccProgressStyle chan == PsSeparateMessages) $
        writeIORef (ssAccumulated ss) text
      -- Single-edited-bubble style: one message per turn, edited in place.
      -- The frame's turn text is the whole turn so far, so it is the sole
      -- body; tool lines are spliced into it at their recorded offsets.
      -- Live-edit only an existing progress bubble. Creating one here would
      -- put the answer text in a bubble that is then edited rather than
      -- sent, which does not notify - and a plain answer must notify. A
      -- bubble exists only once a tool has run this turn.
      --
      -- The frame is also NOT folded into the answer accumulator: an
      -- entry-update previews the same response its recorded entry will
      -- carry, so accumulating both would duplicate the answer.
      when (ccProgressStyle chan == PsSingleBubble) $ do
        hasBubble <- isJust <$> readIORef (ssMsgId ss)
        when hasBubble $ do
          open <- editGateOpen cfg chan ss
          when open $ do
            edited <- updateBubble cfg chan ss
              (spliceContent ss (Just (if T.null turnText then "" else addCursor (cccStreamCfg cfg) turnText)))
            -- This branch only runs when a bubble exists, so it is always an
            -- edit, never a create.
            when edited (markBubbleEdited cfg ss)
      -- Separate-messages style: stream a growing bubble per segment.
      when (ccProgressStyle chan == PsSeparateMessages && ccSupportsStreaming chan) $ do
        now <- cccNow cfg
        mLastEdit <- readIORef (ssLastEdit ss)
        mMsgId <- readIORef (ssMsgId ss)
        -- Gate on NEW text since the last edit, not the total length
        -- (issue #198, part 3). The accumulator only grows within a
        -- response, so a total-length threshold degenerates to an edit
        -- on EVERY frame once the text passes spcBufferThreshold —
        -- one outbound platform edit per arriving WS frame (the
        -- 'lots of small updates' flood). Measuring the delta since
        -- the last edit keeps the cadence the config intends: an edit
        -- per interval, or per 80 NEW codepoints, whichever first.
        lastLen <- readIORef (ssLastLen ss)
        when (shouldEdit streamCfg now mLastEdit (T.length text - lastLen)) $ do
          let content = addCursor streamCfg text
          case mMsgId of
            Nothing -> do
              mId <- ccSendWithId chan content
              case mId of
                Just id' -> do
                  writeIORef (ssMsgId ss) (Just id')
                  writeIORef (ssLastEdit ss) (Just now)
                  writeIORef (ssLastLen ss) (T.length text)
                Nothing -> pure ()
            Just id' -> do
              ok <- ccEditMessage chan id' content
              when ok $ do
                writeIORef (ssLastEdit ss) (Just now)
                writeIORef (ssLastLen ss) (T.length text)

-- | Render the single-edited-bubble body for the state's committed data.
-- The text argument is what to use as the body when the state has no
-- accumulated frame text (the recorded entry, for a turn that never
-- streamed); otherwise the accumulated frame text wins, because it is the
-- whole turn so far and therefore the most current view.
spliceContent :: StreamingState -> Maybe Text -> IO Text
spliceContent ss mPreview = do
  splices <- readIORef (ssSplices ss)
  accum <- readIORef (ssAccumulated ss)
  pure (bubbleText splices (fromMaybe accum mPreview) "")

-- | Create the turn's bubble on first use, then edit it. Returns 'True' when
-- the content is on the platform (created or edited).
--
-- A failed EDIT deliberately does NOT fall back to sending a fresh message:
-- the answer is delivered separately by 'finalizeSingleBubble', the body here
-- is tool progress only, and a fresh send would both notify (the thing this
-- style exists to avoid) and repeat on every later event. The next frame,
-- tool call or idle re-renders the whole body from 'ssSplices' /
-- 'ssAccumulated', which an edit never modifies - so nothing is lost.
-- | The single-bubble edit gate. One shared bucket per conversation, so the
-- frame and tool sources together cannot exceed one edit per interval.
-- Interval-only: the separate-messages path's 'shouldEdit' is an @||@ whose
-- 80-codepoint branch fires on every frame, which is unbounded.
editGateOpen
  :: ChatChannel c
  => ChatChannelConfig -> c -> StreamingState -> IO Bool
editGateOpen cfg chan ss = do
  now <- cccNow cfg
  mLast <- readIORef (ssLastBubbleEdit ss)
  let intervalMs = ccEditIntervalMs chan
      elapsedMs = case mLast of
        Nothing  -> intervalMs          -- no edit yet this turn: edit now
        Just last' ->
          round (realToFrac (diffUTCTime now last') * (1000 :: Double))
  pure (elapsedMs >= intervalMs)

-- | Record that an edit landed, opening a fresh interval.
markBubbleEdited
  :: ChatChannelConfig -> StreamingState -> IO ()
markBubbleEdited cfg ss = do
  now <- cccNow cfg
  writeIORef (ssLastBubbleEdit ss) (Just now)

updateBubble
  :: ChatChannel c
  => ChatChannelConfig -> c -> StreamingState -> IO Text -> IO Bool
updateBubble cfg chan ss mkContent = do
  content <- mkContent
  over <- shouldFallBackToChunks cfg chan content
  if over then pure False else do
      mMsgId <- readIORef (ssMsgId ss)
      case mMsgId of
        Nothing -> do
          -- Prefer a SILENT create: a turn's progress should be visible
          -- without pinging the human, so a tool turn notifies exactly once
          -- (the answer) rather than once for the bubble too. A channel that
          -- cannot send silently returns 'Nothing' and we fall back to the
          -- notifying send, so progress is never lost.
          mSilent <- ccSendWithIdSilently chan content
          mId <- case mSilent of
            Just i  -> pure (Just i)
            Nothing -> ccSendWithId chan content
          for_ mId (writeIORef (ssMsgId ss) . Just)
          pure (isJust mId)
        Just id' -> do
          ok <- ccEditMessage chan id' content
          unless ok $ do
            -- Do NOT send a fresh message. Three reasons, all load-bearing:
            --
            -- * the answer is delivered separately by 'finalizeSingleBubble',
            --   and this body is tool progress only, so nothing is lost;
            -- * a fresh send NOTIFIES, which is the very thing this style
            --   exists to avoid;
            -- * the returned id used to be discarded, so 'ssMsgId' kept
            --   naming the dead message and every later tool call re-sent the
            --   entire body - an unbounded notifying loop, not one duplicate.
            --
            -- The next frame, tool call or idle re-renders the whole body from
            -- 'ssSplices'/'ssAccumulated', which an edit never modifies.
            dbg "[bubble] edit failed; leaving the bubble for the next event"
          pure ok

-- | Merge one recorded response into the turn's answer.
--
-- Two things can happen, and they are easy to confuse:
--
-- * the same response arrives again / later text extends the previous one
--   (the gateway's accumulator is turn-scoped, so a second response's text can
--   already contain the first). The previous contribution is REPLACED, so the
--   overlap is not concatenated twice;
-- * a genuinely new segment arrives (a @StopMaxTokens@ continuation, which
--   does not contain the earlier text). It is APPENDED.
--
-- @prev@ is the text of the previous entry, already folded into @accum@; it is
-- what must be dropped before adding @next@.
mergeAnswer :: Text -> Text -> Text -> Text
mergeAnswer accum prev next
  | T.null next = accum
  | T.null accum = next
  -- The new text extends / repeats the previous entry: swap the old
  -- contribution for the new one.
  | not (T.null prev), prev `T.isPrefixOf` next = dropSuffix prev accum <> next
  -- A fresh segment.
  | otherwise = accum <> "\n\n" <> next
  where
    dropSuffix suf t = case T.stripSuffix suf t of
      Just before -> T.dropWhileEnd (== '\n') before
      Nothing     -> t

-- | Strip the streaming cursor from a finished body. Mirrors the cursor
-- handling the edited-bubble path uses, without importing the config type
-- into this helper's signature.
stripCursorText :: StreamProgressConfig -> Text -> Text
stripCursorText = stripCursor

-- | Deliver the turn's final body. Normally that is one more edit of the
-- bubble. When the body has outgrown a single platform message there is no
-- message left to edit, so the text is sent once through the channel's
-- chunking path (the same path every ordinary long reply takes).
--
-- Deliberately called only at turn end: sending from the overflow branch of
-- 'updateBubble' would re-send the whole body on every frame, entry and
-- idle - one full-text delivery per event instead of one per turn.
finalizeSingleBubble
  :: ChatChannel c
  => ChatChannelConfig -> c -> StreamingState -> IO ()
finalizeSingleBubble cfg chan ss = do
  -- 1. Close the progress bubble: strip the cursor so a half-typed preview
  --    does not linger. The bubble holds tool progress only.
  mBubble <- readIORef (ssMsgId ss)
  let hadBubble = isJust mBubble
  when (isJust mBubble) $ do
    body <- spliceContent ss (Just "")
    over <- shouldFallBackToChunks cfg chan body
    if over
      then do
        -- The body outgrew one message. Abandoning the bubble mid-turn used
        -- to leave a truncated prefix frozen on screen WITH a streaming
        -- cursor, which reads as "still working" forever. Replace it with one
        -- deliberate closing line instead; the full text arrives below via
        -- the chunked send path.
        dbg ("[bubble] progress body over limit ("
             <> T.pack (show (T.length body)) <> " chars); closing it")
        case mBubble of
          Just id' -> void (ccEditMessage chan id' overLimitCloseText)
          Nothing  -> pure ()
        writeIORef (ssMsgId ss) Nothing
      else void (updateBubble cfg chan ss (pure body))
  -- 2. Deliver the answer as its own message. This is what notifies the
  --    human: an edit never does.
  answer <- stripCursorText (cccStreamCfg cfg) <$> readIORef (ssAccumulated ss)
  dbg ("[bubble] delivering final answer as a new message ("
       <> T.pack (show (T.length answer)) <> " chars)")
  if T.null (T.strip answer)
    then
      -- A tools-only turn has no answer to deliver. Without this it would
      -- notify ZERO times - the bubble is silent and edits are silent - which
      -- would break the rule that the last message before idle notifies.
      -- Send a short close notice so every turn notifies exactly once.
      when hadBubble $ ccSend chan closeNoticeText
    else ccSend chan answer

-- | The single line an over-limit progress bubble is closed with. Kept short
-- so it always fits in one platform message.
overLimitCloseText :: Text
overLimitCloseText = "turn finished - answer below"

-- | The notifying message sent when a turn produced progress but no answer
-- text, so that a tools-only turn still notifies exactly once.
closeNoticeText :: Text
closeNoticeText = "turn finished"

-- | Is the rendered body larger than the platform can hold in one message?
-- When it is, the single-bubble style gives up on editing and lets the final
-- delivery go through the channel's chunked send path.
shouldFallBackToChunks :: ChatChannel c => ChatChannelConfig -> c -> Text -> IO Bool
shouldFallBackToChunks _cfg chan content =
  pure (maybe False (T.length content >) (ccChunkLimit chan))

-- | Finalize the current streaming bubble for one conversation: edit it
-- without the cursor (or, if the edit fails, send the full text as a new
-- message), then reset the bubble state so the next entry-update starts
-- a fresh bubble. Does nothing when no bubble exists or nothing was
-- streamed. When @markFinal@ is 'True' (the turn's recorded response
-- entry — the definitive delivery), sets 'ssFinalized' so late
-- entry-updates are ignored until the next turn starts.
finalizeBubble
  :: ChatChannel c
  => ChatChannelConfig -> c -> StreamingState -> Text -> Bool -> IO ()
finalizeBubble cfg chan ss text markFinal = do
  let streamCfg = cccStreamCfg cfg
      finalText = stripCursor streamCfg text
  mMsgId <- readIORef (ssMsgId ss)
  delivered <- case mMsgId of
    Nothing -> isJust <$> ccSendWithId chan finalText
    Just id' -> do
      ok <- ccEditMessage chan id' finalText
      if ok
        then pure True
        else isJust <$> ccSendWithId chan finalText
  when (markFinal && delivered) $ writeIORef (ssFinalized ss) True
  resetStreamingState ss

-- | Handle an @entry@ event (complete transcript entry): finalize the
-- streaming bubble with the definitive text (mark the turn final).
handleEntry
  :: ChatChannel c
  => ChatChannelConfig -> c -> StreamingState -> Value -> IO ()
handleEntry cfg chan ss val = do
  -- A broker notice (no direction, our id prefix) is a plain line for the
  -- person and must not touch the streaming state. Response entries keep
  -- their existing finalization path; request entries are skipped.
  let direction = extractDirection val
  case extractNoticeText val of
    Just notice -> ccSend chan notice
    Nothing -> when (direction == "response") $ do
      let text = extractEntryText val
      unless (T.null text) $ do
        -- The recorded entry is the definitive delivery: mark the turn
        -- finalized so late entry-updates are ignored. For non-streaming
        -- channels, the recorded entry's text is the authoritative full
        -- response — send it even if we already sent the accumulated text
        -- via idle (the recorded entry is the canonical source). Skip if
        -- we already delivered via finalizeBubble (mMsgId was set and
        -- finalized).
        alreadyDelivered <- readIORef (ssFinalized ss)
        unless alreadyDelivered $
          case ccProgressStyle chan of
            -- Single bubble: the recorded entry is the authoritative text. It
            -- arrives before the tool dispatch, so committing it here means the
            -- bubble always shows exact text rather than a throttled prefix.
            -- No finalization latch: later segment frames must still be able to
            -- extend the bubble.
            -- The answer is accumulated, not written into the progress
            -- bubble: the bubble is a separate message that gets edited (no
            -- notification), while the answer must arrive as a NEW message so
            -- the human is notified. Response entries are appended because a
            -- turn can record several (a StopMaxTokens continuation).
            PsSingleBubble -> do
              accum <- readIORef (ssAccumulated ss)
              prev <- readIORef (ssLastEntry ss)
              writeIORef (ssLastEntry ss) text
              writeIORef (ssAccumulated ss) (mergeAnswer accum prev text)
            PsSeparateMessages -> finalizeBubble cfg chan ss text True

-- | Handle an @activity@ event: if harness-status is idle, finalize any
-- in-progress streaming bubble.
handleActivity
  :: ChatChannel c
  => ChatChannelConfig -> c -> StreamingState -> Value -> IO ()
handleActivity cfg chan ss val =
  case extractActivityKind val of
    "harness-status" -> handleHarnessStatus cfg chan ss val
    "tool-call" -> handleToolCallActivity cfg chan ss val
    _ -> pure ()

-- | Handle a @harness-status@ activity: on @thinking@ (turn start),
-- clear the finalized flag so the new turn streams. On @idle@ (turn
-- end), finalize any in-progress streaming bubble with the accumulated
-- text (a safety net — the recorded entry is the normal finalize path)
-- and reset all streaming state.
handleHarnessStatus
  :: ChatChannel c
  => ChatChannelConfig -> c -> StreamingState -> Value -> IO ()
handleHarnessStatus cfg chan ss val =
  case extractActivityStatus val of
    "thinking" ->
      -- Turn start: clear the finalized flag so the new turn streams.
      writeIORef (ssFinalized ss) False
    "idle" -> do
      case ccProgressStyle chan of
        -- Single bubble: a final edit with the cursor stripped. The recorded
        -- entry already committed the exact text, so this only clears the
        -- cursor and closes the turn; a withheld idle (running background
        -- children) leaves complete, un-cursored text behind.
        PsSingleBubble -> do
          alreadyFinal <- readIORef (ssFinalized ss)
          unless alreadyFinal $
            finalizeSingleBubble cfg chan ss
        PsSeparateMessages -> do
          mMsgId <- readIORef (ssMsgId ss)
          accum <- readIORef (ssAccumulated ss)
          -- For non-streaming channels the accumulated text is the full
          -- response. Send it as a new message (mMsgId is Nothing because no
          -- streaming bubble was created). For streaming channels, only
          -- finalize if there's an active streaming bubble (mMsgId is Just).
          when (not (T.null accum) &&
                (not (ccSupportsStreaming chan) || isJust mMsgId)) $
            finalizeBubble cfg chan ss accum False
      resetStreamingState ss
      writeIORef (ssFinalized ss) True
    _ -> pure ()

-- | Handle a @tool-call@ activity: finalize the current text bubble
-- (segment break — the pre-tool text stays its own message, and the
-- next entry-update starts a NEW bubble below the tool line), then send
-- the tool-progress line as its own platform message.
handleToolCallActivity
  :: ChatChannel c
  => ChatChannelConfig -> c -> StreamingState -> Value -> IO ()
handleToolCallActivity cfg chan ss val = do
  -- Segment break (issue #198 follow-up, symptom 1): the pre-tool
  -- streamed text and the post-tool streamed text must be SEPARATE
  -- platform messages, with the tool line between them. Without this,
  -- the next entry-update edits the pre-tool bubble (ssMsgId is still
  -- set) and appends the post-tool text onto the pre-tool text.
  case ccProgressStyle chan of
    PsSingleBubble -> case extractToolName val of
      Nothing -> pure ()
      Just toolName -> do
        -- Record the tool line with the offset it fired at, then re-render
        -- the one bubble. This keeps the line in its true place in the
        -- turn's text stream instead of appending it at the end, and it
        -- produces no new notification.
        accum <- readIORef (ssAccumulated ss)
        let mInput = extractToolInput val
            line = formatToolLine mempty toolName (fromMaybe "" mInput)
        modifyIORef' (ssSplices ss) (<> [(T.length accum, line)])
        -- Gated on the SAME bucket as the frame path. The first tool call of a
        -- turn is the bubble's create ('hasBubble' is false, so this branch's
        -- edit creates it via 'updateBubble'); a create does not consume the
        -- bucket, so the first real edit after it lands immediately.
        hadBubble <- isJust <$> readIORef (ssMsgId ss)
        open <- editGateOpen cfg chan ss
        when open $ do
          edited <- updateBubble cfg chan ss (spliceContent ss (Just ""))
          -- A CREATE is not an edit: it does not consume the bucket, so the
          -- next event can edit immediately and the progress becomes visible
          -- straight away.
          when (edited && hadBubble) (markBubbleEdited cfg ss)
    PsSeparateMessages -> do
      mMsgId <- readIORef (ssMsgId ss)
      accum <- readIORef (ssAccumulated ss)
      -- For non-streaming channels, finalize when there's accumulated text
      -- even without a streaming bubble (mMsgId is Nothing). For streaming
      -- channels, only finalize when there's an in-progress bubble.
      when (not (T.null accum) &&
            (not (ccSupportsStreaming chan) || isJust mMsgId)) $
        finalizeBubble cfg chan ss accum False
      case extractToolName val of
        Nothing -> pure ()
        Just toolName -> do
          let mInput = extractToolInput val
              line = formatToolLine mempty toolName (fromMaybe "" mInput)
          ccSend chan line

-- | Handle an @ask@ event: render the question on the platform. When the
-- ask has options and the channel supports inline keyboards, sends the
-- question + an inline keyboard (one button per option). Otherwise falls
-- back to the numbered-list text rendering. Registers the pending ask so
-- the callback handler can resolve a button tap to the option label.
-- The ask is registered even when it offers no options (an open-ended
-- 'ASK_HUMAN', or the confirmation gate's bare prompt), so it can still be
-- resolved and dequeued instead of leaking into the pending map.
handleAsk
  :: ChatChannel c
  => ChatChannelConfig -> c -> ConversationKey -> PendingAsks -> SessionId -> Value
  -> IO ()
handleAsk _cfg chan _key pendingAsks sid val = do
  let question = extractAskQuestion val
      askId = extractAskId val
      opts = extractAskOptions val
      kind = extractAskKind val
      -- Gates accept only explicit scope words on this button-less
      -- surface; the hint makes that discoverable.
      gateHint = if kind == PakGate
                   then "\nReply: allow once / allow for session / allow always / reject"
                   else ""
  -- One renderer for both shapes, so an open-ended ask carries a
  -- "Reply with your answer." hint instead of arriving as a bare question
  -- the human cannot tell is waiting on them. A channel with inline
  -- keyboards renders the buttons instead; its body carries the same
  -- question + option descriptions.
  if null opts
    then ccSend chan (formatAsk question [] <> gateHint)
    else do
      let prefix = T.take 8 askId
      mMsgId <- ccSendWithOptions chan (formatAsk question opts) opts prefix
      case mMsgId of
        Just _  -> pure ()
        Nothing -> ccSend chan (formatAsk question opts)
  -- Register the ask (newest first) so a button tap can resolve it back to
  -- the option label. An ask without an id can never be resolved — it is
  -- not registered.
  unless (T.null askId) $ do
    seqNo <- atomically $ do
      n <- readTVar (paNext pendingAsks)
      writeTVar (paNext pendingAsks) (n + 1)
      pure n
    let entry = PendingAsk { paAskId = askId, paKind = kind, paOptions = opts, paWatched = False, paSeq = seqNo }
    atomically (modifyTVar' (paStore pendingAsks) (Map.insertWith (++) sid [entry]))

-- | Send a plain text message via the HTTP API. Resolves the conversation's
-- session (creating one if it doesn't exist yet), stores any attached files in
-- its working copy, and sends the text with their ids.
--
-- The reply target travels with the message (see 'prepareAttachments'): a
-- fetch can take seconds, and a refusal must reach the sender of THIS message,
-- not whoever was admitted most recently.
sendPlain
  :: ChatChannel c
  => ChatChannelConfig -> c -> SessionMap -> TVar (Map ConversationKey WsConn)
  -> PendingAsks -> BgSessions -> TVar (Map ConversationKey (SessionId, [TabJson]))
  -> WatchState -> ThinkingTabs
  -> ConversationKey -> Text -> Maybe MessageSource -> [ReceivedAttachment] -> Text
  -> IO ()
sendPlain cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs
           key replyTo mSrc attachments text = do
  sid <- resolveSession cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key
  let apiBase = gcApiBase (cccGateway cfg)
      mgr = cccHttpManager cfg
      sendTo = ccSendTo chan replyTo
  plan <- prepareAttachments cfg chan mgr apiBase sid replyTo attachments
  case plan of
    -- The whole message is refused: no turn runs, and the human is told why.
    -- Nothing was sent, so there is nothing to attach to.
    Left refusal -> sendTo refusal
    Right (ids, notes) -> do
      mapM_ sendTo notes
      eResult <- cccSendMessage cfg mgr apiBase sid mSrc ids text
      case eResult of
        Right sr | srKind sr == "error" -> sendTo (fromMaybe "error" (srError sr))
        Right sr | not (T.null (srResponse sr)) -> sendTo (srResponse sr)
        Right _ -> pure ()  -- assistant response comes via WS
        -- A gateway refusal (over the limit, already sent, store failed)
        -- arrives here: 'attachmentErrorStatus' is never 2xx, so the upload's
        -- error body is what @doRequest@ returned.
        Left e -> sendTo ("error: " <> e)

-- | Store every attachment in the session's working copy, one at a time, and
-- return the upload ids to send with the message plus any notes the sender
-- needs to read.
--
-- Sequential and interleaved on purpose: declared-size check, fetch,
-- decoded-size check, upload, then drop the bytes before starting the next
-- file. Holding them all would be unbounded — the settings allow 50 files a
-- message, and 50 x a decoded 24 MiB on the loop's thread is over a gigabyte.
-- The cost of not holding them is that a message refused at file 3 leaves
-- files 1 and 2 stored as unsent uploads; the session's unsent budget accounts
-- for them, and a restart clears the in-memory store.
--
-- Every refusal returns the exact line the human sees, already addressed to
-- this message's sender by the caller.
prepareAttachments
  :: ChatChannel c
  => ChatChannelConfig -> c -> Manager -> Text -> SessionId -> Text
  -> [ReceivedAttachment]
  -> IO (Either Text ([Text], [Text]))
prepareAttachments _ _ _ _ _ _ [] = pure (Right ([], []))
prepareAttachments cfg chan mgr apiBase sid replyTo attachments = do
  eLimits <- cccGetAttachmentLimits cfg mgr apiBase
  let limits = either (const defaultWireLimits) id eLimits
      maxFiles = alwMaxFilesPerMessage limits
      maxBytes = alwMaxFileMb limits * 1024 * 1024
  if length attachments > maxFiles
    then pure (Left (tooManyText (length attachments) maxFiles))
    else go limits maxBytes [] [] attachments
  where
    -- ids and notes are accumulated newest-first for cheap prepending and
    -- reversed once at the end.
    go _ _ ids notes [] = pure (Right (reverse ids, reverse notes))
    go limits maxBytes ids notes (a : rest) = case raSize a of
      Just n | n > maxBytes ->
        pure (Left (tooLargeText (attachmentName a) (alwMaxFileMb limits)))
      _ -> do
        eBytes <- ccFetchAttachment chan replyTo a
        case eBytes of
          -- The transport's own words are appended. Without them every
          -- failure reads "could not retrieve", and the actual reason (a
          -- stale attachment id, an account mismatch, a malformed reply) is
          -- unavailable to whoever has to fix it.
          Left e -> pure (Left (fetchFailedText (ccPlatformName chan)
                                                (attachmentName a) e))
          Right bytes
            | BS.length bytes > maxBytes ->
                pure (Left (tooLargeText (attachmentName a) (alwMaxFileMb limits)))
            -- A repeated photo is one file, not two. Sending the same upload
            -- id twice makes the gateway refuse the whole message, and sending
            -- one photo twice is ordinary, so the second copy is reported and
            -- dropped.
            | otherwise -> do
                eUploaded <- uploadOne a bytes
                case eUploaded of
                  Left e -> pure (Left (uploadFailedText (attachmentName a) e))
                  Right aid
                    | aid `elem` ids ->
                        go limits maxBytes ids (duplicateText : notes) rest
                    | otherwise ->
                        go limits maxBytes (aid : ids) notes rest

    -- The upload id is the content hash: 64 lowercase hex is exactly
    -- @mkUploadId@'s limit, so it goes bare. Same bytes, same id, one stored
    -- file — a retry after a failed send stores nothing twice.
    uploadOne a bytes = do
      let digest = sha256Hex bytes
          name = fromMaybe "file" (raFileName a)
      cccUploadAttachment cfg mgr apiBase sid name digest bytes

-- | The lowercase hex SHA-256 of @bytes@.
--
-- The upload id is the content hash, and that is what makes an upload
-- idempotent: the same bytes in the same session hit the gateway's
-- already-stored path, which returns the first attachment id and stores
-- nothing twice. @mkUploadId@ accepts 64 characters, and hex SHA-256 is
-- exactly 64, so the digest goes as-is — no prefix, no truncation.
sha256Hex :: BS.ByteString -> Text
-- crypton's 'Show' instance for a 'Digest' is the lowercase hex digest, which
-- is exactly the 64 characters 'mkUploadId' accepts.
sha256Hex bytes = T.pack (show (hashWith SHA256 bytes :: Digest SHA256))

-- | The file name as it may appear in a message to the human: one line, no
-- control characters (an ESC from a peer filename must not reach a Signal
-- client), capped by the house helper.
attachmentName :: ReceivedAttachment -> Text
attachmentName a = fromMaybe "the attachment" (singleLine <$> raFileName a)

tooManyText :: Int -> Int -> Text
tooManyText got limit = "not delivered: this message carries " <> tshow got
  <> " files and the limit is " <> tshow limit <> " per message."

tooLargeText :: Text -> Int -> Text
tooLargeText name mb = "not delivered: " <> name <> " is larger than the "
  <> tshow mb <> " MB limit."

-- | The refusal for a fetch that failed: the platform, the file, and the
-- transport's reason.
--
-- The platform is a PARAMETER because this helper serves every channel. It
-- said "from Signal" unconditionally, so a Telegram user was told a Signal
-- server had refused their photo — which is not the channel saying so in the
-- conversation (requirement 6), it is the channel saying something false.
fetchFailedText :: Text -> Text -> Text -> Text
fetchFailedText platform name reason =
  "not delivered: could not retrieve " <> name
    <> " from " <> platform <> " (" <> boundedReason reason <> ")."

-- | A transport error, made safe to put in a chat message.
--
-- The text comes from a subprocess (signal-cli's own error message), so it is
-- remote-controlled: control characters are dropped so it cannot carry an
-- escape sequence to a client, whitespace is collapsed to one line, and it is
-- capped so a pathological reply cannot flood the conversation.
boundedReason :: Text -> Text
boundedReason t =
  let flat = T.unwords (T.words (T.filter (not . isControl) t))
  in if T.null flat then "no reason given"
     else if T.length flat > 200 then T.take 200 flat <> "\8230" else flat

uploadFailedText :: Text -> Text -> Text
uploadFailedText name e = "not delivered: the gateway refused " <> name <> ": " <> e

duplicateText :: Text
duplicateText = "the same file was sent twice; it is attached once."

-- | What a non-plain route says about the files it could not carry.
notAttachedText :: Int -> Text
notAttachedText n = tshow n <> " attachment" <> (if n == 1 then "" else "s")
  <> " not attached: only a plain message can carry files."

tshow :: Show a => a -> Text
tshow = T.pack . show

defaultWireLimits :: AttachmentLimitsWire
defaultWireLimits = AttachmentLimitsWire
  { alwMaxFileMb = 20, alwMaxFilesPerMessage = 10, alwMaxUnsentMbPerSession = 200 }


-- | Send a slash command via the HTTP API.
sendSlash
  :: ChatChannel c
  => ChatChannelConfig -> c -> SessionMap -> TVar (Map ConversationKey WsConn)
  -> PendingAsks -> BgSessions -> TVar (Map ConversationKey (SessionId, [TabJson]))
  -> WatchState -> ThinkingTabs
  -> ConversationKey -> Maybe MessageSource -> Text
  -> IO ()
-- Same mechanism as 'sendPlain' (the gateway routes slash commands), but a
-- command never carries attachments: the routing grammar consumes the body,
-- and a command's reply is not a message that could hold a file.
sendSlash cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key mSrc body =
  sendPlain cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs
            key "" mSrc [] body

-- | What a successful @/new@ produced, in the shape the reply needs.
data NewOutcome = NewOutcome
  { noSid         :: Text
  , noRebindError :: Maybe Text
  , noOldSid      :: Maybe Text
  , noProvider    :: Maybe Text
  , noModel       :: Maybe Text
  }

-- | Handle /new: mint a fresh session and make it the conversation's
-- focused session.
--
-- Exactly ONE mint happens per @/new@:
--
--   * the conversation already has a session ⇒ @POST \/api\/sessions\/:id\/new@
--     ('cccRebindNew'), which mints AND rebinds the tab in one call;
--   * no prior session ⇒ @POST \/api\/sessions\/new@ ('cccNewSession').
--
-- Minting on both paths would create two sessions and reproduce the exact
-- orphan-session bug this work exists to fix.
--
-- The arguments are the CLI's (@-p\/--provider@, @-m\/--model@,
-- @-r\/--repo@, @-b\/--branch@), parsed by the shared 'parseNewArgs' so chat
-- and CLI accept the same flags. @-b@ only qualifies @-r@: without a repo
-- there is nothing to check out, so no setup is dispatched. Message order:
-- rebind warning, then repo failure, then the confirmation.
handleNewSession
  :: ChatChannel c
  => ChatChannelConfig -> c -> SessionMap -> TVar (Map ConversationKey WsConn)
  -> PendingAsks -> BgSessions -> TVar (Map ConversationKey (SessionId, [TabJson]))
  -> WatchState -> ThinkingTabs
  -> ConversationKey -> Text
  -> IO ()
handleNewSession cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key args = do
  let apiBase = gcApiBase (cccGateway cfg)
      mgr = cccHttpManager cfg
      na = parseNewArgs args
  mPrior <- sessionLookup sessions key
  eOutcome <- case mPrior of
    Just oldSid -> do
      -- Absent provider/model inherit the old session's (the gateway applies
      -- that); the channel is this channel's label, so the new session stays
      -- attributable to the medium it was created from.
      eRes <- cccRebindNew cfg mgr apiBase oldSid
        (rebindBody (naProvider na) (naModel na) (Just (ccLabel chan)) (naMachine na))
      pure $ fmap (\res -> NewOutcome
        { noSid         = nsrSessionId res
        , noRebindError = nsrRebindError res
        , noOldSid      = Just (sessionIdText oldSid)
        , noProvider    = Just (nsrProvider res)
        , noModel       = Just (nsrModel res)
        }) eRes
    Nothing -> do
      eSid <- cccNewSession cfg mgr apiBase (mintBody (naProvider na) (naModel na) (Just (ccLabel chan)) (naMachine na))
      pure $ fmap (\sidText -> NewOutcome
        { noSid         = sidText
        , noRebindError = Nothing
        , noOldSid      = Nothing
        , noProvider    = Nothing
        , noModel       = Nothing
        }) eSid
  case eOutcome of
    Left e -> ccSend chan ("new session failed: " <> e)
    Right out -> case mkSessionId (noSid out) of
      Left _ -> ccSend chan "new session failed: invalid session id"
      Right sid -> do
        sessionInsert sessions key sid
        -- Re-target the conversation's WS connection on BOTH paths: without
        -- this the new session's replies and asks are filtered out (WU-5).
        ensureWsConn cfg chan wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key sid
        -- A rebind failure is a warning, not a failure: the session exists.
        for_ (noRebindError out) $ \e ->
          ccSend chan ("warning: /new tab rebind failed: " <> e)
        mRepoErr <- setupRepoFor cfg mgr apiBase sid (naRepo na) (naBranch na)
        for_ mRepoErr $ \e -> ccSend chan ("repo setup failed: " <> e)
        ccSend chan (newConfirmation out)

-- | The @/new@ confirmation line: the shared renderer names the old session
-- and the resume hint when there was one; a first @/new@ has nothing to name.
newConfirmation :: NewOutcome -> Text
newConfirmation out = case (noOldSid out, noProvider out, noModel out) of
  (Just oldSid, Just prov, Just model) ->
    renderNewSessionConfirmation (noSid out) prov model oldSid
  _ -> "new session " <> noSid out

-- | Run @-r@ after a successful @/new@: resolve a registered repo id to its
-- URL, then dispatch SETUP_REPO on the NEW session, carrying @-b\/--branch@
-- through as the checkout target ('Nothing' = the remote's default branch).
-- 'Nothing' when no @-r@ was given or the clone succeeded (success is
-- silent).
setupRepoFor
  :: ChatChannelConfig -> Manager -> Text -> SessionId -> Maybe Text
  -> Maybe Text -> IO (Maybe Text)
setupRepoFor cfg mgr apiBase sid mRepo mBranch = case mRepo of
  Nothing  -> pure Nothing
  Just raw -> do
    url <- resolveRepoArg cfg mgr apiBase raw
    eRes <- cccSetupRepo cfg mgr apiBase sid (setupRepoBody url mBranch)
    pure (either Just (const Nothing) eRes)

-- | Resolve a @-r@ value to a git URL: an exact match on a registered repo id
-- (after trimming) resolves to that repo's @url@; anything else — and a
-- failed @GET \/api\/repos@ — is used verbatim (never an error).
resolveRepoArg :: ChatChannelConfig -> Manager -> Text -> Text -> IO Text
resolveRepoArg cfg mgr apiBase raw = do
  eRepos <- cccGetRepos cfg mgr apiBase
  pure $ case eRepos of
    Right repos | Just url <- lookupRepoUrl (T.strip raw) repos -> url
    _ -> raw

-- | Find a registered repo's URL by exact id match.
lookupRepoUrl :: Text -> [Value] -> Maybe Text
lookupRepoUrl rid repos = listToMaybe
  [ url
  | A.Object o <- repos
  , Just (A.String i) <- [KeyMap.lookup (Key.fromText "id") o]
  , i == rid
  , Just (A.String url) <- [KeyMap.lookup (Key.fromText "url") o]
  ]

-- | Resolve the conversation's session. If the conversation has no session
-- yet, create one via the HTTP API.
resolveSession
  :: ChatChannel c => ChatChannelConfig -> c -> SessionMap -> TVar (Map ConversationKey WsConn)
  -> PendingAsks -> BgSessions -> TVar (Map ConversationKey (SessionId, [TabJson]))
  -> WatchState -> ThinkingTabs
  -> ConversationKey
  -> IO SessionId
resolveSession cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key = do
  mSid <- sessionLookup sessions key
  case mSid of
    Just sid -> pure sid
    Nothing -> do
      let apiBase = gcApiBase (cccGateway cfg)
          mgr = cccHttpManager cfg
      eSid <- cccNewSession cfg mgr apiBase (A.object ["channel" .= ckChannel key])
      case eSid of
        Right sidText -> case mkSessionId sidText of
          Right sid -> do
            sessionInsert sessions key sid
            ensureWsConn cfg chan wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key sid
            pure sid
          Left _ -> fallbackSid
        Left _ -> fallbackSid
  where
    fallbackSid = pure (case mkSessionId "default" of Right s -> s; Left _ -> error "unreachable")

-- | Send the @\/last@-style block for a tab that was just focused.
--
-- Renders 'LastMessages', 'LastWorking' and 'LastQuestion'; stays silent for
-- 'LastEmpty' and for any fetch failure. The focus itself already succeeded, so
-- a follow-up error line would read as a failed focus, and an empty tab should
-- not cost a notification.
sendFocusBlock
  :: ChatChannel c
  => ChatChannelConfig -> c -> TabIndex -> SessionId -> IO ()
sendFocusBlock cfg chan idx sid = do
  let apiBase = gcApiBase (cccGateway cfg)
      mgr = cccHttpManager cfg
  eLists <- cccGetLists cfg mgr apiBase
  eEntries <- cccGetTranscript cfg mgr apiBase sid
  eQs <- cccGetQuestions cfg mgr apiBase sid
  case (eLists, eEntries, eQs) of
    (Right lj, Right entries, Right qs) -> do
      let heading = TabHeading idx (findTabName lj idx)
          view = resolveLast ResolveInput
            { lriHeading = heading
            , lriItems = assistantItems entries
            , lriThinking = sessionIdText sid `elem` ljThinkingSessionIds lj
            , lriQuestion = case qs of
                (q : _) -> Just (PendingQuestion (pqjQuestion q) (decodeOptions q))
                [] -> Nothing
            , lriCount = 1
            , lriLegacy = any isLegacyPayload entries
            }
      -- LastEmpty is suppressed here (see the doc comment).
      when (viewTag view /= "empty") $ ccSend chan (renderLast view)
    _ -> pure ()
  where
    findTabName lj i = case [ t | t <- ljTabs lj, tjIndex t == tabIndexToInt i ] of
      (t : _) -> nameOf lj t
      [] -> Nothing

-- | Handle a callback query (button tap) from the platform. The callback_data
-- is @"<8hex>:<index>"@. Resolves the 8-hex prefix to a pending ask, resolves
-- the index to the option label, answers via the HTTP API, acknowledges the
-- callback (dismiss the spinner), removes the keyboard, and sends a
-- @✓ <label>@ confirmation. If no pending ask matches, the callback is
-- silently dropped (stale button tap).
handleCallback
  :: ChatChannel c
  => ChatChannelConfig -> c -> SessionMap -> PendingAsks -> BgSessions
  -> ConversationKey -> MessageSource -> Text
  -> IO ()
handleCallback cfg chan sessions pendingAsks bgSessions key _src cbData = do
  case parseCallbackData cbData of
    Nothing -> pure ()  -- not a valid callback_data format
    Just (prefix, idx) -> do
      -- Only asks owned by this conversation are answerable: its focused
      -- session, or one of its own background sessions. A tap in another
      -- conversation can never resolve them.
      sids <- answerableSids sessions bgSessions key
      asksMap <- readTVarIO (paStore pendingAsks)
      let matches =
            [ (sid, ask)
            | sid <- sids
            , Just asks <- [Map.lookup sid asksMap]
            , ask <- asks
            , T.isPrefixOf prefix (paAskId ask)
            ]
      case matches of
        [] -> pure ()
        ((sid, ask) : _) ->
          case atIndex (paOptions ask) idx of
            Nothing -> pure ()
            Just opt -> void (answerAsk cfg chan pendingAsks sid (paAskId ask) (qoLabel opt))

-- | The sessions whose pending asks a conversation may answer: its focused
-- session (when it has one) plus its own background sessions.
answerableSids :: SessionMap -> BgSessions -> ConversationKey -> IO [SessionId]
answerableSids sessions bgSessions key = do
  mFocused <- sessionLookup sessions key
  bgSids <- map bgSid <$> bgSessionsFor bgSessions key
  pure (maybe [] pure mFocused <> bgSids)

-- | Answer a pending ask by id, then dequeue it and confirm on the channel.
-- The answer goes to the ask's own session (a background session's ask is
-- owned by that session, not by the conversation's).
--
-- A transport/HTTP failure leaves the ask pending so the operator can retry.
-- A @200 {"accepted": false}@ response means the question was already
-- answered, cancelled, or unknown: it is resolved either way, so the ask is
-- dequeued, but the answer is not claimed as accepted.
--
-- Returns 'True' when the text was delivered as the answer. 'False' when the
-- ask had already been resolved on the gateway: the ask is dequeued, but the
-- text was NOT delivered, and the caller must route it as a normal message.
-- Swallowing it there is how the operator gets stuck in an answer state they
-- cannot escape — every message they send is consumed by a question that no
-- longer exists.
answerAsk
  :: ChatChannel c
  => ChatChannelConfig -> c -> PendingAsks -> SessionId -> Text -> Text -> IO Bool
answerAsk cfg chan pendingAsks sid askId answer = do
  r <- answerAskRaw cfg pendingAsks sid askId answer
  case r of
    Left e -> do
      -- The ask stays pending, so the operator can retry. The text was not
      -- delivered, but running it as a turn would start a turn queued behind
      -- a question that is still open. Report and consume.
      ccSend chan ("answer failed: " <> e)
      pure True
    Right accepted ->
      ccSend chan
        (if accepted
           then "✓ " <> answer
           else "question was already resolved; answer not accepted")
        >> pure accepted

-- | Deliver an answer via the qid REST route without any channel
-- messaging. 'Left' on a transport/HTTP failure or a server-side rejection
-- (a gate ask accepts only explicit scope words). Does NOT dequeue the ask
-- on 'Left'.
answerAskRaw
  :: ChatChannelConfig -> PendingAsks -> SessionId -> Text -> Text -> IO (Either Text Bool)
answerAskRaw cfg pendingAsks sid askId answer = do
  let apiBase = gcApiBase (cccGateway cfg)
      mgr = cccHttpManager cfg
  eRes <- cccAnswerQuestion cfg mgr apiBase sid askId answer
  case eRes of
    Left e -> pure (Left e)
    Right accepted -> do
      forgetAsk pendingAsks sid askId
      pure (Right accepted)

-- | Remove one pending ask (by id) from a session's list.
forgetAsk :: PendingAsks -> SessionId -> Text -> IO ()
forgetAsk pendingAsks sid askId = atomically $ do
  let tv = paStore pendingAsks
  m <- readTVar tv
  case Map.lookup sid m of
    Nothing -> pure ()
    Just asks ->
      case filter ((/= askId) . paAskId) asks of
        []    -> writeTVar tv (Map.delete sid m)
        kept  -> writeTVar tv (Map.insert sid kept m)

-- | Drop every pending ask whose id starts with @prefix@, across sessions.
-- Driven by @ask_resolved@: a question answered from the web (or cancelled,
-- or timed out) must stop being answerable -- and must stop accumulating in
-- the pending map.
forgetAskByPrefix :: PendingAsks -> Text -> IO ()
forgetAskByPrefix pendingAsks prefix
  | T.null prefix = pure ()
  | otherwise = atomically (modifyTVar' (paStore pendingAsks) (Map.mapMaybe keep))
  where
    keep asks = case filter (not . T.isPrefixOf prefix . paAskId) asks of
      []   -> Nothing
      kept -> Just kept

-- | Answer a pending ask belonging to one of this conversation's background
-- sessions with an inbound plain-text message. Returns 'True' when the
-- message was consumed as an answer (so it must NOT be routed to the
-- focused session).
--
-- Background sessions only, deliberately. The conversation's OWN (focused)
-- session is not consulted here: a plain message for it is routed to the
-- gateway, whose @POST \/api\/sessions\/:id\/send@ offers the text to that
-- session's pending ask before starting a turn. That keeps the answer path
-- working when the loop never saw the @ask@ event (a reconnect or a channel
-- restart) and guarantees the reply never queues behind the session lock the
-- blocked turn holds.
--
-- A numeric body (1-based) selects the corresponding option label; any other
-- body is delivered verbatim to an ASK_HUMAN ask. A confirmation-gate ask
-- accepts only explicit approval scope words (the server's answer route
-- enforces the grammar); any other body leaves the gate pending and routes
-- as a normal message — never silently consumed as an approval decision.
-- The oldest pending ask wins: bg sessions are scanned in creation order,
-- and each session's list
-- is newest-first ('handleAsk' prepends), so the oldest ask for a session is
-- its last element.
answerPendingBgAsk
  :: ChatChannel c
  => ChatChannelConfig -> c -> PendingAsks -> BgSessions -> ConversationKey -> Text
  -> IO Bool
answerPendingBgAsk cfg chan pendingAsks bgSessions key body = do
  bg <- bgSessionsFor bgSessions key
  asksMap <- readTVarIO (paStore pendingAsks)
  let bgIds = map bgSid bg
      -- A question raised on a non-focused tab never reaches 'handleAsk' (the
      -- broker focus-filters asks), so the watch path registers it with
      -- 'paWatched' set. Those are answerable here too — otherwise the
      -- notification could be read but not replied to.
      watched =
        [ (sess, ask)
        | (sess, asks) <- Map.toList asksMap
        , sess `notElem` bgIds
        , Just ask <- [earliestRegistered (filter paWatched asks)]
        ]
  -- Per session the earliest-registered ask is the list tail ('handleAsk'
  -- prepends); across sessions 'paSeq' orders them, which session order
  -- cannot.
  let candidates =
        [ (bgSid sess, ask)
        | sess <- bg
        , Just asks <- [Map.lookup (bgSid sess) asksMap]
        , Just ask <- [earliestRegistered asks]
        ] <> watched
  case oldestAcross candidates of
    Nothing -> pure False
    Just (sid, ask)
      | paKind ask == PakGate -> do
          -- A gate accepts only explicit approval scope words; the server
          -- enforces the grammar. Non-grammar text (or a transport failure)
          -- leaves the gate pending and the message routes as a normal
          -- message — never silently consumed as an approval decision.
          r <- answerAskRaw cfg pendingAsks sid (paAskId ask) body
          case r of
            Right accepted -> do
              ccSend chan
                (if accepted
                   then "✓ " <> body
                   else "question was already resolved; answer not accepted")
              -- A stale gate (registered here, already resolved on the
              -- gateway) was never delivered to. The text must route as a
              -- normal message, exactly like the non-grammar case: consuming
              -- it would trap the operator in an answer state they cannot
              -- escape. An accepted gate is a real decision, so it is
              -- consumed.
              pure accepted
            Left e
              -- The server rejects non-grammar text for gates with a
              -- stable message: fall through so the message routes as a
              -- normal message (the gate stays pending).
              | gateGrammarRejectionMsg `T.isInfixOf` e -> pure False
              -- A transport failure is NOT a routing decision: surface it
              -- (the gate stays pending) and still let the message route
              -- as a turn so the human's text is never silently dropped.
              | otherwise -> do
                  ccSend chan ("answer failed: " <> e)
                  pure False
      | otherwise -> do
          -- A stale ask (registered here, already resolved on the gateway)
          -- comes back accepted:False and is dequeued. The text was never
          -- delivered, so it must route as a normal turn — consuming it
          -- would trap the operator in an answer state they cannot escape.
          answerAsk cfg chan pendingAsks sid (paAskId ask) (resolveAnswer (paOptions ask) body)

-- | The earliest-registered ask of all candidates (ties keep list order).
oldestAcross :: [(SessionId, PendingAsk)] -> Maybe (SessionId, PendingAsk)
oldestAcross = foldl' pick Nothing
  where
    pick Nothing x = Just x
    pick (Just best) x
      | paSeq (snd x) < paSeq (snd best) = Just x
      | otherwise                        = Just best

-- | The earliest-registered ask in one session's list (ties keep list order).
earliestRegistered :: [PendingAsk] -> Maybe PendingAsk
earliestRegistered = foldl' pick Nothing
  where
    pick Nothing ask = Just ask
    pick (Just best) ask
      | paSeq ask < paSeq best = Just ask
      | otherwise              = Just best

-- | Resolve an inbound text body against a question's options: a 1-based
-- numeric body selects that option's label, anything else is the answer
-- verbatim.
resolveAnswer :: [QuestionOption] -> Text -> Text
resolveAnswer opts body
  | Just opt <- numericOption opts body = qoLabel opt
  | otherwise                          = body

-- | The option a 1-based numeric body selects, if any.
numericOption :: [QuestionOption] -> Text -> Maybe QuestionOption
numericOption opts body
  | T.null t || T.length t > 6 || not (T.all isDigit t) = Nothing
  | otherwise = atIndex opts (T.foldl' step 0 t - 1)
  where
    t = T.strip body
    step acc c = acc * 10 + (fromEnum c - fromEnum '0')

-- | Handle a @lists@ WS event: compare the new tab list with the last known
-- one for this conversation. If the focused session's tab was removed (closed),
-- send the "tab closed" notification and clear the tracking state so the next
-- message creates a fresh tab. Also seeds the 'ThinkingTabs' set from the
-- snapshot's @thinkingSessionIds@ so tabs already thinking before the WS
-- connection was established still trigger a finished notification.
handleLists
  :: ChatChannel c
  => ChatChannelConfig -> c -> ConversationKey
  -> TVar (Map ConversationKey (SessionId, [TabJson]))
  -> WatchState -> ThinkingTabs -> Value -> IO ()
handleLists cfg chan key tabTracker watchState thinkingTabs val = do
  -- Seed the thinking-tabs set from the snapshot's thinkingSessionIds.
  -- This is the core fix for the "missed thinking event" problem: when a
  -- WS connection is established (or a lists snapshot is broadcast on tab
  -- changes), sessions that were already thinking before the connection
  -- existed are included in the snapshot. Without this seeding, the
  -- ThinkingTabs set starts empty and the thinking→idle transition is
  -- never detected for those sessions (the idle event arrives but
  -- wasThinking is false → no notification).
  seedThinkingTabsFromLists watchState thinkingTabs key val
  -- Fetch the current tabs from the gateway to get an accurate list.
  let apiBase = gcApiBase (cccGateway cfg)
      mgr = cccHttpManager cfg
  eTabs <- httpGetTabs mgr apiBase
  case eTabs of
    Left _ -> pure ()
    Right newTabs -> do
      tracker <- readTVarIO tabTracker
      case Map.lookup key tracker of
        Nothing -> pure ()  -- no tracked session for this conversation
        Just (focusedSid, _oldTabs) -> do
          -- Check if the focused session's tab was removed.
          let newSessionIds = mapMaybe tjSessionId newTabs
          if focusedSid `elem` mapMaybe mkSessionId' newSessionIds
            then do
              -- Tab still exists; update the tracked tab list.
              atomically (modifyTVar' tabTracker (Map.insert key (focusedSid, newTabs)))
            else do
              -- The focused session's tab was closed. Send the notification.
              ccSend chan ("tab closed (session " <> sessionIdText focusedSid
                        <> "); a new tab will be created on your next message")
              -- Clear the tracking state so the next message creates a fresh tab.
              atomically (modifyTVar' tabTracker (Map.delete key))
  where
    mkSessionId' t = case mkSessionId t of Right s -> Just s; Left _ -> Nothing

-- | Seed the 'ThinkingTabs' set for a conversation from the
-- @thinkingSessionIds@ field in a @lists@ WS event payload. This ensures
-- sessions that were already thinking before the WS connection was
-- established are tracked, so their eventual @idle@ transition triggers a
-- watch notification. Replaces the per-conversation thinking set (rather
-- than unioning) so sessions that finished between snapshots are not kept
-- stale — the next @thinking@ activity event will re-add them if needed.
-- No-op when watch mode is off (the thinking set is only consulted by
-- 'handleWatchActivity', which itself checks watch mode, but seeding
-- when off would waste memory for no benefit).
seedThinkingTabsFromLists :: WatchState -> ThinkingTabs -> ConversationKey -> Value -> IO ()
seedThinkingTabsFromLists watchState thinkingTabs key val = do
  watchOn <- lookupWatch watchState key
  when watchOn $ do
    let sids = extractThinkingSessionIds val
    unless (null sids) $ do
      dbg ("[watch] seeding thinking tabs from lists snapshot: key=" <> ckConv key
        <> " count=" <> T.pack (show (length sids)))
      atomically (modifyTVar' thinkingTabs (Map.insert key (Set.fromList sids)))

-- | Extract the @thinkingSessionIds@ array from a @lists@ WS event
-- payload. Returns the list of valid 'SessionId's. Pure.
extractThinkingSessionIds :: Value -> [SessionId]
extractThinkingSessionIds val =
  case val of
    A.Object o -> case KeyMap.lookup (Key.fromText "thinkingSessionIds") o of
      Just (A.Array arr) -> mapMaybe (\case
        A.String t -> either (const Nothing) Just (mkSessionId t)
        _           -> Nothing) (foldr (:) [] arr)
      _ -> []
    _ -> []

-- | Parse callback_data of the form @"<8hex>:<index>"@. Returns 'Nothing'
-- for malformed data. Pure.
parseCallbackData :: Text -> Maybe (Text, Int)
parseCallbackData cbData =
  case T.splitOn ":" cbData of
    [prefix, idxTxt]
      | T.length prefix == 8 && T.all isHexChar prefix
        -> case T.unpack idxTxt of
             [] -> Nothing
             s  -> case reads s of
                     [(n, "")] | n >= 0 -> Just (prefix, n)
                     _ -> Nothing
    _ -> Nothing
  where
    isHexChar c = isDigit c || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')

-- | Safe indexing: return the element at position @n@ or 'Nothing'.
atIndex :: [a] -> Int -> Maybe a
atIndex [] _ = Nothing
atIndex (x:_) 0 = Just x
atIndex (_:xs) n = atIndex xs (n - 1)

-- | Extract the @id@ field from an @ask@ event payload.
extractAskId :: Value -> Text
extractAskId val =
  case val of
    A.Object o -> fromMaybe "" (asText =<< KeyMap.lookup (Key.fromText "id") o)
    _ -> ""

-- | Extract the ask's kind from an @ask@ event payload. Old servers
-- without the field decode as 'PakAskHuman' (additive wire change — the
-- default keeps new clients compatible with old gateways).
extractAskKind :: Value -> PendingAskKind
extractAskKind val =
  case val of
    A.Object o -> case KeyMap.lookup (Key.fromText "kind") o of
      Just (A.String t) -> pendingAskKindFromText t
      _ -> PakAskHuman
    _ -> PakAskHuman

-- | The server's stable rejection message for non-grammar gate answers
-- ('Seal.Gateway.Send' must keep its text in sync with this marker — the
-- client routes around it).
gateGrammarRejectionMsg :: Text
gateGrammarRejectionMsg = "gate questions accept only approval scope words"

-- | Extract the @options@ array from an @ask@ event payload. Each option
-- is a JSON object with @label@ and @description@ fields.
extractAskOptions :: Value -> [QuestionOption]
extractAskOptions val =
  case val of
    A.Object o -> case KeyMap.lookup (Key.fromText "options") o of
      Just (A.Array arr) -> mapMaybe parseOption (foldr (:) [] arr)
      _ -> []
    _ -> []
  where
    parseOption (A.Object ob) =
      QuestionOption
        <$> (asText =<< KeyMap.lookup (Key.fromText "label") ob)
        <*> pure (fromMaybe "" (asText =<< KeyMap.lookup (Key.fromText "description") ob))
    parseOption _ = Nothing

-- | Format a question + its options as a numbered list for chat channels
-- that don't support inline keyboards (Signal, CLI). Mirrors
-- 'Seal.Handles.AskReply.formatQuestionWithOptions'. Pure.
formatQuestionWithOptions :: Text -> [QuestionOption] -> Text
formatQuestionWithOptions = formatAsk-- ---------------------------------------------------------------------------
-- Pure helpers for extracting text from WS event payloads
-- ---------------------------------------------------------------------------

-- | Extract the accumulated text from an @entry-update@ or @entry@ event's
-- @entry@ payload. The payload is a JSON object with a @payload@ field
-- containing the message content.
-- | The whole turn's text from a streaming @entry-update@ frame
-- (@turnText@). Frames without it (older gateways) carry the turn's text as
-- their content, so that is the fallback.
extractTurnText :: Value -> Text
extractTurnText val =
  case val of
    A.Object o | Just (A.String t) <- KeyMap.lookup (Key.fromText "turnText") o -> t
    _ -> extractEntryText val

extractEntryText :: Value -> Text
extractEntryText val =
  case val of
    A.Object o -> case KeyMap.lookup (Key.fromText "payload") o of
      Just (A.Object p) -> case KeyMap.lookup (Key.fromText "content") p of
        Just (A.Array arr) ->
          -- content is an array of {text: "...", type: "text"} blocks
          T.concat (mapMaybe extractTextBlock (toList arr))
        Just (A.String t) -> t
        _ -> ""
      Just (A.String t) -> t
      _ -> ""
    _ -> ""
  where
    extractTextBlock (A.Object b) = case KeyMap.lookup (Key.fromText "text") b of
      Just (A.String t) -> Just t
      _ -> Nothing
    extractTextBlock _ = Nothing
    toList = foldr (:) []

-- | Extract the @kind@ field from an @activity@ event payload.
extractActivityKind :: Value -> Text
extractActivityKind val =
  case val of
    A.Object o -> fromMaybe "" (asText =<< KeyMap.lookup (Key.fromText "kind") o)
    _ -> ""

-- | Extract the durable session-notice text from a transcript entry's
-- payload (top-level @payload.sessionNotice@). Direction is irrelevant: the
-- reconstructed durable entry is a request-direction harness entry.
extractNoticeText :: Value -> Maybe Text
extractNoticeText val = do
  p <- payloadObject val
  case KeyMap.lookup (Key.fromText "sessionNotice") p of
    Just (A.String t) | not (T.null t) -> Just t
    _ -> Nothing

-- | The headline of a durable turn-failure entry's payload, if any.
extractFailureHeadline :: Value -> Maybe Text
extractFailureHeadline val = do
  p <- payloadObject val
  failure <- KeyMap.lookup (Key.fromText "failure") p
  case failure of
    A.Object fo -> asText =<< KeyMap.lookup (Key.fromText "headline") fo
    _           -> Nothing

-- | The headline field of a @turn-error@ activity payload, if any.
extractActivityHeadline :: Value -> Maybe Text
extractActivityHeadline val =
  case val of
    A.Object o
      | extractActivityKind val == "turn-error" -> asText =<< KeyMap.lookup (Key.fromText "headline") o
    _ -> Nothing

-- | The payload object of a frontend transcript-entry value.
payloadObject :: Value -> Maybe (KeyMap.KeyMap Value)
payloadObject val =
  case val of
    A.Object o -> case KeyMap.lookup (Key.fromText "payload") o of
      Just (A.Object p) -> Just p
      _                 -> Nothing
    _ -> Nothing

-- | Whether an entry is the human message that opened a turn (a request whose
-- last message is a user text/attachment, not a tool result or harness entry).
isUserRequestEntry :: Value -> Bool
isUserRequestEntry val =
  case val of
    A.Object _
      | extractDirection val == "request" -> case payloadObject val of
          Just p -> case KeyMap.lookup (Key.fromText "messages") p of
            Just (A.Array msgs) -> any humanMessage (V.toList msgs)
            _                   -> False
          Nothing -> False
    _ -> False
  where
    humanMessage m = case m of
      A.Object mo
        | Just (A.String "user") <- KeyMap.lookup (Key.fromText "role") mo ->
            case KeyMap.lookup (Key.fromText "content") mo of
              Just (A.Array blocks) -> any humanBlock (V.toList blocks)
              _ -> False
      _ -> False
    humanBlock b = case b of
      A.Object bo -> case KeyMap.lookup (Key.fromText "type") bo of
        Just (A.String t) -> t == "text" || t == "image" || t == "file"
        _ -> False
      _ -> False

-- | The outcome lines and reply for the just-finished turn in a transcript
-- value list: entries from the last human request onward. A session notice or
-- failure headline older than that turn is ignored (no stale repeats).
latestTurnOutcome :: [Value] -> ([Text], Maybe Text, Maybe Text, [Value])
latestTurnOutcome entries =
  let startIdx = case [ i | (i, v) <- zip [0 :: Int ..] entries, isUserRequestEntry v ] of
        [] -> 0
        is -> last is
      turnEntries = drop startIdx entries
      notices = mapMaybe extractNoticeText turnEntries
      failure = case mapMaybe extractFailureHeadline turnEntries of
        (h : _) -> Just h
        []      -> firstActivityFailure turnEntries
      mReply = lastAssistantText turnEntries
  in (notices, mReply, failure, turnEntries)
  where
    firstActivityFailure = foldr (\v acc -> maybe acc Just (extractActivityHeadline v)) Nothing

-- | Extract the @direction@ field from an entry event payload.
-- Returns @""@ when absent. Used to filter request entries (direction
-- @"request"@) from response entries (direction @"response"@).
extractDirection :: Value -> Text
extractDirection val =
  case val of
    A.Object o -> fromMaybe "" (asText =<< KeyMap.lookup (Key.fromText "direction") o)
    _ -> ""

-- | Extract the @status@ field from an @activity@ event payload.
extractActivityStatus :: Value -> Text
extractActivityStatus val =
  case val of
    A.Object o -> fromMaybe "" (asText =<< KeyMap.lookup (Key.fromText "status") o)
    _ -> ""

-- | Extract the @tool@ field from a @tool-call@ activity event payload.
-- Returns 'Nothing' when the payload is not a @tool-call@ activity or the
-- @tool@ field is missing. Pure.
extractToolName :: Value -> Maybe Text
extractToolName val =
  case val of
    A.Object o
      | extractActivityKind val == "tool-call"
        -> asText =<< KeyMap.lookup (Key.fromText "tool") o
    _ -> Nothing

-- | Extract the @input@ field from a @tool-call@ activity event payload.
-- Returns 'Nothing' when the payload is not a @tool-call@ activity or the
-- @input@ field is missing. Pure.
extractToolInput :: Value -> Maybe Text
extractToolInput val =
  case val of
    A.Object o
      | extractActivityKind val == "tool-call"
        -> asText =<< KeyMap.lookup (Key.fromText "input") o
    _ -> Nothing

-- | Extract the @question@ field from an @ask@ event payload.
extractAskQuestion :: Value -> Text
extractAskQuestion val =
  case val of
    A.Object o -> fromMaybe "" (asText =<< KeyMap.lookup (Key.fromText "question") o)
    _ -> ""
lastAssistantText :: [Value] -> Maybe Text
lastAssistantText entries =
  case reverse (filter isAssistantEntry entries) of
    (e : _) -> Just (extractEntryText e)
    [] -> Nothing
  where
    isAssistantEntry (A.Object o) =
      case KeyMap.lookup (Key.fromText "direction") o of
        Just (A.String "response") -> True
        _ -> False
    isAssistantEntry _ = False

-- | Extract text from a JSON string value.
asText :: Value -> Maybe Text
asText (A.String t) = Just t
asText _ = Nothing

-- | Handle @\/tab list@: render the tab list from @GET \/api\/lists@, one
-- message per tab (@no tabs@ when empty), then report any fetch failure.
--
-- Rendered client-side rather than through the gateway's @\/send@ because the
-- registry's @\/tab list@ cannot see the broker's thinking set (so no
-- @busy@\/@idle@) and its format carries no repo.
handleTabList :: ChatChannel c => ChatChannelConfig -> c -> IO ()
handleTabList cfg chan = do
  let mgr = cccHttpManager cfg
      apiBase = gcApiBase (cccGateway cfg)
  eLists <- cccGetLists cfg mgr apiBase
  case eLists of
    Left e -> ccSend chan ("tab list failed: " <> e)
    Right lj ->
      case tabListRows lj of
        []   -> ccSend chan "no tabs"
        rows -> mapM_ (ccSend chan . renderTabListRow) rows

-- | Handle @\/last [tab] [n]@: render another tab's last assistant
-- message(s) without changing which tab this conversation is focused on.
--
-- == Why the signature carries no 'SessionMap'
--
-- The focused tab is resolved by the CALLER ('handleInboundWithSource', which
-- already holds the session map) and passed in as @Maybe SessionId@. That makes
-- the "this is a read" guarantee structural rather than a matter of
-- discipline: 'handleLast' has no handle it could write through, so
-- 'sessionInsert', 'ensureWsConn' and 'registerWatchedAsk' are impossible by
-- type. DoD 4 of the requirements says @\/last@ never changes the focused tab;
-- this signature is how that is enforced.
--
handleLast
  :: ChatChannel c
  => ChatChannelConfig -> c -> Maybe SessionId
  -> ConversationKey -> Text -> IO ()
handleLast cfg chan mFocusedSid _key args
  | isLastHelpArg args = ccSend chan lastHelp
  | otherwise = case parseLastArgs args of
      Left e -> ccSend chan (renderLastError e)
      Right parsed -> do
        eLists <- cccGetLists cfg mgr apiBase
        case eLists of
          Left _ -> ccSend chan (renderLastError LETabs)
          Right lj -> case resolveTarget lj parsed mFocusedSid of
            Left e -> ccSend chan (renderLastError e)
            Right (idx, sid) -> do
              let tabChar = tabIndexToText idx
              eEntries <- cccGetTranscript cfg mgr apiBase sid
              case eEntries of
                Left _ -> ccSend chan (renderLastError (LETranscript tabChar))
                Right entries -> do
                  eQs <- cccGetQuestions cfg mgr apiBase sid
                  case eQs of
                    Left _ -> ccSend chan (renderLastError (LEQuestions tabChar))
                    Right qs -> do
                      let heading = TabHeading idx (headingTitle lj idx)
                          items = assistantItems entries
                          legacy = any isLegacyPayload entries
                          question = case qs of
                            (q : _) -> Just PendingQuestion
                              { lqText = pqjQuestion q
                              , lqOptions = decodeOptions q
                              }
                            [] -> Nothing
                          thinking = sessionIdText sid `elem` ljThinkingSessionIds lj
                          view = resolveLast ResolveInput
                            { lriHeading = heading
                            , lriItems = items
                            , lriThinking = thinking
                            , lriQuestion = question
                            , lriCount = laCount parsed
                            , lriLegacy = legacy
                            }
                      traceLast idx view
                      ccSend chan (renderLast view)
  where
    mgr = cccHttpManager cfg
    apiBase = gcApiBase (cccGateway cfg)

    -- The tab the user named, or the focused tab's. A named tab must exist and
    -- have a session; the focused tab's session is already known, so we only
    -- need to find which tab points at it.
    resolveTarget lj parsed mSid = case laTab parsed of
      Just idx -> case findTab lj idx of
        Nothing -> Left (LENoSuchTab (tabIndexToText idx))
        Just t -> case tjSessionId t of
          Nothing -> Left (LENoSession (tabIndexToText idx))
          Just sidText -> case mkSessionId sidText of
            Left _ -> Left (LENoSession (tabIndexToText idx))
            Right sid -> Right (idx, sid)
      Nothing -> case mSid of
        Nothing -> Left LENoCurrentTab
        Just sid -> case [ t | t <- ljTabs lj, tjSessionId t == Just (sessionIdText sid) ] of
          [] -> Left LENoCurrentTab
          (t : _) -> case mkTabIndex (tjIndex t) of
            Left _ -> Left LENoCurrentTab
            Right idx -> Right (idx, sid)

    findTab lj idx = case [ t | t <- ljTabs lj, tjIndex t == tabIndexToInt idx ] of
      (t : _) -> Just t
      [] -> Nothing

    headingTitle lj idx = findTab lj idx >>= nameOf lj

    -- One structured line per invocation: tab char, view, and whether a
    -- question was shown. NEVER item text, question text, or the title.
    traceLast idx view =
      hPutStrLn stderr ("[last] tab=" <> T.unpack (tabIndexToText idx)
        <> " view=" <> T.unpack (viewTag view)
        <> " question=" <> (case view of LastQuestion {} -> "true"; _ -> "false"))
