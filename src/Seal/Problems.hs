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
  , recordingCronStore
  , reconcileProblems
  , importWindow
  ) where

import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Exception (SomeException, catch)
import Control.Monad (filterM, forM, void, when)
import Control.Concurrent.STM (TVar, atomically, newTVarIO, readTVarIO, writeTVar)
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.Foldable (for_)
import Data.Map.Strict qualified as Map
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Maybe (mapMaybe)
import Data.Text qualified as T
import Data.Time (NominalDiffTime, UTCTime, addUTCTime)
import System.Directory (doesDirectoryExist, doesFileExist, getModificationTime, listDirectory)
import System.FilePath ((</>))

import Seal.Config.Paths (SealPaths (..), sessionsRoot)
import Seal.Cron.Scheduler (cronStaleAfterSeconds, maxConsecutiveFailures, maxRetainedRuns, reconcileMessage)
import Seal.Cron.Store (CronStore (..))
import Seal.Cron.Types (CronJob (..), CronRun (..), CronRunStatus (..))
import Seal.Session.Meta (SessionMeta (..))
import Seal.Transcript.Entries (EntryRecord (..))
import Seal.Problems.Model
import Seal.Util.AppendLog (appendLogLine, createLog, readLogLines, repairLogTail)

-- | The open Problems file.
data ProblemsHandle = ProblemsHandle
  { _problemsHandle_path :: !FilePath
  , _problemsHandle_lock :: !(MVar ())
    -- ^ One writer at a time: the check for an already-counted record and
    -- the append happen under it.
  , _problemsHandle_state :: !(TVar ProblemsState)
  , _problemsHandle_onChange :: !(ProblemsState -> IO ())
    -- ^ Told after each saved line, with the new list.
  , _problemsHandle_existed :: !Bool
    -- ^ Whether the file was there when it was opened. When it wasn't, the
    -- start-up scan imports the existing failures.
  }

-- | Where the Problems file lives.
problemsLogPath :: SealPaths -> FilePath
problemsLogPath paths = spState paths </> "problems.jsonl"

-- | Open the file at @path@ (a missing file is an empty list), end a torn
-- last line, and rebuild the list. Lines that don't decode are skipped.
openProblems :: FilePath -> (ProblemsState -> IO ()) -> IO ProblemsHandle
openProblems path onChange = do
  existed <- doesFileExist path
  repairLogTail path
  rows <- readLogLines path
  let st = replayOccurrences (mapMaybe A.decodeStrict rows)
  ProblemsHandle path <$> newMVar () <*> newTVarIO st <*> pure onChange <*> pure existed

-- | Save one occurrence and count it. Returns 'False', and saves nothing,
-- when its source record was already counted. A failed write throws and
-- leaves the list unchanged.
recordOccurrence :: ProblemsHandle -> Occurrence -> IO Bool
recordOccurrence h = saveOccurrence h True

-- | 'recordOccurrence', telling the listener or not.
saveOccurrence :: ProblemsHandle -> Bool -> Occurrence -> IO Bool
saveOccurrence h announce o =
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
            when announce $
              _problemsHandle_onChange h st' `catch` \(_ :: SomeException) -> pure ()
            pure True

-- | The list as saved so far.
readProblemsState :: ProblemsHandle -> IO ProblemsState
readProblemsState h = readTVarIO (_problemsHandle_state h)

