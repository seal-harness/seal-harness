{-# LANGUAGE OverloadedStrings #-}
-- | The @\/stop@ slash command: abort a session's in-flight tool call (and
-- any future tool call until the next turn starts). Wires the
-- 'SessionAbortRegistry' (design Blocker Resolution #2) to the channel
-- command surface.
--
-- The target session is resolved by an @'IO' 'SessionId'@ action closed
-- over at construction time, so the same spec serves both wiring shapes:
--
-- * Single-session channels (CLI, Signal, Telegram) use
--   'stopCommandSpec' with the process-global @srActive@ ref — the
--   channel owns one session at a time.
-- * The multi-session web gateway builds a per-request spec via
--   'stopCommandSpecForSession' closing over the request's explicit
--   'SessionId' (mirroring the per-request @call@/@skill@ rebuild in
--   'Seal.Gateway.Send.runSlash'). A @\/stop@ typed in tab 3 must abort
--   tab 3's session, not whatever @srActive@ happens to point at.
--
-- When no turn is running, the stop is recorded to the session's
-- transcript as a @stop@ note (an 'EKHarness' entry that adds nothing to
-- the conversation) so it appears cross-channel — a @\/stop@ from Telegram
-- is visible in the web frontend's transcript view, and vice versa. A
-- running turn records its own stop instead. The transcript write is
-- delegated to a 'StopTranscriptWriter' built at the wiring site (it needs
-- the 'SealPaths' + broker + session metadata).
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

-- | A function that records the stop message to the session's transcript
-- and broadcasts the new entry to WS subscribers. Built at the wiring
-- site from 'SealPaths' + the broker + session metadata. 'Nothing' (via
-- 'noStopTranscriptWriter') skips the transcript write — used in tests
-- or contexts without a transcript.
newtype StopTranscriptWriter = StopTranscriptWriter (Maybe (SessionId -> Int -> IO ()))

-- | The no-op writer (no transcript write). Used in tests or contexts
-- without a transcript.
noStopTranscriptWriter :: StopTranscriptWriter
noStopTranscriptWriter = StopTranscriptWriter Nothing

-- | Build a 'StopTranscriptWriter' from the shared dependencies. Opens
-- the session's transcript, writes a @stop@ note (an 'EKHarness' entry that
-- adds no conversation line, with the number of delegated runs cancelled in
-- its @stopNote@ meta), and broadcasts the new entry via the broker.
--
-- The write happens only when no turn holds the session's lock. A running
-- turn records its own @(stopped)@ when it sees the abort, and a second
-- writer beside it would interleave with the turn's entries.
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

-- | The note a @\/stop@ leaves in the transcript: no conversation line
-- (@erConvLen@ 0 on a harness entry), the delegated runs it cancelled in
-- its meta.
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

-- | The @\/stop@ command spec for single-session channels (CLI, Signal,
-- Telegram). Closes over the 'SessionAbortRegistry' + 'SessionRuntime' +
-- 'StopTranscriptWriter'; the action reads @srActive@ at dispatch time
-- to resolve the target session. The command takes no arguments.
stopCommandSpec :: SessionAbortRegistry -> RunRecordRegistry -> SessionRuntime -> StopTranscriptWriter -> CommandSpec
stopCommandSpec abortReg runRecords sr = stopCommandSpecWith abortReg runRecords (smId <$> readIORef (srActive sr)) (\_ -> pure ())

-- | The @\/stop@ command spec for the multi-session web gateway. Closes
-- over the 'SessionAbortRegistry' + an explicit 'SessionId' (the
-- request's sid from the URL, threaded in via the per-request registry
-- rebuild in 'Seal.Gateway.Send.runSlash') + 'StopTranscriptWriter'. The
-- @closeQuestions@ action runs right after the abort is set, so a turn
-- waiting on a question it can't get answered ends too.
stopCommandSpecForSession :: SessionAbortRegistry -> RunRecordRegistry -> SessionId -> (SessionId -> IO ()) -> StopTranscriptWriter -> CommandSpec
stopCommandSpecForSession abortReg runRecords sid = stopCommandSpecWith abortReg runRecords (pure sid)

-- | The core spec builder, parameterized by the session-id resolution
-- action + the transcript writer. Both public constructors delegate here.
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
  -- Cascade cancellation (WU-4): cancel all pending child runs recursively.
  now <- getCurrentTime
  cancelled <- cancelRunsForParent runRecords sid now "killed"
  case mWriter of
    Just writer -> writer sid (length cancelled)
    Nothing     -> pure ()
  ccSend caps ("aborted session " <> sessionIdText sid)