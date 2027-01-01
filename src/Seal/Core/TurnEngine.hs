{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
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

unwrapOpt :: (WebConfig -> Maybe a) -> Maybe WebConfig -> a -> a
unwrapOpt field webCfg deflt =
  maybe deflt (fromMaybe deflt . field) webCfg

unwrapOptMaybe :: (WebConfig -> Maybe a) -> Maybe WebConfig -> Maybe a
unwrapOptMaybe = maybe Nothing

vccFromConfig :: Either a RuntimeConfig -> Maybe VccConfig
vccFromConfig = either (const Nothing) pick
  where
    pick cfg = if vccCompactionEnabled cfg then Just (vccCompactionConfig cfg) else Nothing

resolveSystemPrompt
  :: Def.AgentDefBackend
  -> Skill.SkillBackend
  -> Maybe Text
  -> Bool
  -> Bool
  -> [AgentDef]
  -> Maybe Text
  -> SessionMeta
  -> IO (Maybe Text)
resolveSystemPrompt agentDefBackend skillBackend autoloadId injectCatalog
                    injectAgents agentDefs mCodegraphBody meta = do
  base <- case smSystemOverride meta of
    Just t | not (T.null (T.strip t)) -> pure (Just t)
    _ -> case smAgent meta of
           Nothing  -> pure Nothing
           Just aid -> maybe Nothing adSystem <$> Def.adbRead agentDefBackend aid
  if not (smSealFrontMatter meta)
    then pure base
    else do
      withAutoload <- injectAutoloadSkill skillBackend autoloadId base
      let withCodegraph = injectCodegraphSkill mCodegraphBody withAutoload
      withSkills <- if injectCatalog
                      then injectAvailableSkills skillBackend withCodegraph
                      else pure withCodegraph
      pure (if injectAgents
              then injectAvailableAgents agentDefs withSkills
              else withSkills)

sessionToolNames :: [OpName]
sessionToolNames = map OpName
  [ "SHOW_HUMAN", "ASK_HUMAN", "SECRET_MANAGE", "MEMORY_MANAGE", "SKILL_MANAGE"
  , "CRON_MANAGE", "AGENT_DEF_MANAGE", "AGENT_MANAGE", "SEARCH_FILES", "FILE_READ"
  , "FILE_WRITE", "FILE_PATCH", "SHELL_EXEC", "SETUP_REPO", "BIN_EXEC"
  , "PROCESS_MANAGE", "BROWSER_MANAGE", "WEB_FETCH", "WEB_SEARCH"
  , "SESSION_MANAGE", "SESSION_SEND", "OPCODE_DESCRIBE", "OPCODE_LIST"
  ]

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

data TurnDeps = TurnDeps
  { tdPaths        :: SealPaths
  , tdVault        :: VaultRuntime
  , tdProvider     :: ProviderRuntime
  , tdResolve      :: SessionMeta -> IO (Either Text (SomeProvider, ModelId))
  , tdRepoReg      :: RepoRegistryHandle
  , tdAgentReg     :: AgentRegistryHandle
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
  , tdTabsHandle   :: TabsHandle
  , tdLogger       :: SealLogger
  , tdIsRemote     :: Bool
  , tdBaseBackends :: Backends
  , tdExecCache    :: SessionExecCache
  , tdRemoteRunner :: Maybe RemoteRunner
  , tdHostKeyAdoption :: Maybe HostKeyAdoption
  , tdMkWorker :: Maybe AgentWorkerBuilder
  , tdResolveProviderOverride
      :: Maybe (AgentDef -> IO (Either Text (SomeProvider, ModelId, ChildProviderInfo)))
  , tdMkWorkerStubDepth :: Int
  , tdOnIdleCompletion :: Maybe (SessionId -> IO ())
  , tdOnTurnEnd :: Maybe (SessionId -> IO ())
  , tdOnTurnFailure :: Maybe (TurnFailureNotice -> IO ())
  , tdOnProviderAnswered :: Maybe (IO ())
  , tdSessionSend :: SessionSendDeps
  }

noticeAnswers :: IO () -> IndexedTranscriptHandle -> IndexedTranscriptHandle
noticeAnswers onAnswer h = h
  { itwRecordAndAck = \w -> itwRecordAndAck h w >> when (isAnswer (itwEntry w)) onAnswer }
  where
    isAnswer e = erKind e == EKResponse
      && Map.lookup "outcome" (erMeta e) == Just (String "completed")

data TurnFailureNotice = TurnFailureNotice
  { _turnFailureNotice_meta :: !SessionMeta
  , _turnFailureNotice_source :: !(Maybe MessageSource)
  , _turnFailureNotice_entryId :: !Text
  , _turnFailureNotice_at :: !UTCTime
  , _turnFailureNotice_saved :: !Bool
  , _turnFailureNotice_failure :: !TurnFailure
  , _turnFailureNotice_detail :: !(Maybe Scrubbed)
  }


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
  , taOnTurnStart   :: IO ()
  }

