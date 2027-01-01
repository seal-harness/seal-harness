{-# LANGUAGE OverloadedStrings #-}
module Seal.Transcript.ToolTally
  ( ToolTally (..)
  , tallyOf
  , withTally
  , tallyFromMeta
  , sumTallies
  , countKey
  ) where

import Data.Aeson (ToJSON (..), Value (..), object, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)

import Seal.Core.Types (OpName (..), ToolCallId (..))
import Seal.Providers.Class (ContentBlock (..))

data ToolTally = ToolTally
  { ttOk     :: !Int
  , ttFailed :: !Int
  } deriving stock (Eq, Show)

instance ToJSON ToolTally where
  toJSON t = object ["ok" .= ttOk t, "failed" .= ttFailed t]

countKey :: Key.Key
countKey = Key.fromText "toolCalls"

personOps :: Set OpName
personOps = Set.fromList [OpName "ASK_HUMAN", OpName "SHOW_HUMAN"]

tallyOf :: Set ToolCallId -> [ContentBlock] -> [ContentBlock] -> ToolTally
tallyOf interrupted uses results =
  foldl' count (ToolTally 0 0) (uses >>= pairOf)
  where
    resultsById = Map.fromList [ (i, isErr) | CbToolResult i _ isErr <- results ]
    pairOf (CbToolUse i name _)
      | name `Set.member` personOps = []
      | i `Set.member` interrupted = []
      | otherwise = maybe [] pure (Map.lookup i resultsById)
    pairOf _ = []
    count t isErr
      | isErr = t { ttFailed = ttFailed t + 1 }
      | otherwise = t { ttOk = ttOk t + 1 }

withTally :: ToolTally -> Map Text Value -> Map Text Value
withTally t meta
  | ttOk t + ttFailed t == 0 = meta
  | otherwise = Map.insert (Key.toText countKey) (toJSON t) meta

tallyFromMeta :: Map Text Value -> Maybe ToolTally
tallyFromMeta meta = do
  Object o <- Map.lookup (Key.toText countKey) meta
  ok <- count (KeyMap.lookup (Key.fromText "ok") o)
  failed <- count (KeyMap.lookup (Key.fromText "failed") o)
  pure (ToolTally ok failed)
  where
    count (Just (Number n)) = toCount n
    count _ = Nothing
    toCount n
      | n < 0 = Nothing
      | fromIntegral i == n = Just i
      | otherwise = Nothing
      where
        i = floor n :: Int

sumTallies :: [ToolTally] -> Maybe ToolTally
sumTallies [] = Nothing
sumTallies ts = Just (foldl' add (ToolTally 0 0) ts)
  where
    add a b = ToolTally (ttOk a + ttOk b) (ttFailed a + ttFailed b)
