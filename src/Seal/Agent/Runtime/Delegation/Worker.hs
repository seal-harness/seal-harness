{-# LANGUAGE OverloadedStrings #-}
-- | The shared worker-builder for AGENT_START delegation. Each channel
-- (CLI, Signal, Telegram, web) has its own per-turn 'AgentEnv' closure but
-- the delegation-specific logic — open the child transcript under
-- @\<parent\>\/agents\/\<child-id\>@, build a narrowed child ISA registry with
-- the delegation blocklist applied, resolve the child provider (honoring
-- @delegation.provider/model/base_url@ overrides), run 'runTurn' with the
-- goal as the first user message, and capture the final text response as the
-- summary — is identical across channels. This module exposes one
-- 'mkDelegateWorker' that the wiring layers call.
module Seal.Agent.Runtime.Delegation.Worker
  ( mkDelegateWorker
  , childCcPrompt
  , delegationBlocklist
  , childBlocklist
  , effectiveRole
  , intersectAllowList
  , filterBlocklistedWith
  , narrowAllowListWith
  , handoffRepo
  , handoffMachine
  , handoffRepoRegistry
  , dispatchHandoffRepo
  , DelegationWorkerDeps (..)
  , resolveExitReason
  , resolveChildProvider
  , defNamedProvider
  ) where

import Control.Applicative ((<|>))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Seal.Agent.Runtime.AgentRecord
  ( Activity (..), AgentRecord (..), AgentState (..), readAgentRecord
  , writeAgentRecord )
import Control.Exception (SomeException, catch, mask, onException)
import Control.Monad.IO.Class (liftIO)
import Data.Aeson (Value (..), object, toJSON, (.=))
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, listToMaybe)
import Data.IORef (atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (getCurrentTime)
import Katip (Severity (..), ls)
import System.Directory (createDirectoryIfMissing)

import Seal.Agent.Def.Backend (AgentDefBackend)
import Seal.Agent.Def.Types (AgentDef (..), agentDefIdText)
import Seal.Agent.Env (AgentEnv (..))
import Seal.Agent.StreamTimeout (StreamTimeoutConfig)
import Seal.Agent.VccCompaction (VccConfig)
import Seal.Agent.Loop (ChildStopKind (..), childStopKind, runTurn)
import Seal.Agent.Runtime.Delegation
  ( AgentWorkerBuilder
  , ChildExitReason (..)
  , ChildTask (..)
  , ChildWorkerOutcome (..)
  , ChildProviderInfo (..)
  , ChildRunHooks (..)
  , RepoSpec (..)
  , catchChildSync
  )
import Seal.Channel.Caps (AskPrompt (..), ChannelCaps (..))
import Data.Default (def)
import System.FilePath ((</>))

import Seal.Tools.OutputLog (OutputLogDir (..))
import Seal.Tools.OutputTransform (TransformConfig)
import Seal.Config.Paths
  ( SealPaths, SessionLocation (..), locateSession, sessionDir, sessionLogPath )
import Seal.Core.Types (ModelId (..), OpName (..), SessionId, sessionIdText)
import Seal.Handles.AskReply (ApprovalCache, AskKind (..), noPromptReply)
import Seal.Handles.Transcript (IndexedTranscriptHandle (..), IndexedTranscriptWrite (..), recordSessionNoticeEntry, withIndexedTranscript)
import Seal.ISA.Dispatch (dispatch, recordSetupRepoResult)
import Seal.ISA.Opcode (localBackend)
import Seal.ISA.Ops.Repo (setupRepoOp)
import Seal.ISA.Registry (Registry, mkRegistry)
import Seal.ISA.RepeatDetect (RepeatTrack)
import Seal.Logging.Exceptions (mkCorrelationId)
import Seal.Logging.Global (globalLogIO)
import Seal.Providers.Class (SomeProvider)
import Seal.Providers.Registry
  ( resolveDefaultModelForName )
import Seal.Config.File (RuntimeConfig (..), providerDefaultModel)
import Seal.Security.Policy (AllowList (..), AutonomyLevel)
import Seal.Harness.Id (harnessIdToText, newHarnessId)
import Seal.Session.Log (appendSessionLog)
import Seal.Transcript.Entries (EntryKind (..), EntryRecord (..))
import Seal.Transcript.TurnFailure (classify, renderForLog, renderForModel, tfHeadline, tfRef)
import Seal.Session.Meta (SessionMeta (..), readSessionMeta)
import Seal.Session.Store (saveChildSessionMeta, saveSessionMeta)
import Seal.SourceControl.Clone (CloneDeps)
import Seal.Tools.Args (branchNameText, mkBranchName)
import Seal.Tools.Exec.Abort (AbortFlag)
import Seal.Config.Machines (MachineName, Selectable)
import Seal.Session.Machine (defaultMachineNow)
import Seal.Tools.Exec.Machine (rtSelectable)
import Seal.Tools.Exec.UIO.Internal (UIOEnv (..), runUIOWithEnv)
import Seal.Tools.Exec.UIOGit (uioCdCloneDeps)
import Seal.Tools.Timeout (ToolTimeoutConfig)
import Seal.Types.App (App, runApp)
import Seal.Types.Env (Env)

-- | Opcodes that a child agent must NEVER have access to. Mirrors Hermes'
-- @DELEGATE_BLOCKED_TOOLS@. Stripping these means a child cannot:
--
--   * recursively spawn its own subagents (@AGENT_START@) — that would
--     bypass the depth cap;
--   * mutate agent definitions (@AGENT_DEF_WRITE@ / @AGENT_DEF_DELETE@) —
--     only the parent should evolve the def store;
--   * introspect or control live instances (@AGENT_INSTANCES@ /
--     @AGENT_STATUS@ / @AGENT_STOP@ / @AGENT_INTERRUPT@) — those are
--     parent/operator controls, not child tools.
delegationBlocklist :: Set.Set OpName
delegationBlocklist = Set.fromList
  [ OpName "AGENT_START"
  , OpName "AGENT_DEF_WRITE"
  , OpName "AGENT_DEF_DELETE"
  , OpName "AGENT_INSTANCES"
  , OpName "AGENT_STATUS"
  , OpName "AGENT_STOP"
  , OpName "AGENT_INTERRUPT"
  ]

-- | The role-aware child blocklist (issue #154 §3.2): the delegation
-- blocklist a CHILD's registry must apply. AGENT_START is ALWAYS
-- present-but-rejecting in a child registry — the gate (its authorize)
-- is the enforcement, returning the dedicated leaf/kill-switch messages
-- (§3.2 item 6) instead of unknown-tool. So the blocklist drops only
-- AGENT_START; every other entry (def mutation, lifecycle control)
-- always applies — those stay parent/operator-only.
childBlocklist :: Maybe Text -> Bool -> Set.Set OpName
childBlocklist _ _ = Set.delete (OpName "AGENT_START") delegationBlocklist

-- | The effective role for a spawned child (issue #154 §3.1): the def's
-- role is AUTHORITATIVE; the per-task @role@ hint may only NARROW (an
-- orchestrator def downgraded to leaf). Any other task hint is ignored —
-- a leaf def can never be widened by task input. Returns @Nothing@ for
-- an unrole'd def (implicit leaf).
effectiveRole :: Maybe Text -> Maybe Text -> Maybe Text
effectiveRole defRole (Just "leaf") = case defRole of
  Just "orchestrator" -> Just "leaf"
  other               -> other
effectiveRole defRole _ = defRole

-- | Intersect a def's @tools@ allow-list with the set of opcodes the
-- harness's base child registry actually exposes ('AllowOnly' ⇒ keep only
-- members; 'AllowAll' passes through unchanged — the full base registry).
-- Unknown names silently drop (intersection semantics, not grants).
intersectAllowList :: AllowList OpName -> (OpName -> Bool) -> AllowList OpName
intersectAllowList AllowAll _         = AllowAll
intersectAllowList (AllowOnly xs) inBase = AllowOnly (Set.filter inBase xs)

-- | Apply a (role-aware) blocklist to a child's tool allow-list — W2's
-- second chokepoint: a def that explicitly lists @AGENT_START@ keeps it
-- only when the computed blocklist also omits it. Only narrows 'AllowOnly'
-- (set-difference with the blocklist); 'AllowAll' is returned unchanged
-- because the blocklist is enforced at registry-build time by omitting
-- blocklisted opcodes from the ops list (we can't enumerate the universe
-- of opcode names to form a complement here).
narrowAllowListWith :: Set.Set OpName -> AllowList OpName -> AllowList OpName
narrowAllowListWith _ AllowAll       = AllowAll
narrowAllowListWith bl (AllowOnly xs) = AllowOnly (Set.difference xs bl)

-- | Filter a list of opcodes to remove any whose name is in an explicit
-- (role-aware) blocklist. W2's generalized form: the wiring layer calls
-- this on its base ops list before passing to 'Seal.ISA.Registry.mkRegistry'
-- to build the child's narrowed registry. This is the primary blocklist
-- enforcement — it works regardless of whether the def's @adTools@ is
-- 'AllowAll' or 'AllowOnly'.
filterBlocklistedWith :: [opcode] -> Set.Set OpName -> (opcode -> OpName) -> [opcode]
filterBlocklistedWith ops bl getName =
  [ o | o <- ops, not (getName o `Set.member` bl) ]

-- | The per-channel deps the worker-builder closes over. The wiring layer
-- (Cli.hs, Channels.Loop.hs, Gateway.Send.hs) builds this from its own
-- per-turn closure and passes it to 'mkDelegateWorker'.
data DelegationWorkerDeps = DelegationWorkerDeps
  { dwdPaths        :: SealPaths
  , dwdParentSid    :: SessionId
    -- ^ The parent's session id — the child's transcript nests under it.
  , dwdParentLineage :: [SessionId]
    -- ^ The parent's FULL lineage, self first (threaded from
    -- @buildWorker@'s @parentLineage@ parameter in "Seal.Core.TurnEngine").
    -- The worker prepends each spawned child's own id and passes
    -- @childSid : dwdParentLineage@ to 'dwdChildRegistry' so the child's
    -- session ops get the whole chain baked in — no per-call meta reads,
    -- no directory scans on the guard path. Empty in test deps that
    -- don't exercise lineage.
  , dwdAppEnv       :: Env
    -- ^ The top-level app env (katip logging, config) — re-used for the
    -- child's 'runApp'.
  , dwdMkUIOEnv :: Maybe FilePath -> SessionId -> IO UIOEnv
    -- ^ Construct the child's 'UIOEnv' (carrying the 'UntrustedIO'
    -- capability handle + Git 'CloneDeps') from an optional anchor
    -- workdir + the child's session id. When the anchor is 'Just path'
    -- (WU-4: the parent's workdir, @ctIsolateWorkdir = False@), the
    -- child reuses that workdir so repo clones and plan files are
    -- visible without re-cloning. When 'Nothing' (WU-4:
    -- @ctIsolateWorkdir = True@), the child gets a fresh empty workdir
    -- at @cache/workdirs/<child-session>@. The wiring layer resolves
    -- the security config into the env. Called at child-start time
    -- (after the child's sid is minted).
  , dwdParentWorkdir :: Maybe FilePath
    -- ^ The parent's workdir (WU-4). 'Just' the parent's
    -- @sessionWorkdir paths parentSid@ in production wiring; 'Nothing'
    -- in tests that don't exercise anchoring. Used by
    -- 'mkDelegateWorker' to compute the anchor: when the task's
    -- 'ctIsolateWorkdir' is 'False', the child inherits this workdir;
    -- when 'True', the child is isolated (anchor = 'Nothing').
  , dwdAutonomy     :: AutonomyLevel
  , dwdApprovals    :: ApprovalCache
  , dwdOnDemand     :: Bool
  , dwdVccCompaction :: Maybe VccConfig
  , dwdParentDepth  :: Int
    -- ^ The parent's delegation depth; the child's depth is this + 1.
  , dwdResolveProvider
      :: AgentDef
      -> IO (Either Text (SomeProvider, ModelId, ChildProviderInfo))
    -- ^ Resolve the child's provider+model from the def, applying any
    -- delegation.provider/model/base_url override (the wiring layer reads
    -- the override from the RuntimeConfig and threads it here). Also returns
    -- the resolved IDENTITY (label, model, non-secret endpoint host) so the
    -- completion notification can name what actually ran (#371) — without a
    -- second resolution that could disagree with this one.
  , dwdResolveProviderOverride
      :: Maybe (AgentDef -> IO (Either Text (SomeProvider, ModelId, ChildProviderInfo)))
    -- ^ Test seam (issue #154): when 'Just', REPLACES 'dwdResolveProvider'
    -- for every child spawn. 'Nothing' in production. Gateway API
    -- integration tests inject a resolver returning the harness's
    -- 'ScriptProvider' so child turns pop the same scripted queue as the
    -- parent turn (no real provider call). Mirrors the 'tdMkWorker' seam
    -- pattern ('Nothing' = production behavior).
  , dwdUnionDefBackend :: AgentDefBackend
    -- ^ The per-turn workdir ⊕ user union agent-def backend (the SAME
    -- one the parent session's turn assembled). The nested wiring (§3.2)
    -- resolves grandchildren against it so repo-shipped orchestrators can
    -- spawn repo-shipped specialists. In mode=remote this reuses the
    -- parent's cachedWorkdirScan result — no new control-plane FS reads.
  , dwdChildRegistry
      :: [SessionId] -> AgentDef -> Int -> Maybe Text -> SessionId -> ChannelCaps -> IO Registry
    -- ^ Build the child's narrowed ISA registry. The first argument is
    -- the CHILD's full lineage (self first), computed by
    -- 'mkDelegateWorker' as @childSid : dwdParentLineage@ — the
    -- registry bakes it into the child's session ops so the
    -- self/ancestor read guards never need a per-call lookup. W2
    -- signature (was @AgentDef -> SessionId -> ChannelCaps@): gains the
    -- CHILD's own delegation depth ('dwdParentDepth' + 1) and the
    -- child's effective role, both computed by 'mkDelegateWorker'. The
    -- wiring layer is responsible for applying the role-aware blocklist
    -- ('childBlocklist') to the ops list AND the def's @adTools@
    -- allow-list ('narrowAllowListWith' / 'intersectAllowList') and
    -- constructing the registry — including, for orchestrator children,
    -- the role-conditioned nested @AGENT_START@. The caps + sid are
    -- passed in so the registry can close over them (ASK_HUMAN etc.).
  , dwdChildSystemPrompt :: AgentDef -> ChildTask -> IO (Maybe Text)
    -- ^ Build the child's system prompt from the def's @adSystem@ + the
    -- task's @ctContext@. Runs in 'IO' so the wiring layer can load the
    -- auto-injected skill (default @seal-usage@) from the skill backend and
    -- append it. 'Nothing' means no system prompt.
  , dwdOnEntry :: SessionId -> IO ()
    -- ^ The on-entry hook for the child's transcript (live broadcast),
    -- receiving the CHILD's own session id. @\\_ -> pure ()@ for the
    -- CLI; the turn engine's entry broadcast for web/channels.
  , dwdChannel :: Text
    -- ^ The parent session's channel label (e.g. @\"telegram\"@, @\"web\"@,
    -- @\"cli\"@), inherited by the child so the child's request entries are
    -- attributed to the same channel the parent turn ran on. Stamped into
    -- the child's 'aeChannel' so 'runTurn' attributes the child's user
    -- messages (the task goals) to the originating channel.
  , dwdAbortFlag :: SessionId -> IO AbortFlag
    -- ^ Construct the child's abort flag from the child's session id
    -- (looked up from the 'Seal.Tools.Exec.Abort.SessionAbortRegistry').
    -- The child's abort is independent of the parent's in v1 (a parent
    -- abort doesn't auto-abort the child, and vice versa).
  , dwdRepeatTrack :: SessionId -> IO RepeatTrack
    -- ^ Construct the child's no-progress repeat window from the child's
    -- session id (looked up from the process-lifetime
    -- 'Seal.ISA.RepeatDetect.SessionRepeatRegistry'; session-read hardening
    -- WU4). Mirrors 'dwdAbortFlag': the wiring layer passes the partially
    -- applied 'Seal.ISA.RepeatDetect.lookupOrCreateRepeatTrack' and the
    -- worker resolves it with the minted child sid at spawn time, so the
    -- child's window is independent of the parent's and survives across
    -- the child's turns.
  , dwdToolTimeout :: ToolTimeoutConfig
    -- ^ The per-call timeout/retry config, inherited from the parent
    -- (loaded once from @config.toml@ @[tool_timeout]@ at startup).
  , dwdStreamTimeout :: StreamTimeoutConfig
  , dwdOutputTransform :: TransformConfig
    -- ^ The operator's @[tool_output]@ transform, applied to the child's
    -- own tool-output logs.
    -- ^ The provider-stream watchdog windows for the child's loop:
    -- idle stall detection + total-cap backstop (loaded from
    -- @config.toml@ @[stream_timeout]@ — same resolution as the
    -- parent's, so children inherit the operator's windows).
  , dwdTopLevel :: !Bool
    -- ^ When 'True', the worker creates a **top-level** session (used by
    -- @AGENT_MANAGE action=handoff@) instead of a child session nested
    -- under the parent's @agents\/@ directory. The session directory
    -- becomes @sessions\/\<sid\>@ (visible to @SESSION_LIST@), the
    -- metadata has @smParent = Nothing@, the lineage is @[sid]@ only,
    -- and the delegation depth is 0.
  , dwdMaxTurns :: Int
    -- ^ The child's per-run iteration budget, resolved from @config.toml@
    -- @max_turns@ exactly as a top-level session's is
    -- (@Seal.Config.File.maxTurnsConfig@; absent ⇒ 200).
    --
    -- Threaded rather than read here: 'Env' carries no config (only a log
    -- level and a logger), and re-reading the file inside the worker would
    -- give the child a different config from the parent's turn. Before this
    -- field existed the worker hard-coded 90, so every delegated session died
    -- at 90 turns no matter what the operator had configured.
  , dwdMaxModelRetries :: Int
    -- ^ How many times the child's loop retries a failed model call before
    -- the turn gives up (@max_model_retries@; absent ⇒ 3) — the same
    -- resolution the parent turn uses.
  , dwdRetryBaseDelayMs :: Int
    -- ^ The child's first-retry delay in milliseconds
    -- (@model_retry_base_delay_ms@; absent ⇒ 1000), doubling per attempt.
    -- Same resolution as the parent turn's.
  , dwdRunStarted :: SessionId -> IO (Bool -> IO ())
    -- ^ Called when a top-level session's run starts (its meta is saved, its
    -- checkout and turn follow): shows the session as working. The returned
    -- action is called once the run ended, however it ended, with whether
    -- it completed without crashing. Not called for nested children.
  }

-- | The child's prompt capability: children cannot prompt the human —
-- prompting would deadlock the parent. A gate prompt returns the
-- no-prompt sentinel, which the loop maps to an immediate truthful
-- \"denied by policy\" (never a fabricated human rejection); an ASK_HUMAN
-- prompt returns no reply (today's behavior).
childCcPrompt :: AskPrompt -> IO Text
childCcPrompt ap = case apKind ap of
  AkGate -> pure noPromptReply
  AkAskHuman -> pure ""

-- | Build the 'AgentWorkerBuilder' the AGENT_START opcode closes over. This
-- is the shared delegation worker: open the child transcript, build the
-- child env, run 'runTurn' with the goal as the first user message, capture
-- the final text response as the summary, and report the outcome.
--
-- The summary is captured via a 'ChannelCaps' whose 'ccSend' writes to an
-- IORef; 'runTurn' calls 'ccSend' with the final text response, so we read
-- the IORef after the run. The child's @ccPrompt@ is a no-op (children don't
-- prompt the human — that would deadlock the parent).
mkDelegateWorker :: DelegationWorkerDeps -> AgentWorkerBuilder
mkDelegateWorker deps agentDef childSid task hooks = do
  let topLevel = dwdTopLevel deps
      paths    = dwdPaths deps
      childDepth = if topLevel then 0 else dwdParentDepth deps + 1
  -- Resolve the directory to place this child in. A top-level session's own
  -- dir is the formula's job ('sessionDir' is right there). A nested child's
  -- dir must be derived from its PARENT's REAL directory: the old
  -- @agentSessionDir paths parentSid childSid@ formula is only correct when the
  -- parent is top-level, and for a nested parent it invents a phantom
  -- @state/sessions/<parent-sid>/@ that no session owns. Observed in session
  -- 20261213-194258-599: three explorers were placed under such a directory and
  -- abandoned when provider resolution failed.
  --
  -- The parent's dir always exists by now: 'writeChildMeta' wrote its
  -- @session.json@ before its turn ran, so 'locateSession' finds it.
  -- Resolve the PARENT's real directory once, then derive the child's from it.
  -- A top-level spawn's parent IS this session, which has no nesting, so the
  -- formula is correct there; for a nested parent we must ask the filesystem.
  mParentDir <-
    if topLevel
      then pure (Right (sessionDir paths (dwdParentSid deps)))
      else do
        loc <- locateSession paths (dwdParentSid deps)
        case loc of
          Located pdir -> pure (Right pdir)
          NotFound ->
            pure (Left ("agent start failed: cannot locate the parent session "
                         <> sessionIdText (dwdParentSid deps)
                         <> " — no directory for that id holds a session."
                         <> " The spawn cannot be placed, so it is not started."))
          LookupFailed e ->
            pure (Left ("agent start failed: looking up the parent session "
                         <> sessionIdText (dwdParentSid deps)
                         <> " failed: " <> e))
  case mParentDir of
    Left why -> do
      -- Report, do not throw: a thrown exception would bypass crError entirely
      -- and manufacture a fresh "unknown error", the very defect this change
      -- exists to end. Log against the PARENT's log — the child has no dir.
      appendSessionLog (Just (sessionLogPath paths (dwdParentSid deps))) "ERROR" why
      globalLogIO ErrorS (ls why)
      writeIORef (crhProvider hooks) (defNamedProvider agentDef)
      pure (ChildWorkerOutcome (Just why) CerError 0 0 (Just childSid))
    Right parentDir -> do
      let childDir = if topLevel
                       then sessionDir paths childSid
                       else parentDir </> "agents" </> T.unpack (sessionIdText childSid)
      createDirectoryIfMissing True childDir
      runChild childDir parentDir topLevel childDepth
  where
    -- The whole child run, given the directory it belongs in.
    runChild childDir parentDirForMeta isTopLvl depth = do
      -- Write the run record BEFORE the provider resolves. Everything the panel
      -- needs to show a row is known here, and the provider-resolution failure
      -- below returns without ever reaching the turn — which is exactly the case
      -- (a sub-agent that failed to start) a panel must still be able to show.
      writeSpawnRecord deps childDir agentDef task childSid depth
      let resolve = case dwdResolveProviderOverride deps of
            Just testResolve -> testResolve agentDef
            Nothing          -> dwdResolveProvider deps agentDef
      eProv <- resolve
      case eProv of
        Left err -> do
          -- Resolution failed. Report whatever identity IS known: a def-named
          -- provider is known even when its model never resolved, so a parent
          -- reading "agent start failed: ..." still learns which provider to fix
          -- (#371). Nothing at all when the failure predates any label.
          let partial = defNamedProvider agentDef
          writeIORef (crhProvider hooks) partial
          pure (ChildWorkerOutcome
                 (Just ("agent start failed: " <> err))
                 CerError 0 0 (Just childSid))
        Right (prov, model, identity) -> do
          -- The provider identity the child actually runs (#371), captured here
          -- because this is the only place it is known. Written to the hook IORef
          -- BEFORE the turn starts, so a child that dies mid-turn (or is killed by
          -- the timeout) still reports which provider killed it.
          writeIORef (crhProvider hooks) (Just identity)
          -- Rewrite the record's provider and model now that they are resolved:
          -- the def may name neither, and a provider can be chosen by delegation
          -- config rather than by the def. Read-modify-write so the activity the
          -- spawn record left behind is preserved.
          mExisting <- readAgentRecord childDir
          case mExisting of
            Just rec -> writeAgentRecord childDir rec
              { arProvider = Just (cpiLabel identity)
              , arModel = let ModelId m = model in if T.null m then Nothing else Just m
              }
            Nothing -> pure ()
          withIndexedTranscript childDir $ \childTHandle -> do
            -- Top-level (handoff): write the session's own meta and resolve the
            -- repo it carries (explicit @ctRepoUrl@ else the caller's).
            mRepo <- if isTopLvl
                       then writeHandoffMeta deps childSid agentDef (ctRepo task)
                                                (ctDescription task)
                       else writeChildMeta deps parentDirForMeta childSid (ctDescription task) >> pure Nothing
            -- WU-2: the terminal reason is structural. The catch handler
            -- records a crash reason here — never into summaryRef, which is
            -- reserved for genuine final answers (the pre-WU-2 conflation a
            -- textual marker taxonomy could never undo).
            terminalReasonRef <- newIORef (Nothing :: Maybe ChildExitReason)
            let started = if isTopLvl then dwdRunStarted deps childSid else pure (const (pure ()))
                ended finish exitCase = do
                  crashed <- isJust <$> readIORef terminalReasonRef
                  finish (not crashed && exitCase)
            generalRun started ended $ do
              summaryRef <- newIORef (Nothing :: Maybe Text)
              stopFanoutDoneRef <- newIORef False
              let capturingCaps = def
                    { ccSend = \t -> atomicModifyIORef' summaryRef (const (Just t, ()))
                    , ccStreaming    = False  -- children: capture final summary, no per-delta sends
                    , ccPrompt       = childCcPrompt
                    -- A child has nobody to ask: ccContextChoice keeps the
                    -- fail-closed 'def' (ChoiceNoPerson), and the refusal is
                    -- recorded in the CHILD's own transcript.
                    , ccContextNotice = recordSessionNoticeEntry childTHandle
                    }
              -- The child's full lineage, self first: the child's own id
              -- prepended to the parent's baked chain. Passed into the
              -- registry seam so the child's session ops get the whole chain.
              -- For top-level (handoff): lineage is just [childSid] — no parent chain.
              let childLineage = if isTopLvl
                                   then [childSid]
                                   else childSid : dwdParentLineage deps
              childReg <- dwdChildRegistry deps childLineage agentDef depth
                                            (effectiveRole (adRole agentDef) (ctRole task))
                                            childSid capturingCaps
              let anchor = if ctIsolateWorkdir task then Nothing else dwdParentWorkdir deps
              childUioEnv <- dwdMkUIOEnv deps anchor childSid
              childSystem <- dwdChildSystemPrompt deps agentDef task
              childAbortFlag <- dwdAbortFlag deps childSid
              childRepeatTrack <- dwdRepeatTrack deps childSid
              -- Handoff: materialize the session's repo in its OWN workdir (the
              -- task set @ctIsolateWorkdir@, so @dwdMkUIOEnv@ above built a fresh
              -- per-session workdir) through the audited SETUP_REPO opcode — the
              -- same op the gateway's setup-repo endpoint and @/new -r@ dispatch.
              -- It gets the same arguments the creating session used (url +
              -- branch). Runs BEFORE the first turn so the goal sees a checkout.
              case mRepo of
                Nothing -> pure ()
                Just repo -> do
                  cloneDeps <- runUIOWithEnv childUioEnv uioCdCloneDeps
                  runApp (dwdAppEnv deps) $
                    dispatchHandoffRepo childTHandle
                      (handoffRepoRegistry cloneDeps (dwdAutonomy deps)
                         (rtSelectable (uieMachines childUioEnv)))
                      childUioEnv (dwdToolTimeout deps) childAbortFlag
                      repo (Just (dwdChannel deps))
              -- Capture the final answer via 'aeOnStop': the loop's
              -- final-answer path calls 'notifyStop' (the replyFanout hook)
              -- rather than 'ccSend' — the double-delivery fix. The
              -- summaryRef-capture hooks BOTH, taking the last write.
              let childEnvOnStop = Just (\t -> atomicModifyIORef' summaryRef (const (Just t, ())))
              let env = AgentEnv
                    { aeProvider   = prov
                    , aeProviderLabel = providerLabel agentDef
                    , aeModel      = model
                    , aeSystem     = childSystem
                    , aeRegistry   = childReg
                    , aeTranscript = childTHandle
                    , aeBackend    = localBackend
                    , aeUIOEnv     = childUioEnv
                    , aeCaps       = capturingCaps
                    , aeSession    = childSid
                    , aeMaxTurns   = dwdMaxTurns deps
                    , aeChannel    = dwdChannel deps
                    , aeMessageSource = Nothing
                    , aeAutonomy   = dwdAutonomy deps
                    , aeApprovals  = dwdApprovals deps
                    , aeDebugRequestsPath = Nothing
                        , aeDebugResponsePath = Nothing
                        , aeMaxModelRetries = dwdMaxModelRetries deps
                        , aeRetryBaseDelayMs = dwdRetryBaseDelayMs deps
                    , aeOnEntry    = dwdOnEntry deps childSid
                    , aeOnUserMessage = Nothing
                    , aeOnStop     = childEnvOnStop
                    , aeStopFanoutDone = stopFanoutDoneRef
                    -- A child's tool calls are not streamed anywhere, but they
                    -- are the only source for "what this agent is doing now".
                    -- Record them in the child's own run record, on a change of
                    -- tool, so a panel row can say it. The hook fires before
                    -- confirmation and repeat-blocking, so a blocked call can
                    -- briefly show as current — acceptable for a progress line,
                    -- and it stops being shown the moment the child settles.
                    , aeOnToolCall = \name input ->
                        updateActivity deps childDir agentDef childSid (toolActivity name input)
                    , aeOnTextDelta = Nothing
                    , aeOnDemandSchemas = dwdOnDemand deps
                    , aeVccCompaction = dwdVccCompaction deps
                    -- #398: this was 'Nothing', so 'appendSessionLog' was a
                    -- no-op and NO child session ever wrote a seal.log at any
                    -- depth. A child that died of a provider error left no
                    -- operator-visible record, on disk or anywhere. The child
                    -- directory exists (created before the turn), so its own
                    -- log is the right home.
                    -- #398: this was 'Nothing', so 'appendSessionLog' was a
                    -- no-op and NO child session ever wrote a seal.log at any
                    -- depth. A child that died of a provider error left no
                    -- operator-visible record, on disk or anywhere. The child
                    -- directory exists (created before the turn), so its own
                    -- log is the right home.
                    , aeLogPath    = Just (childDir </> "seal.log")
                     , aeAbortFlag  = childAbortFlag
                     , aeRepeatTrack = childRepeatTrack
                     , aeOutputLogDir = Just (OutputLogDir (childDir </> "tool-output"))
                    , aeOutputTransform = dwdOutputTransform deps
                    , aeToolTimeout = dwdToolTimeout deps
                    , aeStreamTimeout = dwdStreamTimeout deps
                    }
              catchChildSync (runApp (dwdAppEnv deps) (runTurn env (ctGoal task))) $ \e -> do
                writeIORef terminalReasonRef (Just CerError)
                reportChildFailure childTHandle childDir childSid e
              summary <- readIORef summaryRef
              fanoutDone <- readIORef stopFanoutDoneRef
              terminalReason <- readIORef terminalReasonRef
              let exitReason = resolveExitReason summary fanoutDone terminalReason
              -- Token counts: the child's per-turn usage is recorded in the
              -- transcript entries; we don't aggregate them here (would require
              -- reading entries.jsonl). Report 0 for now — a follow-up can sum
              -- the child's EKResponse entries.
              pure (ChildWorkerOutcome summary exitReason 0 0 (Just childSid))
    -- The end is told on every way out, an async kill included.
    generalRun :: IO f -> (f -> Bool -> IO ()) -> IO r -> IO r
    generalRun started ended act = mask $ \restore -> do
      finish <- started
      r <- restore act `onException` ended finish False
      ended finish True
      pure r
    providerLabel d = if T.null (adProvider d) then "ollama" else adProvider d

-- | The structural exit reason. A crash reason recorded by the catch
-- handler always wins (it cannot co-occur with a genuine final answer).
-- Absent a crash, the fan-out having fired is the completion signal, except
-- for a stopped reply (its text ends with the abort marker), which fans out
-- too. Non-completion returns still carry the
-- loop's outcome text in the summary; classify it with 'childStopKind'.
-- Anything else (loop returned with neither a fan-out nor a marker —
-- e.g. a turn budget of zero) keeps the historical residual reason.
resolveExitReason
  :: Maybe Text          -- ^ the captured summary, if any
  -> Bool               -- ^ aeStopFanoutDone: the final-answer fan-out fired
  -> Maybe ChildExitReason -- ^ a crash reason recorded by the catch handler
  -> ChildExitReason
resolveExitReason summary fanoutDone terminalReason = fromMaybe fallback classified
  where
    fallback = CerMaxIterations
    kindToReason = \case
      CskMaxTurns       -> CerMaxIterations
      CskProviderError  -> CerError
      CskRetryExhausted -> CerError
      CskTruncation     -> CerError
      CskAbort          -> CerInterrupted
    classified = case (terminalReason, fanoutDone) of
      (Just reason, _) -> Just reason
      -- A stopped reply also fans out (its partial text), so the abort
      -- marker is checked before the fan-out counts as completion.
      (Nothing, True)
        | (childStopKind <$> summary) == Just (Just CskAbort) -> Just CerInterrupted
        | otherwise -> Just CerCompleted
      (Nothing, False)  -> case summary of
        Just s -> case childStopKind s of
          Just kind -> Just (kindToReason kind)
          Nothing  -> Nothing
        Nothing -> Nothing

-- | Write a minimal 'SessionMeta' for a spawned child session into its
-- child dir (@\<parent\>\/agents\/\<child\>\/session.json@): the child's
-- own id, the parent's provider/model (the audit trail records what the
-- parent session ran on), channel @"agent"@, and 'smParent' = the
-- spawning parent. Unreadable parent meta falls back to @\"unknown\"@.
-- Idempotent — overwrites harmlessly. The child meta never appears in
-- 'Seal.Session.Store.listSessions' (which scans only top-level dirs).
-- 'smDescription' is the caller's one-line name for the session
-- ('ctDescription'), so a handoff session is titled by the work it does
-- rather than by its agent's name.
writeChildMeta :: DelegationWorkerDeps -> FilePath -> SessionId -> Maybe Text -> IO ()
writeChildMeta deps parentDir childSid mDescription = do
  mParent <- loadParentMeta deps
  now <- getCurrentTime
  let (provider, model) = case mParent of
        Just pm -> (smProvider pm, smModel pm)
        Nothing -> ("unknown", "unknown")
  saveChildSessionMeta (dwdPaths deps) parentDir childSid SessionMeta
    { smId = childSid
    , smProvider = provider
    , smModel = model
    , smChannel = "agent"
    , smParent = Just (dwdParentSid deps)
    , smAgent = Nothing
    , smSystemOverride = Nothing
    , smAgentName = Nothing
    , smDescription = mDescription
    , smSealFrontMatter = True
    , smRepoUrl = Nothing
    ,smMachine    = Nothing
    , smRepoBranch = Nothing
    , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
    , smCreatedAt = now
    , smLastActive = now
    }

-- | Load the calling session's 'SessionMeta' through the shared leaf reader
-- ("Seal.Session.Meta"), if readable.
loadParentMeta :: DelegationWorkerDeps -> IO (Maybe SessionMeta)
loadParentMeta deps = readSessionMeta (dwdPaths deps) (dwdParentSid deps)

-- | The repo checkout a handoff session carries, from the caller's optional
-- overrides and the calling session's own record. Pure, and used by BOTH the
-- opcode (to name it in the result text) and the worker (to write the meta
-- and dispatch the clone) -- one rule, applied twice, so the two never
-- disagree.
--
-- * With no explicit repo, the caller's 'smRepoUrl' *and* 'smRepoBranch' are
--   inherited: the handoff session gets the same repo and the same branch as
--   the session that handed off.
-- * An explicit branch overrides the inherited one (same repo, different
--   branch).
-- * An explicit repo stands alone: its branch is whatever the caller passed
--   (or the remote default). A branch belonging to a different repo is never
--   carried across.
-- * A blank value on either side counts as absent; an inherited branch that
--   no longer validates (a hand-edited @session.json@) is dropped rather
--   than failing the handoff.
handoffRepo :: Maybe Text -> Maybe Text -> Maybe SessionMeta -> Maybe RepoSpec
handoffRepo explicitUrl explicitBranch mParent = case nonBlank explicitUrl of
  Just url -> Just (RepoSpec url (validBranch (nonBlank explicitBranch)))
  Nothing  -> do
    url <- mParent >>= nonBlank . smRepoUrl
    let inherited = mParent >>= validBranch . smRepoBranch
        branch = validBranch (nonBlank explicitBranch)
    pure (RepoSpec url (pick branch inherited))
  where
    nonBlank :: Maybe Text -> Maybe Text
    nonBlank Nothing  = Nothing
    nonBlank (Just t)
      | T.null (T.strip t) = Nothing
      | otherwise          = Just (T.strip t)
    -- A branch is only carried when it still parses as one.
    validBranch :: Maybe Text -> Maybe Text
    validBranch Nothing  = Nothing
    validBranch (Just b) = case mkBranchName b of
      Right bn -> Just (branchNameText bn)
      Left _   -> Nothing
    pick (Just x) _ = Just x
    pick Nothing y  = y

-- | Where a handoff session runs, recorded when it is made so it never
-- follows a later change of the default: the calling session's machine (that
-- is where its work is), else the default as it is now (@mDefault@).
handoffMachine :: Maybe SessionMeta -> Maybe MachineName -> Maybe MachineName
handoffMachine mParent mDefault = (mParent >>= smMachine) <|> mDefault

-- | The registry the handoff session's pre-turn repo checkout dispatches
-- through: exactly one opcode, the real 'SETUP_REPO', with the child's own
-- 'CloneDeps' and the caller's autonomy level.
--
-- Deliberately NOT the session's own (def-narrowed) registry: a definition's
-- @tools@ allow-list is intersected into that one, so a def that does not
-- list 'SETUP_REPO' would silently skip the checkout. Only that allow-list
-- is bypassed — no blocklist control is skipped ('SETUP_REPO' is not in
-- 'delegationBlocklist').
--
-- The selectable set comes from the child's own 'UIOEnv', not a default: the
-- schema the model sees must name the machines that session can actually reach.
handoffRepoRegistry :: CloneDeps -> AutonomyLevel -> [Selectable] -> Registry
handoffRepoRegistry cloneDeps autonomy selectable =
  mkRegistry [setupRepoOp cloneDeps autonomy selectable]

-- | Dispatch 'SETUP_REPO' into the handoff session's transcript and record
-- its result for the user (the clone / no-op / conflict / failure text),
-- exactly as the gateway's @POST /api/sessions/:id/setup-repo@ endpoint and
-- @/new -r@ do. ACK-before-execute: 'dispatch' durably records the
-- invocation before the clone runs. A dispatch failure is logged; a clone
-- failure is recorded in the transcript. Neither aborts the session — the
-- goal may not need the files.
dispatchHandoffRepo
  :: IndexedTranscriptHandle -> Registry -> UIOEnv -> ToolTimeoutConfig
  -> AbortFlag -> RepoSpec -> Maybe Text -> App ()
dispatchHandoffRepo h reg uioEnv toolTimeout abortFlag repo mChannel = do
  -- Same argument shape the creating session used: @{url, branch?}@. The
  -- branch key is omitted (never null) when there is none, so the opcode
  -- asks for the remote's default branch.
  let input = object
        ([ "url" .= rsUrl repo ]
         <> maybe [] (\b -> ["branch" .= b]) (rsBranch repo))
  res <- dispatch reg h localBackend uioEnv toolTimeout abortFlag Nothing
                    (OpName "SETUP_REPO") input
  case res of
    Left dErr ->
      liftIO (globalLogIO WarningS
               (ls ("[handoff] SETUP_REPO dispatch failed for " <> rsUrl repo
                    <> ": " <> T.pack (show dErr))))
    Right opRes ->
      liftIO (recordSetupRepoResult h (OpName "SETUP_REPO") input opRes mChannel)

-- | Write a 'SessionMeta' for a top-level handoff session into its
-- top-level dir (@sessions\/\<sid\>\/session.json@): the session's own id,
-- the originating session's provider/model (for audit trail), channel
-- @"agent"@, 'smParent' = 'Nothing' (top-level — no parent), the def the
-- session runs (so a resume keeps its agent), and the repo it carries
-- (the task's @ctRepo@ when the opcode resolved one — the caller's explicit
-- values, else the calling session's own repo *and* branch; see
-- 'handoffRepo', which is idempotent and also covers a worker invoked with
-- no task repo at all). The handoff session IS visible to
-- 'Seal.Session.Store.listSessions' (it's a top-level dir, not nested under
-- @agents\/@). Returns the effective checkout, which the caller dispatches.
--
-- The session's title is the caller's one-line name for the work
-- ('ctDescription'), falling back to 'Nothing' — the previous behaviour, where
-- the sidebar and the chat header name the session after its agent. The caller
-- is the only party that knows what the session is for, which is why the name
-- is an input rather than a config default: a single global default would give
-- every handoff session the same title.
writeHandoffMeta
  :: DelegationWorkerDeps -> SessionId -> AgentDef -> Maybe RepoSpec -> Maybe Text
  -> IO (Maybe RepoSpec)
writeHandoffMeta deps childSid agentDef taskRepo mDescription = do
  mParent <- loadParentMeta deps
  now <- getCurrentTime
  let (provider, model) = case mParent of
        Just pm -> (smProvider pm, smModel pm)
        Nothing -> ("unknown", "unknown")
      repo = handoffRepo (rsUrl <$> taskRepo) (taskRepo >>= rsBranch) mParent
      agentName = let n = T.strip (adName agentDef)
                  in if T.null n then Nothing else Just n
  -- The default is read only when the caller recorded no machine.
  mDefault <- case mParent >>= smMachine of
    Just _  -> pure Nothing
    Nothing -> defaultMachineNow (dwdPaths deps)
  saveSessionMeta (dwdPaths deps) SessionMeta
    { smId = childSid
    , smProvider = provider
    , smModel = model
    , smChannel = "agent"
    , smParent = Nothing
    , smAgent = Just (adId agentDef)
    , smSystemOverride = Nothing
    , smAgentName = agentName
    , smDescription = mDescription
    , smSealFrontMatter = True
    , smRepoUrl = rsUrl <$> repo
    , smMachine = handoffMachine mParent mDefault
    , smRepoBranch = repo >>= rsBranch
    , smBranchedFrom = Nothing
    -- The handoff names the agent this session runs; a repository it
    -- clones must not replace it.
    , smAgentChosen = True
    , smModelChosen = True
    , smCreatedAt = now
    , smLastActive = now
    }
  pure repo

-- | Record a crashed child worker's failure on its own transcript and log.
--
-- Deliberately minimal: the child has no 'TurnDeps' here, so this writes the
-- durable entry and the operator-log line itself rather than going through
-- 'Seal.Core.TurnEngine.reportTurnFailure'. Every step is best-effort --
-- reporting a failure must never take the worker down with it.
reportChildFailure
  :: IndexedTranscriptHandle -> FilePath -> SessionId -> SomeException -> IO ()
reportChildFailure childHandle childDir childSid e = do
  -- A real correlation id, so the transcript entry and the log line can be
  -- tied to each other. #398: this was the literal "<worker>", which named
  -- nothing and made a crash uncorrelatable. 'mkCorrelationId' is the
  -- established helper (Seal.Logging.Exceptions).
  corr <- mkCorrelationId
  let failure = classify Nothing e corr
  (do now <- getCurrentTime
      hid <- newHarnessId
      prior <- itwReadConversation childHandle
      let entry = EntryRecord
            { erId = harnessIdToText hid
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
                , ("failure", toJSON failure) ]
            }
      itwRecordAndAck childHandle
        (IndexedTranscriptWrite (prior <> [renderForModel failure]) entry))
    `catch` \(_ :: SomeException) -> pure ()
  -- #398: children had aeLogPath = Nothing, so appendSessionLog was a no-op
  -- and a crashed child left no operator-visible record anywhere. Log to the
  -- child's own directory, which the worker created before the turn.
  appendSessionLog (Just (childDir </> "seal.log"))
    "ERROR" (renderForLog failure <> "; child=" <> sessionIdText childSid)


-- ---------------------------------------------------------------------------
-- Child provider resolution (issues #371 and #374)
-- ---------------------------------------------------------------------------

-- | The provider identity a def declares itself, if any. Used to report
-- partial knowledge when resolution fails: a def that names its provider is
-- still an honest thing to tell the parent, even if the model never resolved.
defNamedProvider :: AgentDef -> Maybe ChildProviderInfo
defNamedProvider agentDef
  | T.null label = Nothing
  | otherwise    = Just (ChildProviderInfo label Nothing Nothing)
  where
    label = T.strip (adProvider agentDef)

-- | Resolve a child's provider label + model, or explain why it cannot.
--
-- Replaces the old @fallbackMeta@ (issue #374), which supplied the hardcoded
-- pair @provider = \"ollama\"@ / @model = \"glm-5.2:cloud\"@ whenever the
-- parent's @session.json@ could not be read. That guess was invisible: a child
-- would run a provider the operator never configured, with no error, no log
-- line, and nothing in the notification saying so. Precedence is now explicit:
--
--   1. the def's own @provider@ / @model@ (a def may set either independently);
--   2. the parent session meta field;
--   3. the operator's CONFIG default (@[providers.<label>] default_model@,
--      then @default_model@, then the implementation's default for that
--      provider) — a configured choice, not one baked into the source tree.
--
-- When the parent meta is UNREADABLE and the def does not fully specify
-- provider AND model, resolution FAILS with an error naming the exact file.
-- A spawn that cannot know its lineage's provider must not guess: the guess is
-- how children ended up attempting @glm-5.2:cloud@ on someone else's box.
--
-- The @FilePath@ is the parent's @session.json@ path, passed in (rather than
-- recomputed here) so the error can name the file the operator should inspect
-- and so tests can inject an arbitrary path.
resolveChildProvider
  :: RuntimeConfig
     -- ^ The operator's config — the last-resort default source.
  -> FilePath
     -- ^ The parent session meta path, for the failure message.
  -> Maybe SessionMeta
     -- ^ The parent's session meta, when it could be read.
  -> AgentDef
  -> Either Text (Text, ModelId)
resolveChildProvider cfg metaPath mParentMeta agentDef = do
  provider <- case providerCandidates of
    (v : _) -> Right v
    []      -> Left (missingMeta "provider"
                     <> noProviderDefaultSuffix)
  model <- case modelCandidates provider of
    (v : _) -> Right (ModelId v)
    []      -> Left (missingMeta "model"
                     <> noModelDefaultSuffix)
  pure (provider, model)
  where
    defProvider = T.strip (adProvider agentDef)
    defModel = let ModelId m = adModel agentDef in T.strip m

    metaProvider = maybe "" (T.strip . smProvider) mParentMeta
    metaModel    = maybe "" (T.strip . smModel) mParentMeta

    -- Ordered, blank-dropped candidates: "absent" and "explicitly blank" are
    -- the same thing here (a def with no override).
    -- Issue #374: when the parent meta is UNREADABLE (not merely blank), a
    -- config default must not be used to paper over it. The def's own provider
    -- is a deliberate choice and stands; otherwise the spawn fails and names
    -- the file. Otherwise a corrupt session.json would silently route the
    -- child to a provider its lineage never had — the exact masking that made
    -- the old hardcoded fallback so hard to diagnose.
    providerCandidates
      | Nothing <- mParentMeta = nonEmpty [ defProvider ]
      | otherwise              = nonEmpty
          [ defProvider
          , metaProvider
          , maybe "" T.strip (rcDefaultProvider cfg)
          ]

    -- The model's config layer needs a provider label to look up
    -- @[providers.<label>] default_model@; when there is none the remaining
    -- layers still stand on their own.
    modelCandidates provider
      | Nothing <- mParentMeta = nonEmpty [ defModel ]
      | otherwise              = nonEmpty
          [ defModel
          , metaModel
          , maybe "" T.strip (providerDefaultModel cfg provider)
          , maybe "" T.strip (rcDefaultModel cfg)
          , let ModelId m = resolveDefaultModelForName cfg provider in m
          ]

    -- The failure names the file when the meta is the thing that is missing
    -- (which is the diagnosable I/O problem the old fallback hid), and names
    -- the config otherwise.
    missingMeta what
      | Nothing <- mParentMeta =
          "cannot resolve child provider: parent session meta unreadable ("
            <> T.pack metaPath <> ") and the agent def specifies no " <> what
            <> ". Fix the file, or set " <> what <> " on the def."
      | otherwise =
          "cannot resolve child provider: no " <> what <> " on the agent def,"
            <> " the parent session meta (" <> T.pack metaPath <> "),"

    -- When the meta itself is unreadable, "and no default is configured" is
    -- noise: the actionable cause is the file, and the message already says so.
    noProviderDefaultSuffix
      | Nothing <- mParentMeta = ""
      | otherwise = " and no default_provider is configured."
    noModelDefaultSuffix
      | Nothing <- mParentMeta = ""
      | otherwise = " and no default_model is configured."

    nonEmpty = filter (not . T.null)

-- ---------------------------------------------------------------------------
-- The child's durable run record
-- ---------------------------------------------------------------------------

-- | Write the spawn-time record: who the agent is, which session started it,
-- and that it is running. Written before the provider resolves, because a
-- child whose provider never resolves must still appear (it is the failure a
-- person most wants to see).
writeSpawnRecord
  :: DelegationWorkerDeps -> FilePath -> AgentDef -> ChildTask -> SessionId -> Int
  -> IO ()
writeSpawnRecord deps childDir agentDef task childSid depth = do
  now <- getCurrentTime
  let mLabel = defNamedProvider agentDef
  writeAgentRecord childDir AgentRecord
    { arAgent         = agentDefIdText (adId agentDef)
    , arParentSession = dwdParentSid deps
    , arChildSession  = childSid
    , arProvider      = cpiLabel <$> mLabel
    , arModel         = modelOf agentDef
    , arDepth         = depth
    , arStartedAt     = now
    , arEndedAt       = Nothing
    , arState         = AgentRunning
    , arCause         = Nothing
    , arActivity      = Nothing
    -- The goal and its context, so "Send again" can start a new run of this
    -- agent with the SAME goal. Written at spawn because this is the only
    -- place and moment they are known.
    , arGoal          = nonEmpty (ctGoal task)
    , arContext       = ctContext task >>= nonEmpty
    , arNotify        = Just (ctNotify task)
    }
  where
    modelOf d = let ModelId m = adModel d in if T.null m then Nothing else Just m
    nonEmpty t = if T.null (T.strip t) then Nothing else Just t

-- | Record what the child is doing now, keeping every other field. Writes only
-- when the (tool, input) pair actually changed, so a long tool-heavy turn costs
-- one small write per distinct tool rather than one per call.
updateActivity :: DelegationWorkerDeps -> FilePath -> AgentDef -> SessionId -> Activity -> IO ()
updateActivity _deps childDir _agentDef _childSid activity = do
  mRec <- readAgentRecord childDir
  case mRec of
    Just rec
      | arState rec == AgentRunning
      , arActivity rec /= Just activity ->
          writeAgentRecord childDir rec { arActivity = Just activity }
    _ -> pure ()

-- | One line naming what a tool call is doing: the opcode, then its most
-- telling input field, clipped. Deliberately the same shape the parent's
-- "running now" line uses, but this is a separate implementation on the
-- server side — it is not required to match the client's.
toolActivity :: OpName -> Value -> Activity
toolActivity (OpName name) input =
  Activity { aTool = name, aLine = clipLine (tellingInput input) }
  where
    clipLine t =
      let flat = T.unwords (T.words t)
      in if T.length flat > 100 then T.take 99 flat <> "…" else flat

-- | The input field that says most about what a tool did. Mirrors the field
-- order the transcript's own summary uses.
tellingInput :: Value -> Text
tellingInput (Object o) =
  fromMaybe "" $ listToMaybe
    [ t
    | k <- ["command", "cmd", "binary", "file_path", "path", "pattern"
           , "query", "url", "question", "action", "name", "id"]
    , Just (String t) <- [KeyMap.lookup (Key.fromText k) o]
    , not (T.null t)
    ]
tellingInput _ = ""

