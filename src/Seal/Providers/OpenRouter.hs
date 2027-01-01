{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
-- | OpenAI-compatible provider using the @openai@ package's *types* (v2.5.4)
-- with our own HTTP round-trip (mirroring 'Seal.Providers.Anthropic' /
-- 'Ollama'). We do NOT use 'OpenAI.V1.makeMethods' (the servant-client
-- convenience wrapper) — that would unwrap the 'ApiKey' to 'Text' and surface
-- 'servant-client' runtime exceptions. Instead the request is built as a
-- 'OpenAI.V1.Chat.Completions.CreateChatCompletion', @encode@d to JSON, and
-- POSTed with 'Network.HTTP.Client'; the response is @eitherDecode@d as a
-- 'OpenAI.V1.Chat.Completions.ChatCompletionObject'. The API key bytes live
-- only on the @Authorization: Bearer@ header built inside the CPS 'withApiKey'
-- accessor — never returned, never logged.
--
-- This module originally began life as a fixed OpenRouter provider, but the
-- 'OpenRouter' type now serves /any/ OpenAI-compatible
-- @\/v1\/chat\/completions@ endpoint — a self-hosted vLLM, LM Studio,
-- api.openai.com, Ollama Cloud, etc. The only difference between instances is
-- the base URL the caller supplies, which is why 'Seal.Providers.Registry'
-- routes both 'OpenRouterProvider' and 'OpenAICompatibleProvider' through
-- here. Error messages include the base URL so a failure at an Ollama Cloud
-- endpoint is not misattributed to OpenRouter.
--
-- OpenRouter-specific defaults: @https://openrouter.ai/api/v1@,
-- @OPENROUTER_API_KEY@.
--
-- Security: capability-based — no opcode touches the agent-immutable home
-- state dir; this module imports only the openai types, the HTTP client
-- library, and the CPS secret accessor. It never spawns a process, never
-- touches the filesystem directly, and never imports the web-client library
-- whose types it borrows (see AGENTS.md §Security).
module Seal.Providers.OpenRouter
  ( OpenRouter (..)
  , mkOpenRouter
  , mkOpenAICompatible
  , KeyCheckCall (..)
  , withKeyCheck
  , ollamaCloudKeyCheck
  , openRouterKeyCheck
  , runKeyCheck
  , defaultOpenRouterBaseUrl
  , encodeRequest
  , decodeResponse
  , mapFinishReason
  , bearerHeaders
  , sendChatCompletion
  , encodeStreamRequest
  , streamChatCompletion
  , replyBrokeOffText
  , httpErrorText
  , httpTransportErrorText
  , chatCompletionTimeoutMicro
  , decodeModelIds
  , modelAcceptsImages
  ) where

import Control.Exception (IOException, SomeException, fromException, try, tryJust)
import Control.Monad (foldM)
import Data.Aeson (Value, Value (Null, Object), decode, eitherDecode, encode, object, toJSON, withObject, (.:), (.=))
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Aeson.Types (parseMaybe)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Base64 qualified as B64
import Data.ByteString.Lazy qualified as BL
import Data.Either (fromRight)
import Data.Maybe (fromMaybe, isJust)
import Data.String (fromString)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error qualified as TEE
import Data.Vector qualified as V
import Network.HTTP.Client
  ( HttpException (..), Manager, Request, RequestBody (RequestBodyLBS), Response
  , brConsume, brRead, brReadSome, httpLbs, httpNoBody, method, parseRequest, requestBody, requestHeaders
  , responseBody, responseHeaders, responseStatus, responseTimeout, responseTimeoutMicro
  , withResponse, HttpExceptionContent (..) )
import Network.HTTP.Types (Method, hContentType, methodGet, methodPost, statusCode)
import Network.HTTP.Types.Header (RequestHeaders)

import qualified OpenAI.V1.Chat.Completions as Chat
import qualified OpenAI.V1.Models as OAM
import qualified OpenAI.V1.Tool as OAT
import qualified OpenAI.V1.ToolCall as OATC
import qualified OpenAI.V1.Usage as UAU

import Seal.Core.Types (ModelId (ModelId), OpName (OpName), ToolCallId (ToolCallId))
import Seal.Providers.Class
  ( CompletionRequest (crMaxTokens, crMessages, crModel, crSystem, crToolChoice, crTools)
  , CompletionResponse (CompletionResponse)
  , AttachmentPart (PartImage, PartText)
  , ContentBlock (CbAttachment, CbText, CbToolResult, CbToolUse)
  , attachmentPart
  , Message
  , pattern Message
  ,   KeyCheck (..)
  , Provider (checkKey, complete, listModels, modelListAsksProvider, replaysThinking, streamComplete, supportsImages)
  , Role (Assistant, User)
  , StopReason (StopEnd)
  , StreamEvent (..)
  , StreamOutcome (StreamOutcome)
  , ToolChoice (ToolAuto, ToolNone)
  , ToolDefinition (ToolDefinition)
  , ToolResultPart (TrpText)
  , Usage (Usage, uInput, uOutput)
  )
import Seal.Providers.OpenAIStream
  ( decodeChunk, feedSse, finishChunks, finishSse, initialChunkState, initialSseState
  , mapFinishReason, replyComplete, replyDone )
import Seal.Security.Secrets (ApiKey, withApiKey)

-- Provider type -------------------------------------------------------------

-- | Strict fields; 'Text' not 'String'. The 'Manager' is shared with the
-- caller (mirrors 'Seal.Providers.Ollama.olManager' /
-- 'Seal.Providers.Anthropic.anManager') so the TLS context isn't rebuilt per
-- call.
data OpenRouter = OpenRouter
  { orApiKey       :: !(Maybe ApiKey)
  , orBaseUrl      :: !Text
  , orDefaultModel :: !ModelId
  , orManager      :: !Manager
  , orKeyCheck     :: !(Maybe KeyCheckCall)
    -- ^ For an endpoint whose model list answers without a key: the call
    -- that needs the key. 'Nothing' when the model list needs the key.
  }

-- | A request that needs the key, spends no tokens, and whose body is
-- thrown away.
data KeyCheckCall = KeyCheckCall
  { _keyCheck_method :: !Method
  , _keyCheck_url    :: !Text
  }
  deriving stock (Eq, Show)

-- | Check the key with this call (see 'checkKey').
withKeyCheck :: KeyCheckCall -> OpenRouter -> OpenRouter
withKeyCheck call prov = prov { orKeyCheck = Just call }

-- | Ollama Cloud lists its models to anyone. @POST /api/me@ needs the key:
-- it lives at the host root, beside the @/v1@ the client talks to.
ollamaCloudKeyCheck :: Text -> KeyCheckCall
ollamaCloudKeyCheck base = KeyCheckCall
  { _keyCheck_method = methodPost
  , _keyCheck_url = root <> "/api/me"
  }
  where
    trimmed = trimTrailingSlash base
    root = fromMaybe trimmed (T.stripSuffix "/v1" trimmed)

-- | OpenRouter lists its models to anyone. @GET {base}/key@ describes the key
-- and needs it.
openRouterKeyCheck :: Text -> KeyCheckCall
openRouterKeyCheck base = KeyCheckCall
  { _keyCheck_method = methodGet
  , _keyCheck_url = trimTrailingSlash base <> "/key"
  }

-- | Build an 'OpenRouter' with an externally-owned 'Manager' and an optional
-- API key ('Nothing' => 'complete' returns an actionable error without
-- touching the network).
mkOpenRouter :: Manager -> Maybe ApiKey -> Text -> ModelId -> OpenRouter
mkOpenRouter mgr key base model = OpenRouter
  { orApiKey = key
  , orBaseUrl = base
  , orDefaultModel = model
  , orManager = mgr
  , orKeyCheck = Nothing
  }

-- | Build a client for /any/ OpenAI-compatible @\/v1\/chat\/completions@
-- endpoint. This is the same value 'mkOpenRouter' builds: OpenRouter is one
-- instance of the protocol, and so is a self-hosted vLLM, an LM Studio, or
-- api.openai.com. The only difference between them is the base URL the caller
-- supplies, which is why 'Seal.Providers.Registry' routes both
-- 'OpenRouterProvider' and 'OpenAICompatibleProvider' through here.
--
-- The key is still required ('Nothing' returns an actionable error instead of
-- calling out with no credential), which keeps the fail-closed behaviour of
-- 'mkOpenRouter'.
mkOpenAICompatible :: Manager -> Maybe ApiKey -> Text -> ModelId -> OpenRouter
mkOpenAICompatible = mkOpenRouter

-- | Default base URL for OpenRouter (OpenAI-compatible endpoint).
defaultOpenRouterBaseUrl :: Text
defaultOpenRouterBaseUrl = "https://openrouter.ai/api/v1"

-- Pure request mapping ------------------------------------------------------

-- | Build the OpenAI-compatible chat-completion request from our shape. The
-- system prompt becomes a leading 'Chat.System' message; 'CbThinking' blocks
-- are dropped (no OpenAI equivalent); 'CbToolUse' becomes the assistant's
-- @tool_calls@; 'CbToolResult' becomes a 'Chat.Tool' role message carrying
-- the matching @tool_call_id@.
encodeRequest :: CompletionRequest -> Chat.CreateChatCompletion
encodeRequest cr = Chat._CreateChatCompletion
  { Chat.messages = V.fromList (systemMsgs <> concatMap msgOpenAi (crMessages cr))
  , Chat.model = OAM.Model (modelIdText (crModel cr))
  , Chat.max_completion_tokens = Just (fromIntegral (crMaxTokens cr))
  , Chat.tools = toolsVec
  , Chat.tool_choice = tc
  }
  where
    systemMsgs = case crSystem cr of
      Nothing -> []
      Just s  -> [ Chat.System { Chat.content = V.singleton (txt s), Chat.name = Nothing } ]
    toolsVec = case crTools cr of
      []  -> Nothing
      ts  -> Just (V.fromList (map toolDef ts))
    tc = case crToolChoice cr of
      ToolAuto  -> Just OAT.ToolChoiceAuto
      ToolNone  -> Just OAT.ToolChoiceNone

    toolDef (ToolDefinition (OpName n) d sch) =
      OAT.Tool_Function
        ( OAT.Function
            { OAT.description = Just d
            , OAT.name = n
            , OAT.parameters = Just sch
            , OAT.strict = Nothing
            }
        )

-- | Map a single Seal 'Message' to one or more OpenAI messages. A Seal
-- assistant message that mixes text + tool calls + tool results splits into a
-- single 'Chat.Assistant' message (text + tool_calls) plus one 'Chat.Tool'
-- message per 'CbToolResult'. (OpenAI has no per-tool-result container; each
-- result is its own @tool@-role message keyed by @tool_call_id@.)
msgOpenAi :: Message -> [Chat.Message (V.Vector Chat.Content)]
msgOpenAi (Message role blocks) =
  let attachContents = [ attachmentContent (attachmentPart ref d) | CbAttachment ref d <- blocks ]
      textContents   = [ txt t     | CbText t <- blocks ]
      toolCallVec    = [ mkToolCall i n inp
                       | CbToolUse (ToolCallId i) (OpName n) inp <- blocks ]
      toolResultMsgs = [ Chat.Tool
                          { Chat.content = V.singleton (txt (joinParts parts))
                          , Chat.tool_call_id = i
                          }
                       | CbToolResult (ToolCallId i) parts _ <- blocks ]
      userContents = attachContents <> textContents
  in case role of
       -- A user message carrying tool results: the @tool@ messages first,
       -- right after the assistant's tool calls (OpenAI refuses anything in
       -- between), then the user's own content, left out when there is none
       -- (an empty user message is refused too).
       User -> toolResultMsgs
         <> [ Chat.User { Chat.content = V.fromList userContents, Chat.name = Nothing }
            | not (null userContents) || null toolResultMsgs ]
       Assistant -> Chat.Assistant
          { Chat.assistant_content =
              if null textContents then Nothing else Just (V.fromList textContents)
          , Chat.tool_calls =
              if null toolCallVec then Nothing else Just (V.fromList toolCallVec)
          , Chat.refusal = Nothing
          , Chat.name = Nothing
          , Chat.assistant_audio = Nothing
          } : toolResultMsgs
  where
    mkToolCall i n inp =
      OATC.ToolCall_Function
        { OATC.id = i
        , OATC.function = OATC.Function
            { OATC.name = n
            , OATC.arguments = TE.decodeUtf8 (BL.toStrict (encode inp))
            }
        }
    -- An image becomes an @image_url@ part carrying a data URL; a file (or
    -- an image whose bytes are not loaded) becomes its text note.
    attachmentContent = \case
      PartImage mediaType bytes ->
        Chat.Image_URL
          { Chat.image_url = Chat.ImageURL
              ("data:" <> mediaType <> ";base64," <> TE.decodeLatin1 (B64.encode bytes))
              Nothing
          }
      PartText t -> txt t
    joinParts []     = ""
    joinParts (p:ps) = T.intercalate "\n" (map partText (p:ps))
    partText (TrpText t) = t

