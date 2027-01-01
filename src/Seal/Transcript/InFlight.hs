{-# LANGUAGE OverloadedStrings #-}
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

turnInFlightPath :: FilePath -> FilePath
turnInFlightPath dir = dir </> "turn-in-flight"

withTurnInFlight :: FilePath -> IO a -> IO a
withTurnInFlight dir action = do
  entryId <- harnessIdToText <$> newHarnessId
  BS.writeFile (turnInFlightPath dir) (TE.encodeUtf8 entryId)
    `catch` \(_ :: IOException) -> pure ()
  action `finally` clearMark dir

clearMark :: FilePath -> IO ()
clearMark dir = removeFile (turnInFlightPath dir) `catch` \(_ :: IOException) -> pure ()

interruptedFailure :: Text -> TurnFailure
interruptedFailure entryId =
  TurnFailure (headlineFor CauseInterrupted) CauseInterrupted (T.take 8 entryId)

recordTurnFailureEntry :: IndexedTranscriptHandle -> Text -> UTCTime -> TurnFailure -> IO ()
recordTurnFailureEntry tHandle entryId now failure = do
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
          waiting <- waitsForAnswer <$> itwReadConversation tHandle
          unless (waiting || any ((== entryId) . erId) entries) $ do
            now <- getCurrentTime
            recordTurnFailureEntry tHandle entryId now failure
          pure waiting
        clearMark dir
        pure (if cutOffWaiting then Nothing else Just (T.pack name, tfRef failure))
