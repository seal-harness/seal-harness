{-# LANGUAGE OverloadedStrings #-}
-- | The WebSocket stream endpoint. Mounted INSIDE the REST + static WARP
-- server, so the stream shares the gateway's port. Every connection is
-- gated by the
-- Origin allowlist + the broker's global cap. The wire protocol: on
-- connect, a one-shot @hello@ (carrying @protocolVersion@ +
-- @serverStartedAt@ so the client can detect server restarts); then a
-- reader/writer race forwards 'BrokerEvent's from the broker to the WS
-- peer while accepting @focus@ ops from the client.
--
-- When a @focus@ op carries a @since@ field (an entry id), the server
-- replays all transcript entries after that id from disk, sends them as
-- @entry@ events, then sends a @replay-end@ event so the client transitions
-- from @replaying@ back to @live@. This closes the gap: entries broadcast
-- while the WS was disconnected are no longer permanently lost.
--
-- Every connection also carries two keep-alives at the same interval: a
-- protocol-level PING (invisible to browser JavaScript) and an
-- application-level @heartbeat@ data frame (see 'heartbeatLoop').
module Seal.Gateway.Stream
  ( streamMiddleware
  , StreamGuard (..)
  , StreamHealth (..)
  , streamHealthStatus
  , streamHealthMessage
  , FocusOp (..)
  , handleRequestEntries
  , RequestEntriesOp (..)
  , ClientMessage (..)
  , filterAfterId
  , replayAfterId
  , replayEndFrameJson
  , extractId
  , entriesBeforeId
  , clampLimit
  , readLimitFor
  , shapeChunk
  , handleRequestEntriesCore
  , sendErrorFrame
  , errorFrameJson
  , gatewayFeatures
  , syncFrameJson
  , focusPreviewBytes
  ) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race_)
import Control.Exception (SomeException, catch, finally, mask, throwIO, try)
import Control.Monad (forM_, forever, when)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.Maybe (fromMaybe)
import Data.Aeson (object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Types (parseMaybe, (.:), (.:?))
import Data.ByteString.Lazy qualified as BL
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.CaseInsensitive qualified as CI
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (diffUTCTime, getCurrentTime)
import Network.HTTP.Types (status401)
import Network.Wai
  ( Application, responseLBS )
import Network.Wai.Handler.WebSockets (isWebSocketsReq, websocketsOr)
import Network.WebSockets
  ( PendingConnection, acceptRequest, receiveData, sendTextData
  , withPingThread, sendClose, Connection, defaultConnectionOptions )
import Network.WebSockets qualified as WS

import Katip (Severity (..), ls)
import Seal.Config.Paths (SealPaths)
import Seal.Core.Types (mkSessionId, sessionIdText, SessionId)
import Seal.Core.TurnEngine (loadSessionMeta)
import Seal.Gateway.Broadcast (listsStatusFrame)
import Seal.Gateway.StreamBroker
  ( BrokerEvent (..), StreamBroker (..), subscribeSeq, subscriberCount, unsubscribe
  , updateSubscriberSession, withSessionSendLock )
import Seal.Gateway.ToolResultPreview (clampPreviewBytes, previewEntry)
import Seal.Gateway.Transcript (readTranscriptEntriesTimed, ttEntryCount, showIso, ReadLimit (..))
import Seal.Gateway.AccessControl
  ( AccessControlHandle, AuthDecision (..), accessControlAuthorize )
import Seal.Harness.Id (harnessIdToText, newHarnessId)
import Seal.Logging.Global (globalLogIO)
import Seal.Session.Meta (smModel, smCreatedAt)
import Seal.Tabs (TabsHandle)

import Seal.Gateway.Types.Stream (changedFrameType, FocusOp (..), RequestEntriesOp (..), ClientMessage (..), StreamErrorCode (..))

-- | The liveness of the WebSocket stream server, as reported by
-- @\/api\/health@. The health endpoint used to report the CONFIGURED
-- @ws_port@ unconditionally, so a server whose WS had failed to bind
-- (port already in use) still advertised the dead port and the frontend
-- connected to a non-WebSocket port and froze. The status is now derived
-- from what actually happened at bind time.
data StreamHealth = StreamHealth
  { shStatus :: Text
    -- ^ @\"starting\"@ (bind not yet attempted), @\"up\"@ (bound and
    -- accepting), @\"failed\"@ (the bind failed).
  , shPort  :: Int
    -- ^ The port the server was asked to bind.
  } deriving stock (Eq, Show)

