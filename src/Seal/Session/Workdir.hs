{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
-- | Per-session workdir lifecycle: creation, cleanup, and validation.
-- Each session gets a fresh working directory at
-- @~/.seal/cache/workdirs/<session-id>@. The untrusted opcodes' workspace
-- root is this directory, not the cwd.
module Seal.Session.Workdir
  ( WorkdirError (..)
  , ensureSessionWorkdir
  , cleanupSessionWorkdir
  , remoteSessionWorkdirPath
  , ensureRemoteSessionWorkdir
  , mkSessionUntrustedIO
  , SessionExec (..)
  , mkSessionExec
  , mkSessionExecFor
  , mkSessionRoutingFor
  , failClosedSessionExec
  , isFailClosedSessionExec
  ) where

import Control.Exception (IOException, try)
import Data.List (isPrefixOf)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import System.Directory
  ( canonicalizePath, createDirectoryIfMissing, doesDirectoryExist
  , removeDirectoryRecursive )
import System.FilePath (splitDirectories)

#if !defined(REMOTE_ONLY_UNTRUSTED)
import Seal.Config.Machines
  ( MachineName, MachineRegistry (..), MachineTarget (..), Selectable (..)
  , localMachineName, machineNameText, resolveRegistryForSecurity )
#else
import Seal.Config.Machines
  ( MachineName, MachineRegistry (..), MachineTarget (..), Selectable (..)
  , localMachineName, machineNameText, resolveRegistryForSecurity )
#endif
import Seal.Config.Paths (SealPaths (..), sessionWorkdir, workdirsRoot)
import Seal.Config.Security (SecurityConfig)
import Seal.Core.Types (SessionId, sessionIdText, isValidSessionId)
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.SourceControl.Clone (CloneDeps (..), stubCloneDeps)
import Seal.Text.LineFile (maxScanBytes)
import Seal.Tools.Exec.HostKeyAdoption
  ( AdoptionOutcome (..), HostKeyAdoption (hkaAdopt) )
#if !defined(REMOTE_ONLY_UNTRUSTED)
import Seal.Tools.Exec.Machine
  ( MachineError (..), MachineRouting, UnreachableReason (..)
  , mkMachineRouting, mkStaticRouting
  , resolveRegistryTarget, seedRouting )
#else
import Seal.Tools.Exec.Machine
  ( MachineError (..), MachineRouting, UnreachableReason (..)
  , mkMachineRouting
  , resolveRegistryTarget, seedRouting )
#endif
import Seal.Tools.Exec.Remote
  (RemoteRunner (..), mkRealRemoteRunner, runRemoteShell)
import Seal.Tools.Args (mkShellCommand)
import Seal.Tools.Exec.Types (SshConfig (..), getRemotePath, mkRemotePath)
#if !defined(REMOTE_ONLY_UNTRUSTED)
import Seal.Tools.Exec.UIO.Internal
  ( UIOEnv (..), mkLocalUntrustedIO, mkTestUIOEnv, mkTestUIOEnvWith )
#else
import Seal.Tools.Exec.UIO.Internal (UIOEnv (..), mkTestUIOEnv)
#endif
import Seal.Tools.Exec.UntrustedIO
  ( UntrustedIO, mkRemoteUntrustedIO
  , mkRemoteUntrustedIOStub, mkRemoteUntrustedIOStubWithReason )
#if !defined(REMOTE_ONLY_UNTRUSTED)
import Seal.Tools.Exec.WorkdirFs
  ( WorkdirFs, mkLocalWorkdirFs, mkRemoteWorkdirFs, mkWorkdirFsStub )
#else
import Seal.Tools.Exec.WorkdirFs
  ( WorkdirFs, mkRemoteWorkdirFs, mkWorkdirFsStub )
#endif

-- | The error type for workdir lifecycle operations.
data WorkdirError
  = WdMkdirFailed FilePath Text      -- ^ local mkdir failed (path, reason)
  | WdRemoteMkdirFailed Text          -- ^ remote SSH mkdir failed (reason)
  | WdInvalidSessionId Text           -- ^ SessionId failed validation
  | WdNotUnderWorkdirsRoot FilePath    -- ^ cleanup path escaped workdirsRoot
  deriving stock (Eq, Show)

-- | Create the per-session workdir at @<cache>/workdirs/<sid>@.
-- Idempotent: if the workdir already exists, it is reused (NOT cleared —
-- the operator may want to resume or inspect). Returns the workdir path
-- on success. Fails closed on permission errors (does NOT fall back to
-- the cwd — that would reintroduce the cross-session clobber bug).
ensureSessionWorkdir :: SealPaths -> SessionId -> IO (Either WorkdirError FilePath)
ensureSessionWorkdir paths sid = do
  let sidText = sessionIdText sid
  if not (isValidSessionId sidText)
    then pure (Left (WdInvalidSessionId sidText))
    else do
      let wdPath = sessionWorkdir paths sid
      eResult <- try (createDirectoryIfMissing True wdPath) :: IO (Either IOException ())
      pure $ case eResult of
        Left ioErr -> Left (WdMkdirFailed wdPath (T.pack (show ioErr)))
        Right _   -> Right wdPath

-- | Remove the per-session workdir. Asserts the path is under
-- 'workdirsRoot' (canonicalize + prefix check — defeats symlink swap).
-- Idempotent: no error if the workdir is already gone. Returns
-- 'Either WorkdirError ()' so cleanup failures are not silently
-- swallowed.
cleanupSessionWorkdir :: SealPaths -> SessionId -> IO (Either WorkdirError ())
cleanupSessionWorkdir paths sid = do
  let sidText = sessionIdText sid
  if not (isValidSessionId sidText)
    then pure (Left (WdInvalidSessionId sidText))
    else do
      let wdPath = sessionWorkdir paths sid
          wdRoot = workdirsRoot paths
      exists <- doesDirectoryExist wdPath
      if not exists
        then pure (Right ())  -- already gone — idempotent
        else do
          -- Defense-in-depth: canonicalize and verify the path is under
          -- workdirsRoot before rm -rf (defeats symlink swap).
          canonWd <- canonicalizePath wdPath
          canonRoot <- canonicalizePath wdRoot
          if not (splitDirectories canonRoot `isPrefixOf` splitDirectories canonWd)
            then pure (Left (WdNotUnderWorkdirsRoot canonWd))
            else do
              eResult <- try (removeDirectoryRecursive canonWd) :: IO (Either IOException ())
              pure $ case eResult of
                Left ioErr -> Left (WdMkdirFailed canonWd (T.pack (show ioErr)))
                Right _   -> Right ()

-- ---------------------------------------------------------------------------
-- Remote workdir (mode=remote)
-- ---------------------------------------------------------------------------

-- | Compute the remote per-session workdir path:
-- @<scWorkspace>/workdirs/<sid>@. Pure — no IO, no SSH.
remoteSessionWorkdirPath :: SshConfig -> SessionId -> Text
remoteSessionWorkdirPath sshCfg sid =
  getRemotePath (scWorkspace sshCfg) <> "/workdirs/" <> sessionIdText sid

-- | Create the per-session workdir on the REMOTE machine via SSH
-- @mkdir -p@. Validates the 'SessionId' before the SSH call. Idempotent
-- (mkdir -p is a no-op if the dir exists). Returns the remote workdir
-- path (as 'Text') on success. Fails closed on SSH errors (does NOT
-- fall back to the shared scWorkspace — that would reintroduce the
-- cross-session clobber bug).
ensureRemoteSessionWorkdir
  :: SshConfig -> RemoteRunner -> SessionId
  -> IO (Either WorkdirError Text)
ensureRemoteSessionWorkdir sshCfg runner sid = do
  let sidText = sessionIdText sid
  if not (isValidSessionId sidText)
    then pure (Left (WdInvalidSessionId sidText))
    else do
      let remoteWd = remoteSessionWorkdirPath sshCfg sid
          cmdText = "mkdir -p '" <> T.unpack remoteWd <> "'"
      case mkShellCommand (T.pack cmdText) of
        Left _err -> pure (Left (WdRemoteMkdirFailed "invalid mkdir command"))
        Right cmd -> do
          res <- runRemoteShell runner sshCfg cmd
          pure $ case res of
            Left e   -> Left (WdRemoteMkdirFailed (T.pack (show e)))
            Right _  -> Right remoteWd

-- | Adoption-aware remote workdir bootstrap. Content-free failure reasons
-- only; the caller decides how to render them.
ensureRemoteWorkdirAdopting
  :: RemoteRunner -> Maybe HostKeyAdoption -> SessionId -> MachineName
  -> SshConfig -> IO (Either Text Text)
ensureRemoteWorkdirAdopting runner mAdopt sid name sshCfg = do
  r <- ensureRemoteSessionWorkdir sshCfg runner sid
  case r of
    Right wd -> pure (Right wd)
    Left (WdRemoteMkdirFailed e)
      | "ExecHostKeyMismatch" `T.isInfixOf` e ->
          pure (Left "host key changed; refusing to connect")
      | "ExecHostKeyUnknown" `T.isInfixOf` e ->
          case mAdopt of
            Nothing -> pure (Left "host key is not confirmed")
            Just hka -> do
              o <- hkaAdopt hka sid name sshCfg
              case o of
                Adopted -> do
                  r2 <- ensureRemoteSessionWorkdir sshCfg runner sid
                  pure (either (const (Left "remote workdir creation failed")) Right r2)
                Declined       -> pure (Left "host key was not trusted")
                TimedOut       -> pure (Left "host key is not confirmed")
                DifferentKey   -> pure (Left "host key changed; refusing to connect")
                SelfKeyRefused -> pure (Left "host key is this machine's own key")
                ProbeFailed    -> pure (Left "host key could not be probed")
                AppendFailed   -> pure (Left "host key could not be recorded")
    Left _ -> pure (Left "remote workdir creation failed")

-- ---------------------------------------------------------------------------
-- Unified session UntrustedIO construction (local + remote)
-- ---------------------------------------------------------------------------

-- | The fail-closed 'WorkspaceRoot' returned when workdir creation fails.
-- Matches the convention used at the wiring sites (e.g. @Cli.hs@).
failClosedRoot :: WorkspaceRoot
failClosedRoot = WorkspaceRoot "/nonexistent-workdir-fail-closed"

-- | The per-session execution bundle: the 'UIOEnv' (carrying 'UntrustedIO'
-- + 'CloneDeps'), the 'WorkdirFs' for discovery, and the shared
-- 'WorkspaceRoot' used by UIO + WorkdirFs + the ISA registry. Constructed
-- by 'mkSessionExec' from the 'SecurityConfig'; the single 'RemoteRunner'
-- is shared between 'seUIOEnv' (UIO's 'UntrustedIO') and 'seWorkdirFs'
-- (via 'runUIOWithEnv') — one SSH connection, not two. On ANY workdir-
-- creation failure, ALL three fields are stubs (fail-closed) — never a
-- mix of real + stub.
data SessionExec = SessionExec
  { seUIOEnv        :: UIOEnv
  , seWorkdirFs     :: WorkdirFs
  , seWorkspaceRoot :: WorkspaceRoot
  }

-- | Construct the per-session 'SessionExec' from the 'SecurityConfig'.
-- Mirrors 'mkSessionUntrustedIO' with the same three cases (local,
-- remote + configured, remote + absent/incomplete) but additionally
-- builds the 'WorkdirFs' and the shared 'WorkspaceRoot'. The
-- 'RemoteRunner' is passed explicitly so tests can inject
-- 'mkFakeRemoteRunnerRecording' (no real SSH); production wiring passes
-- 'mkRealRemoteRunner'. The single runner is shared between 'seUIOEnv'
-- and 'seWorkdirFs'.
--
-- When @mAdoption = Just hka@ and the remote workdir bootstrap fails with
-- 'ExecHostKeyUnknown' (the host key is not in @known_hosts@), the harness
-- attempts TOFU adoption: probes the host via @ssh-keyscan@, asks the human
-- for confirmation, and appends the key on approval. On approval, the
-- workdir bootstrap is retried. On rejection or when @mAdoption = Nothing@,
-- the session fail-closes with a descriptive error (not the content-free
-- 'ExecNotImplemented').
--
-- On ANY workdir-creation failure, returns a 'SessionExec' with both
-- handles as stubs and 'seWorkspaceRoot' as 'failClosedRoot' — never mixed.
mkSessionExec
  :: SealPaths -> SecurityConfig -> SessionId
  -> CloneDeps -> RemoteRunner -> Maybe HostKeyAdoption
  -> IO SessionExec
mkSessionExec paths secCfg sid cloneDeps runner mAdoption = do
  eReg <- resolveRegistryForSecurity paths secCfg
  case eReg of
    Left err -> pure (failClosedSessionExecWithReason cloneDeps
                       ("machines.toml could not be read: " <> err))
    Right reg -> case resolveRegistryTarget reg Nothing of
      Left err -> pure (failClosedSessionExecWithReason cloneDeps
                         ("this session's execution machine is unavailable: "
                           <> T.pack (show err)))
      Right (_nm, MtLocal) -> do
        eWd <- ensureSessionWorkdir paths sid
        case eWd of
          Right wd ->
            let wsRoot = WorkspaceRoot wd
            in pure (mkLocalExec wsRoot cloneDeps)
          Left err -> pure (failClosedSessionExecWithReason cloneDeps
                              ("local workdir creation failed: " <> T.pack (show err)))
      Right (nm, MtSsh sshCfg) -> do
          eRemoteWd <- ensureRemoteSessionWorkdir sshCfg runner sid
          case eRemoteWd of
            Left (WdRemoteMkdirFailed errText)
              | "ExecHostKeyUnknown" `T.isInfixOf` errText
                -> case mAdoption of
                  Nothing ->
                    pure (failClosedSessionExecWithReason cloneDeps
                           ("remote host key not in known_hosts (TOFU adoption not available). "
                            <> "Host: " <> T.pack (show (scHost sshCfg))
                            <> ". Add the key manually with: ssh-keyscan -H "
                            <> hostText sshCfg
                            <> " >> " <> T.pack (scKnownHosts sshCfg)))
                  Just hka -> do
                    outcome <- hkaAdopt hka sid nm sshCfg
                    case outcome of
                      Adopted -> do
                        -- Retry the workdir bootstrap after adoption.
                        eRetry <- ensureRemoteSessionWorkdir sshCfg runner sid
                        case eRetry of
                          Left retryErr -> pure (failClosedSessionExecWithReason cloneDeps
                                                  ("remote workdir creation failed after host-key adoption: "
                                                   <> T.pack (show retryErr)))
                          Right remoteWdText -> buildRemoteExec sshCfg remoteWdText cloneDeps runner
                      other -> pure (failClosedSessionExecWithReason cloneDeps
                                      ("host-key adoption failed: " <> T.pack (show other)))
            Left err -> pure (failClosedSessionExecWithReason cloneDeps
                               ("remote workdir creation failed: " <> T.pack (show err)))
            Right remoteWdText -> buildRemoteExec sshCfg remoteWdText cloneDeps runner

  where
    hostText cfg = case scHost cfg of
      h -> T.pack (show h)

#if !defined(REMOTE_ONLY_UNTRUSTED)
-- | A routing table whose only selectable machine is @local@.
--
-- This is what a session gets before WU-9 records a per-session machine: the
-- session machine /is/ @local@, and a call naming any other machine fails with
-- 'MachineUnknown' — correct for an env built without one. The full
-- multi-machine routing is 'mkSessionRoutingFor' below.
localRouting :: UntrustedIO -> CloneDeps -> MachineRouting
localRouting uio cloneDeps =
  mkStaticRouting localMachineName [(localMachineName, uio, cloneDeps)]
#endif

-- | The local arm of 'mkSessionExec': the harness machine's own workdir.
--
-- __CPP gate (WU-16).__ Under @-f remote-only-untrusted@ the local executor is
-- not in the artifact, so this arm fail-closes instead of constructing a handle
-- that cannot exist. The gate sits at the single construction point, so no
-- wiring site can route around it by calling one of the other constructors.
mkLocalExec :: WorkspaceRoot -> CloneDeps -> SessionExec
#if defined(REMOTE_ONLY_UNTRUSTED)
mkLocalExec _ cloneDeps =
  failClosedSessionExecWithReason cloneDeps
    "this build has no local untrusted executor (allow_localhost = true is rejected)"
#else
mkLocalExec wsRoot cloneDeps =
  let uio = mkLocalUntrustedIO wsRoot
  in SessionExec
       { seUIOEnv        = mkTestUIOEnvWith uio cloneDeps (localRouting uio cloneDeps)
       , seWorkdirFs     = mkLocalWorkdirFs wsRoot maxScanBytes
       , seWorkspaceRoot = wsRoot
       }
#endif

-- | 'mkSessionExec' with an explicit machine, for a caller that has already
-- resolved one (WU-9's session machine, or a test).
--
-- __Builds the multi-machine routing table__, so the session's exec and its
-- per-call routing agree about which machine the session is on AND about which
-- other machines a tool call may name. Before WU-5 this built a singleton
-- routing table, which made every cross-machine call fail with
-- 'MachineUnknown' no matter what @machines.toml@ said.
--
-- The session machine is seeded eagerly (its workdir bootstrap already
-- happened); every other selectable machine bootstraps lazily on first use, and
-- a failure is memoized so a dead machine costs one attempt per session rather
-- than one per tool call.
mkSessionExecFor
  :: SealPaths -> SecurityConfig -> SessionId
  -> CloneDeps -> RemoteRunner -> Maybe HostKeyAdoption
  -> Maybe MachineName
  -> IO SessionExec
mkSessionExecFor paths secCfg sid cloneDeps runner mAdoption mMachine = do
  eReg <- resolveRegistryForSecurity paths secCfg
  case eReg of
    Left err -> pure (failClosedSessionExecWithReason cloneDeps
                       ("machines.toml could not be read: " <> err))
    Right reg -> do
      -- Which machine does this session run on? The recorded one, else the
      -- configured default (regDefault), so an exec built for a session that
      -- recorded nothing still agrees with what the dispatcher will resolve.
      let resolvedName = case mMachine of
            Just n  -> Just n
            Nothing -> regDefault reg
      case resolvedName of
        -- No machine at all: leave the single-machine behaviour to
        -- 'mkSessionExec', which resolves the same way and reports the failure
        -- with the requirements' wording.
        Nothing -> mkSessionExecWithRouting reg Nothing Nothing
        Just name -> case Map.lookup name (regMachines reg) of
          Nothing -> pure (failClosedSessionExecWithReason cloneDeps
                            ("execution machine " <> machineNameText name
                              <> " is not configured"))
          Just target -> mkSessionExecWithRouting reg (Just name) (Just target)
  where
    -- Build the exec for the resolved machine, then replace its routing table
    -- with the session's full one.
    mkSessionExecWithRouting reg mName mTarget = do
      exec <- case mTarget of
        -- The local machine, or nothing to resolve: the existing constructor
        -- already knows how, and it resolves the registry itself.
        Nothing    -> mkSessionExec paths secCfg sid cloneDeps runner mAdoption
        Just MtLocal -> mkSessionExec paths secCfg sid cloneDeps runner mAdoption
        Just (MtSsh sshCfg) -> do
          eRemoteWd <- ensureRemoteWorkdirAdopting runner mAdoption sid (fromMaybe localMachineName mName) sshCfg
          case eRemoteWd of
            Left why -> pure (failClosedSessionExecWithReason cloneDeps why)
            Right remoteWdText -> buildRemoteExec sshCfg remoteWdText cloneDeps runner
      withFullRouting paths reg sid runner mAdoption mName exec

-- | Replace a freshly built 'SessionExec''s routing table with the session's
-- full one: the session machine seeded, every other selectable machine
-- bootstrapping lazily.
--
-- A fail-closed exec keeps its (empty) routing: offering machines on an exec
-- with no workspace would let a call run somewhere the session has never been.
withFullRouting
  :: SealPaths
  -> MachineRegistry
  -> SessionId
  -> RemoteRunner
  -> Maybe HostKeyAdoption
  -> Maybe MachineName
  -> SessionExec
  -> IO SessionExec
withFullRouting paths reg sid runner mAdoption mName exec
  | isFailClosedSessionExec exec = pure exec
  | otherwise = do
      let uio  = uieUntrustedIO (seUIOEnv exec)
          deps = uieCloneDeps (seUIOEnv exec)
          sessionMachine = fromMaybe localMachineName mName
          -- The selectable set is what the MODEL may name, so it is the whole
          -- registry — the session machine included. Excluding it would make
          -- `machine = "<the session's own machine>"` a MachineUnknown error,
          -- because 'resolveMachineForCall' validates a supplied name against
          -- exactly this list.
          selectable = Map.keys (regMachines reg)
      routing <- mkSessionRoutingFor uio deps sessionMachine selectable
                   (bootstrapMachine paths reg sid runner mAdoption)
      pure exec { seUIOEnv = (seUIOEnv exec) { uieMachines = routing } }

-- | Bootstrap one machine's capabilities on demand: create its per-session
-- workdir on THAT machine, then build its handle and transport.
--
-- The session id and runner are captured from the caller, so a lazily built
-- exec matches the eagerly built one: the same @<workspace>/workdirs/<sid>@
-- path on a different machine, reached over the same runner.
--
-- Note what this deliberately does NOT do: reuse the session machine's
-- transport. 'CloneDeps' is transport-bound (@cdIsRemote@,
-- @cdPinnedKnownHosts@), so a call routed to machine B gets B's clone deps.
bootstrapMachine
  :: SealPaths
  -> MachineRegistry
  -> SessionId
  -> RemoteRunner
  -> Maybe HostKeyAdoption
  -> MachineName
  -> CloneDeps
  -> IO (Either MachineError (UntrustedIO, CloneDeps))
#if defined(REMOTE_ONLY_UNTRUSTED)
bootstrapMachine _paths reg sid runner _mAdoption name baseDeps = case Map.lookup name (regMachines reg) of
#else
bootstrapMachine paths reg sid runner mAdoption name baseDeps = case Map.lookup name (regMachines reg) of
#endif
  Nothing -> pure (Left (MachineGone name))
#if defined(REMOTE_ONLY_UNTRUSTED)
  -- The hardened build has no local executor, so @local@ cannot be reached
  -- even if a registry somehow offered it. 'enforceRemoteOnly' rejects
  -- allow_localhost = true at boot, so this arm is belt-and-braces.
  Just MtLocal ->
    pure (Left (MachineUnreachable name UrBootstrapFailed))
#else
  Just MtLocal ->
    -- @local@ reached from a session that runs elsewhere: its per-session
    -- workdir is the harness-local one.
    do
      eWd <- ensureSessionWorkdir paths sid
      case eWd of
        Left _ ->
          pure (Left (MachineUnreachable name UrBootstrapFailed))
        Right wsPath ->
          pure (Right ( mkLocalUntrustedIO (WorkspaceRoot wsPath)
                      , baseDeps { cdIsRemote = False } ))
#endif
  Just (MtSsh sshCfg) -> do
    eWd <- ensureRemoteWorkdirAdopting runner mAdoption sid name sshCfg
    case eWd of
      Left _ -> pure (Left (MachineUnreachable name UrBootstrapFailed))
      Right wdText -> case mkRemotePath wdText of
        Left _ -> pure (Left (MachineUnreachable name UrBootstrapFailed))
        Right remotePath ->
          let sshCfg' = sshCfg { scWorkspace = remotePath }
          in pure (Right ( mkRemoteUntrustedIO sshCfg' runner
                         , baseDeps { cdIsRemote = True } ))

-- | Build the routing table a session's turns carry. The session machine is
-- resolved eagerly (its workdir bootstrap already happened in
-- 'mkSessionExec'); others bootstrap lazily on first use.
mkSessionRoutingFor
  :: UntrustedIO
  -> CloneDeps
  -> MachineName
  -> [MachineName]
  -> (MachineName -> CloneDeps -> IO (Either MachineError (UntrustedIO, CloneDeps)))
  -> IO MachineRouting
mkSessionRoutingFor sessionUio sessionDeps sessionMachine selectable bootstrap =
  mkMachineRouting sessionMachine
                   (map SelMachine selectable)
                   bootstrap
                   sessionDeps
    >>= \routing -> seedRouting routing [(sessionMachine, sessionUio, sessionDeps)]

-- | Build the 'SessionExec' for a successful remote workdir bootstrap.
buildRemoteExec :: SshConfig -> Text -> CloneDeps -> RemoteRunner
                -> IO SessionExec
buildRemoteExec sshCfg remoteWdText cloneDeps runner =
  case mkRemotePath remoteWdText of
    Left err -> pure (failClosedSessionExecWithReason cloneDeps
                       ("invalid remote workdir path: " <> err))
    Right remotePath ->
      let sshCfg' = sshCfg { scWorkspace = remotePath }
          wsRoot  = WorkspaceRoot (T.unpack (getRemotePath remotePath))
          uio     = mkRemoteUntrustedIO sshCfg' runner
          uioEnv  = mkTestUIOEnv uio cloneDeps
          wfs     = mkRemoteWorkdirFs uioEnv sshCfg' wsRoot maxScanBytes
      in pure SessionExec
           { seUIOEnv        = uioEnv
           , seWorkdirFs     = wfs
           , seWorkspaceRoot = wsRoot
           }

-- | The fail-closed 'SessionExec': both handles are stubs, the root is
-- 'failClosedRoot'. Used on ANY workdir-creation failure. Returns
-- 'ExecNotImplemented' (no reason) — use 'failClosedSessionExecWithReason'
-- when a descriptive error is available.
failClosedSessionExec :: CloneDeps -> SessionExec
failClosedSessionExec cloneDeps = SessionExec
  { seUIOEnv        = mkTestUIOEnv mkRemoteUntrustedIOStub cloneDeps
  , seWorkdirFs     = mkWorkdirFsStub
  , seWorkspaceRoot = failClosedRoot
  }

-- | Like 'failClosedSessionExec' but the 'UntrustedIO' stub carries a
-- descriptive reason (via 'mkRemoteUntrustedIOStubWithReason'). The model
-- sees *why* every untrusted opcode is failing, not just
-- 'ExecNotImplemented'.
failClosedSessionExecWithReason :: CloneDeps -> Text -> SessionExec
failClosedSessionExecWithReason cloneDeps reason = SessionExec
  { seUIOEnv        = mkTestUIOEnv (mkRemoteUntrustedIOStubWithReason reason) cloneDeps
  , seWorkdirFs     = mkWorkdirFsStub
  , seWorkspaceRoot = failClosedRoot
  }

-- | Did this exec fail closed? (The workdir bootstrap failed and every
-- handle is a stub.) The exec cache uses this to avoid memoizing failures.
isFailClosedSessionExec :: SessionExec -> Bool
isFailClosedSessionExec e = seWorkspaceRoot e == failClosedRoot

-- | Construct the per-session 'UntrustedIO' from the 'SecurityConfig':
--
--   * @mode=local@ (or absent): create the local workdir via
--     'ensureSessionWorkdir' and construct 'mkLocalUntrustedIO' with it
--     as the 'WorkspaceRoot'.
--
--   * @mode=remote@ + remote configured: create the remote workdir via
--     'ensureRemoteSessionWorkdir' (SSH @mkdir -p@), clone the
--     'SshConfig' with @scWorkspace@ = the per-session remote workdir,
--     and construct 'mkRemoteUntrustedIO' with the cloned config.
--
--   * @mode=remote@ + remote absent/incomplete: return the fail-closed
--     stub ('mkRemoteUntrustedIOStub').
--
-- This is the single entry point the wiring sites call — it handles
-- both local and remote, creates the workdir, and returns the handle.
-- On workdir creation failure, returns the fail-closed stub (the session
-- should surface the error and NOT proceed — the wiring site checks the
-- 'WorkdirError' via 'ensureSessionWorkdir' separately if it needs to
-- surface the error to the user).
--
-- Back-compat thin wrapper over 'mkSessionExec' (threads
-- 'mkRealRemoteRunner' and no host-key adoption, preserving EXACT current
-- semantics for callers that haven't been updated yet).
mkSessionUntrustedIO
  :: SealPaths -> SecurityConfig -> SessionId -> IO UntrustedIO
mkSessionUntrustedIO paths secCfg sid =
  uieUntrustedIO . seUIOEnv
    <$> mkSessionExec paths secCfg sid stubCloneDeps mkRealRemoteRunner Nothing
