{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Chat.Signal
  ( SignalChatChannel (..)
  , withSignalChatChannel
  , SignalChatTransport (..)
  , SignalAttachmentTarget (..)
  , mkMockSignalChatTransport
  , mkMockSignalChatTransportWith
  , mkRealSignalChatTransport
  , mkRealSignalChatTransportWith
  , SignalCliProgram (..)
  , signalCliDefault
  , signalCliArgv
  , chunkMessage
  , parseSignalEnvelope
  , maxParsedAttachments
  , extractAttachmentData
  ) where

import Control.Concurrent (forkIO, killThread, threadDelay)
import Control.Concurrent.MVar (MVar, newEmptyMVar, newMVar, putMVar, takeMVar, withMVar)
import Control.Concurrent.STM
  (TQueue, TVar, atomically, check, isEmptyTQueue, newTQueueIO, newTVarIO
  , orElse, readTQueue, readTVar, tryReadTQueue, writeTQueue, writeTVar)
import Control.Exception (bracket, SomeException, try, IOException)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, listToMaybe, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Read qualified as TR
import Data.Text.Encoding qualified as TE
import Data.Text.IO qualified as TIO
import Data.Aeson (Value)
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Base64 qualified as B64
import Data.ByteString qualified as BS
import System.Exit (ExitCode (..))
import System.IO (BufferMode (..), Handle, hClose, hFlush, hPutStrLn, hSetBuffering, stderr)
import System.Process
  ( CreateProcess (..), StdStream (..), createProcess, proc, terminateProcess,
    waitForProcess, withCreateProcess)
import System.Timeout (timeout)

import Seal.Channels.Chat.Bubble qualified as Bubble
import Seal.Channels.Chat.Frame qualified as Frame
import Seal.Channels.Chat.Admit (Admission (..), admission, describeRejection)
import Seal.Channels.Chat.Class (ChunkUnit (..), ChatChannel (..), ProgressStyle (..))
import Seal.Channels.Chat.Types
  (InboundMessage (..), ChatMessageId (..), ReceivedMessage (..), ReceivedAttachment (..))
import Seal.Gateway.Types.AllowList (AllowList (..))
import Seal.Gateway.Types.ChannelKind (ChannelKind (..))
import Seal.Gateway.Types.MessageSource
  (ConversationId, MessageSource (..), mkMessageSource, mkConversationId, mkUserId, UserId)

data SignalChatTransport = SignalChatTransport
  { sctReceive :: IO (Either Text ReceivedMessage)
  , sctSend    :: Text -> Text -> IO ()
  , sctSendWithId :: Text -> Text -> IO (Maybe Text)
  , sctEditMessage :: Text -> Text -> Text -> IO Bool
  , sctGetAttachment :: Text -> SignalAttachmentTarget -> IO (Either Text BS.ByteString)
  , sctClose   :: IO ()
  }

data SignalAttachmentTarget
  = AttToRecipient !Text
  | AttToGroup !Text
  deriving stock (Eq, Show)

chunkMessage :: Int -> Text -> [Text]
chunkMessage = Bubble.chunkMessage ChunkUtf8Bytes

mkMockSignalChatTransport :: [ReceivedMessage] -> IO (SignalChatTransport, IO [Text], IO [(Text, Text)])
mkMockSignalChatTransport scripted = do
  (t, sent, edits, _) <- mkMockSignalChatTransportWith scripted fetchFails
  pure (t, sent, edits)
  where
    fetchFails :: Text -> SignalAttachmentTarget -> IO (Either Text BS.ByteString)
    fetchFails _ _ = pure (Left "no attachment transport in this mock")

mkMockSignalChatTransportWith
  :: [ReceivedMessage]
  -> (Text -> SignalAttachmentTarget -> IO (Either Text BS.ByteString))
  -> IO (SignalChatTransport, IO [Text], IO [(Text, Text)], IO [(Text, SignalAttachmentTarget)])
mkMockSignalChatTransportWith scripted fetch = do
  q <- newTQueueIO
  mapM_ (atomically . writeTQueue q) scripted
  capRef <- newIORef []
  editRef <- newIORef ([] :: [(Text, Text)])
  fetchRef <- newIORef ([] :: [(Text, SignalAttachmentTarget)])
  tsRef <- newIORef (1000 :: Int)
  let transport = SignalChatTransport
        { sctReceive = do
            m <- atomically (tryReadTQueue q)
            case m of
              Just msg -> pure (Right msg)
              Nothing -> pure (Left "inbox empty")
        , sctSend = \_r b -> modifyIORef' capRef (b :)
        , sctSendWithId = \_r b -> do
            n <- readIORef tsRef
            writeIORef tsRef (n + 1)
            modifyIORef' capRef (b :)
            pure (Just (T.pack (show (n + 1))))
        , sctEditMessage = \_r ts content -> do
            modifyIORef' editRef ((ts, content) :)
            pure True
        , sctGetAttachment = \aid target ->
            modifyIORef' fetchRef ((aid, target) :) >> fetch aid target
        , sctClose = pure ()
        }
      getCaptured = reverse <$> readIORef capRef
      getEdits = reverse <$> readIORef editRef
      getFetches = reverse <$> readIORef fetchRef
  pure (transport, getCaptured, getEdits, getFetches)

mkRealSignalChatTransport :: Text -> IO (Either Text SignalChatTransport)
mkRealSignalChatTransport = mkRealSignalChatTransportWith signalCliDefault

data SignalCliProgram = SignalCliProgram
  { scpPath :: !FilePath
  , scpArgs :: ![String]
  } deriving stock (Eq, Show)

signalCliDefault :: SignalCliProgram
signalCliDefault = SignalCliProgram "signal-cli" []

signalCliArgv :: SignalCliProgram -> Text -> [String]
signalCliArgv prog account =
  scpArgs prog
    <> [ "--output=json"
       , "--trust-new-identities=always"
       , "-u", T.unpack account
       , "jsonRpc"
       ]

mkRealSignalChatTransportWith
  :: SignalCliProgram -> Text -> IO (Either Text SignalChatTransport)
mkRealSignalChatTransportWith prog account = do
  versionOk <- probeSignalCli prog
  if not versionOk
    then pure (Left "signal-cli not installed or on PATH")
    else do
      eStarted <- try @IOException $
        createProcess
          ( (proc (scpPath prog) (signalCliArgv prog account))
              { std_in = CreatePipe, std_out = CreatePipe, std_err = Inherit }
          )
      case eStarted of
        Left e -> pure (Left ("signal-cli launch failed: " <> T.pack (show e)))
        Right (mIn, mOut, _err, ph) -> do
          (hIn, hOut) <- case (mIn, mOut) of
            (Just a, Just b) -> pure (a, b)
            _ -> error "mkRealSignalChatTransport: pipe creation failed (unreachable)"
          hSetBuffering hIn (BlockBuffering Nothing)
          hSetBuffering hOut LineBuffering
          inbox <- newTQueueIO
          readerDead <- newTVarIO False
          idRef <- newIORef (0 :: Int)
          respMap <- newIORef (Map.empty :: Map.Map Int (MVar (Maybe Value)))
          _ <- forkIO (demuxReader hOut inbox respMap readerDead)
          sendLock <- newMVar ()
          let writeFrame :: Value -> IO ()
              writeFrame frame = withMVar sendLock $ \_ -> do
                BL.hPutStr hIn (A.encode frame)
                TIO.hPutStrLn hIn ""
                hFlush hIn
          let sendRequest :: Value -> IO (Maybe Value)
              sendRequest frame = do
                rid <- atomicModifyIORef' idRef (\n -> (n + 1, n))
                mv <- newEmptyMVar
                _ <- atomicModifyIORef' respMap (\m -> (Map.insert rid mv m, m))
                let ridVal = A.Number (fromIntegral rid)
                    framed = case frame of
                      A.Object o -> A.Object (KeyMap.insert (Key.fromString "id") ridVal o)
                      _ -> frame
                writeFrame framed
                mResult <- timeout 10000000 (takeMVar mv)
                _ <- atomicModifyIORef' respMap (\m -> (Map.delete rid m, m))
                pure (case mResult of
                  Just (Just v) -> Just v
                  _ -> Nothing)
          pure (Right SignalChatTransport
            { sctReceive = receiveBlocking inbox readerDead
            , sctSend = \recipient body -> do
                -- MUST await the response before returning, exactly like
                -- 'sctSendWithId'. signal-cli >= 0.12.3 executes JSON-RPC
                -- requests in PARALLEL, and the timestamp it assigns is the
                -- message id: two sends in flight at once can be committed out
                -- of order, and two that land on the same millisecond cause
                -- the Signal apps to discard all but one (signal-cli #1783,
                -- fixed upstream in 0.13.16 by "ensure every sent message gets
                -- a unique timestamp"). 'ccSend' chunks a long answer and
                -- 'mapM_'s over the chunks, so a fire-and-forget 'sctSend'
                -- wrote every chunk frame back-to-back with nothing awaited
                -- between them - which split the answer across messages and
                -- delivered them in the wrong order. Awaiting here makes that
                -- 'mapM_' a strict sequence.
                let frame = signalSendFrame recipient body Nothing
                mResp <- sendRequest frame
                case mResp of
                  Just _  -> pure ()
                  Nothing -> logSendFailure "no-response"
            , sctSendWithId = \recipient body -> do
                let frame = signalSendFrame recipient body Nothing
                mResp <- sendRequest frame
                pure (extractTimestamp =<< mResp)
            , sctEditMessage = \recipient ts content ->
                case TR.decimal ts of
                  Right (n, rest) | T.null rest, n >= 0 -> do
                    let frame = signalSendFrame recipient content (Just n)
                    mResp <- sendRequest frame
                    pure (case mResp of
                      Just _  -> True
                      Nothing -> False)
                  _ -> pure False
            , sctGetAttachment = \aid target -> do
                let frame = signalGetAttachmentFrame account aid target
                mResp <- sendRequest frame
                pure $ case mResp of
                  Nothing -> Left "signal-cli did not answer getAttachment"
                  Just v -> do
                    b64 <- extractAttachmentData v
                    case B64.decode (TE.encodeUtf8 b64) of
                      Left e -> Left ("getAttachment returned invalid base64: " <> T.pack e)
                      Right bytes -> Right bytes
            , sctClose = do
                _ <- try @IOException (hClose hIn)
                terminateProcess ph
                _ <- timeout 5000000 (waitForProcess ph)
                pure ()
            })

logSendFailure :: Text -> IO ()
logSendFailure reason =
  hPutStrLn stderr ("[signal] send failed: " <> T.unpack reason)

demuxReader
  :: Handle -> TQueue ReceivedMessage
  -> IORef (Map.Map Int (MVar (Maybe Value))) -> TVar Bool
  -> IO ()
demuxReader hOut inbox respMap readerDead = do
  fr <- Frame.newFrameReader Frame.maxFrameBytes hOut
  go fr
  where
    go fr = do
      eFrame <- Frame.readFrame fr
      case eFrame of
        -- One refused frame is logged and skipped: this pipe is the only
        -- source of inbound messages AND RPC responses, so a single frame over
        -- the ceiling must not take the channel down with it.
        Left err
          | not (Frame.isFatalFrameError err) ->
              hPutStrLn stderr ("[signal] " <> T.unpack (renderFrameError err)) >> go fr
          | otherwise -> atomically (writeTVar readerDead True)
        Right raw -> do
          case A.decode (BL.fromStrict raw) of
            Nothing -> go fr
            Just v -> do
              case extractResponseId v of
                Just rid -> do
                  m <- readIORef respMap
                  case Map.lookup rid m of
                    Just mv -> putMVar mv (Just v)
                    Nothing -> pure ()
                Nothing -> do
                  case parseSignalEnvelope v of
                    Right msg -> atomically (writeTQueue inbox msg)
                    Left _    -> pure ()
          go fr

    renderFrameError = \case
      Frame.FrameOverLimit n -> "dropped a JSON-RPC frame over " <> T.pack (show n) <> " bytes"
      Frame.FrameEof -> "signal-cli closed its output"
      Frame.FrameReadFailed e -> "signal-cli read failed: " <> e

receiveBlocking :: TQueue ReceivedMessage -> TVar Bool -> IO (Either Text ReceivedMessage)
receiveBlocking inbox readerDead =
  atomically $
    (Right <$> readTQueue inbox)
      `orElse` do
        dead <- readTVar readerDead
        check dead
        isEmpty <- isEmptyTQueue inbox
        check isEmpty
        pure (Left "signal inbox empty")

extractResponseId :: Value -> Maybe Int
extractResponseId v =
  case v of
    A.Object o -> case KeyMap.lookup (Key.fromString "id") o of
      Just (A.Number n) -> Just (round n)
      _ -> Nothing
    _ -> Nothing

extractTimestamp :: Value -> Maybe Text
extractTimestamp v =
  case v of
    A.Object o -> case KeyMap.lookup (Key.fromString "result") o of
      Just (A.Object ro) -> case KeyMap.lookup (Key.fromString "timestamp") ro of
        Just (A.Number n) -> Just (T.pack (show (round n :: Int)))
        _ -> Nothing
      _ -> Nothing
    _ -> Nothing

probeSignalCli :: SignalCliProgram -> IO Bool
probeSignalCli prog = do
  r <- try @IOException $
        withCreateProcess
          ( (proc (scpPath prog) (scpArgs prog <> ["--version"]))
              { std_out = CreatePipe, std_err = CreatePipe }
          ) $ \_ _ _ ph -> waitForProcess ph
  pure $ case r of
    Right ExitSuccess -> True
    _                 -> False

parseSignalEnvelope :: Value -> Either Text ReceivedMessage
parseSignalEnvelope v = do
  env <- unwrapEnvelope v
  source <- fieldText "source" env
  let mUuid = fieldTextMaybe "sourceUuid" env
      mGroupId = extractGroupId env
  cid <- conversationIdForSignal (Just source) mUuid mGroupId
  let attachments = extractAttachments env
      body = extractBody env attachments
      replyTo = case mGroupId of
        Just gid -> "group:" <> gid
        Nothing  -> source
  Right ReceivedMessage
    { rmConversationId = cid
    , rmSender = Just source
    , rmReplyTo = replyTo
    , rmBody = body
    , rmCallbackData = Nothing
    , rmCallbackId = Nothing
    , rmCallbackMessageId = Nothing
    , rmAttachments = attachments
    }

conversationIdForSignal :: Maybe Text -> Maybe Text -> Maybe Text -> Either Text ConversationId
conversationIdForSignal mSource mUuid mGroupId =
  case mGroupId of
    Just gid -> mkConversationId ("sig:group:" <> sanitizeGroupId gid)
    Nothing  -> dmConversationId
  where
    dmConversationId =
      case mSource of
        Nothing        -> Left "signal envelope missing source (peer phone number)"
        Just src
          | T.null src -> Left "signal envelope source is empty"
          | otherwise  -> mkConversationId full
          where
            full = case mUuid of
              Nothing   -> "sig:" <> src
              Just uuid -> "sig:" <> src <> ":" <> uuid

extractGroupId :: Value -> Maybe Text
extractGroupId env = do
  dm <- fieldValueMaybe "dataMessage" env
  case fieldTextMaybe "id" =<< fieldValueMaybe "groupV2" dm of
    Just gid -> Just gid
    Nothing  -> fieldTextMaybe "groupId" =<< fieldValueMaybe "groupInfo" dm

sanitizeGroupId :: Text -> Text
sanitizeGroupId = T.filter (/= '=') . T.map (\c -> if c == '/' then '_' else c)

signalSendFrame :: Text -> Text -> Maybe Int -> Value
signalSendFrame recipient body mEditTs =
  A.object
    [ "jsonrpc" A..= ("2.0" :: Text)
    , "method"  A..= ("send" :: Text)
    , "params"  A..= A.object (target <> [ "message" A..= body ] <> editField)
    ]
  where
    (target, editField) = case T.stripPrefix "group:" recipient of
      Just gid -> (["groupId" A..= gid], maybe [] (\ts -> ["editTimestamp" A..= ts]) mEditTs)
      Nothing  -> (["recipient" A..= [recipient]], maybe [] (\ts -> ["editTimestamp" A..= ts]) mEditTs)

signalGetAttachmentFrame :: Text -> Text -> SignalAttachmentTarget -> Value
signalGetAttachmentFrame account aid target =
  A.object
    [ "jsonrpc" A..= ("2.0" :: Text)
    , "method"  A..= ("getAttachment" :: Text)
    , "params"  A..= A.object
        ([ "account" A..= account
         , "id" A..= aid
         ] <> case target of
                AttToRecipient r -> [ "recipient" A..= r ]
                AttToGroup g     -> [ "groupId" A..= g ])
    ]

extractAttachmentData :: Value -> Either Text Text
extractAttachmentData v =
  case v of
    A.Object o -> case KeyMap.lookup (Key.fromString "result") o of
      Just (A.Object ro) -> case KeyMap.lookup (Key.fromString "data") ro of
        Just (A.String t) -> Right t
        _ -> Left "getAttachment response has no result.data"
      _ -> Left (rpcError o)
    _ -> Left "getAttachment response is not an object"
  where
    rpcError o = case KeyMap.lookup (Key.fromString "error") o of
      Just (A.Object eo) -> case KeyMap.lookup (Key.fromString "message") eo of
        Just (A.String m) -> "getAttachment failed: " <> m
        _ -> "getAttachment failed with an error"
      _ -> "getAttachment response has no result object"

unwrapEnvelope :: Value -> Either Text Value
unwrapEnvelope v =
  case v of
    A.Object o ->
      case KeyMap.lookup (Key.fromString "envelope") o of
        Just env -> Right env
        Nothing -> case KeyMap.lookup (Key.fromString "params") o of
          Just (A.Object p) -> case KeyMap.lookup (Key.fromString "envelope") p of
            Just env -> Right env
            Nothing  -> Left "signal envelope: no envelope in params"
          _ -> Left "signal envelope: no envelope and no params"
    _ -> Left "signal envelope: not an object"

fieldText :: Text -> Value -> Either Text Text
fieldText key v =
  case v of
    A.Object o -> case KeyMap.lookup (Key.fromString (T.unpack key)) o of
      Just (A.String t) -> Right t
      _ -> Left ("signal envelope missing or non-text field: " <> key)
    _ -> Left ("signal envelope field " <> key <> ": not an object")

fieldTextMaybe :: Text -> Value -> Maybe Text
fieldTextMaybe key v = do
  inner <- fieldValueMaybe key v
  case inner of
    A.String t -> Just t
    _ -> Nothing

fieldNumberMaybe :: Text -> Value -> Maybe Int
fieldNumberMaybe key v = do
  inner <- fieldValueMaybe key v
  case inner of
    A.Number n -> Just (round n)
    _ -> Nothing

fieldValueMaybe :: Text -> Value -> Maybe Value
fieldValueMaybe key v =
  case v of
    A.Object o -> KeyMap.lookup (Key.fromString (T.unpack key)) o
    _ -> Nothing

maxParsedAttachments :: Int
maxParsedAttachments = 51

extractAttachments :: Value -> [ReceivedAttachment]
extractAttachments v =
  case fieldValueMaybe "dataMessage" v >>= fieldValueMaybe "attachments" of
    Just (A.Array arr) -> take maxParsedAttachments (mapMaybe one (foldr (:) [] arr))
    _ -> []
  where
    one o = do
      aid <- fieldTextMaybe "id" o
      if T.null (T.strip aid)
        then Nothing
        else Just ReceivedAttachment
          { raId = aid
          , raFileName = fieldTextMaybe "filename" o
          , raContentType = fieldTextMaybe "contentType" o
          , raSize = fieldNumberMaybe "size" o
          , raCaption = fieldTextMaybe "caption" o
          }

extractBody :: Value -> [ReceivedAttachment] -> Text
extractBody v attachments =
  case fromMaybe "" bodyText of
    "" -> fromMaybe "" (raCaption =<< listToMaybe attachments)
    t  -> t
  where
    bodyText = do
      dm <- fieldValueMaybe "dataMessage" v
      fieldTextMaybe "message" dm

data SignalChatChannel = SignalChatChannel
  { sccAllowList   :: AllowList UserId
  , sccChunkLimit  :: Int
  , sccInbox       :: TQueue InboundMessage
  , sccTransport   :: SignalChatTransport
  , sccLastSender  :: IORef (Maybe Text)
  , sccReaderAlive :: IORef Bool
  }

instance ChatChannel SignalChatChannel where
  ccReceive ch = do
    mMsg <- atomically (tryReadTQueue (sccInbox ch))
    case mMsg of
      Just msg -> pure (Just msg)
      Nothing -> do
        alive <- readIORef (sccReaderAlive ch)
        if alive
          then threadDelay 1000 >> ccReceive ch
          else pure Nothing

  ccSend ch t =
    mapM_ (sendRaw ch) (chunkMessage (sccChunkLimit ch) t)

  ccSendWithId ch t = do
    mSender <- readIORef (sccLastSender ch)
    case mSender of
      Nothing -> pure Nothing
      Just sender -> do
        mId <- sctSendWithId (sccTransport ch) sender t
        pure (ChatMessageId <$> mId)

  ccEditMessage ch (ChatMessageId msgId) content = do
    mSender <- readIORef (sccLastSender ch)
    case mSender of
      Nothing -> pure False
      Just sender -> sctEditMessage (sccTransport ch) sender msgId content

  ccLabel _ = "signal"

  ccSupportsStreaming _ = True

  ccProgressStyle _ = PsSingleBubble

  ccChunkLimit ch = Just (sccChunkLimit ch)

  ccChunkUnit _ = ChunkUtf8Bytes

  -- Fetch one attachment's bytes through the transport.
  --
  -- The target is the message's own reply target, NOT 'sccLastSender': a fetch
  -- takes seconds, and a second sender admitted meanwhile must not change
  -- where this message's bytes (or its refusal) are addressed. @rmReplyTo@ is
  -- either a peer number or @group:\<id>@, the same shape 'signalSendFrame'
  -- already parses.
  ccFetchAttachment ch replyTo a =
    sctGetAttachment (sccTransport ch) (raId a) (attachmentTarget replyTo)

  ccPlatformName _ = "Signal"

  ccSendTo ch target t =
    mapM_ (\chunk -> sctSend (sccTransport ch) target chunk)
          (chunkMessage (sccChunkLimit ch) t)

attachmentTarget :: Text -> SignalAttachmentTarget
attachmentTarget replyTo = case T.stripPrefix "group:" replyTo of
  Just gid -> AttToGroup gid
  Nothing  -> AttToRecipient replyTo

sendRaw :: SignalChatChannel -> Text -> IO ()
sendRaw ch t = do
  mSender <- readIORef (sccLastSender ch)
  case mSender of
    Nothing -> pure ()
    Just sender -> sctSend (sccTransport ch) sender t
withSignalChatChannel
  :: AllowList UserId
  -> Int
  -> Int
  -> SignalChatTransport
  -> (SignalChatChannel -> IO a)
  -> IO a
withSignalChatChannel allow chunkLimit initialBackoff transport action =
  bracket before after (action . snd)
  where
    before = do
      inbox <- newTQueueIO
      lastSender <- newIORef (Nothing :: Maybe Text)
      alive <- newIORef True
      let ch = SignalChatChannel
            { sccAllowList = allow
            , sccChunkLimit = chunkLimit
            , sccInbox = inbox
            , sccTransport = transport
            , sccLastSender = lastSender
            , sccReaderAlive = alive
            }
      tid <- forkIO (readerLoop ch initialBackoff)
      pure (tid, ch)
    after (tid, _) = do
      killThread tid
      sctClose transport

readerLoop :: SignalChatChannel -> Int -> IO ()
readerLoop ch initialBackoff = go initialBackoff
  where
    maxBackoff = 30_000_000
    go backoff = do
      eVal <- try (sctReceive (sccTransport ch)) :: IO (Either SomeException (Either Text ReceivedMessage))
      case eVal of
        Left ex -> do
          logErr ("reader exception: " <> T.pack (show ex))
          threadDelay backoff
          go (min (backoff * 2) maxBackoff)
        Right (Left err) -> do
          logErr ("receive error: " <> err)
          threadDelay backoff
          go (min (backoff * 2) maxBackoff)
        Right (Right rm)
          | T.null (rmBody rm), null (rmAttachments rm) -> go initialBackoff
          | otherwise -> do
              case mkMessageSource (rmConversationId rm) Signal
                     (mkSender <$> rmSender rm) mempty of
                Right ms -> do
                  case admission (sccAllowList ch) (msUserId ms) of
                    Admitted ->
                      writeIORef (sccLastSender ch) (Just (rmReplyTo rm))
                        >> atomically (writeTQueue (sccInbox ch)
                                        (InboundMessage ms (rmBody rm) Nothing
                                          (rmAttachments rm) (rmReplyTo rm)))
                    rejected ->
                      mapM_ logRejected (describeRejection "signal" (msUserId ms) rejected)
                Left _ -> pure ()
              go initialBackoff
    logErr msg = hPutStrLn stderr ("[signal] " <> T.unpack msg)
    logRejected msg = hPutStrLn stderr ("[signal] " <> T.unpack msg)

mkSender :: Text -> UserId
mkSender t = case mkUserId t of
  Right u -> u
  Left _ -> case mkUserId "unknown" of Right u -> u; Left _ -> error "unreachable"