-- | The status string of a 'StreamHealth', as surfaced in @\/api\/health@.
streamHealthStatus :: StreamHealth -> Text
streamHealthStatus = shStatus

-- | A human-readable, actionable description of a 'StreamHealth'. For a
-- failed bind this names the port so the operator can see WHICH port
-- collided — the whole point of reporting the failure.
streamHealthMessage :: StreamHealth -> Text
streamHealthMessage h =
  case shStatus h of
    "up"      -> "WebSocket stream server listening on port " <> tshow (shPort h)
    "failed"  -> "WebSocket stream server FAILED to bind port " <> tshow (shPort h)
                  <> " (port already in use?) — live transcript updates are unavailable"
    "down"    -> "WebSocket stream server is not running"
    _         -> "WebSocket stream server is starting on port " <> tshow (shPort h)

-- | The per-connection guard: the Origin allowlist + the global cap, plus
-- the paths the stream reads transcripts from. A new connection gets a
-- small status-only @lists@ frame (not the full snapshot: the web app loads
-- that over REST); it is sent before the reader loop starts.
data StreamGuard = StreamGuard
  { sgAllowedOrigins :: [Text]
  , sgGlobalCap :: Int
  , sgTabsHandle :: TabsHandle
  , sgPaths :: SealPaths
  -- | Interval in SECONDS for the connection keep-alives: the protocol-level
  -- PING ('withPingThread') and the application-level @{"type":"heartbeat"}@
  -- data frame. The protocol ping keeps intermediaries and dead-peer
  -- detection honest; the data frame is the only one a browser's JavaScript
  -- can observe (see 'heartbeatLoop'). Production uses 30s — comfortably
  -- inside the frontend's 90s watchdog. Tests override it to keep the suite
  -- fast, or raise it to keep heartbeat frames out of unrelated assertions.
  , sgHeartbeatSeconds :: Int
  -- | The access-control handle, when the gateway has one. A handshake is
  -- rejected before the upgrade when 'accessControlAuthorize' says no, so a
  -- browser without a session never gets a live transcript stream (design §7
  -- "WebSocket"). 'Nothing' (tests, access control unwired) skips the check.
  , sgAccessControl :: Maybe AccessControlHandle
  }

-- | The WebSocket stream endpoint, as a WAI middleware.
--
-- The WS server is mounted INSIDE the HTTP server, so the stream shares
-- the gateway's port. This removes the second listener entirely: the old
-- two-port split existed only because @wai-app-websockets@ (now
-- @wai-websockets@) was missing from the nix snapshot when the split was
-- chosen in 2026-07. With the bridge available, one port means one bind,
-- one thing to go wrong -- and no chance of the WS silently dying while
-- HTTP kept serving.
--
-- Non-WebSocket requests fall through to the supplied backup application,
-- so this can wrap the whole gateway app.
streamMiddleware
  :: StreamGuard
  -> StreamBroker
  -> Application
  -> Application
streamMiddleware guard broker backup = \req respond ->
  if isWebSocketsReq req
    then case sgAccessControl guard of
      Nothing -> wsApp req respond
      Just access -> do
        decision <- accessControlAuthorize access req
        if decision == AuthAllow
          then wsApp req respond
          else do
            globalLogIO InfoS "[ws] rejected handshake: access control"
            respond (responseLBS status401
                      [("Content-Type", "application/json"), ("Cache-Control", "no-store")]
                      "{\"error\":\"a passkey session is required\",\"code\":\"unauthenticated\"}")
    else backup req respond
  where
    wsApp = websocketsOr defaultConnectionOptions (streamApp guard broker) backup

-- | The reply identity of a streaming entry (its response id, turn id and
-- update number), repeated at the top of its @entry-update@ frame.
responseFields :: A.Value -> [(Key.Key, A.Value)]
responseFields = \case
  A.Object o -> [ (k, x) | k <- map Key.fromText ["responseId", "turnId", "rev"]
                         , Just x <- [KeyMap.lookup k o], x /= A.Null ]
  _ -> []

-- | Per-connection send instrumentation.
--
-- A WebSocket connection is meant to be written by one thread at a time.
-- A write that stalls is invisible in the existing logs until it times out
-- two seconds later, and the cause (a huge frame, a client that has stopped
-- draining the socket, or two threads writing at once) looks the same. This
-- probe records the frame's type and size before the write, its duration
-- after it, and an in-flight count so a concurrent write is called out.
data SendProbe = SendProbe
  { _sendProbe_cid :: !Text
  , _sendProbe_inFlight :: !(IORef Int)
  }

