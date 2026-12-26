{-# LANGUAGE OverloadedStrings #-}
-- | The in-process broker that fans 'BrokerEvent's to every subscribed WS
-- connection, filtering by each connection's focused session. STM-backed:
-- a 'TVar' of subscribers + a global cap.
--
-- 'BrokerEvent' is re-exported from 'Seal.Gateway.Types.Stream' (the
-- canonical home in the 'seal-gateway-types' library stanza). The runtime
-- types ('Subscriber', 'StreamBroker') and all IO functions stay here
-- because they carry STM state — a server-internal concern.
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

-- | The per-subscriber state: the focused session (via an 'TVar' so the
-- connection thread can update it on focus without re-subscribing), a
-- send action, and an optional close action. The close action is called
-- when 'subSend' throws (dead connection) so the WS socket is actively
-- closed — this triggers the client's @onclose@ handler and reconnect
-- rather than leaving a zombie connection that never receives another
-- event but also never detects the failure.
data Subscriber = Subscriber
  { subSessionRef :: TVar SessionId
  , subSend       :: Maybe Int -> BrokerEvent -> IO ()
    -- ^ Send one event, with its session's event number when it belongs
    -- to a session.
  , subClose      :: IO ()
    -- ^ Close the peer's socket. Idempotent: the first call closes, later
    -- ones do nothing — a second close frame on a socket already closed is
    -- the browser's "Close received after close".
  , subStrikes    :: IORef Int
    -- ^ Consecutive sends that missed 'sendTimeoutMicros'. A single miss is
    -- a slow peer, not a dead one (see 'deliverTo'); only this many in a
    -- row is taken as death.
  , subShut       :: IORef Bool
    -- ^ Set once the socket has been closed. 'subSend' becomes a no-op, so
    -- a fan-out racing the close cannot emit a data frame afterwards —
    -- the browser's "Data frame received after close".
  , subLock       :: MVar ()
    -- ^ Serializes this subscriber's sends against its close. The
    -- check-then-write in 'subSend' and the close in 'subClose' are atomic
    -- under it, so a frame can never be written to a socket after its close
    -- frame, however many fan-outs are in flight.
  }

-- | The in-process broker. STM-backed: a 'TVar' of subscribers + a global
-- cap. Also tracks the set of sessions currently in a @thinking@ turn so
-- a freshly-connected web client can hydrate its sidebar without waiting
-- for the next harness-status event (which would only arrive at the next
-- turn boundary — leaving a mid-turn refresh stuck on Idle). The thinking
-- map records /when the session was last seen doing something/ (turn
-- start via 'setThinking', then every session-scoped broadcast via
-- 'touchThinking') so 'reconcileStaleThinking' can tell a quiet session
-- from a stalled one — a long turn that keeps emitting tool calls is
-- working, not stuck.
data StreamBroker = StreamBroker
  { sbSubs :: TVar [Subscriber]
  , sbCap :: Int
  , sbThinking :: TVar (Map.Map SessionId UTCTime)
  , sbEntryCursors :: TVar (Map.Map SessionId Int)
  , sbTurns :: TVar (Map.Map SessionId [LiveTurn])
    -- ^ The turns accepted for each session that haven't ended, oldest
    -- first. The first one is the session's current turn.
  , sbBootId :: Text
    -- ^ Made once per broker (one per gateway process), so a client can
    -- tell that the server restarted.
  , sbLive :: TVar (Map.Map SessionId LiveReply)
    -- ^ The reply each session's turn is streaming right now, as its last
    -- frame showed it.
  , sbNeedsYou :: TVar (Map.Map SessionId (Int, Int))
    -- ^ The sessions waiting for a person: their open questions and open
    -- approvals, counted. A session with neither is absent.
  , sbLeftAsking :: TVar (Set SessionId)
    -- ^ The sessions whose question outlived a restart: no turn waits on it
    -- any more, the person's next message answers it.
  , sbFailed :: TVar (Set SessionId)
    -- ^ The sessions whose most recent turn failed, as their transcripts
    -- say ('Seal.Transcript.LastTurn').
  , sbSeqs :: TVar (Map.Map SessionId (MVar Int))
    -- ^ Each session's event number: the number of the last event sent
    -- for it. The 'MVar' is also the session's send lock, held while an
    -- event is numbered and sent, so a connection gets a session's events
    -- in number order.
  , sbContextWarned :: TVar (Set SessionId)
    -- ^ The sessions already told that their context is nearly full. The
    -- warning is once per session by requirement; a later turn never
    -- repeats it.
  }

-- | Build a new broker with the given subscriber cap.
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

-- | Claim the once-per-session context warning. 'True' only for the caller
-- that claimed it: the check and the insert are ONE STM transaction, which is
-- what makes two cleanups for one session harmless. (The bracket's release
-- action is not under 'withSessionLock' — only its body is — so overlapping
-- cleanups genuinely happen.)
markContextWarned :: StreamBroker -> SessionId -> IO Bool
markContextWarned broker sid = atomically $ do
  seen <- readTVar (sbContextWarned broker)
  if Set.member sid seen
    then pure False
    else writeTVar (sbContextWarned broker) (Set.insert sid seen) >> pure True

-- | Record how many questions and approvals a session is waiting on.
setNeedsYou :: StreamBroker -> SessionId -> Int -> Int -> IO ()
setNeedsYou broker sid questions approvals = atomically $ modifyTVar' (sbNeedsYou broker) $
  if questions + approvals > 0 then Map.insert sid (questions, approvals) else Map.delete sid

-- | The sessions waiting for a person.
needsYouSessions :: StreamBroker -> IO (Set SessionId)
needsYouSessions broker =
  Set.union . Map.keysSet <$> readTVarIO (sbNeedsYou broker) <*> readTVarIO (sbLeftAsking broker)

-- | Record the sessions whose question outlived a restart. Each one's next
-- turn clears its mark ('addLiveTurn').
setLeftAsking :: StreamBroker -> Set SessionId -> IO ()
setLeftAsking broker = atomically . writeTVar (sbLeftAsking broker)

-- | Record the sessions whose most recent turn failed.
setFailedSessions :: StreamBroker -> Set SessionId -> IO ()
setFailedSessions broker = atomically . writeTVar (sbFailed broker)

-- | Record whether one session's most recent turn failed.
setSessionFailed :: StreamBroker -> SessionId -> Bool -> IO ()
setSessionFailed broker sid failed =
  atomically $ modifyTVar' (sbFailed broker) (if failed then Set.insert sid else Set.delete sid)

-- | The sessions whose most recent turn failed.
failedSessions :: StreamBroker -> IO (Set SessionId)
failedSessions broker = readTVarIO (sbFailed broker)

-- | A reply being streamed: its response id, its turn, the update number
-- and the full text of its last frame.
data LiveReply = LiveReply
  { _liveReply_responseId :: !Text
  , _liveReply_turnId :: !(Maybe Text)
  , _liveReply_rev :: !Int
  , _liveReply_text :: !Text
  }
  deriving stock (Eq, Show)

-- | Record the reply a session is streaming, as its newest frame shows it.
setLiveReply :: StreamBroker -> SessionId -> LiveReply -> IO ()
setLiveReply broker sid r = atomically $ modifyTVar' (sbLive broker) (Map.insert sid r)

-- | Forget the reply a session was streaming.
clearLiveReply :: StreamBroker -> SessionId -> IO ()
clearLiveReply broker sid = atomically $ modifyTVar' (sbLive broker) (Map.delete sid)

-- | The reply a session is streaming, if any.
readLiveReply :: StreamBroker -> SessionId -> IO (Maybe LiveReply)
readLiveReply broker sid = Map.lookup sid <$> readTVarIO (sbLive broker)

-- | The session's event counter and send lock, made on first use.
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

-- | Where an accepted turn is. A turn moves from starting (waiting for the
-- session) to running, and to stopping once a Stop reaches it; it never
-- leaves stopping.
data TurnPhase = TurnStarting | TurnRunning | TurnStopping
  deriving stock (Eq, Show)

-- | How a turn ended.
data TurnEnd = TurnCompleted | TurnFailed | TurnStopped
  deriving stock (Eq, Show)

-- | The wire word for a 'TurnPhase'.
turnPhaseText :: TurnPhase -> Text
turnPhaseText = \case
  TurnStarting -> "starting"
  TurnRunning -> "running"
  TurnStopping -> "stopping"

-- | The wire word for a 'TurnEnd'.
turnEndText :: TurnEnd -> Text
turnEndText = \case
  TurnCompleted -> "completed"
  TurnFailed -> "failed"
  TurnStopped -> "stopped"

-- | A turn the gateway accepted that hasn't ended yet.
data LiveTurn = LiveTurn
  { _liveTurn_id :: !Text
  , _liveTurn_phase :: !TurnPhase
  , _liveTurn_startedAt :: !UTCTime
  }
  deriving stock (Eq, Show)

-- | The session's live turns, oldest first.
liveTurns :: StreamBroker -> SessionId -> IO [LiveTurn]
liveTurns broker sid = fromMaybe [] . Map.lookup sid <$> readTVarIO (sbTurns broker)

-- | Record a newly accepted turn as starting.
addLiveTurn :: StreamBroker -> SessionId -> Text -> IO LiveTurn
addLiveTurn broker sid tid = do
  now <- getCurrentTime
  let turn = LiveTurn { _liveTurn_id = tid, _liveTurn_phase = TurnStarting, _liveTurn_startedAt = now }
  atomically $ do
    modifyTVar' (sbTurns broker) (Map.insertWith (flip (<>)) sid [turn])
    modifyTVar' (sbLeftAsking broker) (Set.delete sid)
  pure turn

-- | Move a live turn to a new phase. Returns the updated turn, or 'Nothing'
-- when the turn isn't live or is already stopping (a stopping turn stays
-- stopping until it ends).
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

