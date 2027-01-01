{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Chat.Telegram
  ( TelegramChatChannel (..)
  , withTelegramChatChannel
  , TelegramChatTransport (..)
  , TelegramButton (..)
  , mkMockTelegramChatTransport
  , mkRealTelegramChatTransport
  , tgSetCommandsViaApi
  , chunkMessage
  , parseTelegramUpdate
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

data TelegramChatTransport = TelegramChatTransport
  { tctReceive :: IO (Either Text ReceivedMessage)
  , tctSend    :: Text -> Text -> IO ()
  , tctSendWithId :: Text -> Text -> IO (Maybe Text)
  , tctSendWithIdSilently :: Text -> Text -> IO (Maybe Text)
  , tctSendWithKeyboard :: Text -> Text -> [[TelegramButton]] -> IO (Maybe Text)
  , tctAnswerCallback :: Text -> IO ()
  , tctEditReplyMarkup :: Text -> Text -> IO ()
  , tctEditMessage :: Text -> Text -> Text -> IO Bool
  , tctGetAttachment :: Text -> IO (Either Text BS.ByteString)
  , tctClose   :: IO ()
  }

data TelegramButton = TelegramButton
  { tbText         :: !Text
  , tbCallbackData :: !Text
  } deriving stock (Eq, Show)

instance A.ToJSON TelegramButton where
  toJSON (TelegramButton txt cbd) = A.object
    [ "text" A..= txt
    , "callback_data" A..= cbd
    ]

chunkMessage :: Int -> Text -> [Text]
chunkMessage = Bubble.chunkMessage ChunkUtf16Units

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

newtype TelegramOrigin = TelegramOrigin Text
  deriving stock (Eq, Show)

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

telegramOriginText :: TelegramOrigin -> Text
telegramOriginText (TelegramOrigin t) = t

telegramApiOrigin :: TelegramOrigin
telegramApiOrigin = TelegramOrigin "https://api.telegram.org"

telegramApiBase :: TelegramOrigin -> Text
telegramApiBase (TelegramOrigin t) = t <> "/bot"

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

  ccFetchAttachment ch _replyTo a =
    tctGetAttachment (tccTransport ch) (raId a)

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

  ccProgressStyle _ = PsSingleBubble

  ccChunkLimit ch = Just (tccChunkLimit ch)

  ccChunkUnit _ = ChunkUtf16Units

sendRaw :: TelegramChatChannel -> Text -> IO ()
sendRaw ch t = do
  mChat <- readIORef (tccLastChat ch)
  case mChat of
    Nothing -> pure ()
    Just chatId -> tctSend (tccTransport ch) chatId t

buildKeyboard :: Text -> [QuestionOption] -> [[TelegramButton]]
buildKeyboard prefix opts =
  [ [TelegramButton (qoLabel o) (prefix <> ":" <> T.pack (show i))]
  | (i, o) <- zip [0 :: Int ..] opts
  ]

withTelegramChatChannel
  :: AllowList UserId
  -> Int
  -> Int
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

readerLoop :: TelegramChatChannel -> Int -> IO ()
readerLoop ch initialBackoff = go initialBackoff
  where
    maxBackoff = 30_000_000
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
          | not (T.null body) || not (null atts) -> do
              case mkMessageSource cid Telegram (mkSender <$> mSender) mempty of
                Right ms -> do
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
    logRejected msg = hPutStrLn stderr ("[telegram] " <> T.unpack msg)

mkSender :: Text -> UserId
mkSender t = case mkUserId t of
  Right u -> u
  Left _ -> case mkUserId "unknown" of Right u -> u; Left _ -> error "unreachable"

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

rawUpdateId :: Value -> Maybe Int
rawUpdateId v =
  case v of
    A.Object o -> case KeyMap.lookup (Key.fromString "update_id") o of
      Just (A.Number n) -> Just (round n)
      _ -> Nothing
    _ -> Nothing

updateId :: Value -> Either Text Int
updateId v =
  case v of
    A.Object o -> case KeyMap.lookup (Key.fromString "update_id") o of
      Just (A.Number n) -> Right (round n)
      _ -> Left "update missing update_id"
    _ -> Left "update not an object"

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

requireChatId :: A.Object -> Either Text Text
requireChatId mo =
  case KeyMap.lookup (Key.fromString "chat") mo of
    Just (A.Object co) -> case KeyMap.lookup (Key.fromString "id") co of
      Just (A.Number n) -> Right (T.pack (show (round n :: Int)))
      _ -> Left "chat.id missing"
    _ -> Left "chat field missing"

extractSenderId :: A.Object -> Maybe Text
extractSenderId mo =
  case KeyMap.lookup (Key.fromString "from") mo of
    Just (A.Object fo) -> case KeyMap.lookup (Key.fromString "id") fo of
      Just (A.Number n) -> Just (T.pack (show (round n :: Int)))
      _ -> Nothing
    _ -> Nothing

extractText :: A.Object -> Text
extractText mo =
  case fieldString "caption" mo of
    Just c | not (T.null c) -> c
    _ -> fromMaybe "" (fieldString "text" mo)

fieldString :: Text -> A.Object -> Maybe Text
fieldString k mo = case KeyMap.lookup (Key.fromText k) mo of
  Just (A.String v) -> Just v
  _ -> Nothing

fieldInt :: Text -> A.Object -> Maybe Int
fieldInt k mo = case KeyMap.lookup (Key.fromText k) mo of
  Just (A.Number n) -> Just (round n)
  _ -> Nothing

extractAttachments :: A.Object -> [ReceivedAttachment]
extractAttachments mo = photoSize mo ++ documentSize mo

photoSize :: A.Object -> [ReceivedAttachment]
photoSize mo =
  case KeyMap.lookup (Key.fromText "photo") mo of
    Just (A.Array arr) ->
      case V.foldl' better Nothing arr of
        Nothing -> []
        Just cand -> [pcAttachment cand]
    _ -> []

data PhotoCandidate = PhotoCandidate
  { pcAttachment :: !ReceivedAttachment
  , pcArea       :: !Int
  , pcDeclared   :: !Int
  }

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
        Left e -> logFetchFailure e
        Right _ -> pure ()
      pure (either (Left . redactToken token) Right r)
    step originText = do
      ePath <- tgGetFilePath mgr originText token fid
      case ePath of
        Left e -> pure (Left e)
        Right fp -> tgDownloadCapped tgDownloadCeiling mgr originText token fp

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
              | BS.length bytes > cap ->
                  pure (Left ("Telegram stopped the download at the "
                              <> capText cap <> " limit"))
              | otherwise -> pure (Right bytes)

capText :: Int -> Text
capText cap
  | cap <= 0 = "0 MB"
  | cap `mod` (1024 * 1024) == 0 = T.pack (show (cap `div` (1024 * 1024))) <> " MB"
  | otherwise = T.pack (show cap) <> " bytes"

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

readCapped :: Int -> Request -> Manager -> IO (Int, ByteString)
readCapped cap req mgr = withResponse req mgr $ \resp -> do
  let code = statusCode (responseStatus resp)
  if code < 200 || code > 299
    then pure (code, BS.empty)
    else do
      lazyBytes <- drain (responseBody resp) BL.empty
      pure (code, BL.toStrict lazyBytes)
  where
    drain br acc
      | BL.length acc > fromIntegral cap = pure acc
      | otherwise = do
          chunk <- brReadSome br 65536
          if BL.null chunk then pure acc else drain br (acc <> chunk)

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

redactToken :: Text -> Text -> Text
redactToken token t
  | T.null token = t
  | otherwise = T.replace token "[redacted]" t

logFetchFailure :: Text -> IO ()
logFetchFailure reason =
  hPutStrLn stderr ("[telegram] attachment fetch failed: " <> T.unpack reason)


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

tgSendWithIdViaApi :: Manager -> TelegramOrigin -> Text -> Text -> Text -> IO (Maybe Text)
tgSendWithIdViaApi mgr origin token chatId body =
  tgSendMessageViaApi mgr origin token chatId body False

tgSendWithIdSilentlyViaApi :: Manager -> TelegramOrigin -> Text -> Text -> Text -> IO (Maybe Text)
tgSendWithIdSilentlyViaApi mgr origin token chatId body =
  tgSendMessageViaApi mgr origin token chatId body True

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

parseMessageId :: BL.ByteString -> Maybe Text
parseMessageId bs =
  case A.decode bs of
    Just (A.Object o) -> case KeyMap.lookup (Key.fromString "result") o of
      Just (A.Object ro) -> case KeyMap.lookup (Key.fromString "message_id") ro of
        Just (A.Number n) -> Just (T.pack (show (round n :: Int)))
        _ -> Nothing
      _ -> Nothing
    _ -> Nothing

parseOk :: BL.ByteString -> Bool
parseOk bs =
  case A.decode bs of
    Just (A.Object o) -> case KeyMap.lookup (Key.fromString "ok") o of
      Just (A.Bool b) -> b
      _ -> False
    _ -> False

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
