-- | The per-process session execution + discovery cache.
--
-- Two memoization layers over the per-session workdir machinery, shared by
-- every surface that touches a session's workspace (turn engine, /call
-- dispatcher, gateway API):
--
--   1. __Session exec__ ('cachedSessionExec') — 'mkSessionExec' runs a
--      remote @mkdir -p@ bootstrap on every construction; in remote mode
--      that is one SSH round trip per turn / per API call. The cache keys
--      the built 'SessionExec' by 'SessionId' and rebuilds only when the
--      security config's untrusted-exec fingerprint changes (a local↔remote
--      or workspace switch) or after an explicit 'invalidateExec'.
--      Fail-closed builds are NEVER cached (a later retry must be able to
--      succeed).
--
--   2. __Workdir discovery__ ('cachedWorkdirScan') — the agent-def +
--      skill scans ('listWorkdirAgentDefs', 'listWorkdirSkills') run once
--      per session within a TTL window and are invalidated explicitly when
--      the workdir's structure changes (@SETUP_REPO@ clone). Each cached
--      entry records its workspace root, so a config switch re-scans even
--      inside the TTL.
--
-- Staleness contract: within the TTL, out-of-band workdir mutations (the
-- model writing files via untrusted opcodes, manual edits on the remote
-- machine) are NOT observed. The TTL bounds that window; SETUP_REPO — the
-- only structural mutation the harness itself drives — invalidates eagerly.
module Seal.Session.ExecCache
  ( SessionExecCache
  , newSessionExecCache
  , newSessionExecCacheWith
  , cachedSessionExec
  , invalidateExec
  , cachedWorkdirScan
  , invalidateWorkdirScan
  ) where

import Data.IORef
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (NominalDiffTime, UTCTime, diffUTCTime, getCurrentTime)

import Seal.Agent.Def.Types (AgentDef)
import Seal.Agent.Def.Workdir (listWorkdirAgentDefsSnap)
import Seal.Config.Paths (SealPaths)
import Seal.Config.Machines
  ( MachineName, MachineRegistry (..), resolveRegistryForSecurity )
import Seal.Config.Security (SecurityConfig)
import Seal.Core.Types (SessionId)
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Session.AgentMetaCache (MetaCacheEnv, buildRoutingWorkdirFs)
import Seal.Session.Workdir
  ( SessionExec (..), isFailClosedSessionExec, mkSessionExecFor )
import Seal.Skills.Backend (listWorkdirSkillsSnap)
import Seal.Skills.Types (Skill)
import Seal.SourceControl.Clone (CloneDeps)
import Seal.Tools.Exec.HostKeyAdoption (HostKeyAdoption)
import Seal.Tools.Exec.Remote (RemoteRunner)
import Seal.Tools.Exec.WorkdirFs (WorkdirFs, snapTopDirs, wfsSnapshot)

data SessionExecCache = SessionExecCache
  { sceExecs :: IORef (Map SessionId CachedExec)
  , sceScans :: IORef (Map SessionId CachedScan)
  , sceNow   :: IO UTCTime
  }

data CachedExec = CachedExec
  { ceFingerprint :: !Text
  , ceExec        :: !SessionExec
  }

data CachedScan = CachedScan
  { csAt    :: !UTCTime
  , csRoot  :: !Text
  , csDefs  :: ![AgentDef]
  , csSkills:: ![Skill]
  }

defaultDiscoveryTTL :: NominalDiffTime
defaultDiscoveryTTL = 60

newSessionExecCache :: IO SessionExecCache
newSessionExecCache = newSessionExecCacheWith getCurrentTime

newSessionExecCacheWith :: IO UTCTime -> IO SessionExecCache
newSessionExecCacheWith now =
  SessionExecCache <$> newIORef Map.empty <*> newIORef Map.empty <*> pure now

execFingerprint :: SealPaths -> SecurityConfig -> Maybe MachineName -> IO Text
execFingerprint paths secCfg mMachine = do
  eReg <- resolveRegistryForSecurity paths secCfg
  pure $ T.pack $ case eReg of
    Left err  -> "unresolvable: " <> T.unpack err
    Right reg -> show (regMachines reg, regRejected reg, regDefault reg, mMachine)

cachedSessionExec
  :: SessionExecCache -> SealPaths -> SecurityConfig -> SessionId
  -> CloneDeps -> RemoteRunner -> Maybe HostKeyAdoption
  -> Maybe MachineName -> IO SessionExec
cachedSessionExec cache paths secCfg sid cloneDeps runner mAdoption mMachine = do
  execs <- readIORef (sceExecs cache)
  fp <- execFingerprint paths secCfg mMachine
  case Map.lookup sid execs of
    Just ce | ceFingerprint ce == fp -> pure (ceExec ce)
    _ -> do
      exec <- mkSessionExecFor paths secCfg sid cloneDeps runner mAdoption mMachine
      if isFailClosedSessionExec exec
        then pure exec
        else do
          modifyIORef' (sceExecs cache) (Map.insert sid (CachedExec fp exec))
          pure exec

invalidateExec :: SessionExecCache -> SessionId -> IO ()
invalidateExec cache sid =
  modifyIORef' (sceExecs cache) (Map.delete sid)

cachedWorkdirScan
  :: SessionExecCache -> SessionId -> WorkdirFs -> WorkspaceRoot
  -> Maybe MetaCacheEnv
  -> IO ([AgentDef], [Skill])
cachedWorkdirScan cache sid fs wsRoot mMetaEnv = do
  now <- sceNow cache
  scans <- readIORef (sceScans cache)
  let rootText = rootTextOf wsRoot
  case Map.lookup sid scans of
    Just cs | csRoot cs == rootText && diffUTCTime now (csAt cs) < defaultDiscoveryTTL ->
      pure (csDefs cs, csSkills cs)
    _ -> do
      eSnap <- wfsSnapshot fs
      case eSnap of
        Left _ -> pure ([], [])
        Right snap -> do
          fs' <- case mMetaEnv of
            Nothing   -> pure fs
            Just env  -> buildRoutingWorkdirFs env fs rootText (snapTopDirs snap)
          defs <- listWorkdirAgentDefsSnap snap fs'
          skills <- listWorkdirSkillsSnap snap fs'
          modifyIORef' (sceScans cache)
            (Map.insert sid (CachedScan now rootText defs skills))
          pure (defs, skills)

invalidateWorkdirScan :: SessionExecCache -> SessionId -> IO ()
invalidateWorkdirScan cache sid =
  modifyIORef' (sceScans cache) (Map.delete sid)

rootTextOf :: WorkspaceRoot -> Text
rootTextOf (WorkspaceRoot p) = T.pack p
