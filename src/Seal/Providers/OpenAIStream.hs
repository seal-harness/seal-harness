{-# LANGUAGE OverloadedStrings #-}
-- | Reading a streamed OpenAI-compatible chat completion.
--
-- With @"stream": true@ the endpoint answers with server-sent events: one
-- @data: {json}@ line per chunk, a blank line after each event, and a final
-- @data: [DONE]@. Each chunk carries a @delta@: a piece of text, a piece of
-- reasoning, or a piece of one or more tool calls (keyed by @index@, with the
-- id and name in the first piece and the JSON arguments split across later
-- ones). The last chunks carry the @finish_reason@ and, when asked for with
-- @stream_options.include_usage@ and the provider supports it, the usage.
--
-- Two pure layers, so the HTTP loop in 'Seal.Providers.OpenRouter' only moves
-- bytes: 'feedSse' cuts bytes into event payloads (however the network split
-- them), and 'decodeChunk' turns one payload into 'StreamEvent's, carrying the
-- tool calls in progress in a 'ChunkState'. 'finishChunks' closes the reply.
module Seal.Providers.OpenAIStream
  ( SseState
  , initialSseState
  , feedSse
  , finishSse
  , ChunkState
  , initialChunkState
  , decodeChunk
  , replyComplete
  , replyDone
  , finishChunks
  , mapFinishReason
  ) where

import Data.Aeson (Object, Result (Success), Value (..), eitherDecodeStrict, fromJSON, object)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Either (fromRight)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Vector qualified as V

import Seal.Core.Types (OpName (OpName), ToolCallId (ToolCallId))
import Seal.Providers.Class (StopReason (..), StreamEvent (..), Usage (..))

-- Server-sent events ---------------------------------------------------------

-- | Bytes of an unfinished line, and the data lines of the event being read.
data SseState = SseState
  { _sseState_partial :: !ByteString
  , _sseState_data :: ![ByteString]
    -- ^ newest first
  }

initialSseState :: SseState
initialSseState = SseState BS.empty []

-- | Feed bytes as they arrive; returns the data of every event they finish.
-- Comment lines (@:@) and other fields (@event:@, @id:@, @retry:@) are
-- skipped; an event's data lines are joined with a newline.
feedSse :: SseState -> ByteString -> (SseState, [ByteString])
feedSse (SseState partial pending) bytes =
  let pieces = BC.split '\n' (partial <> bytes)
      complete = take (length pieces - 1) pieces
      rest = lastOr BS.empty pieces
      (pending', out) = foldl' step (pending, []) complete
  in (SseState rest pending', reverse out)
  where
    step (acc, out) raw =
      let line = fromMaybe raw (BS.stripSuffix "\r" raw)
      in if BS.null line
           then ([], maybe out (: out) (dispatch acc))
           else (maybe acc (: acc) (dataOf line), out)

-- | At the end of the body: the last event, even without its blank line.
finishSse :: SseState -> [ByteString]
finishSse (SseState partial pending) =
  let line = fromMaybe partial (BS.stripSuffix "\r" partial)
      acc = maybe pending (: pending) (if BS.null line then Nothing else dataOf line)
  in maybe [] pure (dispatch acc)

dataOf :: ByteString -> Maybe ByteString
dataOf line = do
  v <- BS.stripPrefix "data:" line
  pure (fromMaybe v (BS.stripPrefix " " v))

dispatch :: [ByteString] -> Maybe ByteString
dispatch [] = Nothing
dispatch acc = Just (BS.intercalate "\n" (reverse acc))

lastOr :: a -> [a] -> a
lastOr = foldl' (\_ x -> x)

-- Chunks ---------------------------------------------------------------------

-- | One tool call being assembled.
data ToolAcc = ToolAcc
  { _toolAcc_id :: !Text
  , _toolAcc_given :: !Bool
    -- ^ whether the id came from the provider (else it is made up from the index)
  , _toolAcc_name :: !Text
  , _toolAcc_args :: ![Text]
    -- ^ argument pieces, newest first
  , _toolAcc_started :: !Bool
    -- ^ whether 'StreamToolStart' went out (it waits for the name)
  }

-- | What the reply has said so far that is needed to close it.
data ChunkState = ChunkState
  { _chunkState_tools :: !(Map.Map (Int, Int) ToolAcc)
    -- ^ keyed by the provider's index, then by the order of the calls at it
  , _chunkState_finish :: !(Maybe Text)
  , _chunkState_usage :: !(Maybe Usage)
  , _chunkState_done :: !Bool
    -- ^ @[DONE]@ arrived
  }

initialChunkState :: ChunkState
initialChunkState = ChunkState Map.empty Nothing Nothing False

-- | Whether the reply said it was finished: a @finish_reason@ or @[DONE]@.
-- A body that ends before either broke off.
replyComplete :: ChunkState -> Bool
replyComplete st = _chunkState_done st || isJust (_chunkState_finish st)

-- | Whether @[DONE]@ arrived: nothing more follows.
replyDone :: ChunkState -> Bool
replyDone = _chunkState_done

-- | Decode one event's data. A payload that is not JSON is skipped; an
-- @error@ object (sent by some providers mid-reply) fails the reply.
decodeChunk :: ChunkState -> ByteString -> Either Text (ChunkState, [StreamEvent])
decodeChunk st payload
  | BC.strip payload == "[DONE]" = Right (st { _chunkState_done = True }, [])
  | otherwise = case eitherDecodeStrict payload of
      Right (Object o) -> decodeObject st o
      _ -> Right (st, [])

decodeObject :: ChunkState -> Object -> Either Text (ChunkState, [StreamEvent])
decodeObject st o
  | Just err <- field "error" o, err /= Null =
      Left ("the provider reported an error during the reply: " <> T.take 300 (errorText err))
  | otherwise =
      let st1 = maybe st (\u -> st { _chunkState_usage = Just u }) (field "usage" o >>= usageOf)
          choice = case field "choices" o of
            Just (Array cs) | Just (Object c) <- cs V.!? 0 -> Just c
            _ -> Nothing
      in Right (maybe (st1, []) (decodeChoice st1) choice)
  where
    errorText = \case
      Object e | Just (String m) <- field "message" e -> m
      String m -> m
      _ -> "no message"

decodeChoice :: ChunkState -> Object -> (ChunkState, [StreamEvent])
decodeChoice st c =
  let st1 = case field "finish_reason" c of
        Just (String r) -> st { _chunkState_finish = Just r }
        _ -> st
      delta = case field "delta" c of
        Just (Object d) -> d
        _ -> KeyMap.empty
      thinking = [ StreamThinkingChunk t
                 | k <- ["reasoning_content", "reasoning"]
                 , Just (String t) <- [field k delta], not (T.null t) ]
      texts = [ StreamTextChunk t | Just (String t) <- [field "content" delta], not (T.null t) ]
      calls = case field "tool_calls" delta of
        Just (Array tcs) -> zip [0 ..] (V.toList tcs)
        _ -> []
      (st2, toolEvents) = foldl' toolStep (st1, []) calls
  in (st2, thinking <> texts <> toolEvents)

-- | Add one tool-call piece; @pos@ stands in for a missing @index@. A piece
-- that brings an id other than the one its index's call has starts a new
-- call at that index: some servers send each complete call as its own
-- chunk, every one at index 0.
toolStep :: (ChunkState, [StreamEvent]) -> (Int, Value) -> (ChunkState, [StreamEvent])
toolStep (st, evs) (pos, Object tc) =
  let idx = fromMaybe pos (field "index" tc >>= intOf)
      fn = case field "function" tc of
        Just (Object f) -> f
        _ -> KeyMap.empty
      str k obj = case field k obj of
        Just (String t) -> Just t
        _ -> Nothing
      givenId = case str "id" tc of
        Just i | not (T.null i) -> Just i
        _ -> Nothing
      latest = case Map.lookupLE (idx, maxBound) (_chunkState_tools st) of
        Just (k@(i, _), acc) | i == idx -> Just (k, acc)
        _ -> Nothing
      (key, old) = case latest of
        Just ((_, n), acc)
          | Just i <- givenId, _toolAcc_given acc, i /= _toolAcc_id acc -> ((idx, n + 1), Nothing)
          | otherwise -> ((idx, n), Just acc)
        Nothing -> ((idx, 0), Nothing)
      acc0 = fromMaybe (ToolAcc ("call_" <> T.pack (show idx)) False "" [] False) old
      acc1 = case (givenId, _toolAcc_given acc0) of
        (Just i, False) -> acc0 { _toolAcc_id = i, _toolAcc_given = True }
        _ -> acc0
      acc1' = acc1 { _toolAcc_name = _toolAcc_name acc1 <> fromMaybe "" (str "name" fn) }
      piece = fromMaybe "" (str "arguments" fn)
      startNow = not (_toolAcc_started acc1') && not (T.null (_toolAcc_name acc1'))
      started = _toolAcc_started acc1' || startNow
      acc2 = acc1' { _toolAcc_args = if T.null piece then _toolAcc_args acc1' else piece : _toolAcc_args acc1'
                   , _toolAcc_started = started }
      tcid = ToolCallId (_toolAcc_id acc2)
      new = [ StreamToolStart tcid (OpName (_toolAcc_name acc2)) | startNow ]
         <> [ StreamToolDelta tcid piece | started, not (T.null piece) ]
  in (st { _chunkState_tools = Map.insert key acc2 (_chunkState_tools st) }, evs <> new)
toolStep acc _ = acc

-- | The events that close a complete reply: each tool call with its parsed
-- arguments (in index order), then 'StreamDone'.
finishChunks :: ChunkState -> [StreamEvent]
finishChunks st =
  [ StreamToolEnd (ToolCallId (_toolAcc_id t)) (OpName (_toolAcc_name t)) (argsOf t)
  | t <- Map.elems (_chunkState_tools st) ]
  <> [StreamDone stop (fromMaybe (Usage 0 0) (_chunkState_usage st))]
  where
    stop = case _chunkState_finish st of
      Just r -> mapFinishReason r
      Nothing | Map.null (_chunkState_tools st) -> mapFinishReason "stop"
              | otherwise -> mapFinishReason "tool_calls"
    argsOf t = case T.strip (T.concat (reverse (_toolAcc_args t))) of
      "" -> object []
      raw -> fromRight Null (eitherDecodeStrict (TE.encodeUtf8 raw))

-- | Map a finish-reason string to our 'StopReason'. OpenAI-compatible
-- endpoints follow the OpenAI convention (@stop@ / @length@ / @tool_calls@);
-- an unrecognized value (including @content_filter@) maps to 'StopOther'
-- rather than failing — the caller can still use the partial response.
mapFinishReason :: Text -> StopReason
mapFinishReason r
  | r == "stop" = StopEnd
  | r == "tool_calls" = StopToolUse
  | r == "tool_use" = StopToolUse
  | r == "length" = StopMaxTokens
  | otherwise = StopOther r

-- Helpers --------------------------------------------------------------------

field :: Text -> Object -> Maybe Value
field k = KeyMap.lookup (Key.fromText k)

intOf :: Value -> Maybe Int
intOf v = case fromJSON v of
  Success i -> Just i
  _ -> Nothing

usageOf :: Value -> Maybe Usage
usageOf = \case
  Object u -> case mapMaybe (\k -> field k u >>= intOf) ["prompt_tokens", "completion_tokens"] of
    [i, o] -> Just (Usage i o)
    _ -> Nothing
  _ -> Nothing
