{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Chat.Loop
  ( runChatChannel
  , ChatChannelConfig (..)
  , defaultChatChannelConfig
  , WsConn
  , handleInbound
  , handleInboundWithSource
  , handleFocus
  , handleServerEvent
  , handleCallback
  , handleAsk
  , PendingAsk (..)
  , PendingAsks
  , newPendingAsks
  , pendingAsksFor
  , BgSession (..)
  , BgSessions
  , newBgSessions
  , bgSessionsFor
  , bgOwnsSession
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

data PendingAsk = PendingAsk
  { paAskId :: !Text
  , paKind :: !PendingAskKind
  , paOptions :: ![QuestionOption]
  , paWatched :: !Bool
  , paSeq :: !Int
  }

data PendingAsks = PendingAsks
  { paStore :: TVar (Map SessionId [PendingAsk])
  , paNext  :: TVar Int
  }

newPendingAsks :: IO PendingAsks
newPendingAsks = PendingAsks <$> newTVarIO Map.empty <*> newTVarIO 0

pendingAsksFor :: PendingAsks -> IO (Map SessionId [PendingAsk])
pendingAsksFor = readTVarIO . paStore

data WatchState = WatchState
  { wsVar  :: TVar (Map ConversationKey Bool)
  , wsSave :: Maybe (IO ())
  , wsLock :: MVar ()
  }

newWatchState :: IO WatchState
newWatchState = do
  tv <- newTVarIO Map.empty
  lock <- newMVar ()
  pure (WatchState tv Nothing lock)

newPersistingWatchState :: (Map ConversationKey Bool -> IO ()) -> IO WatchState
newPersistingWatchState saveFn = do
  tv <- newTVarIO Map.empty
  lock <- newMVar ()
  let ws = WatchState tv (Just (saveAction ws)) lock
      saveAction s = saveFn =<< snapshotWatch s
  pure ws

seedWatchState :: WatchState -> Map ConversationKey Bool -> IO ()
seedWatchState ws m = atomically (writeTVar (wsVar ws) m)

snapshotWatch :: WatchState -> IO (Map ConversationKey Bool)
snapshotWatch ws = readTVarIO (wsVar ws)

lookupWatch :: WatchState -> ConversationKey -> IO Bool
lookupWatch ws key = fromMaybe False . Map.lookup key <$> readTVarIO (wsVar ws)

toggleWatch :: WatchState -> ConversationKey -> IO Bool
toggleWatch ws key = do
  withMVar (wsLock ws) $ \_ -> do
    newVal <- atomically $ do
      m <- readTVar (wsVar ws)
      let v = not (fromMaybe False (Map.lookup key m))
      writeTVar (wsVar ws) (Map.insert key v m)
      pure v
    persistWatch ws
    pure newVal

persistWatch :: WatchState -> IO ()
persistWatch ws =
  case wsSave ws of
    Nothing  -> pure ()
    Just act -> act `catch` \e ->
      dbg ("[watch] watch_state.json save failed: " <> T.pack (show (e :: SomeException)))

type ThinkingTabs = TVar (Map ConversationKey (Set SessionId))

newThinkingTabs :: IO ThinkingTabs
newThinkingTabs = newTVarIO Map.empty

data BgSession = BgSession
  { bgSid       :: !SessionId
  , bgWs        :: !WsClient
  }

data BgSessions = BgSessions
  { bsLive  :: TVar (Map ConversationKey [BgSession])
  , bsKnown :: TVar (Map ConversationKey [SessionId])
  }

maxKnownBgSids :: Int
maxKnownBgSids = 32

newBgSessions :: IO BgSessions
newBgSessions = BgSessions <$> newTVarIO Map.empty <*> newTVarIO Map.empty

bgSessionsFor :: BgSessions -> ConversationKey -> IO [BgSession]
bgSessionsFor bgs key =
  fromMaybe [] . Map.lookup key <$> readTVarIO (bsLive bgs)

bgOwnsSession :: BgSessions -> ConversationKey -> SessionId -> IO Bool
bgOwnsSession bgs key sid =
  elem sid . fromMaybe [] . Map.lookup key <$> readTVarIO (bsKnown bgs)

bgInsert :: BgSessions -> ConversationKey -> BgSession -> IO ()
bgInsert bgs key sess = do
  atomically (modifyTVar' (bsLive bgs)
    (Map.insertWith (flip (++)) key [sess]))
  atomically (modifyTVar' (bsKnown bgs)
    (Map.insertWith (\new old -> take maxKnownBgSids (new ++ filter (`notElem` new) old))
       key [bgSid sess]))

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

type WsConn = (SessionId, WsClient, StreamingState)

data ChatChannelConfig = ChatChannelConfig
  { cccGateway     :: GatewayConfig
  , cccStreamCfg   :: StreamProgressConfig
  , cccHttpManager :: Manager
  , cccNewSession :: Manager -> Text -> Value -> IO (Either Text Text)
  , cccNow :: IO UTCTime
  , cccGetTranscript :: Manager -> Text -> SessionId -> IO (Either Text [Value])
  , cccGetLists :: Manager -> Text -> IO (Either Text ListsJson)
  , cccRebindNew :: Manager -> Text -> SessionId -> Value -> IO (Either Text NewSessionResult)
  , cccSetupRepo :: Manager -> Text -> SessionId -> Value -> IO (Either Text ())
  , cccGetRepos :: Manager -> Text -> IO (Either Text [Value])
  , cccSendMessage :: Manager -> Text -> SessionId -> Maybe MessageSource -> [Text] -> Text -> IO (Either Text SendResult)
  , cccStartWs :: Text -> Int -> WsEventCallback -> IO (Either Text WsClient)
  , cccGetQuestions :: Manager -> Text -> SessionId -> IO (Either Text [PendingQuestionJson])
  , cccGetAttachmentLimits :: Manager -> Text -> IO (Either Text AttachmentLimitsWire)
  , cccUploadAttachment :: Manager -> Text -> SessionId -> Text -> Text -> BS.ByteString
      -> IO (Either Text Text)
  , cccAnswerQuestion :: Manager -> Text -> SessionId -> Text -> Text -> IO (Either Text Bool)
  }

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

dbg :: Text -> IO ()
dbg msg = hPutStrLn stderr ("[chat-channel] " <> T.unpack msg)

runChatChannel :: ChatChannel c => ChatChannelConfig -> c -> WatchState -> IO ()
runChatChannel cfg chan watchState = do
  sessions <- newSessionMap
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
        Nothing -> pure ()
        Just im@(InboundMessage src body mCbData _atts _replyTo) -> do
          dbg ("received: " <> body)
          let key = convKeyFromSource src
          case mCbData of
            Just cbData -> do
              handleCallback cfg chan sessions pendingAsks bgSessions key src cbData
            Nothing ->
              handleInboundWithSource cfg chan sessions wsConns pendingAsks bgSessions tabTracker ws tt
                                      key (imReplyTo im) (Just src) (imAttachments im) body
          loop sessions wsConns pendingAsks bgSessions tabTracker ws tt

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
  if isWatchCommand body
    then do
      dbg ("[watch] /watch command received, key=" <> ckConv key)
      handleWatchToggle chan watchState key body
      watchOn <- lookupWatch watchState key
      dbg ("[watch] watchOn=" <> (if watchOn then "true" else "false") <> ", ensuring WS conn")
      when watchOn $
        void (resolveSession cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key)
    else do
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
            handleInject cfg chan mSrc idx payload
          Right ChatCurrentTab -> do
            noticeIfIgnored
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
            handleNewSession cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key args
          Right (ChatBackground prompt) -> do
            noticeIfIgnored
            handleBackground cfg chan pendingAsks bgSessions key mSrc prompt
          Right (ChatSlash _cmd) -> do
            noticeIfIgnored
            sendSlash cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key mSrc body
          Right (ChatTabCommand _) -> do
            noticeIfIgnored
            sendSlash cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key mSrc body
          Right ChatTabList -> do
            noticeIfIgnored
            handleTabList cfg chan
          Right (ChatLast args) -> do
            noticeIfIgnored
            mSid <- sessionLookup sessions key
            handleLast cfg chan mSid key args
          Right (ChatPlain text) -> do
            consumed <- if null attachments
                          then answerPendingBgAsk cfg chan pendingAsks bgSessions key text
                          else pure False
            unless consumed $
              sendPlain cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs
                        key replyTo mSrc attachments text
          Left _ -> do
            noticeIfIgnored
            ccSend chan "error: invalid command"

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
                sessionInsert sessions key sid
                atomically (modifyTVar' tabTracker (Map.insert key (sid, tabs)))
                ensureWsConn cfg chan wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key sid
                ccSend chan ("focused tab " <> tabIndexToText idx)
                sendFocusBlock cfg chan idx sid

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
                  Right sr | srKind sr == "assistant"
                          , isAnswerShaped payload ->
                      ccSend chan ("/last " <> tabIndexToText idx
                                   <> " has no question waiting \8212 that message started a new turn")
                  Right _ -> pure ()
                  Left e -> ccSend chan ("error: " <> e)

isAnswerShaped :: Text -> Bool
isAnswerShaped t =
  let s = T.strip t
  in not (T.null s) && T.length s <= 16 && not (T.any (== ' ') s)

bgUsage :: Text
bgUsage = "usage: /bg <prompt>"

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

isBgHelpArg :: Text -> Bool
isBgHelpArg arg = T.strip arg `elem` ["-h", "--help"]

shortSessionId :: SessionId -> Text
shortSessionId = T.take 12 . sessionIdText

maxBgSessions :: Int
maxBgSessions = 4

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
      eMinted <- cccNewSession cfg mgr apiBase (A.object ["headless" .= A.Bool True])
      case eMinted >>= mkSessionId of
        Left e -> ccSend chan ("bg session failed: " <> e)
        Right bgSid -> do
          ss <- newStreamingState
          delivered <- newIORef (False, False)
          let callback =
                handleBgServerEvent cfg chan key pendingAsks bgSessions bgSid ss delivered
          eWs <- cccStartWs cfg (gcHost gwCfg) (gcWsPort gwCfg) callback
          case eWs of
            Left e -> ccSend chan ("bg session failed: " <> e)
            Right ws -> do
              wcFocus ws bgSid
              evictOldestBgSession pendingAsks bgSessions key
              bgInsert bgSessions key BgSession { bgSid = bgSid, bgWs = ws }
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

evictOldestBgSession :: PendingAsks -> BgSessions -> ConversationKey -> IO ()
evictOldestBgSession pendingAsks bgSessions key = do
  existing <- bgSessionsFor bgSessions key
  when (length existing >= maxBgSessions) $
    case existing of
      (oldest : _) -> void (retireBgSession pendingAsks bgSessions key (bgSid oldest))
      []           -> pure ()

retireBgSession
  :: PendingAsks -> BgSessions -> ConversationKey -> SessionId -> IO Bool
retireBgSession pendingAsks bgSessions key sid = do
  mSess <- bgRemove bgSessions key sid
  for_ mSess (wcClose . bgWs)
  dropPendingAsks pendingAsks sid
  pure (isJust mSess)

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
                wasTracked <- retireBgSession pendingAsks bgSessions key bgSid
                when wasTracked $ do
                  (wasDelivered, wasFailed) <- readIORef delivered
                  if wasDelivered
                    then unless wasFailed $ do
                      answer <- stripCursorText (cccStreamCfg cfg)
                                  <$> readIORef (ssAccumulated ss)
                      unless (T.null (T.strip answer)) $ ccSend chan answer
                    else ccSend chan ("bg session " <> shortSessionId bgSid
                                      <> " produced no reply")
          _ -> pure ()
    _ -> pure ()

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
      | boundSid == sid -> wcFocus ws sid
      | otherwise -> do
          atomically (modifyTVar' wsConns (Map.delete key))
          wcClose ws
          dbg ("[watch] ensureWsConn re-target " <> sessionIdText boundSid
               <> " -> " <> sessionIdText sid)
          connectWs
    Nothing -> do
      connectWs
  where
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
    SeAsk sid val
      | sid == focusedSid -> handleAsk cfg chan key pendingAsks sid val
    SeAskResolved _ val -> forgetAskByPrefix pendingAsks (extractAskId val)
    SeLists val -> handleLists cfg chan key tabTracker watchState thinkingTabs val
    _ -> pure ()

withStreamingState
  :: TVar (Map ConversationKey WsConn)
  -> ConversationKey
  -> (StreamingState -> IO ())
  -> IO ()
withStreamingState wsConns key act = do
  conns <- readTVarIO wsConns
  for_ (Map.lookup key conns) (\(_, _, ss) -> act ss)

isWatchCommand :: Text -> Bool
isWatchCommand body =
  case T.words (T.toLower (T.strip body)) of
    ["/watch"]           -> True
    ["/watch", "on"]     -> True
    ["/watch", "off"]    -> True
    ["/watch", "status"] -> True
    ["/watch", "-h"]     -> True
    _                    -> False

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
    _ -> do
      cur <- lookupWatch watchState key
      dbg ("[watch] toggle: currently " <> (if cur then "on" else "off"))
      newVal <- toggleWatch watchState key
      ccSend chan (watchConfirm newVal)
  where
    setWatch v = do
      withMVar (wsLock watchState) $ \_ -> do
        atomically (modifyTVar' (wsVar watchState) (Map.insert key v))
        persistWatch watchState
      ccSend chan (watchConfirm v)

watchConfirm :: Bool -> Text
watchConfirm True =
  "watch mode enabled — you will be notified when a tab needs your input or finishes thinking"
watchConfirm False =
  "watch mode disabled"

watchStatusMsg :: Bool -> Text
watchStatusMsg True  = "watch mode is on"
watchStatusMsg False = "watch mode is off"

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
        registerWatchedAsk pendingAsks sid q
        header <- watchHeader cfg sid "needs your input"
        ccSend chan (header <> ":\n" <> formatAsk (pqjQuestion q) (decodeOptions q))
    Nothing ->
      sendWatchNotification cfg chan sid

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

asksFor :: PendingAsks -> SessionId -> IO [PendingAsk]
asksFor pendingAsks sid =
  fromMaybe [] . Map.lookup sid <$> readTVarIO (paStore pendingAsks)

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

decodeOptions :: PendingQuestionJson -> [QuestionOption]
decodeOptions q = extractAskOptions (A.object ["options" .= A.Array (V.fromList (pqjOptions q))])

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

sessionJsonId :: Value -> Maybe Text
sessionJsonId (A.Object o) = asText =<< KeyMap.lookup (Key.fromText "id") o
sessionJsonId _ = Nothing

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


handleEntryUpdate
  :: ChatChannel c
  => ChatChannelConfig -> c -> StreamingState -> Value -> IO ()
handleEntryUpdate cfg chan ss val = do
  let streamCfg = cccStreamCfg cfg
      text = extractEntryText val
      turnText = extractTurnText val
  unless (T.null text) $ do
    finalized <- readIORef (ssFinalized ss)
    unless finalized $ do
      -- The separate-messages style treats the accumulator as the live text
      -- of the bubble it is growing, so it tracks the newest frame. The
      -- single-bubble style must NOT: its accumulator holds the recorded
      -- answers (the text of the NOTIFYING final message), and a frame
      -- previews the same response, so writing it here duplicates the answer.
      when (ccProgressStyle chan == PsSeparateMessages) $
        writeIORef (ssAccumulated ss) text
      when (ccProgressStyle chan == PsSingleBubble) $ do
        hasBubble <- isJust <$> readIORef (ssMsgId ss)
        when hasBubble $ do
          open <- editGateOpen cfg chan ss
          when open $ do
            edited <- updateBubble cfg chan ss
              (spliceContent ss (Just (if T.null turnText then "" else addCursor (cccStreamCfg cfg) turnText)))
            when edited (markBubbleEdited cfg ss)
      when (ccProgressStyle chan == PsSeparateMessages && ccSupportsStreaming chan) $ do
        now <- cccNow cfg
        mLastEdit <- readIORef (ssLastEdit ss)
        mMsgId <- readIORef (ssMsgId ss)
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

spliceContent :: StreamingState -> Maybe Text -> IO Text
spliceContent ss mPreview = do
  splices <- readIORef (ssSplices ss)
  accum <- readIORef (ssAccumulated ss)
  pure (bubbleText splices (fromMaybe accum mPreview) "")

editGateOpen
  :: ChatChannel c
  => ChatChannelConfig -> c -> StreamingState -> IO Bool
editGateOpen cfg chan ss = do
  now <- cccNow cfg
  mLast <- readIORef (ssLastBubbleEdit ss)
  let intervalMs = ccEditIntervalMs chan
      elapsedMs = case mLast of
        Nothing  -> intervalMs
        Just last' ->
          round (realToFrac (diffUTCTime now last') * (1000 :: Double))
  pure (elapsedMs >= intervalMs)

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

mergeAnswer :: Text -> Text -> Text -> Text
mergeAnswer accum prev next
  | T.null next = accum
  | T.null accum = next
  | not (T.null prev), prev `T.isPrefixOf` next = dropSuffix prev accum <> next
  | otherwise = accum <> "\n\n" <> next
  where
    dropSuffix suf t = case T.stripSuffix suf t of
      Just before -> T.dropWhileEnd (== '\n') before
      Nothing     -> t

stripCursorText :: StreamProgressConfig -> Text -> Text
stripCursorText = stripCursor

finalizeSingleBubble
  :: ChatChannel c
  => ChatChannelConfig -> c -> StreamingState -> IO ()
finalizeSingleBubble cfg chan ss = do
  mBubble <- readIORef (ssMsgId ss)
  let hadBubble = isJust mBubble
  when (isJust mBubble) $ do
    body <- spliceContent ss (Just "")
    over <- shouldFallBackToChunks cfg chan body
    if over
      then do
        dbg ("[bubble] progress body over limit ("
             <> T.pack (show (T.length body)) <> " chars); closing it")
        case mBubble of
          Just id' -> void (ccEditMessage chan id' overLimitCloseText)
          Nothing  -> pure ()
        writeIORef (ssMsgId ss) Nothing
      else void (updateBubble cfg chan ss (pure body))
  answer <- stripCursorText (cccStreamCfg cfg) <$> readIORef (ssAccumulated ss)
  dbg ("[bubble] delivering final answer as a new message ("
       <> T.pack (show (T.length answer)) <> " chars)")
  if T.null (T.strip answer)
    then
      when hadBubble $ ccSend chan closeNoticeText
    else ccSend chan answer

overLimitCloseText :: Text
overLimitCloseText = "turn finished - answer below"

closeNoticeText :: Text
closeNoticeText = "turn finished"

shouldFallBackToChunks :: ChatChannel c => ChatChannelConfig -> c -> Text -> IO Bool
shouldFallBackToChunks _cfg chan content =
  pure (maybe False (T.length content >) (ccChunkLimit chan))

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
        alreadyDelivered <- readIORef (ssFinalized ss)
        unless alreadyDelivered $
          case ccProgressStyle chan of
            PsSingleBubble -> do
              accum <- readIORef (ssAccumulated ss)
              prev <- readIORef (ssLastEntry ss)
              writeIORef (ssLastEntry ss) text
              writeIORef (ssAccumulated ss) (mergeAnswer accum prev text)
            PsSeparateMessages -> finalizeBubble cfg chan ss text True

handleActivity
  :: ChatChannel c
  => ChatChannelConfig -> c -> StreamingState -> Value -> IO ()
handleActivity cfg chan ss val =
  case extractActivityKind val of
    "harness-status" -> handleHarnessStatus cfg chan ss val
    "tool-call" -> handleToolCallActivity cfg chan ss val
    _ -> pure ()

handleHarnessStatus
  :: ChatChannel c
  => ChatChannelConfig -> c -> StreamingState -> Value -> IO ()
handleHarnessStatus cfg chan ss val =
  case extractActivityStatus val of
    "thinking" ->
      writeIORef (ssFinalized ss) False
    "idle" -> do
      case ccProgressStyle chan of
        PsSingleBubble -> do
          alreadyFinal <- readIORef (ssFinalized ss)
          unless alreadyFinal $
            finalizeSingleBubble cfg chan ss
        PsSeparateMessages -> do
          mMsgId <- readIORef (ssMsgId ss)
          accum <- readIORef (ssAccumulated ss)
          when (not (T.null accum) &&
                (not (ccSupportsStreaming chan) || isJust mMsgId)) $
            finalizeBubble cfg chan ss accum False
      resetStreamingState ss
      writeIORef (ssFinalized ss) True
    _ -> pure ()

handleToolCallActivity
  :: ChatChannel c
  => ChatChannelConfig -> c -> StreamingState -> Value -> IO ()
handleToolCallActivity cfg chan ss val = do
  case ccProgressStyle chan of
    PsSingleBubble -> case extractToolName val of
      Nothing -> pure ()
      Just toolName -> do
        accum <- readIORef (ssAccumulated ss)
        let mInput = extractToolInput val
            line = formatToolLine mempty toolName (fromMaybe "" mInput)
        modifyIORef' (ssSplices ss) (<> [(T.length accum, line)])
        hadBubble <- isJust <$> readIORef (ssMsgId ss)
        open <- editGateOpen cfg chan ss
        when open $ do
          edited <- updateBubble cfg chan ss (spliceContent ss (Just ""))
          when (edited && hadBubble) (markBubbleEdited cfg ss)
    PsSeparateMessages -> do
      mMsgId <- readIORef (ssMsgId ss)
      accum <- readIORef (ssAccumulated ss)
      when (not (T.null accum) &&
            (not (ccSupportsStreaming chan) || isJust mMsgId)) $
        finalizeBubble cfg chan ss accum False
      case extractToolName val of
        Nothing -> pure ()
        Just toolName -> do
          let mInput = extractToolInput val
              line = formatToolLine mempty toolName (fromMaybe "" mInput)
          ccSend chan line

handleAsk
  :: ChatChannel c
  => ChatChannelConfig -> c -> ConversationKey -> PendingAsks -> SessionId -> Value
  -> IO ()
handleAsk _cfg chan _key pendingAsks sid val = do
  let question = extractAskQuestion val
      askId = extractAskId val
      opts = extractAskOptions val
      kind = extractAskKind val
      gateHint = if kind == PakGate
                   then "\nReply: allow once / allow for session / allow always / reject"
                   else ""
  if null opts
    then ccSend chan (formatAsk question [] <> gateHint)
    else do
      let prefix = T.take 8 askId
      mMsgId <- ccSendWithOptions chan (formatAsk question opts) opts prefix
      case mMsgId of
        Just _  -> pure ()
        Nothing -> ccSend chan (formatAsk question opts)
  unless (T.null askId) $ do
    seqNo <- atomically $ do
      n <- readTVar (paNext pendingAsks)
      writeTVar (paNext pendingAsks) (n + 1)
      pure n
    let entry = PendingAsk { paAskId = askId, paKind = kind, paOptions = opts, paWatched = False, paSeq = seqNo }
    atomically (modifyTVar' (paStore pendingAsks) (Map.insertWith (++) sid [entry]))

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
    Left refusal -> sendTo refusal
    Right (ids, notes) -> do
      mapM_ sendTo notes
      eResult <- cccSendMessage cfg mgr apiBase sid mSrc ids text
      case eResult of
        Right sr | srKind sr == "error" -> sendTo (fromMaybe "error" (srError sr))
        Right sr | not (T.null (srResponse sr)) -> sendTo (srResponse sr)
        Right _ -> pure ()
        Left e -> sendTo ("error: " <> e)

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
    go _ _ ids notes [] = pure (Right (reverse ids, reverse notes))
    go limits maxBytes ids notes (a : rest) = case raSize a of
      Just n | n > maxBytes ->
        pure (Left (tooLargeText (attachmentName a) (alwMaxFileMb limits)))
      _ -> do
        eBytes <- ccFetchAttachment chan replyTo a
        case eBytes of
          Left e -> pure (Left (fetchFailedText (ccPlatformName chan)
                                                (attachmentName a) e))
          Right bytes
            | BS.length bytes > maxBytes ->
                pure (Left (tooLargeText (attachmentName a) (alwMaxFileMb limits)))
            | otherwise -> do
                eUploaded <- uploadOne a bytes
                case eUploaded of
                  Left e -> pure (Left (uploadFailedText (attachmentName a) e))
                  Right aid
                    | aid `elem` ids ->
                        go limits maxBytes ids (duplicateText : notes) rest
                    | otherwise ->
                        go limits maxBytes (aid : ids) notes rest

    uploadOne a bytes = do
      let digest = sha256Hex bytes
          name = fromMaybe "file" (raFileName a)
      cccUploadAttachment cfg mgr apiBase sid name digest bytes

sha256Hex :: BS.ByteString -> Text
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

fetchFailedText :: Text -> Text -> Text -> Text
fetchFailedText platform name reason =
  "not delivered: could not retrieve " <> name
    <> " from " <> platform <> " (" <> boundedReason reason <> ")."

boundedReason :: Text -> Text
boundedReason t =
  let flat = T.unwords (T.words (T.filter (not . isControl) t))
  in if T.null flat then "no reason given"
     else if T.length flat > 200 then T.take 200 flat <> "\8230" else flat

uploadFailedText :: Text -> Text -> Text
uploadFailedText name e = "not delivered: the gateway refused " <> name <> ": " <> e

duplicateText :: Text
duplicateText = "the same file was sent twice; it is attached once."

notAttachedText :: Int -> Text
notAttachedText n = tshow n <> " attachment" <> (if n == 1 then "" else "s")
  <> " not attached: only a plain message can carry files."

tshow :: Show a => a -> Text
tshow = T.pack . show

defaultWireLimits :: AttachmentLimitsWire
defaultWireLimits = AttachmentLimitsWire
  { alwMaxFileMb = 20, alwMaxFilesPerMessage = 10, alwMaxUnsentMbPerSession = 200 }


sendSlash
  :: ChatChannel c
  => ChatChannelConfig -> c -> SessionMap -> TVar (Map ConversationKey WsConn)
  -> PendingAsks -> BgSessions -> TVar (Map ConversationKey (SessionId, [TabJson]))
  -> WatchState -> ThinkingTabs
  -> ConversationKey -> Maybe MessageSource -> Text
  -> IO ()
sendSlash cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key mSrc body =
  sendPlain cfg chan sessions wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs
            key "" mSrc [] body

data NewOutcome = NewOutcome
  { noSid         :: Text
  , noRebindError :: Maybe Text
  , noOldSid      :: Maybe Text
  , noProvider    :: Maybe Text
  , noModel       :: Maybe Text
  }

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
        ensureWsConn cfg chan wsConns pendingAsks bgSessions tabTracker watchState thinkingTabs key sid
        for_ (noRebindError out) $ \e ->
          ccSend chan ("warning: /new tab rebind failed: " <> e)
        mRepoErr <- setupRepoFor cfg mgr apiBase sid (naRepo na) (naBranch na)
        for_ mRepoErr $ \e -> ccSend chan ("repo setup failed: " <> e)
        ccSend chan (newConfirmation out)

newConfirmation :: NewOutcome -> Text
newConfirmation out = case (noOldSid out, noProvider out, noModel out) of
  (Just oldSid, Just prov, Just model) ->
    renderNewSessionConfirmation (noSid out) prov model oldSid
  _ -> "new session " <> noSid out

setupRepoFor
  :: ChatChannelConfig -> Manager -> Text -> SessionId -> Maybe Text
  -> Maybe Text -> IO (Maybe Text)
setupRepoFor cfg mgr apiBase sid mRepo mBranch = case mRepo of
  Nothing  -> pure Nothing
  Just raw -> do
    url <- resolveRepoArg cfg mgr apiBase raw
    eRes <- cccSetupRepo cfg mgr apiBase sid (setupRepoBody url mBranch)
    pure (either Just (const Nothing) eRes)

resolveRepoArg :: ChatChannelConfig -> Manager -> Text -> Text -> IO Text
resolveRepoArg cfg mgr apiBase raw = do
  eRepos <- cccGetRepos cfg mgr apiBase
  pure $ case eRepos of
    Right repos | Just url <- lookupRepoUrl (T.strip raw) repos -> url
    _ -> raw

lookupRepoUrl :: Text -> [Value] -> Maybe Text
lookupRepoUrl rid repos = listToMaybe
  [ url
  | A.Object o <- repos
  , Just (A.String i) <- [KeyMap.lookup (Key.fromText "id") o]
  , i == rid
  , Just (A.String url) <- [KeyMap.lookup (Key.fromText "url") o]
  ]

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
      when (viewTag view /= "empty") $ ccSend chan (renderLast view)
    _ -> pure ()
  where
    findTabName lj i = case [ t | t <- ljTabs lj, tjIndex t == tabIndexToInt i ] of
      (t : _) -> nameOf lj t
      [] -> Nothing

handleCallback
  :: ChatChannel c
  => ChatChannelConfig -> c -> SessionMap -> PendingAsks -> BgSessions
  -> ConversationKey -> MessageSource -> Text
  -> IO ()
handleCallback cfg chan sessions pendingAsks bgSessions key _src cbData = do
  case parseCallbackData cbData of
    Nothing -> pure ()
    Just (prefix, idx) -> do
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

answerableSids :: SessionMap -> BgSessions -> ConversationKey -> IO [SessionId]
answerableSids sessions bgSessions key = do
  mFocused <- sessionLookup sessions key
  bgSids <- map bgSid <$> bgSessionsFor bgSessions key
  pure (maybe [] pure mFocused <> bgSids)

answerAsk
  :: ChatChannel c
  => ChatChannelConfig -> c -> PendingAsks -> SessionId -> Text -> Text -> IO Bool
answerAsk cfg chan pendingAsks sid askId answer = do
  r <- answerAskRaw cfg pendingAsks sid askId answer
  case r of
    Left e -> do
      ccSend chan ("answer failed: " <> e)
      pure True
    Right accepted ->
      ccSend chan
        (if accepted
           then "✓ " <> answer
           else "question was already resolved; answer not accepted")
        >> pure accepted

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
      watched =
        [ (sess, ask)
        | (sess, asks) <- Map.toList asksMap
        , sess `notElem` bgIds
        , Just ask <- [earliestRegistered (filter paWatched asks)]
        ]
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
          r <- answerAskRaw cfg pendingAsks sid (paAskId ask) body
          case r of
            Right accepted -> do
              ccSend chan
                (if accepted
                   then "✓ " <> body
                   else "question was already resolved; answer not accepted")
              pure accepted
            Left e
              | gateGrammarRejectionMsg `T.isInfixOf` e -> pure False
              | otherwise -> do
                  ccSend chan ("answer failed: " <> e)
                  pure False
      | otherwise -> do
          answerAsk cfg chan pendingAsks sid (paAskId ask) (resolveAnswer (paOptions ask) body)

oldestAcross :: [(SessionId, PendingAsk)] -> Maybe (SessionId, PendingAsk)
oldestAcross = foldl' pick Nothing
  where
    pick Nothing x = Just x
    pick (Just best) x
      | paSeq (snd x) < paSeq (snd best) = Just x
      | otherwise                        = Just best

earliestRegistered :: [PendingAsk] -> Maybe PendingAsk
earliestRegistered = foldl' pick Nothing
  where
    pick Nothing ask = Just ask
    pick (Just best) ask
      | paSeq ask < paSeq best = Just ask
      | otherwise              = Just best

resolveAnswer :: [QuestionOption] -> Text -> Text
resolveAnswer opts body
  | Just opt <- numericOption opts body = qoLabel opt
  | otherwise                          = body

numericOption :: [QuestionOption] -> Text -> Maybe QuestionOption
numericOption opts body
  | T.null t || T.length t > 6 || not (T.all isDigit t) = Nothing
  | otherwise = atIndex opts (T.foldl' step 0 t - 1)
  where
    t = T.strip body
    step acc c = acc * 10 + (fromEnum c - fromEnum '0')

handleLists
  :: ChatChannel c
  => ChatChannelConfig -> c -> ConversationKey
  -> TVar (Map ConversationKey (SessionId, [TabJson]))
  -> WatchState -> ThinkingTabs -> Value -> IO ()
handleLists cfg chan key tabTracker watchState thinkingTabs val = do
  seedThinkingTabsFromLists watchState thinkingTabs key val
  let apiBase = gcApiBase (cccGateway cfg)
      mgr = cccHttpManager cfg
  eTabs <- httpGetTabs mgr apiBase
  case eTabs of
    Left _ -> pure ()
    Right newTabs -> do
      tracker <- readTVarIO tabTracker
      case Map.lookup key tracker of
        Nothing -> pure ()
        Just (focusedSid, _oldTabs) -> do
          let newSessionIds = mapMaybe tjSessionId newTabs
          if focusedSid `elem` mapMaybe mkSessionId' newSessionIds
            then do
              atomically (modifyTVar' tabTracker (Map.insert key (focusedSid, newTabs)))
            else do
              ccSend chan ("tab closed (session " <> sessionIdText focusedSid
                        <> "); a new tab will be created on your next message")
              atomically (modifyTVar' tabTracker (Map.delete key))
  where
    mkSessionId' t = case mkSessionId t of Right s -> Just s; Left _ -> Nothing

seedThinkingTabsFromLists :: WatchState -> ThinkingTabs -> ConversationKey -> Value -> IO ()
seedThinkingTabsFromLists watchState thinkingTabs key val = do
  watchOn <- lookupWatch watchState key
  when watchOn $ do
    let sids = extractThinkingSessionIds val
    unless (null sids) $ do
      dbg ("[watch] seeding thinking tabs from lists snapshot: key=" <> ckConv key
        <> " count=" <> T.pack (show (length sids)))
      atomically (modifyTVar' thinkingTabs (Map.insert key (Set.fromList sids)))

extractThinkingSessionIds :: Value -> [SessionId]
extractThinkingSessionIds val =
  case val of
    A.Object o -> case KeyMap.lookup (Key.fromText "thinkingSessionIds") o of
      Just (A.Array arr) -> mapMaybe (\case
        A.String t -> either (const Nothing) Just (mkSessionId t)
        _           -> Nothing) (foldr (:) [] arr)
      _ -> []
    _ -> []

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

atIndex :: [a] -> Int -> Maybe a
atIndex [] _ = Nothing
atIndex (x:_) 0 = Just x
atIndex (_:xs) n = atIndex xs (n - 1)

extractAskId :: Value -> Text
extractAskId val =
  case val of
    A.Object o -> fromMaybe "" (asText =<< KeyMap.lookup (Key.fromText "id") o)
    _ -> ""

extractAskKind :: Value -> PendingAskKind
extractAskKind val =
  case val of
    A.Object o -> case KeyMap.lookup (Key.fromText "kind") o of
      Just (A.String t) -> pendingAskKindFromText t
      _ -> PakAskHuman
    _ -> PakAskHuman

gateGrammarRejectionMsg :: Text
gateGrammarRejectionMsg = "gate questions accept only approval scope words"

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

formatQuestionWithOptions :: Text -> [QuestionOption] -> Text
formatQuestionWithOptions = formatAsk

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

extractActivityKind :: Value -> Text
extractActivityKind val =
  case val of
    A.Object o -> fromMaybe "" (asText =<< KeyMap.lookup (Key.fromText "kind") o)
    _ -> ""

extractNoticeText :: Value -> Maybe Text
extractNoticeText val = do
  p <- payloadObject val
  case KeyMap.lookup (Key.fromText "sessionNotice") p of
    Just (A.String t) | not (T.null t) -> Just t
    _ -> Nothing

extractFailureHeadline :: Value -> Maybe Text
extractFailureHeadline val = do
  p <- payloadObject val
  failure <- KeyMap.lookup (Key.fromText "failure") p
  case failure of
    A.Object fo -> asText =<< KeyMap.lookup (Key.fromText "headline") fo
    _           -> Nothing

extractActivityHeadline :: Value -> Maybe Text
extractActivityHeadline val =
  case val of
    A.Object o
      | extractActivityKind val == "turn-error" -> asText =<< KeyMap.lookup (Key.fromText "headline") o
    _ -> Nothing

payloadObject :: Value -> Maybe (KeyMap.KeyMap Value)
payloadObject val =
  case val of
    A.Object o -> case KeyMap.lookup (Key.fromText "payload") o of
      Just (A.Object p) -> Just p
      _                 -> Nothing
    _ -> Nothing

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

extractDirection :: Value -> Text
extractDirection val =
  case val of
    A.Object o -> fromMaybe "" (asText =<< KeyMap.lookup (Key.fromText "direction") o)
    _ -> ""

extractActivityStatus :: Value -> Text
extractActivityStatus val =
  case val of
    A.Object o -> fromMaybe "" (asText =<< KeyMap.lookup (Key.fromText "status") o)
    _ -> ""

extractToolName :: Value -> Maybe Text
extractToolName val =
  case val of
    A.Object o
      | extractActivityKind val == "tool-call"
        -> asText =<< KeyMap.lookup (Key.fromText "tool") o
    _ -> Nothing

extractToolInput :: Value -> Maybe Text
extractToolInput val =
  case val of
    A.Object o
      | extractActivityKind val == "tool-call"
        -> asText =<< KeyMap.lookup (Key.fromText "input") o
    _ -> Nothing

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

asText :: Value -> Maybe Text
asText (A.String t) = Just t
asText _ = Nothing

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
