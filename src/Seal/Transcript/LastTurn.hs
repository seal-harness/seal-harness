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
-- This is what a session's "Failed" status shows. The Problems list keeps
-- every unresolved failure on its own; a later turn that ends well clears
-- the status, not the problem.
module Seal.Transcript.LastTurn
  ( lastTurnFailed
  , sessionLastTurnFailed
  , sessionsWithFailedLastTurn
  ) where

import Control.Monad (filterM)
import Data.Aeson qualified as A
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.List (find)
import Data.Maybe (mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory)
import System.FilePath ((</>))

import Seal.Transcript.Entries (EntryKind (..), EntryRecord (..))

-- | Whether the newest turn-ending entry of a transcript (oldest first) is a
-- failure.
lastTurnFailed :: [EntryRecord] -> Bool
lastTurnFailed = newestEndFailed . reverse

newestEndFailed :: [EntryRecord] -> Bool
newestEndFailed = maybe False isFailure . find endsTurn
  where
    endsTurn e = erKind e == EKResponse || isFailure e
    isFailure e = erKind e == EKHarness && erHarness e == Just "turn-failure"

-- | 'lastTurnFailed' for the session whose directory is given. Lines are
-- decoded from the end until one decides, so a long transcript costs a
-- read, not a full decode. A session without a transcript has not failed.
sessionLastTurnFailed :: FilePath -> IO Bool
sessionLastTurnFailed dir = do
  let path = dir </> "entries.jsonl"
  exists <- doesFileExist path
  if not exists
    then pure False
    else do
      bytes <- BS.readFile path
      -- Reversed before decoding, so only the lines read are decoded.
      let newestFirst = reverse (BC.lines bytes)
      pure (newestEndFailed (mapMaybe A.decodeStrict newestFirst))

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
