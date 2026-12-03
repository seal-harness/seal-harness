{-# LANGUAGE OverloadedStrings #-}
-- | The in-process agent runtime registry. Tracks live subagent instances
-- spawned by AGENT_START so the parent (or operator) can list them, read
-- status, and interrupt by id.
--
-- The registry is keyed by 'SubagentId' (def-id + random suffix), so multiple
-- concurrent children of the same def don't collide. Each 'AgentInstance'
-- binds a 'SubagentId' to its def id, fresh 'SessionId', status, the forked
-- worker's 'ThreadId' (for interrupt), and the parent's delegation depth.
--
-- Scope: in-process instances only — no tmux/harness integration (that is
-- the separate Phase 3 Harnesses group, a different concern). Lifecycle ops
-- (@AGENT_INSTANCES@ / @AGENT_START@ / @AGENT_STATUS@ / @AGENT_STOP@ /
-- @AGENT_INTERRUPT@) are Trusted (not Audited) because running an instance is
-- harness-internal, not an evolutionary mutation.
--
-- 'startAgent' takes the worker action @IO ()@ as a parameter so the
-- registry is testable without dragging in 'Seal.Agent.Loop.runTurn' /
-- 'Seal.Types.Env'. The 'Seal.ISA.Ops.Agent' opcode builds the worker from a
-- fresh 'AgentEnv' over a def's provider/model/system/tools and passes it in.
module Seal.Agent.Runtime.Registry
  ( AgentStatus (..)
  , AgentInstance (..)
  , AgentRuntime
  , newAgentRuntime
  , startAgent
  , registerRunningAgent
  , registerRunningPeer
  , registerCompletedAgent
  , registerCompletedAgentResult
  , stopAgent
  , interruptAgent
  , listAgents
  , agentStatus
  , agentInstanceBySubagentId
  , hasRunningChildren
  , isRunningPeer
  ) where

import Control.Concurrent
  ( ThreadId, forkIO, killThread, myThreadId, newEmptyMVar, putMVar
  , readMVar )
import Control.Concurrent.STM
import Control.Exception (SomeException, catch)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T

import Katip (Severity (..), ls)
import Seal.Logging.Global (globalLogIO)
import Seal.Agent.Def.Types (AgentDefId)
import Seal.Agent.Runtime.Delegation (SubagentId (..), ChildResult (..), ChildStatus (..), subagentIdText)
import Seal.Core.Types (SessionId, sessionIdText)

-- | The lifecycle status of a running agent instance. 'Crashed' carries the
-- exception message; 'Interrupted' means the parent/operator requested a
-- stop via 'interruptAgent' (sets a flag the worker polls between turns).
data AgentStatus = Starting | Running | Idle | Stopped | Interrupted | Crashed Text
  deriving stock (Eq, Show)

-- | One running agent instance, bound to a definition, a fresh session, and
-- a subagent id (the registry key).
data AgentInstance = AgentInstance
  { aiId         :: AgentDefId
    -- ^ The def the child was spawned from (for display / lookup).
  , aiSubagentId :: SubagentId
    -- ^ The registry key (def-id + random suffix). Unique per spawn.
  , aiSession    :: SessionId
    -- ^ The fresh session the child runs under.
  , aiStatus     :: AgentStatus
  , aiThreadId   :: ThreadId
    -- ^ The forked worker thread (killed on stop / interrupt).
  , aiDepth      :: Int
    -- ^ The parent's delegation depth (0 = top-level parent). The child's
    -- depth is @aiDepth + 1@; checked against @max_spawn_depth@ before
    -- spawning.
  , aiParentSession :: SessionId
    -- ^ The parent session that spawned this child. Used by
    -- 'hasRunningChildren' to check whether a parent session has pending
    -- background children before transitioning it to idle.
  , aiResult     :: Maybe ChildResult
    -- ^ The 'ChildResult' when the child has completed ('Nothing' while
    -- running, 'Just' after completion). Populated by
    -- 'registerCompletedAgentResult'. Allows 'AGENT_STATUS' to return
    -- summary + child_session + exit_reason after the child finishes.
  , aiPeer       :: Bool
    -- ^ A handoff session: spawned by 'aiParentSession' but a top-level
    -- session of its own, so it never keeps that session busy.
  } deriving stock (Eq, Show)

-- | The STM-backed registry of running instances, keyed by 'SubagentId'. No
-- two running instances share a subagent id: 'startAgent' generates a fresh
-- one per spawn. 'stopAgent' removes the entry.
newtype AgentRuntime = AgentRuntime (TVar (Map SubagentId AgentInstance))

-- | Build an empty runtime.
newAgentRuntime :: IO AgentRuntime
newAgentRuntime = AgentRuntime <$> newTVarIO Map.empty

-- | Check whether a parent session has any children still in a Running or
-- Starting state. Used by the turn engine to decide whether to broadcast
-- \"idle\" when a turn ends: if background children are still running, the
-- parent session should stay \"thinking\" until the last child completes.
hasRunningChildren :: AgentRuntime -> SessionId -> IO Bool
hasRunningChildren (AgentRuntime tv) parentSid = do
  insts <- readTVarIO tv
  let allInsts = Map.elems insts
      matching = filter (\i -> aiParentSession i == parentSid && not (aiPeer i)) allInsts
      running = filter (isRunning . aiStatus) matching
      result = not (null running)
  globalLogIO DebugS (ls ("[idle-diag] hasRunningChildren: sid=" <> sessionIdText parentSid
    <> " result=" <> (if result then "true" else "false")
    <> " totalInstances=" <> T.pack (show (length allInsts))
    <> " matchingChildren=" <> T.pack (show (length matching))
    <> " runningChildren=" <> T.pack (show (length running))
    <> " childStatuses=[" <> T.intercalate "," (map (statusText . aiStatus) matching) <> "]"))
  pure result
  where
    isRunning Starting = True
    isRunning Running  = True
    isRunning _        = False
    statusText s = T.pack (show s)

-- | Whether a session is a handoff session whose run has not ended.
isRunningPeer :: AgentRuntime -> SessionId -> IO Bool
isRunningPeer (AgentRuntime tv) sid =
  any (\i -> aiPeer i && aiSession i == sid && aiStatus i `elem` [Starting, Running])
    . Map.elems <$> readTVarIO tv

-- | Start a new agent instance bound to the given def id + fresh session +
-- subagent id. The worker action is forked; its 'ThreadId' is recorded.
-- Returns @Left err@ if an instance is already running for this subagent id
-- (shouldn't happen since subagent ids are freshly minted, but the check is
-- race-safe). The worker's status transitions to 'Running' once the fork
-- succeeds, or 'Crashed' on exception.
startAgent :: AgentRuntime -> AgentDefId -> SubagentId -> SessionId -> SessionId -> Int -> IO () -> IO (Either Text AgentInstance)
startAgent (AgentRuntime tv) aid subagentId parentSession session depth worker = do
  -- The worker may not start until its registry entry exists.
  --
  -- 'runWorker' reports a crash with a @Map.adjust@ keyed by subagent id. Fork
  -- first, and an agent that throws on its first line can reach that update
  -- before this function has inserted the entry: the adjust finds nothing, the
  -- insert then writes 'Running' over the top, and the instance reports a live
  -- agent for the rest of the process's life (surfaced by the crash test, which
  -- failed about half the time under full-suite load). The gate is released
  -- only after the insert succeeds.
  gate <- newEmptyMVar
  tid  <- forkIO (readMVar gate >> runWorker tv subagentId worker)
  mInst <- atomically $ do
    insts <- readTVar tv
    if Map.member subagentId insts
      then pure Nothing  -- lost the race; shouldn't happen with random ids
      else do
        let inst = AgentInstance aid subagentId session Running tid depth parentSession Nothing False
        writeTVar tv (Map.insert subagentId inst insts)
        pure (Just inst)
  case mInst of
    Just inst -> do
      putMVar gate ()
      pure (Right inst)
    Nothing   -> do
      -- The worker is still parked on the gate, so killing it runs nothing.
      killThread tid
      pure (Left "agent already running for this subagent id")