-- Pure response mapping -----------------------------------------------------

-- | Decode an OpenAI 'Chat.ChatCompletionObject' into our
-- 'CompletionResponse'. An empty @choices@ array is a graceful 'Left' (some
-- upstream error conditions return no choices). The first choice is taken;
-- its @message@ is an 'Chat.Assistant' carrying optional text + tool calls. The
-- @endpoint@ label is included in error messages so a non-OpenRouter
-- OpenAI-compatible instance (e.g. an Ollama Cloud endpoint) is not
-- misattributed. Tool-call ids are taken verbatim from the upstream (it
-- returns ids); the JSON-encoded @arguments@ text is parsed back to a 'Value'.
decodeResponse :: Text -> Chat.ChatCompletionObject -> Either Text CompletionResponse
decodeResponse endpoint obj =
  case V.toList (Chat.choices obj) of
    []     -> Left ("the endpoint " <> endpoint <> " returned no choices")
    (c:_)  ->
      let stop  = mapFinishReason (Chat.finish_reason c)
          blkss = assistantBlocks (Chat.message c)
          u     = Chat.usage obj
          usage = Usage
            { uInput  = fromIntegral (UAU.prompt_tokens u)
            , uOutput = fromIntegral (UAU.completion_tokens u)
            }
      in Right (CompletionResponse blkss stop usage)