newtype TurnOutcome = TurnOutcome { toError :: Maybe Text }

runSessionTurn
  :: TurnDeps -> TurnAdapter -> SessionMeta -> Maybe MessageSource -> Text -> IO TurnOutcome
runSessionTurn td adapter meta mSrc t = runSessionTurnWithAttachments td adapter meta mSrc t []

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
      taPreTurn adapter sid meta t
      broadcastHarnessStatus (tdBroker td) sid "thinking"
      globalLogIO K2.DebugS (K2.ls ("[idle-diag] turn start: broadcast thinking for sid=" <> sessionIdText sid))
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
      peerNoticesOnlyRef <- newIORef (Nothing :: Maybe Bool)
      mErr <- bracket
        (pure ())
        (\_ -> do
          noteLastTurnOutcome (tdBroker td) sid sessionDirPath
          globalLogIO K2.DebugS (K2.ls ("[idle-diag] bracket cleanup: checking hasRunningChildren for sid=" <> sessionIdText sid))
          hasChildren <- hasRunningChildren (bRuntime (tdBaseBackends td)) sid
          if hasChildren
            then globalLogIO K2.DebugS (K2.ls ("[idle-diag] bracket cleanup: SUPPRESSING idle (hasChildren=true) for sid=" <> sessionIdText sid))
            else do
              globalLogIO K2.DebugS (K2.ls ("[idle-diag] bracket cleanup: BROADCASTING IDLE (hasChildren=false) for sid=" <> sessionIdText sid))
              broadcastHarnessStatus (tdBroker td) sid "idle"
              peerOnly <- readIORef peerNoticesOnlyRef
              let cascade = t == idleWakeText && peerOnly /= Just False
              unless cascade $
                notifyIdle td sid sessionDirPath
          stopFanoutDone <- readIORef stopFanoutDoneRef
          if stopFanoutDone
            then broadcastReplyDelivered (tdBroker td) sid
            else do
              fanoutLastReply (tdReplies td) (tdBroker td) paths sid
              broadcastReplyDelivered (tdBroker td) sid
          announceContextWarning td meta
            `catch` \(_ :: SomeException) -> pure ()
          for_ (tdOnTurnEnd td) $ \onTurnEnd -> do
            abortFlag <- lookupOrCreateAbortFlag (tdAbortReg td) sid
            aborted <- isAborted abortFlag
            unless aborted (onTurnEnd sid))
        (\_ -> withSessionLock (tdLocks td) sid $
          withIndexedTranscript sessionDirPath $ \tHandle -> do
            taOnTurnStart adapter
            withTurnInFlight sessionDirPath (runTurnBody td adapter meta mSrc t attachments sid paths prov model
              stopFanoutDoneRef peerNoticesOnlyRef tHandle
              `catch` \(e :: SomeException) -> do
                     mInner <- itwLastFailure tHandle
                     void $ reportTurnFailure td tHandle meta mSrc paths
                              (classify mInner e "") (failureDetail mInner e)
                     throwIO e))
      when (shouldAutoTab meta) $
        ensureTabAndAnnounce (tdBroker td) paths (tdTabsHandle td) KindAi sid
      taPostTurn adapter sid meta
      pure (TurnOutcome mErr)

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
  metaEnv <- metaCacheEnvFor td paths eSecCfg
  (workdirDefs, workdirSkillsList) <- cachedWorkdirScan (tdExecCache td) sid wfs wsRoot metaEnv
  workdirSkills <- Skill.staticSkillBackend workdirSkillsList
  workdirAgentDefs <- Def.staticAgentDefBackend workdirDefs
  mMetaAfterBind <- loadSessionMeta paths sid
  let meta' = fromMaybe meta mMetaAfterBind
  let sessionSkills = Skill.tripleUnionSkillBackend workdirSkills (bSkills (tdBaseBackends td))
      sessionBackends = (tdBaseBackends td)
        { bSkills = sessionSkills
        , bAgentDefs = Def.unionAgentDefBackend workdirAgentDefs (bAgentDefs (tdBaseBackends td))
        }
      agentDefBackend = bAgentDefs sessionBackends
      autoloadId = either (const Nothing) resolvedAutoloadSkill eCfg
      injectCatalog = either (const True) resolvedAvailableSkills eCfg
  mCodegraphBody <- codegraphSkillBodyFor wfs sessionSkills
  catalogAgentDefs <- Def.adbList agentDefBackend
  let injectAgents = either (const True) resolvedAvailableAgents eCfg
  mSystem <- resolveSystemPrompt agentDefBackend sessionSkills
              autoloadId injectCatalog injectAgents catalogAgentDefs
              mCodegraphBody meta'
  turnAbortFlag <- maybe id acceptedAfterStops (taAcceptedStops adapter)
    <$> lookupOrCreateAbortFlag (tdAbortReg td) sid
  turnRepeatTrack <- lookupOrCreateRepeatTrack (tdRepeatReg td) sid
  askingSeenRef <- newIORef []
  let onDemand = either (const False) onDemandSchemas eCfg
      startWiring = taStartWiring adapter sessionBackends sid appEnv eCfg operatorCeiling meta'
      channelLabel = taChannelLabel adapter meta'
      handoffDeps = AgentHandoffDeps
        { ahdWorker = buildWorker td sessionBackends sid [sid] appEnv eCfg operatorCeiling channelLabel 0 True
        , ahdEnsureTab = Just (ensureTabAndAnnounce (tdBroker td) (tdPaths td) (tdTabsHandle td) KindAi)
        }
      askAwareCaps = wrapCapsForAsking td sid askingSeenRef
                       (wrapCapsForAskStatus (tdBroker td) sid (taCaps adapter))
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
      mInner <- itwLastFailure tHandle
      report <- reportTurnFailure td tHandle meta mSrc paths (classify mInner e ref)
                  (failureDetail mInner e)
      pure (Just (tfrUserText report))
    Right _     -> do
      broadcastNewEntries (tdBroker td) paths sid (modelText model) (smCreatedAt meta')
      pure Nothing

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
  when saved $
    runDuty "entry" (broadcastNewEntries (tdBroker td) paths sid (smModel meta) (smCreatedAt meta)) ()
  when saved $ do
    runDuty "failed-mark" (noteLastTurnOutcome (tdBroker td) sid (sessionDir paths sid)) ()
    for_ (tdBroker td) $ \broker ->
      runDuty "lists" (broadcastListsSnapshot broker (tdTabsHandle td) paths) ()
  runDuty "fanout"    (fanoutFailure (tdReplies td) sid (renderForChat failure)) ()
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

captureDetail :: VaultRuntime -> Maybe Text -> IO (Maybe Scrubbed)
captureDetail _ Nothing = pure Nothing
captureDetail rt (Just raw) = do
  known <- vaultKnownValues rt
  pure (Just (scrubDetail known raw))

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

choicePromptTimeoutUs :: Int
choicePromptTimeoutUs = 120 * 1000000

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

scrubbedGoal :: VaultRuntime -> Text -> IO Text
scrubbedGoal rt candidate = do
  known <- vaultKnownValues rt
  pure (T.take 300 (scrubbedText (scrubDetail known candidate)))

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

broadcastSessionEntries
  :: Maybe StreamBroker -> SealPaths -> SessionId -> IO ()
broadcastSessionEntries mBroker paths sid = do
  mMeta <- loadSessionMeta paths sid
  for_ mMeta $ \meta ->
    broadcastNewEntries mBroker paths sid (smModel meta) (smCreatedAt meta)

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
    Nothing -> pure ()
    Just _  -> do
      mMeta <- loadSessionMeta (tdPaths td) sid
      mRec <- readAgentRecord (sessionDir (tdPaths td) sid)
      let q = case apKind prompt of
            AkAskHuman -> PeerQuestion (Just (apQuestion prompt)) Nothing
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
      (mReply, cause) <- if failedTurn
        then do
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

fanoutLastReply :: ReplyRegistry -> Maybe StreamBroker -> SealPaths -> SessionId -> IO ()
fanoutLastReply replies mBroker paths sid = do
  let convPath = sessionConversationPath paths sid
      idxPath  = sessionConversationIndexPath paths sid
  exists <- doesFileExist convPath
  if not exists
    then pure ()
    else do
      _ <- ensureIndex convPath idxPath
      totalLines <- convLineCount idxPath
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
    withSessionLockSkipped act =
      void (act `catch` \(e :: SomeException) ->
              globalLogIO K2.WarningS (K2.ls
                ("[context-warning] skipped: " <> T.pack (take 200 (show e)))))

fanoutFailure :: ReplyRegistry -> SessionId -> Text -> IO ()
fanoutFailure = replyFanout

lastAssistantText :: [Message] -> Maybe Text
lastAssistantText msgs =
  case reverse (filter (\m -> msgRole m == Assistant) msgs) of
    (m : _) -> case [t | CbText t <- msgContent m] of
      (t : _) -> Just t
      []      -> Nothing
    []      -> Nothing

modelText :: ModelId -> Text
modelText (ModelId t) = t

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

data LoopLimits = LoopLimits
  { llMaxTurns        :: Int
  , llMaxModelRetries :: Int
  , llRetryBaseDelayMs :: Int
  } deriving stock (Eq, Show)

loopLimits :: Either a RuntimeConfig -> LoopLimits
loopLimits eCfg = LoopLimits
  { llMaxTurns         = either (const defaultMaxTurns) maxTurnsConfig eCfg
  , llMaxModelRetries  = modelRetriesFromConfig eCfg
  , llRetryBaseDelayMs = retryBaseDelayFromConfig eCfg
  }

modelRetriesFromConfig :: Either a RuntimeConfig -> Int
modelRetriesFromConfig eCfg =
  case eCfg of
    Right cfg | Just n <- rcMaxModelRetries cfg -> n
    _ -> defaultMaxModelRetries

retryBaseDelayFromConfig :: Either a RuntimeConfig -> Int
retryBaseDelayFromConfig eCfg =
  case eCfg of
    Right cfg | Just n <- rcRetryBaseDelayMs cfg -> n
    _ -> defaultModelRetryBaseDelayMs

sessionSkillBackend :: TurnDeps -> SessionId -> IO Skill.SkillBackend
sessionSkillBackend td sid = do
  let paths = tdPaths td
  eSecCfg <- loadSecurityConfig (securityFilePath paths)
  cloneDeps <- mkCloneDepsTurn td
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
            let ranOnSessionMachine = case mRanOn of
                  Nothing -> True
                  Just nm -> nm == rtSession (uieMachines uioEnv)
            unless (orIsError r || not ranOnSessionMachine) $ do
              case parseSetupRepoInput val of
                Left _ -> pure ()
                Right (repoUrl, mBranch) ->
                  void (updateSessionRepo paths sid
                          (Just repoUrl) (branchNameText <$> mBranch))
              invalidateWorkdirScan (tdExecCache td) sid
              freshMetaEnv <- metaCacheEnvFor td paths eSecCfg
              (freshDefs, freshSkillsList) <-
                cachedWorkdirScan (tdExecCache td) sid wfs wsRoot freshMetaEnv
              vaultNow <- readIORef (vrHandleRef (tdVault td))
              usable <- either (const (pure []))
                (configuredProviderNames vaultNow) eCfg
              autoBindRepoAgentWith usable freshDefs paths sid
              priorEntries <- itwReadEntries tHandle
              unless (any (\e -> erKind e == EKRequest) priorEntries) $ do
                mMetaAfterBind <- loadSessionMeta paths sid
                let meta' = fromMaybe metaFallback mMetaAfterBind
                    metaFallback = fromMaybe (error "callDispatcher: SETUP_REPO without session meta") mMeta
                    autoloadId = either (const Nothing) resolvedAutoloadSkill eCfg
                    injectCatalog = either (const True) resolvedAvailableSkills eCfg
                freshSkills <- Skill.staticSkillBackend freshSkillsList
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

turnRunningRefusal :: Text
turnRunningRefusal = "a turn is running in this session; try again when it has finished"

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
    , aswWorker =
        case tdMkWorker td of
          Just stub | 1 >= tdMkWorkerStubDepth td -> stub
          _ -> buildWorker td sessionBackends parentSid [parentSid] appEnv eCfg operatorCeiling channel 0 False
    , aswGate = gateOpen
    , aswPaths = tdPaths td
    , aswParentSession = parentSid
    , aswRunRecords = Just (bRunRecords (tdBaseBackends td))
    , aswOnIdleCompletion = ($ parentSid) <$> tdOnIdleCompletion td
    , aswOnSubagentSpawn = Just (broadcastSubagentChanged (tdBroker td))
    , aswOnSubagentSettle = Just (broadcastSubagentSettled (tdBroker td))
    , aswDefaultAgent = defaultAgentId sessionBackends eCfg
    }