-- | Register a running agent instance WITHOUT forking a worker thread.
-- Used by 'runDelegateAsync' which forks its own threads (via 'forkIO')
-- and needs the instance in the registry at spawn time so 'AGENT_INSTANCES'
-- lists it while running. The 'ThreadId' is the CHILD's forked thread id
-- (passed in by 'spawnOne' after the fork) so 'stopAgent' can kill the
-- correct thread. Idempotent: re-registering overwrites.
registerRunningAgent
  :: AgentRuntime -> AgentDefId -> SubagentId -> SessionId -> SessionId -> Int -> ThreadId -> IO ()
registerRunningAgent = registerRunning False

-- | 'registerRunningAgent' for a handoff session ('aiPeer').
registerRunningPeer
  :: AgentRuntime -> AgentDefId -> SubagentId -> SessionId -> SessionId -> Int -> ThreadId -> IO ()
registerRunningPeer = registerRunning True

registerRunning
  :: Bool -> AgentRuntime -> AgentDefId -> SubagentId -> SessionId -> SessionId -> Int -> ThreadId -> IO ()
registerRunning peer (AgentRuntime tv) aid subagentId parentSession session depth tid =
  do
    atomically $ do
      let inst = AgentInstance aid subagentId session Running tid depth parentSession Nothing peer
      modifyTVar' tv (Map.insert subagentId inst)
    -- Log outside STM (globalLogIO is IO). This is the critical registration
    -- point: if the bracket cleanup's hasRunningChildren check runs before
    -- this line, the child is invisible and idle is broadcast prematurely.
    globalLogIO DebugS (ls ("[idle-diag] registerRunningAgent: subagent=" <> subagentIdText subagentId
      <> " parentSid=" <> sessionIdText parentSession
      <> " childSid=" <> sessionIdText session
      <> " depth=" <> T.pack (show depth)))