-- | Extract our 'ContentBlock's from an OpenAI assistant message: the text
-- body becomes 'CbText' and each tool call becomes a 'CbToolUse' with the
-- upstream id + name, and the JSON-encoded @arguments@ parsed back to a
-- 'Value' (OpenRouter emits arguments as a JSON object encoded as a 'Text';
-- if it ever fails to parse, we fall back to a placeholder 'Value' so the
-- transcript still records the call).
assistantBlocks :: Chat.Message Text -> [ContentBlock]
assistantBlocks msg = case msg of
  Chat.Assistant mText _ _ _ mCalls ->
    let txts  = maybe [] (\t -> [CbText t]) mText
        calls = maybe [] (map toolCallBlock . V.toList) mCalls
    in txts <> calls
  _ -> []
  where
    toolCallBlock tc =
      let OATC.Function n args = OATC.function tc
          parsed = case eitherDecode (BL.fromStrict (TE.encodeUtf8 args)) :: Either String Value of
            Right v  -> v
            Left _e  -> Null
      in CbToolUse (ToolCallId (OATC.id tc)) (OpName n) parsed

-- Headers --------------------------------------------------------------------

-- | The headers for an OpenAI-compatible chat-completion POST. The API key
-- bytes (@bytes@) live only here, inside the 'withApiKey' continuation.
-- OpenRouter recommends @HTTP-Referer@ / @X-Title@ for app attribution;
-- neither carries a secret.
bearerHeaders :: ByteString -> RequestHeaders
bearerHeaders bytes =
  [ ("content-type", "application/json")
  , ("authorization", "Bearer " <> bytes)
  , ("HTTP-Referer", "https://github.com/seal-harness")
  , ("X-Title", "seal-harness")
  ]

