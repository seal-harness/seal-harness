{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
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

data WorkdirError
  = WdMkdirFailed FilePath Text
  | WdRemoteMkdirFailed Text
  | WdInvalidSessionId Text
  | WdNotUnderWorkdirsRoot FilePath
  deriving stock (Eq, Show)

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
        then pure (Right ())
        else do
          canonWd <- canonicalizePath wdPath
          canonRoot <- canonicalizePath wdRoot
          if not (splitDirectories canonRoot `isPrefixOf` splitDirectories canonWd)
            then pure (Left (WdNotUnderWorkdirsRoot canonWd))
            else do
              eResult <- try (removeDirectoryRecursive canonWd) :: IO (Either IOException ())
              pure $ case eResult of
                Left ioErr -> Left (WdMkdirFailed canonWd (T.pack (show ioErr)))
                Right _   -> Right ()

remoteSessionWorkdirPath :: SshConfig -> SessionId -> Text
remoteSessionWorkdirPath sshCfg sid =
  getRemotePath (scWorkspace sshCfg) <> "/workdirs/" <> sessionIdText sid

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

failClosedRoot :: WorkspaceRoot
failClosedRoot = WorkspaceRoot "/nonexistent-workdir-fail-closed"

data SessionExec = SessionExec
  { seUIOEnv        :: UIOEnv
  , seWorkdirFs     :: WorkdirFs
  , seWorkspaceRoot :: WorkspaceRoot
  }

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
                Right remoteWdText -> buildRemoteExec sshCfg remoteWdText cloneDeps runner'

  where
    hostText cfg = case scHost cfg of
      h -> T.pack (show h)

#if !defined(REMOTE_ONLY_UNTRUSTED)
localRouting :: UntrustedIO -> CloneDeps -> MachineRouting
localRouting uio cloneDeps =
  mkStaticRouting localMachineName [(localMachineName, uio, cloneDeps)]
#endif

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

mkLocalExecAt :: SealPaths -> SessionId -> CloneDeps -> IO SessionExec
mkLocalExecAt paths sid cloneDeps = do
  eWd <- ensureSessionWorkdir paths sid
  pure $ case eWd of
    Right wd -> mkLocalExec (WorkspaceRoot wd) cloneDeps
    Left err -> failClosedSessionExecWithReason cloneDeps
                  ("local workdir creation failed: " <> T.pack (show err))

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
      let resolvedName = case mMachine of
            Just n  -> Just n
            Nothing -> regDefault reg
      case resolvedName of
        Nothing -> mkSessionExecWithRouting reg Nothing Nothing
        Just name -> case Map.lookup name (regMachines reg) of
          Nothing -> pure (failClosedSessionExecWithReason cloneDeps
                            ("execution machine " <> machineNameText name
                              <> " is not configured"))
          Just target -> mkSessionExecWithRouting reg (Just name) (Just target)
  where
    mkSessionExecWithRouting reg mName mTarget = do
      exec <- case mTarget of
        Nothing -> mkSessionExec paths secCfg sid cloneDeps runner mAdoption
        -- __`local`, built as local.__ It must not go through
        -- 'mkSessionExec', whose "no machine named" path resolves the
        -- configured DEFAULT: in an install whose default is a remote machine,
        -- a session recorded on `local` would get a REMOTE exec while its
        -- routing table said `local`, so its calls ran on the default machine
        -- while the transcript named `local`.
        Just MtLocal -> mkLocalExecAt paths sid cloneDeps
        Just (MtSsh sshCfg) -> do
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
          selectable = Map.keys (regMachines reg)
      routing <- mkSessionRoutingFor uio deps sessionMachine selectable
                   (bootstrapMachine paths reg sid runner mAdoption)
      pure exec { seUIOEnv = (seUIOEnv exec) { uieMachines = routing } }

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
  Just MtLocal ->
    pure (Left (MachineUnreachable name UrBootstrapFailed))
#else
  Just MtLocal ->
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

failClosedSessionExec :: CloneDeps -> SessionExec
failClosedSessionExec cloneDeps = SessionExec
  { seUIOEnv        = mkTestUIOEnv mkRemoteUntrustedIOStub cloneDeps
  , seWorkdirFs     = mkWorkdirFsStub
  , seWorkspaceRoot = failClosedRoot
  }

failClosedSessionExecWithReason :: CloneDeps -> Text -> SessionExec
failClosedSessionExecWithReason cloneDeps reason = SessionExec
  { seUIOEnv        = mkTestUIOEnv (mkRemoteUntrustedIOStubWithReason reason) cloneDeps
  , seWorkdirFs     = mkWorkdirFsStub
  , seWorkspaceRoot = failClosedRoot
  }

isFailClosedSessionExec :: SessionExec -> Bool
isFailClosedSessionExec e = seWorkspaceRoot e == failClosedRoot

mkSessionUntrustedIO
  :: SealPaths -> SecurityConfig -> SessionId -> IO UntrustedIO
mkSessionUntrustedIO paths secCfg sid =
  uieUntrustedIO . seUIOEnv
    <$> mkSessionExec paths secCfg sid stubCloneDeps mkRealRemoteRunner Nothing

withMachineKeyRunner
  :: SealPaths
  -> MachineName
  -> Maybe VaultHandle
  -> SshConfig
  -> RemoteRunner
  -> IO (Either Text RemoteRunner)
withMachineKeyRunner paths name mVault sshCfg runner =
  case (scKey sshCfg, secretVaultKey name (scKey sshCfg)) of
    (_, Nothing) -> pure (Right runner)
    (key, Just vaultKey) -> case mVault of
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
    armed :: (RemoteRunner -> IO a) -> IO a
    armed act =
      case secretVaultKey name (scKey sshCfg) of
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

withDirectSecret :: SealPaths -> Text -> RemoteRunner -> IO RemoteRunner
withDirectSecret = armRunner

armRunner :: SealPaths -> Text -> RemoteRunner -> IO RemoteRunner
armRunner paths secret runner = do
  let helper = machineKeysDir paths </> "askpass"
      overrides = askpassEnvFor helper ++ askpassSecretEnv secret
      withOverrides extra = extra ++ overrides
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