-- | Register a synchronously-completed child in the runtime registry. The
-- synchronous delegation model runs the worker to completion BEFORE this is
-- called (the 'ChildResult' payload IS the post-hoc record), so the instance
-- is recorded with status 'Stopped' (the child has already finished) and the
-- @ThreadId@ of the registering thread (the parent's). This makes the child
-- visible to 'AGENT_INSTANCES' / 'AGENT_STATUS' / 'AGENT_STOP' after the
-- synchronous run completes. 'AGENT_STOP' removes it; 'AGENT_INTERRUPT'
-- flips its status to 'Interrupted' (a no-op for an already-stopped child,
-- but harmless). Idempotent: re-registering the same subagent id overwrites
-- the prior entry (the second registration wins).
registerCompletedAgent
  :: AgentRuntime -> AgentDefId -> SubagentId -> SessionId -> SessionId -> Int -> IO ()
registerCompletedAgent (AgentRuntime tv) aid subagentId parentSession session depth = do
  tid <- myThreadId
  atomically $ do
    insts <- readTVar tv
    let inst = AgentInstance aid subagentId session Stopped tid depth parentSession Nothing False
    writeTVar tv (Map.insert subagentId inst insts)

-- | Register a completed async child's result in the runtime registry.
-- Updates the existing entry's status to 'Stopped' (or 'Crashed' if the
-- result status is 'CsError') and stores the full 'ChildResult' in
-- 'aiResult' so 'AGENT_STATUS' can return summary + child_session +
-- exit_reason after the child finishes. If no entry exists for this
-- subagent id (e.g. the child was a resolve error that never registered),
-- this is a no-op.
registerCompletedAgentResult
  :: AgentRuntime -> SubagentId -> ChildResult -> IO ()