-- | The schedule store the scheduler uses, recording the failures a run row
-- shows by itself: a run that could not start, a run cut off when Seal
-- stopped, and the schedule being switched off after repeated failures. A
-- run whose turn failed is recorded by the turn. Only rows that become
-- failed through this store are recorded, never older ones. A failure to
-- record is ignored here: the run row is still the record of what happened.
recordingCronStore :: ProblemsHandle -> CronStore -> CronStore
recordingCronStore h store = store
  { csUpdateRun = \jid f -> do
      before <- csListRuns store jid maxRetainedRuns
      csUpdateRun store jid f
      after <- csListRuns store jid maxRetainedRuns
      mJob <- csRead store jid
      let wasFailed = Map.fromList [ (crStartedAt r, crStatus r == CrFailed) | r <- before ]
          newlyFailed = [ r | r <- after, crStatus r == CrFailed
                            , not (Map.findWithDefault False (crStartedAt r) wasFailed) ]
      for_ mJob $ \job -> for_ newlyFailed $ \run ->
        for_ (runOccurrence reconcileMessage job run) record
  , csModify = \jid f -> do
      before <- csRead store jid
      csModify store jid f
      after <- csRead store jid
      runs <- csListRuns store jid maxConsecutiveFailures
      case (before, after) of
        (Just b, Just a) ->
          for_ (switchedOffAfter maxConsecutiveFailures b a runs) $ \run ->
            record (switchOffOccurrence a run)
        _ -> pure ()
  }
  where
    record o = void (recordOccurrence h o) `catch` \(_ :: SomeException) -> pure ()

-- | How far back the start-up scan looks: 30 days.
importWindow :: NominalDiffTime
importWindow = 30 * 86400

-- | Bring the list up to date with the existing records, once at start-up:
-- add any failure from the last 30 days that a session's transcript or a
-- schedule's run rows show but the list doesn't. After a crash between a
-- source record and its line, this puts the line back; the first time the
-- list is opened, it imports the existing failures, marked as imported.
-- Nobody is told: these are not new failures. Returns how many were added.
--
-- Only sessions whose transcript changed in those 30 days are read.
reconcileProblems :: ProblemsHandle -> SealPaths -> CronStore -> UTCTime -> IO Int
reconcileProblems h paths store now = do
  let since = addUTCTime (negate importWindow) now
      importing = not (_problemsHandle_existed h)
  jobs <- csList store False
  jobRuns <- concat <$> forM jobs (\job ->
    map (job,) <$> csListRuns store (cjId job) maxRetainedRuns)
  let recent = filter ((>= since) . crStartedAt . snd) jobRuns
      runOccs = [ o | (job, r) <- recent, Just o <- [runOccurrence reconcileMessage job r] ]
  sids <- changedSessions paths since
  entryOccs <- concat <$> forM sids (\sid -> do
    entries <- readFailureEntries (sessionsRoot paths </> T.unpack sid </> "entries.jsonl")
    mProvider <- sessionProvider (sessionsRoot paths </> T.unpack sid </> "session.json")
    pure [ o | e <- entries, erTimestamp e >= since
             , Just o <- [entryOccurrence (fromIntegral cronStaleAfterSeconds) jobRuns sid mProvider e] ])
  added <- forM (entryOccs <> runOccs) $ \o ->
    saveOccurrence h False o { _occurrence_imported = importing }
  -- Mark the first import done even when there was nothing to import.
  createLog (_problemsHandle_path h)
  pure (length (filter id added))

-- | The top-level sessions whose transcript changed at or after @since@.
changedSessions :: SealPaths -> UTCTime -> IO [T.Text]
changedSessions paths since = do
  let root = sessionsRoot paths
  rootExists <- doesDirectoryExist root
  if not rootExists
    then pure []
    else do
      names <- listDirectory root
      let entriesOf n = root </> n </> "entries.jsonl"
      recent <- filterM (\n -> do
        exists <- doesFileExist (entriesOf n)
        if exists then (>= since) <$> getModificationTime (entriesOf n) else pure False) names
      pure (map T.pack recent)

-- | The provider a session's @session.json@ names, if it can be read.
sessionProvider :: FilePath -> IO (Maybe T.Text)
sessionProvider path = do
  exists <- doesFileExist path
  if not exists
    then pure Nothing
    else fmap smProvider . A.decodeStrict <$> BS.readFile path

-- | The @turn-failure@ entries of one transcript. Only lines that mention
-- the tag are decoded.
readFailureEntries :: FilePath -> IO [EntryRecord]
readFailureEntries path = do
  bytes <- BS.readFile path
  pure (mapMaybe A.decodeStrict (filter ("\"turn-failure\"" `BS.isInfixOf`) (BC.lines bytes)))