-- | Mark every live turn of the session as stopping (a Stop ends all of
-- them). Returns the turns that changed.
stopLiveTurns :: StreamBroker -> SessionId -> IO [LiveTurn]
stopLiveTurns broker sid = atomically $ stateTVar (sbTurns broker) $ \m ->
  let turns = fromMaybe [] (Map.lookup sid m)
      turns' = map (\t -> t { _liveTurn_phase = TurnStopping }) turns
      changed = [ t' | (t, t') <- zip turns turns', t /= t' ]
  in (changed, if null turns then m else Map.insert sid turns' m)

-- | Forget a turn that ended. Returns it as it was last recorded.
removeLiveTurn :: StreamBroker -> SessionId -> Text -> IO (Maybe LiveTurn)
removeLiveTurn broker sid tid = atomically $ stateTVar (sbTurns broker) $ \m ->
  let turns = fromMaybe [] (Map.lookup sid m)
      (gone, kept) = (filter ((== tid) . _liveTurn_id) turns, filter ((/= tid) . _liveTurn_id) turns)
      m' = if null kept then Map.delete sid m else Map.insert sid kept m
  in case gone of
       (t : _) -> (Just t, m')
       []      -> (Nothing, m)

-- | Read the per-session entry broadcast cursor: the number of entries
-- already fanned out for this session. Zero for a never-broadcast session.
readEntryCursor :: StreamBroker -> SessionId -> IO Int
readEntryCursor broker sid =
  fromMaybe 0 . Map.lookup sid <$> readTVarIO (sbEntryCursors broker)

-- | Incremental entry broadcast (issue #198): given the session's FULL
-- frontend-shaped transcript (as 'readTranscriptEntries' returns it),
-- return only the entries that have not been broadcast for this session
-- yet, and advance the per-session cursor. The cursor is positional
-- (the number of entries already sent), so successive calls during a
-- turn fan out each entry exactly once — linear broadcast volume instead
-- of the historical O(N²) full-transcript re-send per recorded entry.
--
-- A cursor AHEAD of the transcript (the session was rebuilt / the
-- transcript shrank) clamps to zero and resends everything: subscribers
-- see an idempotent replay rather than silently missing entries. The web
-- frontend dedupes by entry id, and idempotent replays are the failure
-- mode every consumer already tolerates.
--
-- Concurrency: 'Seal.Core.TurnEngine.runTurnBody' runs turns under
-- 'withSessionLock' so per-session calls are serialized; the atomic
-- stateTVar below keeps the cursor consistent even when the
-- slash-command writers ('mkModelTranscriptWriter',
-- 'mkStopTranscriptWriter') race a turn.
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

-- | Subscribe a new connection. If the global cap is exceeded, the subscribe
-- is a no-op (the over-cap subscriber is never added — it should close).
-- Returns the session 'TVar' so the caller can update the focused session
-- via 'updateSubscriberSession' when the client sends a @focus@ op.
--
-- The @close@ action is called when the broker detects this subscriber's
-- send has thrown (dead connection), so the WS socket is actively closed
-- and the client reconnects. Pass @pure ()@ when no cleanup is needed
-- (tests).
subscribe :: StreamBroker -> SessionId -> (BrokerEvent -> IO ()) -> IO () -> IO (TVar SessionId)
subscribe broker session sendfn = subscribeSeq broker session (const sendfn)

-- | 'subscribe' for a connection that also wants each session event's
-- number (the WebSocket stream puts it on the frame as @seq@).
subscribeSeq :: StreamBroker -> SessionId -> (Maybe Int -> BrokerEvent -> IO ()) -> IO () -> IO (TVar SessionId)
subscribeSeq broker session sendfn closefn = do
  ref <- newTVarIO session
  strikes <- newIORef 0
  shut <- newIORef False
  sendLock <- newMVar ()
  -- Close exactly once, and make every later send a no-op. 'fanOut' can run
  -- from several threads at once (turn threads, HTTP request threads, a new
  -- connection's handler), so two of them can decide the same subscriber is
  -- dead in the same window. Without this guard both would call 'subClose'
  -- (two close frames -> "Close received after close") and a third fan-out
  -- that started earlier could still write a data frame onto the closed
  -- socket ("Data frame received after close"). 'sendLock' makes the
  -- check-then-write atomic, so the check cannot go stale between deciding
  -- to send and writing.
  let closeOnce = withMVar sendLock $ \_ -> do
        alreadyShut <- atomicModifyIORef' shut (True,)
        unless alreadyShut closefn
      guardedSend mSeq ev = do
        -- The write happens under the lock, so the "not shut" decision cannot
        -- go stale before the frame is written. A blocking write therefore
        -- delays a concurrent close, but only by one send timeout: 'fanOut'
        -- bounds 'subSend' with 'timeout', and 'withMVar' releases the lock
        -- when that exception lands. 'closefn' never calls back into
        -- 'subSend', so there is no reentrancy to deadlock on.
        withMVar sendLock $ \_ -> do
          isShut <- readIORef shut
          unless isShut (sendfn mSeq ev)
  atomically $ do
    subs <- readTVar (sbSubs broker)
    when (length subs < sbCap broker) $
      writeTVar (sbSubs broker) (subs <> [Subscriber ref guardedSend closeOnce strikes shut sendLock])
  pure ref

-- | Remove a subscriber by identity (the 'TVar SessionId' that 'subscribe'
-- returned). Idempotent and commutative with concurrent 'subscribe' /
-- 'broadcast': removal is a filtered 'modifyTVar'' rather than a whole-list
-- write, so a fan-out in flight cannot resurrect the removed entry.
--
-- Called from the WS connection teardown so 'sbSubs' cannot accumulate dead
-- entries — without it, a subscriber is only ever reaped opportunistically
-- by a later broadcast that happens to send to it (cheap if the send raises,
-- the full per-send timeout if it blocks), and past 'sbCap' the silent no-op
-- in 'subscribe' leaves new connections added to nothing at all.
unsubscribe :: StreamBroker -> TVar SessionId -> IO ()
unsubscribe broker ref =
  atomically $ modifyTVar' (sbSubs broker) (filter (\s -> subSessionRef s /= ref))

-- | Update a subscriber's focused session. Called when the client sends a
-- @focus@ op so subsequent 'BeEntryRecorded' events for the new session are
-- delivered.
updateSubscriberSession :: TVar SessionId -> SessionId -> IO ()
updateSubscriberSession ref sid = atomically (writeTVar ref sid)

-- | Fan-out duration (microseconds) above which 'broadcast' logs at Warning.
-- 100 ms is far above a healthy fan-out (tens of subscribers deliver in
-- microseconds) and far below both client timeouts (the web frontend aborts
-- at 20 s, the chat-channel client at http-client's 30 s default), so it
-- flags a stall without flooding the log on a busy but healthy server.
broadcastSlowThresholdUs :: Int
broadcastSlowThresholdUs = 100_000

-- | Fan one event to every subscriber whose focused session matches. For
-- 'BeListsSnapshot' (a broadcast to all), every subscriber receives it
-- regardless of focus.
--
-- A subscriber whose 'subSend' throws (e.g. a closed WebSocket connection
-- raising 'Network.WebSockets.ConnectionClosed') is pruned from the
-- subscriber list and its 'subClose' action is invoked. Closing the
-- connection actively (rather than just silently removing it from the
-- list) ensures the client's @onclose@ fires and it reconnects — without
-- this, a dead connection would linger as a zombie: the reader loop is
-- still alive, the client thinks it's connected, but no events arrive.
-- The close action is best-effort (swallowed if it throws) so a failure
-- during cleanup never propagates to the caller (e.g. a @seal serve@
-- request thread running 'triggerBroadcast' after a slash command).
--
-- Every session-scoped event is also proof of life for that session's
-- turn: it refreshes the session's last-activity stamp (see
-- 'touchThinking') so the stale-thinking sweep measures /silence/, not
-- turn duration.
--
-- A session event gets the session's next event number, and is numbered
-- and sent while the session's send lock is held ('withSessionSendLock'),
-- so every connection receives a session's events in number order.
broadcast :: StreamBroker -> BrokerEvent -> IO ()
broadcast broker event = case eventSession event of
  Nothing -> fanOut broker Nothing event
  Just sid -> do
    touchThinking broker sid
    v <- sessionSeqVar broker sid
    modifyMVar_ v $ \n -> do
      fanOut broker (Just (n + 1)) event
      pure (n + 1)

-- | Send one event to every matching subscriber, pruning dead ones.
fanOut :: StreamBroker -> Maybe Int -> BrokerEvent -> IO ()
fanOut broker mSeq event = do
  subs <- readTVarIO (sbSubs broker)
  startedAt <- getCurrentTime
  live <- filterM (deliverTo event) subs
  finishedAt <- getCurrentTime
  -- Drop any subscribers whose send threw OR timed out (dead / slow
  -- connections). Call their close actions so the WS socket is actively
  -- closed and the client reconnects. The length check avoids a needless
  -- STM write when everyone survived.
  --
  -- Removal is by IDENTITY, never a whole-list write-back of @live@. The
  -- snapshot above is taken before the fan-out, which can take up to the
  -- per-send timeout, so writing the whole list back would clobber any
  -- 'subscribe' or 'unsubscribe' that landed in that window: a subscriber
  -- removed while the fan-out was in flight would be resurrected — and
  -- because its connection is gone it can never unsubscribe again, so it
  -- would leak permanently — while one added mid-flight would be silently
  -- dropped (it receives no frames, the frontend never flips @wsLive@,
  -- and the tab looks alive while being inert). 'modifyTVar'' re-reads
  -- under STM, so the two operations commute.
  when (length live < length subs) $ do
    let dead = filter (\s -> subSessionRef s `notElem` map subSessionRef live) subs
    -- Surface prunes at Warning: a silently shrinking subscriber list is how
    -- a stuck peer used to hide. Ids and counts only — never event content.
    globalLogIO WarningS (ls ("[broadcast] pruning "
      <> T.pack (show (length dead)) <> " of " <> T.pack (show (length subs))
      <> " subscriber(s)"))
    forM_ dead $ \s -> subClose s `catch` \(_ :: SomeException) -> pure ()
    let deadRefs = map subSessionRef dead
    atomically $ modifyTVar' (sbSubs broker)
      (filter (\s -> subSessionRef s `notElem` deadRefs))
  -- A fan-out slower than this threshold is evidence worth keeping: it is
  -- the signal the stall investigation needs, and it is invisible today
  -- because every request/response log line is emitted only AFTER a handler
  -- returns. Warning, not Debug, so it survives the default Info filter.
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
             -- Bound the send: a peer that stops draining its socket (a
             -- zombie/half-open WS, or a backgrounded tab under TCP
             -- backpressure) makes 'sendTextData' block indefinitely.
             -- Without this timeout the *caller* blocks — and callers include
             -- HTTP request handlers that broadcast synchronously (e.g.
             -- handleTabNew -> triggerBroadcast), so a stuck WS would hang
             -- POST /api/tabs/new forever.
             --
             -- A timed-out send is NOT proof the peer is gone. It means the
             -- peer (or the socket's write lock) took longer than
             -- 'sendTimeoutMicros' this once — a busy tab, a large frame, a
             -- lock convoy with the ping thread. Treating a single miss as
             -- death and closing the socket is what made a healthy browser
             -- reconnect every ~3s: the client cannot tell "slow" from
             -- "evicted", so it reconnects, the new connection broadcasts a
             -- lists snapshot, that fan-out times out too, and the socket is
             -- closed again. Only 'maxSendStrikes' consecutive misses count.
             --
             -- A send that RAISES is different: the socket is genuinely gone,
             -- so that still prunes and closes (the 'catch' below). An
             -- abandoned tab is also reaped client-side by the silence
             -- watchdog, so nothing waits on the server to notice.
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
    -- 2 seconds: generous for a healthy client, short enough that a single
    -- stuck subscriber cannot stall a request thread for long.
    sendTimeoutMicros :: Int
    sendTimeoutMicros = 2_000_000
    -- How many sends in a row may time out before the subscriber is treated
    -- as dead. Three is ~6s of the peer refusing to accept a frame: long
    -- enough that a burst of concurrent fan-outs cannot evict a slow-but-
    -- healthy tab, short enough that a truly wedged socket does not keep a
    -- slot forever.
    maxSendStrikes :: Int
    maxSendStrikes = 3
    -- All-subscriber events vs session-filtered events.
    -- BeActivity is ALL-subscriber: the sidebar renders tab status for
    -- EVERY open tab, so a turn on a channel-originated session (e.g.
    -- Telegram) must surface to a web client focused on a different
    -- session. The activity envelope carries its own sessionId, so the
    -- frontend's useSessionActivityStream keys it per-session without
    -- relying on the broker's focus filter.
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

-- | The event's wire name, for the send diagnostics.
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

-- | The session a broker event pertains to, if any. Used by 'broadcast'
-- to refresh the session's last-activity stamp. 'BeListsSnapshot' and the
-- three global invalidation signals are not session-scoped; the legacy
-- 'BeHarnessStatus' (never emitted by the current dispatch path) carries
-- no session id either.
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

-- | Push a refreshed tab/session snapshot to every connection.
broadcastLists :: StreamBroker -> Value -> IO ()
broadcastLists broker snap = broadcast broker (BeListsSnapshot snap)
-- | Push an @agent-defs-changed@ invalidation signal to every connection.
-- All subscribers receive it (agent defs are not session-scoped).
broadcastAgentDefsChanged :: StreamBroker -> IO ()
broadcastAgentDefsChanged broker = broadcast broker BeAgentDefsChanged

-- | Push a @skills-changed@ invalidation signal to every connection.
-- All subscribers receive it (skills are not session-scoped).
broadcastSkillsChanged :: StreamBroker -> IO ()
broadcastSkillsChanged broker = broadcast broker BeSkillsChanged

-- | Push a @repos-changed@ invalidation signal to every connection.
-- All subscribers receive it (the repo registry is not session-scoped).
broadcastReposChanged :: StreamBroker -> IO ()
broadcastReposChanged broker = broadcast broker BeReposChanged

-- | Tell every connection that a settings area was saved. All subscribers
-- receive it: the WS handshake passes the same access check as the API, and
-- the frame names the area only.
broadcastChanged :: StreamBroker -> ChangedArea -> IO ()
broadcastChanged broker = broadcast broker . BeChanged

-- | Push a @machines-changed@ invalidation signal to every connection.
-- All subscribers receive it (the machine registry is not session-scoped).
broadcastMachinesChanged :: StreamBroker -> IO ()
broadcastMachinesChanged broker = broadcast broker BeMachinesChanged

-- | The current subscriber count (for diagnostics / the global cap check).
subscriberCount :: StreamBroker -> IO Int
subscriberCount broker = length <$> readTVarIO (sbSubs broker)

-- | Read the set of sessions currently in a @thinking@ turn. Used by the
-- lists-snapshot builders to hydrate a freshly-connected web client's
-- sidebar (so a mid-turn refresh does not blank the thinking indicator).
thinkingSessions :: StreamBroker -> IO (Set SessionId)
thinkingSessions broker =
  Map.keysSet <$> readTVarIO (sbThinking broker)

-- | The sessions with a turn under way, as the session list shows them: a
-- turn the gateway accepted that has not ended ('liveTurns', what the
-- session page follows), or a session in the thinking set (a turn started
-- elsewhere, e.g. a wake-up). Unlike 'thinkingSessions' it keeps a session
-- whose turn waits for a person, which the thinking set drops for the ask.
workingSessions :: StreamBroker -> IO (Set SessionId)
workingSessions broker = atomically $ do
  thinking <- readTVar (sbThinking broker)
  turns <- readTVar (sbTurns broker)
  pure (Map.keysSet thinking `Set.union` Map.keysSet (Map.filter (not . null) turns))

-- | Add ('True') or remove ('False') a session from the thinking set.
-- Idempotent. Called by 'broadcastHarnessStatus' so the broker's
-- in-memory state mirrors the events it fans out. When adding, stamps the
-- session with the current time (its first "sign of life"); every later
-- session-scoped broadcast refreshes it via 'touchThinking'.
setThinking :: StreamBroker -> SessionId -> Bool -> IO ()
setThinking broker sid thinking = do
  now <- getCurrentTime
  atomically $ modifyTVar' (sbThinking broker)
    (\m -> if thinking then Map.insert sid now m else Map.delete sid m)

-- | Refresh a thinking session's last-activity stamp. Called by
-- 'broadcast' for every session-scoped event (a recorded entry, an entry
-- update, a tool-call activity, an ask), so the stale-thinking sweep
-- measures /silence/ rather than turn length. A session that is not in
-- the thinking set is left untouched: there is nothing to keep alive.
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
     -- ^ is this session busy? (turn in flight, or running children)
  -> Int
     -- ^ max silence (seconds) before a thinking session is cleared
  -> IO (Set SessionId)
reconcileStaleThinking broker isBusy maxIdleSec = do
  now <- getCurrentTime
  let threshold = fromIntegral maxIdleSec :: Double
      silentEnough t = realToFrac (now `diffUTCTime` t) >= threshold
  candidates <- Map.filter silentEnough <$> readTVarIO (sbThinking broker)
  -- The busy check is IO (session locks + agent registry), so it is asked
  -- outside STM, per silent candidate.
  busy <- filterM (isBusy . fst) (Map.toList candidates)
  let busySids = Set.fromList (map fst busy)
      silentSids = Map.keysSet candidates `Set.difference` busySids
  -- A busy session is alive, just quiet: restart its clock so it stops
  -- being a candidate for the next sweeps.
  forM_ (Set.toList busySids) (touchThinking broker)
  -- Re-check under STM before deleting: a wake-up turn may have
  -- re-broadcast @thinking@ (a fresh stamp) since the snapshot above.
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
  -- Broadcast idle for each cleared session so the frontend updates.
  forM_ (Set.toList cleared) $ \sid ->
    broadcast broker (BeActivity sid (object
      [ "kind" .= ("harness-status" :: Text)
      , "status" .= ("idle" :: Text)
      ]))
  pure cleared