newSendProbe :: IO SendProbe
newSendProbe = do
  cid <- ("c_" <>) . harnessIdToText <$> newHarnessId
  ref <- newIORef 0
  pure (SendProbe cid ref)

tshow :: Show a => a -> Text
tshow = T.pack . show

-- | The frame's @type@, for the log. @\"?\"@ for a frame without one.
frameTypeText :: A.Value -> Text
frameTypeText = \case
  A.Object o -> case KeyMap.lookup (Key.fromText "type") o of
    Just (A.String t) -> t
    _                 -> "?"
  _ -> "?"

-- | Frame types whose start and finish are worth an Info line: low-volume
-- control frames whose timing explains a connection that is stuck. Entry
-- frames are only logged when they are slow, so streaming stays quiet.
notableFrame :: Text -> Bool
notableFrame t = t `elem`
  ["hello", "lists", "sync", "replay-end", "entries-chunk", "error", "heartbeat"]

-- | A send slower than this (microseconds) is logged at Warning. 100 ms is
-- far above a healthy local write and far below the broker's 2 s timeout.
slowSendMicros :: Int
slowSendMicros = 100_000

-- | Send one JSON frame, instrumented. Rethrows (so a dead connection is
-- still detected and pruned), but first logs the frame, its byte size, how
-- long the write took, and whether another write was already in flight.
sendFrame :: Connection -> SendProbe -> A.Value -> IO ()
sendFrame conn probe v = mask $ \restore -> do
  let cid = _sendProbe_cid probe
      typ = frameTypeText v
      bytes = A.encode v
      size = BL.length bytes
      notable = notableFrame typ
  inFlight <- atomicModifyIORef' (_sendProbe_inFlight probe) (\n -> (n + 1, n + 1))
  when (inFlight > 1) $
    globalLogIO WarningS (ls ("[ws][" <> cid <> "] concurrent send: " <> typ
      <> " bytes=" <> tshow size <> " in-flight=" <> tshow inFlight))
  when notable $
    globalLogIO InfoS (ls ("[ws][" <> cid <> "] send " <> typ <> " start bytes=" <> tshow size))
  startedAt <- getCurrentTime
  -- Unmasked only around the write, so a broker timeout (an async exception)
  -- lands here and the in-flight count cannot be left stuck above zero.
  outcome <- try (restore (sendTextData conn bytes))
  finishedAt <- getCurrentTime
  _ <- atomicModifyIORef' (_sendProbe_inFlight probe) (\n -> (n - 1, ()))
  let elapsedUs = round (realToFrac (diffUTCTime finishedAt startedAt) * 1e6 :: Double) :: Int
  case outcome of
    Left (e :: SomeException) ->
      globalLogIO WarningS (ls ("[ws][" <> cid <> "] send " <> typ
        <> " failed after " <> tshow elapsedUs <> "us bytes=" <> tshow size <> ": "
        <> T.pack (show e)))
    Right () ->
      if elapsedUs >= slowSendMicros
        then globalLogIO WarningS (ls ("[ws][" <> cid <> "] send " <> typ
          <> " SLOW " <> tshow elapsedUs <> "us bytes=" <> tshow size))
        else when notable $
          globalLogIO InfoS (ls ("[ws][" <> cid <> "] send " <> typ
            <> " done in " <> tshow elapsedUs <> "us bytes=" <> tshow size))
  either throwIO pure outcome

