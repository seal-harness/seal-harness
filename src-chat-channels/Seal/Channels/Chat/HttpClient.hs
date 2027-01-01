{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Chat.HttpClient
  (
    httpSend
  , httpSendWithAttachments
  , sendBodyJson
  , sendBodyJsonWithAttachments
  , httpUploadAttachment
  , encodeContentType
  , AttachmentLimitsWire (..)
  , httpGetAttachmentLimits
  , SendResult (..)
  , parseSendResult
  , httpGetTabs
  , TabJson (..)
  , ListsJson (..)
  , httpGetSessions
  , httpNewSession
  , httpRebindNew
  , NewSessionResult (..)
  , parseNewSessionResult
  , rebindBody
  , mintBody
  , httpSetupRepo
  , setupRepoBody
  , httpGetRepos
  , httpGetTranscript
  , httpGetLists
  , httpGetCommands
  , CommandJson (..)
  , httpAnswerQuestion
  , answerBodyJson
  , httpGetQuestions
  , PendingQuestionJson (..)
  , parseJsonBody
  , parseErrorBody
  ) where

import Control.Exception (handle, try)
import Data.Aeson (Value, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as BL
import Data.ByteString qualified as BS
import Data.Maybe (catMaybes, fromMaybe, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Network.HTTP.Client
  (Manager, Request (..), Response, HttpException, httpLbs,
   parseRequest, RequestBody (..), responseBody, responseStatus)
import Network.HTTP.Types (Method, statusCode, methodPost, methodGet)
import Network.HTTP.Types.URI (urlEncode)
import Seal.Channels.Chat.Types (PendingAskKind (..), pendingAskKindFromText)
import Seal.Gateway.Types.ChannelKind (channelKindToText)
import Seal.Gateway.Types.Core (SessionId, sessionIdText)
import Seal.Gateway.Types.MessageSource
  (MessageSource (..), conversationIdText, userIdText)

data SendResult = SendResult
  { srKind      :: Text
  , srResponse  :: Text
  , srSessionId :: Maybe Text
  , srError     :: Maybe Text
  } deriving stock (Eq, Show)

parseSendResult :: BL.ByteString -> Either Text SendResult
parseSendResult body =
  case A.decode body :: Maybe Value of
    Nothing -> Left "failed to parse send response JSON"
    Just (A.Object o) ->
      Right SendResult
        { srKind = fromMaybe "" (asText =<< KeyMap.lookup (Key.fromText "kind") o)
        , srResponse = fromMaybe "" (asText =<< KeyMap.lookup (Key.fromText "response") o)
        , srSessionId = asText =<< KeyMap.lookup (Key.fromText "session_id") o
        , srError = asText =<< KeyMap.lookup (Key.fromText "error") o
        }
    Just _ -> Left "send response is not a JSON object"

data TabJson = TabJson
  { tjIndex     :: Int
  , tjSessionId :: Maybe Text
  , tjKind      :: Text
  , tjLabel     :: Maybe Text
  , tjStatus    :: Maybe Text
  } deriving stock (Eq, Show)

data ListsJson = ListsJson
  { ljTabs               :: [TabJson]
  , ljTabSessions        :: [Value]
  , ljThinkingSessionIds :: [Text]
  } deriving stock (Eq, Show)

httpSend
  :: Manager -> Text -> SessionId -> Maybe MessageSource -> Text
  -> IO (Either Text SendResult)
httpSend = httpSendWithAttachments []

httpSendWithAttachments
  :: [Text] -> Manager -> Text -> SessionId -> Maybe MessageSource -> Text
  -> IO (Either Text SendResult)
httpSendWithAttachments ids mgr apiBase sid mSrc message = do
  let url = T.unpack apiBase <> "/sessions/" <> T.unpack (sessionIdText sid) <> "/send"
  doRequest mgr url methodPost (Just (sendBodyJsonWithAttachments mSrc message ids)) >>= \case
    Left e -> pure (Left e)
    Right body -> pure (parseSendResult body)

sendBodyJson :: Maybe MessageSource -> Text -> Value
sendBodyJson mSrc message = A.object $
  [ "message" .= message ]
  <> case mSrc of
       Nothing -> []
       Just ms ->
         [ "channel" .= channelKindToText (msChannelKind ms) ]
         <> maybe [] (\u -> ["userId" .= userIdText u]) (msUserId ms)
         <> [ "conversationId" .= conversationIdText (msConversationId ms) ]

sendBodyJsonWithAttachments :: Maybe MessageSource -> Text -> [Text] -> Value
sendBodyJsonWithAttachments mSrc message ids =
  case (sendBodyJson mSrc message, ids) of
    (A.Object o, (_:_)) -> A.Object (KeyMap.insert (Key.fromText "attachments")
                                      (A.toJSON ids) o)
    (v, _) -> v

httpUploadAttachment
  :: Manager -> Text -> SessionId -> Text -> Text -> BS.ByteString
  -> IO (Either Text Text)
httpUploadAttachment mgr apiBase sid name uploadId bytes =
  handle (\e -> pure (Left ("upload failed: " <> T.pack (show (e :: HttpException))))) $ do
    let url = T.unpack apiBase <> "/sessions/" <> T.unpack (sessionIdText sid)
              <> "/attachments?name=" <> T.unpack (TE.decodeUtf8 (urlEncode True (TE.encodeUtf8 name)))
              <> "&uploadId=" <> T.unpack (TE.decodeUtf8 (urlEncode True (TE.encodeUtf8 uploadId)))
    eReq <- try (parseRequest url) :: IO (Either HttpException Request)
    case eReq of
      Left _ -> pure (Left "invalid upload URL")
      Right req0 -> do
        let req = req0
              { method = methodPost
              , requestBody = RequestBodyBS bytes
              , requestHeaders = [("content-type", TE.encodeUtf8 (encodeContentType name))]
              }
        eResp <- try (httpLbs req mgr) :: IO (Either HttpException (Response BL.ByteString))
        case eResp of
          Left _ -> pure (Left "upload request failed")
          Right resp
            | statusCode (responseStatus resp) >= 200
            , statusCode (responseStatus resp) <= 299 ->
                pure (attachmentIdFrom (responseBody resp))
            | otherwise -> pure (Left (parseErrorBody (statusCode (responseStatus resp))
                                                      (responseBody resp)))

encodeContentType :: Text -> Text
encodeContentType declared =
  let base = T.toLower (T.strip (T.takeWhile (/= ';') declared))
      ok c = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c `elem` (".+-/" :: String)
      cleaned = T.take 100 (T.filter ok base)
  in case T.splitOn "/" cleaned of
       [ty, sub] | not (T.null ty), not (T.null sub) -> cleaned
       _ -> "application/octet-stream"

attachmentIdFrom :: BL.ByteString -> Either Text Text
attachmentIdFrom body = case A.decode body :: Maybe Value of
  Just (A.Object o) -> case asText =<< KeyMap.lookup (Key.fromText "attachmentId") o of
    Just aid | not (T.null aid) -> Right aid
    _ -> Left "upload response has no attachmentId"
  _ -> Left "upload response is not a JSON object"

data AttachmentLimitsWire = AttachmentLimitsWire
  { alwMaxFileMb             :: !Int
  , alwMaxFilesPerMessage    :: !Int
  , alwMaxUnsentMbPerSession :: !Int
  } deriving stock (Eq, Show)

httpGetAttachmentLimits :: Manager -> Text -> IO (Either Text AttachmentLimitsWire)
httpGetAttachmentLimits mgr apiBase = do
  let url = T.unpack apiBase <> "/settings/attachments"
  doRequest mgr url methodGet Nothing >>= \case
    Left e -> pure (Left e)
    Right body -> pure (parseAttachmentLimits body)

parseAttachmentLimits :: BL.ByteString -> Either Text AttachmentLimitsWire
parseAttachmentLimits body = case A.decode body :: Maybe Value of
  Just (A.Object o) -> Right AttachmentLimitsWire
    { alwMaxFileMb = intOr 20 "maxFileMb" o
    , alwMaxFilesPerMessage = intOr 10 "maxFilesPerMessage" o
    , alwMaxUnsentMbPerSession = intOr 200 "maxUnsentMbPerSession" o
    }
  _ -> Left "failed to parse attachment limits"
  where
    intOr d k o = case KeyMap.lookup (Key.fromText k) o of
      Just (A.Number n) | n >= 0 -> round n
      _ -> d

httpGetTabs :: Manager -> Text -> IO (Either Text [TabJson])
httpGetTabs mgr apiBase = do
  let url = T.unpack apiBase <> "/tabs"
  doRequest mgr url methodGet Nothing >>= \case
    Left e -> pure (Left e)
    Right body -> pure (parseTabsBody body)

httpGetSessions :: Manager -> Text -> IO (Either Text [Value])
httpGetSessions mgr apiBase = do
  let url = T.unpack apiBase <> "/sessions"
  doRequest mgr url methodGet Nothing >>= \case
    Left e -> pure (Left e)
    Right body ->
      case A.decode body :: Maybe [Value] of
        Just vs -> pure (Right vs)
        Nothing -> pure (Left "failed to parse sessions JSON array")

httpGetLists :: Manager -> Text -> IO (Either Text ListsJson)
httpGetLists mgr apiBase = do
  let url = T.unpack apiBase <> "/lists"
  doRequest mgr url methodGet Nothing >>= \case
    Left e -> pure (Left e)
    Right body -> pure (parseListsBody body)

data CommandJson = CommandJson
  { cjName     :: Text
  , cjSynopsis :: Text
  } deriving stock (Eq, Show)

httpGetCommands :: Manager -> Text -> IO (Either Text [CommandJson])
httpGetCommands mgr apiBase = do
  let url = T.unpack apiBase <> "/commands"
  doRequest mgr url methodGet Nothing >>= \case
    Left e -> pure (Left e)
    Right body -> case A.decode body :: Maybe [Value] of
      Just vs -> pure (Right (mapMaybe parseCommandJson vs))
      Nothing -> pure (Left "failed to parse commands JSON array")

parseCommandJson :: Value -> Maybe CommandJson
parseCommandJson (A.Object o) = do
  n <- asText =<< KeyMap.lookup (Key.fromText "name") o
  let syn = fromMaybe "" (asText =<< KeyMap.lookup (Key.fromText "synopsis") o)
  pure (CommandJson n syn)
parseCommandJson _ = Nothing

httpNewSession :: Manager -> Text -> Value -> IO (Either Text Text)
httpNewSession mgr apiBase body = do
  let url = T.unpack apiBase <> "/sessions/new"
  doRequest mgr url methodPost (Just body) >>= \case
    Left e -> pure (Left e)
    Right respBody -> pure (extractSessionId respBody)

data NewSessionResult = NewSessionResult
  { nsrSessionId   :: Text
  , nsrTabIndex    :: Maybe Int
  , nsrRebound     :: Bool
  , nsrRebindError :: Maybe Text
  , nsrProvider    :: Text
  , nsrModel       :: Text
  } deriving stock (Eq, Show)

httpRebindNew :: Manager -> Text -> SessionId -> Value -> IO (Either Text NewSessionResult)
httpRebindNew mgr apiBase sid body = do
  let url = T.unpack apiBase <> "/sessions/" <> T.unpack (sessionIdText sid) <> "/new"
  doRequest mgr url methodPost (Just body) >>= \case
    Left e -> pure (Left e)
    Right respBody -> pure (parseNewSessionResult respBody)

rebindBody :: Maybe Text -> Maybe Text -> Maybe Text -> Maybe Text -> Value
rebindBody mProvider mModel mChannel mMachine = A.object (catMaybes
  [ ("provider" .=) <$> mProvider
  , ("model" .=) <$> mModel
  , ("channel" .=) <$> mChannel
  , ("machine" .=) <$> nonBlank mMachine
  ])

mintBody :: Maybe Text -> Maybe Text -> Maybe Text -> Maybe Text -> Value
mintBody mProvider mModel mChannel mMachine = A.object (catMaybes
  [ ("provider" .=) <$> mProvider
  , ("model" .=) <$> mModel
  , ("channel" .=) <$> mChannel
  , ("machine" .=) <$> nonBlank mMachine
  ])

setupRepoBody :: Text -> Maybe Text -> Value
setupRepoBody url mBranch = A.object (("url" .= url) : catMaybes
  [ ("branch" .=) <$> nonBlank mBranch
  ])

nonBlank :: Maybe Text -> Maybe Text
nonBlank mText = case T.strip <$> mText of
  Just b | not (T.null b) -> Just b
  _                       -> Nothing

httpSetupRepo :: Manager -> Text -> SessionId -> Value -> IO (Either Text ())
httpSetupRepo mgr apiBase sid body = do
  let url = T.unpack apiBase <> "/sessions/" <> T.unpack (sessionIdText sid) <> "/setup-repo"
  doRequest mgr url methodPost (Just body) >>= \case
    Left e  -> pure (Left e)
    Right _ -> pure (Right ())

httpGetRepos :: Manager -> Text -> IO (Either Text [Value])
httpGetRepos mgr apiBase = do
  let url = T.unpack apiBase <> "/repos"
  doRequest mgr url methodGet Nothing >>= \case
    Left e -> pure (Left e)
    Right body -> case A.decode body :: Maybe [Value] of
      Just vs -> pure (Right vs)
      Nothing -> pure (Left "failed to parse repos JSON array")

parseNewSessionResult :: BL.ByteString -> Either Text NewSessionResult
parseNewSessionResult body =
  case A.decode body :: Maybe Value of
    Just (A.Object o) ->
      case asText =<< KeyMap.lookup (Key.fromText "session_id") o of
        Nothing -> Left "new-session response missing 'session_id' field"
        Just sid
          | T.null sid -> Left "new-session response has an empty 'session_id'"
          | otherwise  -> Right NewSessionResult
              { nsrSessionId   = sid
              , nsrTabIndex    = asInt =<< KeyMap.lookup (Key.fromText "tab_index") o
              , nsrRebound     = fromMaybe False
                                   (asBool =<< KeyMap.lookup (Key.fromText "rebound") o)
              , nsrRebindError = asText =<< KeyMap.lookup (Key.fromText "rebind_error") o
              , nsrProvider    = fromMaybe ""
                                   (asText =<< KeyMap.lookup (Key.fromText "provider") o)
              , nsrModel       = fromMaybe ""
                                   (asText =<< KeyMap.lookup (Key.fromText "model") o)
              }
    Just _  -> Left "new-session response is not a JSON object"
    Nothing -> Left "failed to parse new-session response JSON"
  where
    asInt (A.Number n) = Just (round n)
    asInt _            = Nothing
    asBool (A.Bool b)  = Just b
    asBool _           = Nothing

httpGetTranscript :: Manager -> Text -> SessionId -> IO (Either Text [Value])
httpGetTranscript mgr apiBase sid = do
  let url = T.unpack apiBase <> "/sessions/" <> T.unpack (sessionIdText sid) <> "/transcript"
  doRequest mgr url methodGet Nothing >>= \case
    Left e -> pure (Left e)
    Right body ->
      case A.decode body :: Maybe [Value] of
        Just vs -> pure (Right vs)
        Nothing -> pure (Left "failed to parse transcript JSON array")

httpAnswerQuestion :: Manager -> Text -> SessionId -> Text -> Text -> IO (Either Text Bool)
httpAnswerQuestion mgr apiBase sid qid answer = do
  let url = T.unpack apiBase <> "/sessions/" <> T.unpack (sessionIdText sid)
            <> "/questions/" <> T.unpack qid <> "/answer"
  doRequest mgr url methodPost (Just (answerBodyJson answer)) >>= \case
    Left e -> pure (Left e)
    Right body -> pure (Right (acceptedFrom body))

data PendingQuestionJson = PendingQuestionJson
  { pqjId       :: !Text
  , pqjKind     :: !PendingAskKind
  , pqjQuestion :: !Text
  , pqjOptions  :: ![Value]
  } deriving stock (Eq, Show)

httpGetQuestions :: Manager -> Text -> SessionId -> IO (Either Text [PendingQuestionJson])
httpGetQuestions mgr apiBase sid = do
  let url = T.unpack apiBase <> "/sessions/" <> T.unpack (sessionIdText sid)
            <> "/questions"
  doRequest mgr url methodGet Nothing >>= \case
    Left e -> pure (Left e)
    Right body -> pure (Right (questionsFrom body))

questionsFrom :: BL.ByteString -> [PendingQuestionJson]
questionsFrom body =
  case A.decode body :: Maybe Value of
    Just (A.Array arr) -> mapMaybe parseOne (foldr (:) [] arr)
    _                  -> []
  where
    parseOne (A.Object o) = do
      qid <- lookupText "id" o
      let question = fromMaybe "" (lookupText "question" o)
          kind = maybe PakAskHuman pendingAskKindFromText (lookupText "kind" o)
          opts = case KeyMap.lookup (Key.fromText "options") o of
            Just (A.Array os) -> foldr (:) [] os
            _                 -> []
      pure (PendingQuestionJson qid kind question opts)
    parseOne _ = Nothing

    lookupText k o = case KeyMap.lookup (Key.fromText k) o of
      Just (A.String t) -> Just t
      _                 -> Nothing

acceptedFrom :: BL.ByteString -> Bool
acceptedFrom body =
  case A.decode body :: Maybe Value of
    Just (A.Object o) -> case KeyMap.lookup (Key.fromText "accepted") o of
      Just (A.Bool b) -> b
      _               -> True
    _ -> True

answerBodyJson :: Text -> Value
answerBodyJson answer = A.object ["answer" .= answer]

parseJsonBody :: BL.ByteString -> Either Text Value
parseJsonBody body =
  case A.decode body :: Maybe Value of
    Just v  -> Right v
    Nothing -> Left "failed to parse JSON"

doRequest :: Manager -> String -> Method -> Maybe Value -> IO (Either Text BL.ByteString)
doRequest mgr url m mBody = do
  eReq <- try (parseRequest url) :: IO (Either HttpException Request)
  case eReq of
    Left _ -> pure (Left ("invalid URL: " <> T.pack url))
    Right req0 -> do
      let req1 = req0 { method = m }
          req2 = case mBody of
            Just bodyVal ->
              req1 { requestBody = RequestBodyLBS (A.encode bodyVal)
                   , requestHeaders = [("content-type", "application/json")]
                   }
            Nothing -> req1
      eResp <- try (httpLbs req2 mgr) :: IO (Either HttpException (Response BL.ByteString))
      case eResp of
        Left _ -> pure (Left "HTTP request failed")
        Right resp ->
          let code = statusCode (responseStatus resp)
          in if code >= 200 && code <= 299
               then pure (Right (responseBody resp))
               else pure (Left (parseErrorBody code (responseBody resp)))

parseErrorBody :: Int -> BL.ByteString -> Text
parseErrorBody code body =
  case A.decode body :: Maybe Value of
    Just (A.Object o) -> case asText =<< KeyMap.lookup (Key.fromText "error") o of
      Just msg | not (T.null msg) -> msg
      _                           -> fallback
    _ -> fallback
  where
    fallback = "HTTP " <> T.pack (show code)

extractSessionId :: BL.ByteString -> Either Text Text
extractSessionId body =
  case A.decode body :: Maybe Value of
    Just (A.Object o) ->
      case asText =<< KeyMap.lookup (Key.fromText "session_id") o of
        Just sid -> Right sid
        Nothing  -> Left "session response missing 'session_id' field"
    Just _ -> Left "session response is not a JSON object"
    Nothing -> Left "failed to parse session response JSON"

parseListsBody :: BL.ByteString -> Either Text ListsJson
parseListsBody body =
  case A.decode body :: Maybe Value of
    Just (A.Object o) -> do
      tabs <- case KeyMap.lookup (Key.fromText "tabs") o of
        Just (A.Array arr) -> traverse parseTabJson (foldr (:) [] arr)
        _                  -> Left "lists response missing 'tabs' array"
      let arrOf k = case KeyMap.lookup (Key.fromText k) o of
            Just (A.Array arr) -> foldr (:) [] arr
            _                  -> []
      pure ListsJson
        { ljTabs               = tabs
        , ljTabSessions        = arrOf "tabSessions"
        , ljThinkingSessionIds = mapMaybe asText (arrOf "thinkingSessionIds")
        }
    _ -> Left "failed to parse lists response JSON object"

parseTabsBody :: BL.ByteString -> Either Text [TabJson]
parseTabsBody body =
  case A.decode body :: Maybe [Value] of
    Nothing -> Left "failed to parse tabs JSON array"
    Just vs -> traverse parseTabJson vs

parseTabJson :: Value -> Either Text TabJson
parseTabJson (A.Object o) =
  Right TabJson
    { tjIndex = case KeyMap.lookup (Key.fromText "index") o of
        Just (A.Number n) -> round n
        _ -> 0
    , tjSessionId = asText =<< KeyMap.lookup (Key.fromText "session_id") o
    , tjKind = fromMaybe "" (asText =<< KeyMap.lookup (Key.fromText "kind") o)
    , tjLabel = asText =<< KeyMap.lookup (Key.fromText "label") o
    , tjStatus = asText =<< KeyMap.lookup (Key.fromText "status") o
    }
parseTabJson _ = Left "tab is not a JSON object"

asText :: Value -> Maybe Text
asText (A.String t) = Just t
asText _ = Nothing
