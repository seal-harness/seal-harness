{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
-- | The POST /api/sessions/:id/send handler: route the inbound text (Layer-1
-- terse grammar → slash registry vs plain agent turn), run it, and return the
-- outcome. Mirrors 'Seal.Channel.Cli.runCliTui's @plainHandler@ / @loop@
-- routing, but pulls the session by id (not the active-session ref) and uses a
-- collector-backed 'ChannelCaps' so slash-command output can be returned in
-- the response body. Plain turns write the assistant reply to the transcript
-- (the frontend polls the transcript, so the reply surfaces there); the HTTP
-- response just carries @kind: "assistant"@ so the optimistic spinner clears.
module Seal.Gateway.Send
  ( SendDeps (..)
  , SendOutcome (..)
  , sendOutcomeJson
  , sendOutcomeJsonForTurn
  , handleSend
  , handleSendTurn
  , handleSendTurnWithAttachments
  , handleSendPlain
  , parseSendAttachments
  , newTurnId
  , mkSendMessageSource
  , mkWebMessageSource
  , mkAgentMessageSource
  , parseSendBody
  , SendMode (..)
  , parseSendMode
  , plainTurn
  , plainTurnWithCaps
  , handleSetupRepo
  , setupRepoInput
  , validateSetupRepoArgs
  , ensureTabForSession
  , handleAnswerDelivery
  , handleAnswerTextDelivery
  , parseAnswerBody
  , handleAskCancel
  , cancelSessionQuestions
  , webCallDispatcher
  , sendSubagentAgain
  , mkWebTurnDeps
  , mkWebTurnDepsFor
  , mkHostKeyAdoptionWeb
  , parseTrustReply
  , hostKeyConfirmWeb
  , webAskCaps
  , webTurnCaps
  -- Exported for the session-mark negative test: a synthetic wake-up turn
  -- must not reactivate a parked session (design §5.1, §9.2).
  , wakeIdleSession
  , SessionWakeMutex
  , newSessionWakeMutex
  ) where

import Control.Concurrent.MVar (MVar, modifyMVar_, newMVar, readMVar, tryTakeMVar, putMVar)
import Control.Concurrent.STM (TVar, newTVarIO, readTVar, readTVarIO, writeTVar, atomically)
import Control.Exception (finally, onException)
import Control.Monad (unless, void, when)
import Data.Foldable (for_, toList)
import Data.Aeson (Value, object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as BL
import Data.IORef (atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Timeout (timeout)
import Data.Time (UTCTime, getCurrentTime)
import Network.HTTP.Client (Manager)
import Network.HTTP.Types (mkStatus, statusCode)

import Seal.Agent.Def.Types (AgentDef)
import Seal.Agent.Injection (idleWakeText)
import Seal.Agent.Runtime.Delegation (ChildProviderInfo)
import Seal.Channels.Chat.RateLimit (StreamProgressConfig (..), shouldEdit)
import Seal.Channel.Caps (AskPrompt (..), ChannelCaps (..))
import Data.Default (def)
import Seal.Channel.Cli
  ( Backends (..) )
import Seal.Command.Provider (ProviderRuntime (..))
import Seal.Command.Call (CallDispatcher, callCommandSpec, renderDispatchError)
import Seal.Command.Skill (skillCommandSpec)

import Seal.Command.Model (modelCommandSpecForSession, mkModelTranscriptWriter)
import Seal.Command.Stop (stopCommandSpecForSession, mkStopTranscriptWriter)
import Seal.Command.Spec (CommandAction (..), CommandName (..), CommandSpec (..), Registry, mkRegistry, registrySpecs)
import Seal.Config.Paths (SealPaths, configFilePath, sessionLogPath)
import Seal.Config.File
  ( defaultRetrievalMaxScanBytes, loadRuntimeConfig, retrievalMaxScanBytes )
import Seal.Types.Config (defaultConfig)
import Seal.Types.Env (mkEnv)
import Seal.Types.App (runApp)
import Seal.ISA.Opcode (OpResult (..), localBackend, opRun)
import Seal.Core.TurnEngine
  (TurnDeps (..), TurnAdapter (..), TurnFailureNotice,
   TurnOutcome (..), runSessionTurn, runSessionTurnWithAttachments, sessionSkillBackend,
   shouldAutoTab)
import qualified Seal.Core.TurnEngine as TurnEngine
import Seal.ISA.Ops.Session (SessionSendDeps (..))
import Seal.Core.ChannelKind (ChannelKind (Agent, Background), channelKindFromText)
import Seal.Core.MessageSource (MessageSource (..), mkConversationId, mkMessageSource, mkUserId)
import Seal.Core.Types (ModelId (..), OpName (..), PlainSendRequest (..), SessionId, sessionIdText, SendMode (..), SendPlainOutcome (..))
import Seal.Git.Repo (ConfigRepo)
import Seal.Handles.AskReply
  ( AskId, ApprovalCache, ApprovalScope (..), AskKind (..), AskOutcome (..), QuestionOption (..)
  , AskReply (..), AskReplyStore
  , askGate, askHumanWithOptions, askIdText, cancelAsk, deliverAnswer
  , gateDeliveryWord, lookupAskKind, parseAskId, sentinelCancelled, sentinelTimedOut
  , deliverNextAnswerResolvedId, approvalScopeText, parseApprovalScope
  , cancelSessionAsks, pendingForSession, PendingQuestionInfo (..) )
import Seal.Handles.Transcript (pendingCompletionCount)
import Seal.Handles.Tab (TabKind (KindProvider), tabIndexToText)
import Seal.Ingest (Disposition (..), PreprocessChain, RawInbound (..), ingest)
import Seal.Tabs (TabsHandle, ensureTabForSession, ensureTabUnlessClosed, snapshotTabs)
import Seal.Tabs.Types (Tab (..), TabRef (..), lookupByRef)
import Seal.ISA.Ops.Repo (parseSetupRepoInput)
import Seal.Tools.Args (BranchName, branchNameText)
import Seal.Providers.Class
  ( SomeProvider, ToolResultPart (..) )
import Seal.Harness.Registry (HarnessRegistry)
import Seal.Harness.Tmux (TmuxRunner)
import Seal.Routing.Route (ParseError (..), RoutingDecision (..), route)
import Seal.Gateway.ApiError (apiErrorJson, codeForStatus)
import Seal.Attachment (AttachmentLimits (..), AttachmentRef)
import Seal.Gateway.Attachments
  ( AttachmentError (..), AttachmentStore, attachmentErrorJson, attachmentErrorStatus
  , loadAttachmentLimits, takeAttachments )
import Seal.Gateway.Broadcast
  ( broadcastListsSnapshot, broadcastNeedsYou, broadcastToolCall, broadcastTurnEnded, broadcastTurnPhase
  , broadcastTurnStarting, broadcastTurnsStopping )
import Seal.Gateway.StreamBroker
  ( StreamBroker, BrokerEvent (..), LiveReply (..), TurnEnd (..), TurnPhase (..), broadcast
  , clearLiveReply, setLiveReply )
import Seal.Harness.Id (harnessIdToText, newHarnessId)
import Seal.Gateway.Transcript (firstUserMessageSnippetFast)
import Seal.Config.Machines (machineNameText)
import Seal.ISA.Registry (secretOpcodes)
import Seal.SourceControl.Registry (RepoRegistryHandle)
import Seal.SourceControl.AgentRegistry (AgentRegistryHandle)
import qualified Seal.Security.Policy as Policy (AutonomyLevel (..))
import Seal.Session.ExecCache (SessionExecCache)
import Seal.Session.Meta (SessionMeta (..), readSessionMeta)
import Seal.Session.Store (SessionRuntime (..), reactivateForMessage)
import Seal.Session.Lock
  ( ReplyRegistry, replyFanout, replyFanoutMessage
  , SessionLocks, sessionTurnInFlight )
import Seal.Session.Log (appendSessionLog)
import Seal.Tools.Exec.Abort (SessionAbortRegistry, lookupOrCreateAbortFlag, stopCount)
import Seal.ISA.RepeatDetect (SessionRepeatRegistry)
import Seal.Tools.Exec.HostKeyAdoption
  ( HostKeyAdoption, defaultHostKeyPaths, isSelfKeyBlob, probeHostKey, queryPinnedHost )
import qualified Seal.Tools.Exec.HostKeyAdoption as HKA
import Seal.Tools.Exec.HostKeyAdoption.Internal
  ( AdoptionState, HostKeyAdoptionConfig (..), newHostKeyAdoption )
import Seal.Tools.Exec.Remote (RemoteRunner)
import Seal.ISA.Ops.Agent (AgentWorkerBuilder, agentStartOp)
import Seal.Logging.Logger (SealLogger)
import Seal.Logging.Exceptions (forkIOLogged, withExceptionLogging)
import Seal.Vault.Commands (VaultRuntime (..))

import Katip (Severity (..), ls)
import Seal.Logging.Global (globalLogIO)

-- | The dependencies the send handler needs (the agent-loop plumbing). Built
-- once in 'Seal.Command.Serve.runServeMain' and shared across requests. The
-- 'sdResolve' seam defaults to the real 'resolveSessionProvider' but tests
-- inject a fake to avoid the vault + live HTTP provider.
data SendDeps = SendDeps
  { sdPaths      :: SealPaths
  , sdVault      :: VaultRuntime
  , sdRepoReg    :: RepoRegistryHandle
  , sdAgentReg   :: AgentRegistryHandle
    -- ^ The shared ssh-agent registry (one per process). Threaded through
    -- 'TurnDeps' so all git-op call sites share the same 'arhLive' set.
  , sdProvider   :: ProviderRuntime
  , sdSession    :: SessionRuntime
  , sdBackends   :: Backends
  , sdConfigRepo :: ConfigRepo
  , sdPreprocess :: PreprocessChain
  , sdRegistry   :: Registry
  , sdResolve    :: SessionMeta -> IO (Either Text (SomeProvider, ModelId))
    -- ^ Resolve a session's provider+model. Defaults to
    -- 'resolveSessionProvider' (vault-backed); tests inject a fake.
  , sdAutonomy   :: Policy.AutonomyLevel
    -- ^ The CLI autonomy level (--yolo / --locked / default Supervised).
    -- When 'Full', the approval gate bypasses prompting so untrusted
    -- opcodes run without asking (ACK audit still recorded).
  , sdBroker     :: Maybe StreamBroker
    -- ^ The WS broker for pushing live transcript entries to the frontend.
    -- 'Nothing' in tests; in production, set by 'runServeMain'. After each
    -- turn, new entries are read from disk and broadcast as 'BeEntryRecorded'
    -- so the frontend's WS stream updates without a page refresh.
  , sdHarnessRegistry :: HarnessRegistry
    -- ^ The live harness registry (shared with the gateway's
    -- @adHarnessRegistry@). Backs HARNESS_LIST/START/STOP.
  , sdTmuxRunner  :: TmuxRunner
    -- ^ The tmux runner (real via 'mkRealTmuxRunner' in production;
    -- fail-closes to 'HeTmuxMissing' when tmux is absent). Backs
    -- HARNESS_START/STOP.
  , sdHttpManager :: Maybe Manager
    -- ^ The shared HTTP manager (TLS-configured) for WEB_FETCH and
    -- WEB_SEARCH. 'Nothing' fail-closes those opcodes (they return a
    -- structured error). Set by 'runServeMain'; tests use 'Nothing'.
  , sdAskReply :: AskReplyStore
    -- ^ The shared, medium-agnostic ask/reply store backing ASK_HUMAN on
    -- async channels (web, Signal, Telegram). The agent loop blocks on the
    -- store until the medium delivers an answer (web: POST
    -- /api/sessions/:id/questions/:qid/answer; Signal/Telegram: the next
    -- inbound message). Set by 'runServeMain'; tests use a fresh store.
  , sdApprovals :: ApprovalCache
    -- ^ The approval cache for Untrusted opcodes under 'Supervised' autonomy.
    -- Records "for this session" and "always" approvals so subsequent calls
    -- to the same opcode skip the prompt. Shared across all sessions (the
    -- "always" scope is global; "for this session" is keyed by session id).
  , sdReplies :: ReplyRegistry
    -- ^ The per-session reply fan-out registry. After a web turn, the reply
    -- is fanned out to every 'ChannelHandle' subscribed to this session,
    -- so chat channels (Telegram, Signal) focused on the same tab receive
    -- the reply via 'chSend'. The web frontend already receives entries
    -- via the WS broker.
  , sdLocks :: SessionLocks
    -- ^ Per-session write locks. The web 'plainTurn' acquires the session's
    -- lock before 'withIndexedTranscript' so a web send and a channel
    -- message on the same tab serialize rather than race.
  , sdAbortReg :: SessionAbortRegistry
    -- ^ Per-session abort registry (design Blocker Resolution #2). The web
    -- @POST /api/sessions/:id/stop@ endpoint calls 'setSessionAbort' on
    -- this; 'handleSend' looks up the per-session 'AbortFlag' via
    -- 'lookupOrCreateAbortFlag' and passes it into 'mkSessionAgentEnv' as
    -- 'aeAbortFlag'. Mirrors 'sdLocks' (the registry is a session-keyed
    -- map, lazily created per session).
  , sdRepeatReg :: SessionRepeatRegistry
    -- ^ Process-lifetime no-progress repeat registry (session-read
    -- hardening WU4). Sourced from the shared 'ChannelDeps' registry
    -- ('cdRepeatReg') — the SAME instance backs every web turn, so a
    -- session's sliding window survives across requests. 'mkWebTurnDeps'
    -- threads it into 'TurnDeps'; a per-request registry would silently
    -- reset the cross-turn window. Mirrors 'sdAbortReg'.
  , sdTabsHandle :: TabsHandle
    -- ^ The shared tab handle. 'handleSend' auto-tabs the session after a
    -- successful turn (W2 invariant 2: any message sent to a session with
    -- no active tab creates one). Sourced from server-validated 'SessionMeta'
    -- only — never from raw client strings.
  , sdLogger :: SealLogger
    -- ^ The shared logger for structured katip logging. Built once at
    -- startup via 'withSealLogger'.
  , sdIsRemote :: Bool
    -- ^ Whether the untrusted executor runs commands over SSH (remote
    -- mode from the security config). Threaded into 'CloneDeps' so the
    -- deploy-key clone path knows to use agent forwarding (@ssh -A@).
  , sdExecCache :: SessionExecCache
    -- ^ The per-process session-exec + workdir-discovery cache, shared with
    -- the gateway's 'ApiDeps' so a scan runs once per session across ALL
    -- surfaces (turns, /call dispatches, GET /api/sessions/:id/agents).
  , sdRemoteRunner :: Maybe RemoteRunner
    -- ^ Test seam (mirrors 'TurnDeps.tdRemoteRunner'): when 'Just', replaces
    -- 'mkRealRemoteRunner' as the SSH runner used to build the session exec
    -- in mode=remote. 'Nothing' (production) uses the real runner. Gateway
    -- API integration tests inject a recording fake so the composed ssh
    -- argv — the fully-rendered remote command — is observable without a
    -- live SSH host.
  , sdAttachments :: AttachmentStore
    -- ^ Files and images uploaded to a session and not yet sent
    -- ('Seal.Gateway.Attachments').
  , sdHostKeyAdoption :: Maybe (SessionId -> IO HostKeyAdoption)
    -- ^ Optional TOFU host-key adoption capability (mirrors
    -- 'TurnDeps.tdHostKeyAdoption'). 'Nothing' in tests / when no
    -- human-interaction surface is wired.
  , sdMkWorker :: Maybe AgentWorkerBuilder
    -- ^ Test seam (mirrors 'sdRemoteRunner' / 'TurnDeps.tdMkWorker'): when
    -- 'Just', replaces 'buildWorker' as the 'AGENT_START' worker-builder.
    -- 'Nothing' (production) uses the real 'buildWorker' →
    -- 'mkDelegateWorker' path. Gateway API integration tests inject a stub
    -- worker so 'AGENT_START' can run through the gateway without a real
    -- provider call.
  , sdResolveProviderOverride
      :: Maybe (AgentDef -> IO (Either Text (SomeProvider, ModelId, ChildProviderInfo)))
    -- ^ Test seam (issue #154 W2; mirrors 'sdMkWorker'): when 'Just',
    -- replaces 'resolveChild' as the CHILD provider resolver for every
    -- spawn. 'Nothing' (production). Gateway tests inject the harness's
    -- ScriptProvider so orchestrator children run REAL scripted turns.
  , sdMkWorkerStubDepth :: Int
    -- ^ The depth-conditional stub threshold (issue #154 W2; test-only —
    -- production leaves 'sdMkWorker' = 'Nothing'). The harness's default
    -- (2) stubs depth-2+ spawns so orchestrator children run real
    -- scripted turns while grandchildren get the stub.
  , sdWakeMutex :: SessionWakeMutex
    -- ^ Per-session wake-up mutex: ensures only one synthetic turn is
    -- triggered when multiple background sub-agents complete while the
    -- parent session is idle. Without this, N completions fire N
    -- wake-up calls, each consuming a scripted response in tests or
    -- causing redundant LLM calls in production.
  , sdTurnComplete :: SessionId -> Either Text () -> IO ()
    -- ^ Called exactly once when a plain turn settles, with its outcome, so a
    -- caller that spawned the session (the cron fire delegate) can record a
    -- terminal state. Runs in the turn's forked body, including on the path
    -- where the turn threw. No-op for surfaces that do not track turn outcomes.
  , sdEnableIdleWake :: Bool
    -- ^ When True, the wake-up hook is wired into 'TurnDeps'. When False
    -- (tests with scripted providers), the wake-up is disabled so
    -- synthetic turns don't consume scripted responses.
  , sdOnTurnFailure :: Maybe (TurnFailureNotice -> IO ())
    -- ^ Told about every reported turn failure ('tdOnTurnFailure'). The
    -- gateway updates the provider's health from it; 'Nothing' in tests.
  , sdOnProviderAnswered :: Maybe (IO ())
    -- ^ Told after each completed model answer ('tdOnProviderAnswered').
  }

-- | Replace the @call@, @skill@, @stop@, and @model@ specs in a registry with
-- per-request versions (W5: the call/skill dispatcher closes over the
-- request's explicit 'SessionId' instead of reading the process-global
-- @srActive@; the stop spec likewise targets the request's session so a
-- @\/stop@ typed in tab N aborts tab N, not whatever @srActive@ points at;
-- the model spec targets the request's session so a @\/model use@ in tab N
-- updates tab N's @session.json@, not @srActive@'s). The other specs are
-- reused as-is from the startup-built @sdRegistry@.
replaceCallSkillSpecs :: Registry -> CommandSpec -> CommandSpec -> CommandSpec -> CommandSpec -> Registry
replaceCallSkillSpecs baseReg skillSpec callSpec stopSpec modelSpec =
  mkRegistry (filter notPerRequestSpec (registrySpecs baseReg) <> [skillSpec, callSpec, stopSpec, modelSpec])
  where
    notPerRequestSpec s = let CommandName n = csName s in n `notElem` ["call", "skill", "stop", "model"]

-- | Build a 'TurnDeps' from a 'SendDeps' (the web wiring). The unified turn
-- adapter builder is the only place the web's 'SendDeps' shape meets the
-- engine's 'TurnDeps' shape. After W4 collapses 'SendDeps' + 'ChannelDeps'
-- + the CLI closures into one 'TurnDeps', this builder is dropped.
mkWebTurnDeps :: SendDeps -> TurnDeps
mkWebTurnDeps deps = TurnDeps
  { tdPaths        = sdPaths deps
  , tdVault        = sdVault deps
  , tdProvider     = sdProvider deps
  , tdResolve      = sdResolve deps
  , tdRepoReg      = sdRepoReg deps
  , tdAgentReg     = sdAgentReg deps
  , tdAutonomy     = sdAutonomy deps
  , tdBroker       = sdBroker deps
  , tdHarnessReg   = sdHarnessRegistry deps
  , tdTmuxRunner   = sdTmuxRunner deps
  , tdHttpManager  = sdHttpManager deps
  , tdApprovals    = sdApprovals deps
  , tdReplies      = sdReplies deps
  , tdLocks        = sdLocks deps
  , tdAbortReg     = sdAbortReg deps
  , tdRepeatReg    = sdRepeatReg deps
  , tdTabsHandle   = sdTabsHandle deps
  , tdLogger       = sdLogger deps
  , tdIsRemote     = sdIsRemote deps
  , tdBaseBackends = sdBackends deps
  , tdExecCache    = sdExecCache deps
  , tdRemoteRunner = sdRemoteRunner deps
  , tdHostKeyAdoption = Nothing
  , tdMkWorker    = sdMkWorker deps
  , tdResolveProviderOverride = sdResolveProviderOverride deps
  , tdMkWorkerStubDepth = sdMkWorkerStubDepth deps
  , tdOnIdleCompletion = if sdEnableIdleWake deps then Just (wakeIdleSession deps) else Nothing
  , tdOnTurnEnd = if sdEnableIdleWake deps then Just (wakeOnPendingCompletions deps) else Nothing
  , tdOnTurnFailure = sdOnTurnFailure deps
  , tdOnProviderAnswered = sdOnProviderAnswered deps
  , tdSessionSend = SessionSendDeps
      { ssdSend = Just $ \req -> do
          tid <- newTurnId
          -- Record which session sent the message (SESSION_SEND): the
          -- receiving turn stamps it into the request entry's channel,
          -- userId and conversationId, and the transcript shows it as
          -- another session's rather than the operator's. Delivery does not
          -- depend on it — an id that cannot form a source (see
          -- 'mkAgentMessageSource') sends the message unattributed, as
          -- before.
          handleSendPlain deps tid (psrMode req) (psrTo req)
            (mkAgentMessageSource (psrFrom req)) (psrMessage req)
      }
  }

-- | Like 'mkWebTurnDeps' but resolves the per-session adoption handle. Tests
-- keep using the pure builder (adoption 'Nothing').
mkWebTurnDepsFor :: SendDeps -> SessionId -> IO TurnDeps
mkWebTurnDepsFor deps sid = do
  mAdopt <- traverse ($ sid) (sdHostKeyAdoption deps)
  pure (mkWebTurnDeps deps) { tdHostKeyAdoption = mAdopt }

-- | Build the web/chat adoption handle for one session over the shared state.
mkHostKeyAdoptionWeb
  :: AdoptionState -> Maybe StreamBroker -> AskReplyStore
  -> SessionId -> IO HostKeyAdoption
mkHostKeyAdoptionWeb st broker store sid =
  pure (newHostKeyAdoption st sid HostKeyAdoptionConfig
    { hkcProbe     = probeHostKey
    , hkcPinLookup = queryPinnedHost
    , hkcSelfKey   = isSelfKeyBlob defaultHostKeyPaths
    , hkcConfirm   = confirm
    , hkcNotify    = notify
    })
  where
    confirm _ = hostKeyConfirmWeb broker store sid
    notify _ name =
      for_ broker $ \b -> broadcast b (BeEntryRecorded sid (object
        [ "id" .= ("adoption-" <> machineNameText name)
        , "role" .= ("assistant" :: Text)
        , "content" .= ("pinned host key for machine \"" <> machineNameText name <> "\".")
        ]))

-- | Ask whether to trust a machine's host key, the way any other question
-- is asked: the browser gets the same ask frame and needs-you count, Stop
-- cancels it (a rejection), and no answer within two minutes times out.
hostKeyConfirmWeb :: Maybe StreamBroker -> AskReplyStore -> SessionId -> Text -> IO HKA.ConfirmOutcome
hostKeyConfirmWeb broker store sid prompt = do
  r <- timeout (120 * 1000000)
         (askHumanWithOptions store sid prompt opts (announceAsk broker store sid prompt opts AkAskHuman)
            `finally` reportSessionAsks broker store sid)
  pure $ case r of
    Nothing -> HKA.ConfirmTimedOut
    Just (Left AoTimedOut) -> HKA.ConfirmTimedOut
    Just (Left _) -> HKA.Rejected
    Just (Right t) -> if parseTrustReply t then HKA.Confirmed else HKA.Rejected
  where
    opts = [ QuestionOption "Trust this key" "Trust this key"
           , QuestionOption "Reject" "Reject" ]

-- | Tell every browser a question or approval is open, then how many the
-- session now waits on.
announceAsk :: Maybe StreamBroker -> AskReplyStore -> SessionId -> Text -> [QuestionOption] -> AskKind -> AskId -> IO ()
announceAsk mBroker store sid q opts kind qid = for_ mBroker $ \broker -> do
  broadcast broker (BeAsk sid (object
    [ "id" .= askIdText qid
    , "question" .= q
    , "options" .= opts
    , "kind" .= kind
    ]))
  reportSessionAsks mBroker store sid

-- | Every browser learns how many questions and approvals the session waits
-- on: when one opens, and once it is closed in any way (answered, cancelled,
-- timed out).
reportSessionAsks :: Maybe StreamBroker -> AskReplyStore -> SessionId -> IO ()
reportSessionAsks mBroker store sid = do
  open <- pendingForSession store sid
  broadcastNeedsYou mBroker sid
    (length [ () | p <- open, pqiKind p == AkAskHuman ])
    (length [ () | p <- open, pqiKind p == AkGate ])

parseTrustReply :: Text -> Bool
parseTrustReply t =
  T.toLower (T.strip t) `elem`
    ["y", "yes", "trust", "trust this key"]

-- | Per-session wake-up mutex: a map from 'SessionId' to an 'MVar ()'.
-- The first wake-up takes the MVar (non-blocking); subsequent wake-ups
-- find it empty and skip. The MVar is put back after the turn is
-- triggered.
newtype SessionWakeMutex = SessionWakeMutex (TVar (Map SessionId (MVar ())))

newSessionWakeMutex :: IO SessionWakeMutex
newSessionWakeMutex = SessionWakeMutex <$> newTVarIO Map.empty

-- | Try to acquire the wake-up mutex for a session. Returns True if
-- acquired (caller should trigger the wake-up), False if another
-- wake-up is already in progress.
tryAcquireWake :: SessionWakeMutex -> SessionId -> IO Bool
tryAcquireWake (SessionWakeMutex tv) sid = do
  mv <- do
    m <- readTVarIO tv
    case Map.lookup sid m of
      Just l  -> pure l
      Nothing -> do
        l <- newMVar ()
        atomically $ do
          m' <- readTVar tv
          case Map.lookup sid m' of
            Just existing -> pure existing
            Nothing -> do
              writeTVar tv (Map.insert sid l m')
              pure l
  isJust <$> tryTakeMVar mv

-- | Release the wake-up mutex for a session.
releaseWake :: SessionWakeMutex -> SessionId -> IO ()
releaseWake (SessionWakeMutex tv) sid = do
  m <- readTVarIO tv
  case Map.lookup sid m of
    Nothing -> pure ()
    Just mv -> putMVar mv ()

-- | The bound on consecutive synthetic wake-up turns within ONE
-- 'wakeIdleSession' chain. A completion that arrives during a wake-up
-- turn is delivered by a follow-up turn (the loop re-checks the sidecar
-- after each turn), and each follow-up can itself race another
-- completion. The bound turns a pathological case — a provider that
-- cannot be resolved (every wake turn returns before the sidecar is
-- drained), a sidecar that never empties — into a logged Warning instead
-- of an unbounded sequence of model turns. It counts turns within a
-- single chain: a NEW completion event starts a fresh chain at zero.
maxWakeTurns :: Int
maxWakeTurns = 10

-- | The end-of-turn half of the idle wake-up wiring. 'runSessionTurn'
-- calls this from the turn bracket's release action, after the session
-- lock (acquired in the bracket's body) has been released — so a
-- completion that arrived while the turn was in flight, whose wake-up
-- was skipped ("turn in flight"), gets its wake-up now. The sidecar
-- check keeps an ordinary turn cheap: no pending completion, no
-- synthetic turn.
wakeOnPendingCompletions :: SendDeps -> SessionId -> IO ()
wakeOnPendingCompletions deps sid = do
  pending <- pendingCompletionCount (sdPaths deps) sid
  when (pending > 0) $ do
    globalLogIO DebugS (ls ("[idle-diag] turn ended with " <> T.pack (show pending)
      <> " pending sub-agent completion(s): waking sid=" <> sessionIdText sid))
    wakeIdleSession deps sid

-- | Wake-up hook for idle-session completion delivery. When a background
-- sub-agent completes and the parent session is idle (no turn in
-- flight), this function triggers a synthetic turn so the sidecar
-- completions are read and processed by 'runTurnBody'. The per-session
-- wake mutex ensures only one synthetic turn is triggered when multiple
-- completions arrive while idle — the first completion takes the mutex
-- and triggers the turn; subsequent completions find the mutex held and
-- skip (the turn reads ALL completions from the sidecar at once).
--
-- The hook loops: a completion that arrives while the synthetic turn is
-- running cannot be delivered by that turn's own end-of-turn hook (the
-- nested wake skips — this frame still holds the wake mutex), so this
-- frame re-checks the sidecar after each turn and runs the follow-up
-- turn itself. The chain is bounded by 'maxWakeTurns'. The mutex is held
-- only for the duration of one synthetic turn (released in a 'finally',
-- so a turn that throws cannot leak it), and a skipped wake-up is logged
-- at Warning level with the pending count — the skip is where a
-- stranding would start if nothing else delivered the completions.
wakeIdleSession :: SendDeps -> SessionId -> IO ()
wakeIdleSession deps sid = loop (0 :: Int)
  where
    -- One iteration: check the session is idle, take the per-session wake
    -- mutex, run ONE synthetic turn, release the mutex, then re-check the
    -- sidecar — a non-empty sidecar means a completion arrived during the
    -- turn and this frame picks it up.
    loop :: Int -> IO ()
    loop wakeTurns = do
      inFlight <- sessionTurnInFlight (sdLocks deps) sid
      globalLogIO DebugS (ls ("[idle-diag] wakeIdleSession: sid=" <> sessionIdText sid
        <> " inFlight=" <> (if inFlight then "true" else "false")))
      if inFlight
        then logSkipped "turn in flight"
        else do
          acquired <- tryAcquireWake (sdWakeMutex deps) sid
          globalLogIO DebugS (ls ("[idle-diag] wakeIdleSession: sid=" <> sessionIdText sid
            <> " wakeMutexAcquired=" <> (if acquired then "true" else "false")))
          if not acquired
            then logSkipped "wake mutex held"
            else
              if wakeTurns >= maxWakeTurns
                then do
                  -- The chain is bounded: stop and make the stranding
                  -- visible rather than looping forever on a sidecar that
                  -- never drains.
                  releaseWake (sdWakeMutex deps) sid
                  pending <- pendingCompletionCount (sdPaths deps) sid
                  globalLogIO WarningS
                    (ls ("[completion-diag] wake-up chain stopped after " <> T.pack (show maxWakeTurns)
                      <> " consecutive wake-up turns with " <> T.pack (show pending)
                      <> " sub-agent completion(s) still pending for sid=" <> sessionIdText sid
                      <> " — no wake-up is scheduled for them"))
                  appendSessionLog (Just (sessionLogPath (sdPaths deps) sid)) "WARN"
                    ("[completion-diag] wake-up chain stopped after " <> T.pack (show maxWakeTurns)
                      <> " consecutive wake-up turns with " <> T.pack (show pending)
                      <> " sub-agent completion(s) still pending; no wake-up is scheduled for them")
                else do
                  mMeta <- loadSessionMeta (sdPaths deps) sid
                  case mMeta of
                    Nothing -> releaseWake (sdWakeMutex deps) sid
                    Just meta -> do
                      globalLogIO DebugS (ls ("[idle-diag] wakeIdleSession: triggering synthetic turn for sid=" <> sessionIdText sid))
                      caps <- webAskCaps (sdBroker deps) (sdAskReply deps) sid
                      td <- mkWebTurnDepsFor deps sid
                      let adapter = mkWebTurnAdapter deps td caps
                      -- The synthetic message is a minimal prompt; the real
                      -- content the LLM sees comes from the sidecar completions
                      -- injected by runTurnBody.
                      --
                      -- [D3] The mutex is released even when the synthetic
                      -- turn throws: an exception in the turn must not leak
                      -- the per-session wake mutex for the lifetime of the
                      -- process (every later completion would then skip
                      -- with "wake mutex held" and the session could never
                      -- be woken again). The release also happens BEFORE
                      -- the re-check, so a follow-up frame (this loop's
                      -- next iteration, or a concurrent wake) can acquire
                      -- it.
                      -- [WU-5 DoD 3] The lists broadcast also happens inside
                      -- the finally: the wake turn is where a session names
                      -- itself, so subscribers must be told even when the
                      -- synthetic turn throws.
                      _ <- runSessionTurn td adapter meta Nothing idleWakeText
                             `finally` (releaseWake (sdWakeMutex deps) sid
                                        >> triggerBroadcast deps)
                      globalLogIO DebugS (ls ("[idle-diag] wakeIdleSession: synthetic turn completed for sid=" <> sessionIdText sid))
                      -- A completion that arrived during the synthetic turn
                      -- is still in the sidecar: the nested wake-up that
                      -- would have delivered it was skipped (this frame
                      -- held the mutex). This frame picks it up.
                      pending <- pendingCompletionCount (sdPaths deps) sid
                      when (pending > 0) $ do
                        globalLogIO DebugS (ls ("[idle-diag] wakeIdleSession: " <> T.pack (show pending)
                          <> " sub-agent completion(s) arrived during the wake-up turn: follow-up wake for sid="
                          <> sessionIdText sid))
                        loop (wakeTurns + 1)

    -- [completion-diag] A skipped wake-up is where a stranding would start
    -- if nothing else delivered the completions (the process can die
    -- mid-turn, in which case the turn-end pending check never fires), so
    -- the skip is logged at Warning level with the pending count — visible
    -- when it happens, not only in hindsight. Both skip reasons are
    -- normally benign ("turn in flight": the turn's end-of-turn hook will
    -- re-check; "wake mutex held": the frame holding it re-checks after
    -- its turn) — the count tells an operator which case they are in.
    logSkipped :: Text -> IO ()
    logSkipped reason = do
      pendingCount <- pendingCompletionCount (sdPaths deps) sid
      globalLogIO WarningS
        (ls ("[idle-diag] wakeIdleSession: skipping (" <> reason <> ") sid=" <> sessionIdText sid
          <> " pendingCompletions=" <> T.pack (show pendingCount)))
      appendSessionLog (Just (sessionLogPath (sdPaths deps) sid)) "WARN"
        ("[idle-diag] wakeIdleSession: skipping (" <> reason <> "); pendingCompletions="
          <> T.pack (show pendingCount)
          <> " — they stay in the sidecar until a wake-up delivers them")
-- * @taPreTurn@ — fans out the user's message to subscribed chat channels
--   (cross-channel mirroring, @"web"@ label). No 'replySubscribe' (the web
--   isn't an inbox-driven channel handle).
-- * @taChannelLabel@ — constant @"web"@.
-- * @taOnStop@ — 'Just' the reply fan-out so chat channels subscribed to
--   this session receive the final reply.
-- * @taOnUserMessage@ — 'Nothing' (web turns aren't /bg).
-- * @taPostTurn@ — @pure ()@ (the web's @lists@ snapshot is refreshed by
--   'triggerBroadcast' in 'handleSend', not here).
-- * @taStartWiring@ — the engine-owned 'TurnEngine.buildStartWiring' (W4
--   collapsed the per-surface builders into this single one).
mkWebTurnAdapter :: SendDeps -> TurnDeps -> ChannelCaps -> TurnAdapter
mkWebTurnAdapter deps td caps = TurnAdapter
  { taCaps          = caps
  , taPreTurn       = \sid _meta t -> replyFanoutMessage (sdReplies deps) sid "web" t
  , taChannelLabel  = const "web"
  , taOnStop        = Just . replyFanout (sdReplies deps)
  , taOnToolCall    = Just $ \sid opName input ->
      broadcastToolCall (sdBroker deps) sid opName
        (TE.decodeUtf8 (BL.toStrict (A.encode input)))
        secretOpcodes
  , taOnTextDelta   = Nothing
  , taOnUserMessage = const (Just (pure ()))
  , taPostTurn      = \_ _ -> pure ()
  , taStartWiring   = \sessionBackends sid appEnv eCfg operatorCeiling _meta ->
      TurnEngine.buildStartWiring td sessionBackends sid appEnv eCfg operatorCeiling "web"
  , taAcceptedStops = Nothing
  , taOnTurnStart   = pure ()
  }

-- | The outcome of a send request. The HTTP layer ('Seal.Gateway.API') turns
-- this into the JSON response body the frontend's @SendResult@ parses.
data SendOutcome
  = SendSlash Text (Maybe SessionId)
    -- ^ transient slash-command output (no transcript entry). The optional
    -- 'SessionId' is set by slash commands that mint+focus a new session
    -- (e.g. @\/new@) so the frontend can navigate to it. 'Nothing' for
    -- ordinary slash commands.
  | SendAssistant       -- ^ plain turn; reply lands in the transcript
  | SendAnswer Text
    -- ^ a plain message was consumed as the answer to a pending @ASK_HUMAN@
    -- question for the session, so NO turn was started. Carries the answer
    -- that was delivered (a chosen option's label when the human replied with
    -- a number, otherwise their text) so the wire @response@ can confirm it
    -- to a chat channel.
  | SendError Int Text  -- ^ HTTP status code + message (400/404/500)
  | SendAttachmentError AttachmentError
    -- ^ the message's attachments were refused; no turn was started
  deriving stock (Eq, Show)

-- | Encode a 'SendOutcome' as the JSON the frontend's @SendResult@ parses.
-- Errors carry an @error@ field (the frontend logs them); success carries
-- @kind@ + @response@; @\/new@ also carries @session_id@ so the SPA can
-- navigate to the freshly-minted session.
sendOutcomeJson :: SendOutcome -> (Int, Value)
sendOutcomeJson = \case
  SendSlash t mSid ->
    (200, object
      [ "kind" .= ("slash" :: Text)
      , "response" .= t
      , "session_id" .= (sessionIdText <$> mSid)
      ])
  SendAssistant  -> (200, object [ "kind" .= ("assistant" :: Text), "response" .= ("" :: Text) ])
  SendAnswer a   ->
    -- @kind:"answer"@ is distinct from @assistant@ so a surface knows no
    -- turn was started (nothing more will arrive on the stream), and the
    -- @response@ line is a ready-made chat-channel confirmation.
    (200, object [ "kind" .= ("answer" :: Text), "response" .= ("✓ " <> a) ])
  SendError c m  -> (c, apiErrorJson (codeForStatus (mkStatus c "")) m)
  SendAttachmentError e ->
    (statusCode (attachmentErrorStatus e), attachmentErrorJson e)

-- | 'sendOutcomeJson' for a send whose turn got the given id: a started
-- turn's reply also carries its @turnId@.
sendOutcomeJsonForTurn :: Text -> SendOutcome -> (Int, Value)
sendOutcomeJsonForTurn tid outcome = case (outcome, sendOutcomeJson outcome) of
  (SendAssistant, (c, A.Object o)) -> (c, A.Object (KeyMap.insert (Key.fromText "turnId") (A.String tid) o))
  (_, r) -> r

-- | Mint the id of a turn the gateway accepts.
newTurnId :: IO Text
newTurnId = ("t_" <>) . harnessIdToText <$> newHarnessId

-- | Reconstruct the inbound 'MessageSource' from the optional provenance
-- fields of a POST /send body. Every leaf is re-validated by the smart
-- constructors; any invalid leaf makes the whole source 'Nothing' (the turn
-- then falls back to the arrival channel and carries no user id). The
-- conversation id is used only for attribution (requestMeta), never for
-- routing or authorization, so a forged value cannot hijack anything.
mkSendMessageSource :: Maybe Text -> Maybe Text -> Maybe Text -> Maybe MessageSource
mkSendMessageSource mChannel mUserId mConversationId = do
  chText <- mChannel
  cidText <- mConversationId
  kind <- channelKindFromText chText
  cid <- either (const Nothing) Just (mkConversationId cidText)
  uid <- case mUserId of
    Nothing     -> Just Nothing
    Just uidTxt -> Just <$> either (const Nothing) Just (mkUserId uidTxt)
  either (const Nothing) Just (mkMessageSource cid kind uid mempty)

-- | Mint a 'web'-channel 'MessageSource' for a POST /send that did not carry
-- explicit provenance. The conversation id is server-derived from the session
-- id, the (optional) authenticated passkey id is recorded as the user id, and
-- the client IP (when known) rides in the open metadata map under
-- @"clientIp"@. Returns 'Nothing' when the session id cannot be turned
-- into a valid conversation id (should not happen in practice).
mkWebMessageSource :: SessionId -> Maybe Text -> Maybe Text -> Maybe MessageSource
mkWebMessageSource sid mPasskey mIp = do
  cid <- either (const Nothing) Just (mkConversationId ("web:" <> sessionIdText sid))
  kind <- channelKindFromText "web"
  uid <- case mPasskey of
    Nothing -> Just Nothing
    Just p  -> Just <$> either (const Nothing) Just (mkUserId p)
  let open = case mIp of
        Nothing -> Map.empty
        Just ip -> Map.singleton "clientIp" ip
  either (const Nothing) Just (mkMessageSource cid kind uid open)

-- | Mint the 'MessageSource' for a message one session sent another with
-- @SESSION_SEND@.
--
-- The sending agent's session id is the one thing that makes such a message
-- attributable: without it the message arrives in the receiving transcript
-- indistinguishable from something the operator typed, and the model in the
-- receiving session is told a person said it. So the channel is 'Agent'
-- (never the receiving surface's own kind), the sender is the @userId@, and
-- the conversation id is @agent:\<sender session id\>@ — server-derived from
-- the id the opcode already holds, never from message text, so it keeps the
-- invariant in 'Seal.Gateway.Types.MessageSource'.
--
-- 'Nothing' when the id cannot form a conversation id (only possible for a
-- session id longer than 'maxConversationIdLen', since the two charsets
-- overlap and 'SessionId' already excludes a leading dot). The caller sends
-- the message unattributed rather than refusing it: provenance is
-- attribution, not authorization, and losing it must not lose the message.
mkAgentMessageSource :: SessionId -> Maybe MessageSource
mkAgentMessageSource fromSid = do
  cid <- either (const Nothing) Just (mkConversationId ("agent:" <> sessionIdText fromSid))
  uid <- either (const Nothing) Just (mkUserId (sessionIdText fromSid))
  either (const Nothing) Just (mkMessageSource cid Agent (Just uid) mempty)

-- | Parse a POST /send body into its message text and (optional) inbound
-- 'MessageSource'. A missing message reads as @""@ (the routing grammar
-- treats empty input as 'Plain ""'), and a malformed body yields
-- @("", Nothing)@.
parseSendBody :: BL.ByteString -> (Text, Maybe MessageSource)
parseSendBody body =
  case A.decode body :: Maybe Value of
    Just (A.Object o) ->
      ( messageText (KeyMap.lookup (Key.fromText "message") o)
      , mkSendMessageSource
          (asText (KeyMap.lookup (Key.fromText "channel") o))
          (asText (KeyMap.lookup (Key.fromText "userId") o))
          (asText (KeyMap.lookup (Key.fromText "conversationId") o)) )
    _ -> ("", Nothing)
  where
    asText (Just (A.String t)) = Just t
    asText _                   = Nothing
    messageText (Just (A.String t)) = t
    messageText _                   = ""

-- | The attachment ids of a POST /send body: @attachments@, an array of
-- strings. Missing means none; anything else is refused.
parseSendAttachments :: BL.ByteString -> Either Text [Text]
parseSendAttachments body = case A.decode body :: Maybe Value of
  Just (A.Object o) -> case KeyMap.lookup (Key.fromText "attachments") o of
    Nothing -> Right []
    Just A.Null -> Right []
    Just (A.Array xs) -> traverse asId (toList xs)
    Just _ -> Left "attachments must be a list of attachment ids"
  _ -> Right []
  where
    asId (A.String t) = Right t
    asId _ = Left "attachments must be a list of attachment ids"

-- | Read the optional @mode@ of a POST /send body: @"queue"@ is
-- 'SendQueued'; anything else, or none, is the default.
parseSendMode :: BL.ByteString -> SendMode
parseSendMode body = case A.decode body :: Maybe Value of
  Just (A.Object o) | KeyMap.lookup (Key.fromText "mode") o == Just (A.String "queue") -> SendQueued
  _ -> SendAnswersQuestion

-- | Handle POST /api/sessions/:id/send. Loads the session meta by id, routes
-- the text, runs the turn, and returns the 'SendOutcome'. A missing session
-- -> 404; an unknown provider / vault error -> 400; an internal failure ->
-- 500 (logged to stderr).
--
-- A @Plain@ message is offered to the session's pending @ASK_HUMAN@ question
-- first: if one is open, the text is delivered as the answer and the result
-- is 'SendAnswer' (no turn is started, and @ask_resolved@ is broadcast). This
-- is the only way a channel without answer buttons can reply, and it keeps
-- the message from queueing behind the write lock the blocked turn holds.
--
-- After a successful 'Plain'/'SlashCommand'/'NewSession' turn (any outcome
-- that is NOT 'SendError'), auto-tabs the session via
-- 'ensureTabForSession' (W2 invariant 2). The 'TabCommand'/'Focus'/'Inject'
-- routes return 'SendSlash' but no message was sent — they are explicitly
-- excluded from auto-tabbing. The auto-tab is gated on
-- 'Seal.Core.TurnEngine.shouldAutoTab' exactly as the turn engine's own is, so
-- a @\/bg@ session (@channel="bg"@) stays headless.
handleSend :: SendDeps -> SessionId -> Maybe MessageSource -> Text -> IO SendOutcome
handleSend deps sid mSrc rawText = do
  tid <- newTurnId
  handleSendTurn deps tid SendAnswersQuestion sid mSrc rawText

-- | 'handleSend' with the id a started turn gets, and whether the text may
-- answer an open question.
handleSendTurn :: SendDeps -> Text -> SendMode -> SessionId -> Maybe MessageSource -> Text -> IO SendOutcome
handleSendTurn deps tid mode sid mSrc rawText =
  handleSendTurnWithAttachments deps tid mode sid mSrc rawText []

-- | 'handleSendTurn' for a message that names uploaded attachments by id.
-- Attachments go only with a plain message, and such a message always
-- starts a turn: it is never taken as the answer to an open question. The
-- attachments are checked and marked sent together (each belongs to this
-- session and is sent once) before the turn starts.
handleSendTurnWithAttachments
  :: SendDeps -> Text -> SendMode -> SessionId -> Maybe MessageSource -> Text -> [Text]
  -> IO SendOutcome
handleSendTurnWithAttachments deps tid mode sid mSrc rawText attachmentIds = do
  mMeta <- loadSessionMeta (sdPaths deps) sid
  case mMeta of
    Nothing -> pure (SendError 404 "session not found")
    Just meta | not (null attachmentIds) -> case route rawText of
      Right (Plain t) -> do
        noteInboundMessage deps meta
        limits <- loadAttachmentLimits (configFilePath (sdPaths deps))
        taken <- takeAttachments (sdAttachments deps) (_attachmentLimits_maxFilesPerMessage limits) (smId meta) attachmentIds
        case taken of
          Left e -> pure (SendAttachmentError e)
          Right refs -> startPlainTurnWith deps tid meta mSrc t refs
      _ -> pure (SendAttachmentError (AttBadRequest "attachments can only be sent with a plain message"))
    Just meta -> case route rawText of
      Left (ParseError e) -> pure (SendSlash e Nothing)
      Right (Plain t) -> do
        noteInboundMessage deps meta
        -- A blocking ASK_HUMAN keeps the running turn parked on the answer
        -- slot, and that turn holds the session write lock for as long as it
        -- waits ('withSessionLock'). A second turn started for this text can
        -- therefore only queue behind the question it was meant to answer —
        -- for a chat channel with no answer buttons (Signal, Telegram) that
        -- is a permanent deadlock, and it was reported as "my replies to the
        -- bot are ignored". So: offer the text as the answer to a pending
        -- question for this session first, and start a turn only if there is
        -- none. A numbered reply ("2") resolves to that option's label, which
        -- is how a medium without inline keyboards answers a multi-choice ask.
        mAnswered <- case mode of
          SendQueued -> pure Nothing
          SendAnswersQuestion
            | mayAnswer mSrc -> deliverNextAnswerResolvedId (sdAskReply deps) (smId meta) t
            | otherwise -> pure Nothing
        case mAnswered of
          Just (qid, answer, True) -> do
            broadcastAskResolved (sdBroker deps) (smId meta) qid "answered"
            pure (SendAnswer answer)
          -- No pending question (or it was resolved concurrently, in which
          -- case nothing was delivered): route the text as a normal turn.
          _ -> startPlainTurn deps tid meta mSrc t
      Right (SlashCommand cmdName) -> do
        -- W5: no srActive swap bracket. The per-request call/skill
        -- dispatcher closes over the request's explicit sid (see
        -- 'runSlash'). /new still swaps srActive via its ndRebind (the
        -- swap is how /new communicates the new session to
        -- 'newSessionIdIfChangedFrom').
        r <- runSlash deps meta mSrc rawText
        case r of
          SendError _ _ -> pure r
          _            -> do
            -- /tab owns its tab lifecycle (close/resume mutate the list);
            -- auto-tabbing the request's session afterward would resurrect
            -- a tab that /tab close just removed. Skip the auto-tab for
            -- /tab; still broadcast so the frontend reflects any mutation.
            -- A /bg session is headless: never auto-tab it either.
            unless (isTabCommand cmdName) $
              when (shouldAutoTab meta) $
                ensureTabUnlessClosed (sdPaths deps) (sdTabsHandle deps) KindProvider (smId meta)
            triggerBroadcast deps
            pure r
      Right (NewSession _args) -> do
        r <- runSlash deps meta mSrc rawText
        case r of
          SendError _ _ -> pure r
          _            -> do
            when (shouldAutoTab meta) $
              ensureTabUnlessClosed (sdPaths deps) (sdTabsHandle deps) KindProvider (smId meta)
            triggerBroadcast deps
            pure r
      Right (TabCommand _)   -> pure (SendSlash "(tab commands are not supported over the web send endpoint)" Nothing)
      Right CurrentTab        -> do
        tl <- snapshotTabs (sdTabsHandle deps)
        pure $ case lookupByRef tl (BoundSession (smId meta)) of
          Just t  -> SendSlash (renderWebTab t) Nothing
          Nothing -> SendSlash "no current tab" Nothing
      Right (Focus _)        -> pure (SendSlash "(focus is a tab-level operation; use the sidebar)" Nothing)
      Right (Inject _ _)    -> pure (SendSlash "(inject is a tab-level operation; use the sidebar)" Nothing)

-- | Start a plain turn for @t@ asynchronously: fork the turn in a background
-- thread and return 'SendAssistant' immediately. The turn streams updates via
-- the WS broker (entry-update, entry, activity events). The reply is delivered
-- to WS subscribers (web frontend, chat channels).
--
-- Split out of 'handleSend' so the ask-answer branch (which starts NO turn)
-- stays readable.
startPlainTurn :: SendDeps -> Text -> SessionMeta -> Maybe MessageSource -> Text -> IO SendOutcome
startPlainTurn deps tid meta mSrc t = startPlainTurnWith deps tid meta mSrc t []

-- | 'startPlainTurn' with the message's attachments.
startPlainTurnWith :: SendDeps -> Text -> SessionMeta -> Maybe MessageSource -> Text -> [AttachmentRef] -> IO SendOutcome
startPlainTurnWith deps tid meta mSrc t attachments = do
  let sid' = smId meta
      endTurn = broadcastTurnEnded (sdBroker deps) sid' tid
  -- Read the stop count now, before the turn waits for the session: a Stop
  -- sent from here on ends this message instead of being lost.
  abortFlag <- lookupOrCreateAbortFlag (sdAbortReg deps) sid'
  stops <- stopCount abortFlag
  broadcastTurnStarting (sdBroker deps) sid' tid
  void (forkIOLogged (sdLogger deps) "plainTurn" (do
    er <- withExceptionLogging (sdLogger deps) (Just (sessionLogPath (sdPaths deps) sid')) "plainTurn"
            (plainTurnAccepted deps tid meta mSrc (Just stops) t attachments)
          `onException` endTurn TurnFailed
    -- A turn that returns normally after a Stop reached it was stopped.
    stopsNow <- stopCount abortFlag
    endTurn $ case er of
      Right (Right ()) | stopsNow > stops -> TurnStopped
                       | otherwise -> TurnCompleted
      _ -> TurnFailed
    -- Report the outcome to whoever spawned this session (no-op unless someone
    -- registered interest, e.g. the cron scheduler). The thrown-turn case is
    -- reported as a failure rather than silently dropped: a turn that never
    -- runs is exactly what leaves a scheduled job looking permanently
    -- "in flight". A slash command that a cron prompt reached earlier never
    -- gets here at all, which is why the cron delegate rejects such prompts.
    case er of
      Left e -> sdTurnComplete deps sid' (Left (T.pack (show e)))
      Right (Left e) -> sdTurnComplete deps sid' (Left e)
      Right (Right ()) -> do
        sdTurnComplete deps sid' (Right ())
        when (shouldAutoTab meta) $
          ensureTabUnlessClosed (sdPaths deps) (sdTabsHandle deps) KindProvider sid'
        triggerBroadcast deps
    ))
  pure SendAssistant

-- | Send a plain text message without slash routing. Used by @SESSION_SEND@.
-- Handles answer-mode (offer the text as a pending-question answer first),
-- then starts a plain turn. Does NOT handle slash commands or attachments.
-- Returns a slim 'SendPlainOutcome' (not the full web-path 'SendOutcome').
-- | May this inbound message answer a pending question?
--
-- A message another session sent (@SESSION_SEND@ stamps an 'Agent' source) or
-- a background wake must never answer a person's question — the context-window
-- choice among them (someone other than the person must not be able to decide
-- to compact). A source-less send ('Nothing') is treated as a person: that is
-- the pre-existing rule on every other gateway path.
mayAnswer :: Maybe MessageSource -> Bool
mayAnswer Nothing = True
mayAnswer (Just ms) = msChannelKind ms `notElem` [Agent, Background]

handleSendPlain :: SendDeps -> Text -> SendMode -> SessionId -> Maybe MessageSource -> Text -> IO SendPlainOutcome
handleSendPlain deps tid mode sid mSrc t = do
  mMeta <- loadSessionMeta (sdPaths deps) sid
  case mMeta of
    Nothing -> pure (SPOError "session not found")
    Just meta -> do
      noteInboundMessage deps meta
      mAnswered <- case mode of
        SendQueued -> pure Nothing
        SendAnswersQuestion
          | mayAnswer mSrc -> deliverNextAnswerResolvedId (sdAskReply deps) (smId meta) t
          | otherwise -> pure Nothing
      case mAnswered of
        Just (qid, answer, True) -> do
          broadcastAskResolved (sdBroker deps) (smId meta) qid "answered"
          pure (SPOAnswered answer)
        _ -> do
          inFlight <- sessionTurnInFlight (sdLocks deps) (smId meta)
          void (startPlainTurn deps tid meta mSrc t)
          pure (if inFlight then SPOQueued else SPOStarted)

-- | Render the current tab for the web send endpoint: @<index>  <kind>  [label]@.
renderWebTab :: Tab -> Text
renderWebTab t =
  tabIndexToText (tIndex t) <> "  " <> T.pack (show (tKind t))
    <> maybe "" ("  " <>) (tLabel t)

-- | True for slash commands that own their tab lifecycle (@/tab ...@).
-- Used to skip 'ensureTabForSession' on the web send path so a
-- @/tab close N@ that just removed a tab isn't immediately undone by the
-- auto-tab. The head word is checked case-insensitively (the registry
-- lookup is case-insensitive too).
isTabCommand :: Text -> Bool
isTabCommand cmdName =
  let headWord = T.takeWhile (/= ' ') (T.strip cmdName)
  in T.toCaseFold headWord == "tab"

-- | 'ensureTabForSession' is defined in 'Seal.Tabs' and re-exported here for
-- the web send path. See its Haddock there for the contract (idempotent,
-- race-safe, failure logged to stderr ids-only, sources SessionId only from
-- server-validated contexts).

-- | Push a fresh @lists@ snapshot to WS subscribers after a state change
-- (W6 broadcast trigger). No-op when 'sdBroker' is 'Nothing' (tests).
triggerBroadcast :: SendDeps -> IO ()
triggerBroadcast deps =
  case sdBroker deps of
    Nothing     -> pure ()
    Just broker -> broadcastListsSnapshot broker (sdTabsHandle deps) (sdPaths deps)

-- | A person's message always wins: bring a marked session back to @active@,
-- grant it a tab and tell the other clients, before the turn runs.
--
-- This lives at message /ingress/, not at turn start. Two reasons, both
-- requirements: answering a pending question delivers a message without
-- starting a turn, and a synthetic turn ('wakeIdleSession', a sub-agent
-- completion) starts a turn with no message — a completion must not resurrect
-- a session the operator put away.
--
-- Callers invoke it only in a @Right (Plain t)@ arm, never before 'route': a
-- slash command is not a message, and @/tab@ keeps owning its own tab
-- lifecycle.
noteInboundMessage :: SendDeps -> SessionMeta -> IO ()
noteInboundMessage deps meta = do
  changed <- reactivateForMessage (sdPaths deps) (smId meta)
  when changed $ do
    when (shouldAutoTab meta) $
      ensureTabUnlessClosed (sdPaths deps) (sdTabsHandle deps) KindProvider (smId meta)
    triggerBroadcast deps

-- | Load a single session's 'SessionMeta' by id from disk. Returns Nothing
-- when the session directory or session.json is missing or undecodable.
--
-- Thin wrapper over 'readSessionMeta' (the single reader, in the leaf
-- "Seal.Session.Meta" module) so the gateway and the delegation worker share
-- one implementation.
loadSessionMeta :: SealPaths -> SessionId -> IO (Maybe SessionMeta)
loadSessionMeta = readSessionMeta

-- | Resolve the system prompt for a web turn. An ad-hoc
-- 'smSystemOverride' (set via PUT /api/sessions/:id/prompt from the
-- Session setup screen's "Use a one-off agent file" upload) takes
-- precedence over the bound agent's 'adSystem'. Returns 'Nothing' when
-- neither is set. The auto-loaded skill (default @seal-usage@, the
-- fresh-workdir contract) is appended so the model is oriented to its
-- per-session workspace from turn one. Disabled by setting
-- | Run a plain (non-slash) turn through the agent loop. Mirrors
-- 'Seal.Channel.Cli.runCliTui's @plainHandler@ but pulls the session by id
-- and uses the ask/reply-backed 'ChannelCaps' ('webAskCaps') so ASK_HUMAN
-- surfaces the question to the frontend and blocks until the human answers
-- (the web frontend reads replies + questions from the WS stream, not from
-- ccSend).
--
-- After the turn, the reply is fanned out to any chat channels (Telegram,
-- Signal) subscribed to this session via the 'ReplyRegistry', so a web
-- send on a channel-origin tab also delivers the reply to the channel.
plainTurn :: SendDeps -> SessionMeta -> Maybe MessageSource -> Text -> IO (Either Text ())
plainTurn deps meta mSrc t = do
  tid <- newTurnId
  plainTurnAccepted deps tid meta mSrc Nothing t []

-- | 'plainTurn' for the turn with the given id, accepted when the session's
-- stop count was the given value ('startPlainTurn').
plainTurnAccepted :: SendDeps -> Text -> SessionMeta -> Maybe MessageSource -> Maybe Int -> Text -> [AttachmentRef] -> IO (Either Text ())
plainTurnAccepted deps tid meta mSrc mStops t attachments = do
  td <- mkWebTurnDepsFor deps (smId meta)
  caps <- webTurnCaps (sdBroker deps) (sdAskReply deps) (smId meta) (Just tid)
  -- The lists name a session by its first message, and pages reload them
  -- when the turn starts running, which can be before the message is
  -- recorded: so the first message sends the lists once it is on disk.
  untitled <- isNothing <$> firstUserMessageSnippetFast (sdPaths deps) (smId meta)
  let base = mkWebTurnAdapter deps td caps
      adapter = base
        { taAcceptedStops = mStops
        , taOnTurnStart = broadcastTurnPhase (sdBroker deps) (smId meta) tid TurnRunning
        , taOnUserMessage = if untitled then const (Just (triggerBroadcast deps)) else taOnUserMessage base
        }
  outcome <- runSessionTurnWithAttachments td adapter meta mSrc t attachments
  pure (case toError outcome of
          Just err -> Left err
          Nothing  -> Right ())

-- | Start a NEW run of a sub-agent, with the same goal it was given.
--
-- Builds the spawn wiring exactly as a turn does ('runTurnBody': 'mkEnv' over
-- 'defaultConfig', the config loaded from the provider's path, the same
-- 'buildStartWiring' through the adapter). That is deliberate — a re-run must
-- pass the same gate and be recorded the same way an agent-driven spawn is, so
-- reaching it by a second construction would be a second set of rules.
--
-- The new run is an ordinary spawn of the PARENT session, so it lands under the
-- parent the panel reads and appears there like any other child. It gets a
-- fresh child session; the previous one is history and is not reused.
sendSubagentAgain
  :: SendDeps -> SessionId -> Text -> Text
     -- ^ parent session, agent-def id, goal
  -> IO (Either Text ())
sendSubagentAgain deps parentSid agentId goal = do
  mMeta <- loadSessionMeta (sdPaths deps) parentSid
  case mMeta of
    Nothing -> pure (Left "session not found")
    Just meta -> sendWith meta
  where
    sendWith meta = do
      td <- mkWebTurnDepsFor deps parentSid
      caps <- webTurnCaps (sdBroker deps) (sdAskReply deps) parentSid Nothing
      let adapter = mkWebTurnAdapter deps td caps
      appEnv <- mkEnv (sdLogger deps) defaultConfig
      eCfg <- loadRuntimeConfig (prConfigPath (sdProvider deps))
      let operatorCeiling = either (const defaultRetrievalMaxScanBytes) retrievalMaxScanBytes eCfg
          wiring = taStartWiring adapter (sdBackends deps) parentSid appEnv eCfg operatorCeiling meta
      r <- runApp appEnv $ opRun (agentStartOp wiring) localBackend (object
            [ "id" .= agentId
            , "goal" .= goal
            ])
      pure $ if orIsError r
        then Left (T.intercalate "\n" [ t | TrpText t <- orParts r ])
        else Right ()

-- | Run a slash command. The output is collected via a 'ChannelCaps' whose
-- 'ccSend' appends to an MVar-backed list, then returned as the @response@.
-- 'ccPrompt' routes through the ask/reply store so ASK_HUMAN (e.g. from a
-- slash command that delegates to the agent) surfaces to the frontend.
--
-- For @\/new@ specifically: the command's 'ndRebind' swaps the active-session
-- ref ('sdSession') to the freshly-minted session. After the action runs, we
-- re-read the active session and, if its id differs from the one we entered
-- with, include the new id in the 'SendSlash' outcome so the frontend can
-- navigate to it. (This avoids widening the 'CommandAction' contract or
-- threading a per-call IORef through the registry.)
runSlash :: SendDeps -> SessionMeta -> Maybe MessageSource -> Text -> IO SendOutcome
runSlash deps meta mSrc fullLine = do
  outVar <- newMVar ([] :: [Text])
  askCaps <- webAskCaps (sdBroker deps) (sdAskReply deps) (smId meta)
  let caps = askCaps { ccSend = \t' -> modifyMVar_ outVar (\acc -> pure (acc <> [t'])) }
      sid = smId meta
  td <- mkWebTurnDepsFor deps sid
  let -- W5: build a per-request call dispatcher that closes over the
      -- request's explicit sid (no srActive swap). The sdRegistry is
      -- rebuilt per-request by replacing the call/skill specs with
      -- per-request versions; the rest of the specs are reused as-is.
      perRequestCallDispatcher = webCallDispatcher deps td sid
  -- Session-aware skill backend: includes workdir-discovered skills from
  -- cloned repos (via the same cachedWorkdirScan the turn engine uses),
  -- not just the base user + built-in skills.
  sessionSkills <- sessionSkillBackend td sid
  let perRequestRegistry = replaceCallSkillSpecs (sdRegistry deps)
        (skillCommandSpec sessionSkills perRequestCallDispatcher)
        (callCommandSpec perRequestCallDispatcher)
        (stopCommandSpecForSession (sdAbortReg deps) (bRunRecords (sdBackends deps)) sid
           (\s -> broadcastTurnsStopping (sdBroker deps) s >> cancelSessionQuestions deps s)
           (mkStopTranscriptWriter (sdPaths deps) (sdLocks deps) (sdBroker deps)))
        (modelCommandSpecForSession (sdProvider deps) (sdPaths deps) (pure sid)
           (mkModelTranscriptWriter (sdPaths deps) (sdLocks deps) (sdBroker deps)))
  -- Snapshot the active-session ref BEFORE the action runs. The web
  -- gateway is multi-session: @srActive@ is a process-global ref that
  -- points at whatever session the last @\/new@ (or session creation)
  -- left it at — which may be a DIFFERENT session than the one this
  -- request is operating on. Comparing the post-action @srActive@ to
  -- the request's sid would falsely report a change for every session
  -- that isn't currently "active", causing the frontend to navigate
  -- away on benign slash commands like @\/skill list@. Instead we
  -- compare before vs after: only a slash command that actually
  -- swapped @srActive@ during THIS call (e.g. @\/new@) reports a
  -- change.
  activeBefore <- readIORef (srActive (sdSession deps))
  d <- ingest perRequestRegistry (sdPreprocess deps) (RawInbound fullLine)
  case d of
    DispatchAction (CommandAction act) -> do
      mFollowUp <- act caps
      chunks <- readMVar outVar
      -- If the action swapped the active session (e.g. /new), thread the
      -- new sid into the outcome so the frontend navigates to it.
      mNewSid <- newSessionIdIfChangedFrom deps (smId activeBefore)
      -- When the command signals a follow-up turn (e.g. /skill load),
      -- run the turn so the LLM runs immediately. The follow-up text
      -- becomes the user message 'runTurn' writes to conversation.jsonl;
      -- the skill body is already there from 'recordSkillLoadResult'.
      case mFollowUp of
        Just t -> do
          _ <- plainTurnWithCaps deps meta mSrc caps t
          pure (SendSlash (T.intercalate "\n" chunks) mNewSid)
        Nothing -> pure (SendSlash (T.intercalate "\n" chunks) mNewSid)
    ShowText t -> pure (SendSlash t Nothing)
    Rejected t -> pure (SendError 400 t)
    PlainMessage t -> do
      er <- plainTurnWithCaps deps meta mSrc caps t
      case er of
        Left err -> pure (SendError 400 err)
        Right () -> do
          chunks <- readMVar outVar
          pure (SendSlash (T.intercalate "\n" chunks) Nothing)

-- | After a slash action runs, check whether the active session changed
-- DURING this call. Returns the new 'SessionId' if 'sdSession' now points
-- at a different session than @beforeSid@ (the snapshot taken before the
-- action ran); 'Nothing' otherwise. Used by @\/new@ to thread the
-- freshly-minted sid into the 'SendSlash' outcome. Comparing to the
-- pre-action snapshot (rather than the request's sid) avoids false
-- positives on multi-session web gateways where @srActive@ may already
-- point at a different session than the one this request targets.
newSessionIdIfChangedFrom :: SendDeps -> SessionId -> IO (Maybe SessionId)
newSessionIdIfChangedFrom deps beforeSid = do
  active <- readIORef (srActive (sdSession deps))
  if smId active == beforeSid
    then pure Nothing
    else pure (Just (smId active))

-- | The plain-turn helper for a slash-dispatched PlainMessage (when the
-- preprocess chain passes a leading-/ line through but the registry doesn't
-- claim it). Mirrors 'plainTurn' but takes the caller's caps.
plainTurnWithCaps :: SendDeps -> SessionMeta -> Maybe MessageSource -> ChannelCaps -> Text -> IO (Either Text ())
plainTurnWithCaps deps meta mSrc caps t = do
  td <- mkWebTurnDepsFor deps (smId meta)
  let adapter = mkWebTurnAdapter deps td caps
  outcome <- runSessionTurn td adapter meta mSrc t
  pure (case toError outcome of
          Just err -> Left err
          Nothing  -> Right ())

-- | Build a 'CallDispatcher' for the web channel. Resolves the active
-- session at call time, opens its transcript, builds the session's ISA
-- registry, and dispatches the opcode via 'Seal.ISA.Dispatch.dispatch'
-- under 'Full' autonomy semantics (the operator is the approver by
-- typing @/call@). Mirrors 'plainTurnWithCaps' but invokes 'dispatch'
-- directly instead of 'runTurn'. Returns the structured result for
-- 'Seal.Command.Call.renderOpResult' to render.
-- | Build a 'CallDispatcher' for the web channel. Closes over the request's
-- explicit 'SessionId' (W5: no longer reads the process-global @srActive@).
-- Delegates to the unified 'TurnEngine.callDispatcher'.
webCallDispatcher :: SendDeps -> TurnDeps -> SessionId -> CallDispatcher
webCallDispatcher deps td sid callOpName val = do
  caps <- webAskCaps (sdBroker deps) (sdAskReply deps) sid
  TurnEngine.callDispatcher td caps sid "web" callOpName val

-- | Build the web 'ChannelCaps' for a per-turn 'AskReplyStore'. 'ccSend'
-- accumulates streaming text deltas and broadcasts an @entry-update@ WS event
-- so the web frontend sees the response grow live (token-by-token) instead of
-- appearing only after the full LLM stream completes. The frame's content is
-- the current response's text only ('ccResponseStart' starts it afresh); the
-- whole turn's text rides along as @turnText@ for the chat channels' single
-- bubble. 'ccPrompt' drives the
-- full ask/reply primitive: it mints a pending question (carrying the opcode
-- metadata when provided), broadcasts a 'BeAsk' event so the frontend renders
-- it, and blocks on the store until the human answers via POST
-- /api/sessions/:id/questions/:qid/answer (or the question is
-- cancelled/timed out). The returned 'Text' is the approval scope's wire form
-- (e.g. @"once"@, @"for_session"@, @"always"@, @"rejected"@) for the confirmation
-- gate, or the human's typed reply for @ASK_HUMAN@. 'ccPromptSecret' is
-- fail-closed.
webAskCaps
  :: Maybe StreamBroker -> AskReplyStore -> SessionId -> IO ChannelCaps
webAskCaps mBroker store sid = webTurnCaps mBroker store sid Nothing

-- | The reply the web stream is previewing: its id (made when the model
-- call starts), how many frames it has had, and its text so far.
data LiveResponse = LiveResponse
  { _liveResponse_id :: !(Maybe Text)
  , _liveResponse_rev :: !Int
  , _liveResponse_text :: !Text
  }

-- | 'webAskCaps' for the turn with the given id: each preview frame and
-- each saved reply also name the turn. Each model call gets a response
-- id; its frames carry the id and an update number ('rev') that starts at
-- 1, and the loop saves the same id on the reply's transcript entry.
webTurnCaps
  :: Maybe StreamBroker -> AskReplyStore -> SessionId -> Maybe Text -> IO ChannelCaps
webTurnCaps mBroker store sid mTurnId = do
  accRef <- newIORef ("" :: Text)
  respRef <- newIORef LiveResponse { _liveResponse_id = Nothing, _liveResponse_rev = 0, _liveResponse_text = "" }
  shownRef <- newIORef ("" :: Text)
  lastEditRef <- newIORef (Nothing :: Maybe UTCTime)
  lastLenRef <- newIORef (0 :: Int)
  let caps = def
        { ccSend = \delta -> case mBroker of
            Nothing -> pure ()
            Just broker -> do
              acc <- atomicModifyIORef' accRef (\a -> (a <> delta, a <> delta))
              _ <- atomicModifyIORef' respRef (\r -> (r { _liveResponse_text = _liveResponse_text r <> delta }, ()))
              -- Rate-limit the broadcast (issue #198, part 2): gate on
              -- shouldEdit (1500ms interval / 80-codepoint threshold) so
              -- rapid deltas coalesce instead of one BeEntryUpdate per
              -- provider token chunk. Each frame carries the FULL
              -- accumulated text, so unthrottled emission was O(N²) bytes
              -- per response and flooded WS subscribers (the chat-channel
              -- loop logged 43 entry-updates for a ~40-word reply).
              -- The web frontend re-renders the same "streaming" sentinel
              -- placeholder at whatever cadence frames arrive, so
              -- coalescing loses nothing; the final entry arrives via the
              -- normal BeEntryRecorded path regardless.
              --
              -- The threshold measures NEW codepoints since the last
              -- broadcast (accLen - lastLen), not the total: the
              -- accumulator only grows within a response, so a
              -- total-length threshold would force an edit on EVERY delta
              -- once the text passed 80 codepoints — degenerating back to
              -- per-delta emission for any response longer than a
              -- sentence.
              now <- getCurrentTime
              mLast <- readIORef lastEditRef
              lastLen <- readIORef lastLenRef
              let newLen = T.length acc - lastLen
              when (shouldEdit streamUpdateConfig now mLast newLen) $ do
                live <- atomicModifyIORef' respRef (\r ->
                  let r' = r { _liveResponse_rev = _liveResponse_rev r + 1 } in (r', r'))
                -- A turn's reply is also kept for the session state route;
                -- the turn's end clears it.
                for_ ((,) <$> _liveResponse_id live <*> mTurnId) $ \(rid, tid) ->
                  setLiveReply broker sid LiveReply
                    { _liveReply_responseId = rid, _liveReply_turnId = Just tid
                    , _liveReply_rev = _liveResponse_rev live, _liveReply_text = _liveResponse_text live }
                broadcast broker (BeEntryUpdate sid (streamingEntryJson
                  (_liveResponse_text live) acc (_liveResponse_id live) mTurnId (_liveResponse_rev live)))
                writeIORef shownRef (_liveResponse_text live)
                writeIORef lastEditRef (Just now)
                writeIORef lastLenRef (T.length acc)
        , ccResponseStart = do
            rid <- ("r_" <>) . harnessIdToText <$> newHarnessId
            writeIORef respRef LiveResponse { _liveResponse_id = Just rid, _liveResponse_rev = 0, _liveResponse_text = "" }
            writeIORef shownRef ""
            for_ mBroker (`clearLiveReply` sid)
            pure (Map.fromList (("responseId", A.String rid) : [ ("turnId", A.String t) | Just t <- [mTurnId] ]))
        , ccResponseRestart = do
            -- A retried model call starts its text afresh. Drop what the
            -- failed attempt streamed from this response's preview and from
            -- the tail of the turn's text (earlier replies of the turn stay),
            -- open the edit gate so the retry's first delta shows at once,
            -- and tell subscribers the preview is empty again — the person
            -- watching sees one answer, not the dead attempt's text followed
            -- by the retry's. The response keeps its id: the transcript
            -- records one entry for the call, under the id 'ccResponseStart'
            -- returned.
            r <- readIORef respRef
            let dead = _liveResponse_text r
            shown <- readIORef shownRef
            writeIORef shownRef ""
            acc <- atomicModifyIORef' accRef (\a ->
              let a' = if dead `T.isSuffixOf` a then T.dropEnd (T.length dead) a else a
              in (a', a'))
            writeIORef respRef r { _liveResponse_text = "" }
            writeIORef lastEditRef Nothing
            writeIORef lastLenRef (T.length acc)
            -- A frame showed the dead attempt's text: tell subscribers it is
            -- gone. When nothing was shown there is nothing to undo.
            unless (T.null shown) $ for_ mBroker $ \broker -> do
              live <- atomicModifyIORef' respRef (\x ->
                let x' = x { _liveResponse_rev = _liveResponse_rev x + 1 } in (x', x'))
              for_ ((,) <$> _liveResponse_id live <*> mTurnId) $ \(rid, tid) ->
                setLiveReply broker sid LiveReply
                  { _liveReply_responseId = rid, _liveReply_turnId = Just tid
                  , _liveReply_rev = _liveResponse_rev live, _liveReply_text = "" }
              broadcast broker (BeEntryUpdate sid (streamingEntryJson
                "" acc (_liveResponse_id live) mTurnId (_liveResponse_rev live)))
        , ccPrompt = \(AskPrompt q opts kind) -> do
            askIdRef <- newIORef (Nothing :: Maybe AskId)
            let notify qid = do
                  writeIORef askIdRef (Just qid)
                  announceAsk mBroker store sid q opts kind qid
                reportNeedsYou = reportSessionAsks mBroker store sid
                cleanup = do
                  mQid <- readIORef askIdRef
                  for_ mQid $ \qid -> do
                    _ <- cancelAsk store qid
                    -- askHumanCore reaps the pending entry on exception before
                    -- this handler runs, so cancelAsk can return False; dismiss
                    -- the card unconditionally for the id we recorded.
                    broadcastAskResolved mBroker sid qid "cancelled"
            outcome <- ((case kind of
              AkGate -> askGate store sid q Nothing notify
              AkAskHuman -> do
                r <- askHumanWithOptions store sid q opts notify
                pure (fmap (AskReply ScopeOnce) r))
              `onException` cleanup)
              `finally` reportNeedsYou
            pure $ case (kind, outcome) of
              (_, Right ar) -> arText ar
              -- A cancelled or timed-out gate: the sentinel text the loop
              -- maps to a truthful, uncached denial.
              (AkGate, Left AoTimedOut) -> sentinelTimedOut
              (AkGate, Left _) -> sentinelCancelled
              -- A cancelled or timed-out ASK_HUMAN: a truthful non-answer
              -- for the model — never a fabricated human reply.
              (AkAskHuman, Left AoTimedOut) -> "(timed out — no answer given)"
              (AkAskHuman, Left AoCancelled) -> "(cancelled — no answer given)"
              (AkAskHuman, Left AoAnswered) -> "(no answer given)"
        }
  pure caps

-- | The stream-progress limiter config for web streaming updates.
-- Matches the chat-channel client's 'Seal.Channels.Chat.RateLimit'
-- defaults (1500ms edit interval, 80-codepoint threshold) so the server
-- emits entry-updates at the same cadence subscribers render them. Pure
-- constant; the config is not user-tunable (the thresholds are the
-- observed-good defaults from the CLI's streaming implementation).
streamUpdateConfig :: StreamProgressConfig
streamUpdateConfig = StreamProgressConfig
  { spcEnabled = True
  , spcEditIntervalMs = 1500
  , spcBufferThreshold = 80
  , spcCursor = "\x2589"
  }

-- | Build a synthetic streaming @entry-update@ JSON envelope for the
-- accumulated text so far. The entry id is the fixed sentinel @"streaming"@
-- so the frontend's 'reconcileEntries' replaces the same placeholder in place
-- as text grows. When the final @entry@ event arrives (after the response is
-- recorded to the transcript), the frontend evicts the streaming placeholder
-- and inserts the real entry. The payload mirrors a response entry's shape so
-- the frontend's 'transcriptToMessages' renders it as an assistant message.
-- @turnText@ carries every reply of the turn so far; @responseId@,
-- @turnId@ and @rev@ say which reply this is and how new the frame is.
streamingEntryJson :: Text -> Text -> Maybe Text -> Maybe Text -> Int -> Value
streamingEntryJson text turnText mResponseId mTurnId rev = object
  [ "id"        .= ("streaming" :: Text)
  , "turnText"  .= turnText
  , "responseId" .= mResponseId
  , "turnId"    .= mTurnId
  , "rev"       .= rev
  , "timestamp" .= ("" :: Text)
  , "direction" .= ("response" :: Text)
  , "payload"   .= object
      [ "content" .= [object ["type" .= ("text" :: Text), "text" .= text]]
      ]
  , "harness"   .= (Nothing :: Maybe Text)
  , "model"     .= (Nothing :: Maybe Text)
  , "channel"   .= (Nothing :: Maybe Text)
  , "userId"    .= (Nothing :: Maybe Text)
  , "internal"  .= (Nothing :: Maybe Bool)
  , "raw"       .= ("" :: Text)
  ]

-- | Close every open question of a session as cancelled and tell
-- subscribers, so a turn waiting on one ends. Used by Stop.
cancelSessionQuestions :: SendDeps -> SessionId -> IO ()
cancelSessionQuestions deps sid = do
  open <- pendingForSession (sdAskReply deps) sid
  cancelSessionAsks (sdAskReply deps) sid
  for_ open $ \q -> broadcastAskResolved (sdBroker deps) sid (pqiId q) "cancelled"

-- | Notify the broker that a pending question was resolved (answered or
-- cancelled) so the frontend dismisses it. 'Nothing' broker (tests) is a
-- no-op.
broadcastAskResolved
  :: Maybe StreamBroker -> SessionId -> AskId -> Text -> IO ()
broadcastAskResolved mBroker sid qid resolution =
  case mBroker of
    Nothing -> pure ()
    Just broker ->
      broadcast broker (BeAskResolved sid (object
        [ "id" .= askIdText qid
        , "resolution" .= resolution
        ]))

-- | Handle @POST /api/sessions/:id/setup-repo@: clone a repo into the
-- session's workdir before the first turn. The web "set up repo" combo box
-- calls this. Rather than calling 'cloneRepoIO' directly (which is
-- unaudited — a side channel that never appears in the transcript), this
-- dispatches the real 'SETUP_REPO' opcode via 'webCallDispatcher'. The
-- clone (and any failure) is therefore recorded in the session's
-- transcript exactly like a model-invoked SETUP_REPO, so the user sees it
-- in the chat and any error is visible there — not silent.
--
-- The 'srActive' ref is scoped to the target session for the duration of
-- the dispatch (the web gateway is multi-session; 'webCallDispatcher'
-- reads 'srActive' to pick the transcript), then restored.
--
-- The optional @branch@ (or tag) is cloned/checked out instead of the
-- remote's default branch. Both arguments are validated by
-- 'validateSetupRepoArgs' (the opcode's own input parser) BEFORE the
-- session lookup, so a rejected url/branch never touches the session
-- store.
--
-- Returns @Left err@ for an invalid url/branch or a dispatch failure;
-- @Right msg@ with the opcode's text result (the
-- clone/no-op/switched/conflict/failure message) for the API layer to
-- pass through to the frontend.
handleSetupRepo :: SendDeps -> SessionId -> Text -> Maybe Text -> IO (Either Text Text)
handleSetupRepo deps sid url mBranch =
  case validateSetupRepoArgs url mBranch of
    Left err -> pure (Left err)
    Right (cleanUrl, validBranch) -> do
      mMeta <- loadSessionMeta (sdPaths deps) sid
      case mMeta of
        Nothing -> pure (Left "session not found")
        Just _targetMeta -> do
          -- Dispatch SETUP_REPO via the audited path (records into the
          -- transcript + broadcasts the entry so the frontend sees it).
          -- W5: the dispatcher takes the explicit sid (no srActive swap).
          td <- mkWebTurnDepsFor deps sid
          let dispatcher = webCallDispatcher deps td sid
              payload = setupRepoInput cleanUrl (fmap branchNameText validBranch)
          res <- dispatcher (OpName "SETUP_REPO") payload
          case res of
            Left dErr -> pure (Left ("SETUP_REPO dispatch failed: " <> renderDispatchError dErr))
            Right opRes ->
              if orIsError opRes
                then pure (Left (opResultText opRes))
                else pure (Right (opResultText opRes))

-- | The SETUP_REPO dispatch payload for the web setup-repo path:
-- @{\"url\": u}@ when no branch is requested, @{\"url\": u, \"branch\": b}@
-- otherwise. The branch key is omitted — never @null@ — when it is absent,
-- blank, or whitespace-only, and is trimmed, so the payload stays backward
-- compatible with every caller/consumer that predates the field.
setupRepoInput :: Text -> Maybe Text -> Value
setupRepoInput url mBranch =
  case fmap T.strip mBranch of
    Just b | not (T.null b) -> object ["url" .= url, "branch" .= b]
    _                       -> object ["url" .= url]

-- | Validate the web setup-repo arguments (url + optional branch) by
-- building the exact SETUP_REPO dispatch payload and running it through
-- the opcode's own input parser. Validation therefore has ONE
-- implementation: the rules, and the error text (including the
-- @SETUP_REPO:@ prefix), are the opcode's. Returns the cleaned url and the
-- validated 'BranchName' ('Nothing' when no branch was requested).
validateSetupRepoArgs :: Text -> Maybe Text -> Either Text (Text, Maybe BranchName)
validateSetupRepoArgs url mBranch = parseSetupRepoInput (setupRepoInput url mBranch)

-- | Join the text parts of an 'OpResult' into a single message (the
-- clone/no-op/conflict/failure text from SETUP_REPO).
opResultText :: OpResult -> Text
opResultText r = T.intercalate "\n" [ t | TrpText t <- orParts r ]

-- | Deliver an answer to a pending question for a session. Returns 'True'
-- if the answer was accepted (the question was pending and not yet
-- answered). Also broadcasts 'BeAskResolved' so the frontend dismisses the
-- question. A 'Left' parse error is returned for a malformed ask id or
-- approval scope.
handleAnswerDelivery
  :: SendDeps -> SessionId -> Text -> ApprovalScope -> IO (Either Text Bool)
handleAnswerDelivery deps sid qidTxt scope =
  case parseAskId qidTxt of
    Left e -> pure (Left e)
    Right qid -> do
      let reply = AskReply scope (approvalScopeText scope)
      accepted <- deliverAnswer (sdAskReply deps) qid reply
      when accepted $ do
        broadcastAskResolved (sdBroker deps) sid qid "answered"
        -- An accepted answer IS the person's message (§5.1 path C), so it
        -- returns a parked session exactly as a plain message does.
        mMeta <- loadSessionMeta (sdPaths deps) sid
        for_ mMeta (noteInboundMessage deps)
      pure (Right accepted)

-- | Deliver a free-text answer (a chosen option's label or a typed "Other"
-- reply) to a pending ASK_HUMAN question. The 'ApprovalScope' is always
-- 'ScopeOnce' (ASK_HUMAN replies are never cached). Returns 'True' if the
-- answer was accepted. Broadcasts 'BeAskResolved' so the frontend dismisses
-- the question. A 'Left' parse error is returned for a malformed ask id.
handleAnswerTextDelivery
  :: SendDeps -> SessionId -> Text -> Text -> IO (Either Text Bool)
handleAnswerTextDelivery deps sid qidTxt answerText =
  case parseAskId qidTxt of
    Left e -> pure (Left e)
    Right qid -> do
      mKind <- lookupAskKind (sdAskReply deps) qid
      let accept reply = do
            accepted <- deliverAnswer (sdAskReply deps) qid reply
            when accepted $ do
              broadcastAskResolved (sdBroker deps) sid qid "answered"
              -- Same as 'handleAnswerDelivery': an accepted answer is the
              -- person's message, so it reactivates a parked session.
              mMeta <- loadSessionMeta (sdPaths deps) sid
              for_ mMeta (noteInboundMessage deps)
            pure (Right accepted)
      case mKind of
        Just AkGate ->
          -- Gate asks accept only the explicit scope words — arbitrary
          -- text is never an approval decision (the caller routes it as a
          -- normal message instead).
          case gateDeliveryWord answerText of
            Just scope -> accept (AskReply scope (approvalScopeText scope))
            Nothing -> pure (Left "gate questions accept only approval scope words (e.g. 'allow once', 'reject')")
        _ -> accept (AskReply ScopeOnce answerText)

-- | Parse the POST .../questions/:qid/answer body. Accepts EITHER
-- @{scope: "once|for_session|always|rejected"}@ (the confirmation gate) OR
-- @{answer: "<text>"}@ (ASK_HUMAN). Returns 'Right (Left scope)' for the
-- scope path, 'Right (Right answerText)' for the answer path. 'Left' with
-- an error message when both fields are present (ambiguous), neither is
-- present, or a value is malformed. This is the explicit both-reject parser
-- (gate: Security #6) — a body with both @scope@ and @answer@ is rejected
-- with 400, NOT silently delivering @answer@ with @scope@ semantics.
parseAnswerBody :: BL.ByteString -> Either Text (Either ApprovalScope Text)
parseAnswerBody body =
  case A.decode body :: Maybe A.Value of
    Just (A.Object o) ->
      let mScope  = KeyMap.lookup (Key.fromText "scope") o
          mAnswer = KeyMap.lookup (Key.fromText "answer") o
      in case (mScope, mAnswer) of
        (Just (A.String t), Nothing) ->
          case parseApprovalScope t of
            Right scope -> Right (Left scope)
            Left e -> Left e
        (Nothing, Just (A.String t)) -> Right (Right t)
        (Just _, Just _) -> Left "ambiguous: send either {scope} or {answer}, not both"
        (Nothing, Nothing) -> Left "missing 'scope' or 'answer' field"
        (Just _, Nothing) -> Left "invalid 'scope' field (expected a string)"
        (Nothing, Just _) -> Left "invalid 'answer' field (expected a string)"
    _ -> Left "invalid JSON body"

-- | Cancel a pending question for a session. Returns 'True' if the question
-- was pending and is now cancelled. Broadcasts 'BeAskResolved' so the
-- frontend dismisses the question.
handleAskCancel
  :: SendDeps -> SessionId -> Text -> IO (Either Text Bool)
handleAskCancel deps sid qidTxt =
  case parseAskId qidTxt of
    Left e -> pure (Left e)
    Right qid -> do
      mKind <- lookupAskKind (sdAskReply deps) qid
      case mKind of
        Just AkGate -> do
          -- The web Reject button on a gate: a deliberate human rejection.
          -- Deliver it as a scope reply so it records and caches as one,
          -- and broadcast so the panel unmounts.
          accepted <- deliverAnswer (sdAskReply deps) qid
                       (AskReply ScopeRejected (approvalScopeText ScopeRejected))
          when accepted $
            broadcastAskResolved (sdBroker deps) sid qid "rejected"
          pure (Right accepted)
        _ -> do
          cancelled <- cancelAsk (sdAskReply deps) qid
          when cancelled $
            broadcastAskResolved (sdBroker deps) sid qid "cancelled"
          pure (Right cancelled)
