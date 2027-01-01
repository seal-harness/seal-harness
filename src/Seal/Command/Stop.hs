{-# LANGUAGE OverloadedStrings #-}
module Seal.Command.Stop
  ( stopCommandSpec
  , stopCommandSpecForSession
  , StopTranscriptWriter
  , noStopTranscriptWriter
  , mkStopTranscriptWriter
  ) where

import Control.Monad (void)
import Data.IORef (readIORef)
import Data.Text (Text)
import Data.Aeson (object, (.=))
import Data.Map.Strict qualified as Map
import Data.Time (UTCTime, getCurrentTime)
import Options.Applicative

import Seal.Channel.Caps (ChannelCaps (..))
import Seal.Command.Spec
  ( Availability (..), CommandAction (..), commandAction, CommandGroup (..)
  , CommandName (..), CommandSpec (..) )
import Seal.Config.Paths (SealPaths, sessionDir)
import Seal.Core.Types (SessionId, sessionIdText)
import Seal.Core.TurnEngine (broadcastNewEntries, loadSessionMeta)
import Seal.Agent.Runtime.RunRecord (RunRecordRegistry, cancelRunsForParent)
import Seal.Gateway.StreamBroker (StreamBroker)
import Seal.Harness.Id (harnessIdToText, newHarnessId)
import Seal.Handles.Transcript (IndexedTranscriptHandle (..), IndexedTranscriptWrite (..), withIndexedTranscript)
import Seal.Session.Lock (SessionLocks, tryWithSessionLock)
import Seal.Session.Store (SessionRuntime (..))
import Seal.Session.Meta (SessionMeta (..))
import Seal.Tools.Exec.Abort (SessionAbortRegistry, setSessionAbort)
import Seal.Transcript.Entries (EntryKind (..), EntryRecord (..))

newtype StopTranscriptWriter = StopTranscriptWriter (Maybe (SessionId -> Int -> IO ()))

noStopTranscriptWriter :: StopTranscriptWriter
noStopTranscriptWriter = StopTranscriptWriter Nothing

mkStopTranscriptWriter :: SealPaths -> SessionLocks -> Maybe StreamBroker -> StopTranscriptWriter
mkStopTranscriptWriter paths locks mBroker =
  StopTranscriptWriter $ Just $ \sid cancelled -> do
    let dir = sessionDir paths sid
    mMeta <- loadSessionMeta paths sid
    now <- getCurrentTime
    entryId <- harnessIdToText <$> newHarnessId
    let model = maybe "" smModel mMeta
        createdAt = maybe now smCreatedAt mMeta
    void $ tryWithSessionLock locks sid $ withIndexedTranscript dir $ \h -> do
      itwRecordAndAck h (IndexedTranscriptWrite [] (stopEntry entryId now cancelled))
      broadcastNewEntries mBroker paths sid model createdAt

stopEntry :: Text -> UTCTime -> Int -> EntryRecord
stopEntry entryId now cancelled = EntryRecord
  { erId = entryId
  , erTimestamp = now
  , erKind = EKHarness
  , erConvLen = 0
  , erEnvelope = Nothing
  , erUsage = Nothing
  , erStop = Nothing
  , erDurationMs = Nothing
  , erHarness = Just "stop"
  , erCorrelation = Nothing
  , erMeta = Map.fromList [ ("stopNote", object ["cancelledRuns" .= cancelled]) ]
  }

stopCommandSpec :: SessionAbortRegistry -> RunRecordRegistry -> SessionRuntime -> StopTranscriptWriter -> CommandSpec
stopCommandSpec abortReg runRecords sr = stopCommandSpecWith abortReg runRecords (smId <$> readIORef (srActive sr)) (\_ -> pure ())

stopCommandSpecForSession :: SessionAbortRegistry -> RunRecordRegistry -> SessionId -> (SessionId -> IO ()) -> StopTranscriptWriter -> CommandSpec
stopCommandSpecForSession abortReg runRecords sid = stopCommandSpecWith abortReg runRecords (pure sid)

stopCommandSpecWith :: SessionAbortRegistry -> RunRecordRegistry -> IO SessionId -> (SessionId -> IO ()) -> StopTranscriptWriter -> CommandSpec
stopCommandSpecWith abortReg runRecords resolveSid closeQuestions writer = CommandSpec
  { csName         = CommandName "stop"
  , csAliases      = []
  , csGroup        = GroupSession
  , csSynopsis     = "Abort the active session's in-flight tool call"
  , csParserInfo   = stopParserInfo abortReg runRecords resolveSid closeQuestions writer
  , csAvailability = InteractiveOnly
  }

stopParserInfo :: SessionAbortRegistry -> RunRecordRegistry -> IO SessionId -> (SessionId -> IO ()) -> StopTranscriptWriter -> ParserInfo CommandAction
stopParserInfo abortReg runRecords resolveSid closeQuestions writer =
  info (pure (stopAction abortReg runRecords resolveSid closeQuestions writer) <**> helper)
    (  progDesc "Abort the active session's in-flight tool call"
    <> header   "stop — abort the active session's in-flight tool call"
    )

stopAction :: SessionAbortRegistry -> RunRecordRegistry -> IO SessionId -> (SessionId -> IO ()) -> StopTranscriptWriter -> CommandAction
stopAction abortReg runRecords resolveSid closeQuestions (StopTranscriptWriter mWriter) = commandAction $ \caps -> do
  sid <- resolveSid
  setSessionAbort abortReg sid
  closeQuestions sid
  now <- getCurrentTime
  cancelled <- cancelRunsForParent runRecords sid now "killed"
  case mWriter of
    Just writer -> writer sid (length cancelled)
    Nothing     -> pure ()
  ccSend caps ("aborted session " <> sessionIdText sid)