-- HTTP round-trip ------------------------------------------------------------

-- | Response timeout for chat-completion requests, in microseconds. The
-- @newTlsManager@ default is too short for non-streaming requests to remote
-- cloud models with a large context (49k+ input tokens): the model can take
-- 74+ seconds to generate the full response before returning it in one shot.
-- A 5-minute timeout gives generous headroom, matching the Ollama provider's
-- 'ollamaResponseTimeoutMicro'. This is a per-request override (the manager's
-- default is not changed, so other HTTP clients in the process keep their own
-- timeouts).
chatCompletionTimeoutMicro :: Int
chatCompletionTimeoutMicro = 300_000_000  -- 5 minutes

-- | Render an 'HttpException' (transport-level failure) as a user-facing
-- error message naming @baseUrl@. A 'ResponseTimeout' gets a distinct
-- message so the user knows the endpoint is reachable but the model was too
-- slow — not that the endpoint is down. Other transport errors use the
-- generic wording.
httpTransportErrorText :: Text -> HttpException -> Text
httpTransportErrorText baseUrl = \case
  HttpExceptionRequest _ ResponseTimeout ->
    "request to " <> baseUrl <> " timed out after "
      <> T.pack (show (chatCompletionTimeoutMicro `div` 1_000_000))
      <> "s — the model likely took too long to respond (large context or \
        \a slow cloud model). Try reducing the conversation context, \
        \switching to a faster model, or send \"continue\" to retry."
  _ -> "HTTP request to " <> baseUrl
        <> " failed (connection or transport error)"

