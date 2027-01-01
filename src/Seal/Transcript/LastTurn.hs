{-# LANGUAGE OverloadedStrings #-}
-- | Whether a session's most recent turn failed, read from its transcript.
--
-- A turn ends in one of two kinds of entry: a provider response (a reply,
-- a stop, the turn limit, or a tool step that later entries continue) or a
-- @turn-failure@ harness entry ('Seal.Transcript.InFlight' writes one for a
-- turn cut off when Seal stopped, too). The newest of these decides: a
-- failure means the last turn failed, a response means a later turn got
-- further than the failure did. Other entries (requests, compactions,
-- sub-agent completions) say nothing about how a turn ended.
--
-- This is what a session's "Failed" status shows; a later turn that ends
-- well clears it.
--
-- 'lastTurnCause' names the cause of that failure from the closed
-- 'Seal.Transcript.TurnFailure.FailureCause' vocabulary the entry carries —
-- never exception text, so a notice built from it cannot carry a secret.
module Seal.Transcript.LastTurn
  ( lastTurnFailed
  , lastTurnCause
  , sessionLastTurnFailed
  , sessionLastTurnCause
  , sessionsWithFailedLastTurn
  ) where

import Control.Monad (filterM)
import Data.Aeson qualified as A
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.List (find)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory)
import System.FilePath ((</>))

import Seal.Transcript.Entries (EntryKind (..), EntryRecord (..))
import Seal.Transcript.TurnFailure (FailureCause, TurnFailure (..))

-- | Whether the newest turn-ending entry of a transcript (oldest first) is a
-- failure.
lastTurnFailed :: [EntryRecord] -> Bool
lastTurnFailed = newestEndFailed . reverse

newestEndFailed :: [EntryRecord] -> Bool
newestEndFailed = maybe False isFailure . find endsTurn

-- | Does this entry end a turn? A provider response, or a failure.
endsTurn :: EntryRecord -> Bool
endsTurn e = erKind e == EKResponse || isFailure e

-- | A @turn-failure@ harness entry — the only entry that says a turn failed.
isFailure :: EntryRecord -> Bool
isFailure e = erKind e == EKHarness && erHarness e == Just "turn-failure"

-- | The closed-vocabulary cause of the newest turn-ending entry, when that
-- entry is a failure.
--
-- The entry carries the classified 'FailureCause' (never exception text),
-- and an entry whose payload cannot be decoded gives 'Nothing' rather than
-- guessing a cause.
lastTurnCause :: [EntryRecord] -> Maybe FailureCause
lastTurnCause = newestEndCause . reverse

newestEndCause :: [EntryRecord] -> Maybe FailureCause
newestEndCause es = do
  e <- find endsTurn es
  if isFailure e then failureCauseOf e else Nothing
  where
    failureCauseOf e = case Map.lookup "failure" (erMeta e) of
      Nothing -> Nothing
      Just v  -> case A.fromJSON v of
        A.Success f -> Just (tfCause (f :: TurnFailure))
        A.Error _   -> Nothing

-- | 'lastTurnFailed' for the session whose directory is given. Lines are
-- decoded from the end until one decides, so a long transcript costs a
-- read, not a full decode. A session without a transcript has not failed.
sessionLastTurnFailed :: FilePath -> IO Bool
sessionLastTurnFailed dir =
  maybe False newestEndFailed <$> newestEntriesFirst dir

-- | 'lastTurnCause' for the session whose directory is given. 'Nothing' when
-- the session's last turn did not fail (or there is no transcript).
sessionLastTurnCause :: FilePath -> IO (Maybe FailureCause)
sessionLastTurnCause dir =
  maybe Nothing newestEndCause <$> newestEntriesFirst dir

-- | A session's entries, newest first, decoded on demand — so a reader that
-- stops at the newest turn-ending entry never decodes the whole transcript.
newestEntriesFirst :: FilePath -> IO (Maybe [EntryRecord])
newestEntriesFirst dir = do
  let path = dir </> "entries.jsonl"
  exists <- doesFileExist path
  if not exists
    then pure Nothing
    else do
      bytes <- BS.readFile path
      let newestLineFirst = reverse (BC.lines bytes)
      pure (Just (mapMaybe A.decodeStrict newestLineFirst))

-- | The sessions under @root@ whose last turn failed, by directory name.
sessionsWithFailedLastTurn :: FilePath -> IO (Set Text)
sessionsWithFailedLastTurn root = do
  rootExists <- doesDirectoryExist root
  if not rootExists
    then pure Set.empty
    else do
      names <- listDirectory root
      failed <- filterM (sessionLastTurnFailed . (root </>)) names
      pure (Set.fromList (map T.pack failed))
