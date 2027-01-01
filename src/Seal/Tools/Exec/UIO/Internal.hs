{-# LANGUAGE GeneralizedNewtypeDeriving #-}
-- 'UntrustedIO' handle (+ the Git 'CloneDeps' surface) internally; the only
-- IO an opcode can perform is the lifted 'UntrustedIO'/'CloneDeps' surface.
-- NO 'MonadIO' — a bare 'liftIO'\/'IO' action in an opcode body typed
-- @UIO OpResult@ won't compile. Constructed ONLY by 'mkLocalUIO'/
-- 'mkUIOStub'; the constructor + 'unUIO' + 'runUIO' +
-- 'UIOEnv' are unexported. 'runUIOWithEnv' is exported to the dispatcher +
-- 'WorkdirFs' (NOT to opcode modules — W6 grep check).
--
-- This turns the \"don't import 'System.Directory'\/don't shell out in
-- opcodes\" convention into a **type-level guarantee**, categorically
-- eliminating future local\/remote parity gaps: there is one construction
-- path per mode, and the only IO an untrusted opcode can perform is the
-- 'UIO'-lifted 'UntrustedIO' (+ 'CloneDeps') surface.
-- | Internal module: exports the 'UIO' constructor, 'unUIO', 'UIOEnv', and
-- all internals. Imported ONLY by 'Seal.Tools.Exec.UIO' (the restricted
-- re-export) and 'Seal.Tools.Exec.UIOGit' (the Git 'CloneDeps' surface).
-- NEVER imported by opcode modules — the W6 grep check asserts no
-- @Seal.Tools.Exec.UIO.Internal@ reference in @src\/Seal\/ISA\/Ops\/@.
module Seal.Tools.Exec.UIO.Internal
  ( UIO (..)
  , UIOEnv (..)
  , mkLocalUIO
  , mkUIOStub
  , runUIOWithEnv
  , mkTestUIOEnv
  , mkTestUIOEnvWith
  , uioRead
  , uioWrite
  , uioPatch
  , uioShellExec
  , uioBinExec
  , uioProcessList
  , uioProcessKill
  , uioSearchFiles
  , uioBinExecEnv
  , uioBinExecGitEnv
  , uioLiftIO
  , uioUntrustedIO
  , uioOutputSink
  , WriteMode (..)
  , UntrustedErr (..)
  , renderUntrustedErr
  , mkLocalUntrustedIO
  , mkRemoteUntrustedIOStub
  ) where

import Control.Monad.IO.Class (liftIO)
import Control.Monad.Reader (ReaderT, ask, asks, runReaderT)
import Data.ByteString (ByteString)
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Config.Machines (MachineName, mkMachineName)
import Seal.Security.Path (WorkspaceRoot)
import Seal.SourceControl.Clone (CloneDeps)
import Seal.Tools.Exec.Machine
  ( MachineRouting, mkStaticRouting )
import Seal.Text.LineFile (LineWindow)
import Seal.Tools.Args (BinArg, BinName, SearchPattern, ShellCommand)
import Seal.Tools.Exec.Types (RemotePath)
import Seal.Tools.OutputLog (OutputSink)
import Seal.Tools.Exec.Capture (CaptureSpec, ExecOutput)
import Seal.Tools.Exec.UntrustedIO
  ( UntrustedIO
  , WriteMode (..)
  , UntrustedErr (..)
  , renderUntrustedErr
  , mkLocalUntrustedIO
  , mkRemoteUntrustedIOStub
  )
import Seal.Tools.Exec.UntrustedIO qualified as UIORec
  ( uioReadFile, uioWriteFile, uioPatchFile, uioShellExec, uioBinExec
  , uioProcessList, uioProcessKill, uioSearchFiles
  , uioBinExecEnv, uioBinExecGitEnv )

newtype UIO a = UIO { unUIO :: ReaderT UIOEnv IO a }
  deriving newtype (Functor, Applicative, Monad)

data UIOEnv = UIOEnv
  { uieUntrustedIO :: !UntrustedIO
  , uieCloneDeps   :: !CloneDeps
  , uieMachines    :: !MachineRouting
  , uieOutputSink  :: !(Maybe OutputSink)
  }

runUIOWithEnv :: UIOEnv -> UIO a -> IO a
runUIOWithEnv env (UIO action) = runReaderT action env

mkTestUIOEnv :: UntrustedIO -> CloneDeps -> UIOEnv
mkTestUIOEnv uio deps = mkTestUIOEnvWith uio deps (singletonRoutingFor uio deps)

singletonRoutingFor :: UntrustedIO -> CloneDeps -> MachineRouting
singletonRoutingFor uio deps =
  mkStaticRouting testSessionName [(testSessionName, uio, deps)]

-- | The singleton session machine's name. Not @local@: @local@ is reserved and
-- must not be constructible via 'mkMachineName'.
testSessionName :: MachineName
testSessionName =
  either (\e -> error ("Seal.Tools.Exec.UIO.Internal: " <> T.unpack e)) id
    (mkMachineName (T.pack "default"))

mkTestUIOEnvWith :: UntrustedIO -> CloneDeps -> MachineRouting -> UIOEnv
mkTestUIOEnvWith u d r = UIOEnv u d r Nothing

mkLocalUIO :: WorkspaceRoot -> CloneDeps -> UIO a -> IO a
mkLocalUIO wsRoot cloneDeps action =
  let uio = mkLocalUntrustedIO wsRoot
      env = UIOEnv uio cloneDeps (singletonRoutingFor uio cloneDeps) Nothing
  in runUIOWithEnv env action

mkUIOStub :: CloneDeps -> UIO a -> IO a
mkUIOStub cloneDeps action =
  let env = UIOEnv mkRemoteUntrustedIOStub cloneDeps (singletonRoutingFor mkRemoteUntrustedIOStub cloneDeps) Nothing
  in runUIOWithEnv env action

uioRead :: RemotePath -> Int -> UIO (Either UntrustedErr LineWindow)
uioRead rp scanBytes = UIO $ do
  env <- ask
  liftIO' (UIORec.uioReadFile (uieUntrustedIO env) rp scanBytes)

uioWrite :: RemotePath -> Text -> WriteMode -> Int
         -> UIO (Either UntrustedErr Int)
uioWrite rp content mode ceiling' = UIO $ do
  env <- ask
  liftIO' (UIORec.uioWriteFile (uieUntrustedIO env) rp content mode ceiling')

