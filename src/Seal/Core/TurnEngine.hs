{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
-- | The unified turn engine — the single implementation of the ISA registry
-- builder, the child registry builder, the system-prompt resolver, and the
-- turn body ('runSessionTurn').
--
-- This module replaces the three duplicated implementations that lived in
-- 'Seal.Gateway.Send.buildWebRegistry' + 'plainTurn',
-- 'Seal.Channel.Cli.cliIsaReg' + 'withCliTurn'. The structural guarantee: a
-- new opcode added to 'buildSessionRegistry' is available on all four
-- surfaces (Web, TUI, Telegram, Signal) with zero additional wiring per
-- surface, and a turn behaves identically regardless of which surface
-- originates it.
module Seal.Core.TurnEngine
  ( buildSessionRegistry
  , sessionToolNames
  , buildChildRegistryAdapter
  , resolveSystemPrompt
  , TurnDeps (..)
  , reportTurnFailure
  , TurnFailureReport (..)
  , TurnFailureNotice (..)
  , TurnAdapter (..)
  , TurnOutcome (..)
  , runSessionTurn
  , runSessionTurnWithAttachments
  , shouldAutoTab
  , callDispatcher
  , buildStartWiring
  , buildWorker
  , LoopLimits (..)
  , loopLimits
  , sessionSkillBackend
  , broadcastNewEntries
  , loadSessionMeta
  , broadcastSessionEntries
  , announceContextWarning
  , wireChoiceCaps
  , scrubbedGoal
  , childSessionOf
  , choicePromptTimeoutUs
  , notifyOriginator
  ) where

import Control.Exception (SomeException, bracket, catch, throwIO)
import Control.Applicative ((<|>))
import Control.Monad (forM_, unless, void, when)
import Data.Aeson (Value (..))
import Data.Aeson qualified as Aeson
import Data.Aeson.Types (parseMaybe, withObject, (.:))
import Data.Foldable (for_)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Set (member, fromList)
import Data.Map.Strict qualified as Map
import Data.Either (fromRight)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime, getCurrentTime)
import Network.HTTP.Client (Manager)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.Random (randomRIO)

import Seal.Agent.Def.Backend qualified as Def
import Seal.Agent.Def.Types (adSystem, AgentDef (..), AgentDefId)
import Seal.Agent.Env (AgentEnv (..), TurnEnv (..), mkSessionAgentEnv)
import Seal.Agent.StreamTimeout (defaultStreamTimeoutConfig)
import Seal.Agent.Loop (runTurnWithCompletions, defaultMaxTokens)
import Seal.Agent.VccCompaction (VccConfig)
import Seal.Attachment (AttachmentRef)
import Seal.Agent.PromptParts (injectAvailableAgents, leafAgentNote, childAutoAnnounceNote)
import Seal.Agent.Runtime.Delegation
  ( ChildTask (..), ctContext, fromFileConfig, resolveDelegationConfig
  , ChildProviderInfo (..), endpointHostOf )
import Seal.Agent.Runtime.Delegation.Worker
  (mkDelegateWorker, DelegationWorkerDeps (..), resolveChildProvider)
import Seal.Agent.Runtime.Registry (hasRunningChildren)
import Seal.Agent.ContextChoice
  ( ChoiceAnswer (..), noPersonTurn )
import Seal.Channel.Caps (ChannelCaps (..), AskPrompt (..), opcodeCaps)
import Seal.Command.Provider (ProviderRuntime (..), resolveDefProvider)
import Seal.Config.File
  ( RuntimeConfig, defaultRetrievalMaxScanBytes, defaultMaxTurns, loadRuntimeConfig
  , retrievalMaxScanBytes, onDemandSchemas, maxTurnsConfig, rcWeb, rcDelegation, rcDebugSessionTranscript, rcDebugModelResponses, rcMaxModelRetries, rcRetryBaseDelayMs, defaultMaxModelRetries, defaultModelRetryBaseDelayMs, streamTimeoutConfig
  , resolvedAutoloadSkill, resolvedAvailableSkills, resolvedAvailableAgents
  , toolTimeoutConfig, outputTransform
  -- Added by this branch: the [context] threshold the warning reads.
  , WebConfig (..), providerBaseUrl, defaultRuntimeConfig, resolveContextThreshold
  , vccCompactionConfig, vccCompactionEnabled )
import Seal.Config.Paths
  (SealPaths (..), repoKeysDir, securityFilePath, sessionConversationPath,
   sessionConversationIndexPath,
   sessionDir,
   sessionLogPath, sessionRequestsPath, sessionResponsesPath, sessionWorkdir)
import qualified Katip as K2 (Severity (..), ls)
import Seal.Config.Machines
  ( MachineTarget (..), Selectable (..), machineNameText
  , resolveRegistryForSecurity )
import Seal.Config.Security
  ( SecurityConfig, loadSecurityConfig )
import Seal.Logging.Global (globalLogIO)
import Seal.Core.Backends (Backends (..))
import Seal.Core.MessageSource (MessageSource)
import Seal.Core.Types (ModelId (..), OpName (..), SessionId, mkSessionId, sessionIdText)
import Seal.Gateway.Broadcast
  (broadcastAgentDefsChanged, broadcastHarnessStatus, broadcastListsSnapshot,
   broadcastSubagentChanged, broadcastSubagentSettled,
   broadcastReplyDelivered, broadcastTurnEnded, broadcastTurnFailure, broadcastTurnPhase, broadcastTurnStarting,
   ensureTabAndAnnounce, contextWarningNotice,
   noteLastTurnOutcome, wrapCapsForAskStatus)

import Seal.Gateway.StreamBroker (StreamBroker, BrokerEvent (..), TurnEnd (..), TurnPhase (..), broadcast, markContextWarned, takeNewEntries)
import Seal.Gateway.Transcript (readTranscriptEntries, sessionEntryFactsFast, SessionEntryFacts (..), showIso)
import Seal.Agent.ContextUsage
  ( ContextOccupancy (..), contextWarning, renderContextWarning )
import Seal.Providers.ContextWindow (modelContextWindow)
import Seal.Handles.AskReply (ApprovalCache, AskKind (..))
import Seal.Handles.Tab (TabKind (KindAi))
import Seal.Tools.OutputLog (OutputLogDir (..))
import Seal.Tools.OutputTransform (defaultTransform)
import Seal.Handles.Transcript
  ( IndexedTranscriptHandle, withIndexedTranscript, itwSetSecretOps, itwReadEntries
  , itwLastFailure
  , itwRecordAndAck, itwReadConversation, IndexedTranscriptWrite (..)
  , TranscriptError (..), completionHarnessTag, pendingCompletionCount
  , readAndClearCompletions, appendCompletionToSidecar, recordSessionNoticeEntry )
import Seal.Session.Log (appendSessionLog)
import Seal.Harness.Id (newHarnessId, harnessIdToText)
import Seal.Harness.Registry (HarnessRegistry)
import Seal.Harness.Tmux (TmuxRunner, mkTmuxIdent)
import Seal.ISA.Dispatch
  (DispatchError (..), dispatchOn, recordSetupRepoResult,
   recordSkillLoadResult)
import Seal.ISA.Ops.Agent
  ( AgentStartGate (..), AgentStartWiring (..), AgentWorkerBuilder
  , agentDefManageOp, agentManageOp, AgentHandoffDeps (..), agentDefWriteOp, agentDefReadOp, agentDefListOp, agentDefDeleteOp
  , agentInstancesOp, agentStartOp, agentStatusOp, agentStopOp
  , agentInterruptOp, gateOpen )
import Seal.ISA.Ops.Bin (binExecOp)
import Seal.ISA.Ops.File (fileReadOp, fileWriteOp, filePatchOp)
import Seal.ISA.Ops.Harness (harnessListOp, harnessStartOp, harnessStopOp)
import Seal.ISA.Ops.Human (askHumanOp, showHumanOp)
import Seal.ISA.Ops.Memory
import Seal.ISA.Ops.Process (processManageOp)
import Seal.ISA.Ops.Browser (browserManageOp)
import Seal.ISA.Ops.Registry (opcodeDescribeOp, opcodeListOp)
import Seal.ISA.Ops.Vcc (vccRecallOp)
import Seal.ISA.Ops.Repo (parseSetupRepoInput, setupRepoOp)
import Seal.ISA.Ops.Search (searchFilesOp)
import Seal.ISA.Ops.Secret (secretManageOp)
import Seal.ISA.Ops.Shell (shellExecOp)
import Seal.ISA.Ops.Session
  ( sessionListOp, sessionSearchOp, sessionSearchOnlyOp, sessionGetOp
  , sessionManageOp, sessionSendOp, SessionSendDeps (..) )
import Seal.ISA.Ops.Skills
import Seal.ISA.Ops.Cron (cronManageOp)
import Seal.ISA.Opcode (Opcode, OpResult (..), localBackend, opName, orIsError)
import qualified Seal.ISA.Registry as ISA
import Seal.Logging.Exceptions (catchSyncIO, withExceptionLoggingRef)
import Seal.Transcript.TurnFailure
  ( FailureCause (..), TurnFailure (..), classify, failureDetail, renderForChat
  , renderForLog, renderForUser, renderCause )
import Seal.Logging.Logger (SealLogger)
import Seal.Providers.Class
  (ContentBlock (..), Message (..), pattern Message, Role (..), SomeProvider
  , ToolChoice (..))
import Seal.Transcript.Entries
  ( EntryKind (..), EntryRecord (..), EnvelopeDelta (..) )
import Seal.Transcript.InFlight (recordTurnFailureEntry, withTurnInFlight)
import Seal.Transcript.ConvIndex (convLineCount, ensureIndex, readConvLines)
import Seal.Agent.Runtime.AgentRecord (AgentRecord (..), readPeer, readAgentRecord)
import Seal.Agent.PeerNotice
  ( PeerNotice (..), PeerQuestion (..), PeerState (..), gateOpcodeOf, peerNoticeMessage )
import Seal.Agent.Injection (classifyInjected, Injection (..), idleWakeText)
import Seal.Transcript.LastTurn (sessionLastTurnCause, sessionLastTurnFailed)
import Seal.Session.ExecCache
  ( SessionExecCache, cachedSessionExec, cachedWorkdirScan
  , invalidateWorkdirScan
  )
import Seal.Session.Kind (HarnessFlavour (..))
import Seal.Session.Lock
  (ReplyRegistry, replyFanout, replySubscriberCount,
   SessionLocks, tryWithSessionLock, withSessionLock)
import Seal.Session.Meta (SessionMeta (..), readSessionMeta)
import Seal.Session.Store
  ( autoBindRepoAgentWith, formatSessionId, resolveDefaultAgent
  , saveSessionMeta, updateSessionRepo )
import Seal.Session.Workdir (SessionExec (..), failClosedSessionExec)
import Seal.Security.Path (WorkspaceRoot)
import qualified Seal.Security.Policy as Policy
  (AutonomyLevel, SecurityPolicy (..), AllowList (..))
import Seal.Skills.Autoload (injectAutoloadSkill, injectCodegraphSkill)
import Seal.Skills.Backend qualified as Skill
import Seal.Skills.Types qualified as SealSkillTypes
import Seal.Skills.Prompt (injectAvailableSkills)
import Seal.SourceControl.Registry (RepoRegistryHandle)
import Seal.SourceControl.GithubKeys (pinnedGithubKnownHosts)
import Seal.SourceControl.AgentRegistry (AgentRegistryHandle)
import Seal.Tools.Ssh.Agent (mkRealSshAgentHandle)
import qualified Seal.SourceControl.Clone as Clone
import Seal.Tools.Exec.Abort (SessionAbortRegistry, acceptedAfterStops, isAborted, lookupOrCreateAbortFlag)
import Seal.ISA.RepeatDetect (SessionRepeatRegistry, lookupOrCreateRepeatTrack)
import Seal.Session.AgentMetaCache
  ( MetaCacheEnv (..), agentMetaCacheDir, rsyncTransferIO )
import Seal.Tools.Exec.HostKeyAdoption (HostKeyAdoption)
import Seal.Tools.Exec.Remote (RemoteRunner, mkRealRemoteRunner)
import Seal.Tools.Exec.Machine (resolveRegistryTarget, rtSelectable, rtSession)
import Seal.Tools.Exec.UIO.Internal (UIOEnv (..))
import Seal.Tools.Exec.WorkdirFs
  ( WorkdirFs (..), snapIsDirectoryAt, snapTopDirs )
import Seal.Tools.Timeout (defaultToolTimeoutConfig)
import System.Timeout (timeout)
import Seal.Tabs (TabsHandle)
import Seal.Tools.Args (branchNameText)
import Seal.Types.App (runApp)
import Seal.Types.Config (defaultConfig)
import Seal.Types.Env (Env, mkEnv)
import Seal.Vault.Commands (VaultRuntime (..))
import Seal.Providers.Registry (configuredProviderNames)
import Seal.Security.Scrub (Scrubbed, scrubDetail, scrubbedText)
import Seal.Security.Vault (VaultHandle (..), VaultStatus (..))
import Seal.Web.Fetch (webFetchOp, WebFetchConfig (..))
import Seal.Web.Search (webSearchOp, WebSearchConfig (..), parseProvider)

import qualified Seal.Agent.Runtime.Delegation.Worker as Worker
  ( childBlocklist, effectiveRole, filterBlocklistedWith )

-- | Unwrap a nested 'Maybe' field from an optional 'WebConfig'. Returns
-- the default when the @[web]@ section is absent or the field is 'Nothing'.
unwrapOpt :: (WebConfig -> Maybe a) -> Maybe WebConfig -> a -> a
unwrapOpt field webCfg deflt =
  maybe deflt (fromMaybe deflt . field) webCfg

-- | Like 'unwrapOpt' but for fields that are already 'Maybe a'. The
-- default is 'Nothing'.
unwrapOptMaybe :: (WebConfig -> Maybe a) -> Maybe WebConfig -> Maybe a
unwrapOptMaybe = maybe Nothing

-- | The VCC compaction config from a loaded config, or 'Nothing' when the
-- setting is off (the default) or the config failed to load.
vccFromConfig :: Either a RuntimeConfig -> Maybe VccConfig
vccFromConfig = either (const Nothing) pick
  where
    pick cfg = if vccCompactionEnabled cfg then Just (vccCompactionConfig cfg) else Nothing

