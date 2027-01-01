{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.Broadcast
  ( broadcastListsSnapshot
  , listsStatusFrame
  , sendListsSnapshotTo
  , broadcastHarnessStatus
  , broadcastSubagentChanged
  , broadcastSubagentSettled
  , broadcastReplyDelivered
  , contextWarningNotice
  , broadcastTurnFailure
  , ensureTabAndAnnounce
  , broadcastAgentDefsChanged
  , broadcastSkillsChanged
  , broadcastReposChanged
  , broadcastChanged
  , announceAgentWrites
  , announceSkillWrites
  , announceAgentDefWrites
  , announceCronWrites
  , announceAudited
  , broadcastMachinesChanged
  , broadcastToolCall
  , wrapCapsForAskStatus
  , turnActivityJson
  , broadcastTurnStarting
  , broadcastTurnPhase
  , broadcastTurnsStopping
  , broadcastTurnEnded
  , broadcastNeedsYou
  , noteLastTurnOutcome
  , restoreFailedLastTurns
  , restoreOpenQuestions
  ) where

import Data.Aeson (object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as BL
import Data.Foldable (for_)
import Control.Monad (unless, when)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (diffUTCTime, getCurrentTime)
import Data.Set (Set)
import Data.Set qualified as Set
import Network.WebSockets (Connection, sendTextData)

import Seal.Transcript.TurnFailure (TurnFailure (..))
import Control.Exception (SomeException, catch, onException)
import Data.Either (rights)
import Katip (Severity (..), ls)
import Seal.Logging.Global (globalLogIO)
import Seal.Channel.Caps (ChannelCaps (..))
import Seal.Config.Paths (SealPaths)
import Seal.Core.Types (OpName (..), SessionId, mkSessionId, sessionIdText)
import Seal.Transcript.OpenQuestion (sessionsWaitingForAnswer)
import Seal.Transcript.LastTurn (sessionLastTurnFailed, sessionsWithFailedLastTurn)
import Seal.Gateway.ListsSnapshot (buildListsSnapshot)
import Seal.Gateway.StreamBroker qualified as SB (broadcastAgentDefsChanged, broadcastSkillsChanged, broadcastReposChanged, broadcastChanged, broadcastMachinesChanged)
import Seal.Gateway.Types.Stream (ChangedArea (..))
import Seal.Core.Backends (Backends (..))
import Seal.Skills.Backend (SkillBackend (..))
import Seal.Agent.Def.Workdir (AgentDefBackend (..))
import Seal.Cron.Store (CronStore (..))
import Seal.Gateway.StreamBroker
  ( StreamBroker, BrokerEvent (..), LiveTurn (..), TurnEnd, TurnPhase
  , addLiveTurn, broadcast, broadcastLists, clearLiveReply, removeLiveTurn, setLiveTurnPhase, setThinking
  , failedSessions, needsYouSessions, setFailedSessions, setLeftAsking, setNeedsYou, setSessionFailed, stopLiveTurns, subscriberCount, thinkingSessions, turnEndText, turnPhaseText
  , workingSessions )
import Seal.Gateway.Transcript (showIso)
import Seal.Tabs (ensureTabUnlessClosed, snapshotTabs, TabsHandle)
import Seal.Tabs.Types (Tab (..), TabRef (..), tlTabs)
import Seal.Handles.Tab (TabKind)

buildListsEnvelope :: StreamBroker -> TabsHandle -> SealPaths -> IO A.Value
buildListsEnvelope broker tabsH paths = do
  startedAt <- getCurrentTime
  thinkingSids <- thinkingSessions broker
  workingSids <- workingSessions broker
  needsYouSids <- needsYouSessions broker
  failedSids <- failedSessions broker
  snap <- buildListsSnapshot tabsH paths thinkingSids workingSids needsYouSids failedSids
  let snapObj = case A.toJSON snap of
        A.Object o -> o
        other      -> KeyMap.singleton (Key.fromText "snapshot") other
      envelope = A.Object (KeyMap.insert (Key.fromText "type") (A.String "lists") snapObj)
  builtAt <- getCurrentTime
  subscribers <- subscriberCount broker
  globalLogIO InfoS (ls ("[broadcast] lists snapshot built in "
    <> T.pack (show (round (realToFrac (diffUTCTime builtAt startedAt) * 1000 :: Double) :: Int))
    <> "ms bytes=" <> T.pack (show (BL.length (A.encode envelope)))
    <> " subscribers=" <> T.pack (show subscribers)))
  pure envelope

broadcastListsSnapshot :: StreamBroker -> TabsHandle -> SealPaths -> IO ()
broadcastListsSnapshot broker tabsH paths = do
  envelope <- buildListsEnvelope broker tabsH paths
  broadcastLists broker envelope

listsStatusFrame :: StreamBroker -> IO A.Value
listsStatusFrame broker = do
  thinkingSids <- thinkingSessions broker
  workingSids <- workingSessions broker
  needsYouSids <- needsYouSessions broker
  failedSids <- failedSessions broker
  pure $ object
    [ "type" .= ("lists" :: Text)
    , "partial" .= True
    , "tabs" .= ([] :: [A.Value])
    , "recentSessions" .= ([] :: [A.Value])
    , "tabSessions" .= ([] :: [A.Value])
    , "thinkingSessionIds" .= map sessionIdText (Set.toList thinkingSids)
    , "workingSessionIds" .= map sessionIdText (Set.toList workingSids)
    , "needsYouSessionIds" .= map sessionIdText (Set.toList needsYouSids)
    , "failedSessionIds" .= map sessionIdText (Set.toList failedSids)
    ]

sendListsSnapshotTo :: Connection -> StreamBroker -> TabsHandle -> SealPaths -> IO ()
sendListsSnapshotTo conn broker tabsH paths = do
  envelope <- buildListsEnvelope broker tabsH paths
  sendTextData conn (A.encode envelope)

ensureTabAndAnnounce
  :: Maybe StreamBroker
  -> SealPaths
  -> TabsHandle
  -> TabKind
  -> SessionId
  -> IO ()
ensureTabAndAnnounce mBroker paths tabsH kind sid = do
  wasBound <- any ((== BoundSession sid) . tRef) . tlTabs <$> snapshotTabs tabsH
  ensureTabUnlessClosed paths tabsH kind sid
  nowBound <- any ((== BoundSession sid) . tRef) . tlTabs <$> snapshotTabs tabsH
  for_ mBroker $ \broker ->
    unless wasBound $ when nowBound (broadcastListsSnapshot broker tabsH paths)

broadcastHarnessStatus :: Maybe StreamBroker -> SessionId -> Text -> IO ()
broadcastHarnessStatus mBroker sid status =
  case mBroker of
    Nothing -> pure ()
    Just broker -> do
      globalLogIO DebugS (ls ("[idle-diag] broadcastHarnessStatus: sid=" <> sessionIdText sid <> " status=" <> status))
      setThinking broker sid (status == "thinking")
      broadcast broker (BeActivity sid (object
        [ "kind" .= ("harness-status" :: Text)
        , "status" .= status
        ]))

broadcastSubagentChanged :: Maybe StreamBroker -> SessionId -> IO ()
broadcastSubagentChanged mBroker childSid =
  broadcastSubagentEvent mBroker childSid "subagent-changed"

broadcastSubagentSettled :: Maybe StreamBroker -> SessionId -> IO ()
broadcastSubagentSettled mBroker childSid =
  broadcastSubagentEvent mBroker childSid "subagent-settled"

broadcastSubagentEvent :: Maybe StreamBroker -> SessionId -> Text -> IO ()
broadcastSubagentEvent mBroker childSid kind =
  case mBroker of
    Nothing -> pure ()
    Just broker ->
      broadcast broker (BeActivity childSid (object
        [ "kind" .= (kind :: Text) ]))

broadcastReplyDelivered :: Maybe StreamBroker -> SessionId -> IO ()
broadcastReplyDelivered mBroker sid =
  case mBroker of
    Nothing -> pure ()
    Just broker -> do
      now <- getCurrentTime
      broadcast broker (BeActivity sid (object
        [ "kind" .= ("reply-delivered" :: Text)
        , "timestamp" .= T.pack (showIso now)
        ]))
contextWarningNotice :: Maybe StreamBroker -> SessionId -> Text -> IO ()
contextWarningNotice mBroker sid =
  sessionNotice mBroker sid ("context-warning-" <> sessionIdText sid)

sessionNotice :: Maybe StreamBroker -> SessionId -> Text -> Text -> IO ()
sessionNotice mBroker sid noticeId sentence =
  for_ mBroker $ \broker ->
    broadcast broker (BeEntryRecorded sid (object
      [ "id" .= noticeId
      , "role" .= ("assistant" :: Text)
      , "content" .= sentence
      ]))


broadcastTurnFailure :: Maybe StreamBroker -> SessionId -> TurnFailure -> IO ()
broadcastTurnFailure mBroker sid failure =
  case mBroker of
    Nothing -> pure ()
    Just broker -> do
      now <- getCurrentTime
      broadcast broker (BeActivity sid (object
        [ "kind" .= ("turn-error" :: Text)
        , "headline" .= tfHeadline failure
        , "ref" .= tfRef failure
        , "timestamp" .= T.pack (showIso now)
        ]))

broadcastToolCall
  :: Maybe StreamBroker
  -> SessionId
  -> OpName
  -> Text
  -> Set OpName
  -> IO ()
broadcastToolCall mBroker sid opName input secretOps =
  for_ mBroker $ \broker ->
    broadcast broker (BeActivity sid (object
      [ "kind" .= ("tool-call" :: Text)
      , "tool" .= opNameText
      , "input" .= inputDisplay
      ]))
  where
    OpName opNameText = opName
    inputDisplay
      | opName `Set.member` secretOps = "<redacted>" :: Text
      | otherwise = truncateInput input
    truncateInput t =
      if T.length t > 120
        then T.take 120 t <> "..."
        else t

broadcastAgentDefsChanged :: Maybe StreamBroker -> IO ()
broadcastAgentDefsChanged mBroker =
  for_ mBroker SB.broadcastAgentDefsChanged

broadcastSkillsChanged :: Maybe StreamBroker -> IO ()
broadcastSkillsChanged mBroker =
  for_ mBroker SB.broadcastSkillsChanged

broadcastReposChanged :: Maybe StreamBroker -> IO ()
broadcastReposChanged mBroker =
  for_ mBroker SB.broadcastReposChanged

broadcastChanged :: Maybe StreamBroker -> ChangedArea -> IO ()
broadcastChanged mBroker area =
  for_ mBroker (`SB.broadcastChanged` area)

announceAgentWrites :: Maybe StreamBroker -> Backends -> Backends
announceAgentWrites mBroker b = b
  { bSkills = announceSkillWrites mBroker (bSkills b)
  , bAgentDefs = announceAgentDefWrites mBroker (bAgentDefs b)
  , bCronStore = announceCronWrites mBroker (bCronStore b)
  }

announceSkillWrites :: Maybe StreamBroker -> SkillBackend -> SkillBackend
announceSkillWrites mBroker sb = sb
  { sbCreate = \x -> sbCreate sb x >> announce
  , sbUpdate = \x -> sbUpdate sb x >> announce
  , sbDelete = \x -> sbDelete sb x >> announce
  }
  where announce = broadcastSkillsChanged mBroker

announceAgentDefWrites :: Maybe StreamBroker -> AgentDefBackend -> AgentDefBackend
announceAgentDefWrites mBroker adb = adb
  { adbUpdate = \x -> adbUpdate adb x >> announce
  , adbDelete = \x -> adbDelete adb x >> announce
  }
  where announce = broadcastAgentDefsChanged mBroker

announceCronWrites :: Maybe StreamBroker -> CronStore -> CronStore
announceCronWrites mBroker cs = cs
  { csCreate = \x -> csCreate cs x >> announce
  , csSave = \x -> csSave cs x >> announce
  , csModify = \jid f -> do
      found <- csModify cs jid f
      for_ found (const announce)
      pure found
  , csDelete = \x -> csDelete cs x >> announce
  }
  where announce = broadcastChanged mBroker ChangedSchedules

announceAudited :: Maybe StreamBroker -> OpName -> Maybe Text -> IO ()
announceAudited mBroker (OpName op) _
  | op == "SECRET_MANAGE" = broadcastChanged mBroker ChangedSecrets
  | otherwise = pure ()

broadcastMachinesChanged :: Maybe StreamBroker -> IO ()
broadcastMachinesChanged mBroker =
  for_ mBroker SB.broadcastMachinesChanged

wrapCapsForAskStatus :: Maybe StreamBroker -> SessionId -> ChannelCaps -> ChannelCaps
wrapCapsForAskStatus mBroker sid caps =
  caps { ccPrompt = \prompt -> do
           broadcastHarnessStatus mBroker sid "idle"
           ans <- ccPrompt caps prompt `onException` broadcastHarnessStatus mBroker sid "thinking"
           broadcastHarnessStatus mBroker sid "thinking"
           pure ans
       }

turnActivityJson :: Text -> Text -> Maybe TurnEnd -> A.Value
turnActivityJson tid state mEnd = object
  [ "kind" .= ("turn" :: Text)
  , "turnId" .= tid
  , "state" .= state
  , "outcome" .= fmap turnEndText mEnd
  ]

broadcastTurn :: StreamBroker -> SessionId -> LiveTurn -> IO ()
broadcastTurn broker sid t =
  broadcast broker (BeActivity sid
    (turnActivityJson (_liveTurn_id t) (turnPhaseText (_liveTurn_phase t)) Nothing))

broadcastTurnStarting :: Maybe StreamBroker -> SessionId -> Text -> IO ()
broadcastTurnStarting mBroker sid tid =
  for_ mBroker $ \broker -> addLiveTurn broker sid tid >>= broadcastTurn broker sid

broadcastTurnPhase :: Maybe StreamBroker -> SessionId -> Text -> TurnPhase -> IO ()
broadcastTurnPhase mBroker sid tid phase =
  for_ mBroker $ \broker ->
    setLiveTurnPhase broker sid tid phase >>= mapM_ (broadcastTurn broker sid)

broadcastTurnsStopping :: Maybe StreamBroker -> SessionId -> IO ()
broadcastTurnsStopping mBroker sid =
  for_ mBroker $ \broker -> stopLiveTurns broker sid >>= mapM_ (broadcastTurn broker sid)

broadcastTurnEnded :: Maybe StreamBroker -> SessionId -> Text -> TurnEnd -> IO ()
broadcastTurnEnded mBroker sid tid end =
  for_ mBroker $ \broker -> do
    _ <- removeLiveTurn broker sid tid
    clearLiveReply broker sid
    broadcast broker (BeActivity sid (turnActivityJson tid "ended" (Just end)))

broadcastNeedsYou :: Maybe StreamBroker -> SessionId -> Int -> Int -> IO ()
broadcastNeedsYou mBroker sid questions approvals =
  for_ mBroker $ \broker -> do
    setNeedsYou broker sid questions approvals
    broadcast broker (BeActivity sid (object
      [ "kind" .= ("needs-you" :: Text)
      , "questions" .= questions
      , "approvals" .= approvals
      ]))

noteLastTurnOutcome :: Maybe StreamBroker -> SessionId -> FilePath -> IO ()
noteLastTurnOutcome mBroker sid dir =
  for_ mBroker $ \broker ->
    (setSessionFailed broker sid =<< sessionLastTurnFailed dir)
      `catch` \(e :: SomeException) ->
        globalLogIO WarningS (ls ("failed-last-turn: could not read the transcript of "
          <> sessionIdText sid <> ": " <> T.pack (show e)))

restoreFailedLastTurns :: StreamBroker -> FilePath -> IO ()
restoreFailedLastTurns broker root = do
  names <- sessionsWithFailedLastTurn root
  setFailedSessions broker (Set.fromList (rights (map mkSessionId (Set.toList names))))

restoreOpenQuestions :: StreamBroker -> FilePath -> IO ()
restoreOpenQuestions broker root = do
  names <- sessionsWaitingForAnswer root
  setLeftAsking broker (Set.fromList (rights (map mkSessionId (Set.toList names))))
