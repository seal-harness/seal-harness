{-# LANGUAGE OverloadedStrings #-}
module Seal.Providers.OllamaSpec (spec) where

import Control.Concurrent (forkIO)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar)
import Control.Monad (replicateM, zipWithM_, (<=<))
import Data.Aeson
import Data.Aeson.Types (parseMaybe)
import Data.ByteString.Lazy qualified as BL
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.List (group, sort)
import Data.Text qualified as T
import Network.HTTP.Client (defaultManagerSettings, newManager)
import Network.HTTP.Types (status200, status401, status404)
import Network.HTTP.Types.Header (hAuthorization)
import Network.Wai qualified as Wai
import Network.Wai.Handler.Warp (testWithApplication)
import Test.Hspec

import Seal.Attachment (AttachmentKind (..), AttachmentRef (..), mkUploadName)
import Seal.Core.Types
import Seal.Providers.Class
import Seal.Providers.Ollama
import Seal.Security.Secrets (mkApiKey)
import Seal.TestHelpers.RawHttpServer (chunked, chunkedCut, closeDelimited, serveOnce)
import Seal.Transcript.TurnFailure (FailureCause (..), classifyProviderError)

-- | Stream one request from an Ollama at the local @port@, collecting events.
streamFrom :: Int -> IO (Either T.Text StreamOutcome, [StreamEvent])
streamFrom port = do
  mgr <- newManager defaultManagerSettings
  counter <- newIORef 0
  o <- mkOllama mgr ("http://127.0.0.1:" <> T.pack (show port)) Nothing (ModelId "m") counter
  seen <- newIORef []
  r <- streamComplete o (CompletionRequest (ModelId "m") Nothing [textMsg User "hi"] [] ToolAuto 64)
         (\e -> modifyIORef' seen (<> [e]) >> pure True)
  (,) r <$> readIORef seen

-- | One NDJSON line of an Ollama stream.
line :: Value -> BL.ByteString
line v = encode v <> "\n"

textLine :: T.Text -> Value
textLine t = object ["message" .= object ["role" .= ("assistant" :: T.Text), "content" .= t], "done" .= False]

doneLine :: Value
doneLine = object ["message" .= object ["role" .= ("assistant" :: T.Text), "content" .= ("" :: T.Text)]
                  , "done" .= True, "done_reason" .= ("stop" :: T.Text), "prompt_eval_count" .= (2 :: Int), "eval_count" .= (1 :: Int)]

causeOf :: Either T.Text a -> Maybe FailureCause
causeOf = either (Just . classifyProviderError) (const Nothing)


-- | An attached image and an attached file, as the transcript records them.
imageRef, fileRef :: AttachmentRef
imageRef = AttachmentRef "att_img" "cat.png"
  (either (error . T.unpack) id (mkUploadName "abc-cat.png")) KindImage "image/png" 3 "abc" Nothing
fileRef = AttachmentRef "att_file" "notes.pdf"
  (either (error . T.unpack) id (mkUploadName "abc-notes.pdf")) KindFile "application/pdf" 9 "abc" Nothing

spec :: Spec
spec = describe "Seal.Providers.Ollama" $ do
  -- ollama.com answers /api/tags without a key, so with a key the model list
  -- proves nothing: a call that needs the key decides.
  describe "checkKey" $ do
    let serve act = testWithApplication (pure publicTagsApp) $ \port ->
          act ("http://127.0.0.1:" <> T.pack (show port))
        build base key = do
          mgr <- newManager defaultManagerSettings
          counter <- newIORef 0
          mkOllama mgr base (mkApiKey <$> key) (ModelId "gpt-oss:120b") counter
    it "rejects a wrong key even though the model list answers" $ serve $ \base -> do
      o <- build base (Just "wrong")
      listModels o `shouldReturn` Right [ModelId "gpt-oss:120b"]
      checkKey o >>= (`shouldSatisfy` \case
        KeyRejected _ -> True
        _ -> False)
    it "accepts the right key" $ serve $ \base -> do
      o <- build base (Just "good")
      checkKey o `shouldReturn` KeyAccepted
    it "has nothing to check without a key" $ serve $ \base -> do
      o <- build base Nothing
      checkKey o `shouldReturn` KeyProvenByList

  describe "streamComplete (against a local server)" $ do
    it "streams a whole reply" $ do
      (_, (r, evs)) <- serveOnce (chunked "application/x-ndjson" [BL.toStrict (line (textLine "Hi") <> line doneLine)]) streamFrom
      r `shouldBe` Right (StreamOutcome StopEnd (Usage 2 1))
      take 1 evs `shouldBe` [StreamTextChunk "Hi"]

    it "says the reply broke off when the connection drops midway, after handing on what came" $ do
      (_, (r, evs)) <- serveOnce (chunkedCut "application/x-ndjson" (BL.toStrict (line (textLine "partial")))) streamFrom
      evs `shouldBe` [StreamTextChunk "partial"]
      causeOf r `shouldBe` Just CauseReplyBrokeOff

    it "says the reply broke off when the body ends without the done line" $ do
      (_, (r, _)) <- serveOnce (closeDelimited "application/x-ndjson" (BL.toStrict (line (textLine "partial")))) streamFrom
      causeOf r `shouldBe` Just CauseReplyBrokeOff

    it "reads a done line that has no newline after it" $ do
      (_, (r, _)) <- serveOnce (closeDelimited "application/x-ndjson" (BL.toStrict (line (textLine "a") <> encode doneLine))) streamFrom
      r `shouldBe` Right (StreamOutcome StopEnd (Usage 2 1))

  it "reads image support from the model's vision capability" $ do
    showHasVision (object ["capabilities" .= (["completion", "vision"] :: [String])]) `shouldBe` True
    showHasVision (object ["capabilities" .= (["completion", "tools"] :: [String])]) `shouldBe` False
    showHasVision (object []) `shouldBe` False

  it "sends attached images in the images field and files as text" $ do
    let msg = Message User
          [ CbAttachment imageRef (ImageData (Just "PNG"))
          , CbAttachment fileRef noImageData
          , CbText "look"
          ]
        req = CompletionRequest (ModelId "m") Nothing [msg] [] ToolAuto 16
    case parseMaybe (withObject "req" (.: "messages")) (encodeRequest req) :: Maybe [Value] of
      Just [m] -> do
        parseMaybe (withObject "m" (.: "images")) m `shouldBe` Just ["UE5H" :: T.Text]
        parseMaybe (withObject "m" (.: "content")) m `shouldSatisfy`
          maybe False (\c -> "uploads/abc-notes.pdf" `T.isInfixOf` c && "look" `T.isInfixOf` c)
      other -> expectationFailure ("messages: " <> show other)


  describe "chatUrl / tagsUrl" $ do
    it "appends the path, stripping one trailing slash" $ do
      chatUrl "http://localhost:11434"  `shouldBe` "http://localhost:11434/api/chat"
      chatUrl "http://localhost:11434/" `shouldBe` "http://localhost:11434/api/chat"
      tagsUrl "https://ollama.com"      `shouldBe` "https://ollama.com/api/tags"

  describe "ollamaHeaders" $ do
    it "local: content-type only, no authorization" $ do
      let hs = ollamaHeaders Nothing
      lookup "content-type"  hs `shouldBe` Just "application/json"
      lookup "authorization" hs `shouldBe` Nothing
    it "cloud: adds a bearer authorization header" $ do
      let hs = ollamaHeaders (Just "k-123")
      lookup "authorization" hs `shouldBe` Just "Bearer k-123"

  describe "encodeRequest" $ do
    it "emits model, stream=false, num_predict, and a user message" $ do
      let req = CompletionRequest (ModelId "llama3.2") Nothing
                  [textMsg User "hi"] [] ToolAuto 4096
      encodeRequest req `shouldBe` object
        [ "model"    .= ("llama3.2" :: String)
        , "stream"   .= False
        , "messages" .= [object [ "role" .= ("user" :: String), "content" .= ("hi" :: String)]]
        , "options"  .= object ["num_predict" .= (4096 :: Int)]
        ]

    it "prepends a system message when crSystem is set" $ do
      let req = CompletionRequest (ModelId "m") (Just "be brief")
                  [textMsg User "hi"] [] ToolAuto 16
      case parseMaybe (withObject "req" (.: "messages")) (encodeRequest req) :: Maybe [Value] of
        Just (m0 : _) -> m0 `shouldBe`
          object ["role" .= ("system" :: String), "content" .= ("be brief" :: String)]
        _ -> expectationFailure "expected a system message first"

    it "encodes a CbToolUse in an assistant message as tool_calls" $ do
      let asst = Message Assistant
                   [CbToolUse (ToolCallId "call_0") (OpName "FILE_READ")
                              (object ["path" .= ("a.txt" :: String)])]
          req = CompletionRequest (ModelId "m") Nothing [asst] [] ToolAuto 16
      case parseMaybe (withObject "req" (.: "messages")) (encodeRequest req) :: Maybe [Value] of
        Just [m] -> m `shouldBe` object
          [ "role" .= ("assistant" :: String)
          , "content" .= ("" :: String)
          , "tool_calls" .=
              [object ["function" .= object
                 [ "name" .= ("FILE_READ" :: String)
                 , "arguments" .= object ["path" .= ("a.txt" :: String)]]]]
          ]
        _ -> expectationFailure "expected one assistant message"

    it "expands a User message of tool results into ordered tool messages" $ do
      let user = Message User
                   [ CbToolResult (ToolCallId "call_0") [TrpText "one"] False
                   , CbToolResult (ToolCallId "call_1") [TrpText "two"] True ]
          req = CompletionRequest (ModelId "m") Nothing [user] [] ToolAuto 16
      parseMaybe (withObject "req" (.: "messages")) (encodeRequest req) `shouldBe`
        Just [ object ["role" .= ("tool" :: String), "content" .= ("one" :: String)]
             , object ["role" .= ("tool" :: String), "content" .= ("[tool error] two" :: String)] ]

    it "sends tool results before the same message's text, right after their calls" $ do
      let user = Message User [CbToolResult (ToolCallId "call_0") [TrpText "one"] False, CbText "go on"]
          req = CompletionRequest (ModelId "m") Nothing [user] [] ToolAuto 16
      parseMaybe (withObject "req" (.: "messages")) (encodeRequest req) `shouldBe`
        Just [ object ["role" .= ("tool" :: String), "content" .= ("one" :: String)]
             , object ["role" .= ("user" :: String), "content" .= ("go on" :: String)] ]

    it "includes a tools array only when tools are present" $ do
      let realSchema = object
            [ "type" .= ("object" :: String)
            , "properties" .= object ["path" .= object ["type" .= ("string" :: String)]]
            ]
          tool = ToolDefinition (OpName "FILE_READ") "read a file" realSchema
          req  = CompletionRequest (ModelId "m") Nothing [textMsg User "hi"]
                   [tool] ToolAuto 16
      case parseMaybe (withObject "req" (.: "tools")) (encodeRequest req) :: Maybe [Value] of
        Just [t] -> t `shouldBe` object
          [ "type" .= ("function" :: String)
          , "function" .= object
              [ "name" .= ("FILE_READ" :: String)
              , "description" .= ("read a file" :: String)
              , "parameters" .= realSchema ]
          ]
        _ -> expectationFailure "expected one tool"

    it "omits parameters when the tool input schema is the on-demand stub" $ do
      let tool = ToolDefinition (OpName "FILE_READ") "read a file" stubSchema
          req  = CompletionRequest (ModelId "m") Nothing [textMsg User "hi"]
                   [tool] ToolAuto 16
      case parseMaybe (withObject "req" (.: "tools")) (encodeRequest req) :: Maybe [Value] of
        Just [t] -> case parseMaybe (withObject "fn" (.: "function")) t of
          Just fn -> do
            fn `shouldBe` object
              [ "name" .= ("FILE_READ" :: String)
              , "description" .= ("read a file" :: String)
              ]
          Nothing -> expectationFailure "expected a function object"
        _ -> expectationFailure "expected one tool"

  describe "decodeResponse" $ do
    it "parses a text-only message with usage and stop=end" $ do
      let body = object
            [ "message" .= object ["role" .= ("assistant" :: String), "content" .= ("yo" :: String)]
            , "done_reason" .= ("stop" :: String)
            , "prompt_eval_count" .= (3 :: Int)
            , "eval_count" .= (1 :: Int)
            ]
      decodeResponse body `shouldBe`
        Right (CompletionResponse [CbText "yo"] StopEnd (Usage 3 1))

    it "parses tool_calls into CbToolUse with synthesized ids and object args" $ do
      let body = object
            [ "message" .= object
                [ "role" .= ("assistant" :: String)
                , "content" .= ("" :: String)
                , "tool_calls" .=
                    [ object ["function" .= object
                        ["name" .= ("FILE_READ" :: String)
                        , "arguments" .= object ["path" .= ("a.txt" :: String)]]]
                    , object ["function" .= object
                        ["name" .= ("SECRET_MANAGE" :: String)
                        , "arguments" .= object ["name" .= ("K" :: String)]]]
                    ]
                ]
            , "done_reason" .= ("stop" :: String)
            ]
      decodeResponse body `shouldBe`
        Right (CompletionResponse
                [ CbToolUse (ToolCallId "call_0") (OpName "FILE_READ")
                    (object ["path" .= ("a.txt" :: String)])
                , CbToolUse (ToolCallId "call_1") (OpName "SECRET_MANAGE")
                    (object ["name" .= ("K" :: String)]) ]
                StopToolUse
                (Usage 0 0))

    it "maps done_reason=length to StopMaxTokens" $ do
      let body = object
            [ "message" .= object ["role" .= ("assistant" :: String), "content" .= ("x" :: String)]
            , "done_reason" .= ("length" :: String)
            ]
      decodeResponse body `shouldBe`
        Right (CompletionResponse [CbText "x"] StopMaxTokens (Usage 0 0))

    it "defaults usage counts to zero when absent" $ do
      let body = object
            [ "message" .= object ["role" .= ("assistant" :: String), "content" .= ("x" :: String)] ]
      decodeResponse body `shouldBe`
        Right (CompletionResponse [CbText "x"] StopEnd (Usage 0 0))

    it "defaults arguments to an empty object when the function omits it" $ do
      let body = object
            [ "message" .= object
                [ "role" .= ("assistant" :: String)
                , "content" .= ("" :: String)
                , "tool_calls" .=
                    [ object ["function" .= object ["name" .= ("FILE_READ" :: String)]] ]
                ]
            , "done_reason" .= ("stop" :: String)
            ]
      decodeResponse body `shouldBe`
        Right (CompletionResponse
                [ CbToolUse (ToolCallId "call_0") (OpName "FILE_READ") (object []) ]
                StopToolUse
                (Usage 0 0))

    it "parses a fully-empty response with no text block, no tool calls, zero usage" $ do
      let body = object
            [ "message" .= object ["role" .= ("assistant" :: String), "content" .= ("" :: String)] ]
      decodeResponse body `shouldBe`
        Right (CompletionResponse [] StopEnd (Usage 0 0))

    it "parses thinking content from message.thinking" $ do
      let body = object
            [ "message" .= object
                [ "role" .= ("assistant" :: String)
                , "content" .= ("the answer" :: String)
                , "thinking" .= ("reasoning here" :: String)
                ]
            ]
      decodeResponse body `shouldBe`
        Right (CompletionResponse
                [CbThinking "reasoning here", CbText "the answer"]
                StopEnd (Usage 0 0))

    it "parses thinking-only response (no text content)" $ do
      let body = object
            [ "message" .= object
                [ "role" .= ("assistant" :: String)
                , "content" .= ("" :: String)
                , "thinking" .= ("just thinking" :: String)
                ]
            ]
      decodeResponse body `shouldBe`
        Right (CompletionResponse [CbThinking "just thinking"] StopEnd (Usage 0 0))

  -- Regression: when the model emits a tool call, the streaming path must
  -- label the stop reason 'StopToolUse' (not 'StopEnd'). The non-streaming
  -- path already does this (see the "parses tool_calls" test above), but
  -- the streaming 'decodeStreamChunk' path was labelling tool-call
  -- responses as 'StopEnd', which mislabelled the transcript's stop reason
  -- (the loop branches on tool blocks, not the stop reason, so control
  -- flow was unaffected — but the audit trail was wrong). This test feeds
  -- a tool-call chunk followed by a done chunk and asserts the aggregated
  -- stop is 'StopToolUse'.
  describe "decodeStreamChunk (tool-call stop reason)" $ do
    it "labels a tool-call response as StopToolUse, not StopEnd" $ do
      let toolChunk = object
            [ "message" .= object
                [ "role" .= ("assistant" :: String)
                , "content" .= ("" :: String)
                , "tool_calls" .=
                    [ object ["function" .= object
                        ["name" .= ("ASK_HUMAN" :: String)
                        , "arguments" .= object ["question" .= ("who are you?" :: String)]]]
                    ]
                ]
            ]
          doneChunk = object
            [ "done" .= True
            , "done_reason" .= ("stop" :: String)
            , "eval_count" .= (53 :: Int)
            ]
      case decodeStreamChunk initialStreamChunkState toolChunk of
        Left e -> expectationFailure ("tool chunk decode failed: " <> T.unpack e)
        Right (st1, toolEvents) -> do
          -- Tool call emitted.
          toolEvents `shouldSatisfy` any (\case StreamToolEnd{} -> True; _ -> False)
          case decodeStreamChunk st1 doneChunk of
            Left e -> expectationFailure ("done chunk decode failed: " <> T.unpack e)
            Right (_, doneEvents) -> do
              let doneStop = [s | StreamDone s _ <- doneEvents]
              case doneStop of
                [stop] -> stop `shouldBe` StopToolUse
                _      -> expectationFailure "expected one StreamDone event"

  -- Regression: the previous two-step read-then-advance counter raced under
  -- concurrency, so two overlapping responses could both synthesize "call_0"
  -- (observed in the wild in session 20260718-210934-264). The fix is a single
  -- atomic claim of the whole range. This test hammers 'claimToolCallIds' from
  -- many threads and asserts every claimed id is unique.
  describe "claimToolCallIds (concurrency)" $ do
    it "assigns disjoint id ranges under concurrent callers (no \"call_0\" collision)" $ do
      let threads = 64 :: Int
          perThread = 3 :: Int
      counter <- newIORef 0
      mvars <- replicateM threads newEmptyMVar
      zipWithM_ (\mv -> forkIO . (putMVar mv <=< claimToolCallIds counter)) mvars (repeat perThread)
      xs <- mapM readMVar mvars
      -- Every start index must be distinct (no two threads got the same slot).
      uniqLen xs `shouldBe` threads
      -- The union of all claimed ranges [s, s+perThread) must have no gaps
      -- and no overlaps: exactly threads*perThread distinct ids, covering 0..n-1.
      let allIds = concatMap (\s -> [s .. s + perThread - 1]) xs
      uniqLen allIds `shouldBe` threads * perThread
      (maximum allIds + 1) `shouldBe` threads * perThread

  -- Regression: each turn rebuilds a fresh 'Ollama' value (resolveProvider is
  -- called per-turn), but the tool-call-id counter must be shared across those
  -- instances — otherwise every turn restarts at "call_0" and the frontend's
  -- tool_result index (keyed by tool_use_id) clobbers earlier results. In the
  -- wild (session 20260718-230912-797) FILE_WRITE and FILE_PATCH both got
  -- "call_0", so the failed FILE_PATCH result overwrote the successful
  -- FILE_WRITE status in the web UI. This test asserts the counter is owned
  -- externally to the Ollama value: two mkOllama calls with the same IORef
  -- produce disjoint id ranges.
  describe "shared counter across Ollama instances (cross-turn uniqueness)" $ do
    it "two mkOllama calls with the same IORef advance the same counter (no call_0 repeat)" $ do
      counter <- newIORef 0
      o1 <- mkOllama' counter
      o2 <- mkOllama' counter
      -- Turn 1: claim 2 ids (a response with 2 tool calls).
      s1 <- claimToolCallIds (olCallCounter o1) 2
      -- Turn 2: a fresh Ollama built with the *same* counter.
      s2 <- claimToolCallIds (olCallCounter o2) 2
      -- Disjoint starts, no "call_0" repeat: turn 1 claims 0..1, turn 2 claims 2..3.
      s1 `shouldBe` 0
      s2 `shouldBe` 2
      final <- readIORef counter
      final `shouldBe` 4

  describe "ollamaErrorText / unreachableMsg" $ do
    it "401 points the user at /provider add ollama" $ do
      let m = ollamaErrorText 401 "unauthorized"
      m `shouldSatisfy` T.isInfixOf "401"
      m `shouldSatisfy` T.isInfixOf "/provider add ollama"
    it "other statuses include the code and body" $ do
      let m = ollamaErrorText 400 "bad model"
      m `shouldSatisfy` T.isInfixOf "400"
      m `shouldSatisfy` T.isInfixOf "bad model"
    it "unreachable mentions the base url and how to start ollama" $ do
      let m = unreachableMsg "http://localhost:11434"
      m `shouldSatisfy` T.isInfixOf "http://localhost:11434"
      m `shouldSatisfy` T.isInfixOf "ollama serve"

  describe "Provider Ollama (live)" $
    it "chat + tags round-trip against a running ollama" $
      pendingWith "needs a local `ollama serve` at http://localhost:11434"

  describe "ollamaNeedsKey" $ do
    it "is False for a local daemon" $ do
      ollamaNeedsKey "http://localhost:11434" `shouldBe` False
    it "is False for a LAN host" $ do
      ollamaNeedsKey "http://192.168.1.10:11434" `shouldBe` False
    it "is True for the cloud host" $ do
      ollamaNeedsKey "https://ollama.com" `shouldBe` True
    it "is True for the cloud api host" $ do
      ollamaNeedsKey "https://api.ollama.com" `shouldBe` True

-- | Number of distinct values (sorted + grouped). Used by the concurrency
-- test to assert that every claimed id is unique.
uniqLen :: [Int] -> Int
uniqLen = length . group . sort

-- | Build a trivial 'Ollama' sharing an externally-owned counter. The manager
-- is 'undefined' (never forced — we only exercise the counter); model/base are
-- placeholders. Used by the cross-turn-uniqueness test to prove the counter
-- lives outside any single 'Ollama' value.
mkOllama' :: IORef Int -> IO Ollama
mkOllama' = mkOllama undefined "" Nothing (ModelId "m")

-- | A fake Ollama whose model list answers anyone and whose @POST /api/me@
-- accepts only @Bearer good@.
publicTagsApp :: Wai.Application
publicTagsApp req respond = respond $ case Wai.pathInfo req of
  ["api", "tags"] -> Wai.responseLBS status200 [] "{\"models\":[{\"name\":\"gpt-oss:120b\"}]}"
  ["api", "me"]
    | lookup hAuthorization (Wai.requestHeaders req) == Just "Bearer good" -> Wai.responseLBS status200 [] "{}"
    | otherwise -> Wai.responseLBS status401 [] "{}"
  _ -> Wai.responseLBS status404 [] ""