-- | The per-connection WS app: check the Origin, accept, send hello, then
-- race the broker-forwarder against the focus-reader.
streamApp :: StreamGuard -> StreamBroker -> PendingConnection -> IO ()
streamApp guard broker pending = do
  case origin of
    Nothing                   -> acceptConn  -- no Origin header (local dev client); accept
    Just _  | null allowed    -> acceptConn  -- wildcard mode (host=0.0.0.0); accept any
    Just o | o `elem` allowed -> acceptConn
    Just o                    -> globalLogIO InfoS ("ws: rejected Origin " <> ls (T.pack (show o)))
  where
    reqHead = WS.pendingRequest pending
    origin = lookupHeader "origin" reqHead
    allowed = map T.unpack (sgAllowedOrigins guard)
    acceptConn = do
      conn <- acceptRequest pending
      startedAt <- getCurrentTime
      probe <- newSendProbe
      let cid = _sendProbe_cid probe
      globalLogIO InfoS (ls ("[ws][" <> cid <> "] accepted origin="
        <> maybe "none" (T.pack . show) origin))
      -- How many bytes of each tool-result part this connection's last focus
      -- asked for; 'Nothing' sends them whole.
      previewRef <- newIORef Nothing
      sendFrame conn probe (object
        [ "type" .= ("hello" :: Text)
        , "protocolVersion" .= ("v1" :: Text)
        , "serverStartedAt" .= T.pack (showIso startedAt)
        , "bootId" .= sbBootId broker
        , "features" .= gatewayFeatures
        ])
      let frameOf (BeEntryRecorded sid v) =
            object
              [ "type" .= ("entry" :: Text)
              , "sessionId" .= sessionIdText sid
              , "entry" .= v
              ]
          frameOf (BeEntryUpdate sid v) =
            object
              ([ "type" .= ("entry-update" :: Text)
               , "sessionId" .= sessionIdText sid
               , "entry" .= v
               ] <> responseFields v)
          frameOf (BeHarnessStatus v)    = v
          frameOf (BeListsSnapshot v)    = v
          frameOf (BeActivity sid v)     =
            object
              [ "type" .= ("activity" :: Text)
              , "sessionId" .= sessionIdText sid
              , "activity" .= v
              ]
          frameOf (BeAsk sid v)          =
            object
              [ "type" .= ("ask" :: Text)
              , "sessionId" .= sessionIdText sid
              , "ask" .= v
              ]
          frameOf (BeAskResolved sid v)  =
            object
              [ "type" .= ("ask_resolved" :: Text)
              , "sessionId" .= sessionIdText sid
              , "ask" .= v
              ]
          frameOf BeAgentDefsChanged =
            object
              [ "type" .= ("agent-defs-changed" :: Text)
              ]
          frameOf BeSkillsChanged =
            object
              [ "type" .= ("skills-changed" :: Text)
              ]
          frameOf BeReposChanged =
            object
              [ "type" .= ("repos-changed" :: Text)
              ]
          frameOf (BeChanged area) =
            object
              [ "type" .= changedFrameType area
              ]
          frameOf (BeHealth v) = v
          frameOf BeMachinesChanged =
            object
              [ "type" .= ("machines-changed" :: Text)
              ]
          -- A session event carries its session's event number.
          sendEvent mSeq ev = do
            shorten <- previewWith previewRef
            sendFrame conn probe (case (mSeq, frameOf (shortenEvent shorten ev)) of
              (Just n, A.Object o) -> A.Object (KeyMap.insert (Key.fromText "seq") (A.toJSON n) o)
              (_, frame) -> frame)
      let defaultSid = case mkSessionId "default" of Right s -> s; Left _ -> error "sid"
          closeConn = sendClose conn ("subscriber evicted" :: Text)
      subSessionRef <- subscribeSeq broker defaultSid sendEvent closeConn
      subscribers <- subscriberCount broker
      globalLogIO InfoS (ls ("[ws][" <> cid <> "] connected, initial focus=default, subscribers="
        <> tshow subscribers))
      -- Send a small status-only lists frame AFTER subscribing, to this
      -- connection alone. The full snapshot (hundreds of KiB on a large
      -- install) used to be broadcast here, before the reader loop started;
      -- a peer that did not drain it blocked the connect thread until the
      -- broker's 2 s timeout, then was pruned and reconnected — a loop. The
      -- web app loads the full lists over REST and ignores @partial@; the
      -- chat-channel client seeds its thinking set from it.
      (do
        statusFrame <- listsStatusFrame broker
        sendEvent (Nothing :: Maybe Int) (BeListsSnapshot statusFrame)
        globalLogIO InfoS (ls ("[ws][" <> cid <> "] sent status lists frame"))
        -- Keep-alives, at one interval: the protocol-level PING ('withPingThread')
        -- so intermediaries and dead-peer detection stay honest, and the
        -- application-level heartbeat frame ('heartbeatLoop') because that is
        -- the only one a browser's JavaScript can observe. The heartbeat is
        -- cancelled as soon as the reader loop ends (peer closed), so it never
        -- outlives the connection.
        let hbSeconds = sgHeartbeatSeconds guard
        withPingThread conn hbSeconds (pure ()) $ do
          let readerLoop = forever $ do
                msg <- receiveData conn
                case A.decode msg :: Maybe ClientMessage of
                  Just (CmFocus focusOp) ->
                    case mkSessionId (foSession focusOp) of
                      Right s  -> do
                        globalLogIO InfoS (ls ("[ws][" <> cid <> "] focus → "
                          <> sessionIdText s <> " since=" <> maybe "none" (T.pack . show) (foSince focusOp)
                          <> " sync=" <> tshow (focusSyncRequest msg)))
                        writeIORef previewRef (focusPreviewBytes msg)
                        updateSubscriberSession subSessionRef s
                        shorten <- previewWith previewRef
                        -- When the client sends a `since` entry id, replay
                        -- all transcript entries after that id from disk so
                        -- entries broadcast during the WS gap are recovered.
                        forM_ (foSince focusOp) $ \sinceId ->
                          replayEntriesSince conn probe (sgPaths guard) shorten s sinceId
                        -- A client that already holds this session up to
                        -- event @afterSeq@ learns whether it missed any. The
                        -- reply is sent under the session's send lock, so it
                        -- comes before the session's next event.
                        forM_ (focusSyncRequest msg) $ \(mBoot, afterSeq) ->
                          withSessionSendLock broker s $ \current ->
                            sendFrame conn probe
                              (syncFrameJson (sbBootId broker) s current mBoot afterSeq)
                      Left _e  -> sendErrorFrame conn probe SecInvalidFrame "invalid session id"
                  Just (CmRequestEntries reqOp) -> do
                    shorten <- previewWith previewRef
                    handleRequestEntries conn probe (sgPaths guard) shorten reqOp
                  Nothing -> sendErrorFrame conn probe SecInvalidOp "unknown op"
          -- 'race_', not 'concurrently_'. The reader loop catches its own
          -- exception and returns normally when the peer goes away, so
          -- 'concurrently_' would keep waiting on 'heartbeatLoop' forever:
          -- the handler thread (and its broker subscriber) would outlive
          -- every disconnected client. 'race_' cancels the loser.
          race_
            (heartbeatLoop conn probe hbSeconds)
            (readerLoop `catch` \(e :: SomeException) -> do
              globalLogIO InfoS (ls ("[ws][" <> cid <> "] reader ended: "
                <> T.pack (show e)))))
        -- Remove the subscriber however this ends: clean close, reader
        -- exception, or a throw from the connect-side work above (the
        -- status lists frame can fail on a dead socket). Scoping 'finally'
        -- to just the 'withPingThread' block would leak on any of those.
        `finally` do
          unsubscribe broker subSessionRef
          remaining <- subscriberCount broker
          globalLogIO InfoS (ls ("[ws][" <> cid <> "] unsubscribed, subscribers="
            <> tshow remaining))