-- | POST @<baseUrl>/chat/completions@ with the given headers + request body,
-- then decode the response. Non-2xx -> 'httpErrorText'; a transport error
-- (connection / TLS) -> a 'Left' string naming @baseUrl@ so the operator can
-- see which endpoint is unreachable (this function serves all
-- OpenAI-compatible providers, not just OpenRouter). The body carries no
-- secret. The @baseUrl@ is the configured one ('orBaseUrl'), so a
-- custom/proxy endpoint is honored.
sendChatCompletion
  :: Manager -> Text -> RequestHeaders -> Chat.CreateChatCompletion
  -> IO (Either Text CompletionResponse)
sendChatCompletion mgr baseUrl hdrs req = do
  initReq <- parseRequest (T.unpack ("POST " <> baseUrl <> "/chat/completions"))
  let httpReq = initReq
        { requestBody = RequestBodyLBS (encode req)
        , requestHeaders = hdrs
        , responseTimeout = responseTimeoutMicro chatCompletionTimeoutMicro
        }
  result <- try (httpLbs httpReq mgr) :: IO (Either HttpException (Response BL.ByteString))
  case result of
    Left e ->
      pure (Left (httpTransportErrorText baseUrl e))
    Right resp ->
      let code = statusCode (responseStatus resp)
      in if code >= 200 && code <= 299
           then case eitherDecode (responseBody resp) of
                  Left e    -> pure (Left (T.pack e))
                  Right obj -> pure (decodeResponse baseUrl obj)
           else pure (Left (httpErrorText code
                             (TE.decodeUtf8With TEE.lenientDecode
                               (BL.toStrict (responseBody resp)))))

-- | Like 'encodeRequest', but asking for the reply as server-sent events,
-- with the usage in a last chunk (@stream_options.include_usage@; a provider
-- that does not send it leaves the usage at zero).
encodeStreamRequest :: CompletionRequest -> Value
encodeStreamRequest cr = case toJSON (encodeRequest cr) of
  Object o -> Object
    ( KeyMap.insert "stream" (toJSON True)
    . KeyMap.insert "stream_options" (object ["include_usage" .= True])
    $ o )
  other -> other

-- | The error for a reply that started and then stopped before it said it
-- was finished. It names the endpoint, and on purpose none of the words
-- that mark a connection failure: the provider was reached, and retrying
-- would send the person's text again on top of what they already saw.
replyBrokeOffText :: Text -> Text
replyBrokeOffText baseUrl =
  "the reply from " <> baseUrl <> " broke off before it finished"