defaultAgentId :: Backends -> Either a RuntimeConfig -> IO (Maybe AgentDefId)
defaultAgentId sessionBackends eCfg =
  case eCfg of
    Left _ -> pure Nothing
    Right cfg -> do
      (mDef, _, _) <- resolveDefaultAgent (bAgentDefs sessionBackends) cfg
      pure mDef

mintSession :: SessionId -> IO SessionId
mintSession fallback = do
  now <- getCurrentTime
  suffix <- randomRIO (0 :: Int, 0xFFFF)
  let sidText = formatSessionId now <> "-" <> hexSuffix4 suffix
  case mkSessionId sidText of
    Right s  -> pure s
    Left _e  -> pure fallback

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

buildWorker
  :: TurnDeps -> Backends -> SessionId -> [SessionId] -> Env -> Either a RuntimeConfig -> Int -> Text
  -> Int
  -> Bool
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
        let execSid = case mAnchor of
              Just _  -> parentSid
              Nothing -> childSid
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
    , dwdChannel = channel
    , dwdAbortFlag = lookupOrCreateAbortFlag (tdAbortReg td)
    , dwdRepeatTrack = lookupOrCreateRepeatTrack (tdRepeatReg td)
    , dwdToolTimeout = either (const defaultToolTimeoutConfig) toolTimeoutConfig eCfg
    , dwdStreamTimeout = either (const defaultStreamTimeoutConfig) streamTimeoutConfig eCfg
    , dwdOutputTransform = either (const defaultTransform) outputTransform eCfg
    , dwdMaxTurns = llMaxTurns limits
    , dwdMaxModelRetries = llMaxModelRetries limits
    , dwdRetryBaseDelayMs = llRetryBaseDelayMs limits
    , dwdTopLevel = topLevel
    , dwdRunStarted = showRunning
    }
  where
    limits = loopLimits eCfg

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
    parentSealFrontMatter = do
      mParentMeta <- loadSessionMeta (tdPaths td) parentSid
      pure (maybe True smSealFrontMatter mParentMeta)
    resolveChild agentDef = do
      mParentMeta <- loadSessionMeta (tdPaths td) parentSid
      eCfgForChild <- loadRuntimeConfig (prConfigPath (tdProvider td))
      let cfg = fromRight defaultRuntimeConfig eCfgForChild
      let metaPath = sessionDir (tdPaths td) parentSid <> "/session.json"
      case resolveChildProvider cfg metaPath mParentMeta agentDef of
        Left err -> pure (Left err)
        Right (label, model) -> do
          eProv <- resolveDefProvider (tdProvider td) label model
          pure $ case eProv of
            Left err -> Left err
            Right (prov, mdl) ->
              let info = ChildProviderInfo
                    { cpiLabel = label
                    , cpiModel = Just (modelText mdl)
                    , cpiHost = endpointHostOf (fromMaybe "" (providerBaseUrl cfg label))
                    }
              in Right (prov, mdl, info)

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

applyDefAllowList :: AgentDef -> [Opcode] -> [Opcode]
applyDefAllowList def ops = case adTools def of
  Policy.AllowAll     -> ops
  Policy.AllowOnly ts -> [ o | o <- ops, member (opName o) ts ]

childSystemPrompt
  :: TurnDeps -> Either a RuntimeConfig -> Def.AgentDefBackend -> Bool
  -> Bool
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
      effRole = Worker.effectiveRole (adRole agentDef) (ctRole task)
      roleCanSpawn = effRole == Just "orchestrator" && orchEnabled
      canSpawn = fromMaybe roleCanSpawn (adAllowSpawn agentDef)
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

codegraphSkillBodyFor
  :: WorkdirFs
  -> Skill.SkillBackend
  -> IO (Maybe T.Text)
codegraphSkillBodyFor wfs skillBackend = do
  eSnap <- wfsSnapshot wfs
  case eSnap of
    Left _ -> pure Nothing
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
