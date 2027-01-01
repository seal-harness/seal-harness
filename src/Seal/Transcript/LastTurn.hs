{-# LANGUAGE OverloadedStrings #-}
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

lastTurnFailed :: [EntryRecord] -> Bool
lastTurnFailed = newestEndFailed . reverse

newestEndFailed :: [EntryRecord] -> Bool
newestEndFailed = maybe False isFailure . find endsTurn

endsTurn :: EntryRecord -> Bool
endsTurn e = erKind e == EKResponse || isFailure e

isFailure :: EntryRecord -> Bool
isFailure e = erKind e == EKHarness && erHarness e == Just "turn-failure"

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

sessionLastTurnFailed :: FilePath -> IO Bool
sessionLastTurnFailed dir =
  maybe False newestEndFailed <$> newestEntriesFirst dir

sessionLastTurnCause :: FilePath -> IO (Maybe FailureCause)
sessionLastTurnCause dir =
  maybe Nothing newestEndCause <$> newestEntriesFirst dir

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

sessionsWithFailedLastTurn :: FilePath -> IO (Set Text)
sessionsWithFailedLastTurn root = do
  rootExists <- doesDirectoryExist root
  if not rootExists
    then pure Set.empty
    else do
      names <- listDirectory root
      failed <- filterM (sessionLastTurnFailed . (root </>)) names
      pure (Set.fromList (map T.pack failed))
