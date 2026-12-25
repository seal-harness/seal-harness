{-# LANGUAGE OverloadedStrings #-}
-- | The Signal chat-channel adapter. Implements 'ChatChannel' for
-- 'SignalChatChannel', wrapping the transport + inbox + allow-list.
-- The reader thread parses signal-cli output, admits the sender through
-- 'Seal.Channels.Chat.Admit' (rejecting non-allow-listed senders before they
-- can be processed or retarget the channel), and pushes envelopes to the
-- inbox. Sends are chunked to the configured limit and addressed to the last
-- sender.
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

-- | The testability seam over signal-cli. Mirrors the existing
-- 'Seal.Channels.Signal.Transport.SignalTransport' but in the
-- chat-channels package namespace.
data SignalChatTransport = SignalChatTransport
  { sctReceive :: IO (Either Text ReceivedMessage)
    -- ^ Next inbound message.
  , sctSend    :: Text -> Text -> IO ()
    -- ^ Send a message: recipient, body.
  , sctSendWithId :: Text -> Text -> IO (Maybe Text)
    -- ^ Send a message and return the timestamp (for editing).
  , sctEditMessage :: Text -> Text -> Text -> IO Bool
    -- ^ Edit a previously sent message: recipient, timestamp, new content.
  , sctGetAttachment :: Text -> SignalAttachmentTarget -> IO (Either Text BS.ByteString)
    -- ^ Fetch one attachment's bytes: attachment id, target.
  , sctClose   :: IO ()
  }

-- | Where an attachment came from, for @getAttachment@'s required parameter.
-- signal-cli wants @recipient@ for a DM and @groupId@ for a group message.
data SignalAttachmentTarget
  = AttToRecipient !Text
  | AttToGroup !Text
  deriving stock (Eq, Show)

-- | Split a reply to Signal's byte budget, breaking at the most natural
-- boundary that fits (paragraph, line, sentence, clause, word).
--
-- Delegates to 'Seal.Channels.Chat.Bubble.chunkMessage' and measures in UTF-8
-- BYTES: Signal inlines only the first ~2048 bytes of a message and moves the
-- rest to an attachment, so a code-point budget would overrun it by up to 4x
-- for emoji or CJK text and silently demote the tail to a file.
chunkMessage :: Int -> Text -> [Text]
chunkMessage = Bubble.chunkMessage ChunkUtf8Bytes

-- | A mock transport backed by a 'TQueue' of inbound messages and an
-- 'IORef's of captured sends and captured edits. For testing. The third
-- return value exposes the captured @(timestamp, content)@ edit pairs so
-- streaming-edit cadence is observable in tests.
mkMockSignalChatTransport :: [ReceivedMessage] -> IO (SignalChatTransport, IO [Text], IO [(Text, Text)])
mkMockSignalChatTransport scripted = do
  (t, sent, edits, _) <- mkMockSignalChatTransportWith scripted fetchFails
  pure (t, sent, edits)
  where
    fetchFails :: Text -> SignalAttachmentTarget -> IO (Either Text BS.ByteString)
    fetchFails _ _ = pure (Left "no attachment transport in this mock")

-- | A mock transport whose attachment fetches are scripted.
--
-- Besides the transport, this returns the captured sends, the captured
-- @(timestamp, content)@ edits, and the @(attachment id, target)@ pairs the
-- fetch was asked for. That last one is what makes "a rejected sender's bytes
-- are never fetched" an assertion rather than a claim: the mock records every
-- request it received.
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
            modifyIORef' capRef (b :)  -- sendWithId is also a visible send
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

-- ---------------------------------------------------------------------------
-- Real transport — signal-cli subprocess via JSON-RPC
-- ---------------------------------------------------------------------------

-- | Spawn @signal-cli --output=json --trust-new-identities=always
-- -u <account> jsonRpc@ as a child process, line-buffered JSON-RPC over
-- stdin/stdout. Returns 'Left' if signal-cli is not installed or fails to
-- start.
--
-- This is the default-program caller: 'signalCliDefault' is the bare
-- @signal-cli@ on PATH, as @seal serve@ has always run it.
mkRealSignalChatTransport :: Text -> IO (Either Text SignalChatTransport)
mkRealSignalChatTransport = mkRealSignalChatTransportWith signalCliDefault

-- | Which @signal-cli@ to run, and the argv to prepend.
--
-- 'scpPath' is the *program* argument of 'proc', never an argv element, so a
-- path with spaces is fine; 'scpArgs' lets a stand-in be an interpreted
-- script without a wrapper file. Neither is derived from message content.
data SignalCliProgram = SignalCliProgram
  { scpPath :: !FilePath
  , scpArgs :: ![String]
  } deriving stock (Eq, Show)

-- | The production program: @signal-cli@ resolved on PATH, no extra argv.
signalCliDefault :: SignalCliProgram
signalCliDefault = SignalCliProgram "signal-cli" []

-- | The full argv for one invocation: 'scpArgs' first, then the transport's
-- own arguments (@--output=json --trust-new-identities=always -u <account>
-- jsonRpc@). Pure, so an out-of-tree suite can assert the shape without
-- spawning anything.
signalCliArgv :: SignalCliProgram -> Text -> [String]
signalCliArgv prog account =
  scpArgs prog
    <> [ "--output=json"
       , "--trust-new-identities=always"
       , "-u", T.unpack account
       , "jsonRpc"
       ]

-- | Spawn the real transport with a chosen program. The @--version@ probe
-- and the spawn take the same 'SignalCliProgram', so they can never disagree
-- about which binary runs.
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
                -- The timestamp is an opaque identifier we produced ourselves,
                -- but it still reaches a subprocess argument, so parse it
                -- without a partial function: an unparseable value fails the
                -- edit (the loop then falls back to a fresh send).
                case TR.decimal ts of
                  Right (n, rest) | T.null rest, n >= 0 -> do
                    let frame = signalSendFrame recipient content (Just n)
                    mResp <- sendRequest frame
                    pure (case mResp of
                      Just _  -> True
                      Nothing -> False)
                  _ -> pure False
            , sctGetAttachment = \aid target -> do
                -- signal-cli requires `account` and one of `recipient` /
                -- `groupId`; without them it answers -32602. The reply is
                -- {data: <base64>} at the 10s sendRequest bound.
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

-- | Report a failed @send@ so a dropped message is diagnosable instead of
-- silent. Carries ONLY a fixed classifier - never the message body, the
-- recipient (a phone number or group id), or a raw exception, since this
-- value reaches stderr and stderr reaches the operator's logs.
logSendFailure :: Text -> IO ()
logSendFailure reason =
  hPutStrLn stderr ("[signal] send failed: " <> T.unpack reason)

-- | The background demux reader: reads all lines from signal-cli's
-- stdout and classifies each:
-- * JSON-RPC response (has @result@ or @error@ + @id@) → route to the
--   waiting caller via the MVar keyed by @id@ in 'respMap'.
-- * JSON-RPC notification (has @method@ + @params@, no @id@) → parse
--   into a 'ReceivedMessage' and push to the inbox 'TQueue'.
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
          -- 'readFrame' hands back UTF-8 bytes, so a 28 MiB @getAttachment@
          -- answer is decoded in place instead of being turned into a
          -- 'String' and encoded back to bytes first.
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

-- | Block until the demux reader's inbox yields a value; return 'Left'
-- only when the reader is dead AND the inbox is drained (EOF).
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

-- | Extract the @id@ field from a JSON-RPC response.
extractResponseId :: Value -> Maybe Int
extractResponseId v =
  case v of
    A.Object o -> case KeyMap.lookup (Key.fromString "id") o of
      Just (A.Number n) -> Just (round n)
      _ -> Nothing
    _ -> Nothing

-- | Extract the @result.timestamp@ from a JSON-RPC @send@ response.
extractTimestamp :: Value -> Maybe Text
extractTimestamp v =
  case v of
    A.Object o -> case KeyMap.lookup (Key.fromString "result") o of
      Just (A.Object ro) -> case KeyMap.lookup (Key.fromString "timestamp") ro of
        Just (A.Number n) -> Just (T.pack (show (round n :: Int)))
        _ -> Nothing
      _ -> Nothing
    _ -> Nothing

-- | Preflight @signal-cli --version@ for the chosen program.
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

-- | Parse a raw signal-cli JSON value into a 'ReceivedMessage'. Handles
-- both raw envelopes (@{"envelope": {...}}@) and JSON-RPC-wrapped messages
-- (@{"jsonrpc":"2.0","method":"receive","params":{"envelope":{...}}}@).
parseSignalEnvelope :: Value -> Either Text ReceivedMessage
parseSignalEnvelope v = do
  env <- unwrapEnvelope v
  source <- fieldText "source" env
  let mUuid = fieldTextMaybe "sourceUuid" env
      -- Check for a group ID in the dataMessage. V1 groups carry
      -- @groupInfo.groupId@; V2 groups carry @groupV2.id@. Both are
      -- base64-encoded. When present, the conversation is the group
      -- (not the individual sender), so the conversation ID and reply
      -- target must reference the group, not the sender's phone.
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

-- | Derive the 'ConversationId' from the peer's authenticated transport
-- metadata, or from the group ID when the message is from a group chat.
-- For group messages, the conversation ID is @sig:group:<sanitized-id>@
-- so watch state and session routing are per-group-chat, not per-sender.
-- For DMs, the conversation ID is @sig:<phone>:<uuid>@ as before.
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

-- | Extract a group ID from a signal-cli envelope. Checks V1 groups
-- (@dataMessage.groupInfo.groupId@) and V2 groups
-- (@dataMessage.groupV2.id@). Returns 'Nothing' for DMs.
extractGroupId :: Value -> Maybe Text
extractGroupId env = do
  dm <- fieldValueMaybe "dataMessage" env
  -- V2 groups take precedence (modern Signal uses V2).
  case fieldTextMaybe "id" =<< fieldValueMaybe "groupV2" dm of
    Just gid -> Just gid
    Nothing  -> fieldTextMaybe "groupId" =<< fieldValueMaybe "groupInfo" dm

-- | Sanitize a base64 group ID for use in a 'ConversationId'. The valid
-- charset is @A-Za-z0-9_-:+@; base64 uses @A-Za-z0-9+/=@. Replace @/@
-- with @_@ and strip @=@ padding. The result is unique per group and
-- round-trippable (base64url without padding).
sanitizeGroupId :: Text -> Text
sanitizeGroupId = T.filter (/= '=') . T.map (\c -> if c == '/' then '_' else c)

-- | Build a signal-cli JSON-RPC send frame. If the recipient starts with
-- @group:@, the remainder is the group ID and the frame uses
-- @groupId@ instead of @recipient@ (signal-cli routes group messages
-- via @--group-id@, not @--recipient@). The optional edit timestamp is
-- included for message edits.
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

-- | The JSON-RPC frame for @getAttachment@. @account@ is required (the
-- transport is spawned with @-u <account>@, so it is the same one), and the
-- target selects @recipient@ or @groupId@.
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

-- | The base64 payload of a @getAttachment@ response: @result.data@.
--
-- A JSON-RPC @error@ reply reports signal-cli's own @error.message@ rather
-- than "no result object". That distinction is the whole diagnosis: signal-cli
-- answers -32602 "Method requires valid account parameter" when the account is
-- wrong and "Could not find attachment with ID" when the id is stale, and
-- collapsing both into one string makes a failure unactionable.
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

-- | Unwrap a raw envelope or a JSON-RPC-wrapped message.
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

-- | Extract a required text field from an object.
fieldText :: Text -> Value -> Either Text Text
fieldText key v =
  case v of
    A.Object o -> case KeyMap.lookup (Key.fromString (T.unpack key)) o of
      Just (A.String t) -> Right t
      _ -> Left ("signal envelope missing or non-text field: " <> key)
    _ -> Left ("signal envelope field " <> key <> ": not an object")

-- | Extract an optional text field from an object.
fieldTextMaybe :: Text -> Value -> Maybe Text
fieldTextMaybe key v = do
  inner <- fieldValueMaybe key v
  case inner of
    A.String t -> Just t
    _ -> Nothing

-- | Extract an optional whole number from an object. A non-integral or
-- non-numeric value is 'Nothing' (the field is a hint, never a check).
fieldNumberMaybe :: Text -> Value -> Maybe Int
fieldNumberMaybe key v = do
  inner <- fieldValueMaybe key v
  case inner of
    A.Number n -> Just (round n)
    _ -> Nothing

-- | Extract an optional sub-value from an object.
fieldValueMaybe :: Text -> Value -> Maybe Value
fieldValueMaybe key v =
  case v of
    A.Object o -> KeyMap.lookup (Key.fromString (T.unpack key)) o
    _ -> Nothing

-- | The most attachments worth parsing out of one envelope.
--
-- One past the largest per-message limit the settings allow (50), so a
-- message that is over its limit is recognisably over it without a 32 MiB
-- frame being able to materialise hundreds of thousands of records first.
maxParsedAttachments :: Int
maxParsedAttachments = 51

-- | Extract the files attached to a message, in order.
--
-- Metadata only — see 'ReceivedAttachment'. An entry with no @id@ is dropped:
-- it can never be fetched, and keeping it would make the count checks below
-- see a file that cannot be delivered. The list stops at
-- 'maxParsedAttachments' entries, which is the only bound on how much of a
-- hostile frame reaches the heap.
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

-- | Extract the message body: @dataMessage.message@ when it has text, else the
-- first attachment's own caption.
--
-- Signal puts a photo's caption in the message body, but an attachment's
-- @caption@ field also occurs (a client can send one per attachment), so both
-- are read. A caption-less photo yields @""@ — and that is a complete
-- message, not a malformed one: the reader no longer drops it, because it
-- consults the attachment list too.
extractBody :: Value -> [ReceivedAttachment] -> Text
extractBody v attachments =
  case fromMaybe "" bodyText of
    "" -> fromMaybe "" (raCaption =<< listToMaybe attachments)
    t  -> t
  where
    bodyText = do
      dm <- fieldValueMaybe "dataMessage" v
      fieldTextMaybe "message" dm

-- ---------------------------------------------------------------------------
-- ChatChannel instance
-- ---------------------------------------------------------------------------

-- | The live Signal chat channel state.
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

  -- Signal supports editing a sent message: signal-cli >= 0.14 exposes
  -- editTimestamp on the JSON-RPC `send` method, and `sctSendWithId` /
  -- `sctEditMessage` above are built on it. Editing is what lets a turn
  -- produce ONE notification instead of one per text segment and tool call,
  -- so opts into the single-edited-bubble style. A failed edit falls back to
  -- a fresh send, so unreliable edit support degrades to the old behaviour
  -- rather than losing content.
  ccSupportsStreaming _ = True

  ccProgressStyle _ = PsSingleBubble

  ccChunkLimit ch = Just (sccChunkLimit ch)

  -- Signal's budget is UTF-8 BYTES: it inlines the first ~2048 bytes and
  -- moves the remainder to an attachment, so a code-point count undercounts
  -- multi-byte text by up to 4x.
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

  -- Channel-authored lines (refusals, "not attached") go to an explicit
  -- target for the same reason. This is what stops a refusal for one
  -- conversation being delivered to another.
  -- The word Signal's refusals have always used. Kept explicit so the
  -- rendered text stays byte-identical now that it travels through a
  -- parameter.
  ccPlatformName _ = "Signal"

  ccSendTo ch target t =
    mapM_ (\chunk -> sctSend (sccTransport ch) target chunk)
          (chunkMessage (sccChunkLimit ch) t)

-- | Which @getAttachment@ parameter a Signal reply target selects.
attachmentTarget :: Text -> SignalAttachmentTarget
attachmentTarget replyTo = case T.stripPrefix "group:" replyTo of
  Just gid -> AttToGroup gid
  Nothing  -> AttToRecipient replyTo

-- | Send one chunk verbatim to the last sender.
sendRaw :: SignalChatChannel -> Text -> IO ()
sendRaw ch t = do
  mSender <- readIORef (sccLastSender ch)
  case mSender of
    Nothing -> pure ()
    Just sender -> sctSend (sccTransport ch) sender t
-- | Run the reader thread with cleanup. Spawns a background thread that
-- loops 'sctReceive', creates a 'MessageSource', and pushes
-- 'InboundMessage's to 'sccInbox'. On transport close or exception, the
-- thread exits. The initial backoff (microseconds) is used for retry
-- delays on transient errors; it doubles on each consecutive error
-- (capped at 30s) and resets on a successful receive.
withSignalChatChannel
  :: AllowList UserId
  -> Int
  -> Int
  -- ^ Initial backoff in microseconds (for retry on transient errors)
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

-- | The background reader: loop 'sctReceive', construct a 'MessageSource'
-- from the received conversation id + sender, decide admission, and — only
-- when admitted — update the last sender and push to the inbox. The check
-- precedes the reply-target write on purpose: a non-allow-listed sender must
-- not be able to retarget the channel. Exits when 'sctReceive' returns
-- 'Left'.
-- Retries with exponential backoff on transient errors instead of dying.
readerLoop :: SignalChatChannel -> Int -> IO ()
readerLoop ch initialBackoff = go initialBackoff
  where
    maxBackoff = 30_000_000  -- 30 seconds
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
          -- A message with no text but with an attachment is complete, not
          -- malformed: a caption-less photo is the ordinary case this feature
          -- exists for. Only a message with NEITHER is dropped.
          | T.null (rmBody rm), null (rmAttachments rm) -> go initialBackoff
          | otherwise -> do
              case mkMessageSource (rmConversationId rm) Signal
                     (mkSender <$> rmSender rm) mempty of
                Right ms -> do
                  -- Admission control runs BEFORE the reply-target write.
                  -- Checking after would still let a non-allow-listed sender
                  -- win the retarget, since every send and edit reads
                  -- 'sccLastSender' (issue #332).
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
    -- One line per rejection; the body is never logged.
    logRejected msg = hPutStrLn stderr ("[signal] " <> T.unpack msg)

-- | Construct a 'UserId' from a sender text, best-effort.
mkSender :: Text -> UserId
mkSender t = case mkUserId t of
  Right u -> u
  Left _ -> case mkUserId "unknown" of Right u -> u; Left _ -> error "unreachable"
