{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.StreamBroker
  ( BrokerEvent (..)
  , Subscriber (..)
  , StreamBroker (..)
  , newStreamBroker
  , subscribe
  , subscribeSeq
  , withSessionSendLock
  , unsubscribe
  , updateSubscriberSession
  , broadcast
  , takeNewEntries
  , readEntryCursor
  , broadcastLists
  , broadcastAgentDefsChanged
  , broadcastSkillsChanged
  , broadcastReposChanged
  , broadcastChanged
  , broadcastMachinesChanged
  , subscriberCount
  , thinkingSessions
  , workingSessions
  , setThinking
  , touchThinking
  , markContextWarned
  , reconcileStaleThinking
  , LiveTurn (..)
  , TurnPhase (..)
  , TurnEnd (..)
  , turnPhaseText
  , turnEndText
  , liveTurns
  , addLiveTurn
  , setLiveTurnPhase
  , stopLiveTurns
  , removeLiveTurn
  , LiveReply (..)
  , setLiveReply
  , clearLiveReply
  , readLiveReply
  , setNeedsYou
  , needsYouSessions
  , setLeftAsking
  , setFailedSessions
  , setSessionFailed
  , failedSessions
  ) where

import Control.Concurrent.MVar (MVar, modifyMVar_, newMVar, withMVar)
import Control.Concurrent.STM (TVar, atomically, modifyTVar', newTVarIO, readTVar, readTVarIO, stateTVar, writeTVar)
import Control.Exception (SomeException, catch)
import Control.Monad (when, unless, filterM, forM_)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.Aeson (Value, object, (.=))
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime, getCurrentTime, diffUTCTime)
import System.Timeout (timeout)

import Katip (Severity (..), ls)

import Seal.Core.Types (sessionIdText)
import Seal.Gateway.Types.Core (SessionId)
import Seal.Gateway.Types.Stream (BrokerEvent (..), ChangedArea)
import Seal.Harness.Id (harnessIdToText, newHarnessId)
import Seal.Logging.Global (globalLogIO)

data Subscriber = Subscriber
  { subSessionRef :: TVar SessionId
  , subSend       :: Maybe Int -> BrokerEvent -> IO ()
  , subClose      :: IO ()
  , subStrikes    :: IORef Int
  , subShut       :: IORef Bool
  , subLock       :: MVar ()
  }

data StreamBroker = StreamBroker
  { sbSubs :: TVar [Subscriber]
  , sbCap :: Int
  , sbThinking :: TVar (Map.Map SessionId UTCTime)
  , sbEntryCursors :: TVar (Map.Map SessionId Int)
  , sbTurns :: TVar (Map.Map SessionId [LiveTurn])
  , sbBootId :: Text
  , sbLive :: TVar (Map.Map SessionId LiveReply)
  , sbNeedsYou :: TVar (Map.Map SessionId (Int, Int))
  , sbLeftAsking :: TVar (Set SessionId)
  , sbFailed :: TVar (Set SessionId)
  , sbSeqs :: TVar (Map.Map SessionId (MVar Int))
  , sbContextWarned :: TVar (Set SessionId)
  }

newStreamBroker :: Int -> IO StreamBroker
newStreamBroker cap =
  StreamBroker
    <$> newTVarIO []
    <*> pure cap
    <*> newTVarIO Map.empty
    <*> newTVarIO Map.empty
    <*> newTVarIO Map.empty
    <*> (("b_" <>) . harnessIdToText <$> newHarnessId)
    <*> newTVarIO Map.empty
    <*> newTVarIO Map.empty
    <*> newTVarIO Set.empty
    <*> newTVarIO Set.empty
    <*> newTVarIO Map.empty
    <*> newTVarIO Set.empty

markContextWarned :: StreamBroker -> SessionId -> IO Bool
markContextWarned broker sid = atomically $ do
  seen <- readTVar (sbContextWarned broker)
  if Set.member sid seen
    then pure False
    else writeTVar (sbContextWarned broker) (Set.insert sid seen) >> pure True

setNeedsYou :: StreamBroker -> SessionId -> Int -> Int -> IO ()
setNeedsYou broker sid questions approvals = atomically $ modifyTVar' (sbNeedsYou broker) $
  if questions + approvals > 0 then Map.insert sid (questions, approvals) else Map.delete sid

needsYouSessions :: StreamBroker -> IO (Set SessionId)
needsYouSessions broker =
  Set.union . Map.keysSet <$> readTVarIO (sbNeedsYou broker) <*> readTVarIO (sbLeftAsking broker)

setLeftAsking :: StreamBroker -> Set SessionId -> IO ()
setLeftAsking broker = atomically . writeTVar (sbLeftAsking broker)

setFailedSessions :: StreamBroker -> Set SessionId -> IO ()
setFailedSessions broker = atomically . writeTVar (sbFailed broker)

setSessionFailed :: StreamBroker -> SessionId -> Bool -> IO ()
setSessionFailed broker sid failed =
  atomically $ modifyTVar' (sbFailed broker) (if failed then Set.insert sid else Set.delete sid)

failedSessions :: StreamBroker -> IO (Set SessionId)
failedSessions broker = readTVarIO (sbFailed broker)

data LiveReply = LiveReply
  { _liveReply_responseId :: !Text
  , _liveReply_turnId :: !(Maybe Text)
  , _liveReply_rev :: !Int
  , _liveReply_text :: !Text
  }
  deriving stock (Eq, Show)

setLiveReply :: StreamBroker -> SessionId -> LiveReply -> IO ()
setLiveReply broker sid r = atomically $ modifyTVar' (sbLive broker) (Map.insert sid r)

clearLiveReply :: StreamBroker -> SessionId -> IO ()
clearLiveReply broker sid = atomically $ modifyTVar' (sbLive broker) (Map.delete sid)

readLiveReply :: StreamBroker -> SessionId -> IO (Maybe LiveReply)
readLiveReply broker sid = Map.lookup sid <$> readTVarIO (sbLive broker)

sessionSeqVar :: StreamBroker -> SessionId -> IO (MVar Int)
sessionSeqVar broker sid = do
  m <- readTVarIO (sbSeqs broker)
  case Map.lookup sid m of
    Just v -> pure v
    Nothing -> do
      v <- newMVar 0
      atomically $ do
        m' <- readTVar (sbSeqs broker)
        case Map.lookup sid m' of
          Just existing -> pure existing
          Nothing -> do
            writeTVar (sbSeqs broker) (Map.insert sid v m')
            pure v

-- | Run an action with the session's send lock held, given the number of
-- the last event sent for the session (0 before the first). No event for
-- the session is sent while it runs, so what it reads is the state right
-- after that event. The action must not broadcast for the same session.
withSessionSendLock :: StreamBroker -> SessionId -> (Int -> IO a) -> IO a
withSessionSendLock broker sid act = do
  v <- sessionSeqVar broker sid
  withMVar v act

data TurnPhase = TurnStarting | TurnRunning | TurnStopping
  deriving stock (Eq, Show)

data TurnEnd = TurnCompleted | TurnFailed | TurnStopped
  deriving stock (Eq, Show)

turnPhaseText :: TurnPhase -> Text
turnPhaseText = \case
  TurnStarting -> "starting"
  TurnRunning -> "running"
  TurnStopping -> "stopping"

turnEndText :: TurnEnd -> Text
turnEndText = \case
  TurnCompleted -> "completed"
  TurnFailed -> "failed"
  TurnStopped -> "stopped"

data LiveTurn = LiveTurn
  { _liveTurn_id :: !Text
  , _liveTurn_phase :: !TurnPhase
  , _liveTurn_startedAt :: !UTCTime
  }
  deriving stock (Eq, Show)

liveTurns :: StreamBroker -> SessionId -> IO [LiveTurn]
liveTurns broker sid = fromMaybe [] . Map.lookup sid <$> readTVarIO (sbTurns broker)

addLiveTurn :: StreamBroker -> SessionId -> Text -> IO LiveTurn
addLiveTurn broker sid tid = do
  now <- getCurrentTime
  let turn = LiveTurn { _liveTurn_id = tid, _liveTurn_phase = TurnStarting, _liveTurn_startedAt = now }
  atomically $ do
    modifyTVar' (sbTurns broker) (Map.insertWith (flip (<>)) sid [turn])
    modifyTVar' (sbLeftAsking broker) (Set.delete sid)
  pure turn

setLiveTurnPhase :: StreamBroker -> SessionId -> Text -> TurnPhase -> IO (Maybe LiveTurn)
setLiveTurnPhase broker sid tid phase = atomically $ stateTVar (sbTurns broker) $ \m ->
  let turns = fromMaybe [] (Map.lookup sid m)
      change t
        | _liveTurn_id t == tid && _liveTurn_phase t /= TurnStopping && _liveTurn_phase t /= phase =
            t { _liveTurn_phase = phase }
        | otherwise = t
      turns' = map change turns
      changed = [ t' | (t, t') <- zip turns turns', t /= t' ]
  in case changed of
       (t' : _) -> (Just t', Map.insert sid turns' m)
       []       -> (Nothing, m)

stopLiveTurns :: StreamBroker -> SessionId -> IO [LiveTurn]
stopLiveTurns broker sid = atomically $ stateTVar (sbTurns broker) $ \m ->
  let turns = fromMaybe [] (Map.lookup sid m)
      turns' = map (\t -> t { _liveTurn_phase = TurnStopping }) turns
      changed = [ t' | (t, t') <- zip turns turns', t /= t' ]
  in (changed, if null turns then m else Map.insert sid turns' m)

removeLiveTurn :: StreamBroker -> SessionId -> Text -> IO (Maybe LiveTurn)
removeLiveTurn broker sid tid = atomically $ stateTVar (sbTurns broker) $ \m ->
  let turns = fromMaybe [] (Map.lookup sid m)
      (gone, kept) = (filter ((== tid) . _liveTurn_id) turns, filter ((/= tid) . _liveTurn_id) turns)
      m' = if null kept then Map.delete sid m else Map.insert sid kept m
  in case gone of
       (t : _) -> (Just t, m')
       []      -> (Nothing, m)

readEntryCursor :: StreamBroker -> SessionId -> IO Int
readEntryCursor broker sid =
  fromMaybe 0 . Map.lookup sid <$> readTVarIO (sbEntryCursors broker)

takeNewEntries
  :: StreamBroker -> SessionId -> [(Int, a)] -> IO [(Int, a)]
takeNewEntries broker sid entries = do
  let total = length entries
  start <- atomically $ stateTVar (sbEntryCursors broker) $ \cursors ->
    let prior = fromMaybe 0 (Map.lookup sid cursors)
    in if prior > total
         then (0, Map.insert sid total cursors)
         else (prior, Map.insert sid total cursors)
  pure (drop start entries)

subscribe :: StreamBroker -> SessionId -> (BrokerEvent -> IO ()) -> IO () -> IO (TVar SessionId)
subscribe broker session sendfn = subscribeSeq broker session (const sendfn)

subscribeSeq :: StreamBroker -> SessionId -> (Maybe Int -> BrokerEvent -> IO ()) -> IO () -> IO (TVar SessionId)
subscribeSeq broker session sendfn closefn = do
  ref <- newTVarIO session
  strikes <- newIORef 0
  shut <- newIORef False
  sendLock <- newMVar ()
  let closeOnce = withMVar sendLock $ \_ -> do
        alreadyShut <- atomicModifyIORef' shut (True,)
        unless alreadyShut closefn
      guardedSend mSeq ev = do
        withMVar sendLock $ \_ -> do
          isShut <- readIORef shut
          unless isShut (sendfn mSeq ev)
  atomically $ do
    subs <- readTVar (sbSubs broker)
    when (length subs < sbCap broker) $
      writeTVar (sbSubs broker) (subs <> [Subscriber ref guardedSend closeOnce strikes shut sendLock])
  pure ref

unsubscribe :: StreamBroker -> TVar SessionId -> IO ()
unsubscribe broker ref =
  atomically $ modifyTVar' (sbSubs broker) (filter (\s -> subSessionRef s /= ref))

updateSubscriberSession :: TVar SessionId -> SessionId -> IO ()
updateSubscriberSession ref sid = atomically (writeTVar ref sid)

broadcastSlowThresholdUs :: Int
broadcastSlowThresholdUs = 100_000

broadcast :: StreamBroker -> BrokerEvent -> IO ()
broadcast broker event = case eventSession event of
  Nothing -> fanOut broker Nothing event
  Just sid -> do
    touchThinking broker sid
    v <- sessionSeqVar broker sid
    modifyMVar_ v $ \n -> do
      fanOut broker (Just (n + 1)) event
      pure (n + 1)

fanOut :: StreamBroker -> Maybe Int -> BrokerEvent -> IO ()
fanOut broker mSeq event = do
  subs <- readTVarIO (sbSubs broker)
  startedAt <- getCurrentTime
  live <- filterM (deliverTo event) subs
  finishedAt <- getCurrentTime
  when (length live < length subs) $ do
    let dead = filter (\s -> subSessionRef s `notElem` map subSessionRef live) subs
    globalLogIO WarningS (ls ("[broadcast] pruning "
      <> T.pack (show (length dead)) <> " of " <> T.pack (show (length subs))
      <> " subscriber(s)"))
    forM_ dead $ \s -> subClose s `catch` \(_ :: SomeException) -> pure ()
    let deadRefs = map subSessionRef dead
    atomically $ modifyTVar' (sbSubs broker)
      (filter (\s -> subSessionRef s `notElem` deadRefs))
  let elapsedUs = round (realToFrac (diffUTCTime finishedAt startedAt) * 1e6 :: Double) :: Int
  when (elapsedUs >= broadcastSlowThresholdUs) $
    globalLogIO WarningS (ls ("[broadcast] fan-out took "
      <> T.pack (show elapsedUs) <> "us across "
      <> T.pack (show (length subs)) <> " subscriber(s)"))
  where
    deliverTo ev s =
      (do
         ok <- shouldSend ev s
         if ok
           then do
             sendStartedAt <- getCurrentTime
             sent <- timeout sendTimeoutMicros (subSend s mSeq ev)
             sendFinishedAt <- getCurrentTime
             let waitedUs = round
                   (realToFrac (diffUTCTime sendFinishedAt sendStartedAt) * 1e6 :: Double) :: Int
                 tag = eventTag ev
             case sent of
               Just () -> do
                 writeIORef (subStrikes s) 0
                 pure True
               Nothing -> do
                 globalLogIO WarningS (ls ("[broadcast] send TIMED OUT after "
                   <> T.pack (show waitedUs) <> "us: event=" <> tag
                   <> " seq=" <> maybe "none" (T.pack . show) mSeq))
                 n <- atomicModifyIORef' (subStrikes s) (\n -> (n + 1, n + 1))
                 pure (n < maxSendStrikes)
           else pure True)
        `catch` \(e :: SomeException) -> do
          globalLogIO InfoS (ls ("[broadcast] send failed: event=" <> eventTag ev
            <> ": " <> T.pack (show e)))
          pure False
    sendTimeoutMicros :: Int
    sendTimeoutMicros = 2_000_000
    maxSendStrikes :: Int
    maxSendStrikes = 3
    shouldSend ev s = case ev of
      BeListsSnapshot _  -> pure True
      BeHarnessStatus _  -> pure True
      BeActivity _ _      -> pure True
      BeAgentDefsChanged  -> pure True
      BeSkillsChanged     -> pure True
      BeReposChanged      -> pure True
      BeChanged _         -> pure True
      BeHealth _          -> pure True
      BeMachinesChanged   -> pure True
      BeEntryRecorded sid _ -> matchSession s sid
      BeEntryUpdate sid _   -> matchSession s sid
      BeAsk sid _          -> matchSession s sid
      BeAskResolved sid _  -> matchSession s sid
    matchSession s sid = do
      subSid <- readTVarIO (subSessionRef s)
      pure (subSid == sid)

eventTag :: BrokerEvent -> Text
eventTag = \case
  BeEntryRecorded _ _ -> "entry"
  BeEntryUpdate _ _   -> "entry-update"
  BeAsk _ _           -> "ask"
  BeAskResolved _ _   -> "ask_resolved"
  BeActivity _ _      -> "activity"
  BeHarnessStatus _   -> "harness-status"
  BeListsSnapshot _   -> "lists"
  BeAgentDefsChanged  -> "agent-defs-changed"
  BeSkillsChanged     -> "skills-changed"
  BeReposChanged      -> "repos-changed"
  BeChanged _         -> "changed"
  BeHealth _          -> "health"
  BeMachinesChanged   -> "machines-changed"

eventSession :: BrokerEvent -> Maybe SessionId
eventSession = \case
  BeEntryRecorded sid _ -> Just sid
  BeEntryUpdate sid _   -> Just sid
  BeAsk sid _           -> Just sid
  BeAskResolved sid _   -> Just sid
  BeActivity sid _      -> Just sid
  BeHarnessStatus _     -> Nothing
  BeListsSnapshot _     -> Nothing
  BeAgentDefsChanged    -> Nothing
  BeSkillsChanged       -> Nothing
  BeReposChanged        -> Nothing
  BeChanged _           -> Nothing
  BeHealth _            -> Nothing
  BeMachinesChanged     -> Nothing

broadcastLists :: StreamBroker -> Value -> IO ()
broadcastLists broker snap = broadcast broker (BeListsSnapshot snap)
broadcastAgentDefsChanged :: StreamBroker -> IO ()
broadcastAgentDefsChanged broker = broadcast broker BeAgentDefsChanged

broadcastSkillsChanged :: StreamBroker -> IO ()
broadcastSkillsChanged broker = broadcast broker BeSkillsChanged

broadcastReposChanged :: StreamBroker -> IO ()
broadcastReposChanged broker = broadcast broker BeReposChanged

broadcastChanged :: StreamBroker -> ChangedArea -> IO ()
broadcastChanged broker = broadcast broker . BeChanged

broadcastMachinesChanged :: StreamBroker -> IO ()
broadcastMachinesChanged broker = broadcast broker BeMachinesChanged

subscriberCount :: StreamBroker -> IO Int
subscriberCount broker = length <$> readTVarIO (sbSubs broker)

thinkingSessions :: StreamBroker -> IO (Set SessionId)
thinkingSessions broker =
  Map.keysSet <$> readTVarIO (sbThinking broker)

workingSessions :: StreamBroker -> IO (Set SessionId)
workingSessions broker = atomically $ do
  thinking <- readTVar (sbThinking broker)
  turns <- readTVar (sbTurns broker)
  pure (Map.keysSet thinking `Set.union` Map.keysSet (Map.filter (not . null) turns))

setThinking :: StreamBroker -> SessionId -> Bool -> IO ()
setThinking broker sid thinking = do
  now <- getCurrentTime
  atomically $ modifyTVar' (sbThinking broker)
    (\m -> if thinking then Map.insert sid now m else Map.delete sid m)

touchThinking :: StreamBroker -> SessionId -> IO ()
touchThinking broker sid = do
  now <- getCurrentTime
  atomically $ modifyTVar' (sbThinking broker) (Map.adjust (const now) sid)

-- | Clear thinking sessions that have gone silent for longer than the
-- given threshold (in seconds) /and/ that the caller reports as not busy,
-- broadcasting an @idle@ harness-status for each. Returns the cleared
-- set. This is a safety net for a turn that died without its bracket
-- cleanup broadcasting @idle@ (a process killed mid-turn, an exception
-- that escaped the bracket), so a page refresh does not show a dead
-- session as thinking forever.
--
-- It must NEVER fire for a session that is still working. Every consumer
-- of @harness-status idle@ treats it as "the turn is over": the web
-- sidebar flips the tab to idle-unread (which sorts to the TOP of Active
-- Tabs), the chat channels' @\/watch@ set drops it, and a @\/bg@
-- conversation closes its connection. A mid-turn idle is therefore a
-- user-visible lie, and the turn's remaining output streams into a tab
-- that claims to be finished. (Observed: a 34-minute turn was cleared at
-- the 30-minute mark while it was still emitting tool calls.)
--
-- Two independent guards, both of which must say "quiet" for a session to
-- be cleared:
--
-- 1. /Silence./ The stamp is refreshed by 'touchThinking' on every
--    session-scoped broadcast, so this measures the gap since the last
--    entry / tool call / status change, not the age of the turn.
-- 2. /The caller's busy predicate./ The gateway passes "a turn is in
--    flight for this session, or it still has running background
--    children" — a parent parked on a long, silent sub-agent run is alive,
--    not stale. A busy session's stamp is restarted instead, so the next
--    sweep leaves it alone.
reconcileStaleThinking
  :: StreamBroker
  -> (SessionId -> IO Bool)
  -> Int
  -> IO (Set SessionId)
reconcileStaleThinking broker isBusy maxIdleSec = do
  now <- getCurrentTime
  let threshold = fromIntegral maxIdleSec :: Double
      silentEnough t = realToFrac (now `diffUTCTime` t) >= threshold
  candidates <- Map.filter silentEnough <$> readTVarIO (sbThinking broker)
  busy <- filterM (isBusy . fst) (Map.toList candidates)
  let busySids = Set.fromList (map fst busy)
      silentSids = Map.keysSet candidates `Set.difference` busySids
  forM_ (Set.toList busySids) (touchThinking broker)
  cleared <- atomically $ do
    m <- readTVar (sbThinking broker)
    let doomed = Map.filterWithKey
          (\sid t -> Set.member sid silentSids && silentEnough t) m
    unless (Map.null doomed) $
      writeTVar (sbThinking broker) (m `Map.difference` doomed)
    pure (Map.keysSet doomed)
  unless (Set.null cleared) $
    globalLogIO WarningS (ls ("[idle-diag] reconcileStaleThinking: clearing "
      <> T.pack (show (Set.size cleared))
      <> " session(s) silent for >= " <> T.pack (show maxIdleSec)
      <> "s and not busy — broadcasting idle: "
      <> T.intercalate "," (map sessionIdText (Set.toList cleared))))
  forM_ (Set.toList cleared) $ \sid ->
    broadcast broker (BeActivity sid (object
      [ "kind" .= ("harness-status" :: Text)
      , "status" .= ("idle" :: Text)
      ]))
  pure cleared
