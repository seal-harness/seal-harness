{-# LANGUAGE OverloadedStrings #-}
-- | Recording a turn that Seal itself stopped in the middle of.
--
-- When the gateway is killed during a turn, nothing in the turn runs to
-- write its outcome: the transcript holds the person's message and nothing
-- after it. So a turn marks itself in flight with a small file in its
-- session directory ('withTurnInFlight'), written before the turn's first
-- entry and removed when the turn ends any way it can end inside the process
-- (completed, failed, stopped, killed thread). Only a process that died
-- leaves the file behind.
--
-- On start-up, before anything else writes to a session, the gateway calls
-- 'repairInterruptedTurns': each session still marked gets one
-- @turn-failure@ entry with cause 'CauseInterrupted', written through the
-- session's transcript writer like any other failure, so every view shows
-- it. Text the model streamed but the turn never stored is gone; the entry
-- says only that the turn was cut off.
--
-- The file holds the id the entry will get. A start that dies after writing
-- the entry but before removing the file is repaired by the next start
-- without a second entry: it finds that id already recorded.
module Seal.Transcript.InFlight
  ( turnInFlightPath
  , withTurnInFlight
  , interruptedFailure
  , recordTurnFailureEntry
  , repairInterruptedTurns
  ) where

import Control.Exception (IOException, catch, finally)
import Control.Monad (filterM, forM, unless)
import Data.Aeson (Value (..), toJSON)
import Data.ByteString qualified as BS
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error (lenientDecode)
import Data.Time (UTCTime, getCurrentTime)
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory, removeFile)
import System.FilePath ((</>))

import Seal.Handles.Transcript
  ( IndexedTranscriptHandle (..), IndexedTranscriptWrite (..), withIndexedTranscript )
import Seal.Harness.Id (harnessIdToText, newHarnessId)
import Seal.Transcript.Entries (EntryKind (..), EntryRecord (..))
import Seal.Transcript.OpenQuestion (waitsForAnswer)
import Seal.Transcript.TurnFailure

-- | The in-flight mark of the session whose directory is given.
turnInFlightPath :: FilePath -> FilePath
turnInFlightPath dir = dir </> "turn-in-flight"

-- | Run a turn with the session marked in flight. The mark is removed however
-- the action ends inside this process. A mark that cannot be written does not
-- stop the turn: it only loses the report should the process die.
withTurnInFlight :: FilePath -> IO a -> IO a
withTurnInFlight dir action = do
  entryId <- harnessIdToText <$> newHarnessId
  BS.writeFile (turnInFlightPath dir) (TE.encodeUtf8 entryId)
    `catch` \(_ :: IOException) -> pure ()
  action `finally` clearMark dir

clearMark :: FilePath -> IO ()
clearMark dir = removeFile (turnInFlightPath dir) `catch` \(_ :: IOException) -> pure ()

-- | The failure recorded for a turn cut off when Seal stopped. Its reference
-- is the first eight characters of the entry id, which the start-up log line
-- names too.
interruptedFailure :: Text -> TurnFailure
interruptedFailure entryId =
  TurnFailure (headlineFor CauseInterrupted) CauseInterrupted (T.take 8 entryId)

-- | Write a durable @turn-failure@ entry with the model-visible line
-- 'renderForModel', and wait until it is on disk.
--
-- @erConvLen = 1@ is load-bearing: a harness entry's @erConvLen@ advances the
-- replay cursor ('Seal.Transcript.Reconstruct') and must equal the number of
-- conversation messages this write adds -- exactly one.
recordTurnFailureEntry :: IndexedTranscriptHandle -> Text -> UTCTime -> TurnFailure -> IO ()
recordTurnFailureEntry tHandle entryId now failure = do
  -- The FULL conversation plus the new line: the writer slices positionally
  -- (@take erConvLen (drop writtenLen msgs)@), so the new line alone would
  -- append nothing.
  prior <- itwReadConversation tHandle
  let entry = EntryRecord
        { erId = entryId
        , erTimestamp = now
        , erKind = EKHarness
        , erConvLen = 1
        , erEnvelope = Nothing
        , erUsage = Nothing
        , erStop = Nothing
        , erDurationMs = Nothing
        , erHarness = Just "turn-failure"
        , erCorrelation = Just (tfRef failure)
        , erMeta = Map.fromList
            [ ("headline", String (tfHeadline failure))
            , ("failure", toJSON failure)
            ]
        }
  itwRecordAndAck tHandle (IndexedTranscriptWrite (prior <> [renderForModel failure]) entry)

-- | For each session under @root@ still marked in flight, record that its
-- turn was cut off and remove the mark. A turn cut off while it waited for
-- the person's answer only loses its mark. Returns the sessions repaired, each
-- with the failure's reference. Run once at start-up, before any turn.
repairInterruptedTurns :: FilePath -> IO [(Text, Text)]
repairInterruptedTurns root = do
  rootExists <- doesDirectoryExist root
  if not rootExists
    then pure []
    else do
      names <- listDirectory root
      marked <- filterM (doesFileExist . turnInFlightPath . (root </>)) names
      fmap catMaybes $ forM marked $ \name -> do
        let dir = root </> name
        raw <- BS.readFile (turnInFlightPath dir)
        let stored = T.strip (TE.decodeUtf8With lenientDecode raw)
        entryId <- if T.null stored then harnessIdToText <$> newHarnessId else pure stored
        let failure = interruptedFailure entryId
        cutOffWaiting <- withIndexedTranscript dir $ \tHandle -> do
          entries <- itwReadEntries tHandle
          -- A turn that only waited for the person has not failed: its
          -- question is still there to answer.
          waiting <- waitsForAnswer <$> itwReadConversation tHandle
          unless (waiting || any ((== entryId) . erId) entries) $ do
            now <- getCurrentTime
            recordTurnFailureEntry tHandle entryId now failure
          pure waiting
        clearMark dir
        pure (if cutOffWaiting then Nothing else Just (T.pack name, tfRef failure))