-- | Push a content-free @{"type":"heartbeat"}@ frame every
-- @intervalSeconds@ for as long as the connection lives.
--
-- WebSocket PING frames ('withPingThread') are answered below the browser's
-- JavaScript API: `WebSocket.onmessage` never fires for them. A client that
-- watches data frames — as ours does — therefore cannot distinguish a
-- healthy idle connection from a dead one, and tears it down once its
-- watchdog expires. On the web that showed up as a periodic redraw of the
-- transcript view: the "reconnecting" banner appearing, the chat
-- re-rendering, and the sidebar refreshing, roughly every 90 seconds of
-- idleness. This frame is the keep-alive the browser can actually observe.
-- It carries no state, so clients must not re-render on it.
--
-- A failed send (peer went away) is swallowed: the reader loop notices the
-- closed connection promptly and cancels this thread.
heartbeatLoop :: Connection -> SendProbe -> Int -> IO ()
heartbeatLoop conn probe intervalSeconds = forever $ do
  threadDelay (max 1 intervalSeconds * 1_000_000)
  sendFrame conn probe (object [ "type" .= ("heartbeat" :: Text) ])
    `catch` \(_e :: SomeException) -> pure ()

-- | Replay transcript entries after the given entry id, then send a
-- @replay-end@ event so the client transitions from @replaying@ to @live@.
-- Reads the newest entries from disk and sends those after @sinceId@ (by
-- position, not by comparing ids). The frontend dedupes by id so any overlap with entries the
-- client already has is harmless. Errors during replay are logged and
-- swallowed (the client will still receive @replay-end@ and transition to
-- @live@, falling back to the HTTP seed for any missing entries).
--
-- Entry ids are either the on-disk @teId@ (a Text) or a synthetic index
-- (@\"0\"@, @\"1\"@, ...) when the indexed transcript format has no per-entry id. We
-- compare by the @id@ field in the frontend JSON shape, which is the same
-- shape @readTranscriptEntries@ returns.
replayEntriesSince
  :: Connection -> SendProbe -> SealPaths -> (A.Value -> A.Value) -> SessionId -> Text -> IO ()
replayEntriesSince conn probe paths shorten sid sinceId = do
  let cid = _sendProbe_cid probe
      go = do
        mMeta <- loadSessionMeta paths sid
        let model = maybe "" smModel mMeta
            fallbackTs = maybe "" (showIso . smCreatedAt) mMeta
        -- Read only the last 50 entries, to avoid flooding the frontend
        -- with thousands of entry events on large sessions. When the
        -- client's since entry is older than that, the replay-end says
        -- resync, so the client reloads instead of trusting the replay.
        globalLogIO DebugS "[ws] replayEntriesSince: calling readTranscriptEntriesTimed (ReadLastN 50)"
        (entries, _tt) <- readTranscriptEntriesTimed paths model fallbackTs sid (ReadLastN 50)
        let (after, resync) = replayAfterId sinceId entries
        globalLogIO InfoS (ls ("[ws][" <> cid <> "] replay session=" <> sessionIdText sid
          <> " after=" <> tshow sinceId <> " replayed=" <> tshow (length after)
          <> " resync=" <> tshow resync))
        forM_ after $ \entry -> do
          sendFrame conn probe (object
            [ "type" .= ("entry" :: Text)
            , "sessionId" .= sessionIdText sid
            , "entry" .= shorten entry
            ])
        -- The last replayed entry id is null when no entries were
        -- replayed: the client keeps its current lastEntryId then.
        let mLastId = case reverse after of
              [] -> Nothing
              (last_ : _) -> Just (extractId last_)
        sendFrame conn probe (replayEndFrameJson sid mLastId resync)
  go `catch` \(e :: SomeException) -> do
    globalLogIO InfoS (ls ("[ws][" <> cid <> "] replay error: " <> T.pack (show e)))
    -- Even on error, send replay-end so the client isn't stuck in
    -- replaying status. Nothing was replayed, so the client must resync.
    sendFrame conn probe (replayEndFrameJson sid Nothing True)

-- | Filter the frontend-shaped transcript entries to those whose @id@
-- field is strictly after @sinceId@. Entry ids from the indexed transcript format
-- are synthetic line indices (@\"0\"@, @\"1\"@, ...) which sort
-- lexicographically the same as numerically for single-digit counts but
-- diverge for multi-digit (e.g. @\"10\"@ < @\"2\"@ lexically). To be
-- robust, we find the position of @sinceId@ in the list and take everything
-- after it; if not found, we fall back to sending all entries (the
-- frontend dedupes by id, so overlap is harmless — and this handles the
-- case where the client's @lastEntryId@ is from a different transcript
-- shape or the session was rebuilt).
filterAfterId :: Text -> [A.Value] -> [A.Value]
filterAfterId sinceId entries =
  fromMaybe entries (breakOnId sinceId entries)

-- | The entries to replay after @sinceId@, and whether the client must
-- resync. When @sinceId@ is not among the entries read, entries between it
-- and the first one read may be missing, so the replay is not complete:
-- the entries read are still sent (the client dedupes by id) and resync is
-- 'True'.
replayAfterId :: Text -> [A.Value] -> ([A.Value], Bool)
replayAfterId sinceId entries = case breakOnId sinceId entries of
  Just after -> (after, False)
  Nothing -> (entries, True)

-- | The @replay-end@ frame: the last replayed entry id, and @resync@ when
-- the replay may have left entries out.
replayEndFrameJson :: SessionId -> Maybe Text -> Bool -> A.Value
replayEndFrameJson sid mLastId resync = object
  [ "type" .= ("replay-end" :: Text)
  , "sessionId" .= sessionIdText sid
  , "lastReplayedEntryId" .= mLastId
  , "resync" .= resync
  ]

-- | Find the position of the entry whose @id@ matches @sinceId@ and
-- return everything after it. Returns 'Nothing' when the id is not found.
breakOnId :: Text -> [A.Value] -> Maybe [A.Value]
breakOnId sinceId = go
  where
    go [] = Nothing
    go (v : vs) =
      if extractId v == sinceId
        then Just vs
        else go vs

-- | Extract the @id@ field from a frontend-shaped transcript entry JSON.
extractId :: A.Value -> Text
extractId v = case v of
  A.Object o -> case KeyMap.lookup (Key.fromText "id") o of
    Just (A.String t) -> t
    _                 -> ""
  _ -> ""

-- | How much of the transcript to read for a request-entries op.
--
-- A @before@ cursor must read the WHOLE transcript: the cursor can be
-- arbitrarily far from the tail, and truncating the read makes
-- 'entriesBeforeId' miss the cursor (empty chunk) or makes 'hasMore' lie
-- (a partial page reports "no entries before me"). That lie is what
-- stranded the frontend's scroll-to-top button. The initial and
-- @__beginning__@ requests keep their bounded reads.
readLimitFor :: Maybe Text -> Int -> ReadLimit
readLimitFor mBefore limit = case mBefore of
  Nothing              -> ReadLastN limit
  Just "__beginning__" -> ReadFirstN limit
  Just _               -> ReadAll

-- | Shape the read window into the chunk to send.
--
-- For a @before@ cursor the window must be the full transcript (see
-- 'readLimitFor'); 'hasMore' then means "entries exist before this chunk"
-- and is independent of any count. For the initial and @__beginning__@
-- requests the bounded window is already the chunk, and 'totalCount' (a
-- conservative upper bound) decides whether anything remains.
shapeChunk :: Maybe Text -> Int -> Int -> [A.Value] -> ([A.Value], Bool)
shapeChunk mBefore limit totalCount window = case mBefore of
  Nothing -> (window, totalCount > limit)
  Just before
    | before == "__beginning__" -> (take limit window, totalCount > limit)
    | otherwise -> case entriesBeforeId before window of
        Just beforeEntries ->
          ( drop (max 0 (length beforeEntries - limit)) beforeEntries
          , length beforeEntries > limit
          )
        Nothing -> ([], False)

-- | Testable core of 'handleRequestEntries'. The caller supplies the reader
-- (which must honour the 'ReadLimit') and the frame sink, so the production
-- decision path — read mode plus chunk shaping — is exercised by tests
-- without a live WebSocket connection.
handleRequestEntriesCore
  :: (ReadLimit -> IO ([A.Value], Int))
  -> ([A.Value] -> Bool -> Int -> Maybe Text -> IO ())
  -> Maybe Text
  -> Int
  -> IO ()
handleRequestEntriesCore readEntries sendChunk mBefore limit = do
  globalLogIO DebugS $ ls $ "[ws] request-entries: limit=" <> show limit <> " mBefore=" <> show mBefore
  (window, totalCount) <- readEntries (readLimitFor mBefore limit)
  let (chunk, hasMore) = shapeChunk mBefore limit totalCount window
  sendChunk chunk hasMore totalCount mBefore

-- | Handle a @request-entries@ op: read the transcript from disk, slice it
-- to the requested chunk, and send an @entries-chunk@ event. Includes a
-- catch handler so a corrupt/missing transcript sends an error frame
-- instead of propagating to the readerLoop's top-level catch and
-- disconnecting the entire WS connection.
handleRequestEntries :: Connection -> SendProbe -> SealPaths -> (A.Value -> A.Value) -> RequestEntriesOp -> IO ()
handleRequestEntries conn probe paths shorten (RequestEntriesOp sidTxt mBefore mLimit) =
  case mkSessionId sidTxt of
    Left _ -> sendErrorFrame conn probe SecInvalidFrame "invalid session id"
    Right sid ->
      handleRequestEntriesCore (readEntries sid) sendChunk
        mBefore (clampLimit mLimit)
        `catch` \(e :: SomeException) -> do
          globalLogIO InfoS ("[ws] request-entries error: " <> ls (T.pack (show e)))
          sendFrame conn probe (A.object
            [ "type" A..= ("entries-chunk" :: Text)
            , "sessionId" A..= sidTxt
            , "entries" A..= ([] :: [A.Value])
            , "requestBefore" A..= mBefore
            ])
  where
    readEntries sid rlim = do
      mMeta <- loadSessionMeta paths sid
      let model = maybe "" smModel mMeta
          fallbackTs = maybe "" (showIso . smCreatedAt) mMeta
      (entries, tt) <- readTranscriptEntriesTimed paths model fallbackTs sid rlim
      pure (entries, ttEntryCount tt)

    sendChunk chunk hasMore totalCount before =
      sendFrame conn probe (A.object
        [ "type" A..= ("entries-chunk" :: Text)
        , "sessionId" A..= sidTxt
        , "entries" A..= map shorten chunk
        , "hasMore" A..= hasMore
        , "totalCount" A..= totalCount
        , "requestBefore" A..= before
        ])

-- | Return entries before the entry with id @before@ (exclusive).
-- Returns 'Nothing' when the id is not found (distinct from
-- 'filterAfterId' which falls back to all entries on a miss).
entriesBeforeId :: Text -> [A.Value] -> Maybe [A.Value]
entriesBeforeId beforeId = go
  where
    go [] = Nothing
    go (v : vs) =
      if extractId v == beforeId
        then Just []
        else case go vs of
          Just rest -> Just (v : rest)
          Nothing   -> Nothing

-- | Clamp the limit to [1, 200], defaulting to 50.
clampLimit :: Maybe Int -> Int
clampLimit = min 200 . max 1 . fromMaybe 50

-- | What the server can do, for a client to decide what to show. The same
-- list is in the @hello@ frame and @GET /api/health@.
gatewayFeatures :: [Text]
gatewayFeatures = ["seq", "response-ids", "state", "previews", "fork", "versions", "repo-signin-safe", "tools", "machines", "site-preview"]

-- | The preview size a @focus@ op asks for (@previewBytes@), clamped;
-- 'Nothing' when it asks for none, so tool results go whole.
focusPreviewBytes :: BL.ByteString -> Maybe Int
focusPreviewBytes raw = do
  o <- A.decode raw
  n <- parseMaybe (.: "previewBytes") o
  clampPreviewBytes n

-- | How this connection shortens an entry right now.
previewWith :: IORef (Maybe Int) -> IO (A.Value -> A.Value)
previewWith ref = maybe id previewEntry <$> readIORef ref

-- | A transcript entry event with its long tool results shortened.
shortenEvent :: (A.Value -> A.Value) -> BrokerEvent -> BrokerEvent
shortenEvent shorten = \case
  BeEntryRecorded sid v -> BeEntryRecorded sid (shorten v)
  BeEntryUpdate sid v -> BeEntryUpdate sid (shorten v)
  ev -> ev

-- | The restart id and @afterSeq@ a @focus@ op may carry; 'Nothing' when it
-- has no @afterSeq@.
focusSyncRequest :: BL.ByteString -> Maybe (Maybe Text, Int)
focusSyncRequest raw = do
  o <- A.decode raw
  parseMaybe (\obj -> (,) <$> obj .:? "bootId" <*> obj .: "afterSeq") o

-- | The @sync@ reply to a @focus@ with @afterSeq@. @resync@ is false only
-- when the client's restart id is this server's and it has every event up
-- to the session's current @seq@; otherwise the client reloads the
-- session's state.
syncFrameJson :: Text -> SessionId -> Int -> Maybe Text -> Int -> A.Value
syncFrameJson bootId sid current mClientBoot afterSeq = object
  [ "type" .= ("sync" :: Text)
  , "sessionId" .= sessionIdText sid
  , "bootId" .= bootId
  , "seq" .= current
  , "resync" .= not (mClientBoot == Just bootId && afterSeq == current)
  ]

-- | Send an error frame to the WS peer: its stable code and a message.
-- Extracted from the inline pattern in 'readerLoop' for reuse.
sendErrorFrame :: Connection -> SendProbe -> StreamErrorCode -> Text -> IO ()
sendErrorFrame conn probe code msg = sendFrame conn probe (errorFrameJson code msg)

-- | The WS @error@ frame: @{"type": "error", "code": …, "message": …}@.
errorFrameJson :: StreamErrorCode -> Text -> A.Value
errorFrameJson code msg = object
  [ "type" .= ("error" :: Text), "code" .= code, "message" .= msg ]

-- | Look up a header value from the pending request headers (case-insensitive).
lookupHeader :: Text -> WS.RequestHead -> Maybe String
lookupHeader name req =
  case lookup (CI.mk (TE.encodeUtf8 $ T.toLower name)) (WS.requestHeaders req) of
    Just v  -> Just (T.unpack (TE.decodeUtf8 v))
    Nothing -> Nothing