registerCompletedAgentResult (AgentRuntime tv) subagentId result = do
  tid <- myThreadId
  atomically $ do
    insts <- readTVar tv
    case Map.lookup subagentId insts of
      Nothing -> pure ()  -- resolve-error child never registered
      Just inst -> do
        -- Truthful mapping (WU-3): a timed-out or user-interrupted child
        -- is Interrupted, an errored child is Crashed; completions and
        -- bounded non-completions are Stopped. Pre-WU-3 every
        -- non-error outcome — including CsTimeout — collapsed to
        -- Stopped, hiding the deadline hit from AGENT_INSTANCES and the
        -- operator log.
        let newStatus = case crStatus result of
              CsError      -> Crashed (fromMaybe "unknown error" (crError result))
              CsTimeout    -> Interrupted
              CsInterrupted -> Interrupted
              CsCompleted  -> Stopped
              CsFailed     -> Stopped
            inst' = inst { aiStatus = newStatus, aiResult = Just result, aiThreadId = tid }
        writeTVar tv (Map.insert subagentId inst' insts)
  -- Log outside STM. If this fires before registerRunningAgent (the race
  -- the in-fork spawnCallback was meant to fix), this is a no-op and the
  -- log will show the child was never registered.
  globalLogIO DebugS (ls ("[idle-diag] registerCompletedAgentResult: subagent=" <> subagentIdText subagentId
    <> " status=" <> statusKindText (crStatus result)
    <> " exit_reason=" <> T.pack (show (crExitReason result))))

-- | The wire-level status name for logging — the real 'ChildStatus', not
-- a collapsed registry display state. Keeps the operator log truthful:
-- a timed-out child logs @status=cs_timeout@, not @Stopped@.
statusKindText :: ChildStatus -> Text
statusKindText = \case
  CsCompleted   -> "cs_completed"
  CsFailed      -> "cs_failed"
  CsTimeout     -> "cs_timeout"
  CsInterrupted -> "cs_interrupted"
  CsError       -> "cs_error"

-- | Run the worker action, transitioning the instance to 'Crashed' on
-- exception. A normal completion leaves the status as 'Running' until the
-- registry's 'stopAgent' is called (the worker is the child turn; reaching
-- its end without exception is a clean completion that the orchestrator
-- observes via 'runDelegate').
runWorker :: TVar (Map SubagentId AgentInstance) -> SubagentId -> IO () -> IO ()
runWorker tv subagentId worker =
  catch worker $ \(e :: SomeException) ->
    atomically (modifyTVar' tv (Map.adjust (\i -> i { aiStatus = Crashed (T.pack (show e)) }) subagentId))

-- | Stop a running agent instance: kill the thread, remove the entry.
-- Idempotent (stopping a non-running subagent id is a success with a
-- \"not running\" message, not an error). Always leaves the registry without
-- an entry for this subagent id, so a fresh 'startAgent' can proceed.
stopAgent :: AgentRuntime -> SubagentId -> IO (Either Text ())
stopAgent (AgentRuntime tv) subagentId = do
  mInst <- atomically $ do
    insts <- readTVar tv
    case Map.lookup subagentId insts of
      Nothing -> pure Nothing
      Just i  -> do
        writeTVar tv (Map.delete subagentId insts)
        pure (Just i)
  case mInst of
    Nothing -> pure (Right ())
    Just i  -> do
      killThread (aiThreadId i)
      pure (Right ())

-- | Request that a single running subagent stop at its next iteration
-- boundary. Does NOT hard-kill the worker thread (Haskell can't safely); sets
-- the instance's status to 'Interrupted' so the worker (which polls its
-- 'crhInterrupted' hook between turns) can exit cleanly. Returns 'True' if a
-- matching subagent was found.
--
-- The worker-builder is responsible for polling the 'crhInterrupted' IORef
-- between turn iterations and returning 'CerInterrupted' when it flips. The
-- registry cannot force the worker to stop — only the worker can decide to
-- exit. 'interruptAgent' /sets the flag and the status/; the worker /observes
-- the flag/.
interruptAgent :: AgentRuntime -> SubagentId -> IO Bool
interruptAgent (AgentRuntime tv) subagentId = do
  mInst <- atomically $ do
    insts <- readTVar tv
    case Map.lookup subagentId insts of
      Nothing -> pure Nothing
      Just i  -> do
        let i' = i { aiStatus = Interrupted }
        writeTVar tv (Map.insert subagentId i' insts)
        pure (Just i')
  pure (isJust mInst)

-- | Snapshot all running instances.
listAgents :: AgentRuntime -> IO [AgentInstance]
listAgents (AgentRuntime tv) = Map.elems <$> readTVarIO tv

-- | Read one instance's status. @Nothing@ if not running.
agentStatus :: AgentRuntime -> SubagentId -> IO (Maybe AgentStatus)
agentStatus (AgentRuntime tv) subagentId =
  fmap aiStatus . Map.lookup subagentId <$> readTVarIO tv

-- | Look up a full instance by subagent id (for the opcode to read its def
-- id, session id, depth, etc.).
agentInstanceBySubagentId :: AgentRuntime -> SubagentId -> IO (Maybe AgentInstance)
agentInstanceBySubagentId (AgentRuntime tv) subagentId =
  Map.lookup subagentId <$> readTVarIO tv
