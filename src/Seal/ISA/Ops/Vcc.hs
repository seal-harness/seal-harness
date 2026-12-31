{-# LANGUAGE OverloadedStrings #-}
-- | VCC_RECALL (Trusted, read-only): recall earlier messages from the
-- current session's raw @conversation.jsonl@, including anything dropped
-- by compaction.
--
-- Ported from @sting8k\/pi-vcc@ (MIT License, Copyright (c) 2026 sting8k).
-- The @#N@ indices are the session's 0-based conversation line numbers, the
-- same refs VCC summaries emit.
module Seal.ISA.Ops.Vcc
  ( vccRecallOp
  ) where

import Control.Exception (IOException, try)
import Control.Monad.IO.Class (liftIO)
import Data.Aeson (Value (..), object, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as BS
import Data.Char (isDigit)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import System.Directory (doesFileExist)
import System.FilePath ((</>))

import Seal.Agent.VccRecall
  ( RecallRequest (..), defaultRequest, runRecall )
import Seal.Config.Paths (SealPaths, sessionReadDir)
import Seal.Core.Types (OpName (..), SessionId, TrustLevel (..))
import Seal.ISA.Opcode (Opcode (..), OpResult (..))
import Seal.Providers.Class (ToolResultPart (..))
import Seal.Transcript.Conv (readConversation)

-- | The VCC recall opcode for one session. Reads @conversation.jsonl@ from
-- the session's resolved directory on every call, so it sees the current
-- turn and never holds stale history.
vccRecallOp :: SealPaths -> SessionId -> Opcode
vccRecallOp paths sid = TrustedOpcode
  { toName = OpName "VCC_RECALL"
  , toTrust = Trusted
  , toDesc =
      "Recall earlier parts of this session, including anything dropped by compaction. \
      \Pick one per call: query (keyword search, 5 results per page), range:[from,to] \
      \(entries in order, 20 per page), expand:[N] (full text), mode:'touched' (files \
      \worked on), or query '#N:path' (file content from entry N; '#N:path:full' for \
      \all lines). Add page for the next page. #N is the number shown in summary refs \
      \like (#12), counting conversation messages from 0. One result is capped at 50 KB."
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          [ Key.fromText "query" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("What to recall, in plain keywords. Multi-word queries are ranked by relevance. '#N:path' instead shows a file's content from entry N." :: Text)
              ]
          , Key.fromText "range" .= object
              [ "type" .= ("array" :: Text)
              , "items" .= object ["type" .= ("integer" :: Text)]
              , "minItems" .= (2 :: Int)
              , "maxItems" .= (2 :: Int)
              , "description" .= ("[from, to]: every entry from #from to #to (inclusive) in order, 20 per page." :: Text)
              ]
          , Key.fromText "expand" .= object
              [ "type" .= ("array" :: Text)
              , "items" .= object ["type" .= ("integer" :: Text)]
              , "description" .= ("#N indices to return full content for (from summary refs like (#12) or recall results)." :: Text)
              ]
          , Key.fromText "page" .= object
              [ "type" .= ("integer" :: Text)
              , "description" .= ("Page number (1-based) for query, range or touched results. Default: 1." :: Text)
              ]
          , Key.fromText "scope" .= object
              [ "type" .= ("string" :: Text)
              , "enum" .= (["lineage", "all"] :: [Text])
              , "description" .= ("Accepted for pi-vcc compatibility; Seal sessions have one transcript." :: Text)
              ]
          , Key.fromText "mode" .= object
              [ "type" .= ("string" :: Text)
              , "enum" .= (["hybrid", "touched"] :: [Text])
              , "description" .= ("hybrid (default) = normal recall; touched = files worked on, by path, with entry indices." :: Text)
              ]
          ]
      ]
  , toOutSchema = object []
  , toAuthorize = const (Right ())
  , toBlocking = False
  , toRun = \_ input -> do
      let request = parseRequest input
      dir <- liftIO (sessionReadDir paths sid)
      let convPath = dir </> "conversation.jsonl"
      exists <- liftIO (doesFileExist convPath)
      msgs <- if exists
        then liftIO $ do
          res <- try @IOException (BS.readFile convPath)
          pure $ case res of
            Left _ -> []
            Right bs -> readConversation bs
        else pure []
      let rendered = runRecall msgs request
      pure (OpResult [TrpText rendered] False
              (object ["entries" .= length msgs, "mode" .= modeOf request]))
  }
  where
    modeOf r = fromMaybe "hybrid" (_recallRequest_mode r)

parseRequest :: Value -> RecallRequest
parseRequest v =
  defaultRequest
    { _recallRequest_query = queryField v
    , _recallRequest_range = rangeField v
    , _recallRequest_expand = fromMaybe [] (expandField v)
    , _recallRequest_page = max 1 (fromMaybe 1 (intField v "page"))
    , _recallRequest_mode = textField v "mode"
    }

queryField :: Value -> Maybe Text
queryField = textFieldOpt "query"

textField :: Value -> Text -> Maybe Text
textField v key = textFieldOpt key v

textFieldOpt :: Text -> Value -> Maybe Text
textFieldOpt key v = case v of
  Object o -> case KeyMap.lookup (Key.fromText key) o of
    Just (String s) -> Just s
    _ -> Nothing
  _ -> Nothing

intField :: Value -> Text -> Maybe Int
intField v key = case v of
  Object o -> case KeyMap.lookup (Key.fromText key) o of
    Just (Number n) -> toInt n
    _ -> Nothing
  _ -> Nothing

rangeField :: Value -> Maybe (Int, Int)
rangeField v = case KeyMap.lookup "range" obj of
  Just (Array arr) -> case [i | Number n <- foldr (:) [] arr, Just i <- [toInt n]] of
    [a, b] -> Just (a, b)
    _ -> Nothing
  Just (String s) -> case T.splitOn "," (T.strip (T.takeWhile (/= ']') (T.drop 1 (T.strip s)))) of
    [a, b] -> (,) <$> readIntText a <*> readIntText b
    _ -> Nothing
  _ -> Nothing
  where
    obj = case v of
      Object o -> o
      _ -> KeyMap.empty

expandField :: Value -> Maybe [Int]
expandField v = case KeyMap.lookup "expand" obj of
  Just (Array arr) -> Just [i | Number n <- foldr (:) [] arr, Just i <- [toInt n]]
  Just (Number n) -> (: []) <$> toInt n
  _ -> Nothing
  where
    obj = case v of
      Object o -> o
      _ -> KeyMap.empty

toInt :: RealFrac a => a -> Maybe Int
toInt n =
  let i = round n
  in if fromIntegral i == n then Just i else Nothing

readIntText :: Text -> Maybe Int
readIntText raw =
  let s = T.strip (T.dropWhile (== '#') (T.strip raw))
  in if not (T.null s) && T.all isDigit s
       then Just (foldl' (\acc c -> acc * 10 + (fromEnum c - fromEnum '0')) 0 (T.unpack s))
       else Nothing

