{-# LANGUAGE OverloadedStrings #-}
-- | The broadcast helper for the WS @lists@ frame. Builds the partitioned
-- snapshot, wraps it with the WS @{"type": "lists", ...}@ envelope, and
-- pushes it to every WS subscriber via 'broadcastLists'. Called after
-- every state change that affects the sidebar partition (tab
-- insert/remove/rebind/rename/acknowledge/release, archive/unarchive,
-- session create, auto-tab insert).
--
-- The REST @GET /api/lists@ returns the bare 'ListsSnapshotWire' (no
-- @type@ field); this wrapper adds the WS envelope for the broadcast path
-- (the frontend's @useListsStream@ discriminates on @type: "lists"@).
--
-- NOTE: the design's 50ms debounce/coalesce is deferred to a follow-up —
-- at the expected single-user scale, bursts are rare and the direct
-- broadcast is correct (if occasionally redundant). A debounce helper
-- can be layered in here without changing the call sites.
module Seal.Gateway.Broadcast
  ( broadcastListsSnapshot
  , listsStatusFrame
  , sendListsSnapshotTo
  , broadcastHarnessStatus
  , broadcastSubagentChanged
  , broadcastSubagentSettled
  , broadcastReplyDelivered
  , contextWarningNotice
  , contextTruncationChoiceNotice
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

-- | Build the WS @lists@ envelope (@{"type": "lists", ...}@) from the
-- current state. The callers choose where it goes: 'broadcastListsSnapshot'
-- fans it out to every subscriber, 'sendListsSnapshotTo' gives it to one.
--
-- Includes the broker's current thinking-session set so a freshly-connected
-- web client hydrates its sidebar (mid-turn tabs show Thinking immediately).
buildListsEnvelope :: StreamBroker -> TabsHandle -> SealPaths -> IO A.Value
buildListsEnvelope broker tabsH paths = do
  startedAt <- getCurrentTime
  thinkingSids <- thinkingSessions broker
  workingSids <- workingSessions broker
  needsYouSids <- needsYouSessions broker
  failedSids <- failedSessions broker
  snap <- buildListsSnapshot tabsH paths thinkingSids workingSids needsYouSids failedSids
  -- Merge the "type": "lists" tag into the snapshot object so the WS frame
  -- carries the discriminator the frontend's useListsStream dispatches on.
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

-- | The small status-only @lists@ frame a freshly connected socket gets.
--
-- The full snapshot is hundreds of KiB on a large install, and a new
-- connection used to receive it before its reader loop started. On a slow
-- peer that send blocked until the broker's 2 s timeout, which pruned and
-- closed the connection — the reconnect loop. This frame carries only the
-- state that a client cannot cheaply fetch over HTTP and that the
-- chat-channel client seeds from (@thinkingSessionIds@); the web app sees
-- @partial@ and keeps the lists it loads over REST.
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
    , "archivedSessions" .= ([] :: [A.Value])
    , "tabSessions" .= ([] :: [A.Value])
    , "thinkingSessionIds" .= map sessionIdText (Set.toList thinkingSids)
    , "workingSessionIds" .= map sessionIdText (Set.toList workingSids)
    , "needsYouSessionIds" .= map sessionIdText (Set.toList needsYouSids)
    , "failedSessionIds" .= map sessionIdText (Set.toList failedSids)
    ]

-- | The @lists@ snapshot for ONE newly-connected client, sent as a plain
-- frame rather than fanned out to every subscriber.
--
-- A connection used to call 'broadcastListsSnapshot' on startup, which made
-- every other subscriber pay for it: a new tab meant an all-subscriber
-- fan-out, from that connection's own handler thread, on the same socket
-- write lock the eviction path uses. When that fan-out timed out, the
-- timeout was read as death and the socket was closed — so the snapshot was
-- both the trigger for the storm and the thing that evicted a healthy
-- client. Sending it to the one connection that needs it removes the
-- per-connect cost entirely.
sendListsSnapshotTo :: Connection -> StreamBroker -> TabsHandle -> SealPaths -> IO ()
sendListsSnapshotTo conn broker tabsH paths = do
  envelope <- buildListsEnvelope broker tabsH paths
  sendTextData conn (A.encode envelope)

-- | Idempotently give @sid@ a tab, and tell every open page about it.
--
-- 'ensureTabUnlessClosed' inserts the tab but says nothing, so a caller that
-- does not also broadcast leaves the new tab invisible until some unrelated
-- state change happens to push a @lists@ frame. That is not a race a caller
-- can be expected to remember: every path that grants a tab wants the same
-- two steps, so they live together here.
--
-- The guard is the same one every other auto-tab site uses: an archived or
-- non-active-marked session gets no tab, so a handoff or a background turn
-- cannot resurrect a filed session.
--
-- The announce is skipped when the tab was already bound. 'ensureTabForSession'
-- cannot report whether it inserted anything, and an unconditional broadcast
-- would make a repeated call (a resume, a second handoff for the same
-- session) push a redundant frame to every connection.
--
-- 'Nothing' broker (tests, standalone CLI) still inserts the tab and
-- announces nothing.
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

-- | Push a per-session @harness-status@ activity signal to every WS
-- subscriber focused on the session. The frontend's
-- @useSessionActivityStream@ consumes the @activity@ envelope to drive the
-- tab status indicator (Thinking while the LLM is actively processing,
-- Idle otherwise). 'Nothing' broker (tests) is a no-op. @status@ is
-- @"thinking"@ at turn start and @"idle"@ at turn end (including failures).
-- Also updates the broker's in-memory thinking set so a freshly-connected
-- web client can hydrate its sidebar from the lists snapshot without
-- waiting for the next harness-status event.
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

-- | Tell live listeners that a sub-agent's state changed, so the panel does
-- not have to poll.
--
-- Sent as the all-subscriber 'BeActivity' frame keyed on the CHILD's session id.
-- That is deliberate: the panel renders agents of the session it is showing,
-- and a subscriber focused on the parent must receive a frame about a child.
-- 'BeActivity' is the one frame the broker does not filter by focus, which is
-- why this reuses it rather than inventing a filtered event.
--
-- The frame carries no state: it is a NOTIFICATION, and the listener answers it
-- by re-reading the child's record. Sending the state here would give two
-- sources for the same fact, and they would drift — the record is the one that
-- survives a restart.
--
-- 'Nothing' broker (tests) is a no-op.
broadcastSubagentChanged :: Maybe StreamBroker -> SessionId -> IO ()
broadcastSubagentChanged mBroker childSid =
  broadcastSubagentEvent mBroker childSid "subagent-changed"

-- | The settle half of 'broadcastSubagentChanged', a distinct kind so a client
-- can tell "it started" from "it ended" without a read. Both still mean
-- "re-read this child".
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

-- | Push a per-session @reply-delivered@ activity signal to every WS
-- subscriber focused on the session. Marks the last assistant reply as
-- "seen" because it was delivered to ≥1 subscribed chat channel
-- (Signal/Telegram/CLI), so the frontend transitions the tab to Idle Read.
-- 'Nothing' broker (tests) is a no-op. The timestamp defaults to now.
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
-- | Tell every page following the session that its context is nearly full.
--
-- The entry carries only @id@, @role@ and @content@ — and deliberately NO
-- @direction@ key. That is what the frontend decodes as a @notice@ (a line
-- Seal said) rather than a transcript entry, and it is also why nothing is
-- written to @entries.jsonl@: the warning must stay unobservable to the
-- agent, or it becomes a signal the model can read back every turn.
--
-- 'Nothing' broker (tests) is a no-op.
contextWarningNotice :: Maybe StreamBroker -> SessionId -> Text -> IO ()
contextWarningNotice mBroker sid =
  sessionNotice mBroker sid ("context-warning-" <> sessionIdText sid)

-- | Tell every page (and the chat-channel WS clients) the one-line notice
-- for the choice made in the truncation prompt. Same broker-only shape as
-- 'contextWarningNotice' (no @direction@, never in @entries.jsonl@); once
-- per session makes the fixed id safe for the frontend's dedupe-by-id.
contextTruncationChoiceNotice :: Maybe StreamBroker -> SessionId -> Text -> IO ()
contextTruncationChoiceNotice mBroker sid =
  sessionNotice mBroker sid
    (contextTruncationChoiceIdPrefix <> sessionIdText sid)

contextTruncationChoiceIdPrefix :: Text
contextTruncationChoiceIdPrefix = "context-truncation-choice-"

sessionNotice :: Maybe StreamBroker -> SessionId -> Text -> Text -> IO ()
sessionNotice mBroker sid noticeId sentence =
  for_ mBroker $ \broker ->
    broadcast broker (BeEntryRecorded sid (object
      [ "id" .= noticeId
      , "role" .= ("assistant" :: Text)
      , "content" .= sentence
      ]))


-- | Push a per-session @turn-error@ activity signal to every WS subscriber
-- focused on the session, so a client learns the turn failed /without/ a
-- reload (requirement 3).
--
-- Carries the headline and reference only -- never the cause. The cause is
-- deliberately withheld from any surface that could leave the machine, and the
-- banner only needs enough to point at the durable transcript entry.
--
-- 'Nothing' broker (tests) is a no-op.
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

-- | Push a per-session @tool-call@ activity signal to every WS subscriber.
-- The chat-channel WS client receives this as an @activity@ event and
-- renders a tool-progress bubble. The tool input is redacted for opcodes
-- in the @secretOps@ set (e.g. @SECRET_MANAGE@) and truncated to 120
-- characters for non-secret opcodes. 'Nothing' broker (tests) is a no-op.
-- Pure input formatting (no IO beyond the broadcast itself).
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

-- | Push an @agent-defs-changed@ signal to every WS subscriber. The
-- frontend re-fetches GET /api/agents on receipt (invalidation, not
-- payload — the full list is too large to inline). 'Nothing' broker
-- (tests) is a no-op.
broadcastAgentDefsChanged :: Maybe StreamBroker -> IO ()
broadcastAgentDefsChanged mBroker =
  for_ mBroker SB.broadcastAgentDefsChanged

-- | Push a @skills-changed@ signal to every WS subscriber. The frontend
-- re-fetches GET /api/skills on receipt. 'Nothing' broker (tests) is a
-- no-op.
broadcastSkillsChanged :: Maybe StreamBroker -> IO ()
broadcastSkillsChanged mBroker =
  for_ mBroker SB.broadcastSkillsChanged

-- | Push a @repos-changed@ signal to every WS subscriber. The frontend
-- re-fetches GET /api/repos on receipt. 'Nothing' broker (tests) is a
-- no-op.
broadcastReposChanged :: Maybe StreamBroker -> IO ()
broadcastReposChanged mBroker =
  for_ mBroker SB.broadcastReposChanged

-- | Push an @\<area\>-changed@ signal to every WS subscriber; the page
-- showing that area loads it again. 'Nothing' broker (tests) is a no-op.
broadcastChanged :: Maybe StreamBroker -> ChangedArea -> IO ()
broadcastChanged mBroker area =
  for_ mBroker (`SB.broadcastChanged` area)

-- | The stores agent turns write to, each announcing its area to open pages
-- after a write is saved. This is how a change an agent makes (SKILL_MANAGE,
-- AGENT_DEF_MANAGE, CRON_MANAGE and their older single-action forms) reaches
-- the settings pages: the gateway wraps the stores it hands to turns, so no
-- opcode gains a capability. A write that throws announces nothing.
announceAgentWrites :: Maybe StreamBroker -> Backends -> Backends
announceAgentWrites mBroker b = b
  { bSkills = announceSkillWrites mBroker (bSkills b)
  , bAgentDefs = announceAgentDefWrites mBroker (bAgentDefs b)
  , bCronStore = announceCronWrites mBroker (bCronStore b)
  }

-- | Announce @skills-changed@ after each saved skill write.
announceSkillWrites :: Maybe StreamBroker -> SkillBackend -> SkillBackend
announceSkillWrites mBroker sb = sb
  { sbCreate = \x -> sbCreate sb x >> announce
  , sbUpdate = \x -> sbUpdate sb x >> announce
  , sbDelete = \x -> sbDelete sb x >> announce
  }
  where announce = broadcastSkillsChanged mBroker

-- | Announce @agent-defs-changed@ after each saved agent-definition write.
announceAgentDefWrites :: Maybe StreamBroker -> AgentDefBackend -> AgentDefBackend
announceAgentDefWrites mBroker adb = adb
  { adbUpdate = \x -> adbUpdate adb x >> announce
  , adbDelete = \x -> adbDelete adb x >> announce
  }
  where announce = broadcastAgentDefsChanged mBroker

-- | Announce @schedules-changed@ after each saved change to a schedule:
-- its definition, and what Seal changes on it after a run (last run, run
-- count, failures, switching it off), which open pages show. Run records
-- themselves are left alone: they are not the schedule.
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

-- | Announce the area an audited agent write changed. The vault is shared by
-- reference, not handed to turns as a store, so SECRET_MANAGE is seen here,
-- in the audit entry the agent loop records after a successful put or
-- delete. The frame carries no secret name. Skills and agent definitions are
-- announced by their stores ('announceAgentWrites'), so they are not
-- announced again here.
announceAudited :: Maybe StreamBroker -> OpName -> Maybe Text -> IO ()
announceAudited mBroker (OpName op) _
  | op == "SECRET_MANAGE" = broadcastChanged mBroker ChangedSecrets
  | otherwise = pure ()

-- | Push a @machines-changed@ invalidation signal to every connection.
broadcastMachinesChanged :: Maybe StreamBroker -> IO ()
broadcastMachinesChanged mBroker =
  for_ mBroker SB.broadcastMachinesChanged

-- | Wrap a 'ChannelCaps' so that 'ccPrompt' (the blocking ask primitive
-- used by @ASK_HUMAN@ and the Untrusted confirmation gate) broadcasts a
-- harness-status transition: @idle@ /before/ blocking on the human's
-- reply, and @thinking@ /after/ the reply arrives (the turn is resuming).
-- This ensures the web frontend shows the session as idle (not thinking)
-- while it is waiting for human input — the core fix for the recurring
-- \"stuck on thinking during ASK_HUMAN\" bug.
--
-- The wrapper uses 'onException' so the @thinking@ broadcast fires even
-- if the inner 'ccPrompt' throws (e.g. a timeout/cancel from the
-- AskReplyStore). Without this, an exception in the inner prompt would
-- leave the session permanently idle in the broker's in-memory state
-- (the turn's bracket cleanup would still broadcast idle at turn end,
-- but the broker's thinking set would be inconsistent until then).
--
-- 'Nothing' broker (tests, standalone CLI) is a passthrough: the caps
-- are returned unchanged except for the 'ccPrompt' wrapper which is a
-- direct delegate (no broadcast, no overhead).
--
-- All other 'ChannelCaps' fields ('ccSend', 'ccShowHuman',
-- 'ccPromptSecret', 'ccStreaming', 'ccPromptOnce', 'ccNotice') are passed
-- through unchanged.
wrapCapsForAskStatus :: Maybe StreamBroker -> SessionId -> ChannelCaps -> ChannelCaps
wrapCapsForAskStatus mBroker sid caps =
  caps { ccPrompt = \prompt -> do
           broadcastHarnessStatus mBroker sid "idle"
           ans <- ccPrompt caps prompt `onException` broadcastHarnessStatus mBroker sid "thinking"
           broadcastHarnessStatus mBroker sid "thinking"
           pure ans
       }

-- | The @turn@ activity: a turn's id, its state, and how it ended (only
-- with state @ended@).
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

-- | Record a newly accepted turn and tell every subscriber it is starting.
-- 'Nothing' broker (tests) is a no-op.
broadcastTurnStarting :: Maybe StreamBroker -> SessionId -> Text -> IO ()
broadcastTurnStarting mBroker sid tid =
  for_ mBroker $ \broker -> addLiveTurn broker sid tid >>= broadcastTurn broker sid

-- | Move a live turn to a new phase and tell every subscriber, unless it is
-- already stopping or no longer live.
broadcastTurnPhase :: Maybe StreamBroker -> SessionId -> Text -> TurnPhase -> IO ()
broadcastTurnPhase mBroker sid tid phase =
  for_ mBroker $ \broker ->
    setLiveTurnPhase broker sid tid phase >>= mapM_ (broadcastTurn broker sid)

-- | Mark the session's live turns as stopping and tell every subscriber.
broadcastTurnsStopping :: Maybe StreamBroker -> SessionId -> IO ()
broadcastTurnsStopping mBroker sid =
  for_ mBroker $ \broker -> stopLiveTurns broker sid >>= mapM_ (broadcastTurn broker sid)

-- | Forget a turn that ended, and the reply it was streaming, and tell
-- every subscriber how it ended.
broadcastTurnEnded :: Maybe StreamBroker -> SessionId -> Text -> TurnEnd -> IO ()
broadcastTurnEnded mBroker sid tid end =
  for_ mBroker $ \broker -> do
    _ <- removeLiveTurn broker sid tid
    clearLiveReply broker sid
    broadcast broker (BeActivity sid (turnActivityJson tid "ended" (Just end)))

-- | Record how many open questions and approvals a session is waiting on,
-- and tell every subscriber with a @needs-you@ activity. It carries the
-- two counts only, never a question's text.
broadcastNeedsYou :: Maybe StreamBroker -> SessionId -> Int -> Int -> IO ()
broadcastNeedsYou mBroker sid questions approvals =
  for_ mBroker $ \broker -> do
    setNeedsYou broker sid questions approvals
    broadcast broker (BeActivity sid (object
      [ "kind" .= ("needs-you" :: Text)
      , "questions" .= questions
      , "approvals" .= approvals
      ]))

-- | After a turn of the session whose directory is given ended, record
-- whether it failed, as the session's transcript now says. Best-effort: a
-- transcript that cannot be read leaves the mark as it was.
noteLastTurnOutcome :: Maybe StreamBroker -> SessionId -> FilePath -> IO ()
noteLastTurnOutcome mBroker sid dir =
  for_ mBroker $ \broker ->
    (setSessionFailed broker sid =<< sessionLastTurnFailed dir)
      `catch` \(e :: SomeException) ->
        globalLogIO WarningS (ls ("failed-last-turn: could not read the transcript of "
          <> sessionIdText sid <> ": " <> T.pack (show e)))

-- | At start-up, mark the sessions under the sessions folder whose last
-- turn failed, without telling anyone (nobody is connected yet). Run after
-- the turns cut off by the last stop were recorded, so they count.
restoreFailedLastTurns :: StreamBroker -> FilePath -> IO ()
restoreFailedLastTurns broker root = do
  names <- sessionsWithFailedLastTurn root
  setFailedSessions broker (Set.fromList (rights (map mkSessionId (Set.toList names))))

-- | At start-up, mark the sessions under the sessions folder that still wait
-- for the answer to a question, without telling anyone.
restoreOpenQuestions :: StreamBroker -> FilePath -> IO ()
restoreOpenQuestions broker root = do
  names <- sessionsWaitingForAnswer root
  setLeftAsking broker (Set.fromList (rights (map mkSessionId (Set.toList names))))
