{-# LANGUAGE OverloadedStrings #-}
module Seal.Providers.Ollama
  ( Ollama (..)
  , mkOllama
  , defaultOllamaBaseUrl
  , ollamaNeedsKey
  , chatUrl
  , tagsUrl
  , ollamaHeaders
  , ollamaErrorText
  , unreachableMsg
  , replyBrokeOffMsg
  , ollamaHttpExceptionMsg
  , encodeRequest
  , showHasVision
  , encodeStreamRequest
  , decodeResponse
  , decodeStreamChunk
  , StreamChunkState (..)
  , initialStreamChunkState
  , countToolCalls
  , claimToolCallIds
  ) where

import Control.Exception (IOException, SomeException, fromException, try, tryJust)
import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Aeson.Types (Parser, parseEither, parseMaybe)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Base64 qualified as B64
import Data.IORef (IORef, atomicModifyIORef')
import Data.Either (fromRight)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error qualified as TEE
import Data.Vector qualified as V
import Network.HTTP.Client
import Network.HTTP.Types (statusCode)
import Network.HTTP.Types.Header (RequestHeaders)

import Seal.Core.Types (ModelId (..), OpName (..), ToolCallId (..))
import Seal.Providers.Class
import Seal.Providers.OpenRouter (ollamaCloudKeyCheck, runKeyCheck)
import Seal.Security.Secrets (ApiKey, withApiKey)

ollamaResponseTimeoutMicro :: Int
ollamaResponseTimeoutMicro = 300_000_000

data Ollama = Ollama
  { olModel   :: ModelId
  , olManager :: Manager
  , olBaseUrl :: Text
  , olApiKey  :: Maybe ApiKey
  , olCallCounter :: IORef Int
  }

mkOllama :: Manager -> Text -> Maybe ApiKey -> ModelId -> IORef Int -> IO Ollama
mkOllama mgr base mKey model counter =
  pure (Ollama model mgr base mKey counter)

defaultOllamaBaseUrl :: Text
defaultOllamaBaseUrl = "http://localhost:11434"

ollamaNeedsKey :: Text -> Bool
ollamaNeedsKey base = "ollama.com" `T.isInfixOf` base

stripTrailingSlash :: Text -> Text
stripTrailingSlash t = fromMaybe t (T.stripSuffix "/" t)

chatUrl :: Text -> Text
chatUrl base = stripTrailingSlash base <> "/api/chat"

tagsUrl :: Text -> Text
tagsUrl base = stripTrailingSlash base <> "/api/tags"

ollamaHeaders :: Maybe ByteString -> RequestHeaders
ollamaHeaders mKey =
  ("content-type", "application/json")
    : [ ("authorization", "Bearer " <> kb) | Just kb <- [mKey] ]

encodeRequest :: CompletionRequest -> Value
encodeRequest cr = object $
  [ "model"    .= crModel cr
  , "stream"   .= False
  , "messages" .= (systemMsgs <> concatMap encMsg (crMessages cr))
  , "options"  .= object ["num_predict" .= crMaxTokens cr]
  ]
  <> ["tools" .= map encTool (crTools cr) | not (null (crTools cr))]
  where
    systemMsgs =
      maybe []
        (\s -> [object ["role" .= ("system" :: Text), "content" .= s]])
        (crSystem cr)

encodeStreamRequest :: CompletionRequest -> Value
encodeStreamRequest cr =
  case encodeRequest cr of
    Object o -> Object (KeyMap.insert "stream" (Bool True) o)
    other    -> other

encMsg :: Message -> [Value]
encMsg (Message User blocks) =
  let attParts = [attachmentPart ref d | CbAttachment ref d <- blocks]
      texts = [t | PartText t <- attParts] <> [t | CbText t <- blocks]
      images = [TE.decodeLatin1 (B64.encode bs) | PartImage _ bs <- attParts]
      imagesField = ["images" .= images | not (null images)]
      userMsg =
        [ object (["role" .= ("user" :: Text), "content" .= T.intercalate "\n" texts] <> imagesField)
        | not (null texts) || not (null images) ]
      toolMsgs =
        [ object ["role" .= ("tool" :: Text), "content" .= renderToolContent isErr parts]
        | CbToolResult _ parts isErr <- blocks ]
  in toolMsgs <> userMsg
encMsg (Message Assistant blocks) =
  let content = T.intercalate "\n" [t | CbText t <- blocks]
      thinking = T.intercalate "\n" [t | CbThinking t <- blocks]
      toolCalls =
        [ object ["function" .= object ["name" .= n, "arguments" .= inp]]
        | CbToolUse _ (OpName n) inp <- blocks ]
      tc = ["tool_calls" .= toolCalls | not (null toolCalls)]
      th = ["thinking" .= thinking | not (T.null thinking)]
  in [object (["role" .= ("assistant" :: Text), "content" .= content] <> th <> tc)]

renderToolContent :: Bool -> [ToolResultPart] -> Text
renderToolContent isErr parts =
  let body = T.intercalate "\n" [t | TrpText t <- parts]
  in if isErr then "[tool error] " <> body else body

encTool :: ToolDefinition -> Value
encTool (ToolDefinition (OpName n) d sch) =
  if sch == stubSchema
    then object
           [ "type" .= ("function" :: Text)
           , "function" .= object ["name" .= n, "description" .= d]
           ]
    else object
           [ "type" .= ("function" :: Text)
           , "function" .= object ["name" .= n, "description" .= d, "parameters" .= sch]
           ]

decodeResponse :: Value -> Either Text CompletionResponse
decodeResponse = decodeResponseFrom 0

decodeResponseFrom :: Int -> Value -> Either Text CompletionResponse
decodeResponseFrom start = mapLeft T.pack . parseEither (parseRespFrom start)
  where mapLeft f = either (Left . f) Right

parseRespFrom :: Int -> Value -> Parser CompletionResponse
parseRespFrom start = withObject "ollama response" $ \o -> do
  msg        <- o .: "message"
  content    <- msg .:? "content" .!= ""
  thinking   <- msg .:? "thinking" .!= ""
  rawCalls   <- msg .:? "tool_calls" .!= ([] :: [Value])
  toolBlocks <- traverse parseToolCall (zip [start ..] rawCalls)
  doneReason <- o .:? "done_reason"
  promptTok  <- o .:? "prompt_eval_count" .!= 0
  evalTok    <- o .:? "eval_count" .!= 0
  let thinkingBlocks = [CbThinking thinking | not (T.null thinking)]
      textBlocks = [CbText content | not (T.null content)]
      blocks     = thinkingBlocks <> textBlocks <> toolBlocks
      stop       = if not (null toolBlocks) then StopToolUse else stopFromDone doneReason
  pure (CompletionResponse blocks stop (Usage promptTok evalTok))

parseToolCall :: (Int, Value) -> Parser ContentBlock
parseToolCall (i, v) = flip (withObject "tool_call") v $ \o -> do
  fn   <- o .: "function"
  name <- fn .: "name"
  args <- fn .:? "arguments" .!= object []
  pure (CbToolUse (ToolCallId ("call_" <> T.pack (show i))) (OpName name) args)

stopFromDone :: Maybe Text -> StopReason
stopFromDone (Just "length") = StopMaxTokens
stopFromDone (Just "stop")   = StopEnd
stopFromDone Nothing         = StopEnd
stopFromDone (Just other)    = StopOther other

data StreamChunkState = StreamChunkState
  { scsToolIndex :: Int
  , scsSeenToolIds :: [ToolCallId]
  , scsSawTools :: Bool
  }

initialStreamChunkState :: StreamChunkState
initialStreamChunkState = StreamChunkState 0 [] False

decodeStreamChunk
  :: StreamChunkState -> Value -> Either Text (StreamChunkState, [StreamEvent])
decodeStreamChunk st = mapLeft T.pack . parseEither (parseStreamChunk st)
  where mapLeft f = either (Left . f) Right

parseStreamChunk :: StreamChunkState -> Value -> Parser (StreamChunkState, [StreamEvent])
parseStreamChunk st = withObject "ollama stream chunk" $ \o -> do
  done <- o .:? "done" .!= False
  if done
    then do
      doneReason <- o .:? "done_reason"
      promptTok  <- o .:? "prompt_eval_count" .!= 0
      evalTok    <- o .:? "eval_count" .!= 0
      let rawStop = stopFromDone doneReason
          stop = if scsSawTools st && rawStop == StopEnd then StopToolUse else rawStop
      pure (st, [StreamDone stop (Usage promptTok evalTok)])
    else do
      msgVal <- o .:? "message" .!= object []
      (content, thinking, rawCalls) <- parseMsgFields msgVal
      let textEvents = [StreamTextChunk content | not (T.null content)]
          thinkingEvents = [StreamThinkingChunk thinking | not (T.null thinking)]
          (st', toolEvents) = foldl processTool (st, []) rawCalls
      pure (st', thinkingEvents <> textEvents <> toolEvents)
  where
    processTool (s, evs) rawCall = case parseEither parseToolCallRaw rawCall of
      Left _ -> (s, evs)
      Right (mTcid, name, args) ->
        let tcid = fromMaybe (ToolCallId ("call_" <> T.pack (show (scsToolIndex s)))) mTcid
        in if tcid `elem` scsSeenToolIds s
          then (s, evs)
          else
            let s' = s { scsToolIndex = scsToolIndex s + 1
                       , scsSeenToolIds = tcid : scsSeenToolIds s
                       , scsSawTools = True
                       }
            in (s', evs <> [StreamToolStart tcid name, StreamToolEnd tcid name args])

parseMsgFields :: Value -> Parser (Text, Text, [Value])
parseMsgFields = withObject "stream message" $ \msg -> do
  content <- msg .:? "content" .!= ""
  thinking <- msg .:? "thinking" .!= ""
  rawCalls <- msg .:? "tool_calls" .!= ([] :: [Value])
  pure (content, thinking, rawCalls)

parseToolCallRaw :: Value -> Parser (Maybe ToolCallId, OpName, Value)
parseToolCallRaw = withObject "tool_call" $ \o -> do
  fn   <- o .: "function"
  name <- fn .: "name"
  args <- fn .:? "arguments" .!= object []
  mId  <- o .:? "id" .!= ("" :: Text)
  let mTcid = if T.null mId then Nothing else Just (ToolCallId mId)
  pure (mTcid, OpName name, args)

ollamaErrorText :: Int -> Text -> Text
ollamaErrorText 401 _ =
  "Ollama rejected the credential (HTTP 401) — check the key with /provider add ollama"
ollamaErrorText code body =
  "Ollama API returned HTTP " <> T.pack (show code) <> ": " <> body

unreachableMsg :: Text -> Text
unreachableMsg base =
  "could not reach Ollama at " <> base <> advice
  where
    advice
      | ollamaNeedsKey base =
          " — check the Ollama Cloud service status and the API key \
          \(/provider add ollama), then send \"continue\" to retry."
      | otherwise =
          " — is it running and the URL correct? (try: ollama serve)"

replyBrokeOffMsg :: Text -> Text
replyBrokeOffMsg base =
  "the reply from Ollama at " <> base <> " broke off before it finished"

ollamaHttpExceptionMsg :: Text -> HttpException -> Text
ollamaHttpExceptionMsg base = \case
  HttpExceptionRequest _ ResponseTimeout ->
    "Ollama response timed out after " <> seconds <> "s — " <> remediation
  _ -> unreachableMsg base
  where
    seconds = T.pack (show (ollamaResponseTimeoutMicro `div` 1_000_000))
    remediation
      | ollamaNeedsKey base =
          "the Ollama Cloud model took too long to respond. Try reducing \
          \the conversation context, or check the Ollama Cloud service \
          \status, or send \"continue\" to retry."
      | otherwise =
          "the model (likely a remote/cloud model with a large context) \
          \took too long to respond. Try reducing the conversation \
          \context, switching to a faster/local model, or send \
          \\"continue\" to retry."

sendChat
  :: Ollama -> RequestHeaders -> CompletionRequest
  -> IO (Either Text CompletionResponse)
sendChat o hdrs cr = do
  result <- try $ do
    initReq <- parseRequest (T.unpack ("POST " <> chatUrl (olBaseUrl o)))
    let req = initReq
          { requestBody     = RequestBodyLBS (encode (encodeRequest cr))
          , requestHeaders  = hdrs
          , responseTimeout  = responseTimeoutMicro ollamaResponseTimeoutMicro
          }
    httpLbs req (olManager o)
  case result of
    Left (e :: HttpException) -> pure (Left (ollamaHttpExceptionMsg (olBaseUrl o) e))
    Right resp -> do
      let code = statusCode (responseStatus resp)
      if code >= 200 && code <= 299
        then case eitherDecode (responseBody resp) of
          Left e  -> pure (Left (T.pack e))
          Right v -> do
            startIdx <- claimToolCallIds (olCallCounter o) (countToolCalls v)
            pure (decodeResponseFrom startIdx v)
        else pure $ Left $ ollamaErrorText code
          (TE.decodeUtf8With TEE.lenientDecode (BL.toStrict (responseBody resp)))

countToolCalls :: Value -> Int
countToolCalls v = case v of
  Object o -> case KeyMap.lookup (Key.fromString "message") o of
    Just (Object msg) -> case KeyMap.lookup (Key.fromString "tool_calls") msg of
      Just (Array arr) -> V.length arr
      _ -> 0
    _ -> 0
  _ -> 0

claimToolCallIds :: IORef Int -> Int -> IO Int
claimToolCallIds counter n = atomicModifyIORef' counter (\i -> (i + n, i))

listTags :: Manager -> Text -> RequestHeaders -> IO (Either Text [ModelId])
listTags mgr base hdrs = do
  result <- try $ do
    initReq <- parseRequest (T.unpack ("GET " <> tagsUrl base))
    httpLbs initReq { requestHeaders = hdrs } mgr
  case result of
    Left (e :: HttpException) -> pure (Left (ollamaHttpExceptionMsg base e))
    Right resp -> do
      let code = statusCode (responseStatus resp)
      if code >= 200 && code <= 299
        then pure $ case eitherDecode (responseBody resp) of
          Left e  -> Left (T.pack e)
          Right v -> parseTags v
        else pure $ Left $ ollamaErrorText code
          (TE.decodeUtf8With TEE.lenientDecode (BL.toStrict (responseBody resp)))

showSupportsImages :: Manager -> Text -> ModelId -> RequestHeaders -> IO Bool
showSupportsImages mgr base (ModelId model) hdrs = do
  result <- try $ do
    initReq <- parseRequest (T.unpack ("POST " <> stripTrailingSlash base <> "/api/show"))
    httpLbs initReq
      { requestHeaders = hdrs
      , requestBody = RequestBodyLBS (encode (object ["model" .= model]))
      } mgr
  pure $ case result of
    Left (_ :: HttpException) -> False
    Right resp
      | statusCode (responseStatus resp) /= 200 -> False
      | otherwise -> maybe False showHasVision (decode (responseBody resp))

showHasVision :: Value -> Bool
showHasVision v = case parseMaybe (withObject "show" (.: "capabilities")) v of
  Just caps -> ("vision" :: Text) `elem` (caps :: [Text])
  Nothing -> False

parseTags :: Value -> Either Text [ModelId]
parseTags = mapLeft T.pack . parseEither p
  where
    mapLeft f = either (Left . f) Right
    p = withObject "tags" $ \o -> do
      models <- o .:? "models" .!= ([] :: [Value])
      traverse (withObject "model" (\m -> ModelId <$> m .: "name")) models

instance Provider Ollama where
  listModels o = withHeaders o (listTags (olManager o) (olBaseUrl o))
  modelListAsksProvider _ = True
  checkKey o = case olApiKey o of
    Nothing -> pure KeyProvenByList
    Just _ -> withHeaders o $ \hdrs ->
      runKeyCheck (olManager o) (ollamaCloudKeyCheck (olBaseUrl o)) hdrs
  supportsImages o model = withHeaders o (showSupportsImages (olManager o) (olBaseUrl o) model)
  complete o cr =
    withHeaders o (\hdrs -> sendChat o hdrs cr)
  streamComplete o cr k =
    withHeaders o (\hdrs -> sendChatStream o hdrs cr k)

sendChatStream
  :: Ollama -> RequestHeaders -> CompletionRequest
  -> (StreamEvent -> IO Bool)
  -> IO (Either Text StreamOutcome)
sendChatStream o hdrs cr k = do
  result <- try $ do
    initReq <- parseRequest (T.unpack ("POST " <> chatUrl (olBaseUrl o)))
    let req = initReq
          { requestBody     = RequestBodyLBS (encode (encodeStreamRequest cr))
          , requestHeaders  = hdrs
          , responseTimeout  = responseTimeoutMicro ollamaResponseTimeoutMicro
          }
    withResponse req (olManager o) $ \resp -> do
      let code = statusCode (responseStatus resp)
      if code >= 200 && code <= 299
        then fromRight (Left (replyBrokeOffMsg (olBaseUrl o)))
               <$> tryJust bodyFailure (streamBody (responseBody resp))
        else do
          body <- brReadSome (responseBody resp) 4096
          let errTxt = ollamaErrorText code
                (TE.decodeUtf8With TEE.lenientDecode (BL.toStrict body))
          pure (Left errTxt)
  case result of
    Left (e :: HttpException) -> pure (Left (ollamaHttpExceptionMsg (olBaseUrl o) e))
    Right inner -> pure inner
  where
    bodyFailure :: SomeException -> Maybe ()
    bodyFailure e
      | Just (_ :: HttpException) <- fromException e = Just ()
      | Just (_ :: IOException) <- fromException e = Just ()
      | otherwise = Nothing
    streamBody body = go BS.empty initialStreamChunkState
      where
        go buf st' = do
          chunk <- brRead body
          if BS.null chunk
            then
                 do (_, events) <- if BS.null buf then pure (st', []) else processBuffer buf st'
                    mOut <- emitEvents events
                    pure (maybe (Left (replyBrokeOffMsg (olBaseUrl o))) Right mOut)
            else do
              let combined = buf <> chunk
                  ls = BS.split 10 combined
              if BS.null (last ls)
                then do
                  let lines' = filter (not . BS.null) (init ls)
                  mOut <- processLines st' lines'
                  case mOut of
                    Just outcome -> pure (Right outcome)
                    Nothing -> go BS.empty st'
                else do
                  let lines' = filter (not . BS.null) (init ls)
                      partial = last ls
                  mOut <- processLines st' lines'
                  case mOut of
                    Just outcome -> pure (Right outcome)
                    Nothing -> go partial st'
    processLines _ [] = pure Nothing
    processLines st' (l:ls) =
      case eitherDecodeStrict l of
        Left _ -> processLines st' ls
        Right v -> case decodeStreamChunk st' v of
          Left _ -> processLines st' ls
          Right (st'', events) -> do
            mOut <- emitEvents events
            case mOut of
              Just outcome -> pure (Just outcome)
              Nothing -> processLines st'' ls
    emitEvents [] = pure Nothing
    emitEvents (e:es) = do
      continue <- k e
      if not continue
        then pure (Just (StreamOutcome StopEnd (Usage 0 0)))
        else case e of
          StreamDone stop usage -> pure (Just (StreamOutcome stop usage))
          _ -> emitEvents es
    processBuffer buf st' =
      case eitherDecodeStrict buf of
        Left _ -> pure (st', [])
        Right v -> case decodeStreamChunk st' v of
          Left _ -> pure (st', [])
          Right r -> pure r

withHeaders :: Ollama -> (RequestHeaders -> IO r) -> IO r
withHeaders o k = case olApiKey o of
  Nothing  -> k (ollamaHeaders Nothing)
  Just key -> withApiKey key (k . ollamaHeaders . Just)