-- | Resolve the system prompt for a session turn. This is the **single**
-- implementation — used by all four surfaces (Web, TUI, Telegram, Signal).
--
-- The resolution pipeline:
-- 1. If @smSystemOverride@ is set (non-empty), use it as the base.
-- 2. Otherwise, read the bound agent's @adSystem@ from the workdir-aware
--    agent-def backend.
-- 3. If @smSealFrontMatter@ is 'False' (the session-setup form's "Add
--    Seal Harness front matter" toggle is off), STOP: the base is the
--    system prompt, verbatim. No harness front matter is added.
-- 4. Otherwise, inject the harness front matter: static guidance
--    (parallel / tool-use / task-completion / credential-tools), the
--    autoload skill body, the codegraph skill body, the available-skills
--    catalog (if enabled), and the available-agents catalog (if enabled).
--
-- The flags ('autoloadId', 'injectCatalog', 'injectAgents') are passed as
-- explicit args — the caller computes them from the loaded
-- 'RuntimeConfig'. This matches the web path's existing convention and
-- avoids re-reading config inside the resolver.
resolveSystemPrompt
  :: Def.AgentDefBackend
  -> Skill.SkillBackend
  -> Maybe Text
  -- ^ The resolved auto-load skill id ('Nothing' disables injection).
  -> Bool
  -- ^ Whether to inject the @\<available_skills\>@ catalog.
  -> Bool
  -- ^ Whether to inject the @\<available_agents\>@ catalog (issue #154
  -- §3.4; the caller passes 'resolvedAvailableAgents').
  -> [AgentDef]
  -- ^ The agent-def catalog source (the per-turn union backend's
  -- 'adbList' — the caller fetches once; injection stays pure).
  -> Maybe Text
  -- ^ The codegraph skill body to inject ('Nothing' when no repo with
  -- @.codegraph/@ is in the workdir — skips codegraph injection).
  -> SessionMeta
  -> IO (Maybe Text)
resolveSystemPrompt agentDefBackend skillBackend autoloadId injectCatalog
                    injectAgents agentDefs mCodegraphBody meta = do
  base <- case smSystemOverride meta of
    Just t | not (T.null (T.strip t)) -> pure (Just t)
    _ -> case smAgent meta of
           Nothing  -> pure Nothing
           Just aid -> maybe Nothing adSystem <$> Def.adbRead agentDefBackend aid
  -- The "Add Seal Harness front matter" toggle (the session-setup form's
  -- checkbox). When OFF, the system prompt is the selected agent's prompt
  -- and NOTHING else: no auto-loaded skill, no codegraph skill, no
  -- available-skills catalog, no available-agents catalog. The base is
  -- returned verbatim.
  if not (smSealFrontMatter meta)
    then pure base
    else do
      withAutoload <- injectAutoloadSkill skillBackend autoloadId base
      let withCodegraph = injectCodegraphSkill mCodegraphBody withAutoload
      withSkills <- if injectCatalog
                      then injectAvailableSkills skillBackend withCodegraph
                      else pure withCodegraph
      -- The agents catalog is appended AFTER the skills catalog (W3: skills
      -- keep their established tail position; agents follow).
      pure (if injectAgents
              then injectAvailableAgents agentDefs withSkills
              else withSkills)

-- | The names of the tools 'buildSessionRegistry' offers the model, in its
-- order, with the on-demand introspection tools last: the tools an agent can
-- be given. Building the registry needs a session's handles, so the names
-- are listed here; a test builds the registry and checks they are the same.
-- VCC_RECALL is deliberately absent: it is registered only when the runtime
-- config turns on @[compaction] vcc@, so the static list (and /api/tools)
-- cannot know whether a session has it.
sessionToolNames :: [OpName]
sessionToolNames = map OpName
  [ "SHOW_HUMAN", "ASK_HUMAN", "SECRET_MANAGE", "MEMORY_MANAGE", "SKILL_MANAGE"
  , "CRON_MANAGE", "AGENT_DEF_MANAGE", "AGENT_MANAGE", "SEARCH_FILES", "FILE_READ"
  , "FILE_WRITE", "FILE_PATCH", "SHELL_EXEC", "SETUP_REPO", "BIN_EXEC"
  , "PROCESS_MANAGE", "BROWSER_MANAGE", "WEB_FETCH", "WEB_SEARCH"
  , "SESSION_MANAGE", "SESSION_SEND", "OPCODE_DESCRIBE", "OPCODE_LIST"
  ]
-- The harness opcodes are deliberately absent here and hidden in
-- 'buildSessionRegistry' ('unusableHidden'): registered, so a transcript
-- naming one still replays, but not offered, because none of the three can
-- do its job yet and they cost every session's tool catalog to advertise.

-- | Build the ISA registry for a session turn. This is the **single**
-- implementation — used by all four surfaces (Web, TUI, Telegram, Signal).
-- Replaces 'Seal.Gateway.Send.buildWebRegistry',
-- 'Seal.Channel.Cli.cliIsaReg'.
buildSessionRegistry
  :: VaultRuntime
  -> SealPaths
  -> Clone.CloneDeps
  -> Backends
  -> WorkspaceRoot
  -> [Selectable]
  -> SessionId
  -> Int
  -> Policy.AutonomyLevel
  -> Maybe WebConfig
  -> AgentStartWiring
  -> AgentHandoffDeps
  -> SessionSendDeps
  -> HarnessRegistry
  -> TmuxRunner
  -> Maybe Manager
  -> ChannelCaps
  -> Bool
  -> Maybe VccConfig
  -> ISA.Registry
buildSessionRegistry rt paths cloneDeps backends wsRoot selectable sid operatorCeiling autonomy webCfg
                     startWiring handoffDeps sessionSendDeps harnessReg tmuxRunner httpManager caps onDemand vccCfg =
  reg
  where
    baseOps =
      [ showHumanOp caps
      , askHumanOp caps
      , secretManageOp rt caps
      , memoryWriteOp (bMemory backends) (bEmbedding backends)
      , memoryReadOp (bMemory backends)
      , memoryManageOp (bMemory backends) (bEmbedding backends)
      , memoryListOp (bMemory backends)
      , memorySearchOp (bEmbedding backends) (bMemory backends)
      , memoryArchiveOp (bMemory backends) (bEmbedding backends)
      , skillWriteOp (bSkills backends) sid
     , skillManageOp (bSkills backends) sid
      , cronManageOp (bCronFire backends) (bCronStore backends) sid
      , skillLoadOp (bSkills backends)
      , skillListOp (bSkills backends)
      , skillDeleteOp (bSkills backends)
      , agentDefWriteOp (bAgentDefs backends) sid
     , agentDefManageOp (bAgentDefs backends) sid
      , agentDefReadOp (bAgentDefs backends)
      , agentDefListOp (bAgentDefs backends)
      , agentDefDeleteOp (bAgentDefs backends)
      , agentInstancesOp (bRuntime backends)
      , agentStartOp startWiring
      , agentStatusOp (bRuntime backends)
      , agentStopOp (bRuntime backends)
      , agentInterruptOp (bRuntime backends)
     , agentManageOp startWiring handoffDeps
      , searchFilesOp wsRoot securityPolicy operatorCeiling selectable
      , fileReadOp wsRoot operatorCeiling selectable
      , fileWriteOp wsRoot operatorCeiling selectable
      , filePatchOp wsRoot selectable
      , shellExecOp wsRoot securityPolicy selectable
      , setupRepoOp cloneDeps autonomy selectable
      , binExecOp wsRoot securityPolicy binAllowList selectable
      , processManageOp wsRoot securityPolicy selectable
     , browserManageOp securityPolicy
      , webFetchOp webFetchCfg
      , webSearchOp webSearchCfg
      , harnessListOp harnessReg
      , harnessStartOp harnessReg tmuxRunner harnessSession harnessWindow
          HfGeneric newHarnessId
      , harnessStopOp harnessReg tmuxRunner
      , sessionListOp paths
      , sessionSearchOp paths (bSessionSearch backends) [sid]
      , sessionGetOp paths [sid]
      , sessionManageOp paths (bSessionSearch backends) [sid]
     , sessionSendOp [sid] sessionSendDeps
      ] <> [vccRecallOp paths sid | Just _ <- [vccCfg]]
    introspectionOps = [ opcodeDescribeOp reg, opcodeListOp reg ]
    reg = ISA.hideOpcodes legacyHidden
            (ISA.mkRegistry (baseOps ++ if onDemand then introspectionOps else []))
    legacyHidden = fromList
      [ OpName "MEMORY_WRITE", OpName "MEMORY_READ", OpName "MEMORY_LIST"
      , OpName "MEMORY_SEARCH", OpName "MEMORY_ARCHIVE"
      , OpName "SKILL_WRITE", OpName "SKILL_LOAD", OpName "SKILL_LIST", OpName "SKILL_DELETE"
      , OpName "AGENT_DEF_WRITE", OpName "AGENT_DEF_READ", OpName "AGENT_DEF_LIST"
      , OpName "AGENT_DEF_DELETE"
      , OpName "AGENT_INSTANCES", OpName "AGENT_START", OpName "AGENT_STATUS"
      , OpName "AGENT_STOP", OpName "AGENT_INTERRUPT"
      , OpName "SESSION_LIST", OpName "SESSION_SEARCH", OpName "SESSION_GET"
      ] <> unusableHidden
    -- Registered but NOT offered to the model: they stay dispatchable (a
    -- transcript that calls one still replays) while costing nothing in the
    -- per-turn tool catalog. The harness group is here because none of the
    -- three can do its job yet, so they were pure token cost for every
    -- session, harness owner or not: HARNESS_START opens a bare tmux window
    -- and never launches the tool it was asked for; HARNESS_LIST can only
    -- report what HARNESS_START inserted (the reconcile sweep has no
    -- production caller); HARNESS_STOP kills a fixed window rather than the
    -- one it was given. Restore them here and in 'sessionToolNames' once the
    -- backend is wired.
    unusableHidden = fromList
      [ OpName "HARNESS_LIST", OpName "HARNESS_START", OpName "HARNESS_STOP" ]
    securityPolicy = Policy.SecurityPolicy Policy.AllowAll autonomy
    binAllowList = Nothing
    webSearchCfg = WebSearchConfig
      { wscManager     = httpManager
      , wscProvider    = parseProvider (unwrapOpt wcSearchProvider webCfg "parallel")
      , wscEndpoint    = unwrapOpt wcSearchEndpoint webCfg ""
      , wscAllowList   = unwrapOpt wcSearchAllowList webCfg []
      , wscAuthKey     = unwrapOptMaybe wcSearchAuthKey webCfg
      , wscMaxResults  = unwrapOpt wcSearchMaxResults webCfg 10
      , wscVault       = Just rt
      , wscSearXngUrl  = unwrapOptMaybe wcSearXngUrl webCfg
      }
    webFetchCfg = WebFetchConfig
      { wfcManager   = httpManager
      , wfcAllowList = unwrapOpt wcFetchAllowList webCfg []
      , wfcMaxBytes  = unwrapOpt wcMaxFetchBytes webCfg operatorCeiling
      , wfcAuthKey   = Nothing
      }
    harnessSession = either (error "unreachable: seal is a valid TmuxIdent") id (mkTmuxIdent "seal")
    harnessWindow  = either (error "unreachable: harness is a valid TmuxIdent") id (mkTmuxIdent "harness")

-- ---------------------------------------------------------------------------
-- TurnDeps — the unified wiring record (design §5.1)
-- ---------------------------------------------------------------------------

-- | The unified wiring record — everything the turn body needs, constructed
-- once at startup and threaded into every turn. Replaces @SendDeps@ +
-- @ChannelDeps@ + the CLI's @where@-block closures.
--
-- @tdResolve@ is the injection seam for provider resolution: production
-- defaults to 'Seal.Channel.Cli.resolveSessionProvider'; tests inject a
-- fake. @tdSecurityConfig@ and @tdConfig@ are not fields here — the engine
-- re-reads them per turn via 'loadSecurityConfig' / 'loadRuntimeConfig'
-- (matching the three original paths' live-config-reload behaviour).
data TurnDeps = TurnDeps
  { tdPaths        :: SealPaths
  , tdVault        :: VaultRuntime
  , tdProvider     :: ProviderRuntime
  , tdResolve      :: SessionMeta -> IO (Either Text (SomeProvider, ModelId))
  , tdRepoReg      :: RepoRegistryHandle
  , tdAgentReg     :: AgentRegistryHandle
    -- ^ The shared ssh-agent registry (one per process). Threaded through
    -- all 'CloneDeps' call sites so the 'arhLive' set + 'arhLock' +
    -- 'arhCache' are shared — prevents duplicate ssh-agent processes.
  , tdAutonomy     :: Policy.AutonomyLevel
  , tdBroker       :: Maybe StreamBroker
  , tdHarnessReg   :: HarnessRegistry
  , tdTmuxRunner   :: TmuxRunner
  , tdHttpManager  :: Maybe Manager
  , tdApprovals    :: ApprovalCache
  , tdReplies      :: ReplyRegistry
  , tdLocks        :: SessionLocks
  , tdAbortReg     :: SessionAbortRegistry
  , tdRepeatReg    :: SessionRepeatRegistry
    -- ^ Process-lifetime no-progress repeat registry (session-read
    -- hardening WU4). Created ONCE per process at the same origination
    -- sites as 'tdAbortReg' (channels/web via 'newChannelDeps'; CLI/TUI at
    -- entry) and threaded identically — a per-request registry would
    -- silently reset the cross-turn window. The engine looks up the
    -- session's 'RepeatTrack' per turn (mirroring 'lookupOrCreateAbortFlag').
  , tdTabsHandle   :: TabsHandle
  , tdLogger       :: SealLogger
  , tdIsRemote     :: Bool
  , tdBaseBackends :: Backends
  , tdExecCache    :: SessionExecCache
    -- ^ The per-process session-exec + workdir-discovery cache. Memoizes
    -- 'mkSessionExec' (the remote @mkdir -p@ bootstrap) and the agent-def +
    -- skill scans so each happens once per session, not once per turn.
  , tdRemoteRunner :: Maybe RemoteRunner
    -- ^ Test seam: when 'Just', replaces 'mkRealRemoteRunner' as the SSH
    -- runner used to build the session exec in mode=remote. 'Nothing'
    -- (production wiring) always uses the real runner. Integration tests
    -- inject a recording fake so the composed ssh argv — the fully-rendered
    -- remote command — is observable without a live SSH host. Never set in
    -- production; the field exists solely so gateway API integration tests
    -- can assert local/remote parity of the composed untrusted commands.
  , tdHostKeyAdoption :: Maybe HostKeyAdoption
    -- ^ Optional TOFU host-key adoption capability. When 'Just' and the
    -- remote workdir bootstrap fails with 'ExecHostKeyUnknown', the harness
    -- probes the host via @ssh-keyscan@, asks the human for confirmation,
    -- and appends the key to the pinned @known_hosts@ file on approval.
    -- 'Nothing' (tests / no human-interaction surface) fail-closes with a
    -- descriptive error. Production wiring passes 'Just' when a channel
    -- with a @ccPrompt@ is available.
  , tdMkWorker :: Maybe AgentWorkerBuilder
    -- ^ Test seam (mirrors 'tdRemoteRunner'): when 'Just', replaces
    -- 'buildWorker' as the 'AGENT_START' worker-builder used by
    -- 'buildStartWiring'. 'Nothing' (production wiring) always uses the
    -- real 'buildWorker' → 'mkDelegateWorker' path. Gateway API integration
    -- tests inject a stub worker so 'AGENT_START' can run through the
    -- gateway without a real provider call. Never set in production; the
    -- field exists solely so gateway API integration tests can exercise
    -- 'AGENT_START' end-to-end.
  , tdResolveProviderOverride
      :: Maybe (AgentDef -> IO (Either Text (SomeProvider, ModelId, ChildProviderInfo)))
    -- ^ Test seam (issue #154 W2): when 'Just', replaces 'resolveChild' as
    -- the CHILD provider resolver for every spawn (the orchestrator-child
    -- real-scripted-turn path). 'Nothing' in production. Gateway tests
    -- inject a resolver that returns the SAME ScriptProvider ref the
    -- top-level seam ('tdResolve') wraps, so child turns pop the same
    -- scripted queue. Mirrors 'tdMkWorker'/'tdRemoteRunner'.
  , tdMkWorkerStubDepth :: Int
    -- ^ The depth-conditional stub threshold (issue #154 W2; test-only —
    -- production always leaves 'tdMkWorker' = 'Nothing' so this is
    -- irrelevant). When 'tdMkWorker' is set, the stub worker replaces the
    -- real builder only for spawns at depth >= this threshold, so an
    -- orchestrator child can run a REAL scripted turn while its
    -- grandchildren get the stub. The harness's default (2) means
    -- depth-1 spawns are real, depth-2+ are stubbed.
  , tdOnIdleCompletion :: Maybe (SessionId -> IO ())
    -- ^ Wake-up hook: when a background sub-agent completes and the parent
    -- session is idle (no turn in flight), this action triggers a synthetic
    -- turn so the sidecar completions are read and processed. 'Nothing' in
    -- tests / channels that don't support idle wake-up. The action must be
    -- safe to call from a forked thread (the child's worker thread).
  , tdOnTurnEnd :: Maybe (SessionId -> IO ())
    -- ^ End-of-turn hook: called when a turn ends, so the surface can
    -- deliver sub-agent completions that arrived while the turn was in
    -- flight (their idle wake-up was skipped: "turn in flight"). Called
    -- from the turn bracket's release action — after the idle broadcast,
    -- with the session lock (acquired in the bracket's body) already
    -- released — so it runs on the exception path too: a turn that threw
    -- still delivers its completions. NOT called on the provider-
    -- resolution early return (that path returns before the bracket is
    -- entered and never drains the completion sidecar — firing there
    -- would start a wake chain that cannot end), and not when the turn
    -- was aborted by the user (an explicit "not now": the completions
    -- stay pending until the next user message). 'Nothing' on surfaces
    -- with no wake-up (the CLI); the gateway wires it behind the same
    -- 'sdEnableIdleWake' switch as 'tdOnIdleCompletion'.
  , tdOnTurnFailure :: Maybe (TurnFailureNotice -> IO ())
    -- ^ Told about every reported turn failure, after its transcript entry
    -- was written (or failed to be). The gateway updates the provider's
    -- health from it; 'Nothing' on surfaces without one (the CLI).
  , tdOnProviderAnswered :: Maybe (IO ())
    -- ^ Told each time the model's answer was recorded complete, inside a
    -- turn as well as at its end. The gateway marks the provider healthy
    -- from it; 'Nothing' on surfaces without one (the CLI).
  , tdSessionSend :: SessionSendDeps
    -- ^ The callback for @SESSION_SEND@. 'Just' in the web wiring (closes
    -- over 'handleSendPlain'); 'Nothing' in test/CLI wirings.
  }

-- | Tell @onAnswer@ after each completed model answer the turn records.
noticeAnswers :: IO () -> IndexedTranscriptHandle -> IndexedTranscriptHandle
noticeAnswers onAnswer h = h
  { itwRecordAndAck = \w -> itwRecordAndAck h w >> when (isAnswer (itwEntry w)) onAnswer }
  where
    isAnswer e = erKind e == EKResponse
      && Map.lookup "outcome" (erMeta e) == Just (String "completed")

-- | A failed turn, as the turn engine reports it ('tdOnTurnFailure'): the
-- failure's closed-vocabulary descriptor, and its own text only as a
-- cleaned 'Scrubbed' detail.
data TurnFailureNotice = TurnFailureNotice
  { _turnFailureNotice_meta :: !SessionMeta
  , _turnFailureNotice_source :: !(Maybe MessageSource)
    -- ^ Where the turn's message came from, when known.
  , _turnFailureNotice_entryId :: !Text
    -- ^ The id of the failure's transcript entry.
  , _turnFailureNotice_at :: !UTCTime
    -- ^ The entry's time.
  , _turnFailureNotice_saved :: !Bool
    -- ^ Whether the entry was written. When it wasn't, nothing has that id.
  , _turnFailureNotice_failure :: !TurnFailure
  , _turnFailureNotice_detail :: !(Maybe Scrubbed)
    -- ^ The failure's own text, already cleaned of secrets.
  }


-- | The adapter-owned per-turn hooks (design §5.2 step table). These are the
-- ONLY medium-specific pieces the engine calls back into — the adapter
-- constructs them, the engine runs them at the right points.
--
-- * @taCaps@ — the 'ChannelCaps' for this turn (the only medium-specific
--   I/O seam).
-- * @taPreTurn@ — runs BEFORE the engine broadcasts "thinking" + acquires
--   the lock. Used by inbox-driven channels to 'replySubscribe' the channel
--   handle and 'replyFanoutMessage' the inbound text to other subscribed
--   channels (cross-channel mirroring). Web/CLI pass @pure ()@ (no
--   subscription, no mirror — the web frontend sees the message directly,
--   the CLI is the only surface).
-- * @taChannelLabel@ — the label stamped into the transcript's @channel@
--   field (e.g. @"web"@, @"cli"@, @smChannel@ for inbox-driven channels).
-- * @taOnStop@ — builds the 'aeOnStop' fan-out hook for a given 'SessionId'.
--   'Just' for surfaces that want cross-channel reply fan-out after the turn
--   (web + channels); 'Nothing' for the CLI (no chat channels subscribe to a
--   CLI session).
-- * @taOnUserMessage@ — builds the 'aeOnUserMessage' hook for a given
--   'SessionMeta' (e.g. the /bg 'broadcastTabs' refresh when
--   'shouldAutoTab' is false). 'Nothing' for normal turns.
-- * @taPostTurn@ — runs AFTER the engine's own post-turn broadcast +
--   auto-tab. Used by channels to refresh the @lists@ snapshot
--   ('broadcastTabs') when 'shouldAutoTab' is false (the /bg path). Web/CLI
--   pass @pure ()@.
-- * @taStartWiring@ — builds the 'AgentStartWiring' for this turn, given
--   the per-turn 'SessionMeta' (re-read at the start of the turn). The per-surface builders (@webStartWiring@,
--   @channelStartWiring@, @cliStartWiring@) are passed in here; W4
--   collapses them into a single engine-owned @buildStartWiring@.
data TurnAdapter = TurnAdapter
  { taCaps          :: ChannelCaps
  , taPreTurn       :: SessionId -> SessionMeta -> Text -> IO ()
  , taChannelLabel  :: SessionMeta -> Text
  , taOnStop        :: SessionId -> Maybe (Text -> IO ())
  , taOnToolCall    :: Maybe (SessionId -> OpName -> Value -> IO ())
  , taOnTextDelta   :: Maybe (Text -> IO ())
  , taOnUserMessage :: SessionMeta -> Maybe (IO ())
  , taPostTurn      :: SessionId -> SessionMeta -> IO ()
  , taStartWiring   :: forall a. Backends -> SessionId -> Env
                    -> Either a RuntimeConfig -> Int -> SessionMeta -> AgentStartWiring
  , taAcceptedStops :: Maybe Int
    -- ^ The session's stop count when the message was accepted, so a Stop
    -- sent while the turn waits to start isn't lost. 'Nothing' when the
    -- caller doesn't track acceptance.
  , taOnTurnStart   :: IO ()
    -- ^ Runs once the turn holds the session, before any of its work.
  }

-- | The outcome of a unified turn. 'toError' is 'Just' when the provider
-- could not be resolved or the turn threw a synchronous exception;
-- 'Nothing' on a clean run.
newtype TurnOutcome = TurnOutcome { toError :: Maybe Text }

-- | The single turn body (design §5.2). Replaces @plainTurn@ (Send.hs),
-- @runTurnOnSession@ (Loop.hs), and @withCliTurn@ (Cli.hs).
--
-- The engine owns (per the §5.2 step table): load meta, resolve provider,
-- broadcast "thinking", the per-session lock (OUTSIDE the transcript
-- bracket — serializes the entire turn), the transcript bracket,
-- mkSessionExec, workdir-aware backends, the system prompt, the ISA
-- registry, AgentEnv construction, runTurn, broadcast "idle" + new entries,
-- reply fan-out, and auto-tab. The adapter owns: 'replySubscribe' +
-- 'replyFanoutMessage' (@taPreTurn@, runs before the lock), the channel
-- label, the on-stop/on-user-message hooks, the start-wiring builder, and
-- the post-turn @lists@ refresh (@taPostTurn@).
--
-- Broadcast timing + exception safety: the "thinking" signal fires before
-- the lock; the "idle" signal + 'fanoutLastReply' run in a 'bracket' cleanup
-- so a turn killed mid-way (success, sync exception, async 'ThreadKilled')
-- cannot leave the tab stuck in "thinking". This matches the existing web +
-- channel paths; the CLI converges to the same guarantee.
runSessionTurn
  :: TurnDeps -> TurnAdapter -> SessionMeta -> Maybe MessageSource -> Text -> IO TurnOutcome
runSessionTurn td adapter meta mSrc t = runSessionTurnWithAttachments td adapter meta mSrc t []

-- | 'runSessionTurn' for a message that carries attachments (already stored
-- in the session's working copy and checked by the gateway).
runSessionTurnWithAttachments
  :: TurnDeps -> TurnAdapter -> SessionMeta -> Maybe MessageSource -> Text -> [AttachmentRef]
  -> IO TurnOutcome
runSessionTurnWithAttachments td adapter meta mSrc t attachments = do
  let paths = tdPaths td
      sid   = smId meta
      sessionDirPath = sessionDir paths sid
  eprov <- tdResolve td meta
  case eprov of
    Left err -> do
      -- Provider resolution failed: still run the adapter's pre-turn hook so
      -- the adapter isn't left in an inconsistent state (e.g. a channel
      -- handle that subscribed but never sees the turn complete). The
      -- engine's bracket is NOT entered (no "thinking" signal was sent).
      taPreTurn adapter sid meta t
      -- CP2 (design §2.2): report it. This path throws NOTHING -- it returns
      -- an Either -- so CP1 never sees it, and a bad model name or a missing
      -- vault key would otherwise still fail in total silence. That is the
      -- highest-frequency production failure, and the requirements list
      -- "a provider resolution failure" as in scope.
      --
      -- Reported in its own transcript bracket: the engine's bracket is not
      -- entered, so there is no handle in scope. Best-effort by construction
      -- (§3.6) -- a failure to report must not mask the original failure.
      -- Written under the session lock, so it never lands beside a running
      -- turn's entries.
      let failure = TurnFailure
            "the model provider could not be resolved"
            CauseProviderUnresolved
            ""
      withSessionLock (tdLocks td) sid (withIndexedTranscript sessionDirPath (\tHandle ->
         void (reportTurnFailure td tHandle meta mSrc paths failure (Just err))))
        `catch` \(_ :: SomeException) -> pure ()
      appendSessionLog (Just (sessionLogPath paths sid)) "ERROR" err
      -- WU-5: a peer whose turn died here never enters the bracket, so no
      -- idle cleanup fires — tell its originator it failed (DoD 1/5). No
      -- hasRunningChildren gate: a resolution failure is terminal.
      mAgent <- peerAgentOf paths sid meta
      notifyOriginator td sid PeerNotice
        { pnPeer = sid
        , pnTitle = smDescription meta
        , pnAgent = mAgent
        , pnState = PeerFailed
        , pnReply = Nothing
        , pnQuestion = Nothing
        , pnCause = Just (renderCause CauseProviderUnresolved)
        }
      pure (TurnOutcome (Just (renderForUser failure)))
    Right (prov, model) -> do
      createDirectoryIfMissing True sessionDirPath
      saveSessionMeta paths meta
      -- [adapter] Pre-turn: subscribe + cross-channel mirror (inbox-driven
      -- channels); no-op for web/CLI.
      taPreTurn adapter sid meta t
      -- [engine] Broadcast "thinking" (before the lock, matches the existing
      -- web + channel paths).
      broadcastHarnessStatus (tdBroker td) sid "thinking"
      globalLogIO K2.DebugS (K2.ls ("[idle-diag] turn start: broadcast thinking for sid=" <> sessionIdText sid))
      -- [engine] Give the session its tab when the turn STARTS, not only when
      -- it ends. A turn blocked on an ASK_HUMAN is already "needs you", so it
      -- shows in Active tabs while it runs; with the tab granted only at turn
      -- end that row had no tab id — no chat address, and a /watch
      -- notification reading "Tab ?" — for the whole life of the question.
      -- Same guard as the post-turn call (shouldAutoTab; the mark check
      -- lives in ensureTabUnlessClosed), so a /bg or filed session still
      -- gets none.
      when (shouldAutoTab meta) $
        ensureTabAndAnnounce (tdBroker td) paths (tdTabsHandle td) KindAi sid
      -- Whether the agent loop's stop branch already fanned out the final
      -- reply via 'aeOnStop' (see 'Seal.Agent.Loop.notifyStop'). The loop
      -- sets this ONLY in the final-answer stop branch (the normal
      -- completion path) — not on the error/abort/max-turns branches.
      -- When it fired, the engine's bracket cleanup must NOT fan out the
      -- same last-assistant text again (double delivery to every
      -- subscribed chat channel — observed as a duplicate final message on
      -- Telegram after /tab focus mid-turn). The cleanup still fires the
      -- @reply-delivered@ signal on every path; the idle broadcast is
      -- skipped when background children are still running.
      stopFanoutDoneRef <- newIORef False
      -- WU-5: Nothing = the drain never happened (a prologue throw); Just
      -- True = the batch was non-empty and all peer notices; Just False
      -- otherwise. The wake guard treats Nothing as "suppress" on a wake
      -- turn — never cascade when we could not tell.
      peerNoticesOnlyRef <- newIORef (Nothing :: Maybe Bool)
      mErr <- bracket
        (pure ())
        (\_ -> do
          -- [engine] Guaranteed cleanup: signal idle + fan out the last
          -- assistant reply to subscribed chat channels (so a turn that
          -- dies mid-way still releases the tab + delivers any partial
          -- reply). The idle broadcast is SKIPPED when the session has
          -- running background children ('hasRunningChildren') — the
          -- session must stay "thinking" until the last child completes,
          -- at which point the synthetic turn's cleanup broadcasts idle.
          -- Skipped when the loop's stop branch already delivered
          -- the final reply ('notifyStop') — the cleanup would re-send the
          -- identical text (duplicate delivery).
          -- [engine] Whether the session shows as failed follows how this
          -- turn ended, as its transcript says: a turn that ended well
          -- clears an earlier failure. Before the idle signal, so lists
          -- loaded on it are already right.
          noteLastTurnOutcome (tdBroker td) sid sessionDirPath
          globalLogIO K2.DebugS (K2.ls ("[idle-diag] bracket cleanup: checking hasRunningChildren for sid=" <> sessionIdText sid))
          hasChildren <- hasRunningChildren (bRuntime (tdBaseBackends td)) sid
          if hasChildren
            then globalLogIO K2.DebugS (K2.ls ("[idle-diag] bracket cleanup: SUPPRESSING idle (hasChildren=true) for sid=" <> sessionIdText sid))
            else do
              globalLogIO K2.DebugS (K2.ls ("[idle-diag] bracket cleanup: BROADCASTING IDLE (hasChildren=false) for sid=" <> sessionIdText sid))
              broadcastHarnessStatus (tdBroker td) sid "idle"
              -- WU-5: a handoff peer that has stopped thinking tells its
              -- originator. Disjoint from the first turn: that runs the
              -- worker's runTurn (Worker.hs:555), never this cleanup.
              peerOnly <- readIORef peerNoticesOnlyRef
              -- On a synthetic wake turn: suppress when the drained batch was
              -- peer notices only, and also when the drain never happened
              -- (Nothing — a prologue throw could not tell us).
              let cascade = t == idleWakeText && peerOnly /= Just False
              unless cascade $
                notifyIdle td sid sessionDirPath
          stopFanoutDone <- readIORef stopFanoutDoneRef
          if stopFanoutDone
            then broadcastReplyDelivered (tdBroker td) sid
            else do
              fanoutLastReply (tdReplies td) (tdBroker td) paths sid
              broadcastReplyDelivered (tdBroker td) sid
          -- Warn once that the context is nearly full. After the reply (so
          -- the person sees the answer first) and BEFORE the wake-up hook
          -- (whose synthetic turn would otherwise take the notice's anchor).
          -- Never precedes the idle broadcast above: a session-scoped
          -- broadcast refreshes the thinking stamp, which is only safe once
          -- idle has cleared the session from the thinking set.
          -- 'meta' is the turn's own input, already in scope: no re-read is
          -- needed (and a re-read here would sit OUTSIDE any catch, in a
          -- bracket release action, where a throw would mask the turn's own
          -- exception and skip the wake-up hook below).
          announceContextWarning td meta
            `catch` \(_ :: SomeException) -> pure ()
          -- [engine] End-of-turn hook (the completion-delivery stranding
          -- fix, plan §3 D2): a completion that arrived while this turn
          -- was in flight has no other delivery scheduled — the idle
          -- wake-up was skipped ("turn in flight") and nothing re-checks
          -- when the turn ends. The surface (the gateway's wake-up wiring)
          -- uses this to wake the session now that the turn — and the
          -- session lock, which lives in the bracket's body — is done. The
          -- call site is the release action on purpose: it runs on the
          -- exception path too, so a turn that threw still delivers its
          -- completions, and it runs after the idle broadcast so a
          -- wake-up's "thinking" reads as a new turn (idle -> thinking,
          -- not thinking -> idle). It does NOT fire on the provider-
          -- resolution early return above (that path never enters the
          -- bracket and never drains the sidecar — firing there would
          -- start a wake chain that cannot end), and it does not fire
          -- when the user aborted the turn: an explicit "not now" — the
          -- completions stay pending until the next user message.
          for_ (tdOnTurnEnd td) $ \onTurnEnd -> do
            abortFlag <- lookupOrCreateAbortFlag (tdAbortReg td) sid
            aborted <- isAborted abortFlag
            unless aborted (onTurnEnd sid))
        (\_ -> withSessionLock (tdLocks td) sid $
          withIndexedTranscript sessionDirPath $ \tHandle -> do
            taOnTurnStart adapter
            -- CP3 (design §2.3): 'runTurnBody' does real work BEFORE it
            -- reaches CP1 -- mkEnv, the runtime/security config loads,
            -- cachedWorkdirScan, resolveSystemPrompt, buildSessionRegistry.
            -- A throw in that prologue would otherwise escape the engine and
            -- be caught only by the caller's generic handler, which reports
            -- no transcript entry. This wrap makes CP1 subsume the prologue,
            -- so §3.7's "once per runTurnBody" is actually true.
            --
            -- CP1 still lives inside, and returns a 'Left' rather than
            -- throwing, so this outer handler cannot double-report.
            -- Marked in flight for the turn's whole body, so a gateway that
            -- dies during it leaves the mark for the next start to report
            -- ('Seal.Transcript.InFlight').
            withTurnInFlight sessionDirPath (runTurnBody td adapter meta mSrc t attachments sid paths prov model
              stopFanoutDoneRef peerNoticesOnlyRef tHandle
              `catch` \(e :: SomeException) -> do
                     -- A prologue throw. Report it, then rethrow so the
                     -- bracket cleanup and the caller still see it.
                     mInner <- itwLastFailure tHandle
                     void $ reportTurnFailure td tHandle meta mSrc paths
                              (classify mInner e "") (failureDetail mInner e)
                     throwIO e))
      -- [engine] Auto-tab the session (idempotent; no-op if a tab already
      -- binds sid). Gated on shouldAutoTab so /bg sessions stay headless.
      -- A filed session (marked on_hold/done/abandoned) gets no tab: a chat
      -- message to it still runs and is recorded, but the session stays
      -- where the operator filed it.
      when (shouldAutoTab meta) $
        ensureTabAndAnnounce (tdBroker td) paths (tdTabsHandle td) KindAi sid
      -- [adapter] Post-turn (e.g. /bg lists refresh).
      taPostTurn adapter sid meta
      pure (TurnOutcome mErr)

-- | The transcript-bracket body: build the per-turn execution environment
-- + AgentEnv, run 'runTurn', broadcast new entries, return 'Just' on error.
-- Extracted from 'runSessionTurn' to flatten the nesting (the bracket's
-- third arg is a single function call, not a deeply-nested do-block).
-- | Build the agent-metadata cache env for a scan, or 'Nothing' when the
-- wiring can't support it (local mode, remote unconfigured, tests with no
-- runner). Remote-only by design: in local mode the workdir IS local, so
-- the per-file crawl has no SSH round trips to amortize.
-- | Build the agent-metadata cache env for a scan, or 'Nothing' when the
-- wiring can't support it (local mode, remote unconfigured/incomplete,
-- security-config load failure). Remote-only by design: in local mode the
-- workdir IS local, so the per-file crawl has no SSH round trips to
-- amortize. Logs its decision at debug so fallbacks are diagnosable.
metaCacheEnvFor
  :: TurnDeps -> SealPaths -> Either Text SecurityConfig
  -> IO (Maybe MetaCacheEnv)
metaCacheEnvFor td paths eSecCfg = do
  eReg <- case eSecCfg of
    Left _   -> pure (Left "security config load failed")
    Right sc -> resolveRegistryForSecurity paths sc
  let mEnv = case (tdIsRemote td, eReg) of
        (True, Right reg) -> remoteEnvOf reg
        _                 -> Nothing
      reason = case mEnv of
        Just _  -> "Just (snapshot routing active)"
        Nothing -> case (tdIsRemote td, eReg) of
          (False, _) -> "Nothing (local mode)"
          (_, Left err) -> "Nothing (" ++ T.unpack err ++ ")"
          (_, Right reg) -> case resolveRegistryTarget reg Nothing of
            Left _ -> "Nothing (the session's execution machine is unavailable)"
            Right (_, MtLocal) ->
              "Nothing (the session's execution machine is local, so the crawl "
                ++ "has no SSH round trips to amortize)"
            Right (name, MtSsh _) ->
              "Nothing (" ++ T.unpack (machineNameText name)
                ++ " is remote but the snapshot env could not be built)"
  globalLogIO K2.DebugS (K2.ls (T.pack ("[agent-meta] env=" <> reason)))
  pure mEnv
  where
    -- The cache needs a *remote* machine's coordinates and its transport.
    -- Before this feature a single security.toml block supplied both; now the
    -- session's machine in machines.toml does. 'MtLocal' has no coordinates
    -- and needs none — a local crawl has no round trips to amortize, which is
    -- why this arm stays 'Nothing'.
    remoteEnvOf reg = case resolveRegistryTarget reg Nothing of
      Right (_, MtSsh sshCfg) -> Just MetaCacheEnv
        { mceRunner      = fromMaybe mkRealRemoteRunner (tdRemoteRunner td)
        , mceSshCfg      = sshCfg
        , mceCacheRoot   = agentMetaCacheDir paths
        , mceRunTransfer = rsyncTransferIO sshCfg
        }
      _ -> Nothing

runTurnBody
  :: TurnDeps -> TurnAdapter -> SessionMeta -> Maybe MessageSource -> Text -> [AttachmentRef]
  -> SessionId -> SealPaths
  -> SomeProvider -> ModelId -> IORef Bool -> IORef (Maybe Bool) -> IndexedTranscriptHandle
  -> IO (Maybe Text)
runTurnBody td adapter meta mSrc t attachments sid paths prov model stopFanoutDoneRef peerNoticesOnlyRef tHandle = do
  appEnv <- mkEnv (tdLogger td) defaultConfig
  eCfg <- loadRuntimeConfig (prConfigPath (tdProvider td))
  eSecCfg <- loadSecurityConfig (securityFilePath paths)
  let operatorCeiling = either (const defaultRetrievalMaxScanBytes) retrievalMaxScanBytes eCfg
      turnLimits = loopLimits eCfg
  cloneDeps <- mkCloneDepsTurn td
  exec <- either (\_ _ _ _ _ -> pure (failClosedSessionExec cloneDeps))
                 (\sc _sid _cd runner mAdopt -> cachedSessionExec (tdExecCache td) paths sc sid cloneDeps runner mAdopt (smMachine meta))
                 eSecCfg sid cloneDeps (fromMaybe mkRealRemoteRunner (tdRemoteRunner td)) (tdHostKeyAdoption td)
  let wfs    = seWorkdirFs exec
      wsRoot = seWorkspaceRoot exec
      uioEnv = seUIOEnv exec
  -- [engine] One discovery scan per session (cache-backed): the result
  -- feeds both per-turn workdir backends, so a turn
  -- costs zero extra scans after the first (or after SETUP_REPO).
  metaEnv <- metaCacheEnvFor td paths eSecCfg
  (workdirDefs, workdirSkillsList) <- cachedWorkdirScan (tdExecCache td) sid wfs wsRoot metaEnv
  workdirSkills <- Skill.staticSkillBackend workdirSkillsList
  workdirAgentDefs <- Def.staticAgentDefBackend workdirDefs
  -- [engine] A turn never rebinds the agent: a cloned repository's
  -- agents.md is bound once, right after the clone (see 'callDispatcher'),
  -- and only when nobody chose an agent. The meta is re-read so a change
  -- made since the turn was queued is the one that runs.
  mMetaAfterBind <- loadSessionMeta paths sid
  let meta' = fromMaybe meta mMetaAfterBind
  -- [engine] Workdir-aware backends (per-turn merge; tdBaseBackends is the
  -- base, never mutated). The workdir halves are static backends over the
  -- cache's scan result (see above).
  let sessionSkills = Skill.tripleUnionSkillBackend workdirSkills (bSkills (tdBaseBackends td))
      sessionBackends = (tdBaseBackends td)
        { bSkills = sessionSkills
        , bAgentDefs = Def.unionAgentDefBackend workdirAgentDefs (bAgentDefs (tdBaseBackends td))
        }
      agentDefBackend = bAgentDefs sessionBackends
      autoloadId = either (const Nothing) resolvedAutoloadSkill eCfg
      injectCatalog = either (const True) resolvedAvailableSkills eCfg
  -- [engine] Check if any cloned repo has a .codegraph/ directory; if so,
  -- inject the codegraph skill body into the system prompt.
  mCodegraphBody <- codegraphSkillBodyFor wfs sessionSkills
  -- [engine] Agent catalog source (W3): ONE adbList on the per-turn union
  -- backend feeds both the prompt catalog and the nested spawn resolution.
  catalogAgentDefs <- Def.adbList agentDefBackend
  let injectAgents = either (const True) resolvedAvailableAgents eCfg
  -- [engine] System prompt (single resolver, honors smSystemOverride).
  mSystem <- resolveSystemPrompt agentDefBackend sessionSkills
              autoloadId injectCatalog injectAgents catalogAgentDefs
              mCodegraphBody meta'
  turnAbortFlag <- maybe id acceptedAfterStops (taAcceptedStops adapter)
    <$> lookupOrCreateAbortFlag (tdAbortReg td) sid
  turnRepeatTrack <- lookupOrCreateRepeatTrack (tdRepeatReg td) sid
  -- WU-5: the per-turn dedup list for the asking notice (a question identity
  -- seen this turn is not notified twice — the gate re-prompt loop re-asks
  -- the same prompt).
  askingSeenRef <- newIORef []
  let onDemand = either (const False) onDemandSchemas eCfg
      startWiring = taStartWiring adapter sessionBackends sid appEnv eCfg operatorCeiling meta'
      channelLabel = taChannelLabel adapter meta'
      handoffDeps = AgentHandoffDeps
        { ahdWorker = buildWorker td sessionBackends sid [sid] appEnv eCfg operatorCeiling channelLabel 0 True
        , ahdEnsureTab = Just (ensureTabAndAnnounce (tdBroker td) (tdPaths td) (tdTabsHandle td) KindAi)
        }
      -- Wrap the adapter's caps so ASK_HUMAN (and the confirmation gate)
      -- broadcast idle → thinking around the blocking ccPrompt call. This
      -- keeps the web frontend's status indicator correct while the turn
      -- is waiting for human input (not stuck on "thinking").
      -- WU-5: and wrap so a blocked ask tells a handoff peer's originator.
      -- One wrapped value feeds both teCaps and the registry's caps (never
      -- wrapped twice — two wraps would mint two dedup refs and notify twice).
      askAwareCaps = wrapCapsForAsking td sid askingSeenRef
                       (wrapCapsForAskStatus (tdBroker td) sid (taCaps adapter))
      -- The context-window choice, its durable notice and the automatic
      -- handoff. A turn with nobody in front of it (idle wake, a message
      -- another session sent, a bg/cron/agent/child session) cannot ask and
      -- fails the turn visibly instead (design §3.1).
      loopCaps = wireChoiceCaps
        askAwareCaps
        (noPersonTurn meta' mSrc t)
        (\sentence -> do
            recordSessionNoticeEntry tHandle sentence
            catchSyncIO (ccShowHuman askAwareCaps sentence) ())
        (\candidate -> do
            goal <- scrubbedGoal (tdVault td) candidate
            (r, _mMachine) <- runApp appEnv $
              dispatchOn isaReg tHandle localBackend uioEnv
                (either (const defaultToolTimeoutConfig) toolTimeoutConfig eCfg)
                turnAbortFlag Nothing (OpName "AGENT_MANAGE")
                (Aeson.object ["action" Aeson..= ("handoff" :: Text), "goal" Aeson..= goal])
            pure $ case r of
              Right res | not (orIsError res) -> childSessionOf (orRecorded res)
              _ -> Nothing)
      -- The registry gets the opcode-neutralised caps: an opcode (ASK_HUMAN,
      -- SECRET_MANAGE, …) must not be able to ask the context-window choice,
      -- write its notice, or perform its handoff.
      isaReg = buildSessionRegistry (tdVault td) paths cloneDeps sessionBackends wsRoot (rtSelectable (uieMachines uioEnv)) sid operatorCeiling
                 (tdAutonomy td) (either (const Nothing) rcWeb eCfg) startWiring handoffDeps (tdSessionSend td)
                 (tdHarnessReg td) (tdTmuxRunner td) (tdHttpManager td) (opcodeCaps askAwareCaps) onDemand (vccFromConfig eCfg)
  itwSetSecretOps tHandle (ISA.secretOpNames isaReg)
  let onEntry = broadcastNewEntries (tdBroker td) paths sid (modelText model) (smCreatedAt meta')
      env = (mkSessionAgentEnv TurnEnv
              { teCaps          = loopCaps
              , teProvider      = prov
              , teProviderLabel = smProvider meta'
              , teModel         = model
              , teSession       = sid
              , teSystem        = mSystem
              , teRegistry      = isaReg
              , teTranscript    = maybe id noticeAnswers (tdOnProviderAnswered td) tHandle
              , teUioEnv        = uioEnv
              , teDebugReqPath  = debugRequestsPath paths sid eCfg
              , teDebugRespPath = debugResponsesPath paths sid eCfg
              -- The same resolution the delegation worker uses ('loopLimits'),
              -- so a delegated session and the turn that spawned it cannot
              -- disagree about their budget (#160).
              , teMaxModelRetries = llMaxModelRetries turnLimits
              , teRetryBaseDelayMs = llRetryBaseDelayMs turnLimits
              , teAutonomy      = tdAutonomy td
              , teApprovals     = tdApprovals td
              , teOnEntry       = onEntry
              , teOnDemand      = onDemand
              , teVccCompaction = vccFromConfig eCfg
              , teLogPath       = Just (sessionLogPath paths sid)
              , teMaxTurns      = llMaxTurns turnLimits
              , teOnUserMessage = taOnUserMessage adapter meta'
              , teChannel       = taChannelLabel adapter meta'
              , teOnStop        = taOnStop adapter sid
              , teStopFanoutDone = stopFanoutDoneRef
              , teOnToolCall    = \hookOpName hookVal -> case taOnToolCall adapter of
                   Just hook -> hook sid hookOpName hookVal
                   Nothing   -> pure ()
              , teOnTextDelta   = taOnTextDelta adapter
              , teAbortFlag     = turnAbortFlag
              , teRepeatTrack   = turnRepeatTrack
              , teOutputLogDir  = Just (OutputLogDir (sessionDir paths sid <> "/tool-output"))
              , teOutputTransform = either (const defaultTransform) outputTransform eCfg
              , teToolTimeout   = either (const defaultToolTimeoutConfig) toolTimeoutConfig eCfg
              , teStreamTimeout = either (const defaultStreamTimeoutConfig) streamTimeoutConfig eCfg
              })
            { aeMessageSource = mSrc }
  -- Inject subagent completion messages from the sidecar file. These are
  -- user-role harness messages appended by forked child threads when
  -- subagents complete.
  --
  -- The write is DURABLE, and it must be: the conversation the model is
  -- given is read straight off disk (Seal.Agent.Loop reads the file), so
  -- an enqueued-but-not-yet-flushed injection is invisible to the model.
  -- The parent is then told a finished sub-agent is still running, while
  -- its verdict sits in the transcript (see
  -- docs/plans/2026-10-22-subagent-completion-delivery-diagnosis.md).
  -- Recording it durably also keeps the writer's conversation the same
  -- length as the caller's, so the writer's positional diff stays aligned
  -- and the parent's own messages are not dropped from the transcript.
  completions <- readAndClearCompletions paths sid
  -- WU-5: a non-empty batch that is all peer notices. A synthetic wake turn
  -- that drained such a batch must not re-notify (a notice never causes a
  -- notice); one that drained a sub-agent completion still notifies.
  writeIORef peerNoticesOnlyRef
    (Just (not (null completions) && all isPeerNoticeText completions))
  unless (null completions) $ do
    prior <- itwReadConversation tHandle
    globalLogIO K2.DebugS
      (K2.ls ("[completion-diag] injecting " <> T.pack (show (length completions))
        <> " sub-agent completion(s) into sid=" <> sessionIdText sid
        <> " conversationLen=" <> T.pack (show (length prior))))
    appendSessionLog (Just (sessionLogPath paths sid)) "INFO"
      ("[completion-diag] injecting " <> T.pack (show (length completions))
        <> " sub-agent completion(s); conversation length before injection = "
        <> T.pack (show (length prior)))
    now <- getCurrentTime
    hid <- newHarnessId
    let fullMsgs = prior <> completions
        entry = EntryRecord
          { erId = harnessIdToText hid
          , erTimestamp = now
          , erKind = EKHarness
          , erConvLen = length completions
          , erEnvelope = Nothing
          , erUsage = Nothing
          , erStop = Nothing
          , erDurationMs = Nothing
          , erHarness = Just completionHarnessTag
          , erCorrelation = Nothing
          , erMeta = Map.empty
          }
    recordHandoff tHandle (IndexedTranscriptWrite fullMsgs entry)
  eResult <- withExceptionLoggingRef (tdLogger td) (Just (sessionLogPath paths sid)) "turn" $
    runApp appEnv (runTurnWithCompletions env (readAndClearCompletions paths sid) t attachments)
  -- [completion-diag] A completion still sitting in the sidecar when the
  -- turn ends may have no delivery scheduled: the idle wake-up was skipped
  -- because a turn was in flight, and nothing may pick the message up until
  -- a human sends the next message. The session then looks dead even though
  -- the sub-agent has finished. Checked on every exit path (including a
  -- failed turn) so a stranded completion is always visible.
  pending <- pendingCompletionCount paths sid
  when (pending > 0) $ do
    globalLogIO K2.WarningS
      (K2.ls ("[completion-diag] " <> T.pack (show pending)
        <> " sub-agent completion(s) still pending when the turn ended for sid="
        <> sessionIdText sid
        <> " — check that a wake-up picks them up"))
    appendSessionLog (Just (sessionLogPath paths sid)) "WARN"
      ("[completion-diag] " <> T.pack (show pending)
        <> " sub-agent completion(s) still pending when the turn ended; "
        <> "check that a wake-up picks them up")
  case eResult of
    Left (e, ref) -> do
      -- The live signal, the durable entry, the chat fan-out and the operator
      -- log all fire from here. Reported once: this is the body, not the
      -- cleanup, so a turn whose cleanup throws cannot double-report.
      mInner <- itwLastFailure tHandle
      report <- reportTurnFailure td tHandle meta mSrc paths (classify mInner e ref)
                  (failureDetail mInner e)
      pure (Just (tfrUserText report))
    Right _     -> do
      -- [engine] Broadcast new transcript entries (one canonical post-turn
      -- sequence; the per-entry live broadcast already fired via aeOnEntry).
      broadcastNewEntries (tdBroker td) paths sid (modelText model) (smCreatedAt meta')
      pure Nothing

-- | What a failure report produced, for the caller to surface.
newtype TurnFailureReport = TurnFailureReport { tfrUserText :: Text }

-- | Report a failed turn on every surface it is owed to.
--
-- Called from the choke points (design \u00a72.1-2.3). Each duty is
-- INDEPENDENTLY guarded, because recording a failure must never be able to
-- suppress the signal that tells the user about it (constraint 2): if the
-- durable write throws, the live broadcast still fires.
--
-- Order is deliberate. The live signal runs FIRST: 'itwRecordAndAck' can block
-- for @defaultAckTimeoutUs@ (30s) against a /stuck/ writer, and requirement 3
-- says the live signal fires immediately -- on exactly the scenario that
-- motivated the change. The unconditional @seal.log@ line is last but is never
-- skippable, since it is the operator's independent fallback.
--
-- @erConvLen = 1@ is load-bearing and NOT an incidental choice: a harness
-- entry's @erConvLen@ is a delta that advances the replay cursor
-- ('Seal.Transcript.Reconstruct'), and it must equal the number of conversation
-- messages actually passed here -- exactly one, from 'renderForModel'. A
-- mismatch silently corrupts every later entry's cursor.
--
-- @mRaw@ is the failure's own text ('failureDetail'). It goes to the failure
-- listener only, cleaned of secrets first ('captureDetail'); the transcript,
-- the live signal and the chat channels get the fixed sentence alone.
reportTurnFailure
  :: TurnDeps -> IndexedTranscriptHandle -> SessionMeta -> Maybe MessageSource -> SealPaths
  -> TurnFailure -> Maybe Text -> IO TurnFailureReport
reportTurnFailure td tHandle meta mSrc paths failure mRaw = do
  let sid = smId meta
      mLog = Just (sessionLogPath paths sid)
      runDuty :: Text -> IO a -> a -> IO a
      runDuty label act failed = act `catch` \(e :: SomeException) -> do
        appendSessionLog mLog "ERROR"
          ("failure-reporting " <> label <> " itself failed: "
            <> T.pack (take 200 (show e)))
        pure failed
  now <- getCurrentTime
  entryId <- harnessIdToText <$> newHarnessId
  runDuty "broadcast" (broadcastTurnFailure (tdBroker td) sid failure) ()
  saved <- runDuty "record" (True <$ recordFailure tHandle entryId now failure) False
  -- Pages following the session get the entry live, like any other entry.
  when saved $
    runDuty "entry" (broadcastNewEntries (tdBroker td) paths sid (smModel meta) (smCreatedAt meta)) ()
  -- The session now shows as failed: its last turn ended in this entry.
  -- Open pages get the lists with the mark, also when the turn never
  -- started and so sends no end signal of its own.
  when saved $ do
    runDuty "failed-mark" (noteLastTurnOutcome (tdBroker td) sid (sessionDir paths sid)) ()
    for_ (tdBroker td) $ \broker ->
      runDuty "lists" (broadcastListsSnapshot broker (tdTabsHandle td) paths) ()
  runDuty "fanout"    (fanoutFailure (tdReplies td) sid (renderForChat failure)) ()
  -- After the entry, so the listener only points at what was written.
  for_ (tdOnTurnFailure td) $ \onFailure -> runDuty "listener" (do
    detail <- captureDetail (tdVault td) mRaw
    onFailure TurnFailureNotice
      { _turnFailureNotice_meta = meta
      , _turnFailureNotice_source = mSrc
      , _turnFailureNotice_entryId = entryId
      , _turnFailureNotice_at = now
      , _turnFailureNotice_saved = saved
      , _turnFailureNotice_failure = failure
      , _turnFailureNotice_detail = detail
      }) ()
  appendSessionLog mLog "ERROR" (renderForLog failure)
  pure (TurnFailureReport (renderForUser failure))

-- | Clean a failure's own text before it is kept: the vault's values (which
-- hold the providers' API keys) are read through the vault's own accessors
-- for this one call and not kept. When they can't be read (no vault open, a
-- locked vault, or one that is decrypted on every access, which would ask
-- for the key again here) only the patterns are removed, and the text says
-- so ('scrubDetail').
captureDetail :: VaultRuntime -> Maybe Text -> IO (Maybe Scrubbed)
captureDetail _ Nothing = pure Nothing
captureDetail rt (Just raw) = do
  known <- vaultKnownValues rt
  pure (Just (scrubDetail known raw))

-- | The vault's secret VALUES, for 'scrubDetail' to remove. 'Nothing' when
-- the vault is closed / locked (only the patterns are scrubbed then). Shared
-- by the failure-detail path and the context-window handoff goal.
vaultKnownValues :: VaultRuntime -> IO (Maybe [Text])
vaultKnownValues rt =
  (readIORef (vrHandleRef rt) >>= \case
      Nothing -> pure Nothing
      Just h -> do
        status <- vhStatus h
        if vsLocked status
          then pure Nothing
          else vhList h >>= \case
            Left _ -> pure Nothing
            Right names -> do
              values <- traverse (vhGet h) names
              pure (concatMap asTexts <$> traverse (either (const Nothing) Just) values))
    `catch` \(_ :: SomeException) -> pure Nothing
  where
    asTexts bytes =
      let t = TE.decodeUtf8Lenient bytes
      in if T.strip t == t then [t] else [t, T.strip t]

-- | How long the context-window choice prompt waits before treating no
-- answer as no choice (matches the deleted truncation gate's timeout).
choicePromptTimeoutUs :: Int
choicePromptTimeoutUs = 120 * 1000000

-- | Wrap a channel's caps with the context-window choice (design §3.1, §5):
-- a turn with nobody in front of it answers 'ChoiceNoPerson' (fail closed —
-- the loop fails the turn visibly); otherwise the prompt runs under
-- 'choicePromptTimeoutUs' and a timeout is a no-answer. The notice and the
-- handoff are the caller's writers.
wireChoiceCaps :: ChannelCaps -> Bool -> (Text -> IO ()) -> (Text -> IO (Maybe Text)) -> ChannelCaps
wireChoiceCaps base noPerson writeNotice writeHandoff =
  base
    { ccContextChoice =
        if noPerson
          then \_ -> pure ChoiceNoPerson
          else \p -> do
            mReply <- catchSyncIO (timeout choicePromptTimeoutUs (ccPrompt base p)) Nothing
            pure (ChoiceReply (fromMaybe "" mReply))
    , ccContextNotice = writeNotice
    , ccContextHandoff = writeHandoff
    }

-- | The automatic handoff's goal: the loop's candidate text, scrubbed with
-- the vault's known secret values (pattern-only when the vault is locked)
-- and capped to 300 chars (design §6).
scrubbedGoal :: VaultRuntime -> Text -> IO Text
scrubbedGoal rt candidate = do
  known <- vaultKnownValues rt
  pure (T.take 300 (scrubbedText (scrubDetail known candidate)))

-- | The new session id from @AGENT_MANAGE handoff@'s recorded result
-- (@{"results":[{"child_session":"…"}]}@), re-validated with 'mkSessionId'.
childSessionOf :: Value -> Maybe Text
childSessionOf v = do
  raw <- parseMaybe (withObject "handoff result" parse) v
  either (const Nothing) (const (Just raw)) (mkSessionId raw)
  where
    parse o = do
      results <- o .: "results"
      first <- case (results :: [Value]) of
        (r : _) -> pure r
        [] -> fail "no results"
      withObject "spawn info" (.: "child_session") first

-- | Write the durable failure entry ("the model sees its own prior failures",
-- decision 1) and push it so the focused client sees it without a reload.
recordFailure :: IndexedTranscriptHandle -> Text -> UTCTime -> TurnFailure -> IO ()
recordFailure = recordTurnFailureEntry

-- | Record a completed sub-agent's message as a durable handoff.
--
-- Durable matters: the conversation the model is given is read straight
-- off disk by 'Seal.Agent.Loop', so a handoff that is merely enqueued can
-- be missing from the model's context even though it lands in the
-- transcript. 'itwRecordAndAck' blocks until the write is fsync'd, which
-- is what closes that race.
--
-- If the writer daemon is dead or stuck, 'itwRecordAndAck' raises
-- 'TranscriptError'. That must not take the turn down with it: the
-- completion is lost, but the session survives and the failure is
-- visible.
recordHandoff :: IndexedTranscriptHandle -> IndexedTranscriptWrite -> IO ()
recordHandoff tHandle write =
  itwRecordAndAck tHandle write `catch` \(e :: TranscriptError) -> do
    globalLogIO K2.ErrorS
      (K2.ls ("[completion-diag] FAILED to record a sub-agent completion handoff: "
        <> T.pack (show e)))
    appendSessionLog Nothing "ERROR"
      ("[completion-diag] failed to record a sub-agent completion handoff: "
        <> T.pack (show e))

-- | Record a synthetic 'EKRequest' preamble entry (convLen=0, full envelope,
-- no messages) before the first user message so the frontend's System Prompt
-- + Tools rows appear above the first message, not interleaved with it. The
-- entry carries the resolved system prompt + the ISA registry's tool defs so
-- the frontend can render both rows from this single entry. The preamble is
-- recorded ONCE per session (the caller checks for prior EKRequest entries).
-- Broadcasts the entry so a live-connected frontend sees it immediately.
recordPreamble :: IndexedTranscriptHandle -> ModelId -> Maybe Text -> ISA.Registry -> IO ()
recordPreamble tHandle model mSystem isaReg = do
  now <- getCurrentTime
  let env0 = EnvelopeDelta
        { edModel = Just model
        , edSystem = Just mSystem
        , edTools = Just (ISA.registryToolDefs isaReg)
        , edToolChoice = Just ToolAuto
        , edMaxTokens = Just defaultMaxTokens
        }
      entry = EntryRecord
        { erId = ""
        , erTimestamp = now
        , erKind = EKRequest
        , erConvLen = 0
        , erEnvelope = Just env0
        , erUsage = Nothing
        , erStop = Nothing
        , erDurationMs = Nothing
        , erHarness = Nothing
        , erCorrelation = Nothing
        , erMeta = Map.empty
        }
  itwRecordAndAck tHandle (IndexedTranscriptWrite [] entry)

-- | Build 'Clone.CloneDeps' from a 'TurnDeps' (the in-scope vault runtime +
-- repo registry handle + paths). The ssh-agent is real (production:
-- 'mkRealSshAgentHandle'); the pinned host keys are compile-time-embedded.
mkCloneDepsTurn :: TurnDeps -> IO Clone.CloneDeps
mkCloneDepsTurn td = do
  pure Clone.CloneDeps
    { Clone.cdVault = tdVault td
    , Clone.cdRepoReg = tdRepoReg td
    , Clone.cdSshAgent = mkRealSshAgentHandle
    , Clone.cdAgentRegistry = tdAgentReg td
    , Clone.cdPinnedKnownHosts = pinnedGithubKnownHosts
    , Clone.cdKeyfilesDir = repoKeysDir (tdPaths td)
    , Clone.cdIsRemote = tdIsRemote td
    }

-- | Load a session's 'SessionMeta' by id from disk. Returns 'Nothing' when
-- the session directory or @session.json@ is missing or undecodable. The
-- engine uses this to re-read meta at the start of a turn.
--
-- Thin re-export of 'readSessionMeta' (the single reader, in the leaf
-- "Seal.Session.Meta" module) so the engine's many call sites stay
-- unchanged while the gateway / delegation worker share the same code.
loadSessionMeta :: SealPaths -> SessionId -> IO (Maybe SessionMeta)
loadSessionMeta = readSessionMeta

-- | Should 'runSessionTurn' auto-tab the session after a turn? 'True' for
-- normal turns (every channel-originated session is visible in the sidebar).
-- 'False' for @/bg@ sessions, whose 'smChannel' is @"bg"@: a /bg turn runs
-- headless on a fresh session that must NOT surface in the web sidebar.
shouldAutoTab :: SessionMeta -> Bool
shouldAutoTab meta = smChannel meta /= "bg"

-- | Broadcast new transcript entries over the WS broker so the frontend
-- updates live without a page refresh. Reads the full transcript from disk
-- and broadcasts only the entries not yet sent for this session: the
-- broker's per-session cursor ('takeNewEntries') tracks the position, so
-- within a turn each entry is fanned out exactly once (linear volume).
-- Historically this re-broadcast the entire transcript on every recorded
-- entry — O(N²) per turn — which re-delivered the full history after every
-- tool call (issue #198: the Telegram chat channel churned its streaming
-- bubble with stale text). The web frontend dedupes by id, but the
-- bandwidth cost and non-deduping subscribers do not. A session whose
-- transcript shrank (rebuilt) resends everything (cursor clamps to zero) —
-- subscribers tolerate idempotent replays. 'Nothing' broker (tests) is a
-- no-op.
broadcastNewEntries
  :: Maybe StreamBroker -> SealPaths -> SessionId -> Text -> UTCTime -> IO ()
broadcastNewEntries mBroker paths sid model createdAt =
  case mBroker of
    Nothing -> pure ()
    Just broker -> do
      entries <- readTranscriptEntries paths model (showIso createdAt) sid
      new <- takeNewEntries broker sid (zip [0 ..] entries)
      mapM_ (broadcast broker . BeEntryRecorded sid . snd) new

-- | Live-broadcast a session's transcript entries to the stream broker.
-- The on-entry hook for any session whose meta and transcript live at the
-- top level ('sessions/\<sid\>/'): top-level sessions and handoff child
-- sessions (top-level peers — meta via 'saveSessionMeta', transcript at
-- 'sessionDir').
--
-- A nested delegated child (meta + transcript under the parent's
-- @agents\/\<sid\>@ dir) is NOT broadcast by this hook: the top-level
-- meta\/transcript lookups miss by design. Its entries remain visible
-- post-hoc via 'SESSION_GET' (the 'resolveChildSessionPath' fallback).
-- Extending the broadcast to nested children is recorded as follow-up
-- work (needs a directory-aware entry reader).
broadcastSessionEntries
  :: Maybe StreamBroker -> SealPaths -> SessionId -> IO ()
broadcastSessionEntries mBroker paths sid = do
  mMeta <- loadSessionMeta paths sid
  for_ mMeta $ \meta ->
    broadcastNewEntries mBroker paths sid (smModel meta) (smCreatedAt meta)

-- | Wrap the caps so a blocked ask notifies a handoff peer's originator.
--
-- Fires immediately BEFORE the inner ccPrompt (the only ordering a
-- ChannelCaps wrapper can produce — ccPrompt blocks), dedups on the question
-- identity in a per-turn list (AskKind is Eq-only), honours notify and the
-- peer gate through 'notifyOriginator', and never wraps the inner ccPrompt in
-- the catch. A gate renders only its opcode (no prompt JSON, no SESSION_SEND).
wrapCapsForAsking :: TurnDeps -> SessionId -> IORef [(Text, AskKind)] -> ChannelCaps -> ChannelCaps
wrapCapsForAsking td sid seenRef caps = caps { ccPrompt = \prompt -> do
    seen <- readIORef seenRef
    let key = (apQuestion prompt, apKind prompt)
    unless (key `elem` seen) $ do
      writeIORef seenRef (key : seen)
      notifyAsking td sid prompt
    ccPrompt caps prompt
  }

-- | Tell a handoff peer's originator that the peer is blocked on an ask.
--
-- The question is the prompt's text (for an approval gate, only the opcode
-- 'gateOpcodeOf' pulls out of it — never the prompt's JSON, which is the
-- opcode's tool input). Guarded like 'notifyIdle': a failure to build the
-- notice must never escape into @ccPrompt@, and the inner prompt is never
-- inside the catch (a @ThreadKilled@ arriving while the peer sits blocked at
-- an ask must reach it).
notifyAsking :: TurnDeps -> SessionId -> AskPrompt -> IO ()
notifyAsking td sid prompt = guarded sid $ do
  mPeer <- readPeer (tdPaths td) sid
  case mPeer of
    -- An ordinary session: a cheap no-op, and none of the reads below run.
    Nothing -> pure ()
    Just _  -> do
      mMeta <- loadSessionMeta (tdPaths td) sid
      mRec <- readAgentRecord (sessionDir (tdPaths td) sid)
      let q = case apKind prompt of
            AkAskHuman -> PeerQuestion (Just (apQuestion prompt)) Nothing
            -- Just "" = a gate whose prompt did not parse: the notice then
            -- says "an approval" and still never offers SESSION_SEND.
            AkGate     ->
              PeerQuestion Nothing (Just (fromMaybe "" (gateOpcodeOf (apQuestion prompt))))
      notifyOriginator td sid PeerNotice
        { pnPeer = sid
        , pnTitle = mMeta >>= smDescription
        , pnAgent = peerAgent mMeta mRec
        , pnState = PeerAsking
        , pnReply = Nothing
        , pnQuestion = Just q
        , pnCause = Nothing
        }

-- | The agent a peer runs, for the notice's @agent=@ line: its session's
-- display name ('smAgentName', written by the handoff from the def's name),
-- else the def id the run record carries ('arAgent').
peerAgent :: Maybe SessionMeta -> Maybe AgentRecord -> Maybe Text
peerAgent mMeta mRec = (mMeta >>= smAgentName) <|> (arAgent <$> mRec)

-- | 'peerAgent' with the run record read from the session's own directory.
--
-- The read is guarded: the provider-resolution path calls this outside
-- 'guarded', and a damaged or unreadable @agent.json@ must never fail a turn
-- (the notice then simply loses its agent).
peerAgentOf :: SealPaths -> SessionId -> SessionMeta -> IO (Maybe Text)
peerAgentOf paths sid meta = do
  mRec <- readAgentRecord (sessionDir paths sid)
            `catch` \(_ :: SomeException) -> pure Nothing
  pure (peerAgent (Just meta) mRec)

-- | Run a notice action, swallowing whatever it throws.
--
-- Both hooks run where a throw would do damage — a bracket release action
-- (where it would mask the turn's own exception and skip the reply fan-out
-- and the end-of-turn wake hook) and inside @ccPrompt@ — so the notify is
-- guarded. Only the notify action is: the inner prompt is never inside this
-- catch.
guarded :: SessionId -> IO () -> IO ()
guarded sid act =
  act `catch` \(e :: SomeException) -> do
    let msg = "[peer-notice] could not notify the originator of "
                <> sessionIdText sid <> ": " <> T.pack (take 200 (show e))
    globalLogIO K2.WarningS (K2.ls msg)

isPeerNoticeText :: Message -> Bool
isPeerNoticeText m = any isPeer (msgContent m)
  where
    isPeer (CbText t) = classifyInjected t == Just InPeerNotice
    isPeer _          = False

-- | The idle-path notice: build the peer notice from the session's own files
-- and hand it to 'notifyOriginator'.
--
-- Gated on 'readPeer' FIRST: an ordinary session is a cheap no-op, and the
-- four file reads below never run for it. Everything — the reads included —
-- is inside a catch: this runs in the bracket release action, where a throw
-- would mask the turn's own exception and skip the reply fan-out, the
-- context warning and the end-of-turn wake hook that follow it.
notifyIdle :: TurnDeps -> SessionId -> FilePath -> IO ()
notifyIdle td sid sessionDirPath =
  guarded sid $ do
    mPeer <- readPeer (tdPaths td) sid
    case mPeer of
      Nothing -> pure ()
      Just _  -> buildAndNotify
  where
    buildAndNotify = do
      abortedFlag <- lookupOrCreateAbortFlag (tdAbortReg td) sid
      aborted <- isAborted abortedFlag
      failed <- sessionLastTurnFailed sessionDirPath
      mMeta <- loadSessionMeta (tdPaths td) sid
      mRec <- readAgentRecord (sessionDir (tdPaths td) sid)
      let failedTurn = failed || aborted
      -- A failed peer quotes no reply, and its cause is the closed
      -- vocabulary the turn-failure entry carries ('renderCause') — never
      -- exception text. A stop is the operator's doing: a peer stopped is
      -- not waiting for input.
      (mReply, cause) <- if failedTurn
        then do
          -- A cause the entry could not name leaves the wording to
          -- 'Seal.Agent.PeerNotice' ("unknown error") rather than inventing
          -- one here.
          mCause <- sessionLastTurnCause sessionDirPath
          pure ( Nothing
               , if aborted
                   then Just "stopped by the operator"
                   else renderCause <$> mCause )
        else do
          r <- lastReplyOf (tdPaths td) sid
          pure (r, Nothing)
      notifyOriginator td sid PeerNotice
        { pnPeer = sid
        , pnTitle = mMeta >>= smDescription
        , pnAgent = peerAgent mMeta mRec
        , pnState = if failedTurn then PeerFailed else PeerIdle
        , pnReply = mReply
        , pnQuestion = Nothing
        , pnCause = cause
        }

-- | The last assistant reply text, read from a tail of the conversation (the
-- same read 'fanoutLastReply' does). 'Nothing' when the session has no
-- conversation yet.
lastReplyOf :: SealPaths -> SessionId -> IO (Maybe Text)
lastReplyOf paths sid = do
  let convPath = sessionConversationPath paths sid
      idxPath  = sessionConversationIndexPath paths sid
  exists <- doesFileExist convPath
  if not exists
    then pure Nothing
    else do
      _ <- ensureIndex convPath idxPath
      totalLines <- convLineCount idxPath
      let readStart = max 0 (totalLines - 50)
          readCount = totalLines - readStart
      eMsgs <- if readCount > 0
        then readConvLines convPath idxPath readStart totalLines
        else pure (Right [])
      pure (either (const Nothing) lastAssistantText eMsgs)

-- | Tell a handoff peer's originator that the peer has stopped thinking.
--
-- The guarded delivery point for both hooks (the idle cleanup and the
-- asking wrap): appends the notice to the originator's sidecar and fires the
-- wake hook for the originator. 'Nothing' (not a peer) and @Just (_, False)@
-- (notify=false) are no-ops — nothing delivered, nothing woken.
--
-- The whole thing is wrapped in a catch: it runs inside a bracket release
-- action and inside ccPrompt, and a failure there must never fail the turn.
notifyOriginator
  :: TurnDeps -> SessionId -> PeerNotice -> IO ()
notifyOriginator td sid mkNotice = guarded sid $ do
  mPeer <- readPeer (tdPaths td) sid
  case mPeer of
    Nothing -> pure ()
    Just (originator, notify)
      | not notify -> pure ()
      | otherwise -> do
          appendCompletionToSidecar (tdPaths td) originator (peerNoticeMessage mkNotice)
          forM_ (tdOnIdleCompletion td) ($ originator)

-- | Fan out the last assistant reply to subscribed chat channels, and emit
-- a @reply-delivered@ signal when ≥1 chat channel received it (so the web
-- sidebar marks the tab Idle Read). No-op when the session has no
-- @conversation.json@ (CLI/tests).
fanoutLastReply :: ReplyRegistry -> Maybe StreamBroker -> SealPaths -> SessionId -> IO ()
fanoutLastReply replies mBroker paths sid = do
  let convPath = sessionConversationPath paths sid
      idxPath  = sessionConversationIndexPath paths sid
  exists <- doesFileExist convPath
  if not exists
    then pure ()
    else do
      -- Read the last few conversation lines via the index (avoid reading
      -- the full conversation.jsonl into memory). Scan backward for the
      -- last Assistant message.
      _ <- ensureIndex convPath idxPath
      totalLines <- convLineCount idxPath
      -- Read the last min(totalLines, 50) lines — enough to find the last
      -- assistant reply in a typical turn (user msg + assistant reply).
      let readStart = max 0 (totalLines - 50)
          readCount = totalLines - readStart
      eMsgs <- if readCount > 0
        then readConvLines convPath idxPath readStart totalLines
        else pure (Right [])
      let msgs = case eMsgs of Right ms -> ms; Left _ -> []
      for_ (lastAssistantText msgs) $ \reply -> do
        replyFanout replies sid reply
        count <- replySubscriberCount replies sid
        when (count > 0) (broadcastReplyDelivered mBroker sid)

-- | Warn the person, once per session, that its context is nearly full.
--
-- Called from the turn-end bracket, AFTER the reply has been fanned out and
-- BEFORE the end-of-turn wake-up hook. That position is load-bearing, and
-- 'Seal.ContextWarning' in the design states all three reasons; the short
-- version is that the idle signal must already have cleared the session from
-- the thinking set, and a wake-up's synthetic turn must not come between this
-- turn's reply and its warning (the web notice anchors to the newest entry the
-- client holds, so it would otherwise render after the wrong turn).
--
-- Every step logs and skips on failure: a failed warning must never fail the
-- turn.
announceContextWarning :: TurnDeps -> SessionMeta -> IO ()
announceContextWarning td meta =
  withSessionLockSkipped $ do
    eCfg <- loadRuntimeConfig (prConfigPath (tdProvider td))
    case eCfg of
      Left err -> do
        -- Do NOT fall back to the default silently: the settings page would
        -- answer "Seal can't read its settings file" while this quietly used
        -- 80, and the two would contradict each other.
        globalLogIO K2.DebugS (K2.ls ("[context-warning] config unreadable: " <> err))
      Right cfg -> do
        let (threshold, warns) = resolveContextThreshold cfg
        forM_ warns (globalLogIO K2.WarningS . K2.ls)
        -- The gate: without a broker there is nowhere to record the mark, so a
        -- turn with no broker (every CLI/TUI turn) cannot warn. That is the
        -- requirements' out-of-scope CLI case, structurally.
        for_ (tdBroker td) $ \broker -> do
          let window = modelContextWindow (smModel meta)
          when (window > 0) $ do
            facts <- sessionEntryFactsFast (tdPaths td) sid
            let occ = ContextOccupancy <$> sefTokensUsed facts <*> pure window
            for_ (contextWarning threshold occ) $ \warning -> do
              claimed <- markContextWarned broker sid
              when claimed $ do
                let sentence = renderContextWarning warning
                contextWarningNotice (tdBroker td) sid sentence
                replyFanout (tdReplies td) sid sentence
  where
    sid = smId meta
    -- The warning is a courtesy: any failure here is logged nowhere the person
    -- can see, and the turn still ends normally.
    withSessionLockSkipped act =
      void (act `catch` \(e :: SomeException) ->
              globalLogIO K2.WarningS (K2.ls
                ("[context-warning] skipped: " <> T.pack (take 200 (show e)))))

-- | Fan a failure notice out to the chat channels subscribed to this session.
--
-- Deliberately separate from 'fanoutLastReply': that function scans for the
-- last ASSISTANT message and would both miss a harness entry and misfire the
-- @reply-delivered@ signal. A failure is not a reply.
--
-- The text is headline + reference only (see 'renderForChat'): this is the one
-- surface that leaves the machine, so it carries the least detail.
fanoutFailure :: ReplyRegistry -> SessionId -> Text -> IO ()
fanoutFailure = replyFanout

-- | Extract the concatenated text content of the last 'Assistant' message.
lastAssistantText :: [Message] -> Maybe Text
lastAssistantText msgs =
  case reverse (filter (\m -> msgRole m == Assistant) msgs) of
    (m : _) -> case [t | CbText t <- msgContent m] of
      (t : _) -> Just t
      []      -> Nothing
    []      -> Nothing

-- | Extract the 'Text' from a 'ModelId'.
modelText :: ModelId -> Text
modelText (ModelId t) = t

-- | Resolve the optional debug-requests path from the loaded config. When
-- @debug_session_transcript@ is @true@, returns @Just (sessionRequestsPath paths sid)@;
-- otherwise @Nothing@. The debug file (@requests.jsonl@) records each
-- 'CompletionRequest' in full exactly as sent to the LLM.
debugRequestsPath :: SealPaths -> SessionId -> Either a RuntimeConfig -> Maybe FilePath
debugRequestsPath paths sid eCfg =
  case eCfg of
    Right cfg | Just True <- rcDebugSessionTranscript cfg ->
      Just (sessionRequestsPath paths sid)
    _ -> Nothing

debugResponsesPath :: SealPaths -> SessionId -> Either a RuntimeConfig -> Maybe FilePath
debugResponsesPath paths sid eCfg =
  case eCfg of
    Right cfg | Just True <- rcDebugModelResponses cfg ->
      Just (sessionResponsesPath paths sid)
    _ -> Nothing

-- | The three loop limits one resolved config implies: how many tool
-- iterations a turn gets, how many times a failed model call is retried, and
-- how long the first retry waits.
--
-- One function, two consumers — the top-level turn ('teMaxTurns' and friends)
-- and every delegated session ('dwdMaxTurns' and friends). It exists because
-- they had drifted: the turn read the config and the delegation worker
-- hard-coded 90 / 3 / 1000 (#160), so a handoff session ignored @max_turns@.
-- Keeping the resolution in one place means the next @config.toml@ limit
-- cannot be honoured on one path and forgotten on the other.
data LoopLimits = LoopLimits
  { llMaxTurns        :: Int
  , llMaxModelRetries :: Int
  , llRetryBaseDelayMs :: Int
  } deriving stock (Eq, Show)

-- | Resolve the loop limits from a loaded config. A config that failed to load
-- yields the compiled-in defaults, exactly as the turn engine does.
loopLimits :: Either a RuntimeConfig -> LoopLimits
loopLimits eCfg = LoopLimits
  { llMaxTurns         = either (const defaultMaxTurns) maxTurnsConfig eCfg
  , llMaxModelRetries  = modelRetriesFromConfig eCfg
  , llRetryBaseDelayMs = retryBaseDelayFromConfig eCfg
  }

-- | Extract max_model_retries from config (default 3).
modelRetriesFromConfig :: Either a RuntimeConfig -> Int
modelRetriesFromConfig eCfg =
  case eCfg of
    Right cfg | Just n <- rcMaxModelRetries cfg -> n
    _ -> defaultMaxModelRetries

-- | Extract model_retry_base_delay_ms from config (default 1000).
retryBaseDelayFromConfig :: Either a RuntimeConfig -> Int
retryBaseDelayFromConfig eCfg =
  case eCfg of
    Right cfg | Just n <- rcRetryBaseDelayMs cfg -> n
    _ -> defaultModelRetryBaseDelayMs

-- | Build a session-aware 'SkillBackend' that includes workdir-discovered
-- skills (from cloned repos) on top of the user store and built-ins. This
-- is the same 'tripleUnionSkillBackend' that 'runTurnBody' and
-- 'callDispatcher' wire into 'sessionBackends.bSkills', extracted so the
-- @\/skill list@ slash command can share it without going through the full
-- turn-engine path. Fail-soft: if the session exec or workdir scan fails,
-- falls back to the base (user + built-in) backend.
sessionSkillBackend :: TurnDeps -> SessionId -> IO Skill.SkillBackend
sessionSkillBackend td sid = do
  let paths = tdPaths td
  eSecCfg <- loadSecurityConfig (securityFilePath paths)
  cloneDeps <- mkCloneDepsTurn td
  -- The session's recorded machine, so the scan runs against the machine the
  -- session is actually on rather than the current default.
  mMeta <- loadSessionMeta paths sid
  exec <- either (\_ _ _ _ _ -> pure (failClosedSessionExec cloneDeps))
                 (\sc _sid _cd runner mAdopt -> cachedSessionExec (tdExecCache td) paths sc sid cloneDeps runner mAdopt (mMeta >>= smMachine))
                 eSecCfg sid cloneDeps (fromMaybe mkRealRemoteRunner (tdRemoteRunner td)) (tdHostKeyAdoption td)
  let wfs = seWorkdirFs exec
      wsRoot = seWorkspaceRoot exec
  metaEnv <- metaCacheEnvFor td paths eSecCfg
  (_, workdirSkillsList) <- cachedWorkdirScan (tdExecCache td) sid wfs wsRoot metaEnv
  workdirSkills <- Skill.staticSkillBackend workdirSkillsList
  pure (Skill.tripleUnionSkillBackend workdirSkills (bSkills (tdBaseBackends td)))

-- | The unified call dispatcher (design §5.3 — replaces @webCallDispatcher@,
-- @channelCallDispatcher@, and the CLI's inline @callDispatcher@). Takes
-- explicit 'TurnDeps' + 'SessionId' + 'ChannelCaps' + the channel label (for
-- the transcript entry's @erMeta.channel@). Opens the transcript, builds the
-- session's ISA registry, dispatches the opcode via
-- 'Seal.ISA.Dispatch.dispatch' under 'Full' autonomy semantics (the operator
-- is the approver by typing @/call@), records the result, and broadcasts new
-- entries.
--
-- SETUP_REPO convergence (W4): the unified dispatcher runs
-- 'recordSetupRepoResult' + 'autoBindRepoAgent' + 'broadcastAgentDefsChanged'
-- for ALL surfaces (was web-only). This matches W3's autoBindRepoAgent
-- convergence — channels/CLI gain the auto-bind behavior.
--
-- Refused with 'turnRunningRefusal' while a turn holds the session's lock:
-- the operation would otherwise write its entries beside the running turn's.
callDispatcher
  :: TurnDeps -> ChannelCaps -> SessionId -> Text
  -> OpName -> Value -> IO (Either DispatchError OpResult)
callDispatcher td caps sid channelLabel callOpName val = do
  let paths = tdPaths td
      sessionDirPath = sessionDir paths sid
  createDirectoryIfMissing True sessionDirPath
  mMeta <- loadSessionMeta paths sid
  mRes <- tryWithSessionLock (tdLocks td) sid $ withIndexedTranscript sessionDirPath $ \tHandle -> do
    appEnv <- mkEnv (tdLogger td) defaultConfig
    eCfg <- loadRuntimeConfig (prConfigPath (tdProvider td))
    eSecCfg <- loadSecurityConfig (securityFilePath paths)
    let operatorCeiling = either (const defaultRetrievalMaxScanBytes) retrievalMaxScanBytes eCfg
    cloneDeps <- mkCloneDepsTurn td
    exec <- either (\_ _ _ _ _ -> pure (failClosedSessionExec cloneDeps))
                   (\sc _sid _cd runner mAdopt -> cachedSessionExec (tdExecCache td) paths sc sid cloneDeps runner mAdopt (mMeta >>= smMachine))
                   eSecCfg sid cloneDeps (fromMaybe mkRealRemoteRunner (tdRemoteRunner td)) (tdHostKeyAdoption td)
    let wfs = seWorkdirFs exec
        wsRoot = seWorkspaceRoot exec
        uioEnv = seUIOEnv exec
    metaEnv <- metaCacheEnvFor td paths eSecCfg
    (workdirDefs, workdirSkillsList) <- cachedWorkdirScan (tdExecCache td) sid wfs wsRoot metaEnv
    workdirAgentDefs <- Def.staticAgentDefBackend workdirDefs
    workdirSkills <- Skill.staticSkillBackend workdirSkillsList
    let onDemand = either (const False) onDemandSchemas eCfg
        sessionSkills = Skill.tripleUnionSkillBackend workdirSkills (bSkills (tdBaseBackends td))
        sessionBackends = (tdBaseBackends td)
          { bSkills = sessionSkills
          , bAgentDefs = Def.unionAgentDefBackend workdirAgentDefs (bAgentDefs (tdBaseBackends td))
          }
        startWiring = buildStartWiring td sessionBackends sid appEnv eCfg operatorCeiling channelLabel
        handoffDeps = AgentHandoffDeps
          { ahdWorker = buildWorker td sessionBackends sid [sid] appEnv eCfg operatorCeiling channelLabel 0 True
          , ahdEnsureTab = Just (ensureTabAndAnnounce (tdBroker td) (tdPaths td) (tdTabsHandle td) KindAi)
          }
        isaReg = buildSessionRegistry (tdVault td) (tdPaths td) cloneDeps sessionBackends wsRoot (rtSelectable (uieMachines uioEnv)) sid operatorCeiling
                   (tdAutonomy td) (either (const Nothing) rcWeb eCfg) startWiring handoffDeps (tdSessionSend td)
                   (tdHarnessReg td) (tdTmuxRunner td) (tdHttpManager td) (opcodeCaps caps) onDemand (vccFromConfig eCfg)
    itwSetSecretOps tHandle (ISA.secretOpNames isaReg)
    callAbortFlag <- lookupOrCreateAbortFlag (tdAbortReg td) sid
    (res, mRanOn) <- runApp appEnv (dispatchOn isaReg tHandle localBackend uioEnv (either (const defaultToolTimeoutConfig) toolTimeoutConfig eCfg) callAbortFlag Nothing callOpName val)
    case res of
      Right r -> do
        let opNm = case callOpName of OpName n -> n
        if opNm == "SETUP_REPO"
          then do
            recordSetupRepoResult tHandle callOpName val r (Just channelLabel)
            -- The post-clone hooks act on the SESSION's workdir: they
            -- invalidate its discovery scan, re-scan it, and re-bind the
            -- repo's agents.md from the defs found there. If the clone ran on
            -- ANOTHER machine, none of that applies — that machine's workdir
            -- changed, and this session's did not. Running them anyway would
            -- drop a warm cache for no reason and re-bind from defs on the
            -- wrong filesystem (design §6.6).
            let ranOnSessionMachine = case mRanOn of
                  Nothing -> True   -- no machine reported: behave as before
                  Just nm -> nm == rtSession (uieMachines uioEnv)
            unless (orIsError r || not ranOnSessionMachine) $ do
              -- The clone changed the workdir's structure: drop the cached
              -- discovery scan, re-scan fresh, and bind from the fresh defs.
              -- Persist the cloned repo URL *and* the branch (or tag) to
              -- session.json, so the sidebar can display the repo and a
              -- later clone — a handoff's pre-turn checkout, say — can
              -- repeat exactly this checkout. Parsed with the opcode's own
              -- input parser: what is recorded is exactly what was cloned.
              case parseSetupRepoInput val of
                Left _ -> pure ()   -- unreachable: the opcode just ran
                Right (repoUrl, mBranch) ->
                  void (updateSessionRepo paths sid
                          (Just repoUrl) (branchNameText <$> mBranch))
              invalidateWorkdirScan (tdExecCache td) sid
              freshMetaEnv <- metaCacheEnvFor td paths eSecCfg
              (freshDefs, freshSkillsList) <-
                cachedWorkdirScan (tdExecCache td) sid wfs wsRoot freshMetaEnv
              -- The repository's agent may name its own model; the session
              -- takes it only when that provider is set up now.
              vaultNow <- readIORef (vrHandleRef (tdVault td))
              usable <- either (const (pure []))
                (configuredProviderNames vaultNow) eCfg
              autoBindRepoAgentWith usable freshDefs paths sid
              -- Record a preamble entry (System Prompt + Tools) now that
              -- the workdir is set up and the agent is bound. This makes
              -- the System Prompt + Tools rows appear in the frontend
              -- BEFORE the first user message, not after it. Only recorded
              -- when no prior EKRequest entry exists (first time only).
              priorEntries <- itwReadEntries tHandle
              unless (any (\e -> erKind e == EKRequest) priorEntries) $ do
                mMetaAfterBind <- loadSessionMeta paths sid
                let meta' = fromMaybe metaFallback mMetaAfterBind
                    metaFallback = fromMaybe (error "callDispatcher: SETUP_REPO without session meta") mMeta
                    autoloadId = either (const Nothing) resolvedAutoloadSkill eCfg
                    injectCatalog = either (const True) resolvedAvailableSkills eCfg
                freshSkills <- Skill.staticSkillBackend freshSkillsList
                -- Rebuild sessionBackends with the FRESH agent defs (after
                -- autoBindRepoAgent re-bound the agent to the repo's
                -- .agents/agents.md). The original sessionBackends was built
                -- BEFORE the fresh scan, so it doesn't include the repo's
                -- agent definition — using it would produce a preamble with
                -- a stale (or missing) system prompt.
                freshAgentDefs <- Def.staticAgentDefBackend freshDefs
                let freshBackends = sessionBackends
                      { bAgentDefs = Def.unionAgentDefBackend freshAgentDefs (bAgentDefs (tdBaseBackends td)) }
                    freshSessionSkills = Skill.tripleUnionSkillBackend freshSkills (bSkills (tdBaseBackends td))
                mCodegraphBody <- codegraphSkillBodyFor wfs freshSessionSkills
                catalogAgentDefs' <- Def.adbList (bAgentDefs freshBackends)
                let injectAgents = either (const True) resolvedAvailableAgents eCfg
                mSystem <- resolveSystemPrompt
                  (bAgentDefs freshBackends) freshSessionSkills
                  autoloadId injectCatalog injectAgents catalogAgentDefs'
                  mCodegraphBody meta'
                let model = maybe (ModelId "") (ModelId . smModel) mMetaAfterBind
                recordPreamble tHandle model mSystem isaReg
            broadcastAgentDefsChanged (tdBroker td)
            -- Tell the model where its relative paths now resolve. A clone on
            -- another machine puts the checkout on THAT machine's filesystem; a
            -- follow-up FILE_READ of a relative path uses the SESSION's machine,
            -- so the file will not be there. Saying so is the difference between
            -- a model that adapts (names `machine` again) and one that thrashes.
            -- Silent when the clone was local to the session, where the default
            -- already does the right thing.
            unless ranOnSessionMachine $
              appendModelNote tHandle $
                "Note: that clone ran on execution machine \""
                  <> maybe "" machineNameText mRanOn <> "\". Follow-up relative "
                  <> "paths resolve on this session's machine (\""
                  <> machineNameText (rtSession (uieMachines uioEnv))
                  <> "\"), where the checkout is NOT present. Name machine = "
                  <> "\"" <> maybe "" machineNameText mRanOn
                  <> "\" again on any call that needs those files."
          else recordSkillLoadResult tHandle callOpName val r (Just channelLabel)
        case mMeta of
          Just meta -> broadcastNewEntries (tdBroker td) paths sid (smModel meta) (smCreatedAt meta)
          Nothing   -> pure ()
      Left _  -> pure ()
    pure res
  pure (fromMaybe (Left (Denied turnRunningRefusal)) mRes)

-- | Why an operator call is refused while a turn is running in the session.
turnRunningRefusal :: Text
turnRunningRefusal = "a turn is running in this session; try again when it has finished"

-- | Record a harness note the model will see on its next turn.
--
-- An Assistant message with no tool call: the loop's next request includes the
-- conversation, so this reaches the model exactly once and is visible in the
-- transcript as a plain line. Used for the cross-machine SETUP_REPO divergence
-- note — the model must learn that its clone landed elsewhere, and a note in
-- the conversation is the only channel that is both model-visible and durable.
appendModelNote :: IndexedTranscriptHandle -> Text -> IO ()
appendModelNote tHandle note = do
  now <- getCurrentTime
  let entry = EntryRecord
        { erId = ""
        , erTimestamp = now
        , erKind = EKHarness
        , erConvLen = 1
        , erEnvelope = Nothing
        , erUsage = Nothing
        , erStop = Nothing
        , erDurationMs = Nothing
        , erHarness = Nothing
        , erCorrelation = Nothing
        , erMeta = Map.fromList [("note", Aeson.String "machine-divergence")]
        }
  itwRecordAndAck tHandle (IndexedTranscriptWrite [Message Assistant [CbText note]] entry)

-- | Build the 'AgentStartWiring' for a unified turn (design §5.3 — replaces
-- @webStartWiring@, @channelStartWiring@, @cliStartWiring@). The
-- worker-builder is 'buildWorker' (the single implementation). The child
-- registry is the unified 'buildChildRegistry'.
buildStartWiring
  :: TurnDeps -> Backends -> SessionId
  -> Env -> Either a RuntimeConfig -> Int -> Text
  -> AgentStartWiring
buildStartWiring td sessionBackends parentSid appEnv eCfg operatorCeiling channel =
  AgentStartWiring
    { aswDefBackend = bAgentDefs sessionBackends
    , aswRuntime = bRuntime (tdBaseBackends td)
    , aswConfig = do
        eCfg' <- loadRuntimeConfig (prConfigPath (tdProvider td))
        pure (fromFileConfig (either (const Nothing) rcDelegation eCfg'))
    , aswPauseFlag = bSpawnPauseFlag (tdBaseBackends td)
    , aswParentActivity = Just (bParentActivity (tdBaseBackends td))
    , aswMintSession = mintSession parentSid
    , aswParentDepth = 0
      -- The depth-conditional stub policy (issue #154 W2): when
      -- 'tdMkWorker' is set, a stub applies only at depth >=
      -- 'tdMkWorkerStubDepth'. A top-level spawn (depth 1) is below the
      -- harness default (2), so the real 'buildWorker' runs — giving an
      -- orchestrator child a REAL scripted turn while its grandchildren
      -- (depth 2+) get the stub.
    , aswWorker =
        case tdMkWorker td of
          Just stub | 1 >= tdMkWorkerStubDepth td -> stub
          _ -> buildWorker td sessionBackends parentSid [parentSid] appEnv eCfg operatorCeiling channel 0 False
      -- Top-level turns: the gate is OPEN (operator-authorized spawning —
      -- the depth cap, spawn-pause, and resolver checks govern it).
    , aswGate = gateOpen
    , aswPaths = tdPaths td
    , aswParentSession = parentSid
    , aswRunRecords = Just (bRunRecords (tdBaseBackends td))
    , aswOnIdleCompletion = ($ parentSid) <$> tdOnIdleCompletion td
    -- Live frames for the sub-agent panel. Closed over this turn's broker, so
    -- the ISA layer stays ignorant of the gateway (the trust split): the opcode
    -- calls a callback and never learns what a broker is.
    , aswOnSubagentSpawn = Just (broadcastSubagentChanged (tdBroker td))
    , aswOnSubagentSettle = Just (broadcastSubagentSettled (tdBroker td))
    , aswDefaultAgent = defaultAgentId sessionBackends eCfg
    }

-- | The configured default agent (@default_agent@), for a handoff that names
-- no agent and starts from a session with no bound agent. 'Nothing' when the
-- config could not be read or names no def.
defaultAgentId :: Backends -> Either a RuntimeConfig -> IO (Maybe AgentDefId)
defaultAgentId sessionBackends eCfg =
  case eCfg of
    Left _ -> pure Nothing
    Right cfg -> do
      (mDef, _, _) <- resolveDefaultAgent (bAgentDefs sessionBackends) cfg
      pure mDef

-- | Mint a fresh 'SessionId' for a forked agent instance (mirrors the three
-- @*MintSession@ helpers). Each start gets its own timestamped id with a
-- 4-hex-char random suffix so concurrent calls within the same millisecond
-- produce distinct session ids (without the suffix, a batch of N children
-- forked in the same ms all share one session id — their transcripts collide
-- and their turns interleave, which is the bug observed in session
-- 20260924-210820-422).
mintSession :: SessionId -> IO SessionId
mintSession fallback = do
  now <- getCurrentTime
  suffix <- randomRIO (0 :: Int, 0xFFFF)
  let sidText = formatSessionId now <> "-" <> hexSuffix4 suffix
  case mkSessionId sidText of
    Right s  -> pure s
    Left _e  -> pure fallback

-- | Show an 'Int' as 4-char zero-padded lowercase hex.
hexSuffix4 :: Int -> Text
hexSuffix4 n = T.justifyRight 4 '0' (T.pack (go n))
  where
    go x
      | x <= 0    = "0"
      | otherwise = loop x ""
    loop y acc
      | y == 0    = acc
      | otherwise = let (q, r) = y `divMod` 16
                        c = if r < 10 then toEnum (r + fromEnum '0')
                                      else toEnum (r - 10 + fromEnum 'a')
                    in loop q (c : acc)

-- | The unified AGENT_START worker-builder (design §5.3 — replaces
-- @webMkWorker@, @channelMkWorker@, @cliMkWorker@). Resolves the def's
-- provider+model (falling back to the parent session meta when the def
-- fields are empty), opens a fresh indexed transcript under the parent
-- session's agents dir, builds a narrowed child ISA registry (the unified
-- 'buildChildRegistry'), and runs 'runTurn' with the goal as the first user
-- message.
buildWorker
  :: TurnDeps -> Backends -> SessionId -> [SessionId] -> Env -> Either a RuntimeConfig -> Int -> Text
  -> Int
     -- ^ This worker's OWN delegation depth (0 = a top-level session's
     -- worker; its children run at depth 1). Threaded so an orchestrator
     -- child's nested AGENT_START wiring gets depth+1 (issue #154 §3.2).
  -> Bool
     -- ^ When 'True', the worker creates a top-level session (handoff)
     -- instead of a child session nested under the parent's @agents\/@
     -- directory. See 'dwdTopLevel' in "Seal.Agent.Runtime.Delegation.Worker".
  -> AgentWorkerBuilder
buildWorker td sessionBackends parentSid parentLineage appEnv eCfg operatorCeiling channel ownDepth topLevel =
  mkDelegateWorker DelegationWorkerDeps
    { dwdPaths = tdPaths td
    , dwdParentSid = parentSid
    , dwdParentLineage = parentLineage
    , dwdAppEnv = appEnv
    , dwdMkUIOEnv = \mAnchor childSid -> do
        childCloneDeps <- mkCloneDepsTurn td
        eSecCfg <- loadSecurityConfig (securityFilePath (tdPaths td))
        -- WU-4: when anchoring (mAnchor = Just _), reuse the PARENT's
        -- cached SessionExec (same workdir, same UIOEnv) so the child
        -- sees the parent's repo clones + plan files. When isolated
        -- (Nothing), build a fresh child workdir keyed by the child sid.
        let execSid = case mAnchor of
              Just _  -> parentSid
              Nothing -> childSid
        -- The exec being reused (or built) belongs to `execSid`, so it is that
        -- session's recorded machine that must be honoured: anchoring to the
        -- parent means running where the parent runs, and a fresh child inherits
        -- the parent's choice because it starts life in the parent's world.
        execMeta <- loadSessionMeta (tdPaths td) execSid
        seUIOEnv <$> either (\_ _ _ _ _ -> pure (failClosedSessionExec childCloneDeps))
                            (\sc _sid _cd runner mAdopt -> cachedSessionExec (tdExecCache td) (tdPaths td) sc execSid childCloneDeps runner mAdopt (execMeta >>= smMachine))
                            eSecCfg childSid childCloneDeps (fromMaybe mkRealRemoteRunner (tdRemoteRunner td)) (tdHostKeyAdoption td)
    , dwdParentWorkdir = Just (sessionWorkdir (tdPaths td) parentSid)
    , dwdAutonomy = tdAutonomy td
    , dwdApprovals = tdApprovals td
    , dwdOnDemand = either (const False) onDemandSchemas eCfg
    , dwdVccCompaction = vccFromConfig eCfg
    , dwdParentDepth = ownDepth
    , dwdResolveProvider = resolveChild
    , dwdResolveProviderOverride = tdResolveProviderOverride td
    , dwdUnionDefBackend = bAgentDefs sessionBackends
    , dwdChildRegistry = \childLineage ->
        buildChildRegistryAdapter childLineage td sessionBackends eCfg operatorCeiling appEnv channel
    , dwdChildSystemPrompt =
        let (_, _, _, orch) = resolveDelegationConfig
                                (fromFileConfig (either (const Nothing) rcDelegation eCfg))
        in \agentDef task -> do
             fm <- parentSealFrontMatter
             childSystemPrompt td eCfg (bAgentDefs sessionBackends) orch fm agentDef task
    , dwdOnEntry = broadcastSessionEntries (tdBroker td) (tdPaths td)
      -- ^ WU-5: the child's entries are live-broadcast while it runs
      -- (top-level/handoff children; see broadcastSessionEntries for the
      -- nested-child limitation, recorded as follow-up work).
    , dwdChannel = channel
    , dwdAbortFlag = lookupOrCreateAbortFlag (tdAbortReg td)
    , dwdRepeatTrack = lookupOrCreateRepeatTrack (tdRepeatReg td)
      -- ^ Same shape as 'dwdAbortFlag': the CHILD's own track, keyed by the
      -- child's session id at consumption time (session-read hardening WU4).
      -- The child's repeat window is independent of the parent's — a child
      -- re-reading its own session transcript is guarded by the child's
      -- own counts.
    , dwdToolTimeout = either (const defaultToolTimeoutConfig) toolTimeoutConfig eCfg
    , dwdStreamTimeout = either (const defaultStreamTimeoutConfig) streamTimeoutConfig eCfg
    , dwdOutputTransform = either (const defaultTransform) outputTransform eCfg
    -- The child's loop limits come from the SAME resolved config the parent
    -- turn uses — both go through 'loopLimits' — so a delegated session
    -- behaves like a top-level one. These were literals in the worker
    -- (90 / 3 / 1000) until now, which is why a handoff session ignored
    -- `max_turns` entirely.
    , dwdMaxTurns = llMaxTurns limits
    , dwdMaxModelRetries = llMaxModelRetries limits
    , dwdRetryBaseDelayMs = llRetryBaseDelayMs limits
    , dwdTopLevel = topLevel
    , dwdRunStarted = showRunning
    }
  where
    limits = loopLimits eCfg

    -- A handoff session's run is not a turn the gateway accepted, so it says
    -- itself that it works, like the turn engine does for a turn.
    showRunning childSid = do
      tid <- ("t_" <>) . harnessIdToText <$> newHarnessId
      broadcastTurnStarting (tdBroker td) childSid tid
      broadcastTurnPhase (tdBroker td) childSid tid TurnRunning
      broadcastHarnessStatus (tdBroker td) childSid "thinking"
      tellLists
      pure $ \completed -> do
        noteLastTurnOutcome (tdBroker td) childSid (sessionDir (tdPaths td) childSid)
        hasChildren <- hasRunningChildren (bRuntime (tdBaseBackends td)) childSid
        unless hasChildren (broadcastHarnessStatus (tdBroker td) childSid "idle")
        stopped <- isAborted =<< lookupOrCreateAbortFlag (tdAbortReg td) childSid
        broadcastTurnEnded (tdBroker td) childSid tid
          (if stopped then TurnStopped else if completed then TurnCompleted else TurnFailed)
        tellLists
    tellLists = for_ (tdBroker td) $ \broker ->
      broadcastListsSnapshot broker (tdTabsHandle td) (tdPaths td)
    -- The parent session's front-matter toggle, read from its session.json
    -- (a missing/unreadable meta falls back to the default: front matter
    -- ON, matching every other session).
    parentSealFrontMatter = do
      mParentMeta <- loadSessionMeta (tdPaths td) parentSid
      pure (maybe True smSealFrontMatter mParentMeta)
    resolveChild agentDef = do
      mParentMeta <- loadSessionMeta (tdPaths td) parentSid
      eCfgForChild <- loadRuntimeConfig (prConfigPath (tdProvider td))
      let cfg = fromRight defaultRuntimeConfig eCfgForChild
      -- Issue #374: this used to fall back to a `fallbackMeta` carrying a
      -- hardcoded provider/model pair ("ollama" / "glm-5.2:cloud" — one
      -- operator's old configuration, baked into the source tree), so a child
      -- spawned with an unreadable parent meta ran a provider the operator
      -- never configured, silently. 'resolveChildProvider' layers the real
      -- sources (def -> parent meta -> config -> compiled default) and names
      -- the unreadable file when nothing supplies a provider.
      let metaPath = sessionDir (tdPaths td) parentSid <> "/session.json"
      case resolveChildProvider cfg metaPath mParentMeta agentDef of
        Left err -> pure (Left err)
        Right (label, model) -> do
          eProv <- resolveDefProvider (tdProvider td) label model
          -- Issue #371: carry the resolved identity (label, model, non-secret
          -- endpoint host) alongside the provider so the completion
          -- notification can name what actually ran, instead of leaving the
          -- parent to guess. Resolved from the SAME resolution that produces
          -- the provider, so the two can never disagree.
          pure $ case eProv of
            Left err -> Left err
            Right (prov, mdl) ->
              let info = ChildProviderInfo
                    { cpiLabel = label
                    , cpiModel = Just (modelText mdl)
                    , cpiHost = endpointHostOf (fromMaybe "" (providerBaseUrl cfg label))
                    }
              in Right (prov, mdl, info)

-- | Build a narrowed child registry (issue #154 §3.2/§3.3): the def's
-- @adTools@ allow-list is ENFORCED (intersection with the base ops), the
-- role-aware blocklist is applied, and an ORCHESTRATOR child gets a
-- role-conditioned nested @AGENT_START@ wired with a child-side
-- 'AgentStartWiring' (child depth+1, child-rooted session mint, the SAME
-- workdir⊕user union def backend, and a re-anchored worker-builder).
-- The @lineage@ is the child's FULL chain (self first) as passed by
-- 'Seal.Agent.Runtime.Delegation.Worker.mkDelegateWorker'
-- (@childSid : parentLineage@) — it is baked into the child's session
-- ops (the read guards) and into the nested wiring, never looked up at
-- op-run time.
buildChildRegistryAdapter
  :: [SessionId] -> TurnDeps -> Backends -> Either a RuntimeConfig -> Int -> Env -> Text
  -> AgentDef -> Int -> Maybe Text -> SessionId -> ChannelCaps -> IO ISA.Registry
buildChildRegistryAdapter lineage td sessionBackends eCfg operatorCeiling adapterAppEnv adapterChannel
                          def childDepth mRole childSid childCaps = do
  childCloneDeps <- mkCloneDepsTurn td
  eSecCfg <- loadSecurityConfig (securityFilePath (tdPaths td))
  childExec <- either (\_ _ _ _ _ -> pure (failClosedSessionExec childCloneDeps))
                      (\sc _sid _cd runner mAdopt -> cachedSessionExec (tdExecCache td) (tdPaths td) sc childSid childCloneDeps runner mAdopt Nothing)
                      eSecCfg childSid childCloneDeps (fromMaybe mkRealRemoteRunner (tdRemoteRunner td)) (tdHostKeyAdoption td)
  let childWsRoot = seWorkspaceRoot childExec
      -- The child's own selectable set: its schema must name the machines
      -- THAT session can reach, not the parent's.
      selectable = rtSelectable (uieMachines (seUIOEnv childExec))
      childWebCfg = either (const Nothing) rcWeb eCfg
      (_, _, _, orchEnabled) =
        resolveDelegationConfig (fromFileConfig (either (const Nothing) rcDelegation eCfg))
      bl = Worker.childBlocklist mRole orchEnabled
      baseOps =
        [ showHumanOp childCaps
        , askHumanOp childCaps
        , secretManageOp (tdVault td) childCaps
        , memoryWriteOp (bMemory (tdBaseBackends td)) (bEmbedding (tdBaseBackends td))
        , memoryReadOp (bMemory (tdBaseBackends td))
       , memoryManageOp (bMemory (tdBaseBackends td)) (bEmbedding (tdBaseBackends td))
        , memoryListOp (bMemory (tdBaseBackends td))
        , memorySearchOp (bEmbedding (tdBaseBackends td)) (bMemory (tdBaseBackends td))
        , memoryArchiveOp (bMemory (tdBaseBackends td)) (bEmbedding (tdBaseBackends td))
        , skillWriteOp (bSkills sessionBackends) childSid
       , skillManageOp (bSkills sessionBackends) childSid
        , skillLoadOp (bSkills sessionBackends)
        , skillListOp (bSkills sessionBackends)
        , skillDeleteOp (bSkills sessionBackends)
        , agentDefReadOp (bAgentDefs sessionBackends)
        , agentDefListOp (bAgentDefs sessionBackends)
        , searchFilesOp childWsRoot securityPolicy operatorCeiling selectable
        , fileReadOp childWsRoot operatorCeiling selectable
        , fileWriteOp childWsRoot operatorCeiling selectable
        , filePatchOp childWsRoot selectable
        , shellExecOp childWsRoot securityPolicy selectable
        , setupRepoOp childCloneDeps (tdAutonomy td) selectable
        , binExecOp childWsRoot securityPolicy Nothing selectable
        , processManageOp childWsRoot securityPolicy selectable
        , webFetchOp childWebFetchCfg
        , webSearchOp childWebSearchCfg
       , sessionListOp (tdPaths td)
        , sessionSearchOp (tdPaths td) (bSessionSearch (tdBaseBackends td)) lineage
        , sessionGetOp (tdPaths td) lineage
        -- The child registry gets the SEARCH-ONLY narrowed opcode, not the
        -- consolidated one: registering sessionManageOp here would also hand
        -- a sub-agent action=new, because its authorizer returns Right ()
        -- for SessNew. Both registries now share one search implementation
        -- (the de-drift goal) without the unrequested capability widening.
        , sessionSearchOnlyOp (tdPaths td) (bSessionSearch (tdBaseBackends td)) lineage
        , sessionSendOp lineage (tdSessionSend td)
         , nestedAgentStartOp
        ] <> [vccRecallOp (tdPaths td) childSid | Just _ <- [vccFromConfig eCfg]]
      securityPolicy = Policy.SecurityPolicy Policy.AllowAll (tdAutonomy td)
      childWebFetchCfg = WebFetchConfig
        { wfcManager = tdHttpManager td, wfcAllowList = []
        , wfcMaxBytes = operatorCeiling, wfcAuthKey = Nothing }
      childWebSearchCfg = WebSearchConfig
        { wscManager = tdHttpManager td
        , wscProvider = parseProvider (unwrapOpt wcSearchProvider childWebCfg "parallel")
        , wscEndpoint = unwrapOpt wcSearchEndpoint childWebCfg ""
        , wscAllowList = unwrapOpt wcSearchAllowList childWebCfg []
        , wscAuthKey = unwrapOptMaybe wcSearchAuthKey childWebCfg
        , wscMaxResults = unwrapOpt wcSearchMaxResults childWebCfg 10
        , wscVault = Just (tdVault td)
        , wscSearXngUrl = unwrapOptMaybe wcSearXngUrl childWebCfg
        }
      -- §3.2 item 3 (design v4): the nested AGENT_START is ALWAYS PRESENT
      -- in the child registry, role-gated at the resolver. For an
      -- orchestrator child (+ kill switch on) it spawns (depth-capped).
      -- For a leaf child — or an orchestrator while the kill switch is
      -- off — the op's authorize rejects with the DEDICATED message
      -- (§3.2 item 6), so the error is distinguishable rather than
      -- unknown-tool. The wiring: child depth+1, child-rooted session
      -- mint, the SAME workdir⊕user union def backend, and a re-anchored
      -- worker composing the tdMkWorker test seam via the
      -- depth-conditional stub policy (the stub applies only at depth ≥
      -- the threshold so orchestrator children run real scripted turns;
      -- grandchildren get the stub).
      nestedAgentStartOp =
        agentStartOp AgentStartWiring
          { aswDefBackend = bAgentDefs sessionBackends
          , aswRuntime = bRuntime (tdBaseBackends td)
          , aswConfig = do
              eCfg' <- loadRuntimeConfig (prConfigPath (tdProvider td))
              pure (fromFileConfig (either (const Nothing) rcDelegation eCfg'))
          , aswPauseFlag = bSpawnPauseFlag (tdBaseBackends td)
          , aswParentActivity = Just (bParentActivity (tdBaseBackends td))
          , aswMintSession = mintSession childSid
          , aswParentDepth = childDepth
          , aswWorker = nestedWorker
          , aswGate = AgentStartGate
                { gEffectiveRole = mRole
                , gOrchEnabled = orchEnabled
                , gAllowSpawn = adAllowSpawn def
                }
          , aswPaths = tdPaths td
          , aswParentSession = childSid
          , aswRunRecords = Just (bRunRecords (tdBaseBackends td))
          , aswOnIdleCompletion = ($ childSid) <$> tdOnIdleCompletion td
          -- A grandchild's spawn must reach a listener too, and it carries no
          -- parent tool-call to piggyback on, so the nested wiring gets the
          -- same frames.
          , aswOnSubagentSpawn = Just (broadcastSubagentChanged (tdBroker td))
          , aswOnSubagentSettle = Just (broadcastSubagentSettled (tdBroker td))
          , aswDefaultAgent = defaultAgentId sessionBackends eCfg
          }
      nestedWorker = case tdMkWorker td of
        Just stub
          | childDepth + 1 >= tdMkWorkerStubDepth td -> stub
        _ -> buildWorker td sessionBackends childSid lineage adapterAppEnv
                          eCfg operatorCeiling adapterChannel (childDepth + 1)
                          False
  -- §3.2 item 6: the role-aware blocklist applies to every op EXCEPT the
  -- gated nested AGENT_START (which is always present and self-gating at
  -- authorize: leaf/kill-switch rejections carry the dedicated messages
  -- instead of unknown-tool). The gate is the enforcement — the
  -- blocklist's AGENT_START entry would undo always-present.
  pure (ISA.hideOpcodes legacyHiddenChild
          (ISA.mkRegistry
            (Worker.filterBlocklistedWith
               (applyDefAllowList def baseOps)
               bl
               opName)))
    where
      legacyHiddenChild = fromList
        [ OpName "MEMORY_WRITE", OpName "MEMORY_READ", OpName "MEMORY_LIST"
        , OpName "MEMORY_SEARCH", OpName "MEMORY_ARCHIVE"
        , OpName "SKILL_WRITE", OpName "SKILL_LOAD", OpName "SKILL_LIST", OpName "SKILL_DELETE"
        , OpName "AGENT_DEF_READ", OpName "AGENT_DEF_LIST"
        , OpName "SESSION_LIST", OpName "SESSION_SEARCH", OpName "SESSION_GET"
        ]

-- | §3.3: enforce the def's @tools@ allow-list as an INTERSECTION with the
-- harness's base ops (only narrows; unknown names silently drop; the
-- blocklist is applied AFTER this — blocklist wins).
applyDefAllowList :: AgentDef -> [Opcode] -> [Opcode]
applyDefAllowList def ops = case adTools def of
  Policy.AllowAll     -> ops
  Policy.AllowOnly ts -> [ o | o <- ops, member (opName o) ts ]

-- | Resolve the child agent's system prompt. Mirrors the three original
-- @*ChildSystemPrompt@ helpers: the def's 'adSystem' (with the task context
-- appended) + the static guidance + autoload skill + available-skills
-- catalog. Uses 'tdBaseBackends' (the child registry doesn't get
-- workdir-aware skills — matching the original implementations).
--
-- The parent session's "Add Seal Harness front matter" toggle is inherited:
-- when the parent opted OUT, the child's prompt is the def's prompt (plus
-- the task context) and nothing else — so a child doesn't silently
-- reintroduce the harness front matter the parent turned off.
childSystemPrompt
  :: TurnDeps -> Either a RuntimeConfig -> Def.AgentDefBackend -> Bool
  -> Bool
  -- ^ Whether the harness front matter is injected (the parent session's
  -- 'smSealFrontMatter' setting).
  -> AgentDef -> ChildTask -> IO (Maybe Text)
childSystemPrompt td eCfg unionDefBackend orchEnabled sealFrontMatter agentDef task = do
  let base = adSystem agentDef
      ctx  = ctContext task
      basePrompt = case (base, ctx) of
        (Just b, Just c) | not (T.null c) -> Just (b <> "\n\nCONTEXT:\n" <> c)
        (Just b, _)                       -> Just b
        (Nothing, Just c)                 -> Just ("CONTEXT:\n" <> c)
        (Nothing, Nothing)                -> Nothing
      autoloadId = either (const Nothing) resolvedAutoloadSkill eCfg
      injectCatalog = either (const True) resolvedAvailableSkills eCfg
      injectAgents = either (const True) resolvedAvailableAgents eCfg
      -- W3 (§3.4): the effective role (def-authoritative, ctRole
      -- narrowed) + the kill switch + the per-def @adAllowSpawn@
      -- override decide the CHILD's catalog plane — the same predicate
      -- the registry's gate used (both planes gated together, computed
      -- once in the adapter and threaded here). An orchestrator child
      -- (+ switch on) gets the catalog; a leaf child (or switch-off)
      -- gets the one-line leaf note. @adAllowSpawn = Just True@ widens
      -- a leaf (escape hatch); @Just False@ narrows an orchestrator.
      effRole = Worker.effectiveRole (adRole agentDef) (ctRole task)
      roleCanSpawn = effRole == Just "orchestrator" && orchEnabled
      canSpawn = fromMaybe roleCanSpawn (adAllowSpawn agentDef)
  -- The parent opted out of the harness front matter: the child's prompt is
  -- the def's prompt (plus the task context) and nothing else.
  if not sealFrontMatter
    then pure basePrompt
    else do
      withAutoload <- injectAutoloadSkill (bSkills (tdBaseBackends td)) autoloadId basePrompt
      withSkills <- if injectCatalog
        then injectAvailableSkills (bSkills (tdBaseBackends td)) withAutoload
        else pure withAutoload
      if not injectAgents
        then pure withSkills
        else if canSpawn
          then do
            agentDefs <- Def.adbList unionDefBackend
            -- A spawning child gets the catalog PLUS the auto-announce note
            -- (it must not busy-poll for its own status — the harness pushes
            -- its results upward automatically).
            pure (fmap (\p -> p <> "\n\n" <> childAutoAnnounceNote)
                       (injectAvailableAgents agentDefs withSkills))
          else pure (Just (maybe leafAgentNote (\p -> p <> "\n\n" <> leafAgentNote) withSkills))

-- | Check if any cloned repo in the workdir has a @.codegraph/@ directory.
-- If so, look up the codegraph skill body from the skill backend and return
-- @Just body@ for injection into the system prompt. Returns @Nothing@ when
-- no repo has @.codegraph/@ or the skill is missing from the backend.
--
-- This uses the workdir snapshot (ONE scan, shared with the discovery
-- scanners) to check for @\<repo\>\/.codegraph\/@ under each top-level
-- directory. The skill body is read from the union backend (user override
-- shadows the built-in).
codegraphSkillBodyFor
  :: WorkdirFs
  -> Skill.SkillBackend
  -> IO (Maybe T.Text)
codegraphSkillBodyFor wfs skillBackend = do
  eSnap <- wfsSnapshot wfs
  case eSnap of
    Left _ -> pure Nothing   -- fail-soft: no snapshot → no injection
    Right snap -> do
      let repos = snapTopDirs snap
          hasCodegraph repo = snapIsDirectoryAt snap (repo <> "/.codegraph")
      if any hasCodegraph repos
        then do
          mSkill <- case SealSkillTypes.mkSkillId "codegraph" of
            Right sid -> Skill.sbRead skillBackend sid
            Left _    -> pure Nothing
          pure (fmap SealSkillTypes.skBody mSkill)
        else pure Nothing
