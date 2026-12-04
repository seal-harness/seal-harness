{-# LANGUAGE OverloadedStrings #-}
-- | Reading an OpenAI-compatible streamed reply: server-sent events in,
-- 'StreamEvent's out.
module Seal.Providers.OpenAIStreamSpec (spec) where

import Data.Aeson (Value (Bool, Null, Object), decode, encode, object, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Either (isLeft)
import Data.Text (Text)
import Data.Text qualified as T
import Network.HTTP.Client (defaultManagerSettings, newManager)
import Test.Hspec
import Test.QuickCheck

import Seal.Core.Types (ModelId (ModelId), OpName (OpName), ToolCallId (ToolCallId))
import Seal.Providers.Class
  ( CompletionRequest (..), Role (User), StopReason (..), StreamEvent (..), StreamOutcome (..)
  , ToolChoice (ToolAuto), Usage (..), textMsg )
import Seal.Providers.OpenAIStream
import Seal.Providers.OpenRouter (bearerHeaders, streamChatCompletion)
import Seal.TestHelpers.RawHttpServer
  ( chunked, chunkedCut, closeDelimited, freePort, serveOnce, withLength, lengthCut, status )
import Seal.Transcript.TurnFailure (FailureCause (..), classifyProviderError)

-- | Feed every piece, then flush at the end of the body.
eventsOf :: [ByteString] -> [ByteString]
eventsOf pieces =
  let (st, evs) = foldl' step (initialSseState, []) pieces
      step (s, acc) p = let (s', new) = feedSse s p in (s', acc <> new)
  in evs <> finishSse st

-- | Decode every payload in order.
decodeAll :: [ByteString] -> Either Text ([StreamEvent], ChunkState)
decodeAll = go initialChunkState []
  where
    go st acc [] = Right (acc, st)
    go st acc (p : ps) = case decodeChunk st p of
      Left e -> Left e
      Right (st', evs) -> go st' (acc <> evs) ps

-- | Decode every payload, failing the test on an error.
decoded :: [ByteString] -> IO ([StreamEvent], ChunkState)
decoded ps = either (\e -> expectationFailure (show e) >> fail "decode") pure (decodeAll ps)

toStrictJson :: Value -> ByteString
toStrictJson = BL.toStrict . encode

textDelta :: Value -> Value
textDelta d = object ["choices" .= [object ["index" .= (0 :: Int), "delta" .= d]]]

spec :: Spec
spec = do
  describe "feedSse" $ do
    it "returns each event's data, however the bytes are split" $ do
      let body = "data: one\n\n: a comment\n\nevent: x\ndata: two\r\n\r\ndata: [DONE]\n\n"
      eventsOf [body] `shouldBe` ["one", "two", "[DONE]"]
      eventsOf (map BS.singleton (BS.unpack body)) `shouldBe` ["one", "two", "[DONE]"]

    it "joins the data lines of one event and flushes an unterminated last event" $
      eventsOf ["data: a\ndata: b\n\ndata: c"] `shouldBe` ["a\nb", "c"]

    it "yields the same events for any split of the body" $
      forAll (choose (0, 60)) $ \cut ->
        let body = "data: {\"x\":1}\n\ndata: {\"y\":2}\n\ndata: [DONE]\n\n" :: ByteString
            (a, b) = BS.splitAt cut body
        in eventsOf [a, b] === eventsOf [body]

  describe "decodeChunk" $ do
    it "turns content deltas into text chunks and [DONE] into completion" $ do
      (evs, st) <- decoded
            [ toStrictJson (textDelta (object ["role" .= ("assistant" :: Text), "content" .= ("" :: Text)]))
            , toStrictJson (textDelta (object ["content" .= ("Hel" :: Text)]))
            , toStrictJson (textDelta (object ["content" .= ("lo" :: Text)]))
            , toStrictJson (object ["choices" .= [object ["index" .= (0 :: Int), "delta" .= object [], "finish_reason" .= ("stop" :: Text)]]])
            , "[DONE]" ]
      evs `shouldBe` [StreamTextChunk "Hel", StreamTextChunk "lo"]
      replyComplete st `shouldBe` True
      finishChunks st `shouldBe` [StreamDone StopEnd (Usage 0 0)]

    it "is not complete before a finish reason or [DONE]" $ do
      (_, st) <- decoded [toStrictJson (textDelta (object ["content" .= ("Hel" :: Text)]))]
      replyComplete st `shouldBe` False

    it "reads usage from the final chunk when the provider sends it" $ do
      (_, st) <- decoded
            [ toStrictJson (object ["choices" .= [object ["index" .= (0 :: Int), "delta" .= object [], "finish_reason" .= ("stop" :: Text)]], "usage" .= Null])
            , toStrictJson (object ["choices" .= ([] :: [Value]), "usage" .= object ["prompt_tokens" .= (12 :: Int), "completion_tokens" .= (24 :: Int)]])
            , "[DONE]" ]
      finishChunks st `shouldBe` [StreamDone StopEnd (Usage 12 24)]

    it "assembles tool calls from argument pieces, by index" $ do
      let call i d = toStrictJson (textDelta (object ["tool_calls" .= [object (("index" .= (i :: Int)) : d)]]))
          fn kv = ["function" .= object kv]
      (evs, st) <- decoded
            [ call 0 (("id" .= ("call_a" :: Text)) : ("type" .= ("function" :: Text)) : fn ["name" .= ("ASK_HUMAN" :: Text), "arguments" .= ("" :: Text)])
            , call 0 (fn ["arguments" .= ("{\"quest" :: Text)])
            , call 1 (("id" .= ("call_b" :: Text)) : fn ["name" .= ("FILE_READ" :: Text), "arguments" .= ("{}" :: Text)])
            , call 0 (fn ["arguments" .= ("ion\":\"which?\"}" :: Text)])
            , toStrictJson (object ["choices" .= [object ["index" .= (0 :: Int), "delta" .= object [], "finish_reason" .= ("tool_calls" :: Text)]]])
            , "[DONE]" ]
      evs `shouldBe`
        [ StreamToolStart (ToolCallId "call_a") (OpName "ASK_HUMAN")
        , StreamToolDelta (ToolCallId "call_a") "{\"quest"
        , StreamToolStart (ToolCallId "call_b") (OpName "FILE_READ")
        , StreamToolDelta (ToolCallId "call_b") "{}"
        , StreamToolDelta (ToolCallId "call_a") "ion\":\"which?\"}" ]
      finishChunks st `shouldBe`
        [ StreamToolEnd (ToolCallId "call_a") (OpName "ASK_HUMAN") (object ["question" .= ("which?" :: Text)])
        , StreamToolEnd (ToolCallId "call_b") (OpName "FILE_READ") (object [])
        , StreamDone StopToolUse (Usage 0 0) ]

    -- Some servers send each complete call as its own chunk, all at index 0.
    it "starts a new tool call when a piece at the same index brings another id" $ do
      let whole i n a = toStrictJson (textDelta (object ["tool_calls" .=
            [object ["index" .= (0 :: Int), "id" .= (i :: Text), "function" .= object ["name" .= (n :: Text), "arguments" .= (a :: Text)]]]]))
      (evs, st) <- decoded
            [ whole "call_a" "ASK_HUMAN" "{\"question\":\"which?\"}"
            , whole "call_b" "FILE_READ" "{}"
            , toStrictJson (textDelta (object ["tool_calls" .= [object ["index" .= (0 :: Int), "id" .= ("" :: Text), "function" .= object ["arguments" .= ("" :: Text)]]]]))
            , "[DONE]" ]
      evs `shouldBe`
        [ StreamToolStart (ToolCallId "call_a") (OpName "ASK_HUMAN")
        , StreamToolDelta (ToolCallId "call_a") "{\"question\":\"which?\"}"
        , StreamToolStart (ToolCallId "call_b") (OpName "FILE_READ")
        , StreamToolDelta (ToolCallId "call_b") "{}" ]
      finishChunks st `shouldBe`
        [ StreamToolEnd (ToolCallId "call_a") (OpName "ASK_HUMAN") (object ["question" .= ("which?" :: Text)])
        , StreamToolEnd (ToolCallId "call_b") (OpName "FILE_READ") (object [])
        , StreamDone StopToolUse (Usage 0 0) ]

    it "keeps one tool call when a later piece repeats its id" $ do
      let piece d = toStrictJson (textDelta (object ["tool_calls" .= [object (("index" .= (0 :: Int)) : d)]]))
      (_, st) <- decoded
            [ piece ["id" .= ("call_a" :: Text), "function" .= object ["name" .= ("NOW" :: Text), "arguments" .= ("{" :: Text)]]
            , piece ["id" .= ("call_a" :: Text), "function" .= object ["arguments" .= ("}" :: Text)]]
            , "[DONE]" ]
      finishChunks st `shouldBe`
        [ StreamToolEnd (ToolCallId "call_a") (OpName "NOW") (object [])
        , StreamDone StopToolUse (Usage 0 0) ]

    it "gives a tool call without arguments an empty object" $ do
      (_, st) <- decoded
            [ toStrictJson (textDelta (object ["tool_calls" .= [object ["index" .= (0 :: Int), "id" .= ("c" :: Text), "function" .= object ["name" .= ("NOW" :: Text)]]]]))
            , "[DONE]" ]
      take 1 (finishChunks st) `shouldBe` [StreamToolEnd (ToolCallId "c") (OpName "NOW") (object [])]

    it "reads reasoning as thinking" $ do
      (evs, _) <- decoded [toStrictJson (textDelta (object ["reasoning_content" .= ("hmm" :: Text)]))]
      evs `shouldBe` [StreamThinkingChunk "hmm"]

    it "skips a payload that is not JSON" $ do
      (evs, _) <- decoded ["not json", toStrictJson (textDelta (object ["content" .= ("ok" :: Text)]))]
      evs `shouldBe` [StreamTextChunk "ok"]

    it "fails on an error the provider sends inside the stream" $
      fst <$> decodeAll [toStrictJson (object ["error" .= object ["message" .= ("overloaded" :: Text)]])]
        `shouldSatisfy` isLeft

  describe "streamChatCompletion (against a local server)" $ do
    it "asks for a stream with usage and hands on each piece as it arrives" $ do
      let body = sse [ textDelta (object ["role" .= ("assistant" :: Text), "content" .= ("" :: Text)])
                     , textDelta (object ["content" .= ("Hel" :: Text)])
                     , textDelta (object ["content" .= ("lo" :: Text)])
                     , finishDelta "stop"
                     , object ["choices" .= ([] :: [Value]), "usage" .= object ["prompt_tokens" .= (3 :: Int), "completion_tokens" .= (2 :: Int)]] ]
                 <> "data: [DONE]\n\n"
      (req, (r, evs)) <- serveOnce (chunked "text/event-stream" [body]) runStream
      r `shouldBe` Right (StreamOutcome StopEnd (Usage 3 2))
      evs `shouldBe` [StreamTextChunk "Hel", StreamTextChunk "lo", StreamDone StopEnd (Usage 3 2)]
      let sent = decode (BL.fromStrict req) :: Maybe Value
      fieldOf "stream" sent `shouldBe` Just (Bool True)
      fieldOf "stream_options" sent `shouldBe` Just (object ["include_usage" .= True])

    it "finishes without usage when the provider sends none" $ do
      let body = sse [textDelta (object ["content" .= ("ok" :: Text)]), finishDelta "stop"] <> "data: [DONE]\n\n"
      (_, (r, _)) <- serveOnce (chunked "text/event-stream" [body]) runStream
      r `shouldBe` Right (StreamOutcome StopEnd (Usage 0 0))

    it "reads one JSON completion from a server that does not stream" $ do
      let completion = encode (object
            [ "id" .= ("x" :: Text), "object" .= ("chat.completion" :: Text), "created" .= (1 :: Int), "model" .= ("m" :: Text)
            , "choices" .= [object ["index" .= (0 :: Int), "finish_reason" .= ("stop" :: Text)
                , "message" .= object ["role" .= ("assistant" :: Text), "content" .= ("whole" :: Text)]]]
            , "usage" .= object ["prompt_tokens" .= (1 :: Int), "completion_tokens" .= (1 :: Int), "total_tokens" .= (2 :: Int)] ])
      (_, (r, evs)) <- serveOnce (withLength "application/json" (BL.toStrict completion)) runStream
      r `shouldBe` Right (StreamOutcome StopEnd (Usage 1 1))
      evs `shouldBe` [StreamTextChunk "whole", StreamDone StopEnd (Usage 1 1)]

    it "says the reply broke off when the connection drops midway, after handing on what came" $ do
      let start = sse [textDelta (object ["content" .= ("partial " :: Text)])]
      (_, (r, evs)) <- serveOnce (chunkedCut "text/event-stream" start) runStream
      evs `shouldBe` [StreamTextChunk "partial "]
      fmap classifyProviderError (either Just (const Nothing) r) `shouldBe` Just CauseReplyBrokeOff

    it "says the reply broke off when the body ends before the reply is finished" $ do
      let start = sse [textDelta (object ["content" .= ("partial " :: Text)])]
      (_, (r, _)) <- serveOnce (closeDelimited "text/event-stream" start) runStream
      fmap classifyProviderError (either Just (const Nothing) r) `shouldBe` Just CauseReplyBrokeOff

    it "says the reply broke off when a JSON completion is cut short" $ do
      (_, (r, _)) <- serveOnce (lengthCut "application/json" "{\"id\":\"x\",\"choi") runStream
      fmap classifyProviderError (either Just (const Nothing) r) `shouldBe` Just CauseReplyBrokeOff

    it "keeps a refused key a refused key" $ do
      (_, (r, _)) <- serveOnce (status 401 "{\"error\":{\"message\":\"bad\"}}") runStream
      fmap classifyProviderError (either Just (const Nothing) r) `shouldBe` Just CauseProviderKeyRejected

    it "says the provider could not be reached when nothing listens" $ do
      port <- freePort
      mgr <- newManager defaultManagerSettings
      r <- streamChatCompletion mgr ("http://127.0.0.1:" <> T.pack (show port) <> "/v1") (bearerHeaders "k") streamReq (\_ -> pure True)
      fmap classifyProviderError (either Just (const Nothing) r) `shouldBe` Just CauseProviderUnreachable

-- ── Helpers for the local-server tests ──────────────────────────────────────

streamReq :: CompletionRequest
streamReq = CompletionRequest
  { crModel = ModelId "m", crSystem = Nothing, crMessages = [textMsg User "hi"]
  , crTools = [], crToolChoice = ToolAuto, crMaxTokens = 64 }

-- | Stream 'streamReq' from the server at @port@, collecting the events.
runStream :: Int -> IO (Either Text StreamOutcome, [StreamEvent])
runStream port = do
  mgr <- newManager defaultManagerSettings
  seen <- newIORef []
  r <- streamChatCompletion mgr ("http://127.0.0.1:" <> T.pack (show port) <> "/v1") (bearerHeaders "k") streamReq
         (\e -> modifyIORef' seen (<> [e]) >> pure True)
  (,) r <$> readIORef seen

sse :: [Value] -> ByteString
sse = BS.concat . map (\v -> "data: " <> toStrictJson v <> "\n\n")

finishDelta :: Text -> Value
finishDelta r = object ["choices" .= [object ["index" .= (0 :: Int), "delta" .= object [], "finish_reason" .= r]]]

fieldOf :: Text -> Maybe Value -> Maybe Value
fieldOf k = \case
  Just (Object o) -> KM.lookup (Key.fromText k) o
  _ -> Nothing
