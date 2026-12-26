{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
-- | WU-C — real tests for the OpenRouter provider. Exercises the pure
-- request/response mapping + the no-key branch + the static listModels +
-- the bearer header builder, WITHOUT a network round-trip. A live
-- @\/api\/v1\/chat\/completions@ round-trip would need a real key + endpoint;
-- that is out of scope here (guard with 'pendingWith' if added later).
module Seal.Providers.OpenRouterSpec (spec) where

import Data.Aeson
  ( Value (Array, Object, String), encode, eitherDecode, object, (.=) )
import Data.Aeson.Key (fromString)
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString (ByteString)
import Data.Either (isLeft)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector qualified as V
import Network.HTTP.Client.TLS (newTlsManager)
import Network.HTTP.Client qualified as HC
import Network.HTTP.Types (status200, status401, status404)
import Network.Wai (pathInfo, requestHeaders, responseLBS)
import Network.Wai qualified as Wai
import Network.Wai.Handler.Warp (testWithApplication)
import Network.HTTP.Client
  ( HttpException (..), HttpExceptionContent (..)
  , parseRequest )
import Control.Exception (toException)
import Network.HTTP.Types.Header (hAuthorization, hContentType, RequestHeaders)
import Test.Hspec

import qualified OpenAI.V1.Chat.Completions as Chat (ChatCompletionObject)

import Seal.Attachment (AttachmentKind (..), AttachmentRef (..), mkUploadName)
import Seal.Core.Types (ModelId (ModelId), OpName (OpName), ToolCallId (ToolCallId))
import Seal.Providers.Class
  ( CompletionRequest (..), CompletionResponse (..), ContentBlock (..), ImageData (..), noImageData
  , KeyCheck (..), pattern Message, Provider (..), Role (..), StopReason (..), ToolChoice (..)
  , ToolResultPart (..), Usage (..), textMsg )
import Seal.Providers.OpenRouter
  ( bearerHeaders, decodeModelIds, decodeResponse, encodeRequest, modelAcceptsImages
  , mapFinishReason, mkOpenRouter, defaultOpenRouterBaseUrl
  , sendChatCompletion, httpTransportErrorText, chatCompletionTimeoutMicro
  , ollamaCloudKeyCheck, openRouterKeyCheck, withKeyCheck )
import Seal.Security.Secrets (mkApiKey)

-- | A minimal request: one user text message, no tools, ToolAuto, 256 tokens.
minimalReq :: CompletionRequest
minimalReq = CompletionRequest
  { crModel = ModelId "deepseek/deepseek-v4.1-flash-1017"
  , crSystem = Nothing
  , crMessages = [textMsg User "hello"]
  , crTools = []
  , crToolChoice = ToolAuto
  , crMaxTokens = 256
  }

-- ── JSON traversal helpers (for inspecting the encoded request) ──────────────

-- | Encode a request and decode the JSON back to an Aeson object.
reqObject :: CompletionRequest -> KM.KeyMap Value
reqObject cr =
  case eitherDecode (encode (encodeRequest cr)) :: Either String Value of
    Right (Object o) -> o
    other            -> error ("reqObject: not an object: " <> show other)

-- | Look up a string field.
strAt :: Text -> KM.KeyMap Value -> Maybe Text
strAt k o = case KM.lookup (fromString (T.unpack k)) o of
  Just (String s) -> Just s
  _               -> Nothing

-- | Look up an array field.
arrAt :: Text -> KM.KeyMap Value -> Maybe [Value]
arrAt k o = case KM.lookup (fromString (T.unpack k)) o of
  Just (Array a) -> Just (V.toList a)
  _              -> Nothing

-- | The role string of a message Value (Nothing if not an object).
roleOf :: Value -> Maybe Text
roleOf (Object mo) = case KM.lookup (fromString "role") mo of
  Just (String s) -> Just s
  _               -> Nothing
roleOf _ = Nothing

-- ── Response fixtures ──────────────────────────────────────────────────────

-- | The JSON 'Value' for a @ChatCompletionObject@ the way OpenRouter emits it.
-- @mContent@ drives the assistant message's @content@ (Nothing => null); @finishReason@
-- drives the single choice's @finish_reason@; @mToolCalls@, when present, adds a
-- @tool_calls@ array to the assistant message.
chatObj :: Maybe Text -> Text -> Maybe [Value] -> Value
chatObj mContent finishReason mToolCalls = object
  [ "id" .= ("chatcmpl-1" :: Text)
  , "object" .= ("chat.completion" :: Text)
  , "created" .= (0 :: Int)
  , "model" .= ("deepseek/deepseek-v4.1-flash-1017" :: Text)
  , "choices" .=
      [ object
          [ "finish_reason" .= finishReason
          , "index" .= (0 :: Int)
          , "message" .= object
              ( [ "role" .= ("assistant" :: Text)
                , "content" .= mContent
                ]
              <> [ "tool_calls" .= tcArray | Just tcArray <- [mToolCalls] ]
              )
          ]
      ]
  , "usage" .= object
      [ "prompt_tokens" .= (10 :: Int)
      , "completion_tokens" .= (5 :: Int)
      , "total_tokens" .= (15 :: Int)
      ]
  ]

-- | Decode a JSON 'Value' as a 'Chat.ChatCompletionObject' and run
-- 'decodeResponse'. Fails the test (Left) if the JSON doesn't parse.
-- The endpoint label is the OpenRouter default (the tests that check for
-- generic error messages pass their own — see "decodeResponse (empty choices)").
decodeFromJson :: Text -> Value -> Either Text CompletionResponse
decodeFromJson endpoint v =
  case eitherDecode (encode v) :: Either String Chat.ChatCompletionObject of
    Left e  -> Left ("decode: " <> T.pack e)
    Right o -> decodeResponse endpoint o

-- ── Spec ────────────────────────────────────────────────────────────────────


-- | An attached image and an attached file, as the transcript records them.
imageRef, fileRef :: AttachmentRef
imageRef = AttachmentRef "att_img" "cat.png"
  (either (error . T.unpack) id (mkUploadName "abc-cat.png")) KindImage "image/png" 3 "abc" Nothing
fileRef = AttachmentRef "att_file" "notes.pdf"
  (either (error . T.unpack) id (mkUploadName "abc-notes.pdf")) KindFile "application/pdf" 9 "abc" Nothing

spec :: Spec
spec = describe "Seal.Providers.OpenRouter — WU-C" $ do
  it "reads image support from the model list when it says, and only then" $ do
    let body = encode (object ["data" .=
          [ object ["id" .= ("a/vision" :: Text), "architecture" .= object ["input_modalities" .= (["text", "image"] :: [Text])]]
          , object ["id" .= ("a/text" :: Text), "architecture" .= object ["input_modalities" .= (["text"] :: [Text])]]
          , object ["id" .= ("a/plain" :: Text)] ]])
    modelAcceptsImages (ModelId "a/vision") body `shouldBe` Just True
    modelAcceptsImages (ModelId "a/text") body `shouldBe` Just False
    modelAcceptsImages (ModelId "a/plain") body `shouldBe` Nothing
    modelAcceptsImages (ModelId "a/missing") body `shouldBe` Nothing

  it "sends an attached image as an image_url data URL and a file as text" $ do
    let cr = minimalReq
          { crMessages = [ Message User
              [ CbAttachment imageRef (ImageData (Just "PNG"))
              , CbAttachment fileRef noImageData
              , CbText "look" ] ] }
        encoded = T.pack (show (encode (encodeRequest cr)))
    encoded `shouldSatisfy` T.isInfixOf "data:image/png;base64,UE5H"
    encoded `shouldSatisfy` T.isInfixOf "image_url"
    encoded `shouldSatisfy` T.isInfixOf "uploads/abc-notes.pdf"


  describe "encodeRequest" $ do
    it "sets model + tool_choice and emits a user message" $ do
      let o = reqObject minimalReq
      strAt "model" o `shouldBe` Just "deepseek/deepseek-v4.1-flash-1017"
      strAt "tool_choice" o `shouldBe` Just "auto"
      case arrAt "messages" o of
        Just [msg] -> roleOf msg `shouldBe` Just "user"
        other      -> expectationFailure ("messages: " <> show other)

    it "emits a leading System message when crSystem is present" $ do
      let cr = minimalReq { crSystem = Just "you are concise" }
          o  = reqObject cr
      case arrAt "messages" o of
        Just (firstMsg : _) -> roleOf firstMsg `shouldBe` Just "system"
        other               -> expectationFailure ("messages: " <> show other)

    it "emits a tool-role message for each CbToolResult, keyed by tool_call_id" $ do
      let cr = minimalReq
            { crMessages = [ Message Assistant
                               [ CbToolUse (ToolCallId "call_1") (OpName "search") (object [])
                               , CbToolResult (ToolCallId "call_1") [TrpText "found it"] False
                               ]
                            ]
            }
          o = reqObject cr
      case arrAt "messages" o of
        Just msgs ->
          case [ m | m <- msgs, roleOf m == Just "tool" ] of
            (Object mo : _) ->
              case KM.lookup (fromString "tool_call_id") mo of
                Just (String "call_1") -> pure ()
                other                 -> expectationFailure ("tool_call_id: " <> show other)
            _ -> expectationFailure "no tool-role message emitted (or not an object)"
        Nothing -> expectationFailure "messages missing"

    -- OpenAI refuses a request where anything but the tool messages follows
    -- an assistant message with tool_calls, and an empty user message.
    it "puts the tool messages right after the tool calls, then the user's text, and no empty user message" $ do
      let cr = minimalReq
            { crMessages =
                [ textMsg User "go"
                , Message Assistant [CbToolUse (ToolCallId "c1") (OpName "ASK_HUMAN") (object [])]
                , Message User [CbToolResult (ToolCallId "c1") [TrpText "yes"] False]
                , Message Assistant [CbToolUse (ToolCallId "c2") (OpName "ASK_HUMAN") (object [])]
                , Message User [CbToolResult (ToolCallId "c2") [TrpText "no"] True, CbText "hello"]
                ]
            }
      map roleOf <$> arrAt "messages" (reqObject cr)
        `shouldBe` Just (map Just ["user", "assistant", "tool", "assistant", "tool", "user"])

  describe "mapFinishReason" $ do
    it "maps stop / tool_calls / tool_use / length / content_filter / unknown" $ do
      mapFinishReason "stop"            `shouldBe` StopEnd
      mapFinishReason "tool_calls"      `shouldBe` StopToolUse
      mapFinishReason "tool_use"        `shouldBe` StopToolUse
      mapFinishReason "length"          `shouldBe` StopMaxTokens
      mapFinishReason "content_filter" `shouldBe` StopOther "content_filter"
      mapFinishReason "anything-else"  `shouldBe` StopOther "anything-else"

  describe "decodeResponse" $ do
    it "decodes a plain assistant text choice with stop + usage" $ do
      case decodeFromJson defaultOpenRouterBaseUrl (chatObj (Just "hi") "stop" Nothing) of
        Left e  -> expectationFailure ("Left: " <> T.unpack e)
        Right (CompletionResponse blocks stop (Usage i o)) -> do
          blocks `shouldBe` [CbText "hi"]
          stop   `shouldBe` StopEnd
          (i, o) `shouldBe` (10, 5)

    it "decodes tool_calls into CbToolUse with the upstream id + name" $ do
      let toolCallVal = object
            [ "id" .= ("call_9" :: Text)
            , "type" .= ("function" :: Text)
            , "function" .= object
                [ "name" .= ("search" :: Text)
                , "arguments" .= ("{\"q\":\"rust\"}" :: Text)
                ]
            ]
      case decodeFromJson defaultOpenRouterBaseUrl (chatObj Nothing "tool_calls" (Just [toolCallVal])) of
        Left e -> expectationFailure ("Left: " <> T.unpack e)
        Right (CompletionResponse blocks stop _) -> do
          stop `shouldBe` StopToolUse
          case blocks of
            [CbToolUse tcid (OpName n) _inp] -> do
              tcid `shouldBe` ToolCallId "call_9"
              n    `shouldBe` "search"
            other -> expectationFailure ("blocks: " <> show other)

    it "returns Left when choices is empty" $ do
      let emptyObj = object
            [ "id" .= ("chatcmpl-2" :: Text)
            , "object" .= ("chat.completion" :: Text)
            , "created" .= (0 :: Int)
            , "model" .= ("deepseek/deepseek-v4.1-flash-1017" :: Text)
            , "choices" .= ([] :: [Value])
            , "usage" .= object
                [ "prompt_tokens" .= (0 :: Int)
                , "completion_tokens" .= (0 :: Int)
                , "total_tokens" .= (0 :: Int)
                ]
            ]
      decodeFromJson defaultOpenRouterBaseUrl emptyObj `shouldSatisfy` isLeft

  describe "decodeResponse (empty choices — error message is generic)" $ do
    it "does not say 'OpenRouter' in the error" $ do
      let emptyObj = object
            [ "id" .= ("chatcmpl-2" :: Text)
            , "object" .= ("chat.completion" :: Text)
            , "created" .= (0 :: Int)
            , "model" .= ("deepseek/deepseek-v4.1-flash-1017" :: Text)
            , "choices" .= ([] :: [Value])
            , "usage" .= object
                [ "prompt_tokens" .= (0 :: Int)
                , "completion_tokens" .= (0 :: Int)
                , "total_tokens" .= (0 :: Int)
                ]
            ]
      case decodeFromJson "https://ollama.com/v1" emptyObj of
        Left e -> e `shouldSatisfy` (not . T.isInfixOf "OpenRouter")
        Right _ -> expectationFailure "expected Left, got Right"

  describe "complete (no key)" $ do
    it "returns Left when the API key is absent" $ do
      mgr <- newTlsManager
      let prov = mkOpenRouter mgr Nothing defaultOpenRouterBaseUrl (ModelId "deepseek/deepseek-v4.1-flash-1017")
      r <- complete prov minimalReq
      r `shouldSatisfy` isLeft

    it "error message does not say 'OpenRouter' for a non-OpenRouter endpoint" $ do
      mgr <- newTlsManager
      let customUrl = "https://ollama.com/v1"
          prov = mkOpenRouter mgr Nothing customUrl (ModelId "deepseek-v4.1-flash:cloud")
      r <- complete prov minimalReq
      case r of
        Left e -> e `shouldSatisfy` (not . T.isInfixOf "OpenRouter")
        Right _ -> expectationFailure "expected Left, got Right"

  describe "sendChatCompletion (transport error — error message names the endpoint)" $ do
    it "includes the base URL, not 'OpenRouter', on a connection failure" $ do
      mgr <- newTlsManager
      -- An unreachable endpoint: the port is chosen to refuse connections.
      let badUrl = "http://127.0.0.1:1/v1"
          hdrs = bearerHeaders ("sk-test" :: ByteString) :: RequestHeaders
      r <- sendChatCompletion mgr badUrl hdrs (encodeRequest minimalReq)
      case r of
        Left e -> do
          e `shouldSatisfy` T.isInfixOf "127.0.0.1:1"
          e `shouldSatisfy` (not . T.isInfixOf "OpenRouter")
        Right _ -> expectationFailure "expected Left (connection failure), got Right"

  describe "chatCompletionTimeoutMicro" $ do
    it "is at least 300 seconds (5 minutes) — cloud models need headroom" $ do
      chatCompletionTimeoutMicro `shouldSatisfy` (>= 300_000_000)

  describe "httpTransportErrorText" $ do
    -- Construct a real Request via parseRequest so HttpExceptionRequest
    -- typechecks; the actual URL contents don't matter for the error message
    -- (the base URL is passed separately to httpTransportErrorText).
    let mkReq = parseRequest "POST https://example.com/v1/chat/completions"

    it "distinguishes a response timeout from a generic transport error" $ do
      req <- mkReq
      let msg = httpTransportErrorText "https://ollama.com/v1"
                  (HttpExceptionRequest req ResponseTimeout)
      msg `shouldSatisfy` T.isInfixOf "timed out"
      msg `shouldSatisfy` T.isInfixOf "ollama.com"
      msg `shouldSatisfy` (not . T.isInfixOf "connection or transport error")

    it "uses the generic message for a non-timeout transport error" $ do
      req <- mkReq
      let msg = httpTransportErrorText "https://ollama.com/v1"
                  (HttpExceptionRequest req (ConnectionFailure
                    (toException (userError "connection refused"))))
      msg `shouldSatisfy` T.isInfixOf "connection or transport error"
      msg `shouldSatisfy` T.isInfixOf "ollama.com"

    it "uses the generic message for InvalidUrlException" $ do
      let msg = httpTransportErrorText "https://ollama.com/v1"
                  (InvalidUrlException "bad%url" "invalid URL")
      msg `shouldSatisfy` T.isInfixOf "connection or transport error"

  describe "listModels" $ do
    it "returns Right with the default model" $ do
      mgr <- newTlsManager
      let prov = mkOpenRouter mgr Nothing defaultOpenRouterBaseUrl (ModelId "deepseek/deepseek-v4.1-flash-1017")
      r <- listModels prov
      r `shouldBe` Right [ModelId "deepseek/deepseek-v4.1-flash-1017"]

  -- Ollama Cloud and OpenRouter answer their model list without any key, so
  -- a passing list proves nothing about the key; a separate, token-free call
  -- that needs the key does.
  describe "checkKey" $ do
    let withPublicList auth act = testWithApplication (pure (publicListApp auth)) $ \port ->
          act ("http://127.0.0.1:" <> T.pack (show port))
        cloud mgr base key = withKeyCheck (ollamaCloudKeyCheck (base <> "/v1"))
          (mkOpenRouter mgr (Just (mkApiKey key)) (base <> "/v1") (ModelId "gpt-oss:120b"))
    it "rejects a wrong key even though the model list answers" $
      withPublicList (Just ["api", "me"]) $ \base -> do
        mgr <- HC.newManager HC.defaultManagerSettings
        let prov = cloud mgr base "wrong"
        listModels prov `shouldReturn` Right [ModelId "gpt-oss:120b"]
        checkKey prov >>= (`shouldSatisfy` isRejected)
    it "accepts the right key" $
      withPublicList (Just ["api", "me"]) $ \base -> do
        mgr <- HC.newManager HC.defaultManagerSettings
        checkKey (cloud mgr base "good") `shouldReturn` KeyAccepted
    it "says the key was not checked when the check cannot be made" $
      withPublicList Nothing $ \base -> do
        mgr <- HC.newManager HC.defaultManagerSettings
        checkKey (cloud mgr base "good") `shouldReturn` KeyNotChecked
    it "asks OpenRouter's key endpoint under its base URL" $
      withPublicList (Just ["api", "v1", "key"]) $ \base -> do
        mgr <- HC.newManager HC.defaultManagerSettings
        let prov key = withKeyCheck (openRouterKeyCheck (base <> "/api/v1"))
              (mkOpenRouter mgr (Just (mkApiKey key)) (base <> "/api/v1") (ModelId "m"))
        checkKey (prov "good") `shouldReturn` KeyAccepted
        checkKey (prov "wrong") >>= (`shouldSatisfy` isRejected)
    it "leaves a provider whose list needs the key as it was" $ do
      mgr <- newTlsManager
      checkKey (mkOpenRouter mgr Nothing defaultOpenRouterBaseUrl (ModelId "m")) `shouldReturn` KeyProvenByList

  describe "decodeModelIds" $ do
    it "reads the OpenAI-compatible model list" $
      decodeModelIds "{\"data\":[{\"id\":\"gpt-4o-mini\"},{\"id\":\"local-llama\"}]}"
        `shouldBe` Right [ModelId "gpt-4o-mini", ModelId "local-llama"]

    it "rejects a payload that is not a model list" $
      decodeModelIds "<html>not json</html>" `shouldSatisfy` isLeft

    it "rejects entries without an id" $
      decodeModelIds "{\"data\":[{\"object\":\"model\"}]}" `shouldSatisfy` isLeft

  describe "bearerHeaders" $ do
    it "puts the raw key bytes only in Authorization: Bearer + json content-type" $ do
      let hdrs = bearerHeaders ("sk-test-key" :: ByteString)
      lookup hAuthorization hdrs `shouldBe` Just "Bearer sk-test-key"
      lookup hContentType hdrs `shouldBe` Just "application/json"
      -- No header's VALUE is the bare key (the key only appears inside the
      -- Bearer prefix in authorization).
      [ () | (_, v) <- hdrs, v == ("sk-test-key" :: ByteString) ] `shouldBe` []

-- | A fake endpoint whose model list answers anyone, and whose key check
-- (at the given path, when there is one) accepts only @Bearer good@.
publicListApp :: Maybe [Text] -> Wai.Application
publicListApp auth req respond
  | Just p <- auth, pathInfo req == p =
      respond $ if lookup hAuthorization (requestHeaders req) == Just "Bearer good"
        then responseLBS status200 [] "{\"user\":\"x\"}"
        else responseLBS status401 [] "{\"error\":\"unauthorized\"}"
  | last' (pathInfo req) == Just "models" =
      respond (responseLBS status200 [] "{\"data\":[{\"id\":\"gpt-oss:120b\"}]}")
  | otherwise = respond (responseLBS status404 [] "")
  where
    last' xs = case reverse xs of
      (x : _) -> Just x
      [] -> Nothing

isRejected :: KeyCheck -> Bool
isRejected = \case
  KeyRejected _ -> True
  _ -> False
