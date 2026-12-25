{-# LANGUAGE OverloadedStrings #-}
-- | The Telegram chat-channel adapter. Implements 'ChatChannel' for
-- 'TelegramChatChannel', wrapping the transport + inbox + allow-list.
-- Mirrors the Signal adapter in structure, including the inbound admission
-- check in 'Seal.Channels.Chat.Admit'.
module Seal.Channels.Chat.Telegram
  ( TelegramChatChannel (..)
  , withTelegramChatChannel
  , TelegramChatTransport (..)
  , TelegramButton (..)
  , mkMockTelegramChatTransport
  , mkRealTelegramChatTransport
  , tgSetCommandsViaApi
  , chunkMessage
    -- * Parsing (exported so the update shapes are testable without a bot)
  , parseTelegramUpdate
    -- * Attachment download (exported for the transport-level tests)
  , tgFetchAttachment
  , tgDownloadCapped
  , tgDownloadCeiling
  , TelegramOrigin
  , mkTelegramOrigin
  , telegramApiOrigin
  , redactToken
  ) where

import Control.Concurrent (forkIO, killThread, threadDelay)
import Control.Concurrent.STM
  (TQueue, atomically, newTQueueIO, tryReadTQueue, writeTQueue)
import Control.Exception (fromException, bracket, SomeException, try)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text.Encoding qualified as TE
import Data.Text qualified as T

import System.IO (hPutStrLn, stderr)

import Seal.Channels.Chat.Bubble qualified as Bubble
import Seal.Channels.Chat.Class
  (ChunkUnit (..), ChatChannel (..), ProgressStyle (..), QuestionOption (..))
import Seal.Channels.Chat.TelegramCommands
  (BotCommand, commandsPayload)
import Seal.Channels.Chat.Admit (Admission (..), admission, describeRejection)
import Seal.Channels.Chat.Types
  (InboundMessage (..), ChatMessageId (..), ReceivedMessage (..), ReceivedAttachment (..))
import Seal.Gateway.Types.AllowList (AllowList (..))
import Seal.Gateway.Types.ChannelKind (ChannelKind (..))
import Seal.Gateway.Types.MessageSource
  (UserId, MessageSource (..), mkMessageSource, mkConversationId, mkUserId)

import Data.Aeson (Value, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Vector qualified as V
import Network.HTTP.Client
  ( HttpException (..), HttpExceptionContent (..), Manager
  , Request (..), brReadSome, httpLbs, parseRequest, requestBody
  , responseBody, responseStatus, responseTimeoutMicro, withResponse
  , RequestBody (RequestBodyLBS) )
import Network.HTTP.Types (statusCode, methodPost)
import Network.HTTP.Types.URI (urlEncode)

-- | The testability seam over the Telegram Bot API. Mirrors the existing
-- 'Seal.Channels.Telegram.Transport.TelegramTransport' but in the
-- chat-channels package namespace.
data TelegramChatTransport = TelegramChatTransport
  { tctReceive :: IO (Either Text ReceivedMessage)
    -- ^ Next inbound message (from Bot API long-poll).
  , tctSend    :: Text -> Text -> IO ()
    -- ^ Send a message: chat id, body.
  , tctSendWithId :: Text -> Text -> IO (Maybe Text)
    -- ^ Send a message and return the message_id.
  , tctSendWithIdSilently :: Text -> Text -> IO (Maybe Text)
    -- ^ Send a message with @disable_notification: true@ and return the
    -- message_id. Used for a turn's progress bubble so that creating it does
    -- not ping the human. 'Nothing' means the platform refused or the send
    -- failed; the caller falls back to 'tctSendWithId' (which notifies).
  , tctSendWithKeyboard :: Text -> Text -> [[TelegramButton]] -> IO (Maybe Text)
    -- ^ Send a message with an inline keyboard: chat id, body, keyboard
    -- rows. Returns the message_id (for later keyboard removal).
  , tctAnswerCallback :: Text -> IO ()
    -- ^ Acknowledge a callback_query (dismiss the button's loading spinner).
  , tctEditReplyMarkup :: Text -> Text -> IO ()
    -- ^ Remove the inline keyboard from a message: chat id, message_id.
  , tctEditMessage :: Text -> Text -> Text -> IO Bool
    -- ^ Edit a previously sent message: chat id, message_id, new content.
  , tctGetAttachment :: Text -> IO (Either Text BS.ByteString)
    -- ^ Fetch one attachment's bytes by Telegram @file_id@.
    --
    -- The two-step @getFile@ + download lives behind this seam, so the
    -- channel instance is a one-liner and the loop cannot observe a
    -- half-completed fetch. The download URL embeds the bot token; see
    -- 'tgFetchAttachment' for why nothing on this path is ever shown.
  , tctClose   :: IO ()
  }

-- | One inline-keyboard button: the visible text + the callback_data (sent
-- back to the bot when the human taps the button). Mirrors
-- 'Seal.Channels.Telegram.Transport.TelegramButton'.
data TelegramButton = TelegramButton
  { tbText         :: !Text
  , tbCallbackData :: !Text
  } deriving stock (Eq, Show)

-- | ToJSON for 'TelegramButton' — encodes as @{\"text\":..., \"callback_data\":...}@.
instance A.ToJSON TelegramButton where
  toJSON (TelegramButton txt cbd) = A.object
    [ "text" A..= txt
    , "callback_data" A..= cbd
    ]

-- | Split a reply to Telegram's message budget, breaking at the most natural
-- boundary that fits (paragraph, line, sentence, clause, word).
--
-- Delegates to 'Seal.Channels.Chat.Bubble.chunkMessage'. The unit is UTF-16
-- CODE UNITS, which is what Telegram's 4096 limit is expressed in -- not bytes
-- (Signal's unit) and not code points ('T.length', which undercounts an emoji
-- by half).
chunkMessage :: Int -> Text -> [Text]
chunkMessage = Bubble.chunkMessage ChunkUtf16Units

-- | A mock transport backed by a 'TQueue' of inbound messages and an
-- 'IORef' of captured sends. For testing.
--
-- Returns the transport, a getter for the bodies sent through
-- 'tctSend'/'tctSendWithId', and a getter for the @(id, body)@ edits — so a
-- test can assert an edit landed on the message that was created.
mkMockTelegramChatTransport
  :: [ReceivedMessage]
  -> IO (TelegramChatTransport, IO [Text], IO [(Text, Text)])
mkMockTelegramChatTransport scripted = do
  q <- newTQueueIO
  mapM_ (atomically . writeTQueue q) scripted
  capRef <- newIORef []
  editRef <- newIORef ([] :: [(Text, Text)])
  silentRef <- newIORef ([] :: [(Bool, Text)])
  msgIdRef <- newIORef (0 :: Int)
  let transport = TelegramChatTransport
        { tctReceive = do
            m <- atomically (tryReadTQueue q)
            case m of
              Just msg -> pure (Right msg)
              Nothing -> pure (Left "inbox empty")
        , tctSend = \_c b -> modifyIORef' capRef (b :)
        , tctSendWithId = \_c _b -> do
            n <- readIORef msgIdRef
            writeIORef msgIdRef (n + 1)
            modifyIORef' silentRef ((False, _b) :)
            pure (Just (T.pack (show (n + 1))))
        , tctSendWithIdSilently = \_c _b -> do
            n <- readIORef msgIdRef
            writeIORef msgIdRef (n + 1)
            modifyIORef' silentRef ((True, _b) :)
            pure (Just (T.pack (show (n + 1))))
        , tctSendWithKeyboard = \_c _b _kb -> do
            n <- readIORef msgIdRef
            writeIORef msgIdRef (n + 1)
            pure (Just (T.pack (show (n + 1))))
        , tctAnswerCallback = \_cbId -> pure ()
        , tctEditReplyMarkup = \_c _mid -> pure ()
        , tctEditMessage = \_c mid content -> do
            modifyIORef' editRef ((mid, content) :)
            pure True
        , tctGetAttachment = \_ -> pure (Left "no attachment transport in this mock")
        , tctClose = pure ()
        }
      getCaptured = reverse <$> readIORef capRef
      getEdits = reverse <$> readIORef editRef
  pure (transport, getCaptured, getEdits)

-- ---------------------------------------------------------------------------
-- Real transport — Telegram Bot API over HTTPS
-- ---------------------------------------------------------------------------

-- | A validated Telegram Bot API origin, without a trailing slash.
--
-- The constructor is NOT exported: a hand-built origin could smuggle a path,
-- a query or userinfo into a URL that also carries the bot token. Use
-- 'mkTelegramOrigin', or the production 'telegramApiOrigin'.
newtype TelegramOrigin = TelegramOrigin Text
  deriving stock (Eq, Show)

-- | Validate an origin. Scheme-first: @http://@ or @https://@, then a
-- non-empty @host[:port]@, and nothing else — no path, query, fragment,
-- userinfo or trailing slash. A leading dash therefore cannot be accepted,
-- which forecloses option injection.
mkTelegramOrigin :: Text -> Either Text TelegramOrigin
mkTelegramOrigin t
  | Just rest <- T.stripPrefix "https://" t = body "https://" rest
  | Just rest <- T.stripPrefix "http://" t = body "http://" rest
  | otherwise = Left "telegram origin must start with http:// or https://"
  where
    body scheme rest
      | T.null rest = Left ("telegram origin has no host after " <> scheme)
      | T.any badChar rest = Left "telegram origin must be host[:port] only (no path, query, fragment or userinfo)"
      | otherwise = case T.splitOn ":" rest of
          [host]
            | T.null host -> Left "telegram origin has an empty host"
            | otherwise -> Right (TelegramOrigin (scheme <> rest))
          [host, port]
            | T.null host -> Left "telegram origin has an empty host"
            | T.null port || not (T.all (\c -> c >= '0' && c <= '9') port) ->
                Left "telegram origin port must be digits"
            | otherwise -> Right (TelegramOrigin (scheme <> rest))
          _ -> Left "telegram origin must be host[:port] only"
    badChar c = c == '/' || c == '?' || c == '#' || c == '@' || c == '\\' || c <= ' '

-- | The origin as text — for the one call that still takes a @Text@
-- ('tgFetchAttachment', whose signature the existing spec pins).
telegramOriginText :: TelegramOrigin -> Text
telegramOriginText (TelegramOrigin t) = t

-- | The Telegram Bot API origin, without a trailing slash.
--
-- Split out from 'telegramApiBase' so every Bot API call can take the origin
-- as a PARAMETER: a test must be able to point that at 127.0.0.1 without a
-- live bot. Production passes this constant.
telegramApiOrigin :: TelegramOrigin
telegramApiOrigin = TelegramOrigin "https://api.telegram.org"

-- | The Telegram Bot API base URL for a method call.
telegramApiBase :: TelegramOrigin -> Text
telegramApiBase (TelegramOrigin t) = t <> "/bot"

-- | Spawn the real Telegram transport: long-polls @getUpdates@ and sends
-- via @sendMessage@. The 'Manager' is the shared TLS-configured HTTP
-- manager from the server. The token is the validated 'TelegramToken'
-- text. Returns 'Left' with a diagnostic if the initial @getUpdates@
-- call fails (the bot still works on retry — this is not fatal).
mkRealTelegramChatTransport
  :: TelegramOrigin -> Text -> Network.HTTP.Client.Manager -> IO TelegramChatTransport
mkRealTelegramChatTransport origin token mgr = do
  buffer <- newTQueueIO
  offsetRef <- newIORef (0 :: Int)
  pure TelegramChatTransport
    { tctReceive = fillAndReceive buffer offsetRef
    , tctSend = sendViaApi mgr origin token
    , tctSendWithId = tgSendWithIdViaApi mgr origin token
    , tctSendWithIdSilently = tgSendWithIdSilentlyViaApi mgr origin token
    , tctSendWithKeyboard = tgSendWithKeyboardViaApi mgr origin token
    , tctAnswerCallback = answerCallbackQueryViaApi mgr origin token
    , tctEditReplyMarkup = editReplyMarkupViaApi mgr origin token
    , tctEditMessage = tgEditMessageViaApi mgr origin token
    , tctGetAttachment = tgFetchAttachment mgr (telegramOriginText origin) token
    , tctClose = pure ()
    }
  where
    fillAndReceive buffer offsetRef = do
      m <- atomically (tryReadTQueue buffer)
      case m of
        Just msg -> pure (Right msg)
        Nothing -> do
          offset <- readIORef offsetRef
          eResult <- getUpdates mgr origin token offset
          case eResult of
            Left err -> pure (Left err)
            Right (updates, rawIds) ->
              if null updates
                then
                  if null rawIds
                    then fillAndReceive buffer offsetRef
                    else do
                      let lastId = maximum rawIds
                      modifyIORef' offsetRef (const (lastId + 1))
                      fillAndReceive buffer offsetRef
                else do
                  let lastId = maximum (map fst updates)
                  modifyIORef' offsetRef (const (lastId + 1))
                  mapM_ ((atomically . writeTQueue buffer) . snd) updates
                  fillAndReceive buffer offsetRef

-- | The live Telegram chat channel state.
data TelegramChatChannel = TelegramChatChannel
  { tccAllowList  :: AllowList UserId
  , tccChunkLimit :: Int
  , tccInbox      :: TQueue InboundMessage
  , tccTransport  :: TelegramChatTransport
  , tccLastChat   :: IORef (Maybe Text)
  , tccReaderAlive :: IORef Bool
  }

instance ChatChannel TelegramChatChannel where
  ccReceive ch = do
    mMsg <- atomically (tryReadTQueue (tccInbox ch))
    case mMsg of
      Just msg -> pure (Just msg)
      Nothing -> do
        alive <- readIORef (tccReaderAlive ch)
        if alive
          then threadDelay 1000 >> ccReceive ch
          else pure Nothing

  ccSend ch t =
    mapM_ (sendRaw ch) (chunkMessage (tccChunkLimit ch) t)

  ccSendWithId ch t = do
    mChat <- readIORef (tccLastChat ch)
    case mChat of
      Nothing -> pure Nothing
      Just chatId -> do
        mId <- tctSendWithId (tccTransport ch) chatId t
        pure (ChatMessageId <$> mId)

  -- A turn's progress bubble is created WITHOUT a notification: the progress
  -- should be visible without pinging the human. Editing it afterwards is
  -- silent anyway, so the whole bubble costs zero notifications - which is
  -- what makes "tool calls don't notify" exact rather than approximate on
  -- Telegram.
  ccSendWithIdSilently ch t = do
    mChat <- readIORef (tccLastChat ch)
    case mChat of
      Nothing -> pure Nothing
      Just chatId -> do
        mId <- tctSendWithIdSilently (tccTransport ch) chatId t
        pure (ChatMessageId <$> mId)

  ccEditMessage ch (ChatMessageId msgId) content = do
    mChat <- readIORef (tccLastChat ch)
    case mChat of
      Nothing -> pure False
      Just chatId -> tctEditMessage (tccTransport ch) chatId msgId content

  ccLabel _ = "telegram"

  -- Telegram's getFile is keyed on the file_id alone: the reply target is not
  -- a parameter, which is why it is unused here. (Signal needs the target to
  -- choose recipient vs groupId.) The target is still what ccSendTo uses.
  --
  -- This override is the whole of DoD 7. PR #446 shipped the equivalent for
  -- Signal with the transport method implemented and the instance missing, so
  -- the class default answered every fetch.
  ccFetchAttachment ch _replyTo a =
    tctGetAttachment (tccTransport ch) (raId a)

  -- A channel-authored line goes to its own message's target, NOT to
  -- 'tccLastChat'. That field is one global IORef read at send time, and an
  -- attachment fetch takes seconds, so a sender admitted meanwhile would
  -- receive this message's refusal (the H5 defect from #446, now reachable on
  -- this channel because a fetch is the first slow thing between admission
  -- and reply).
  ccPlatformName _ = "Telegram"

  ccSendTo ch target t =
    mapM_ (tctSend (tccTransport ch) target)
          (chunkMessage (tccChunkLimit ch) t)

  ccSendWithOptions ch body opts askIdPrefix = do
    mChat <- readIORef (tccLastChat ch)
    case mChat of
      Nothing -> pure Nothing
      Just chatId -> do
        let keyboard = buildKeyboard askIdPrefix opts
        mId <- tctSendWithKeyboard (tccTransport ch) chatId body keyboard
        pure (ChatMessageId <$> mId)

  ccAnswerCallback ch = tctAnswerCallback (tccTransport ch)

  ccEditReplyMarkup ch (ChatMessageId msgId) = do
    mChat <- readIORef (tccLastChat ch)
    case mChat of
      Nothing -> pure ()
      Just chatId -> tctEditReplyMarkup (tccTransport ch) chatId msgId

  ccLastChatId ch = readIORef (tccLastChat ch)

  -- One edited message per turn instead of one message per text segment and
  -- per tool call. On Telegram an edit does not notify, so this is what turns
  -- a 5-tool turn from ~6 pushes into exactly one (the answer).
  ccProgressStyle _ = PsSingleBubble

  -- Telegram enforces a hard 4096-character limit (we leave headroom via
  -- 'tccChunkLimit', default 3900). Without this the single-bubble path has no
  -- idea when its body has outgrown a message and would keep editing until the
  -- platform rejected it.
  ccChunkLimit ch = Just (tccChunkLimit ch)

  -- Telegram's 4096 limit is in UTF-16 CODE UNITS -- one per BMP character,
  -- two per astral one (an emoji). Counting code points ('T.length')
  -- undercounts an emoji by half.
  ccChunkUnit _ = ChunkUtf16Units

-- | Send one chunk verbatim to the last chat.
sendRaw :: TelegramChatChannel -> Text -> IO ()
sendRaw ch t = do
  mChat <- readIORef (tccLastChat ch)
  case mChat of
    Nothing -> pure ()
    Just chatId -> tctSend (tccTransport ch) chatId t

-- | Build the inline keyboard: one row per option (button label = the
-- option's 'qoLabel', callback_data = @\"<prefix>:<idx>\"@). Pure. The
-- callback_data is always ≤ 64 bytes (8 hex + 1 colon + ≤ 1 char = ≤ 10
-- bytes). Mirrors the old 'Seal.Channels.Telegram.Run.buildKeyboard'.
buildKeyboard :: Text -> [QuestionOption] -> [[TelegramButton]]
buildKeyboard prefix opts =
  [ [TelegramButton (qoLabel o) (prefix <> ":" <> T.pack (show i))]
  | (i, o) <- zip [0 :: Int ..] opts
  ]

-- | Run the reader thread with cleanup. Spawns a background thread that
-- loops 'tctReceive', decides admission for the sender, and pushes the
-- admitted 'InboundMessage's to 'tccInbox'. A rejected sender's message is
-- dropped and logged, and never reaches the inbox or the reply target. On
-- transport close or exception, the thread exits.
-- The initial backoff (microseconds) is used for retry delays on
-- transient errors; it doubles on each consecutive error (capped at 30s)
-- and resets on a successful receive.
withTelegramChatChannel
  :: AllowList UserId
  -> Int
  -> Int
  -- ^ Initial backoff in microseconds (for retry on transient errors)
  -> TelegramChatTransport
  -> (TelegramChatChannel -> IO a)
  -> IO a
withTelegramChatChannel allow chunkLimit initialBackoff transport action =
  bracket before after (action . snd)
  where
    before = do
      inbox <- newTQueueIO
      lastChat <- newIORef (Nothing :: Maybe Text)
      alive <- newIORef True
      let ch = TelegramChatChannel
            { tccAllowList = allow
            , tccChunkLimit = chunkLimit
            , tccInbox = inbox
            , tccTransport = transport
            , tccLastChat = lastChat
            , tccReaderAlive = alive
            }
      tid <- forkIO (readerLoop ch initialBackoff)
      pure (tid, ch)
    after (tid, _) = do
      killThread tid
      tctClose transport

-- | The background reader: loop 'tctReceive', construct a 'MessageSource'
-- from the received conversation id + sender, decide admission, and — only
-- when admitted — update the last chat id and push to the inbox. The check
-- precedes the reply-target write on purpose: a non-allow-listed sender must
-- not be able to retarget the channel. Exits when 'tctReceive' returns
-- 'Left'.
-- Retries with exponential backoff on transient errors instead of dying.
readerLoop :: TelegramChatChannel -> Int -> IO ()
readerLoop ch initialBackoff = go initialBackoff
  where
    maxBackoff = 30_000_000  -- 30 seconds
    go backoff = do
      eVal <- try (tctReceive (tccTransport ch)) :: IO (Either SomeException (Either Text ReceivedMessage))
      case eVal of
        Left ex -> do
          logErr ("reader exception: " <> T.pack (show ex))
          threadDelay backoff
          go (min (backoff * 2) maxBackoff)
        Right (Left err) -> do
          logErr ("receive error: " <> err)
          threadDelay backoff
          go (min (backoff * 2) maxBackoff)
        Right (Right (ReceivedMessage cid mSender replyTo body mCbData _mCbId _mCbMsgId atts))
          -- A message carrying a file is a complete message even with an
          -- empty body: a caption-less photo is not malformed. Without the
          -- attachment half of this guard the message is discarded before
          -- admission, before the inbox and before the loop, and no reply is
          -- ever sent.
          | not (T.null body) || not (null atts) -> do
              case mkMessageSource cid Telegram (mkSender <$> mSender) mempty of
                Right ms -> do
                  -- Admission control runs BEFORE the reply-target write.
                  -- Checking after would still let a non-allow-listed sender
                  -- win the retarget, since every send and edit reads
                  -- 'tccLastChat' (issue #332).
                  case admission (tccAllowList ch) (msUserId ms) of
                    Admitted ->
                      writeIORef (tccLastChat ch) (Just replyTo)
                        >> atomically (writeTQueue (tccInbox ch)
                                        (InboundMessage ms body mCbData atts replyTo))
                    rejected ->
                      mapM_ logRejected (describeRejection "telegram" (msUserId ms) rejected)
                Left _ -> pure ()
              go initialBackoff
          | otherwise -> go initialBackoff
    logErr msg = hPutStrLn stderr ("[telegram] " <> T.unpack msg)
    -- One line per rejection; the body is never logged.
    logRejected msg = hPutStrLn stderr ("[telegram] " <> T.unpack msg)

-- | Construct a 'UserId' from a sender text, best-effort.
mkSender :: Text -> UserId
mkSender t = case mkUserId t of
  Right u -> u
  Left _ -> case mkUserId "unknown" of Right u -> u; Left _ -> error "unreachable"

-- ---------------------------------------------------------------------------
-- Telegram Bot API HTTP functions
-- ---------------------------------------------------------------------------

-- | Call @getUpdates@ with long-polling (30s timeout). Returns the parsed
-- updates as @(update_id, ReceivedMessage)@ pairs + all raw update ids
-- (so the caller can advance the offset even when some updates fail to
-- parse).
getUpdates :: Manager -> TelegramOrigin -> Text -> Int -> IO (Either Text ([(Int, ReceivedMessage)], [Int]))
getUpdates mgr origin token offset = do
  let url = T.unpack (telegramApiBase origin <> token <> "/getUpdates")
             <> "?offset=" <> show offset <> "&timeout=30&allowed_updates=%5B%22message%22%2C%22callback_query%22%5D"
  eReq <- try @SomeException (parseRequest url)
  case eReq of
    Left ex -> pure (Left ("getUpdates request error: " <> T.pack (show ex)))
    Right req0 -> do
      let req = req0 { responseTimeout = responseTimeoutMicro 60000000 }
      eResp <- try @SomeException (httpLbs req mgr)
      case eResp of
        Left ex -> pure (Left ("getUpdates network error: " <> T.pack (show ex)))
        Right resp ->
          let code = statusCode (responseStatus resp)
              body = responseBody resp
          in if code == 200
               then pure (parseGetUpdatesResponse body)
               else pure (Left ("getUpdates returned HTTP " <> T.pack (show code)
                              <> " — " <> T.pack (show body)))

-- | Parse the JSON response from @getUpdates@.
parseGetUpdatesResponse :: BL.ByteString -> Either Text ([(Int, ReceivedMessage)], [Int])
parseGetUpdatesResponse body =
  case A.decode body of
    Nothing -> Left "getUpdates: malformed JSON response"
    Just (A.Object o) -> case KeyMap.lookup (Key.fromString "result") o of
      Just (A.Array arr) ->
        let raws = V.toList arr
            allIds = [ uid | v <- raws, Just uid <- [rawUpdateId v] ]
            parsed = [ parseOneUpdate v | v <- raws ]
            okUpdates = [ (uid, u) | Right (uid, u) <- parsed ]
        in Right (okUpdates, allIds)
      _ -> Right ([], [])
    Just _ -> Left "getUpdates: response not an object"
  where
    parseOneUpdate v = do
      uid <- updateId v
      case parseTelegramUpdate v of
        Left err -> Left err
        Right u  -> Right (uid, u)

-- | Extract the raw @update_id@ from an update object.
rawUpdateId :: Value -> Maybe Int
rawUpdateId v =
  case v of
    A.Object o -> case KeyMap.lookup (Key.fromString "update_id") o of
      Just (A.Number n) -> Just (round n)
      _ -> Nothing
    _ -> Nothing

-- | Extract the numeric @update_id@.
updateId :: Value -> Either Text Int
updateId v =
  case v of
    A.Object o -> case KeyMap.lookup (Key.fromString "update_id") o of
      Just (A.Number n) -> Right (round n)
      _ -> Left "update missing update_id"
    _ -> Left "update not an object"

-- | Parse a Telegram update into a 'ReceivedMessage'. Handles @message@
-- updates (text messages). Skips non-message updates with a 'Left'.
parseTelegramUpdate :: Value -> Either Text ReceivedMessage
parseTelegramUpdate v =
  case v of
    A.Object o ->
      case KeyMap.lookup (Key.fromString "callback_query") o of
        Just cq -> parseCallbackQuery cq
        Nothing -> case KeyMap.lookup (Key.fromString "message") o of
          Just m  -> parseMessage m
          Nothing -> Left "update has no message or callback_query field"
    _ -> Left "update not an object"
  where
    parseMessage msg =
      case msg of
        A.Object mo -> do
          chatId <- requireChatId mo
          cid <- case mkConversationId ("tg:" <> chatId) of
            Right c -> Right c
            Left err -> Left ("conversation id construction failed: " <> err)
          let mSender = extractSenderId mo
              body = extractText mo
              atts = extractAttachments mo
          Right ReceivedMessage
            { rmConversationId = cid
            , rmSender = mSender
            , rmReplyTo = chatId
            , rmBody = body
            , rmCallbackData = Nothing
            , rmCallbackId = Nothing
            , rmCallbackMessageId = Nothing
            , rmAttachments = atts
            }
        _ -> Left "message not an object"
    parseCallbackQuery cq =
      case cq of
        A.Object cqo -> do
          callbackId <- case KeyMap.lookup (Key.fromString "id") cqo of
            Just (A.String t) -> Right t
            Just (A.Number n) -> Right (T.pack (show (round n :: Int)))
            _ -> Left "callback_query.id missing"
          callbackData <- case KeyMap.lookup (Key.fromString "data") cqo of
            Just (A.String t) -> Right t
            _ -> Left "callback_query.data missing"
          msg <- case KeyMap.lookup (Key.fromString "message") cqo of
            Just m -> Right m
            Nothing -> Left "callback_query has no message field"
          case msg of
            A.Object mo -> do
              chatId <- requireChatId mo
              cid <- case mkConversationId ("tg:" <> chatId) of
                Right c -> Right c
                Left err -> Left ("conversation id construction failed: " <> err)
              let mSender = extractSenderId cqo
                  mMsgId = case KeyMap.lookup (Key.fromString "message_id") mo of
                    Just (A.Number n) -> Just (T.pack (show (round n :: Int)))
                    _ -> Nothing
              Right ReceivedMessage
                { rmConversationId = cid
                , rmSender = mSender
                , rmReplyTo = chatId
                , rmBody = callbackData
                , rmCallbackData = Just callbackData
                , rmCallbackId = Just callbackId
                , rmCallbackMessageId = mMsgId
                , rmAttachments = []
                }
            _ -> Left "callback_query.message not an object"
        _ -> Left "callback_query not an object"

-- | Extract @chat.id@ from a message object.
requireChatId :: A.Object -> Either Text Text
requireChatId mo =
  case KeyMap.lookup (Key.fromString "chat") mo of
    Just (A.Object co) -> case KeyMap.lookup (Key.fromString "id") co of
      Just (A.Number n) -> Right (T.pack (show (round n :: Int)))
      _ -> Left "chat.id missing"
    _ -> Left "chat field missing"

-- | Extract @from.id@ from a message object as text.
extractSenderId :: A.Object -> Maybe Text
extractSenderId mo =
  case KeyMap.lookup (Key.fromString "from") mo of
    Just (A.Object fo) -> case KeyMap.lookup (Key.fromString "id") fo of
      Just (A.Number n) -> Just (T.pack (show (round n :: Int)))
      _ -> Nothing
    _ -> Nothing

-- | The message body: @caption@ when present, else @text@, else @""@.
--
-- Telegram puts a photo's caption in @message.caption@ — a SEPARATE top-level
-- field, not in @text@. Reading only @text@ is why a captioned photo used to
-- be dropped as an empty message: worse than the Signal equivalent, where the
-- caption at least arrived as the body.
--
-- The order is requirement 5's own wording ("caption when present; otherwise
-- text"). The two fields are mutually exclusive in the API — @caption@ only on
-- media, @text@ only on text messages — so no real update is reordered, and a
-- plain text message is byte-identical to before.
extractText :: A.Object -> Text
extractText mo =
  case fieldString "caption" mo of
    Just c | not (T.null c) -> c
    _ -> fromMaybe "" (fieldString "text" mo)

-- | A top-level string field.
fieldString :: Text -> A.Object -> Maybe Text
fieldString k mo = case KeyMap.lookup (Key.fromText k) mo of
  Just (A.String v) -> Just v
  _ -> Nothing

-- | A top-level integral field, as an 'Int'. Anything else is 'Nothing': these
-- values are hints, never checks.
fieldInt :: Text -> A.Object -> Maybe Int
fieldInt k mo = case KeyMap.lookup (Key.fromText k) mo of
  Just (A.Number n) -> Just (round n)
  _ -> Nothing

-- | The files a message carries, in a fixed order: the photo (if any), then
-- the document (if any).
--
-- At most TWO entries, and both are objects in the update rather than open
-- ended arrays, so — unlike Signal — nothing here needs a parsed-count cap.
-- @message.photo@ is an ARRAY, but it is folded to a single winner rather than
-- turned into records, so a hostile 100k-element array costs linear time and
-- constant space.
extractAttachments :: A.Object -> [ReceivedAttachment]
extractAttachments mo = photoSize mo ++ documentSize mo

-- | The one size kept from @message.photo@: the largest by pixel area.
--
-- Telegram sends the same image at several resolutions. Taking every one would
-- put the same picture in the model's context several times; taking the first
-- or the last is an assumption about ordering the API does not make. Area is a
-- property of the data, so area it is, tie-broken by the larger declared size
-- and then by first-seen.
--
-- A 'PhotoSize' has no file_name and no mime_type, so both are 'Nothing'; the
-- gateway names the stored file from its content hash and the extension of its
-- sniffed format.
photoSize :: A.Object -> [ReceivedAttachment]
photoSize mo =
  case KeyMap.lookup (Key.fromText "photo") mo of
    Just (A.Array arr) ->
      -- Folded, not materialised: only the running winner is ever held, so a
      -- hostile array costs linear time and constant space. The dimensions
      -- travel beside the candidate because 'ReceivedAttachment' (a shared
      -- type) has no field for them, and they are needed only to compare.
      case V.foldl' better Nothing arr of
        Nothing -> []
        Just cand -> [pcAttachment cand]
    _ -> []

-- | One parsed @PhotoSize@: its metadata plus the pixel area used to rank it.
data PhotoCandidate = PhotoCandidate
  { pcAttachment :: !ReceivedAttachment
  , pcArea       :: !Int
  , pcDeclared   :: !Int
  }

-- | Keep the larger of two candidates: by pixel area, then by declared size.
--
-- Area is a property of the data, so it decides; "the last element" would be
-- an assumption about array ordering that the API does not make. The declared
-- size only breaks a genuine tie, and it is a hint — never a check.
better :: Maybe PhotoCandidate -> Value -> Maybe PhotoCandidate
better Nothing v = photoCandidate v
better (Just best) v = case photoCandidate v of
  Nothing -> Just best
  Just a
    | pcArea a > pcArea best -> Just a
    | pcArea a < pcArea best -> Just best
    | pcDeclared a > pcDeclared best -> Just a
    | otherwise -> Just best

photoCandidate :: Value -> Maybe PhotoCandidate
photoCandidate v = case v of
  A.Object o -> case fieldString "file_id" o of
    Just fid | not (T.null (T.strip fid)) ->
      let w = max 1 (fromMaybe 0 (fieldInt "width" o))
          h = max 1 (fromMaybe 0 (fieldInt "height" o))
          declared = fromMaybe 0 (fieldInt "file_size" o)
      in Just PhotoCandidate
        { pcAttachment = ReceivedAttachment
            { raId = fid
            -- A PhotoSize carries neither a name nor a mime type; the gateway
            -- names the stored file from its content hash and sniffed format.
            , raFileName = Nothing
            , raContentType = Nothing
            , raSize = fieldInt "file_size" o
            , raCaption = Nothing
            }
        , pcArea = w * h
        , pcDeclared = declared
        }
    _ -> Nothing
  _ -> Nothing

-- | The document carried by @message.document@, if it has a @file_id@.
--
-- An entry with no id is dropped: it can never be fetched, and keeping it
-- would make the count check see a file that cannot be delivered.
--
-- Note that Telegram also sets @document@ for an @animation@ (documented, for
-- backward compatibility), so such an update arrives here as an ordinary file.
-- Animated media is out of scope; this reads @document@ and nothing else.
documentSize :: A.Object -> [ReceivedAttachment]
documentSize mo =
  case KeyMap.lookup (Key.fromText "document") mo of
    Just (A.Object o) -> case fieldString "file_id" o of
      Just fid | not (T.null (T.strip fid)) -> [ReceivedAttachment
        { raId = fid
        , raFileName = fieldString "file_name" o
        , raContentType = fieldString "mime_type" o
        , raSize = fieldInt "file_size" o
        , raCaption = Nothing
        }]
      _ -> []
    _ -> []

-- | Send a message via the Bot API @sendMessage@.
sendViaApi :: Manager -> TelegramOrigin -> Text -> Text -> Text -> IO ()
sendViaApi mgr origin token chatId body = do
  eReq <- try @SomeException
    (parseRequest (T.unpack (telegramApiBase origin <> token <> "/sendMessage")))
  case eReq of
    Left _ -> logSendFailure "invalid-request"
    Right req0 -> do
      let payload = A.object [ "chat_id" .= chatId, "text" .= body ]
          req = req0 { method = methodPost
                     , requestBody = RequestBodyLBS (A.encode payload)
                     , requestHeaders = [("Content-Type", "application/json")]
                     }
      eResp <- try @SomeException (httpLbs req mgr)
      case eResp of
        Left _ -> logSendFailure "network-error"
        Right resp ->
          let code = statusCode (responseStatus resp)
          in if code >= 200 && code <= 299
               then pure ()
               else logSendFailure ("http-" <> T.pack (show code))

-- | Report a failed @sendMessage@ so a dropped notification is diagnosable
-- instead of silent. Deliberately carries ONLY a fixed classifier (a status
-- code or a category) - never the response body, the request URL, or a raw
-- exception. The bot token is embedded in the URL, and exception text renders
-- it; the @getUpdates@ path already leaks @show ex@ on a token-bearing URL, so
-- do not copy that pattern here.
logSendFailure :: Text -> IO ()
logSendFailure reason =
  hPutStrLn stderr ("[telegram] sendMessage failed: " <> T.unpack reason)

-- ---------------------------------------------------------------------------
-- Attachment download — the two-step fetch
-- ---------------------------------------------------------------------------

-- | Telegram's own maximum for a file a bot may download: 20 MB.
--
-- This is the TRANSPORT ceiling, not the operator's policy limit. The two are
-- different numbers on purpose: an operator may lower @maxFileMb@ through the
-- settings route, and Telegram's 20 MB is not configurable at all. The loop
-- enforces the policy limit (and names it in a refusal); this enforces the
-- platform's, because a download over it cannot succeed.
tgDownloadCeiling :: Int
tgDownloadCeiling = 20 * 1024 * 1024

-- | Fetch one attachment's bytes: @getFile@ for a @file_path@, then an HTTPS
-- GET of the file itself.
--
-- @origin@ is a parameter so a test can point the fetch at a scripted local
-- server; production passes 'telegramApiOrigin'.
--
-- === The token is in the download URL
--
-- The download URL is @<origin>/file/bot<token>/<file_path>@, so the bot
-- token is part of a request this function makes, and must never reach a log
-- line, an exception message, a refusal text, the transcript or the model.
-- Verified in http-client 0.7.19 that this is not merely a matter of care:
-- @Show Request@ renders the request's @path@
-- (Network/HTTP/Client/Types.hs:670) and that path IS the token, while
-- @InvalidUrlException@ carries the raw URL string (Request.hs:141). So any
-- @show@ of any exception on this path leaks it. Therefore:
--
--   * every exception is pattern-matched by constructor
--     ('classifyHttpFailure') and never rendered;
--   * no response body and no URL appears in a 'Left';
--   * 'redactToken' runs over every 'Left' as a backstop, so even a future
--     mistake cannot put the token into a refusal;
--   * the log line ('logFetchFailure') carries a fixed classifier only.
tgFetchAttachment :: Manager -> Text -> Text -> Text -> IO (Either Text ByteString)
tgFetchAttachment mgr origin token fid = case mkTelegramOrigin origin of
  Left e -> pure (Left e)
  Right o -> withOrigin o
  where
    withOrigin o = do
      r <- step (telegramOriginText o)
      case r of
        -- The log line carries the classifier only. It is emitted here, once, so
        -- every failure on the path is diagnosable without any caller having to
        -- remember to log it.
        Left e -> logFetchFailure e
        Right _ -> pure ()
      pure (either (Left . redactToken token) Right r)
    step originText = do
      ePath <- tgGetFilePath mgr originText token fid
      case ePath of
        Left e -> pure (Left e)
        Right fp -> tgDownloadCapped tgDownloadCeiling mgr originText token fp

-- | @getFile@: resolve a @file_id@ to a @file_path@, refusing early when
-- Telegram already reports a size no bot can download.
tgGetFilePath :: Manager -> Text -> Text -> Text -> IO (Either Text Text)
tgGetFilePath mgr origin token fid = do
  let url = T.unpack origin <> "/bot" <> T.unpack token <> "/getFile?file_id="
              <> T.unpack (TE.decodeUtf8 (urlEncode True (TE.encodeUtf8 fid)))
  eReq <- try @SomeException (parseRequest url)
  case eReq of
    Left _ -> pure (Left "Telegram getFile failed: request error")
    Right req0 -> do
      let req = req0 { responseTimeout = responseTimeoutMicro 30000000 }
      eResp <- try @SomeException (httpLbs req mgr)
      case eResp of
        Left ex -> pure (Left ("Telegram getFile failed: " <> classifyHttpFailure ex))
        Right resp ->
          let code = statusCode (responseStatus resp)
              body = responseBody resp
          in if code >= 200 && code <= 299
               then pure (extractFilePath body)
               else pure (Left ("Telegram getFile failed: "
                                <> telegramErrorText code body))

-- | The @result.file_path@ of a @getFile@ answer, plus the declared-size
-- pre-check.
--
-- @file_size@ is optional, and its absence causes no refusal: the streamed
-- ceiling in 'tgDownloadCapped' is authoritative either way.
extractFilePath :: BL.ByteString -> Either Text Text
extractFilePath body =
  case A.decode body of
    Nothing -> Left "Telegram getFile failed: the response was not JSON"
    Just (A.Object o) -> case KeyMap.lookup (Key.fromText "result") o of
      Just (A.Object ro) -> do
        case KeyMap.lookup (Key.fromText "file_size") ro of
          Just (A.Number n) | n > fromIntegral tgDownloadCeiling ->
            Left "Telegram reports this file is larger than the 20 MB a bot can download"
          _ -> pure ()
        case KeyMap.lookup (Key.fromText "file_path") ro of
          Just (A.String p) | not (T.null (T.strip p)) -> Right p
          _ -> Left "Telegram getFile failed: the response had no file_path"
      _ -> Left "Telegram getFile failed: the response had no result"
    Just _ -> Left "Telegram getFile failed: the response was not an object"

-- | Download the file at @file_path@, reading at most @cap@ bytes.
--
-- @cap@ is a parameter for the same reason @origin@ is: a test proves the
-- discard-and-refuse behaviour with a tiny cap instead of moving 20 MiB
-- through a socket, and asserts 'tgDownloadCeiling' separately.
--
-- 'httpLbs' is deliberately unused: it reads the whole body, so a hostile or
-- broken response allocates without bound. 'withResponse' plus a manual
-- 'brReadSome' loop is what makes the cap enforceable — the same shape as
-- 'Seal.Providers.OllamaReadinessProbe.readCapped'.
tgDownloadCapped :: Int -> Manager -> Text -> Text -> Text -> IO (Either Text ByteString)
tgDownloadCapped cap mgr origin token filePath =
  case filePathUrl origin token filePath of
    Left e -> pure (Left e)
    Right url -> do
      eReq <- try @SomeException (parseRequest (T.unpack url))
      case eReq of
        Left _ -> pure (Left "Telegram download failed: request error")
        Right req0 -> do
          let req = req0 { responseTimeout = responseTimeoutMicro 60000000 }
          eResp <- try @SomeException (readCapped cap req mgr)
          case eResp of
            Left ex -> pure (Left ("Telegram download failed: " <> classifyHttpFailure ex))
            Right (code, bytes)
              | code < 200 || code > 299 -> pure (Left ("Telegram download failed: HTTP "
                                                        <> T.pack (show code)))
              -- The reader stops one chunk past the cap so the excess is
              -- PROVABLE, and the refusal happens here. A body at or under the
              -- cap is returned whole.
              | BS.length bytes > cap ->
                  pure (Left ("Telegram stopped the download at the "
                              <> capText cap <> " limit"))
              | otherwise -> pure (Right bytes)

-- | A byte cap as the human-readable limit it enforces: whole megabytes when
-- it divides evenly (20 MB), otherwise the byte count. The refusal names the
-- limit that actually applied, so a lowered setting reads correctly.
capText :: Int -> Text
capText cap
  | cap <= 0 = "0 MB"
  | cap `mod` (1024 * 1024) == 0 = T.pack (show (cap `div` (1024 * 1024))) <> " MB"
  | otherwise = T.pack (show cap) <> " bytes"

-- | The download URL for a @file_path@, with every path segment encoded.
--
-- @file_path@ is Telegram's value but still remote input: a segment that is
-- empty, @.@ or @..@ is refused rather than spliced, and an unencoded @?@ or
-- @#@ would truncate the request.
filePathUrl :: Text -> Text -> Text -> Either Text Text
filePathUrl origin token filePath = do
  let segs = T.splitOn "/" filePath
  if null segs || any unusable segs
    then Left "Telegram getFile failed: the response had an unusable file_path"
    else do
      let encoded = T.intercalate "/"
            (map (TE.decodeUtf8 . urlEncode True . TE.encodeUtf8) segs)
      Right (origin <> "/file/bot" <> token <> "/" <> encoded)
  where
    unusable s = T.null s || s == "." || s == ".."

-- | Read a response body up to @cap@ bytes. One chunk past the cap is
-- enough to know the body is over it.
readCapped :: Int -> Request -> Manager -> IO (Int, ByteString)
readCapped cap req mgr = withResponse req mgr $ \resp -> do
  let code = statusCode (responseStatus resp)
  if code < 200 || code > 299
    then pure (code, BS.empty)
    else do
      -- 'brReadSome' yields a LAZY chunk; accumulate lazily and convert once,
      -- so the conversion cannot re-copy each chunk.
      lazyBytes <- drain (responseBody resp) BL.empty
      pure (code, BL.toStrict lazyBytes)
  where
    drain br acc
      | BL.length acc > fromIntegral cap = pure acc
      | otherwise = do
          chunk <- brReadSome br 65536
          if BL.null chunk then pure acc else drain br (acc <> chunk)

-- | Classify a request failure by CONSTRUCTOR, so no exception is ever shown.
-- The resulting text reaches a chat, and every exception on the download path
-- carries the token-bearing URL (see 'tgFetchAttachment').
--
-- Mirrors 'Seal.SourceControl.AccessCheck.classifyHttpException', which binds
-- the 'Request' away for the same reason.
classifyHttpFailure :: SomeException -> Text
classifyHttpFailure ex = case fromException ex of
  Just (InvalidUrlException _ _) -> "request error"
  Just (HttpExceptionRequest _ content) -> case content of
    ResponseTimeout -> "request timed out"
    ConnectionTimeout -> "request timed out"
    ConnectionFailure _ -> "network error"
    ConnectionClosed -> "network error"
    NoResponseDataReceived -> "network error"
    _ -> "request error"
  Nothing -> "request error"

-- | Replace every occurrence of the token in @t@ with @[redacted]@.
--
-- The backstop for the whole download path: even if a category, a fallback or
-- a future edit were wrong, the token cannot appear in what the human reads.
redactToken :: Text -> Text -> Text
redactToken token t
  | T.null token = t
  | otherwise = T.replace token "[redacted]" t

-- | Report a failed attachment fetch. Carries ONLY a fixed classifier, for the
-- same reason 'logSendFailure' does: the exception text and the URL both
-- render the bot token.
logFetchFailure :: Text -> IO ()
logFetchFailure reason =
  hPutStrLn stderr ("[telegram] attachment fetch failed: " <> T.unpack reason)


-- | Register the bot's command menu (@setMyCommands@). This is what the
-- Telegram client renders after the user types @\/@; registering the same
-- list twice is harmless (the last call wins).
--
-- Errors carry the Bot API's @description@ when it sent one (Telegram
-- returns @{\"ok\":false,\"description\":\"…\"}@), otherwise
-- @HTTP \<code\>@.
tgSetCommandsViaApi :: Manager -> TelegramOrigin -> Text -> [BotCommand] -> IO (Either Text ())
tgSetCommandsViaApi mgr origin token cmds = do
  eReq <- try @SomeException
    (parseRequest (T.unpack (telegramApiBase origin <> token <> "/setMyCommands")))
  case eReq of
    Left _ -> pure (Left "invalid Telegram API URL")
    Right req0 -> do
      let req = req0 { method = methodPost
                     , requestBody = RequestBodyLBS (A.encode (commandsPayload cmds))
                     , requestHeaders = [("Content-Type", "application/json")]
                     }
      eResp <- try @SomeException (httpLbs req mgr)
      case eResp of
        Left e -> pure (Left (T.pack (show e)))
        Right resp ->
          let code = statusCode (responseStatus resp)
          in if code >= 200 && code <= 299
               then pure (Right ())
               else pure (Left (telegramErrorText code (responseBody resp)))

-- | The text of a failed Bot API response: its @description@ when present,
-- otherwise @HTTP \<code\>@.
telegramErrorText :: Int -> BL.ByteString -> Text
telegramErrorText code body =
  case A.decode body :: Maybe A.Value of
    Just (A.Object o) ->
      case KeyMap.lookup (Key.fromText "description") o of
        Just (A.String d) | not (T.null d) -> d
        _                                  -> fallback
    _ -> fallback
  where
    fallback = "HTTP " <> T.pack (show code)

-- | Send a message and return the @message_id@.
tgSendWithIdViaApi :: Manager -> TelegramOrigin -> Text -> Text -> Text -> IO (Maybe Text)
tgSendWithIdViaApi mgr origin token chatId body =
  tgSendMessageViaApi mgr origin token chatId body False

-- | Send a message with @disable_notification: true@ and return its
-- @message_id@. Used for progress bubbles: the turn's progress should be
-- visible without pinging the human.
tgSendWithIdSilentlyViaApi :: Manager -> TelegramOrigin -> Text -> Text -> Text -> IO (Maybe Text)
tgSendWithIdSilentlyViaApi mgr origin token chatId body =
  tgSendMessageViaApi mgr origin token chatId body True

-- | The one @sendMessage@ call both variants use. @silent@ adds
-- @disable_notification: true@ so the platform stores the message without
-- raising a push notification.
tgSendMessageViaApi :: Manager -> TelegramOrigin -> Text -> Text -> Text -> Bool -> IO (Maybe Text)
tgSendMessageViaApi mgr origin token chatId body silent = do
  eReq <- try @SomeException
    (parseRequest (T.unpack (telegramApiBase origin <> token <> "/sendMessage")))
  case eReq of
    Left _ -> do
      logSendFailure "invalid-request"
      pure Nothing
    Right req0 -> do
      let payload = A.object
            ( [ "chat_id" .= chatId, "text" .= body ]
              <> [ "disable_notification" .= True | silent ]
            )
          req = req0 { method = methodPost
                     , requestBody = RequestBodyLBS (A.encode payload)
                     , requestHeaders = [("Content-Type", "application/json")]
                     }
      eResp <- try @SomeException (httpLbs req mgr)
      case eResp of
        Left _ -> do
          logSendFailure "network-error"
          pure Nothing
        Right resp ->
          if statusCode (responseStatus resp) == 200
            then pure (parseMessageId (responseBody resp))
            else do
              logSendFailure ("http-" <> T.pack (show (statusCode (responseStatus resp))))
              pure Nothing

-- | Edit a previously sent message via @editMessageText@.
tgEditMessageViaApi :: Manager -> TelegramOrigin -> Text -> Text -> Text -> Text -> IO Bool
tgEditMessageViaApi mgr origin token chatId messageId content = do
  eReq <- try @SomeException
    (parseRequest (T.unpack (telegramApiBase origin <> token <> "/editMessageText")))
  case eReq of
    Left _ -> pure False
    Right req0 -> do
      let payload = A.object
            [ "chat_id" .= chatId
            , "message_id" .= messageId
            , "text" .= content
            ]
          req = req0 { method = methodPost
                     , requestBody = RequestBodyLBS (A.encode payload)
                     , requestHeaders = [("Content-Type", "application/json")]
                     }
      eResp <- try @SomeException (httpLbs req mgr)
      case eResp of
        Left _ -> pure False
        Right resp ->
          if statusCode (responseStatus resp) == 200
            then pure (parseOk (responseBody resp))
            else
              let errText = TE.decodeUtf8 (BL.toStrict (responseBody resp))
              in if "not modified" `T.isInfixOf` errText
                   then pure True
                   else pure False

-- | Parse the @result.message_id@ from a @sendMessage@ response.
parseMessageId :: BL.ByteString -> Maybe Text
parseMessageId bs =
  case A.decode bs of
    Just (A.Object o) -> case KeyMap.lookup (Key.fromString "result") o of
      Just (A.Object ro) -> case KeyMap.lookup (Key.fromString "message_id") ro of
        Just (A.Number n) -> Just (T.pack (show (round n :: Int)))
        _ -> Nothing
      _ -> Nothing
    _ -> Nothing

-- | Parse the @ok@ boolean from a Bot API JSON response.
parseOk :: BL.ByteString -> Bool
parseOk bs =
  case A.decode bs of
    Just (A.Object o) -> case KeyMap.lookup (Key.fromString "ok") o of
      Just (A.Bool b) -> b
      _ -> False
    _ -> False

-- ---------------------------------------------------------------------------
-- Inline keyboard + callback API functions
-- ---------------------------------------------------------------------------

-- | Send a message with an inline keyboard via @sendMessage@. The payload
-- includes @reply_markup: {inline_keyboard: ...}@. MUST NOT set
-- @parse_mode@ (plain text — no markdown/HTML interpretation). Returns the
-- @message_id@ so the caller can remove the keyboard later.
tgSendWithKeyboardViaApi :: Manager -> TelegramOrigin -> Text -> Text -> Text -> [[TelegramButton]] -> IO (Maybe Text)
tgSendWithKeyboardViaApi mgr origin token chatId body keyboard = do
  eReq <- try @SomeException
    (parseRequest (T.unpack (telegramApiBase origin <> token <> "/sendMessage")))
  case eReq of
    Left _ -> pure Nothing
    Right req0 -> do
      let payload = A.object
            [ "chat_id" .= chatId
            , "text" .= body
            , "reply_markup" A..= A.object
                [ "inline_keyboard" A..= map (map A.toJSON) keyboard
                ]
            ]
          req = req0 { method = methodPost
                     , requestBody = RequestBodyLBS (A.encode payload)
                     , requestHeaders = [("Content-Type", "application/json")]
                     }
      eResp <- try @SomeException (httpLbs req mgr)
      case eResp of
        Left _ -> pure Nothing
        Right resp ->
          if statusCode (responseStatus resp) == 200
            then pure (parseMessageId (responseBody resp))
            else pure Nothing

-- | Acknowledge a @callback_query@ via @answerCallbackQuery@. Stops the
-- button's loading spinner. Best-effort: never throws.
answerCallbackQueryViaApi :: Manager -> TelegramOrigin -> Text -> Text -> IO ()
answerCallbackQueryViaApi mgr origin token callbackQueryId = do
  eReq <- try @SomeException
    (parseRequest (T.unpack (telegramApiBase origin <> token <> "/answerCallbackQuery")))
  case eReq of
    Left _ -> pure ()
    Right req0 -> do
      let payload = A.object [ "callback_query_id" .= callbackQueryId ]
          req = req0 { method = methodPost
                     , requestBody = RequestBodyLBS (A.encode payload)
                     , requestHeaders = [("Content-Type", "application/json")]
                     }
      _ <- try @SomeException (httpLbs req mgr)
      pure ()

-- | Remove the inline keyboard from a message via
-- @editMessageReplyMarkup@ with an empty @reply_markup@. Disables buttons
-- after a tap. Best-effort: never throws.
editReplyMarkupViaApi :: Manager -> TelegramOrigin -> Text -> Text -> Text -> IO ()
editReplyMarkupViaApi mgr origin token chatId messageId = do
  eReq <- try @SomeException
    (parseRequest (T.unpack (telegramApiBase origin <> token <> "/editMessageReplyMarkup")))
  case eReq of
    Left _ -> pure ()
    Right req0 -> do
      let payload = A.object
            [ "chat_id" .= chatId
            , "message_id" .= messageId
            , "reply_markup" A..= A.object [ "inline_keyboard" A..= ([] :: [[A.Value]]) ]
            ]
          req = req0 { method = methodPost
                     , requestBody = RequestBodyLBS (A.encode payload)
                     , requestHeaders = [("Content-Type", "application/json")]
                     }
      _ <- try @SomeException (httpLbs req mgr)
      pure ()
