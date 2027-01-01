{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
-- | Per-session workdir lifecycle: creation, cleanup, and validation.
-- Each session gets a fresh working directory at
-- @~/.seal/cache/workdirs/<session-id>@. The untrusted opcodes' workspace
-- root is this directory, not the cwd.
module Seal.Session.Workdir
  ( WorkdirError (..)
  , withMachineKeyRunner
  , mkVaultArmedRunner
  , withDirectSecret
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
import Control.Monad (when)
import Data.List (isPrefixOf)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.IORef (readIORef)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Directory
  ( canonicalizePath, createDirectoryIfMissing, doesDirectoryExist
  , removeDirectoryRecursive )
import System.FilePath (splitDirectories, (</>))

#if !defined(REMOTE_ONLY_UNTRUSTED)
import Seal.Config.Machines
  ( MachineName, MachineRegistry (..), MachineTarget (..), Selectable (..)
  , localMachineName, machineNameText, resolveRegistryForSecurity
  , secretVaultKey )
#else
import Seal.Config.Machines
  ( MachineName, MachineRegistry (..), MachineTarget (..), Selectable (..)
  , localMachineName, machineNameText, resolveRegistryForSecurity
  , secretVaultKey )
#endif
import Seal.Config.Paths
  ( SealPaths (..), machineKeysDir, sessionWorkdir, workdirsRoot )
import Seal.Security.Vault (VaultHandle (..))
import Seal.Vault.Commands (VaultRuntime (..))
import Seal.Tools.Ssh.Agent
  ( askpassEnvFor, askpassSecretEnv, keyFileNeedsPassphrase, writeMachineAskpassHelper )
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
import Katip qualified as K (ls)
import Katip (Severity (..))
import Seal.Logging.Global (globalLogIO)
import Seal.Tools.Exec.Remote
  (RemoteRunner (..), mkRealRemoteRunner, runRemoteShell)
import Seal.Tools.Args (mkShellCommand)
import Seal.Tools.Exec.Types
  ( MachineKey (..), SshConfig (..), getRemotePath, keyFilePath
  , machineNeedsVaultSecret, mkRemotePath )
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
          res <- runRemoteShell Nothing runner sshCfg cmd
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
          -- The machine may have an encrypted key whose passphrase lives in
          -- the vault. Wrap the runner so every ssh child this session spawns
          -- can decrypt it.
          --
          -- Any configured key may be encrypted, including a supplied one whose
          -- encryption state the pure resolver could not learn. The vault is
          -- read only when a key is configured at all; a keyless session never
          -- touches 'cdVault', which is a deliberate bottom in 'stubCloneDeps'
          -- (a non-Git opcode must never touch the Git credential surface).
          mVault <- if machineNeedsVaultSecret (scKey sshCfg)
                      then readIORef (vrHandleRef (cdVault cloneDeps))
                      else pure Nothing
          eRunner' <- withMachineKeyRunner paths nm mVault sshCfg runner
          case eRunner' of
            Left why -> pure (failClosedSessionExecWithReason cloneDeps why)
            Right runner' -> do
              eRemoteWd <- ensureRemoteSessionWorkdir sshCfg runner' sid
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
                            -- Retry the workdir bootstrap after adoption. Keep
                            -- the askpass-armed runner: an encrypted key is just
                            -- as undecryptable on the retry as on the first.
                            eRetry <- ensureRemoteSessionWorkdir sshCfg runner' sid
                            case eRetry of
                              Left retryErr -> pure (failClosedSessionExecWithReason cloneDeps
                                                      ("remote workdir creation failed after host-key adoption: "
                                                       <> T.pack (show retryErr)))
                              Right remoteWdText -> buildRemoteExec sshCfg remoteWdText cloneDeps runner'
                          other -> pure (failClosedSessionExecWithReason cloneDeps
                                          ("host-key adoption failed: " <> T.pack (show other)))
                Left err -> pure (failClosedSessionExecWithReason cloneDeps
                                   ("remote workdir creation failed: " <> T.pack (show err)))
                -- Hand the session the armed runner, not the original: every
                -- later ssh child must be able to decrypt the key, not just the
                -- one that happened to establish the multiplexed master.
                Right remoteWdText -> buildRemoteExec sshCfg remoteWdText cloneDeps runner'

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

-- | The local arm for an explicitly-resolved @local@ machine: create the
-- harness-local per-session workdir, then build the local exec on it.
--
-- __Why this exists.__ 'mkSessionExecWithRouting' resolves WHICH machine the
-- session recorded, and must then build that machine. 'mkSessionExec' cannot
-- serve the @local@ arm: its "no machine named" path resolves the configured
-- DEFAULT, so in an install whose default is remote a session recorded on
-- @local@ silently got a REMOTE exec while its routing table said @local@.
--
-- The workdir failure text matches 'mkSessionExec''s, so an operator reading
-- the error cannot tell which constructor produced it.
mkLocalExecAt :: SealPaths -> SessionId -> CloneDeps -> IO SessionExec
mkLocalExecAt paths sid cloneDeps = do
  eWd <- ensureSessionWorkdir paths sid
  pure $ case eWd of
    Right wd -> mkLocalExec (WorkspaceRoot wd) cloneDeps
    Left err -> failClosedSessionExecWithReason cloneDeps
                  ("local workdir creation failed: " <> T.pack (show err))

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
        -- Nothing to resolve: leave it to 'mkSessionExec', which resolves the
        -- same way (the configured default) and reports a failure in the
        -- requirements' wording.
        Nothing -> mkSessionExec paths secCfg sid cloneDeps runner mAdoption
        -- __`local`, built as local.__ It must not go through
        -- 'mkSessionExec', whose "no machine named" path resolves the
        -- configured DEFAULT: in an install whose default is a remote machine,
        -- a session recorded on `local` would get a REMOTE exec while its
        -- routing table said `local`, so its calls ran on the default machine
        -- while the transcript named `local`.
        Just MtLocal -> mkLocalExecAt paths sid cloneDeps
        Just (MtSsh sshCfg) -> do
          -- Arm the askpass seam for this machine's key, if any, before the
          -- bootstrap: the first ssh child is the one that decrypts it.
          let machineName = fromMaybe localMachineName mName
          mVault <- if machineNeedsVaultSecret (scKey sshCfg)
                      then readIORef (vrHandleRef (cdVault cloneDeps))
                      else pure Nothing
          eRunner' <- withMachineKeyRunner paths machineName mVault sshCfg runner
          case eRunner' of
            Left why -> pure (failClosedSessionExecWithReason cloneDeps why)
            Right runner' -> do
              eRemoteWd <- ensureRemoteWorkdirAdopting runner' mAdoption sid machineName sshCfg
              case eRemoteWd of
                Left why -> pure (failClosedSessionExecWithReason cloneDeps why)
                Right remoteWdText -> buildRemoteExec sshCfg remoteWdText cloneDeps runner'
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
bootstrapMachine paths reg sid runner mAdoption name baseDeps = case Map.lookup name (regMachines reg) of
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
    -- A machine reached lazily on a cross-machine call needs the same askpass
    -- arm as the session machine; 'baseDeps' carries the vault runtime.
    mVault <- if machineNeedsVaultSecret (scKey sshCfg)
                then readIORef (vrHandleRef (cdVault baseDeps))
                else pure Nothing
    eRunner' <- withMachineKeyRunner paths name mVault sshCfg runner
    case eRunner' of
      Left _ -> pure (Left (MachineUnreachable name UrAuthRejected))
      Right runner' -> do
        eWd <- ensureRemoteWorkdirAdopting runner' mAdoption sid name sshCfg
        case eWd of
          Left _ -> pure (Left (MachineUnreachable name UrBootstrapFailed))
          Right wdText -> case mkRemotePath wdText of
            Left _ -> pure (Left (MachineUnreachable name UrBootstrapFailed))
            Right remotePath ->
              let sshCfg' = sshCfg { scWorkspace = remotePath }
              in pure (Right ( mkRemoteUntrustedIO sshCfg' runner'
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

-- | Wrap a 'RemoteRunner' so that a machine key held in the vault is available
-- to every @ssh@ child it spawns.
--
-- This is where the two halves of the encrypted-key path meet. 'sshExecArgv'
-- names the keyfile with @-i@ (and pins exclusivity); the passphrase that
-- decrypts it lives in the vault and is needed in the environment of the @ssh@
-- process, which a pure argv builder cannot read. So the lookup happens here,
-- at the exec seam, once per transport build rather than once per call.
--
-- @BatchMode=yes@ /is/ an obstacle: on OpenSSH 9.6p1 (Ubuntu 24.04) @ssh@ does
-- not consult @SSH_ASKPASS@ while batch mode is on, even with
-- @SSH_ASKPASS_REQUIRE=force@, so an encrypted key was never decrypted and
-- every connection fell back to "Permission denied". The wrapped runner
-- therefore turns batch mode off for the calls that carry a passphrase and
-- pins @PreferredAuthentications=publickey@, so the only thing the helper can
-- ever be asked for is the key's passphrase — never a login password.
--
-- The cases:
--
--   * No secret ('MkNone'): nothing to decrypt, return @Right runner@.
--   * A secret, vault open and present: return a runner whose @ssh@ children
--     see the askpass environment.
--   * A key, but the vault is closed or the secret is gone: return @Right
--     runner@. ssh then reports its own "incorrect passphrase" rather than a
--     harness-invented message, and this path never writes anything to disk.
--   * A password machine with no stored password: return @Left@ and let the
--     caller fail closed, instead of spawning ssh in a mode that would prompt a
--     terminal that is not there.
--
-- The vault key is 'secretVaultKey': a 'MkGenerated' carries its own, a
-- 'MkSupplied' falls back to the machine's name (the pure resolver cannot tell
-- an encrypted supplied key from an unencrypted one), and 'MkPassword' names
-- the password entry.
withMachineKeyRunner
  :: SealPaths
  -> MachineName
  -> Maybe VaultHandle
  -> SshConfig
  -> RemoteRunner
  -> IO (Either Text RemoteRunner)
withMachineKeyRunner paths name mVault sshCfg runner =
  case (scKey sshCfg, secretVaultKey name (scKey sshCfg)) of
    -- No secret: 'MkNone'. Nothing to decrypt.
    (_, Nothing) -> pure (Right runner)
    (key, Just vaultKey) -> case mVault of
      -- A secret is configured but the vault is closed.
      Nothing
        | isPassword key -> pure (Left noSecretMsg)
        | otherwise -> do
            required <- keyNeedsPassphrase' key
            when required $ globalLogIO WarningS (K.ls
              ("[machine key] a key is configured but the vault is closed, so the "
                 <> "passphrase under \"" <> vaultKey <> "\" cannot be read"))
            pure (Right runner)
      Just vh -> do
        eSecret <- vhGet vh vaultKey
        case eSecret of
          Left _
            | isPassword key -> pure (Left noSecretMsg)
            | otherwise -> do
                required <- keyNeedsPassphrase' key
                when required $ globalLogIO WarningS (K.ls
                  ("[machine key] no stored passphrase under \"" <> vaultKey
                     <> "\"; ssh will be unable to decrypt this machine's key"))
                pure (Right runner)
          Right bytes -> do
            armed <- armRunner paths (TE.decodeUtf8Lenient bytes) runner
            globalLogIO NoticeS (K.ls
              ("[machine key] " <> T.pack (fromMaybe "?" (keyFilePath (scKey sshCfg)))
                 <> " -> askpass armed"))
            pure (Right armed)
  where
    isPassword = \case
      MkPassword _ -> True
      _            -> False
    keyNeedsPassphrase' = \case
      MkNone          -> pure False
      MkPassword _    -> pure True
      k'              -> maybe (pure False) keyFileNeedsPassphrase (keyFilePath k')
    noSecretMsg =
      "this machine signs in with a password, but no password is stored for it. "
        <> "Add one in the machine's settings."

-- | Build a runner that arms itself from the vault on every call.
--
-- For a long-lived handle that outlives the vault: the file explorer is built
-- once at gateway boot from a bare 'mkRealRemoteRunner' and was never armed at
-- all. On a machine whose ssh key has a passphrase that is a silent failure —
-- it only shows when ssh must decrypt the key, which is exactly when the
-- multiplexed master is saturated and ssh falls back to a direct dial.
--
-- The vault handle is read from @getVault@ PER CALL rather than captured once:
-- the vault can be opened or reopened after this runner is built (the setup
-- endpoints write a fresh handle into the ref at any time), and a captured
-- 'Nothing' would leave the runner unarmed for the process's life.
--
-- This looks the secret up itself rather than calling 'withMachineKeyRunner',
-- because that function probes the key file with @ssh-keygen@ whenever a key
-- is configured and no secret is stored — a subprocess per explorer request on
-- a perfectly healthy machine with an unencrypted key. The place a secret
-- lives still comes from 'secretVaultKey', the same owner both paths use, so
-- the two cannot disagree about where to look.
--
-- When no vault is open, or no secret is stored, the call runs UNARMED rather
-- than failing: an unencrypted key needs no secret, and refusing here would
-- break the common case that works today.
--
-- @runRemoteBytes@ and @runRemoteStream@ are left as the base runner's: they
-- take no env overrides, so 'armRunner' passes them through too, and arming
-- them here would only write the askpass helper once per chunk of a download
-- for no effect. (That they cannot be armed at all is the gap #505's follow-up
-- records; it is not this change.)
mkVaultArmedRunner
  :: SealPaths
  -> MachineName
  -> IO (Maybe VaultHandle)
  -> SshConfig
  -> RemoteRunner
  -> RemoteRunner
mkVaultArmedRunner paths name getVault sshCfg base =
  RemoteRunner
    { runRemote      = \mSink argv ->
        armed (\r -> runRemote r mSink argv)
    , runRemoteStdin = \mSink argv stdinBytes ->
        armed (\r -> runRemoteStdin r mSink argv stdinBytes)
    , runRemoteStdinEnv = \mSink extra argv stdinBytes ->
        armed (\r -> runRemoteStdinEnv r mSink extra argv stdinBytes)
    , runRemoteEnv   = \mSink extra argv ->
        armed (\r -> runRemoteEnv r mSink extra argv)
    , runRemoteBytes = runRemoteBytes base
    , runRemoteStream = runRemoteStream base
    }
  where
    -- Arm for THIS call when a secret is stored; otherwise run the base runner
    -- unchanged.
    armed :: (RemoteRunner -> IO a) -> IO a
    armed act =
      case secretVaultKey name (scKey sshCfg) of
        -- No key, or a key with no secret: nothing to decrypt.
        Nothing -> act base
        Just vaultKey -> do
          mVault <- getVault
          case mVault of
            Nothing -> act base
            Just vh -> do
              eSecret <- vhGet vh vaultKey
              case eSecret of
                Left _ -> act base
                Right bytes -> do
                  armedRunner <- armRunner paths (TE.decodeUtf8Lenient bytes) base
                  act armedRunner

-- | Arm a base runner with a secret that is already in hand (a typed password
-- for one probe). Writes nothing to the vault.
withDirectSecret :: SealPaths -> Text -> RemoteRunner -> IO RemoteRunner
withDirectSecret = armRunner

-- | Attach the askpass environment to every env-taking runner seam. Shared by
-- the stored-secret and one-shot-secret paths so they cannot drift.
armRunner :: SealPaths -> Text -> RemoteRunner -> IO RemoteRunner
armRunner paths secret runner = do
  let helper = machineKeysDir paths </> "askpass"
      overrides = askpassEnvFor helper ++ askpassSecretEnv secret
      -- Overrides merged over the inherited environment, so a child sees the
      -- askpass variables in addition to whatever it already had.
      withOverrides extra = extra ++ overrides
      -- ssh ignores SSH_ASKPASS under BatchMode=yes. Turning it off is safe:
      -- the secret comes from the helper, not a terminal, and the password arm
      -- has no BatchMode=yes to flip at all.
      allowAskpass = concatMap $ \a -> case a of
        "BatchMode=yes" ->
          ["BatchMode=no", "-o", "PreferredAuthentications=publickey"]
        _ -> [a]
  writeMachineAskpassHelper helper
  pure runner
    { runRemote      = \mSink argv ->
        runRemoteEnv runner mSink (withOverrides []) (allowAskpass argv)
    , runRemoteStdin = \mSink argv stdinBytes ->
        runRemoteStdinEnv runner mSink (withOverrides []) (allowAskpass argv) stdinBytes
    , runRemoteStdinEnv = \mSink extra argv stdinBytes ->
        runRemoteStdinEnv runner mSink (withOverrides extra) (allowAskpass argv) stdinBytes
    , runRemoteEnv   = \mSink extra argv ->
        runRemoteEnv runner mSink (withOverrides extra) (allowAskpass argv)
    , runRemoteBytes = runRemoteBytes runner
    , runRemoteStream = runRemoteStream runner
    }
