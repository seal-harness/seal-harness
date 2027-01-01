{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE LambdaCase #-}
-- | The durable record of one sub-agent run: what it was asked to do, where it
-- ran, and how it ended.
--
-- Until this existed, every one of those facts lived only in the in-memory
-- 'Seal.Agent.Runtime.Registry', which is empty after a gateway restart. So a
-- session you came back to the next day could not say how its delegation went:
-- a child that succeeded and a child that never ran were indistinguishable, and
-- the panel had to guess a word for a state it did not know.
--
-- The record lives beside the child's transcript, in
-- @sessions\/\\<parent\\>\/agents\/\\<child\\>\/agent.json@, so resolving the transcript
-- directory resolves both. It is written three times, by two components:
--
--   * at spawn, |before| provider resolution, by the worker — the provider
--     may never resolve, and that failure is exactly the case the panel must
--     still be able to show;
--   * on each change of tool, by the worker, so a running row can say what the
--     agent is doing;
--   * at settle, by whoever holds the 'ChildResult' — that is the only place
--     that can tell a timeout from a kill, because the worker sees both as the
--     same async exception.
--
-- One writer per field, and the writes are ordered: a settle never overwrites
-- an end time that is already recorded, so a late tool write cannot un-settle a
-- finished run.
module Seal.Agent.Runtime.AgentRecord
  ( AgentRecord (..)
  , AgentState (..)
  , Activity (..)
  , readAgentRecord
  , writeAgentRecord
  , settleAgentRecord
  , activityOf
  , settleRunRecord
  , readPeer
  ) where

import Data.Aeson
  ( FromJSON (..), ToJSON (..), object, withObject, withText, (.:), (.:?), (.!=), (.=) )
import Data.Text (Text)
import GHC.Generics (Generic)
import Data.Time (UTCTime, getCurrentTime)
import Control.Exception (SomeException, catch, evaluate)
import Data.Maybe (fromMaybe)
import System.Directory (doesFileExist)
import System.FilePath ((</>))

import Seal.Agent.Runtime.Delegation (ChildExitReason (..), ChildStatus (..))
import Seal.Config.Paths (SealPaths, sessionDir)
import Seal.Core.Types (SessionId, mkSystemSessionId, sessionIdText)
import Seal.Session.Store (writeJsonFileAtomic)
import Seal.Util.StrictIO (decodeFileStrict)

-- | What a row can say about a run. A projection of the child's own
-- 'Seal.Agent.Runtime.Delegation.ChildStatus', never of the run-record
-- outcome: @CsFailed@ maps to @OutcomeOk@ there, so a projection on the outcome
-- would render a failed child as done.
data AgentState
  = AgentStarting  -- ^ spawned, no first turn yet
  | AgentRunning   -- ^ a turn is in progress, or it waits on its own children
  | AgentDone      -- ^ ended, no failure
  | AgentFailed    -- ^ ended badly: error, timeout, crash, unforeseen interrupt
  | AgentStopped   -- ^ ended because the operator stopped it
  deriving stock (Eq, Show, Generic)

-- The wire names are spelled out rather than derived, so renaming a
-- constructor cannot silently change what a stored record says.
instance ToJSON AgentState where
  toJSON = \case
    AgentStarting -> "starting"
    AgentRunning  -> "running"
    AgentDone     -> "done"
    AgentFailed   -> "failed"
    AgentStopped  -> "stopped"

instance FromJSON AgentState where
  parseJSON = withText "AgentState" $ \case
    "starting" -> pure AgentStarting
    "running"  -> pure AgentRunning
    "done"     -> pure AgentDone
    "failed"   -> pure AgentFailed
    "stopped"  -> pure AgentStopped
    other      -> fail ("unknown AgentState: " <> show other)

-- | The tool a run is executing now, as one line a person can read.
data Activity = Activity
  { aTool :: !Text  -- ^ the opcode name, e.g. @SHELL_EXEC@
  , aLine :: !Text  -- ^ its most telling input, already clipped
  } deriving stock (Eq, Show, Generic)

instance ToJSON Activity where
  toJSON a = object [ "tool" .= aTool a, "line" .= aLine a ]

instance FromJSON Activity where
  parseJSON = withObject "Activity" $ \o -> Activity
    <$> o .: "tool" <*> o .: "line"

-- | One sub-agent run.
data AgentRecord = AgentRecord
  { arAgent         :: !Text
    -- ^ the agent-def id this run was spawned from
  , arParentSession :: !SessionId
    -- ^ the session that started it — the binding a child page is checked against
  , arChildSession  :: !SessionId
  , arProvider      :: !(Maybe Text)
    -- ^ what it was asked to run on; 'Nothing' when the def named none
  , arModel         :: !(Maybe Text)
  , arDepth         :: !Int
  , arStartedAt     :: !UTCTime
  , arEndedAt       :: !(Maybe UTCTime)
  , arState         :: !AgentState
  , arCause         :: !(Maybe Text)
    -- ^ the closed vocabulary of 'Seal.Transcript.TurnFailure.causeWire', never
    -- exception text: a message can carry a vault value or a path under ~/.seal
  , arActivity      :: !(Maybe Activity)
  , arGoal          :: !(Maybe Text)
    -- ^ The goal the run was given, so "Send again" can start a new run of the
    -- same agent with the SAME goal. 'Nothing' for a record written before this
    -- field existed, or for a run whose goal was never captured — a re-run then
    -- refuses rather than inventing an empty task.
  , arContext       :: !(Maybe Text)
    -- ^ The optional context that came with the goal, preserved for the same
    -- reason.
  , arNotify        :: !(Maybe Bool)
    -- ^ Whether this run's spawning session wants a notice when this peer
    -- stops thinking. 'Nothing' (a record written before the field existed)
    -- and @Just True@ both mean on; @Just False@ is the handoff's
    -- @notify=false@. Written once at spawn; every later write is a
    -- read-modify-write, so it survives.
  } deriving stock (Eq, Show, Generic)

-- | Every field defaults on decode, so a record written before a field was
-- added still loads and the panel renders a row without it.
instance ToJSON AgentRecord where
  toJSON r = object
    [ "agent"          .= arAgent r
    , "parentSession"  .= sessionIdText (arParentSession r)
    , "childSession"   .= sessionIdText (arChildSession r)
    , "provider"       .= arProvider r
    , "model"          .= arModel r
    , "depth"          .= arDepth r
    , "startedAt"      .= arStartedAt r
    , "endedAt"        .= arEndedAt r
    , "state"          .= arState r
    , "cause"          .= arCause r
    , "activity"       .= arActivity r
    , "goal"           .= arGoal r
    , "context"        .= arContext r
    , "notify"         .= arNotify r
    ]

instance FromJSON AgentRecord where
  parseJSON = withObject "AgentRecord" $ \o -> AgentRecord
    <$> o .:  "agent"
    <*> fmap mkSystemSessionId (o .: "parentSession")
    <*> fmap mkSystemSessionId (o .: "childSession")
    <*> o .:? "provider"
    <*> o .:? "model"
    <*> o .:? "depth" .!= 0
    <*> o .:  "startedAt"
    <*> o .:? "endedAt"
    <*> o .:? "state" .!= AgentRunning
    <*> o .:? "cause"
    <*> o .:? "activity"
    <*> o .:? "goal"
    <*> o .:? "context"
    <*> o .:? "notify"

-- | The record's file, inside the child's own directory.
agentRecordPath :: FilePath -> FilePath
agentRecordPath dir = dir </> "agent.json"

-- | Read a run's record, or 'Nothing' when it is absent or unreadable. A
-- corrupt file is not an error: the row still appears, just without a state.
readAgentRecord :: FilePath -> IO (Maybe AgentRecord)
readAgentRecord dir = do
  let path = agentRecordPath dir
  exists <- doesFileExist path
  if exists then decodeFileStrict path else pure Nothing

-- | The originator of a handoff peer, and whether it wants notices.
--
-- 'Nothing' means this session is not a handoff peer: only a peer has
-- @sessions\/\<sid\>\/agent.json@ (a nested child's record lives under
-- @\<parent\>\/agents\/\<child\>@, and an ordinary top-level session has
-- none). @Just (originator, notify)@ means notify the originator when this
-- peer stops thinking; @False@ is the handoff's @notify=false@, which is
-- silenced for the peer's whole life.
--
-- Every failure — a missing file, a corrupt one, a record whose ids do not
-- parse — is 'Nothing': a read that could not answer must never throw out of
-- a turn's cleanup, and the safe answer is "not a peer".
readPeer :: SealPaths -> SessionId -> IO (Maybe (SessionId, Bool))
readPeer paths sid =
  (do rec <- readAgentRecord (sessionDir paths sid)
      -- Force the pair here, inside the catch: the FromJSON parse of the ids
      -- is lazy, so a record with an invalid id throws only when the field is
      -- demanded.
      case rec of
        Nothing -> pure Nothing
        Just r  -> do
          let pair = (arParentSession r, fromMaybe True (arNotify r))
          _ <- evaluate (fst pair)
          _ <- evaluate (snd pair)
          pure (Just pair))
    `catch` \(_ :: SomeException) -> pure Nothing

-- | Write a run's record, atomically and 0600, creating the child directory
-- 0700 if needed (the same durability as @session.json@).
writeAgentRecord :: FilePath -> AgentRecord -> IO ()
writeAgentRecord dir incoming = do
  -- A record that has already ended is never un-settled. Enforcing this at the
  -- write rather than in one caller means no path can resurrect a finished run:
  -- a late tool-activity write from the worker must not flip a settled run back
  -- to running.
  existing <- readAgentRecord dir
  let rec = case (existing, arEndedAt incoming) of
        (Just old, Nothing) | Just _ <- arEndedAt old -> old
        _ -> incoming
  writeJsonFileAtomic (agentRecordPath dir) rec

-- | Record how a run ended. A record already carrying an end time is left
-- alone: whichever path settled it first had the better information.
settleAgentRecord :: AgentRecord -> AgentState -> Maybe Text -> UTCTime -> AgentRecord
settleAgentRecord rec state cause now
  | Just _ <- arEndedAt rec = rec
  | otherwise = rec
      { arState = state
      , arCause = cause
      , arEndedAt = Just now
      , arActivity = Nothing
      }

-- | A run's activity, if it is still running.
activityOf :: AgentRecord -> Maybe Activity
activityOf rec = case arState rec of
  AgentRunning -> arActivity rec
  _            -> Nothing

-- | Record how a run ended, from the one place that holds the
-- 'Seal.Agent.Runtime.Delegation.ChildResult' — the only place that can tell a
-- timeout from a kill, because a child's own thread sees both as the same
-- async exception.
--
-- A record that is already settled is left alone (see 'writeAgentRecord').
settleRunRecord
  :: FilePath
  -> ChildStatus
  -> ChildExitReason
  -> IO ()
settleRunRecord dir status exitReason = do
  mRec <- readAgentRecord dir
  case mRec of
    Nothing -> pure ()
    Just rec -> do
      now <- getCurrentTime
      writeAgentRecord dir
        (settleAgentRecord rec (stateFor status) (causeFor exitReason) now)
  where
    stateFor = \case
      CsCompleted   -> AgentDone
      CsFailed      -> AgentFailed
      CsTimeout     -> AgentFailed
      CsError       -> AgentFailed
      CsInterrupted -> AgentStopped

    -- The closed vocabulary the turn-failure card already renders, never
    -- exception text: a message can carry a vault value or a path under
    -- ~/.seal.
    causeFor = \case
      CerCompleted     -> Nothing
      CerError         -> Just "provider-error"
      CerTimeout       -> Just "timeout"
      CerInterrupted   -> Just "interrupted"
      CerMaxIterations -> Just "max-iterations"
