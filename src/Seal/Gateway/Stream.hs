{-# LANGUAGE OverloadedStrings #-}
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

data StreamHealth = StreamHealth
  { shStatus :: Text
  , shPort  :: Int
  } deriving stock (Eq, Show)

streamHealthStatus :: StreamHealth -> Text
streamHealthStatus = shStatus

streamHealthMessage :: StreamHealth -> Text
streamHealthMessage h =
  case shStatus h of
    "up"      -> "WebSocket stream server listening on port " <> tshow (shPort h)
    "failed"  -> "WebSocket stream server FAILED to bind port " <> tshow (shPort h)
                  <> " (port already in use?) — live transcript updates are unavailable"
    "down"    -> "WebSocket stream server is not running"
    _         -> "WebSocket stream server is starting on port " <> tshow (shPort h)

data StreamGuard = StreamGuard
  { sgAllowedOrigins :: [Text]
  , sgGlobalCap :: Int
  , sgTabsHandle :: TabsHandle
  , sgPaths :: SealPaths
  , sgHeartbeatSeconds :: Int
  , sgAccessControl :: Maybe AccessControlHandle
  }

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

responseFields :: A.Value -> [(Key.Key, A.Value)]
responseFields = \case
  A.Object o -> [ (k, x) | k <- map Key.fromText ["responseId", "turnId", "rev"]
                         , Just x <- [KeyMap.lookup k o], x /= A.Null ]
  _ -> []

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

frameTypeText :: A.Value -> Text
frameTypeText = \case
  A.Object o -> case KeyMap.lookup (Key.fromText "type") o of
    Just (A.String t) -> t
    _                 -> "?"
  _ -> "?"

notableFrame :: Text -> Bool
notableFrame t = t `elem`
  ["hello", "lists", "sync", "replay-end", "entries-chunk", "error", "heartbeat"]

slowSendMicros :: Int
slowSendMicros = 100_000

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

streamApp :: StreamGuard -> StreamBroker -> PendingConnection -> IO ()
streamApp guard broker pending = do
  case origin of
    Nothing                   -> acceptConn
    Just _  | null allowed    -> acceptConn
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
      (do
        statusFrame <- listsStatusFrame broker
        sendEvent (Nothing :: Maybe Int) (BeListsSnapshot statusFrame)
        globalLogIO InfoS (ls ("[ws][" <> cid <> "] sent status lists frame"))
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
                        forM_ (foSince focusOp) $ \sinceId ->
                          replayEntriesSince conn probe (sgPaths guard) shorten s sinceId
                        forM_ (focusSyncRequest msg) $ \(mBoot, afterSeq) ->
                          withSessionSendLock broker s $ \current ->
                            sendFrame conn probe
                              (syncFrameJson (sbBootId broker) s current mBoot afterSeq)
                      Left _e  -> sendErrorFrame conn probe SecInvalidFrame "invalid session id"
                  Just (CmRequestEntries reqOp) -> do
                    shorten <- previewWith previewRef
                    handleRequestEntries conn probe (sgPaths guard) shorten reqOp
                  Nothing -> sendErrorFrame conn probe SecInvalidOp "unknown op"
          race_
            (heartbeatLoop conn probe hbSeconds)
            (readerLoop `catch` \(e :: SomeException) -> do
              globalLogIO InfoS (ls ("[ws][" <> cid <> "] reader ended: "
                <> T.pack (show e)))))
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

replayEntriesSince
  :: Connection -> SendProbe -> SealPaths -> (A.Value -> A.Value) -> SessionId -> Text -> IO ()
replayEntriesSince conn probe paths shorten sid sinceId = do
  let cid = _sendProbe_cid probe
      go = do
        mMeta <- loadSessionMeta paths sid
        let model = maybe "" smModel mMeta
            fallbackTs = maybe "" (showIso . smCreatedAt) mMeta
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
        let mLastId = case reverse after of
              [] -> Nothing
              (last_ : _) -> Just (extractId last_)
        sendFrame conn probe (replayEndFrameJson sid mLastId resync)
  go `catch` \(e :: SomeException) -> do
    globalLogIO InfoS (ls ("[ws][" <> cid <> "] replay error: " <> T.pack (show e)))
    sendFrame conn probe (replayEndFrameJson sid Nothing True)

filterAfterId :: Text -> [A.Value] -> [A.Value]
filterAfterId sinceId entries =
  fromMaybe entries (breakOnId sinceId entries)

replayAfterId :: Text -> [A.Value] -> ([A.Value], Bool)
replayAfterId sinceId entries = case breakOnId sinceId entries of
  Just after -> (after, False)
  Nothing -> (entries, True)

replayEndFrameJson :: SessionId -> Maybe Text -> Bool -> A.Value
replayEndFrameJson sid mLastId resync = object
  [ "type" .= ("replay-end" :: Text)
  , "sessionId" .= sessionIdText sid
  , "lastReplayedEntryId" .= mLastId
  , "resync" .= resync
  ]

breakOnId :: Text -> [A.Value] -> Maybe [A.Value]
breakOnId sinceId = go
  where
    go [] = Nothing
    go (v : vs) =
      if extractId v == sinceId
        then Just vs
        else go vs

extractId :: A.Value -> Text
extractId v = case v of
  A.Object o -> case KeyMap.lookup (Key.fromText "id") o of
    Just (A.String t) -> t
    _                 -> ""
  _ -> ""

readLimitFor :: Maybe Text -> Int -> ReadLimit
readLimitFor mBefore limit = case mBefore of
  Nothing              -> ReadLastN limit
  Just "__beginning__" -> ReadFirstN limit
  Just _               -> ReadAll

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

clampLimit :: Maybe Int -> Int
clampLimit = min 200 . max 1 . fromMaybe 50

gatewayFeatures :: [Text]
gatewayFeatures = ["seq", "response-ids", "state", "previews", "fork", "versions", "repo-signin-safe", "tools", "machines", "site-preview"]

focusPreviewBytes :: BL.ByteString -> Maybe Int
focusPreviewBytes raw = do
  o <- A.decode raw
  n <- parseMaybe (.: "previewBytes") o
  clampPreviewBytes n

previewWith :: IORef (Maybe Int) -> IO (A.Value -> A.Value)
previewWith ref = maybe id previewEntry <$> readIORef ref

shortenEvent :: (A.Value -> A.Value) -> BrokerEvent -> BrokerEvent
shortenEvent shorten = \case
  BeEntryRecorded sid v -> BeEntryRecorded sid (shorten v)
  BeEntryUpdate sid v -> BeEntryUpdate sid (shorten v)
  ev -> ev

focusSyncRequest :: BL.ByteString -> Maybe (Maybe Text, Int)
focusSyncRequest raw = do
  o <- A.decode raw
  parseMaybe (\obj -> (,) <$> obj .:? "bootId" <*> obj .: "afterSeq") o

syncFrameJson :: Text -> SessionId -> Int -> Maybe Text -> Int -> A.Value
syncFrameJson bootId sid current mClientBoot afterSeq = object
  [ "type" .= ("sync" :: Text)
  , "sessionId" .= sessionIdText sid
  , "bootId" .= bootId
  , "seq" .= current
  , "resync" .= not (mClientBoot == Just bootId && afterSeq == current)
  ]

sendErrorFrame :: Connection -> SendProbe -> StreamErrorCode -> Text -> IO ()
sendErrorFrame conn probe code msg = sendFrame conn probe (errorFrameJson code msg)

errorFrameJson :: StreamErrorCode -> Text -> A.Value
errorFrameJson code msg = object
  [ "type" .= ("error" :: Text), "code" .= code, "message" .= msg ]

lookupHeader :: Text -> WS.RequestHead -> Maybe String
lookupHeader name req =
  case lookup (CI.mk (TE.encodeUtf8 $ T.toLower name)) (WS.requestHeaders req) of
    Just v  -> Just (T.unpack (TE.decodeUtf8 v))
    Nothing -> Nothing