uioPatch :: RemotePath -> Text -> UIO (Either UntrustedErr ())
uioPatch rp patch = UIO $ do
  env <- ask
  liftIO' (UIORec.uioPatchFile (uieUntrustedIO env) rp patch)

uioShellExec :: ShellCommand -> Maybe RemotePath
             -> UIO (Either UntrustedErr Text)
uioShellExec cmd mCwd = UIO $ do
  env <- ask
  liftIO' (UIORec.uioShellExec (uieUntrustedIO env) (uieOutputSink env) cmd mCwd)

uioBinExec :: CaptureSpec -> BinName -> [BinArg] -> Maybe RemotePath
           -> UIO (Either UntrustedErr ExecOutput)
uioBinExec cs bin bargs mCwd = UIO $ do
  env <- ask
  liftIO' (UIORec.uioBinExec (uieUntrustedIO env) (uieOutputSink env) cs bin bargs mCwd)

uioProcessList :: UIO (Either UntrustedErr Text)
uioProcessList = UIO $ do
  env <- ask
  liftIO' (UIORec.uioProcessList (uieUntrustedIO env) (uieOutputSink env))

uioProcessKill :: Int -> UIO (Either UntrustedErr ())
uioProcessKill pid = UIO $ do
  env <- ask
  liftIO' (UIORec.uioProcessKill (uieUntrustedIO env) (uieOutputSink env) pid)

uioSearchFiles :: SearchPattern -> Maybe RemotePath -> Int
               -> UIO (Either UntrustedErr Text)
uioSearchFiles pat mPath limit = UIO $ do
  env <- ask
  liftIO' (UIORec.uioSearchFiles (uieUntrustedIO env) (uieOutputSink env) pat mPath limit)

uioBinExecEnv :: [(String, String)] -> CaptureSpec -> BinName -> [BinArg]
              -> Maybe RemotePath -> UIO (Either UntrustedErr ExecOutput)
uioBinExecEnv extras cs bin bargs mCwd = UIO $ do
  env <- ask
  liftIO' (UIORec.uioBinExecEnv (uieUntrustedIO env) (uieOutputSink env) extras cs bin bargs mCwd)

uioBinExecGitEnv :: [(String, String)] -> Maybe ByteString -> CaptureSpec
                 -> BinName -> [BinArg] -> Maybe RemotePath
                 -> UIO (Either UntrustedErr ExecOutput)
uioBinExecGitEnv extras mKnownHosts cs bin bargs mCwd = UIO $ do
  env <- ask
  liftIO' (UIORec.uioBinExecGitEnv (uieUntrustedIO env) (uieOutputSink env) extras mKnownHosts cs bin bargs mCwd)

liftIO' :: IO a -> ReaderT UIOEnv IO a
liftIO' = liftIO

uioLiftIO :: IO a -> UIO a
uioLiftIO = UIO . liftIO'

uioUntrustedIO :: UIO UntrustedIO
uioUntrustedIO = UIO $ asks uieUntrustedIO

uioOutputSink :: UIO (Maybe OutputSink)
uioOutputSink = UIO $ asks uieOutputSink
