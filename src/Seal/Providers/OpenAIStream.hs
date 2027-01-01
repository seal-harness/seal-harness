{-# LANGUAGE OverloadedStrings #-}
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

data SseState = SseState
  { _sseState_partial :: !ByteString
  , _sseState_data :: ![ByteString]
  }

initialSseState :: SseState
initialSseState = SseState BS.empty []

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

data ToolAcc = ToolAcc
  { _toolAcc_id :: !Text
  , _toolAcc_given :: !Bool
  , _toolAcc_name :: !Text
  , _toolAcc_args :: ![Text]
  , _toolAcc_started :: !Bool
  }

data ChunkState = ChunkState
  { _chunkState_tools :: !(Map.Map (Int, Int) ToolAcc)
  , _chunkState_finish :: !(Maybe Text)
  , _chunkState_usage :: !(Maybe Usage)
  , _chunkState_done :: !Bool
  }

initialChunkState :: ChunkState
initialChunkState = ChunkState Map.empty Nothing Nothing False

replyComplete :: ChunkState -> Bool
replyComplete st = _chunkState_done st || isJust (_chunkState_finish st)

replyDone :: ChunkState -> Bool
replyDone = _chunkState_done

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

mapFinishReason :: Text -> StopReason
mapFinishReason r
  | r == "stop" = StopEnd
  | r == "tool_calls" = StopToolUse
  | r == "tool_use" = StopToolUse
  | r == "length" = StopMaxTokens
  | otherwise = StopOther r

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