-- | POST @<baseUrl>/chat/completions@ asking for a streamed reply, and hand
-- each 'StreamEvent' to @k@ as it is read ('False' from @k@ ends the reply
-- early, as a clean stop). A server-sent-events body is read event by event;
-- a server that ignores @stream@ and answers with one JSON completion is
-- read whole. Once a 2xx answer has started, losing the connection, or a
-- body that ends before the reply says it is finished, is
-- 'replyBrokeOffText' — not a connection failure.
streamChatCompletion
  :: Manager -> Text -> RequestHeaders -> CompletionRequest
  -> (StreamEvent -> IO Bool) -> IO (Either Text StreamOutcome)
streamChatCompletion mgr baseUrl hdrs cr k = do
  result <- try $ do
    initReq <- parseRequest (T.unpack ("POST " <> baseUrl <> "/chat/completions"))
    let httpReq = initReq
          { requestBody = RequestBodyLBS (encode (encodeStreamRequest cr))
          , requestHeaders = hdrs
          , responseTimeout = responseTimeoutMicro chatCompletionTimeoutMicro
          }
    withResponse httpReq mgr $ \resp ->
      let code = statusCode (responseStatus resp)
          body = responseBody resp
      in if code < 200 || code > 299
           then do
             raw <- brReadSome body 4096
             pure (Left (httpErrorText code
                     (TE.decodeUtf8With TEE.lenientDecode (BL.toStrict raw))))
           else do
             read' <- tryJust bodyFailure
               (if isEventStream resp then readEvents body else readWhole body)
             pure (fromRight (Left (replyBrokeOffText baseUrl)) read')
  pure (either (Left . httpTransportErrorText baseUrl) id result)
  where
    isEventStream resp =
      maybe False (BS.isPrefixOf "text/event-stream") (lookup hContentType (responseHeaders resp))

    readEvents body = go initialSseState initialChunkState
      where
        go sse st = do
          bytes <- brRead body
          if BS.null bytes
            then finish st (finishSse sse) >>= \case
              Step (Right st') | replyComplete st' -> close st'
              Step (Right _) -> pure (Left (replyBrokeOffText baseUrl))
              Step (Left e) -> pure (Left e)
              Ended outcome -> pure outcome
            else do
              let (sse', payloads) = feedSse sse bytes
              finish st payloads >>= \case
                Step (Right st') | replyDone st' -> close st'
                Step (Right st') -> go sse' st'
                Step (Left e) -> pure (Left e)
                Ended outcome -> pure outcome
        finish st = foldM step (Step (Right st))
        step (Step (Right st)) payload = case decodeChunk st payload of
          Left e -> pure (Step (Left e))
          Right (st', events) -> emit events >>= \case
            True -> pure (Step (Right st'))
            False -> pure (Ended (Right (StreamOutcome StopEnd (Usage 0 0))))
        step other _ = pure other
        close st = emitFinal (finishChunks st)

    readWhole body = do
      raw <- BL.fromChunks <$> brConsume body
      case eitherDecode raw of
        Left e -> pure (Left (T.pack e))
        Right obj -> case decodeResponse baseUrl obj of
          Left e -> pure (Left e)
          Right (CompletionResponse blocks stop usage) -> do
            _ <- emit (concatMap blockEvents blocks)
            emitFinal [StreamDone stop usage]

    -- True while the consumer wants more.
    emit [] = pure True
    emit (e : es) = k e >>= \more -> if more then emit es else pure False

    emitFinal events = do
      _ <- emit events
      pure (Right (case [ StreamOutcome s u | StreamDone s u <- events ] of
        (o : _) -> o
        [] -> StreamOutcome StopEnd (Usage 0 0)))

    blockEvents = \case
      CbText t | not (T.null t) -> [StreamTextChunk t]
      CbToolUse i n v -> [StreamToolStart i n, StreamToolEnd i n v]
      _ -> []

    -- Losing the connection while the body is read. Asynchronous exceptions
    -- (a stop, a timeout) are not caught.
    bodyFailure :: SomeException -> Maybe ()
    bodyFailure e
      | Just (_ :: HttpException) <- fromException e = Just ()
      | Just (_ :: IOException) <- fromException e = Just ()
      | otherwise = Nothing

-- | How far reading a streamed body got: still going, or ended early.
data ReadStep st
  = Step !(Either Text st)
  | Ended !(Either Text StreamOutcome)

-- | Render a non-2xx response into a user-facing message. 429 (rate limit)
-- and 401 (auth) get friendlier, actionable hints; other codes keep the full
-- response body (the body carries no secret).
httpErrorText :: Int -> Text -> Text
httpErrorText 429 _ =
  "the provider is rate limiting this credential (HTTP 429) — wait a moment \
  \and retry, or switch models with /model use."
httpErrorText 401 _ =
  "the endpoint rejected the API key (HTTP 401) — re-enter it with \
  \/provider remove and /provider add for this provider."
httpErrorText code body =
  -- Capped: an endpoint that answers with an HTML error page should not paste
  -- the whole page into a CLI line or a wizard hint.
  "the provider returned HTTP " <> T.pack (show code) <> ": " <> T.take 300 body

-- Provider instance ---------------------------------------------------------

instance Provider OpenRouter where
  -- The endpoint's live catalogue. Real, not a static guess: for a generic
  -- OpenAI-compatible endpoint "is this URL right?" is answered here, and
  -- OpenRouter's own catalogue changes over time. With no credential the call
  -- is skipped and the configured default is returned, so a keyless caller
  -- still gets an answer without touching the network.
  listModels prov = case orApiKey prov of
    Nothing -> pure (Right [orDefaultModel prov])
    Just key ->
      withApiKey key $ \bytes ->
        listModelsHttp (orManager prov) (orBaseUrl prov) (bearerHeaders bytes)

  -- Without a key the list is the built-in default, so nothing was asked.
  modelListAsksProvider prov = isJust (orApiKey prov)

  checkKey prov = case (orKeyCheck prov, orApiKey prov) of
    (Nothing, _) -> pure KeyProvenByList
    (Just _, Nothing) -> pure KeyNotChecked
    (Just call, Just key) ->
      withApiKey key $ \bytes -> runKeyCheck (orManager prov) call (bearerHeaders bytes)

  -- Read from the endpoint's model list when it says (OpenRouter lists each
  -- model's input modalities). An endpoint that does not say is tried: the
  -- image goes out, and a refusal comes back as the endpoint's own error.
  supportsImages prov model = case orApiKey prov of
    Nothing -> pure True
    Just key ->
      withApiKey key $ \bytes -> do
        r <- modelListBody (orManager prov) (orBaseUrl prov) (bearerHeaders bytes)
        pure (either (const True) (fromMaybe True . modelAcceptsImages model) r)

  complete prov cr = case orApiKey prov of
    Nothing -> pure (Left (needsKeyText prov))
    Just key ->
      withApiKey key $ \bytes ->
        sendChatCompletion (orManager prov) (orBaseUrl prov) (bearerHeaders bytes) (encodeRequest cr)

  -- 'msgOpenAi' drops 'CbThinking' blocks (no OpenAI equivalent), so the
  -- estimator must not count them for this encoder.
  replaysThinking _ = False

  -- The reply is asked for as a stream, so a person sees it grow while it
  -- is written (the same as with Ollama).
  streamComplete prov cr k = case orApiKey prov of
    Nothing -> pure (Left (needsKeyText prov))
    Just key ->
      withApiKey key $ \bytes ->
        streamChatCompletion (orManager prov) (orBaseUrl prov) (bearerHeaders bytes) cr k

-- | The error for a provider with no API key: nothing is sent.
needsKeyText :: OpenRouter -> Text
needsKeyText prov =
  "the endpoint " <> orBaseUrl prov <> " needs an API key \x2014 run /vault setup then /provider add"

-- | Make the key check. The body is never read into anything kept: only the
-- status decides. A refusal (401/403) is the key's fault; anything else
-- (no answer, an unknown path, a rate limit) leaves the key unchecked.
runKeyCheck :: Manager -> KeyCheckCall -> RequestHeaders -> IO KeyCheck
runKeyCheck mgr call hdrs = do
  built <- try (parseRequest (T.unpack (_keyCheck_url call)))
    :: IO (Either HttpException Request)
  case built of
    Left _ -> pure KeyNotChecked
    Right initReq -> do
      let httpReq = initReq
            { method = _keyCheck_method call
            , requestHeaders = hdrs
            , responseTimeout = responseTimeoutMicro keyCheckTimeoutMicro
            }
      result <- try (httpNoBody httpReq mgr)
        :: IO (Either HttpException (Response ()))
      pure $ case result of
        Left _ -> KeyNotChecked
        Right resp -> case statusCode (responseStatus resp) of
          code | code >= 200 && code <= 299 -> KeyAccepted
               | code == 401 || code == 403 -> KeyRejected (httpErrorText 401 "")
               | otherwise -> KeyNotChecked

-- | The key check is one small request; ten seconds is generous.
keyCheckTimeoutMicro :: Int
keyCheckTimeoutMicro = 10_000_000

-- | @GET {base}\/models@ — the OpenAI-compatible model-list endpoint.
listModelsHttp :: Manager -> Text -> RequestHeaders -> IO (Either Text [ModelId])
listModelsHttp mgr baseUrl hdrs = (>>= decodeModelIds) <$> modelListBody mgr baseUrl hdrs

-- | The raw body of @GET {base}\/models@, or an error sentence.
modelListBody :: Manager -> Text -> RequestHeaders -> IO (Either Text BL.ByteString)
modelListBody mgr baseUrl hdrs = do
  initReq <- parseRequest (T.unpack (trimTrailingSlash baseUrl <> "/models"))
  let httpReq = initReq { requestHeaders = hdrs }
  result <- try (httpLbs httpReq mgr)
    :: IO (Either HttpException (Response BL.ByteString))
  case result of
    Left _e ->
      pure (Left "the provider's model-list request failed (connection or transport error)")
    Right resp ->
      let code = statusCode (responseStatus resp)
      in if code >= 200 && code <= 299
           then pure (Right (responseBody resp))
           else pure (Left (httpErrorText code
                             (TE.decodeUtf8With TEE.lenientDecode
                               (BL.toStrict (responseBody resp)))))

trimTrailingSlash :: Text -> Text
trimTrailingSlash = T.dropWhileEnd (== '/')

-- | Decode the OpenAI-compatible model list: @{"data":[{"id":"…"}]}@.
decodeModelIds :: BL.ByteString -> Either Text [ModelId]
decodeModelIds body = case eitherDecode body of
  Left err -> Left ("could not read the model list: " <> T.pack err)
  Right value -> case parseMaybe (withObject "model list" (.: "data")) value of
    Nothing -> Left "the endpoint returned no model list"
    Just entries -> maybe (Left "the endpoint's model list has entries without an id")
                           Right
                           (traverse entryId (entries :: [Value]))
  where
    entryId v = ModelId <$> parseMaybe (withObject "model" (.: "id")) v

-- | Whether the model list says this model takes image input: @Just@ from
-- its @architecture.input_modalities@, @Nothing@ when the list does not say.
modelAcceptsImages :: ModelId -> BL.ByteString -> Maybe Bool
modelAcceptsImages (ModelId model) body = do
  value <- decode body
  entries <- parseMaybe (withObject "model list" (.: "data")) value :: Maybe [Value]
  case [ e | e <- entries, parseMaybe (withObject "model" (.: "id")) e == Just model ] of
    (entry : _) -> elem ("image" :: Text) <$> (parseMaybe
      (withObject "model" (\o -> o .: "architecture" >>= withObject "architecture" (.: "input_modalities")))
      entry :: Maybe [Text])
    [] -> Nothing

-- Helpers --------------------------------------------------------------------

modelIdText :: ModelId -> Text
modelIdText (ModelId t) = t

-- | Build a text 'Chat.Content' from a 'Text'. The 'Content' type exports no
-- (public) constructors, so we go through its 'IsString' instance.
txt :: Text -> Chat.Content
txt = fromString . T.unpack
