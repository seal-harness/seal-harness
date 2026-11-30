{-# LANGUAGE OverloadedStrings #-}
-- | The Problems list's file and its in-memory copy.
--
-- @\<state\>\/problems.jsonl@ is append-only and written only by the
-- gateway, through this handle. Each line is one 'Occurrence'; the list in
-- memory is 'replayOccurrences' of the lines, so a restart rebuilds exactly
-- what was saved. A line is on disk before the list in memory changes and
-- before anyone is told, so a change nobody saved is never announced.
--
-- No operation an agent runs has this handle: only the gateway's own turn and
-- schedule code records into it.
module Seal.Problems
  ( ProblemsHandle
  , openProblems
  , problemsLogPath
  , recordOccurrence
  , readProblemsState
  ) where

import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Exception (SomeException, catch)
import Control.Concurrent.STM (TVar, atomically, newTVarIO, readTVarIO, writeTVar)
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (mapMaybe)
import System.FilePath ((</>))

import Seal.Config.Paths (SealPaths (..))
import Seal.Problems.Model
import Seal.Util.AppendLog (appendLogLine, readLogLines, repairLogTail)

-- | The open Problems file.
data ProblemsHandle = ProblemsHandle
  { _problemsHandle_path :: !FilePath
  , _problemsHandle_lock :: !(MVar ())
    -- ^ One writer at a time: the check for an already-counted record and
    -- the append happen under it.
  , _problemsHandle_state :: !(TVar ProblemsState)
  , _problemsHandle_onChange :: !(ProblemsState -> IO ())
    -- ^ Told after each saved line, with the new list.
  }

-- | Where the Problems file lives.
problemsLogPath :: SealPaths -> FilePath
problemsLogPath paths = spState paths </> "problems.jsonl"

-- | Open the file at @path@ (a missing file is an empty list), end a torn
-- last line, and rebuild the list. Lines that don't decode are skipped.
openProblems :: FilePath -> (ProblemsState -> IO ()) -> IO ProblemsHandle
openProblems path onChange = do
  repairLogTail path
  rows <- readLogLines path
  let st = replayOccurrences (mapMaybe A.decodeStrict rows)
  ProblemsHandle path <$> newMVar () <*> newTVarIO st <*> pure onChange

-- | Save one occurrence and count it. Returns 'False', and saves nothing,
-- when its source record was already counted. A failed write throws and
-- leaves the list unchanged.
recordOccurrence :: ProblemsHandle -> Occurrence -> IO Bool
recordOccurrence h o =
  -- The listener runs under the lock too, so listeners see the changes in
  -- the order they were saved.
  withMVar (_problemsHandle_lock h) $ \() -> do
    st <- readTVarIO (_problemsHandle_state h)
    if hasRecord (_occurrence_record o) st
      then pure False
      else do
        result <- appendLogLine (_problemsHandle_path h) (BL.toStrict (A.encode o))
        case result of
          Left err -> ioError (userError err)
          Right () -> do
            let st' = applyOccurrence o st
            atomically (writeTVar (_problemsHandle_state h) st')
            -- A listener that fails can't undo the saved line.
            _problemsHandle_onChange h st' `catch` \(_ :: SomeException) -> pure ()
            pure True

-- | The list as saved so far.
readProblemsState :: ProblemsHandle -> IO ProblemsState
readProblemsState h = readTVarIO (_problemsHandle_state h)
