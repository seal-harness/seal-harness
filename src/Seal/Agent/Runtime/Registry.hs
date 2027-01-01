{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.Runtime.Registry
  ( AgentStatus (..)
  , AgentInstance (..)
  , AgentRuntime
  , newAgentRuntime
  , startAgent
  , registerRunningAgent
  , registerRunningPeer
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

data AgentStatus = Starting | Running | Idle | Stopped | Interrupted | Crashed Text
  deriving stock (Eq, Show)

data AgentInstance = AgentInstance
  { aiId         :: AgentDefId
  , aiSubagentId :: SubagentId
  , aiSession    :: SessionId
  , aiStatus     :: AgentStatus
  , aiThreadId   :: ThreadId
  , aiDepth      :: Int
  , aiParentSession :: SessionId
  , aiResult     :: Maybe ChildResult
  , aiPeer       :: Bool
  } deriving stock (Eq, Show)

newtype AgentRuntime = AgentRuntime (TVar (Map SubagentId AgentInstance))

newAgentRuntime :: IO AgentRuntime
newAgentRuntime = AgentRuntime <$> newTVarIO Map.empty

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

isRunningPeer :: AgentRuntime -> SessionId -> IO Bool
isRunningPeer (AgentRuntime tv) sid =
  any (\i -> aiPeer i && aiSession i == sid && aiStatus i `elem` [Starting, Running])
    . Map.elems <$> readTVarIO tv

startAgent :: AgentRuntime -> AgentDefId -> SubagentId -> SessionId -> SessionId -> Int -> IO () -> IO (Either Text AgentInstance)
startAgent (AgentRuntime tv) aid subagentId parentSession session depth worker = do
  gate <- newEmptyMVar
  tid  <- forkIO (readMVar gate >> runWorker tv subagentId worker)
  mInst <- atomically $ do
    insts <- readTVar tv
    if Map.member subagentId insts
      then pure Nothing
      else do
        let inst = AgentInstance aid subagentId session Running tid depth parentSession Nothing False
        writeTVar tv (Map.insert subagentId inst insts)
        pure (Just inst)
  case mInst of
    Just inst -> do
      putMVar gate ()
      pure (Right inst)
    Nothing   -> do
      killThread tid
      pure (Left "agent already running for this subagent id")

registerRunningAgent
  :: AgentRuntime -> AgentDefId -> SubagentId -> SessionId -> SessionId -> Int -> ThreadId -> IO ()
registerRunningAgent = registerRunning False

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
    globalLogIO DebugS (ls ("[idle-diag] registerRunningAgent: subagent=" <> subagentIdText subagentId
      <> " parentSid=" <> sessionIdText parentSession
      <> " childSid=" <> sessionIdText session
      <> " depth=" <> T.pack (show depth)))

registerCompletedAgentResult
  :: AgentRuntime -> SubagentId -> ChildResult -> IO ()
registerCompletedAgentResult (AgentRuntime tv) subagentId result = do
  tid <- myThreadId
  atomically $ do
    insts <- readTVar tv
    case Map.lookup subagentId insts of
      Nothing -> pure ()
      Just inst -> do
        let newStatus = case crStatus result of
              CsError      -> Crashed (fromMaybe "unknown error" (crError result))
              CsTimeout    -> Interrupted
              CsInterrupted -> Interrupted
              CsCompleted  -> Stopped
              CsFailed     -> Stopped
            inst' = inst { aiStatus = newStatus, aiResult = Just result, aiThreadId = tid }
        writeTVar tv (Map.insert subagentId inst' insts)
  globalLogIO DebugS (ls ("[idle-diag] registerCompletedAgentResult: subagent=" <> subagentIdText subagentId
    <> " status=" <> statusKindText (crStatus result)
    <> " exit_reason=" <> T.pack (show (crExitReason result))))

statusKindText :: ChildStatus -> Text
statusKindText = \case
  CsCompleted   -> "cs_completed"
  CsFailed      -> "cs_failed"
  CsTimeout     -> "cs_timeout"
  CsInterrupted -> "cs_interrupted"
  CsError       -> "cs_error"

runWorker :: TVar (Map SubagentId AgentInstance) -> SubagentId -> IO () -> IO ()
runWorker tv subagentId worker =
  catch worker $ \(e :: SomeException) ->
    atomically (modifyTVar' tv (Map.adjust (\i -> i { aiStatus = Crashed (T.pack (show e)) }) subagentId))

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

listAgents :: AgentRuntime -> IO [AgentInstance]
listAgents (AgentRuntime tv) = Map.elems <$> readTVarIO tv

agentStatus :: AgentRuntime -> SubagentId -> IO (Maybe AgentStatus)
agentStatus (AgentRuntime tv) subagentId =
  fmap aiStatus . Map.lookup subagentId <$> readTVarIO tv

agentInstanceBySubagentId :: AgentRuntime -> SubagentId -> IO (Maybe AgentInstance)
agentInstanceBySubagentId (AgentRuntime tv) subagentId =
  Map.lookup subagentId <$> readTVarIO tv
