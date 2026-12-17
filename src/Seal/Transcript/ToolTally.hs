{-# LANGUAGE OverloadedStrings #-}
-- | The tally of one batch of tool calls: how many came back fine and how
-- many failed.
--
-- The agent loop calls 'tallyOf' with the tool uses of a response and the
-- results it dispatched for them, and records the tally in the results
-- entry's 'erMeta' under @toolCalls@. The gateway sums those per-entry
-- tallies in the @entries.jsonl@ read it already makes for the session
-- lists, so a session's figure covers the whole session and never depends
-- on how much of the transcript a browser has loaded.
--
-- 'isError' alone is not the failure rule: a command that exits non-zero
-- arrives with @is_error = false@ and an @[exit code: N]@ line
-- ('Seal.Tools.Exec.Types.formatExitResult'). The transcript's step rows
-- treat that as a failure too, and the two must agree.
module Seal.Transcript.ToolTally
  ( ToolTally (..)
  , tallyOf
  , withTally
  , tallyFromMeta
  , sumTallies
  , exitCodeAt
  , countKey
  ) where

import Data.Aeson (Value (..))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Text.Read (readMaybe)

import Seal.Core.Types (OpName (..), ToolCallId (..))
import Seal.Providers.Class (ContentBlock (..), ToolResultPart (..))

-- | One batch's counts: how many calls came back fine, how many failed.
data ToolTally = ToolTally
  { ttOk     :: !Int
  , ttFailed :: !Int
  } deriving stock (Eq, Show)

-- | The 'erMeta' key the tally is recorded under. Not @tools@: that word is
-- already the envelope's tool-definition array in @entries.jsonl@.
countKey :: Key.Key
countKey = Key.fromText "toolCalls"

-- | The tools a person owns rather than the agent: a question and a message.
-- Neither is a step in the transcript, so neither counts.
personOps :: Set OpName
personOps = Set.fromList [OpName "ASK_HUMAN", OpName "SHOW_HUMAN"]

-- | The tally of one batch: the tool uses the model made and the results
-- dispatched for them.
--
-- `interrupted` names the calls the loop reported as interrupted (a stop
-- arrived while they ran). They are skipped entirely — neither a success
-- nor a failure — because they never came back. The calls beside them did
-- come back and are counted.
--
-- A use is paired with the result carrying its own id, so the order of the
-- two lists does not matter. A use with no result is not counted, and a
-- result with no use is ignored.
tallyOf :: Set ToolCallId -> [ContentBlock] -> [ContentBlock] -> ToolTally
tallyOf interrupted uses results =
  foldl' count (ToolTally 0 0) (uses >>= pairOf)
  where
    resultsById = Map.fromList [ (i, r) | CbToolResult i parts isErr <- results, let r = (parts, isErr) ]
    pairOf (CbToolUse i name _)
      | name `Set.member` personOps = []
      | i `Set.member` interrupted = []
      | otherwise = maybe [] (\(parts, isErr) -> [(parts, isErr)]) (Map.lookup i resultsById)
    pairOf _ = []
    count t (parts, isErr)
      | isErr || maybe False (/= 0) (exitCodeAt (resultText parts)) = t { ttFailed = ttFailed t + 1 }
      | otherwise = t { ttOk = ttOk t + 1 }

-- | A result's text, its parts joined as the transcript joins them.
resultText :: [ToolResultPart] -> Text
resultText parts = T.intercalate "\n" [ t | TrpText t <- parts ]

-- | The exit code a formatted exec result ends with, when it ends with one.
-- The same rule the transcript's step rows apply: the last non-empty line,
-- which is the @[exit code: N]@ annotation
-- ('Seal.Tools.Exec.Types.formatExitResult').
exitCodeAt :: Text -> Maybe Int
exitCodeAt text =
  case reverse (filter (not . T.null) (map T.strip (T.lines text))) of
    (lastLine : _) -> readCode lastLine
    [] -> Nothing
  where
    readCode line = case T.stripPrefix "[exit code:" line >>= T.stripSuffix "]" of
      Nothing -> Nothing
      Just digits -> readMaybe (T.unpack (T.strip digits))

-- | Adds the tally to an entry's meta, under 'countKey'. A batch that
-- counted nothing leaves the map exactly as it was, so a request entry with
-- no tool calls keeps an empty meta and @Nothing@ keeps meaning "no tally
-- recorded".
withTally :: ToolTally -> Map Text Value -> Map Text Value
withTally t meta
  | ttOk t + ttFailed t == 0 = meta
  | otherwise = Map.insert (Key.toText countKey) value meta
  where
    value = Object (KeyMap.fromList [ (Key.fromText "ok", Number (fromIntegral (ttOk t)))
                                    , (Key.fromText "failed", Number (fromIntegral (ttFailed t)))
                                    ])

-- | The tally recorded on one entry's meta. Total: anything malformed — a
-- missing key, a non-object, a count that is not a non-negative integer —
-- is @Nothing@ rather than an exception, so one damaged line in
-- @entries.jsonl@ cannot fail a whole session listing.
tallyFromMeta :: Map Text Value -> Maybe ToolTally
tallyFromMeta meta = do
  Object o <- Map.lookup (Key.toText countKey) meta
  ok <- count (KeyMap.lookup (Key.fromText "ok") o)
  failed <- count (KeyMap.lookup (Key.fromText "failed") o)
  pure (ToolTally ok failed)
  where
    count (Just (Number n)) = toCount n
    count _ = Nothing
    -- A count is a non-negative whole number. Anything else (a negative, a
    -- fraction, a string) is not a tally.
    toCount n
      | n < 0 = Nothing
      | fromIntegral i == n = Just i
      | otherwise = Nothing
      where
        i = floor n :: Int

-- | Every batch's tally, summed: a session's figures.
sumTallies :: [ToolTally] -> Maybe ToolTally
sumTallies [] = Nothing
sumTallies ts = Just (foldl' add (ToolTally 0 0) ts)
  where
    add a b = ToolTally (ttOk a + ttOk b) (ttFailed a + ttFailed b)
