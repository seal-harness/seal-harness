{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Loop
  ( ChannelDeps (..)
  , newChannelDeps
  , mkTabCloseNotifier
  ) where

import Network.HTTP.Client (Manager)

import Seal.Channel.Cli (Backends)
import Seal.Channels.Cursor (CursorStore, cursorClearAll)
import Seal.Command.Provider (ProviderRuntime)
import Seal.Command.Tab (TabCloseNotifier)
import Seal.Config.File (RuntimeConfig)
import Seal.Config.Paths (SealPaths)
import Seal.Core.Types (sessionIdText)
import Seal.Gateway.StreamBroker (StreamBroker)
import Seal.Handles.AskReply (ApprovalCache)
import Seal.Harness.Registry (HarnessRegistry)
import Seal.Harness.Tmux (TmuxRunner)
import Seal.Logging.Logger (SealLogger)
import Seal.Session.ExecCache (SessionExecCache, newSessionExecCache)
import Seal.Session.Lock
  (ReplyRegistry, SessionLocks, newReplyRegistry, newSessionLocks, replyFanout)
import Seal.SourceControl.AgentRegistry (AgentRegistryHandle)
import Seal.SourceControl.Registry (RepoRegistryHandle)
import Seal.Tabs (TabsHandle)
import Seal.Tabs.Types (TabRef (..))
import Seal.Tools.Exec.Abort (SessionAbortRegistry, newSessionAbortRegistry)
import Seal.ISA.RepeatDetect (SessionRepeatRegistry, newSessionRepeatRegistry)
import qualified Seal.Security.Policy as Policy (AutonomyLevel)
import Seal.Vault.Commands (VaultRuntime)

data ChannelDeps = ChannelDeps
  { cdPaths      :: SealPaths
  , cdVault      :: VaultRuntime
  , cdRepoReg    :: RepoRegistryHandle
  , cdAgentReg   :: AgentRegistryHandle
  , cdProvider   :: ProviderRuntime
  , cdBackends   :: Backends
  , cdAutonomy   :: Policy.AutonomyLevel
  , cdBroker     :: Maybe StreamBroker
  , cdHarnessRegistry :: HarnessRegistry
  , cdTmuxRunner  :: TmuxRunner
  , cdHttpManager :: Maybe Manager
  , cdApprovals   :: ApprovalCache
  , cdCursors     :: CursorStore
  , cdReplies     :: ReplyRegistry
  , cdLocks       :: SessionLocks
  , cdAbortReg     :: SessionAbortRegistry
  , cdRepeatReg    :: SessionRepeatRegistry
  , cdTabs        :: TabsHandle
  , cdConfig      :: IO RuntimeConfig
  , cdIsRemote    :: Bool
  , cdLogger      :: SealLogger
  , cdExecCache   :: SessionExecCache
  }

newChannelDeps
  :: SealPaths -> VaultRuntime -> RepoRegistryHandle -> AgentRegistryHandle -> ProviderRuntime -> Backends
  -> Policy.AutonomyLevel -> Maybe StreamBroker
  -> HarnessRegistry -> TmuxRunner -> Maybe Manager
  -> ApprovalCache -> IO RuntimeConfig
  -> Bool
  -> TabsHandle
  -> SealLogger
  -> CursorStore
  -> IO ChannelDeps
newChannelDeps paths vault repoReg agentReg provider backends autonomy broker
               harnessReg tmux httpMgr approvals loadCfg isRemote tabsH logger cursors = do
  replies <- newReplyRegistry
  locks   <- newSessionLocks
  abortReg <- newSessionAbortRegistry
  repeatReg <- newSessionRepeatRegistry
  execCache <- newSessionExecCache
  pure ChannelDeps
    { cdPaths      = paths
    , cdVault      = vault
    , cdRepoReg    = repoReg
    , cdAgentReg   = agentReg
    , cdProvider   = provider
    , cdBackends   = backends
    , cdAutonomy   = autonomy
    , cdBroker     = broker
    , cdHarnessRegistry = harnessReg
    , cdTmuxRunner  = tmux
    , cdHttpManager = httpMgr
    , cdApprovals   = approvals
    , cdCursors     = cursors
    , cdReplies     = replies
    , cdLocks       = locks
    , cdAbortReg    = abortReg
    , cdRepeatReg   = repeatReg
    , cdTabs        = tabsH
    , cdConfig      = loadCfg
    , cdIsRemote    = isRemote
    , cdLogger      = logger
    , cdExecCache   = execCache
    }

mkTabCloseNotifier :: CursorStore -> ReplyRegistry -> TabCloseNotifier
mkTabCloseNotifier cursors replies ref = case ref of
  BoundSession sid -> do
    replyFanout replies sid (msg sid)
    cursorClearAll cursors ref
  BoundHarness _ -> pure ()
  where
    msg sid = "tab closed (session " <> sessionIdText sid <> "); a new tab will be created on your next message"
