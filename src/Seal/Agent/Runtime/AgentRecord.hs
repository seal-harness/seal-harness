{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE LambdaCase #-}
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

data AgentState
  = AgentStarting
  | AgentRunning
  | AgentDone
  | AgentFailed
  | AgentStopped
  deriving stock (Eq, Show, Generic)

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

data Activity = Activity
  { aTool :: !Text
  , aLine :: !Text
  } deriving stock (Eq, Show, Generic)

instance ToJSON Activity where
  toJSON a = object [ "tool" .= aTool a, "line" .= aLine a ]

instance FromJSON Activity where
  parseJSON = withObject "Activity" $ \o -> Activity
    <$> o .: "tool" <*> o .: "line"

data AgentRecord = AgentRecord
  { arAgent         :: !Text
  , arParentSession :: !SessionId
  , arChildSession  :: !SessionId
  , arProvider      :: !(Maybe Text)
  , arModel         :: !(Maybe Text)
  , arDepth         :: !Int
  , arStartedAt     :: !UTCTime
  , arEndedAt       :: !(Maybe UTCTime)
  , arState         :: !AgentState
  , arCause         :: !(Maybe Text)
  , arActivity      :: !(Maybe Activity)
  , arGoal          :: !(Maybe Text)
  , arContext       :: !(Maybe Text)
  , arNotify        :: !(Maybe Bool)
  } deriving stock (Eq, Show, Generic)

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

agentRecordPath :: FilePath -> FilePath
agentRecordPath dir = dir </> "agent.json"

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
      case rec of
        Nothing -> pure Nothing
        Just r  -> do
          let pair = (arParentSession r, fromMaybe True (arNotify r))
          _ <- evaluate (fst pair)
          _ <- evaluate (snd pair)
          pure (Just pair))
    `catch` \(_ :: SomeException) -> pure Nothing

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

settleAgentRecord :: AgentRecord -> AgentState -> Maybe Text -> UTCTime -> AgentRecord
settleAgentRecord rec state cause now
  | Just _ <- arEndedAt rec = rec
  | otherwise = rec
      { arState = state
      , arCause = cause
      , arEndedAt = Just now
      , arActivity = Nothing
      }

activityOf :: AgentRecord -> Maybe Activity
activityOf rec = case arState rec of
  AgentRunning -> arActivity rec
  _            -> Nothing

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

    causeFor = \case
      CerCompleted     -> Nothing
      CerError         -> Just "provider-error"
      CerTimeout       -> Just "timeout"
      CerInterrupted   -> Just "interrupted"
      CerMaxIterations -> Just "max-iterations"
