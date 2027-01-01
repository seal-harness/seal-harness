{-# LANGUAGE LambdaCase        #-}
{-# LANGUAGE OverloadedStrings #-}
-- | The unified capability handle for Untrusted opcodes. Every side-effecting
-- operation an untrusted tool call can perform is a method on this type.
-- Opcode modules never import 'System.Process', 'System.Directory', or
-- 'System.Posix' — they call these methods. The constructor is NOT exported;
-- the two smart constructors ('mkLocalUntrustedIO', 'mkRemoteUntrustedIO')
-- are the only way to obtain one.
--
-- Security properties preserved by construction:
--
--   * Capability scoping (spec §4/§8): a Trusted opcode has no 'UntrustedIO'
--     in scope — it cannot call any of these methods (compile error).
--   * SafePath confinement: file methods take a 'RemotePath' (a
--     workspace-relative path) and internally 'mkSafePath' /
--     'mkSafePathForWrite' (local arm) or 'mkSafePathRemote' (remote arm).
--     The caller never sees a raw 'FilePath'.
--   * Bounded: read/write/search methods carry operator ceilings.
--   * Validated argv: shell/bin/search methods take validated newtypes
--     ('ShellCommand', 'BinName', 'BinArg', 'SearchPattern'), never raw
--     'Text'.
--
-- The local arm is implemented via the existing 'System.Process' /
-- 'System.Directory' code (lifted out of 'Seal.Tools.Exec.Local' and the
-- opcode modules). The remote arm is implemented over SSH (Option A in the
-- plan: file IO piped over the SSH channel's stdin/stdout; commands via
-- the existing 'RemoteRunner'). SafePath is validated LOCALLY before any
-- SSH call so a @..@ escape is rejected before the network is touched.
module Seal.Tools.Exec.UntrustedIO
  ( UntrustedIO (..)
  , ProgramSpec (..)
  , WriteMode (..)
  , UntrustedErr (..)
  , renderUntrustedErr
  , mkLocalUntrustedIO
  , mkRemoteUntrustedIO
  , mkRemoteUntrustedIOFromRunner
  , mkRemoteUntrustedIOStub
  , mkRemoteUntrustedIOStubWithReason
  , lineWindowFromText
  , buildRgCmd
  , shellQuote
  , renderEnvPrefix
  , mergeEnv
  , logExecDebug
  , secretEnvKeys
  , redactEnv
  ) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race, wait, withAsync)
import Control.Exception (IOException, bracket, catch, try)
import Control.Monad (unless, void)
import Data.ByteString qualified as BS
import Data.ByteString (ByteString)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, isJust, isNothing)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Directory
  ( canonicalizePath, createDirectoryIfMissing, getFileSize, removeFile
  , renameFile )
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath (isAbsolute, (</>))
import GHC.IO.Handle (hDuplicate)
import System.IO (Handle, hClose, hFileSize, openBinaryFile, IOMode (ReadMode))
import System.IO.Error (isAlreadyExistsError)
import System.Posix.Files
  ( getFileStatus, getSymbolicLinkStatus, isDirectory, isRegularFile )
import System.Posix.IO
  ( OpenFileFlags (..), OpenMode (..), createPipe, defaultFileFlags, fdToHandle
  , openFd )
import System.Process
  ( CreateProcess (..), StdStream (..), proc, waitForProcess
  )

import Seal.Attachment
  ( UploadName, attachmentBytesCeiling, uploadNameText, uploadRelPath, uploadsDir )
import Seal.Security.Path
  ( PathError (..), SafePath, WorkspaceRoot (..), getSafePath, mkSafePath
  , mkSafePathForWrite
  , mkSafePathRemote
  , mkSafePathAllowAbs, mkSafePathForWriteAllowAbs, mkSafePathRemoteAllowAbs
  )
import Seal.Logging.Global (globalLogIO)
import Seal.Text.LineFile
  ( LineWindow (..) )
import Seal.Tools.Args
  ( BinArg, BinName, SearchPattern, ShellCommand
  , mkShellCommand, textBinArg, textBinName, textSearchPattern, textShellCommand
  )
import Seal.Tools.Exec.Proc
  ( drainCharsBoundedTo, readToSink, withManagedProcess )
import Seal.Cron.Program (ProgramExit (..), ProgramOutcome (..))
import Seal.Tools.OutputLog (OutputSink (..))
import Seal.Tools.Exec.Capture
  ( CaptureOutput (..), CaptureResult (..), CaptureRole (..), CaptureSpec (..)
  , ExecOutput (..), captureBaseName, emptyCaptureResult, noCapture
  , relativizeCapturePath, renderCapture, resolveToken )
import Seal.Tools.Exec.Remote
  ( RemoteRunner (..), runRemoteShell
  , runRemoteStdin, sshExecArgv, sshExecArgvForwarding
  )
import Seal.Tools.Exec.Types
  ( ExecError (..), RemotePath, SshConfig (..), getRemotePath
  , formatExitResult
  )

import Katip (Severity (..))
import Katip qualified as K (ls)

-- | The unified capability handle. Each field is an IO action the opcode
-- calls; the smart constructors wire the local or remote implementation.
-- The constructor is NOT exported — only the smart constructors are.
--
-- File methods take a 'RemotePath' (a workspace-relative path). Internally
-- each arm re-anchors the path against its own 'WorkspaceRoot' and runs
-- the lexical + (local arm) canonical confinement check. The remote arm
-- uses 'mkSafePathRemote' (lexical-only — the file lives on the remote
-- machine, so no local 'canonicalizePath').
-- | A validated program run for a cron schedule: the program, its literal
-- argv words, an absolute working directory and the time limit in seconds.
-- Every field is already validated by its smart constructor or by the
-- runner's own resolution, and the working directory is a canonical
-- absolute path the operator chose (not a SafePath — the cron runner is the
-- only caller, and a source assertion in HardenedBuildSpec pins that).
data ProgramSpec = ProgramSpec
  { psProgram :: !BinName
  , psArgs    :: ![BinArg]
  , psWorkdir :: !FilePath
  , psLimit   :: !Int
  } deriving stock (Eq, Show)

data UntrustedIO = UntrustedIO
  { uioReadFile    :: RemotePath -> Int -> IO (Either UntrustedErr LineWindow)
    -- ^ Read a workspace-relative file as a 'LineWindow' (line-oriented,
    -- paged, bounded by the operator scan-byte ceiling). Returns the
    -- window (the opcode renders it via 'renderWindow') or a structured
    -- error. The path is validated + confined internally.

  , uioWriteFile   :: RemotePath -> Text -> WriteMode -> Int
                   -> IO (Either UntrustedErr Int)
    -- ^ Write or append content to a workspace-relative file. The
    -- @operatorWriteCeiling@ is the hard upper bound on bytes written per
    -- call; the capability rejects content above the ceiling with
    -- 'UeBounded' (the opcode may pre-check, but the capability is the
    -- authoritative bound). Returns bytes written. The path is validated
    -- + confined internally.

  , uioPatchFile   :: RemotePath -> Text -> IO (Either UntrustedErr ())
    -- ^ Apply a unified diff to a workspace-relative file. Read (cat) →
    -- apply the diff in-process (the pure 'applyUnifiedDiff') → write
    -- atomically (temp + rename on the target plane). Returns '()' or
    -- a structured error.

  , uioShellExec   :: Maybe OutputSink -> ShellCommand -> Maybe RemotePath
                   -> IO (Either UntrustedErr Text)
    -- ^ Run a validated shell command (single arg to @/bin/sh -c@), with
    -- an optional SafePath-confined cwd. Returns stdout (+ exit
    -- annotation) or a structured error.

  , uioBinExec     :: Maybe OutputSink -> CaptureSpec -> BinName -> [BinArg] -> Maybe RemotePath
                   -> IO (Either UntrustedErr ExecOutput)
    -- ^ Run a named binary (no shell, fixed argv) with an optional cwd,
    -- capturing the streams the 'CaptureSpec' names. A relative 'RemotePath'
    -- is SafePath-confined to the workspace root; an absolute one is passed
    -- through verbatim (not confined). 'noCapture' reproduces the previous
    -- behaviour exactly.

  , uioProcessList :: Maybe OutputSink -> IO (Either UntrustedErr Text)
    -- ^ List processes on the untrusted plane (bounded output).

  , uioProcessKill :: Maybe OutputSink -> Int -> IO (Either UntrustedErr ())
    -- ^ Kill a process by PID (validated positive integer) on the
    -- untrusted plane.

  , uioSearchFiles :: Maybe OutputSink -> SearchPattern -> Maybe RemotePath -> Int
                   -> IO (Either UntrustedErr Text)
    -- ^ Search workspace files for a pattern (@rg -n -- <pattern>
    -- <path>@). The path defaults to the workspace root. The result
    -- count is bounded by the operator ceiling. Returns matching lines
    -- or error.

  , uioShellExecEnv :: Maybe OutputSink -> [(String, String)] -> ShellCommand -> Maybe RemotePath
                   -> IO (Either UntrustedErr Text)
    -- ^ Like 'uioShellExec' but with env overrides MERGED over the
    -- inherited environment (local arm) / @env VAR=val@-prefixed into the
    -- command string (remote arm — portable: @ssh -A@ only forwards the
    -- agent socket; @SendEnv@/@SetEnv@ need server @AcceptEnv@ which is
    -- @none@ by default). Used by the git-credential opcodes to inject
    -- @SSH_AUTH_SOCK@ / @GIT_SSH_COMMAND@ for deploy-key ops (the
    -- forwarded agent + pinned @known_hosts@, never the key bytes).

  , uioShellExecGitEnv :: Maybe OutputSink -> [(String, String)] -> Maybe BS.ByteString
                   -> ShellCommand -> Maybe RemotePath
                   -> IO (Either UntrustedErr Text)
    -- ^ Like 'uioShellExecEnv' but with an optional @known_hosts@
    -- content payload for the REMOTE deploy-key path. When the content
    -- is 'Just' the remote arm: (1) writes it to a remote temp file via
    -- @ssh ... -- tee <path>@, (2) rewrites @GIT_SSH_COMMAND@ in the
    -- extras to add @UserKnownHostsFile=<remote temp path>@, (3) uses
    -- @ssh -A@ (agent forwarding) so the remote @git@ can sign via the
    -- forwarded @SSH_AUTH_SOCK@, (4) strips @SSH_AUTH_SOCK@ /
    -- @SSH_AGENT_PID@ from the @env@ prefix (the forwarded socket
    -- replaces them), (5) cleans up the remote temp file after. The
    -- local arm ignores the content (the local temp file is already
    -- written by 'resolveCloneTarget') + delegates to
    -- 'uioShellExecEnv'. Used by 'cloneWithCredential' + 'runGitCommand'
    -- for deploy-key ops (the only credential kind that needs the
    -- agent + known_hosts).

  , uioBinExecEnv :: Maybe OutputSink -> [(String, String)] -> CaptureSpec -> BinName -> [BinArg]
                 -> Maybe RemotePath
                 -> IO (Either UntrustedErr ExecOutput)
    -- ^ Like 'uioBinExec' but with env overrides (same merge strategy as
    -- 'uioShellExecEnv') and an optional cwd. Used by the PAT clone path
    -- (@http.extraHeader@ is an argv element, but the env override is
    -- still needed for @GIT_TERMINAL_PROMPT=0@).

  , uioBinExecGitEnv :: Maybe OutputSink -> [(String, String)] -> Maybe BS.ByteString
                   -> CaptureSpec -> BinName -> [BinArg] -> Maybe RemotePath
                   -> IO (Either UntrustedErr ExecOutput)
    -- ^ Like 'uioBinExecEnv' but with optional @known_hosts@ content for
    -- the REMOTE deploy-key path (mirrors 'uioShellExecGitEnv'). The
    -- local arm delegates to 'uioBinExecEnv' (ignoring the content). The
    -- remote arm uses @ssh -A@ (agent forwarding) + strips
    -- @SSH_AUTH_SOCK@ / @SSH_AGENT_PID@ from the remote env prefix (the
    -- forwarded socket replaces them). Used by BIN_EXEC when the binary
    -- is @git@ and the cwd is inside a registered repo with a deploy-key
    -- credential.

  , uioWriteUpload :: UploadName -> BS.ByteString
                   -> IO (Either UntrustedErr Text)
    -- ^ Store a file a person attached to a message as
    -- @uploads/<name>@ in the workspace and return that relative path. The
    -- @uploads@ folder is created when missing and must not be a symlink;
    -- the file is created exclusively, so an existing file is never
    -- overwritten and a symlink is never followed. Content above
    -- 'attachmentBytesCeiling' is refused with 'UeBounded'.

  , uioReadUpload :: UploadName -> Int -> IO (Either UntrustedErr BS.ByteString)
    -- ^ Read @uploads/<name>@ from the workspace, refusing a file larger
    -- than the given number of bytes with 'UeBounded'.

  , uioProgramRun :: Maybe OutputSink -> ProgramSpec -> IO (Either UntrustedErr ProgramOutcome)
    -- ^ Run a cron schedule's program: no shell, literal argv, the given
    -- working directory, a single attempt bounded by 'psLimit' seconds.
    -- Keeps the first 4,000 code points of stdout and the exact code-point
    -- total, and reports the exit or the timeout. One caller by design:
    -- 'Seal.Cron.Runner' (pinned by a source assertion in
    -- HardenedBuildSpec). The remote arm and the stubs return
    -- 'UeExec ExecNotImplemented' — a cron program runs on the machine Seal
    -- runs on, and nowhere else.
  }

-- | Write mode for 'uioWriteFile': truncate + create (@'WMWrite'@, the
-- default) or append.
data WriteMode = WMWrite | WMAppend
  deriving stock (Eq, Show)

-- | The structured error an 'UntrustedIO' method returns. Wraps the
-- path-error, the bounded-overflow, and the executor-layer errors so the
-- opcode can render a single, consistent error message.
data UntrustedErr
  = UePath PathError
    -- ^ SafePath confinement failed (blocked name, @..@ escape, missing
    -- parent, symlink escape).
  | UeBounded Int
    -- ^ The call exceeded the operator ceiling (write/read/search). The
    -- 'Int' is the ceiling for the error message.
  | UeExec ExecError
    -- ^ The executor failed (remote unreachable, host-key mismatch, not
    -- implemented).
  | UeIo Text
    -- ^ An otherwise-uncategorized IO error (caught 'IOException',
    -- rendered as 'Text').
  deriving stock (Eq, Show)

-- | Render an 'UntrustedErr' as a human-readable 'Text' for the opcode's
-- 'orParts' (the model-visible error message).
renderUntrustedErr :: UntrustedErr -> Text
renderUntrustedErr = \case
  UePath pe   -> "path error: " <> T.pack (show pe)
  UeBounded n -> "content exceeds operator ceiling (" <> T.pack (show n) <> " bytes)"
  UeExec ee   -> renderExecError ee
  UeIo msg    -> "io error: " <> msg

-- | Render an 'ExecError' as a human-readable 'Text'. The structured
-- 'ExecError' ADT's 'Show' instance gives compact names like
-- @"ExecRemoteUnreachable"@; this function expands them to full sentences
-- so the model + user sees the /meaning/, not the constructor name.
renderExecError :: ExecError -> Text
renderExecError = \case
  ExecNotAllowed -> "operation not allowed by the operator policy"
  ExecLocalNotPermittedForUntrusted -> "local execution not permitted for untrusted opcodes in this configuration"
  ExecRemoteRequired -> "remote execution is required but no remote SSH backend is configured"
  ExecRemoteUnreachable -> "SSH connection to the remote execution host failed (unreachable or authentication failed)"
  -- Naming the distinction for the model too: "the key was refused" is
  -- actionable, "unreachable" sends it chasing the wrong thing.
  ExecAuthFailed why -> "the remote host refused our credentials: " <> why
  ExecHostKeyMismatch -> "REMOTE HOST KEY MISMATCH — the remote host's key has changed. This is a hard security failure; never bypassed."
  ExecHostKeyUnknown -> "the remote host's key is not in known_hosts. Add it manually or use host-key adoption."
  ExecNotImplemented -> "the execution backend is not available (not implemented)"
  ExecNotImplementedReason reason -> "the execution backend is not available: " <> reason

-- ---------------------------------------------------------------------------
-- The local arm
-- ---------------------------------------------------------------------------

-- | The local untrusted executor. Workspace files live on the local FS;
-- commands run via @/bin/sh -c@ (shell) or @proc@ (bin). Absent under
-- @-f remote-only-untrusted@.
mkLocalUntrustedIO :: WorkspaceRoot -> UntrustedIO
mkLocalUntrustedIO wsRoot =
  -- The workdir root itself, resolved once as the SafePath for @.@. This
  -- is the single source of truth for the \"untrusted opcodes share one
  -- workspace root\" invariant: 'uioShellExec' / 'uioBinExec' default to
  -- it when the caller omits a cwd, so every opcode agrees on the same
  -- root without any opcode needing to remember to pass it.
  let wsRootPath = case mkSafePathRemote wsRoot "." of
        Right sp -> getSafePath sp
        Left _   -> "/nonexistent-workdir-fail-closed"
  in UntrustedIO
  { uioReadFile = \rp scanBytes -> do
      let rel = T.unpack (getRemotePath rp)
      eSafe <- mkSafePathAllowAbs wsRoot rel
      case eSafe of
        Left pe  -> pure (Left (UePath pe))
        Right sp -> do
          -- Bounded read: read at most scanBytes from the file, decode to
          -- Text, split to lines, build a LineWindow covering all read
          -- lines. The 'lwTruncated' flag is set when the file exceeds the
          -- scan ceiling (the read stopped before EOF). This matches the
          -- remote arm's 'lineWindowFromText' — both arms return the same
          -- shape, and the opcode does the offset/limit windowing purely.
          eContent <- try (readBoundedLocal (getSafePath sp) scanBytes)
                        :: IO (Either IOException (BS.ByteString, Bool))
          pure $ case eContent of
            Left ioErr   -> Left (UeIo (T.pack (show ioErr)))
            Right (bs, truncated) ->
              -- When truncated, the trailing partial line (no newline) is
              -- NOT counted as a complete line — matching the original
              -- 'readLineWindow' semantics (lwTotal is a lower bound). When
              -- not truncated, 'T.lines' counts a trailing partial line
              -- (matching Data.Text.lines).
              let txt = TE.decodeUtf8Lenient bs
                  rawLines = T.lines txt
                  -- Drop the trailing partial line if truncated AND it has
                  -- no newline (i.e. it's a partial). T.lines splits on \n;
                  -- a trailing partial line is one where the original bytes
                  -- didn't end with \n.
                  endsWithNl = not (BS.null bs) && BS.last bs == 0x0A
                  ls = if truncated && not endsWithNl
                         then init rawLines   -- drop the partial
                         else rawLines
                  n = length ls
              in Right LineWindow
                   { lwLines     = ls
                   , lwStart     = 0
                   , lwEnd       = n
                   , lwTotal     = n
                   , lwHasMore   = truncated
                   , lwTruncated = truncated
                   }
  , uioWriteFile = \rp content mode ceiling' -> do
      let rel       = T.unpack (getRemotePath rp)
          byteCount = BS.length (TE.encodeUtf8 content)
      if byteCount > ceiling'
        then pure (Left (UeBounded ceiling'))
        else do
          eSafe <- mkSafePathForWriteAllowAbs wsRoot rel
          case eSafe of
            Left pe  -> pure (Left (UePath pe))
            Right sp -> do
              eUnit <- try (writeLocal sp content mode) :: IO (Either IOException ())
              pure $ case eUnit of
                Left ioErr -> Left (UeIo (T.pack (show ioErr)))
                Right _    -> Right byteCount
  , uioPatchFile = \rp patch -> do
      let rel = T.unpack (getRemotePath rp)
      eSafe <- mkSafePathAllowAbs wsRoot rel
      case eSafe of
        Left pe  -> pure (Left (UePath pe))
        Right sp -> patchLocal sp patch
  , uioShellExec = \mSink cmd mCwd ->
      let argv = ["/bin/sh", "-c", T.unpack (textShellCommand cmd)]
      in case mCwd of
           Nothing -> runLocalFixedArgv mSink wsRoot False argv (Just wsRootPath)
           Just rp -> case mkSafePathRemote wsRoot (T.unpack (getRemotePath rp)) of
             Left pe  -> pure (Left (UePath pe))
             Right sp -> runLocalFixedArgv mSink wsRoot False argv (Just (getSafePath sp))
  , uioBinExec = \mSink cs bin bargs mCwd ->
      let argv = T.unpack (textBinName bin) : map (T.unpack . textBinArg) bargs
      in case resolveBinCwd wsRoot mCwd of
           Left pe       -> pure (Left (UePath pe))
           Right cwdAbs -> runLocalFixedArgvEnv mSink wsRoot True cs argv (Just cwdAbs) []
  , uioProcessList = \mSink ->
      case mkShellCommand "ps -o pid=,cmd=" of
        Left _   -> pure (Left (UeExec ExecNotImplemented))
        Right sh -> uioShellExec (mkLocalUntrustedIO wsRoot) mSink sh Nothing
  , uioProcessKill = \mSink pid ->
      case mkShellCommand ("kill " <> T.pack (show pid)) of
        Left _   -> pure (Left (UeExec ExecNotImplemented))
        Right sh -> do
          res <- uioShellExec (mkLocalUntrustedIO wsRoot) mSink sh Nothing
          pure (const (Right ()) =<< res)
  , uioSearchFiles = \mSink pat mPath _limit -> do
      let mRel = maybe "" (T.unpack . getRemotePath) mPath
      case mkSafePathRemote wsRoot mRel of
        Left pe  -> pure (Left (UePath pe))
        Right sp -> case mkShellCommand (buildRgCmd pat (Just sp)) of
          Left _   -> pure (Left (UeExec ExecNotImplemented))
          Right sh -> uioShellExec (mkLocalUntrustedIO wsRoot) mSink sh Nothing
  , uioShellExecEnv = \mSink extras cmd mCwd ->
      let argv = ["/bin/sh", "-c", T.unpack (textShellCommand cmd)]
      in case mCwd of
           Nothing -> fmap (fmap eoInline) (runLocalFixedArgvEnv mSink wsRoot False noCapture argv (Just wsRootPath) extras)
           Just rp -> case mkSafePathRemote wsRoot (T.unpack (getRemotePath rp)) of
             Left pe  -> pure (Left (UePath pe))
             Right sp -> fmap (fmap eoInline) (runLocalFixedArgvEnv mSink wsRoot False noCapture argv (Just (getSafePath sp)) extras)
  , uioShellExecGitEnv = \mSink extras _knownHosts cmd mCwd ->
      -- Local arm: the known_hosts temp file is already written by
      -- resolveCloneTarget (cdIsRemote=False path); ignore the content
      -- + delegate to uioShellExecEnv.
      uioShellExecEnv (mkLocalUntrustedIO wsRoot) mSink extras cmd mCwd
  , uioBinExecEnv = \mSink extras cs bin bargs mCwd ->
      let argv = T.unpack (textBinName bin) : map (T.unpack . textBinArg) bargs
      in case resolveBinCwd wsRoot mCwd of
           Left pe       -> pure (Left (UePath pe))
           Right cwdAbs -> runLocalFixedArgvEnv mSink wsRoot True cs argv (Just cwdAbs) extras
  , uioBinExecGitEnv = \mSink extras _mKnownHosts cs bin bargs mCwd ->
      -- Local arm: the known_hosts temp file is already written by
      -- resolveCloneTarget (cdIsRemote=False path); ignore the content
      -- + delegate to uioBinExecEnv (the spec survives the delegation).
      uioBinExecEnv (mkLocalUntrustedIO wsRoot) mSink extras cs bin bargs mCwd
  , uioWriteUpload = writeUploadLocal wsRoot
  , uioReadUpload = readUploadLocal wsRoot
  , uioProgramRun = runLocalProgram
  }

-- | Build the @rg@ command string from a validated 'SearchPattern' + an
-- optional workspace-relative path (anchored to the workspace root, not
-- the remote user's home CWD). Defaults to the workspace root itself.
-- Both the pattern and the path are 'shellQuote'-d so a pattern
-- containing spaces (e.g. @Recent Sessions@) or a single quote is passed
-- to @rg@ as a single argv token, not word-split by the shell.
buildRgCmd :: SearchPattern -> Maybe SafePath -> Text
buildRgCmd pat mSafePath =
  T.pack ("rg -n -- " <> shellQuote (T.unpack (textSearchPattern pat))
          <> " " <> shellQuote (maybe "." getSafePath mSafePath))

-- | Read at most @maxBytes@ from a local file. Returns the bytes read and
-- a 'Bool' indicating whether the file was truncated (the file is larger
-- than @maxBytes@ — the read stopped at the ceiling).
readBoundedLocal :: FilePath -> Int -> IO (BS.ByteString, Bool)
readBoundedLocal path maxBytes = do
  bs <- BS.readFile path
  let len = BS.length bs
  if len <= maxBytes
    then pure (bs, False)
    else pure (BS.take maxBytes bs, True)

-- | Write content to the local FS via the validated 'SafePath'. The temp
-- file + rename is used for @'WMWrite'@ so the write is atomic (a crash
-- mid-write leaves the old file intact); @'WMAppend'@ appends directly
-- (the file already exists or is created fresh by 'BS.appendFile').
writeLocal :: SafePath -> Text -> WriteMode -> IO ()
writeLocal sp content mode =
  let path  = getSafePath sp
      bytes = TE.encodeUtf8 content
  in case mode of
       WMAppend -> BS.appendFile path bytes
       WMWrite  -> do
         let tmp = path <> ".seal-write-tmp"
         BS.writeFile tmp bytes
         renameFile tmp path

-- | The local arm of 'uioWriteUpload'. The @uploads@ folder is created
-- inside the workspace and checked with @lstat@ (a symlink planted there is
-- refused, not followed); the target then goes through 'mkSafePathForWrite'
-- and is opened with @O_CREAT|O_EXCL|O_NOFOLLOW@, so the call can neither
-- overwrite an existing file nor write through a link.
writeUploadLocal :: WorkspaceRoot -> UploadName -> BS.ByteString -> IO (Either UntrustedErr Text)
writeUploadLocal wsRoot@(WorkspaceRoot root) name bytes
  | BS.length bytes > attachmentBytesCeiling = pure (Left (UeBounded attachmentBytesCeiling))
  | otherwise = do
      eDir <- try prepareDir :: IO (Either IOException (Maybe FilePath))
      case eDir of
        Left ioErr -> pure (Left (UeIo (T.pack (show ioErr))))
        Right (Just bad) -> pure (Left (UePath (PathEscapesWorkspace bad)))
        Right Nothing -> do
          eSafe <- mkSafePathForWrite wsRoot (T.unpack rel)
          case eSafe of
            Left pe -> pure (Left (UePath pe))
            Right sp -> do
              let flags = defaultFileFlags { exclusive = True, nofollow = True, creat = Just 0o600 }
              eWrite <- try (do
                fd <- openFd (getSafePath sp) WriteOnly flags
                h <- fdToHandle fd
                BS.hPut h bytes
                hClose h) :: IO (Either IOException ())
              pure $ case eWrite of
                Left ioErr
                  | isAlreadyExistsError ioErr -> Left (UeIo "an upload with this name already exists")
                  | otherwise -> Left (UeIo (T.pack (show ioErr)))
                Right () -> Right rel
  where
    rel = uploadRelPath name
    prepareDir = do
      canonRoot <- canonicalizePath root
      let dir = canonRoot </> T.unpack uploadsDir
      createDirectoryIfMissing False dir
      st <- getSymbolicLinkStatus dir
      pure (if isDirectory st then Nothing else Just dir)

-- | The local arm of 'uioReadUpload': confined by 'mkSafePath', opened
-- without following a final symlink, and refused when over the limit.
readUploadLocal :: WorkspaceRoot -> UploadName -> Int -> IO (Either UntrustedErr BS.ByteString)
readUploadLocal wsRoot name limit = do
  eSafe <- mkSafePath wsRoot (T.unpack (uploadRelPath name))
  case eSafe of
    Left pe -> pure (Left (UePath pe))
    Right sp -> do
      eRead <- try (do
        fd <- openFd (getSafePath sp) ReadOnly defaultFileFlags { nofollow = True }
        h <- fdToHandle fd
        size <- hFileSize h
        r <- if size > fromIntegral limit
          then pure Nothing
          else Just <$> BS.hGet h (fromIntegral size)
        hClose h
        pure r) :: IO (Either IOException (Maybe BS.ByteString))
      pure $ case eRead of
        Left ioErr -> Left (UeIo (T.pack (show ioErr)))
        Right Nothing -> Left (UeBounded limit)
        Right (Just bs) -> Right bs

-- | Printed by the remote upload command only after the file is complete.
uploadStoredMarker :: Text
uploadStoredMarker = "seal-upload-stored"

-- | The remote arm of 'uioWriteUpload': one SSH call with the bytes on
-- stdin. @set -C@ (noclobber) makes the shell create the file exclusively;
-- the folder must be a real directory, not a symlink. The marker is printed
-- only when every step succeeded.
writeUploadRemote :: SshConfig -> RemoteRunner -> UploadName -> BS.ByteString -> IO (Either UntrustedErr Text)
writeUploadRemote sshCfg runner name bytes
  | BS.length bytes > attachmentBytesCeiling = pure (Left (UeBounded attachmentBytesCeiling))
  | otherwise =
      case ( mkSafePathRemote (wsRootFromCfg sshCfg) (T.unpack uploadsDir)
           , mkSafePathRemote (wsRootFromCfg sshCfg) (T.unpack (uploadRelPath name)) ) of
        (Left pe, _) -> pure (Left (UePath pe))
        (_, Left pe) -> pure (Left (UePath pe))
        (Right dirSp, Right fileSp) -> do
          let dir = shellQuote (getSafePath dirSp)
              file = shellQuote (getSafePath fileSp)
              cmd = T.pack ("set -C && mkdir -p " <> dir
                            <> " && test -d " <> dir <> " && test ! -L " <> dir
                            <> " && cat > " <> file
                            <> " && printf '%s' " <> T.unpack uploadStoredMarker)
          res <- runRemoteStdin runner Nothing (sshExecArgv sshCfg cmd) bytes
          pure $ case res of
            Left e -> Left (UeExec e)
            Right out
              | T.strip out == uploadStoredMarker -> Right (uploadRelPath name)
              | otherwise -> Left (UeIo ("could not store " <> uploadNameText name <> " on the execution machine"))

-- | The remote arm of 'uioReadUpload': @head -c@ one byte past the limit,
-- so an oversized file is noticed without transferring it all.
readUploadRemote :: SshConfig -> RemoteRunner -> UploadName -> Int -> IO (Either UntrustedErr BS.ByteString)
readUploadRemote sshCfg runner name limit =
  case mkSafePathRemote (wsRootFromCfg sshCfg) (T.unpack (uploadRelPath name)) of
    Left pe -> pure (Left (UePath pe))
    Right sp -> do
      let cmd = T.pack ("head -c " <> show (limit + 1) <> " -- " <> shellQuote (getSafePath sp))
      res <- runRemoteStream runner (sshExecArgv sshCfg cmd) (\h -> BS.hGet h (limit + 1))
      pure $ case res of
        Left e -> Left (UeExec e)
        Right bs
          | BS.length bs > limit -> Left (UeBounded limit)
          | otherwise -> Right bs

-- | The argv for @patch(1)@, excluding nothing: the program name, the
-- flags, and the target path.
--
-- Every flag is deliberate and was cross-checked against GNU patch 2.7.6 and
-- 2.8 and BSD patch 2.0-12u11 (macOS), because CI runs Linux and macOS and the
-- remote plane may run either:
--
--   * @--batch@ — never prompt. Without it, a patch whose header names no
--     existing file makes @patch@ ask @File to patch:@ on stdin, which for an
--     opcode is a hang.
--   * @--fuzz=0@ — no fuzz factor. GNU's default fuzz is 2, which applies a
--     hunk whose context does NOT match and still exits 0 (verified). That is
--     precisely the silent-corruption failure this opcode exists to avoid.
--   * @--ignore-whitespace@ — the one tolerance worth keeping. It costs
--     nothing and cannot let a hunk land where it does not belong.
--   * @-p0@ — the diff names the file with no leading path components. The
--     explicit path argument overrides the header anyway.
--   * @--no-backup-if-mismatch@ — no @.orig@ litter in the agent's workspace.
--   * @-r -@ — discard rejects instead of writing @.rej@ files. A failed patch
--     leaves the target untouched; the reason comes back on stderr.
--   * @--@ — the target path is user-derived, so end option parsing. This is
--     what stops a path beginning with @-@ from being read as a flag.
patchArgv :: FilePath -> [String]
patchArgv target =
  [ "patch", "--batch", "--fuzz=0", "--ignore-whitespace"
  , "-p0", "--no-backup-if-mismatch", "-r", "-", "--", target
  ]

-- | Reject anything that is not a single file's unified diff.
--
-- The explicit target path does confine the edit: @patch@ applies every hunk
-- to the file it was told about, and a second @--- @ header in the same patch
-- does NOT reach the file it names (verified on GNU and BSD). Relying on that
-- would mean depending on @patch@'s argument-precedence rules rather than on
-- our own check, and a multi-file patch silently applying to one file is
-- confusing besides. Refuse it up front.
singleFilePatch :: Text -> Either Text ()
singleFilePatch patch
  | T.null (T.strip patch) = Left "the patch is empty"
  | headers > 1 =
      Left ("the patch touches " <> T.pack (show headers)
            <> " files; FILE_PATCH applies one file at a time. Split it into "
            <> "one patch per file (each needs its own FILE_PATCH call).")
  | otherwise = Right ()
  where
    headers = length [ () | l <- T.lines patch, "--- " `T.isPrefixOf` l ]

-- | Apply a unified diff to the local file at the validated 'SafePath' by
-- delegating to @patch(1)@ with the diff on stdin.
--
-- The file is never read into this process. That matters beyond memory: the
-- previous in-process applier read the whole file and wrote it back, so any
-- truncation on the read path silently became file corruption on the write
-- path. @patch@ edits the file itself and is atomic (temp + rename).
--
-- On failure the target is left untouched and @patch@'s own diagnosis is
-- returned, so the model sees which hunk failed and why instead of a generic
-- error.
patchLocal :: SafePath -> Text -> IO (Either UntrustedErr ())
patchLocal sp patch =
  case singleFilePatch patch of
    Left err -> pure (Left (UeIo err))
    Right () -> do
      res <- runLocalStdin Nothing (patchArgv (getSafePath sp)) (TE.encodeUtf8 patch)
      pure $ case res of
        Left err                  -> Left err
        Right (ExitSuccess, _, _) -> Right ()
        Right (ExitFailure n, out, err) ->
          Left (UeIo (patchFailure (T.pack (show n)) out err))

-- | Render a failed @patch@ run for the model: its stderr if it said
-- anything, else its stdout, else just the status.
patchFailure :: Text -> Text -> Text -> Text
patchFailure code out err
  | not (T.null (T.strip err)) = T.strip err
  | not (T.null (T.strip out)) = T.strip out
  | otherwise = "patch failed with exit code " <> code

-- | Read the exit status out of the remote arm's formatted output.
--
-- 'runRemote' folds a non-zero exit into the text as @[exit code: N]@
-- ('formatExitResult') rather than returning the status, because most opcodes
-- only want to show the model what a command printed. @patch@ is different:
-- its exit status IS the outcome, and a failed hunk still prints
-- @patching file …@ on stdout. So parse the annotation back out.
--
-- @Nothing@ means the remote @patch@ exited 0 (success); @Just msg@ is the
-- failure to report.
patchExitAnnotation :: Text -> Maybe Text
patchExitAnnotation out = case status of
    Nothing  -> Nothing
    Just "0" -> Nothing
    Just n   -> Just (patchFailure n body errText)
  where
    marker = "\n[exit code: "
    (body, rest) = T.breakOn marker out
    status
      | T.null rest = Nothing
      | otherwise   =
          Just (T.takeWhile (/= ']') (T.drop (T.length marker) rest))
    -- 'patch' explains failed hunks on stderr, which the remote arm appends
    -- after stdout; keeping the tail preserves that text.
    errText = rest

-- | Run a fixed-argv program locally, capturing stdout + stderr as Text.
-- @treat127AsMissing@: a 127 exit maps to 'Left ExecNotImplemented'
-- (the binary is not on PATH) when True; otherwise 127 is a normal
-- command-not-found failure, returned via 'Right' with the exit code
-- annotation. Any 'IOException' becomes 'Left ExecNotImplemented'.
-- No env overrides — delegates to 'runLocalFixedArgvEnv' with @[]@.
runLocalFixedArgv
  :: Maybe OutputSink -> WorkspaceRoot -> Bool -> [String] -> Maybe String
  -> IO (Either UntrustedErr Text)
runLocalFixedArgv mSink wsRoot treat127AsMissing argv mCwd =
  fmap (fmap eoInline)
       (runLocalFixedArgvEnv mSink wsRoot treat127AsMissing noCapture argv mCwd [])

-- | Run a fixed-argv program locally with @stdin@ fed from a 'ByteString',
-- returning the child's raw 'ExitCode' alongside its stdout and stderr.
--
-- This is the local counterpart of the remote arm's @runRemoteStdin@. It
-- exists for FILE_PATCH: @patch(1)@ reads the diff from stdin, and piping it
-- means the unified diff never has to be written anywhere -- in particular
-- never to a temporary file inside the agent's workspace.
--
-- Unlike 'runLocalFixedArgvEnv' this reports the 'ExitCode' rather than folding
-- it into an @[exit code: N]@ annotation, and that difference is load-bearing
-- for @patch@: a failed hunk exits non-zero while still printing
-- @patching file …@ on stdout, and a malformed patch exits 2. Treating
-- "produced some output" as success would report an unpatched file as patched.
runLocalStdin
  :: Maybe OutputSink -> [String] -> ByteString
  -> IO (Either UntrustedErr (ExitCode, Text, Text))
runLocalStdin mSink argv stdinBytes = do
  let (program, args) = case argv of
        (p : as) -> (p, as)
        []       -> error "runLocalStdin: empty argv (unreachable)"
  logExecDebug "[local stdin]" argv Nothing []
  inherited <- getEnvironment
  let cp = (proc program args)
             { std_in = CreatePipe, std_out = CreatePipe, std_err = CreatePipe
             , env = Just inherited
             , create_group = True
             }
  res <- try @IOException
         (withManagedProcess cp $ \ph mIn hOut hErr -> do
            case mIn of
              Nothing  -> pure ()
              Just hIn -> BS.hPut hIn stdinBytes >> hClose hIn
            (out, _) <- readToSink mSink hOut 50_000
            (err, _) <- readToSink mSink hErr 50_000
            ec  <- waitForProcess ph
            pure (ec, out, err))
  pure $ case res of
    Left ioErr -> Left (UeIo (T.pack (show ioErr)))
    Right t    -> Right t

-- | Run a fixed-argv program locally with env overrides. The @extras@
-- are MERGED over the inherited environment ('getEnvironment'): the
-- process inherits the harness env (PATH, HOME, etc.) plus the overrides
-- (e.g. @SSH_AUTH_SOCK@, @GIT_SSH_COMMAND@, @GIT_TERMINAL_PROMPT=0@). This
-- is the local-arm env-override seam (W2) — the secret-free auth env for
-- deploy-key ops. The overrides are NEVER secret bytes (only paths +
-- non-secret values); the secret lives only in the forwarded agent's
-- memory.
runLocalFixedArgvEnv
  :: Maybe OutputSink -> WorkspaceRoot -> Bool -> CaptureSpec -> [String] -> Maybe String
  -> [(String, String)]
  -> IO (Either UntrustedErr ExecOutput)
runLocalFixedArgvEnv mSink wsRoot treat127AsMissing cs argv mCwd extras
  | csCapture cs == CaptureNone && isNothing (csStdin cs) = plain
  | otherwise = capturing
  where
    (program, args) = case argv of
      (p : as) -> (p, as)
      []       -> error "runLocalFixedArgvEnv: empty argv (unreachable)"

    -- The unchanged path (requirement 13): no capture, no stdin redirection.
    -- Keeps the bounded reads and the success shape (bare stdout, no exit
    -- annotation) exactly as before.
    plain = do
      logExecDebug "[local]" argv mCwd extras
      inherited <- getEnvironment
      let env' = Just (mergeEnv inherited extras)
          cp = (proc program args)
                  { std_in = NoStream, std_out = CreatePipe, std_err = CreatePipe
                  , cwd = mCwd, env = env', create_group = True }
      res <- try @IOException
             (withManagedProcess cp $ \ph _mIn mOut mErr -> do
                (out, _) <- readToSink mSink mOut 50_000
                (err, _) <- readToSink mSink mErr 50_000
                ec  <- waitForProcess ph
                pure (ec, out, err))
      pure $ case res of
        Left _ioErr                     -> Left (UeExec ExecNotImplemented)
        Right (ExitSuccess, out, _)     -> Right (ExecOutput out emptyCaptureResult 0)
        Right (ExitFailure 127, _, _)
          | treat127AsMissing           -> Left (UeExec ExecNotImplemented)
        Right (ExitFailure n, out, err) ->
          Right (ExecOutput (formatExitResult n out err) emptyCaptureResult n)

    capturing = do
      logExecDebug "[local]" argv mCwd extras
      inherited <- getEnvironment
      let env' = Just (mergeEnv inherited extras)
      eIn <- localStdin wsRoot (csStdin cs)
      case eIn of
        Left e -> pure (Left e)
        Right mInH -> do
          eFiles <- openCaptureFiles wsRoot cs
          case eFiles of
            Left e -> pure (Left e)
            Right files -> bracket (pure files) closeCaptureFiles $ \fs -> do
              -- The capture handles are opened before the child runs and closed
              -- after, so the timeout path (a cancellation path) cannot leak
              -- them. 'createProcess' returns Nothing for a stream fed by
              -- UseHandle, which is why withManagedProcess takes Maybe.
              (stdOutStream, stdErrStream) <- captureStreams cs fs
              res <- try @IOException
                     (withManagedProcess
                        ((proc program args)
                          { std_in  = maybe NoStream UseHandle mInH
                          , std_out = stdOutStream
                          , std_err = stdErrStream
                          , cwd = mCwd, env = env', create_group = True })
                        (\ph _mInH mOutH mErrH -> do
                           -- Order matters, and getting it wrong is silent:
                           -- the child's writes land only after it exits, so
                           -- sizes and pipe reads must follow waitForProcess.
                           -- (Reading first reported 0 bytes for every stream.)
                           ec <- waitForProcess ph
                           (outTxt, mOutCr) <- readOne mSink wsRoot cs fs (cfOut fs) mOutH
                           (errTxt, mErrCr) <-
                             if cfCombined fs
                               -- One file holds both streams; naming it once
                               -- and reporting one size is what the reply shows.
                               then pure ("", mOutCr)
                               else readOne mSink wsRoot cs fs (cfErr fs) mErrH
                           pure (ec, outTxt, mOutCr, errTxt, mErrCr)))
              pure $ case res of
                Left _ioErr -> Left (UeExec ExecNotImplemented)
                Right (ExitFailure 127, _, _, _, _)
                  | treat127AsMissing -> Left (UeExec ExecNotImplemented)
                Right (ec, outTxt, mOutCr, errTxt, mErrCr) ->
                  let code = case ec of ExitSuccess -> 0; ExitFailure n -> n
                      cr = CaptureResult (csCapture cs) mOutCr mErrCr
                  in Right (ExecOutput (renderCapture cr outTxt errTxt code) cr code)

-- ---------------------------------------------------------------------------
-- Local capture: opening, redirecting, reading back
-- ---------------------------------------------------------------------------

-- | The handles a capturing exec opened, so cleanup closes exactly those.
data CaptureFiles = CaptureFiles
  { cfOut :: Maybe (Handle, FilePath)   -- ^ the file this stream is written to
  , cfErr :: Maybe (Handle, FilePath)   -- ^ stderr's own file (Nothing in
                                        --   combined mode or when not captured)
  , cfCombined :: Bool
  , cfPipe :: Maybe (IORef Handle)      -- ^ combined mode: the shared pipe's
                                        --   read end, filled in when the streams
                                        --   are built (it cannot exist before)
  }

-- | Whether a stream is redirected to a file for this spec.
capturesOut, capturesErr :: CaptureSpec -> Bool
capturesOut cs = csCapture cs `elem` [CaptureStdout, CaptureBoth, CaptureBothCombined]
capturesErr cs = csCapture cs `elem` [CaptureStderr, CaptureBoth, CaptureBothCombined]

-- | Open the capture file(s) this spec needs, creating @<workdir>/tmp@ first.
--
-- The order matters: 'mkSafePathForWriteAllowAbs' canonicalizes the parent and
-- fails with 'PathDoesNotExist' when it is missing, so resolving @tmp/x@ before
-- @tmp/@ exists fails on the first capture in a fresh workdir.
--
-- Each file is opened @O_CREAT|O_EXCL|O_NOFOLLOW@ at @0600@. A collision is a
-- refusal (requirements amendment A1), never a retry and never a clobber.
openCaptureFiles :: WorkspaceRoot -> CaptureSpec -> IO (Either UntrustedErr CaptureFiles)
openCaptureFiles wsRoot cs
  | not (capturesOut cs) && not (capturesErr cs) =
      pure (Right (CaptureFiles Nothing Nothing False Nothing))
  | otherwise = do
      eTmp <- ensureTmpDir wsRoot
      case eTmp of
        Left e -> pure (Left e)
        Right tmpDir -> do
          tok <- resolveToken cs
          let combined = csCapture cs == CaptureBothCombined
              outRole = if combined then RoleCombined else RoleOut
              mOutName = if capturesOut cs || combined
                           then Just (captureBaseName outRole tok) else Nothing
              mErrName = if capturesErr cs && not combined
                           then Just (captureBaseName RoleErr tok) else Nothing
          -- Open stdout's file (if any), then stderr's. A failure on the
          -- second removes the first, so no orphan names a half-made pair.
          eOut <- openMaybe tmpDir mOutName
          case eOut of
            Left e -> pure (Left e)
            Right mOut -> do
              eErr <- openMaybe tmpDir mErrName
              case eErr of
                Left e -> do
                  case mOut of
                    Nothing      -> pure ()
                    Just (h, fp) -> hClose h >> removeIfExists fp
                  pure (Left e)
                Right mErr -> do
                  pipeRef <- if combined
                               then Just <$> newIORef (error "unset")
                               else pure Nothing
                  pure (Right (CaptureFiles mOut mErr combined pipeRef))
  where
    openMaybe _ Nothing = pure (Right Nothing)
    openMaybe dir (Just n) = fmap Just <$> openCaptureFile dir n

-- | Read one stream after the child has exited.
--
-- Three cases, and they differ in *where the bytes went*, not in formatting:
--
--   * combined  — the child wrote into the shared pipe, so stream it into the
--     capture file and count the bytes as they are copied;
--   * captured  — the child wrote straight into our file, so its length is the
--     size (measured now that every write has landed);
--   * uncaptured — read the pipe, bounded, exactly as before.
readOne
  :: Maybe OutputSink -> WorkspaceRoot -> CaptureSpec -> CaptureFiles
  -> Maybe (Handle, FilePath) -> Maybe Handle
  -> IO (Text, Maybe (Text, Integer))
readOne mSink wsRoot cs fs mTarget mH
  | cfCombined fs, Just (hTarget, path) <- mTarget = do
      -- Combined: one pipe, one file, read and counted exactly once. The
      -- caller runs this for stdout only (see the call site); stderr's fields
      -- are set from the same values so the record still describes one file.
      mPipe <- traverse readIORef (cfPipe fs)
      n <- maybe (pure 0) (\hIn -> streamToFile mSink hIn hTarget) mPipe
      hClose hTarget
      pure ("", Just (relativizeCapturePath (wsRootPath' wsRoot) path, n))
  | capturesStream cs mTarget, Just (hTarget, path) <- mTarget = do
      -- The child wrote through a dup of this handle; close ours (flushing
      -- anything still buffered) and stat the path, which is the file the
      -- reply will name. Reading the size from the path rather than the handle
      -- also means a later writer (a backgrounded grandchild) cannot make our
      -- number disagree with the path the model will open.
      hClose hTarget
      n <- getFileSize path
      pure ("", Just (relativizeCapturePath (wsRootPath' wsRoot) path, n))
  | otherwise = do
      (txt, _) <- readToSink mSink mH 50_000
      pure (txt, Nothing)

-- | Is this stream redirected for this spec? 'mTarget' is 'Just' exactly when
-- the executor opened a file for it.
capturesStream :: CaptureSpec -> Maybe (Handle, FilePath) -> Bool
capturesStream _ (Just _) = True
capturesStream _ Nothing  = False

wsRootPath' :: WorkspaceRoot -> FilePath
wsRootPath' (WorkspaceRoot r) = r

-- | @<workdir>/tmp@, created if absent, refusing a symlinked directory.
ensureTmpDir :: WorkspaceRoot -> IO (Either UntrustedErr FilePath)
ensureTmpDir (WorkspaceRoot root) = do
  e <- try @IOException $ do
    canonRoot <- canonicalizePath root
    let dir = canonRoot </> "tmp"
    createDirectoryIfMissing True dir
    st <- getSymbolicLinkStatus dir
    pure (dir, isDirectory st)
  pure $ case e of
    Left ioErr -> Left (UeIo (T.pack (show ioErr)))
    Right (dir, True)  -> Right dir
    Right (dir, False) -> Left (UePath (PathEscapesWorkspace dir))

-- | Open one capture file exclusively at @0600@.
openCaptureFile :: FilePath -> Text -> IO (Either UntrustedErr (Handle, FilePath))
openCaptureFile tmpDir name = do
  let path = tmpDir </> T.unpack name
      flags = defaultFileFlags { exclusive = True, nofollow = True, creat = Just 0o600 }
  e <- try @IOException $ do
    fd <- openFd path WriteOnly flags
    h <- fdToHandle fd
    pure (h, path)
  pure $ case e of
    Left ioErr
      | isAlreadyExistsError ioErr ->
          Left (UeIo ("could not create the capture file in tmp/ (name collision); "
                      <> "nothing was overwritten"))
      | otherwise -> Left (UeIo (T.pack (show ioErr)))
    Right ok -> Right ok

removeIfExists :: FilePath -> IO ()
removeIfExists p = void (removeFile p `catch` \(_ :: IOException) -> pure ())

closeCaptureFiles :: CaptureFiles -> IO ()
closeCaptureFiles fs = do
  let close (h, _) = hClose h `catch` \(_ :: IOException) -> pure ()
  maybe (pure ()) close (cfOut fs)
  maybe (pure ()) close (cfErr fs)

-- | The child's stdout/stderr streams. Combined mode points BOTH at one
-- handle: one file offset, so the child's own interleaving survives (two pipes
-- merged by our read order would not).
-- | The child's stdout/stderr streams.
--
-- Two modes redirect to a file we opened: 'CaptureStdout'/'CaptureStderr'/
-- 'CaptureBoth' give the child our file handle directly, so it writes at full
-- speed and the size is the file's length at exit.
--
-- 'CaptureBothCombined' is different, and cannot reuse that route: it needs
-- ONE stream shared by both fds, so the two write through a single offset and
-- the child's own interleaving survives. That stream is a pipe — the child
-- writes to it, we stream it into the file and count the bytes as we copy.
-- | The child's two stream settings, built together because combined mode must
-- give BOTH fds the SAME pipe.
--
-- Combined cannot use two pipes: copying each separately preserves *our* read
-- order, not the child's write order, so @echo A; echo B >&2@ would come back
-- as "AB" or "BA" rather than "A\nB". One pipe means one offset, so the
-- interleaving the child produced is what the file contains. We then stream
-- that single pipe into the capture file and count the bytes.
--
-- (Verified during design: the one-pipe form yields "A\nB\nC\nD\n" and counts
-- 8 for 8 bytes; giving both fds the same *file* handle yields only the stderr
-- bytes, because stdout is lost to the second open.)
captureStreams :: CaptureSpec -> CaptureFiles -> IO (StdStream, StdStream)
captureStreams cs fs
  | cfCombined fs, Just _ <- cfOut fs = do
      -- One pipe: hand the child a dup of the write end for each fd, keep the
      -- read end for 'readOne' to stream into the capture file.
      (r, w) <- createPipe
      hRead <- fdToHandle r
      hWrite <- fdToHandle w
      hWrite2 <- hDuplicate hWrite
      maybe (pure ()) (`writeIORef` hRead) (cfPipe fs)
      pure (UseHandle hWrite, UseHandle hWrite2)
  | otherwise = do
      outS <- if capturesOut cs then streamTo (cfOut fs) else pure CreatePipe
      errS <- if capturesErr cs then streamTo (cfErr fs) else pure CreatePipe
      pure (outS, errS)

-- | Hand the child a dup of the capture file, keeping the original open so it
-- can be sized after the child exits (createProcess closes what it is given).
streamTo :: Maybe (Handle, FilePath) -> IO StdStream
streamTo Nothing = pure CreatePipe
streamTo (Just (h, _)) = UseHandle <$> hDuplicate h

-- | Copy a handle to EOF, counting the bytes copied. The count is what was
-- written, not what a later @stat@ hopes agrees.
streamToFile :: Maybe OutputSink -> Handle -> Handle -> IO Integer
streamToFile mSink hIn hOut = go 0
  where
    go !n = do
      chunk <- BS.hGetSome hIn 32768
      if BS.null chunk
        then pure n
        else do
          BS.hPut hOut chunk
          maybe (pure ()) (`sinkWrite` chunk) mSink
          go (n + fromIntegral (BS.length chunk))

-- | Open @stdin_file@, requiring it to exist and be a regular file.
-- | Open @stdin_file@, resolved against the workdir.
--
-- Two properties matter and both are tested: the path is workdir-relative (a
-- bare "in.txt" means @<workdir>/in.txt@, not the harness's own cwd), and it
-- must be a REGULAR file — a FIFO or a device would be read unboundedly into a
-- capture file, and @/dev/fd/N@ would read a descriptor the caller never
-- opened.
localStdin :: WorkspaceRoot -> Maybe Text -> IO (Either UntrustedErr (Maybe Handle))
localStdin _ Nothing = pure (Right Nothing)
localStdin wsRoot (Just p) = do
  eSafe <- try @IOException (mkSafePathAllowAbs wsRoot (T.unpack p))
  case eSafe of
    Left ioErr -> pure (Left (UeIo (T.pack (show ioErr))))
    Right (Left pe) -> pure (Left (UePath pe))
    Right (Right sp) -> do
      e <- try @IOException $ do
        st <- getFileStatus (getSafePath sp)
        if isRegularFile st
          then Just <$> openBinaryFile (getSafePath sp) ReadMode
          else pure Nothing
      pure $ case e of
        Left ioErr -> Left (UeIo (T.pack (show ioErr)))
        Right Nothing -> Left (UePath (PathDoesNotExist (T.unpack p)))
        Right (Just h) -> Right (Just h)

-- | A @stdin_file@ as an absolute path: unchanged when already absolute,
-- prefixed with the workdir root otherwise (the local arm's rule).
absoluteStdin :: Text -> Text -> Text
absoluteStdin root p
  | "/" `T.isPrefixOf` p = p
  | otherwise            = root <> "/" <> p

-- | Does this call need the one-call capture protocol?
wantsRemoteCapture :: CaptureSpec -> Bool
wantsRemoteCapture cs = csCapture cs /= CaptureNone || isJust (csStdin cs)

-- | The bytes piped on stdin for a credential call.
--
-- The remote credential paths already transport secrets this way (they never
-- appear in the command string); the capture path reuses the same payload so
-- there is one shape, not two. 'Nothing' when nothing secret is present, in
-- which case the command's own @stdin_file@ owns stdin.
credentialPayload :: [(String, String)] -> Maybe BS.ByteString
credentialPayload extras
  | hasSecretExtras extras =
      Just (BS.intercalate (BS.singleton 10)
              (map (TE.encodeUtf8 . T.pack . snd) extras) <> BS.singleton 10)
  | otherwise = Nothing

-- ---------------------------------------------------------------------------
-- Remote capture: one SSH call
-- ---------------------------------------------------------------------------

-- | The streams a remote capture writes to files, resolved from the spec and
-- one shared token.
data RemoteCaptureNames = RemoteCaptureNames
  { rcnOut :: Maybe Text   -- ^ basename for stdout, if captured
  , rcnErr :: Maybe Text   -- ^ basename for stderr, if captured
  , rcnShared :: Bool      -- ^ both streams into ONE file (combined)
  }

-- | Resolve the file names a capture writes. One token for the pair, so an
-- @out-@/@err-@ pair visibly belongs together.
remoteCaptureNames :: CaptureSpec -> Text -> RemoteCaptureNames
remoteCaptureNames cs tok = case csCapture cs of
  CaptureNone         -> RemoteCaptureNames Nothing Nothing False
  CaptureStdout       -> RemoteCaptureNames (Just (captureBaseName RoleOut tok)) Nothing False
  CaptureStderr       -> RemoteCaptureNames Nothing (Just (captureBaseName RoleErr tok)) False
  CaptureBoth         -> RemoteCaptureNames (Just (captureBaseName RoleOut tok))
                                            (Just (captureBaseName RoleErr tok)) False
  CaptureBothCombined -> RemoteCaptureNames (Just (captureBaseName RoleCombined tok)) Nothing True

-- | The in-shell containment check for a remote @stdin_file@.
--
-- @test -f@ is not a confinement check: it follows symlinks, so it confirms
-- nothing about location (design §5.4). The check runs on the execution
-- machine, in the same shell that then execs the command, so a refusal means
-- the command never ran.
--
-- @pwd -P@ is used rather than @realpath -f@, which is GNU-only.
stdinGuardSh :: Text -> Text
stdinGuardSh p =
  let qp = T.pack (shellQuote (T.unpack p))
  in T.concat
       -- @p@ is ABSOLUTE by the time it reaches here (the caller resolves a
       -- relative @stdin_file@ against the workdir), so this never depends on
       -- the shell's cwd -- which matters, because the command may run from
       -- any @cwd:@.
       [ "{ d=$(cd -- $(dirname -- ", qp, ") && pwd -P) || exit 1; "
       -- Compare against the PHYSICAL root ($R), not the literal one: a path
       -- under a symlinked root is still inside the workdir, and comparing to
       -- the literal would refuse it.
       , "case $d in \"$R\"|\"$R\"/*) ;; *) exit 1 ;; esac; "
       , "[ ! -L $d/$(basename -- ", qp, ") ] || exit 1; "
       , "[ -f $d/$(basename -- ", qp, ") ] || exit 1; }"
       ]

-- | The one shell payload a remote capture runs.
--
-- __Everything happens in one shell.__ A second round trip that sizes the file
-- cannot distinguish "our output" from "a stale file at the same name" — the
-- defect design §5.2 records, where a refused redirect left the command
-- un-run and a @wc -c@ probe measured somebody else's bytes. So the status
-- line is printed on the OUTER stdout and matched from its END.
--
-- __An uncaptured stream is not redirected.__ It flows to the outer stdout,
-- so it arrives in the reply exactly as today; the status line is the last
-- thing the shell prints, and everything before it is the inline text. (That
-- is why the shell's own exit status is 0 even when the command failed: the
-- @printf@ is last, so the text reaching us is not wrapped by
-- 'formatExitResult'. The command's code travels in the status line.)
--
-- The order of the prefix is load-bearing, and each position was verified
-- against a real shell:
--
--   * @mkdir -p@ first: a missing @tmp/@ is not a noclobber refusal.
--   * @cd@ to the workdir, then @pwd -P@: @mkdir -p@ does not refuse a SYMLINKED
--     @tmp/@, so the identity of the directory is checked in this shell and the
--     redirect is then relative to it — checking one path and using another
--     would be a different bug.
--   * @stdin_guard@ next, still before the command runs.
--   * @umask 077@ before @set -C@: both are per-shell, and the mode must apply
--     to the file @set -C@ then guards.
--   * The collision guard checks BOTH names before either is created, so a
--     pair never collapses after one file exists.
--   * The command runs in a SUBSHELL: the flat form would run it in @tmp/@,
--     silently discarding @cwd:@.
--   * The counts are read back in the same shell, with @-1@ for a stream that
--     was not captured — one line carries both, which a single @bytes=@ could
--     not.
remoteCaptureSh
  :: Text          -- ^ workdir root (absolute, on the execution machine)
  -> Text          -- ^ the command's cwd (absolute)
  -> [String]      -- ^ argv, already shell-quoted tokens
  -> RemoteCaptureNames
  -> Maybe Text    -- ^ absolute stdin_file path
  -> Bool          -- ^ does the command read a credential from stdin?
  -> Text
remoteCaptureSh root cwd argv names mStdin readCredential =
  T.concat
    [ "mkdir -p ", q(root <> "/tmp")
    -- Resolve the workdir root ONCE into $R and compare against it.
    --
    -- __Not against the literal root.__ @$(pwd -P)@ is physically resolved, so
    -- comparing it with the literal path refuses every workdir reached through
    -- a symlink -- @TMPDIR@ on macOS, a symlinked home on Linux -- which is a
    -- real bug this test suite did not catch (it passed by luck on a machine
    -- whose temp dir happened to be unresolved). The thing to catch is a
    -- symlinked @tmp/@, not a symlinked root, so the check below compares
    -- against @$R/tmp@: the physical root plus a literal @tmp@.
    , " && R=$(cd -- ", q root, " && pwd -P) || exit 1"
    -- A relative stdin_file means <workdir>/<it> -- the local arm's rule -- so
    -- it is made absolute HERE (in Haskell, where we know whether it is
    -- relative) and never depends on the shell's cwd.
    , maybe "" (\p -> " && " <> stdinGuardSh (absoluteStdin root p)) mStdin
    , " && [ \"$(cd -- ", q(root <> "/tmp"), " && pwd -P)\" = \"$R/tmp\" ]"
    , " && cd -- \"$R/tmp\" && umask 077 && set -C"
    , if readCredential then " && { read -r K; export K; }" else ""
    , " && ", collisionGuard
    , " && { ( cd -- ", q cwd, " && exec ", T.unwords (map T.pack argv)
    , stdinRedirect, " )", redirect, "; rc=$?; }"
    , " && { ", counts
    , "printf 'seal-capture status=ok code=%s out=%s err=%s\\n' \"$rc\" \"$o\" \"$e\"; }"
    ]
  where
    q t = T.pack (shellQuote (T.unpack t))
    -- @read -r@ must consume the credential payload; @< <file>@ binds to the
    -- exec'd command, so the two do not compete for stdin.
    -- Deterministic stdin: a real file when asked for, otherwise /dev/null.
    -- The credential read happens OUTSIDE the subshell, so closing the
    -- command's stdin does not starve it (design §5.6).
    stdinRedirect = case mStdin of
      Nothing -> " </dev/null"
      Just p  -> " < " <> q (absoluteStdin root p)
    -- Only CAPTURED streams are redirected. An uncaptured stream falls
    -- through to the outer stdout, which is how it reaches the reply.
    redirect = case (rcnShared names, rcnOut names, rcnErr names) of
      (True, Just o, _)   -> " > " <> q o <> " 2>&1"
      (_, Just o, Just e) -> " > " <> q o <> " 2> " <> q e
      (_, Just o, Nothing) -> " > " <> q o
      (_, Nothing, Just e) -> " 2> " <> q e
      (_, Nothing, Nothing) -> ""
    collisionGuard =
      case catMaybes [rcnOut names, rcnErr names] of
        [] -> "true"
        ns -> "{ "
              <> T.intercalate "; " [ "if [ -e " <> q n
                                       <> " ]; then printf 'seal-capture status=collision\\n'; exit 0; fi"
                                    | n <- ns ]
              <> "; }"
    counts = case (rcnOut names, rcnErr names) of
      (Just o, Just e)   -> "o=$(wc -c < " <> q o <> "); e=$(wc -c < " <> q e <> "); "
      (Just o, Nothing)  -> "o=$(wc -c < " <> q o <> "); e=-1; "
      (Nothing, Just e)  -> "o=-1; e=$(wc -c < " <> q e <> "); "
      (Nothing, Nothing) -> "o=-1; e=-1; "

-- | What a @seal-capture@ status line says.
data RemoteStatus
  = RemoteCaptureDone !Int !(Maybe Integer) !(Maybe Integer)
    -- ^ exit code, stdout bytes, stderr bytes ('Nothing' = not captured)
  | RemoteCaptureCollision

-- | Parse the status line from the END of the outer stdout.
--
-- Matching from the end is what makes a command that prints the same literal
-- harmless: the shell's line is the last thing emitted.
parseRemoteStatus :: Text -> Maybe RemoteStatus
parseRemoteStatus txt =
  case [ l | l <- reverse (T.lines txt), statusPrefix `T.isPrefixOf` l ] of
    (l : _) -> parseLine l
    []      -> Nothing
  where
    statusPrefix = "seal-capture "
    parseLine l
      | l == "seal-capture status=collision" = Just RemoteCaptureCollision
      | Just rest <- T.stripPrefix "seal-capture status=ok " l =
          case T.words rest of
            [kw, ow, ew] -> do
              codeS <- T.stripPrefix "code=" kw
              outS  <- T.stripPrefix "out=" ow
              errS  <- T.stripPrefix "err=" ew
              code  <- readInt codeS
              pure (RemoteCaptureDone code (count outS) (count errS))
            _ -> Nothing
      | otherwise = Nothing
    readInt s = case reads (T.unpack s) of
      [(n, "")] -> Just n
      _         -> Nothing
    count s
      | s == "-1" = Nothing
      | otherwise = case reads (T.unpack s) of
          [(n, "")] -> Just n
          _         -> Nothing

-- | Run a capture on the remote arm: one SSH call, status on the outer stdout.
--
-- Paths in the reply are workdir-relative (@tmp/out-...@), so the model can
-- pass them straight to @FILE_READ@ — the remote half of design §11.18.
runRemoteCapture
  :: Maybe OutputSink
  -> RemoteRunner
  -> SshConfig
  -> CaptureSpec
  -> FilePath            -- ^ the command's cwd (absolute, on the remote machine)
  -> [String]            -- ^ argv, unquoted
  -> [(String, String)]  -- ^ env extras (the credential arms)
  -> Maybe BS.ByteString -- ^ stdin payload (the credential payload), if any
  -> IO (Either UntrustedErr ExecOutput)
runRemoteCapture mSink runner cfg cs cwd argv extras mPayload = do
  tok <- resolveToken cs
  let root = getRemotePath (scWorkspace cfg)
      names = remoteCaptureNames cs tok
      readCredential = isJust mPayload
      payload = remoteCaptureSh root (T.pack cwd) (map shellQuote argv) names
                                 (csStdin cs) readCredential
      fullCmd | readCredential, Just _ <- mPayload =
                  let keys = map fst extras
                      readCmds = T.intercalate "; " (map (\k -> T.pack ("read -r " <> k)) keys)
                      exportList = T.unwords (map T.pack keys)
                      escaped = T.replace "'" "'\\''" payload
                  in "sh -c '" <> readCmds <> "; export " <> exportList <> "; " <> escaped <> "'"
              | otherwise = payload
  case shellCmd fullCmd of
    Left e -> pure (Left e)
    Right cmd -> do
      let sshArgv = sshExecArgv cfg (textShellCommand cmd)
      logExecDebug "[remote ssh]" sshArgv Nothing
        (if null extras then [] else redactEnv extras)
      res <- case mPayload of
        Just bs | readCredential -> runRemoteStdin runner mSink sshArgv bs
        _ -> runRemote runner mSink sshArgv
      pure $ case res of
        Left e -> Left (UeExec e)
        Right out -> case parseRemoteStatus out of
          Just RemoteCaptureCollision ->
            -- Named, never sized: a stale file would otherwise be measured as
            -- this call's output (design §5.2's whole reason for one shell).
            Left (UeExec (ExecNotImplementedReason
              "could not create the capture file in tmp/ (name collision); nothing was overwritten"))
          Just (RemoteCaptureDone code mOut mErr) ->
            let outRole = if csCapture cs == CaptureBothCombined
                            then RoleCombined else RoleOut
                cr = CaptureResult (csCapture cs)
                       (fmap (capturedPath (captureBaseName outRole tok)) mOut)
                       (fmap (capturedPath (captureBaseName RoleErr tok)) mErr)
                -- Whatever was NOT redirected arrives on the outer stdout. It
                -- is one blob holding one stream's bytes, and which stream that
                -- is follows from which one was captured: stdout captured means
                -- the blob is stderr, and vice versa.
                blob = inlineFromStatus out
                (inlineOut, inlineErr) = case (mOut, mErr) of
                  (Just _, Nothing) -> ("", blob)   -- stderr fell through
                  (Nothing, Just _) -> (blob, "")   -- stdout fell through
                  _                 -> (blob, blob)
            in Right (ExecOutput (renderCapture cr inlineOut inlineErr code) cr code)
          Nothing ->
            Left (UeExec (ExecNotImplementedReason
              "the remote capture did not report a status line"))

-- | A captured stream as the reply reports it: a workdir-relative @tmp/@ path
-- and the byte count the remote shell measured.
capturedPath :: Text -> Integer -> (Text, Integer)
capturedPath base n = ("tmp/" <> base, n)

-- | The command's own output, stripped of the status line the shell appended.
--
-- An uncaptured stream arrives here verbatim; the trailing status line is the
-- shell's, not the command's, so it is removed before the text reaches the
-- reply.
inlineFromStatus :: Text -> Text
inlineFromStatus txt =
  case reverse (T.lines txt) of
    (l : rest)
      | "seal-capture " `T.isPrefixOf` l -> T.intercalate "\n" (reverse rest)
    _ -> txt

-- | Adapt a plain remote exec to the capture-returning signature.
--
-- 'CaptureNone' with no @stdin_file@ is today's behaviour, unchanged: the
-- caller has already run the command and 'eoInline' is its output.
remotePlain
  :: CaptureSpec -> IO (Either UntrustedErr Text)
  -> IO (Either UntrustedErr ExecOutput)
remotePlain cs act
  | csCapture cs == CaptureNone && isNothing (csStdin cs) =
      fmap (fmap (\t -> ExecOutput t emptyCaptureResult 0)) act
  | otherwise =
      -- The caller should have used 'runRemoteCapture' instead. Reaching here
      -- means a capture was requested on a path that cannot serve it, and
      -- running without capture would fill the context window silently -- so
      -- refuse rather than degrade.
      pure (Left (UeExec (ExecNotImplementedReason
        "remote output capture was requested on an exec path that does not implement it")))

-- | Merge env overrides over the inherited environment. The @overrides@
-- WIN on collision (per-op auth env must shadow any ambient value — e.g.
-- a user's ambient @SSH_AUTH_SOCK@ must NOT override the per-op agent's
-- socket, or git would sign with the user's ambient agent keys, breaking
-- the per-op scoping invariant in design §4.6). The result is sorted by
-- key for a deterministic order (mainly for test assertions —
-- @CreateProcess.env@ is order-insensitive but a stable order makes the
-- recording-fake + no-disk tests' diffs readable).
--
-- Implementation: @Map.union left right@ keeps @left@ on collision; putting
-- @overrides@ as @left@ makes overrides win. Mirrors
-- 'Seal.Git.Repo.readProcessBinaryCwdEnv' (which uses
-- @Map.union (Map.fromList extras) (Map.fromList inherited)@ — same
-- extras-win semantics).
mergeEnv :: [(String, String)] -> [(String, String)] -> [(String, String)]
mergeEnv inherited overrides =
  Map.toList (Map.union (Map.fromList overrides) (Map.fromList inherited))

-- | Env keys whose values are redacted in debug logs AND injected via
-- SSH stdin (not the command string) on the remote arm. These carry raw
-- secrets injected by credential-injection paths:
--
--   * @GH_TOKEN@ / @GITHUB_TOKEN@ — the raw PAT token (gh path)
--   * @GIT_CONFIG_PARAMETERS@ — carries @http.extraHeader@ with the
--     base64-encoded @user:token@ (git PAT path, replaces the
--     @-c http.extraHeader=…@ argv element)
--   * @http.extraHeader@ — listed for defense-in-depth (the git PAT
--     path's header is an argv element in the old path, not env; but if
--     it accidentally reaches env extras, it's still redacted)
--
-- Add to this set as new credential-injection paths introduce new
-- secret env keys.
secretEnvKeys :: Set String
secretEnvKeys = Set.fromList
  [ "GH_TOKEN"
  , "GITHUB_TOKEN"
  , "GIT_CONFIG_PARAMETERS"
  , "http.extraHeader"
  -- The machine-key passphrase, exported for SSH_ASKPASS. It must never appear
  -- in a rendered command line: the helper reads it from the child's
  -- environment, and 'redactEnv' is what keeps it out of any log written from
  -- here.
  , "SEAL_ASKPASS_SECRET"
  ]

-- | True if the env extras contain any key in 'secretEnvKeys'. When True,
-- the remote arm pipes ALL extras over SSH stdin (not just the secret
-- ones) to avoid mixing stdin-injected and command-string-injected vars
-- in the same exec. When False, the existing @env K=V@ prefix is used
-- (non-secret extras are visible in the command string for debugging).
hasSecretExtras :: [(String, String)] -> Bool
hasSecretExtras = any (\(k, _) -> k `Set.member` secretEnvKeys)

-- | Replace the values of keys in 'secretEnvKeys' with @"<redacted>"@,
-- preserving the key (so the reader sees that an env override was
-- applied) and redacting only the value. Keys NOT in 'secretEnvKeys' pass
-- through unchanged.
redactEnv :: [(String, String)] -> [(String, String)]
redactEnv = map (\(k, v) ->
  if k `Set.member` secretEnvKeys then (k, "<redacted>") else (k, v))

-- | Emit a debug-level log line showing the exact command the UntrustedIO
-- executor is about to run. Covers both the local arm (a fixed-argv
-- subprocess) and the remote arm (an @ssh@ argv, including @-A@ for
-- agent-forwarding git ops). The @tag@ prefixes the line so the reader
-- can distinguish local vs remote vs remote-with-agent at a glance:
--
--   * @"[local]"@        — a local subprocess (@runLocalFixedArgvEnv@)
--   * @"[remote ssh]"@   — a remote SSH exec (no agent forwarding)
--   * @"[remote ssh -A]"@ — a remote SSH exec with agent forwarding
--                          (deploy-key git ops)
--
-- For the remote arm, the full SSH argv is logged (e.g.
-- @ssh -o StrictHostKeyChecking=yes ... agent@exec.internal -- cd ... && git pull@),
-- so the complete command — including the SSH portion — is visible when
-- @mode=remote@. Env overrides (e.g. @SSH_AUTH_SOCK=...@,
-- @GIT_SSH_COMMAND=...@) are shown as @KEY=VAL@ tokens. The cwd is shown
-- as @cd <path> &&@ when set.
--
-- Secret-bearing env keys (see 'secretEnvKeys') are redacted via
-- 'redactEnv' before the @KEY=VAL@ tokens are rendered, so a value like
-- @GH_TOKEN=ghp_secret...@ appears as @GH_TOKEN=<redacted>@ in the log.
-- This is a defense-in-depth seam on 'logExecDebug' itself, not caller
-- discipline — the redaction fires regardless of which arm produced the
-- call (the remote arm passes the secret extras separately via
-- 'runRemoteShellTextEnv' so the same redaction path covers it).
logExecDebug :: String -> [String] -> Maybe String -> [(String, String)] -> IO ()
logExecDebug tag argv mCwd extras =
  globalLogIO DebugS (K.ls msg)
  where
    msg = T.pack (unwords (filter (not . null) parts))
    parts =
      [ tag ]
      <> envPart
      <> cwdPart
      <> [ unwords (map shellQuoteArgv argv) ]
    -- Secret values NEVER reach the log: 'redactEnv' replaces the values
    -- of 'secretEnvKeys' with <redacted> before rendering. Non-secret
    -- keys (SSH_AUTH_SOCK, GIT_TERMINAL_PROMPT, ...) pass through so
    -- operators can still diagnose credential-injection plumbing.
    envPart = case redactEnv extras of
      [] -> []
      xs -> [ unwords (map (\(k, v) -> k <> "=" <> v) xs) ]
    cwdPart = case mCwd of
      Just c  -> ["cd " <> c <> " &&"]
      Nothing -> []
    -- Quote an argv token for log readability: wrap in single quotes if
    -- it contains spaces or shell metacharacters. This is display-only
    -- (the actual subprocess argv is passed verbatim, never shell-parsed).
    shellQuoteArgv s
      | any (\c -> c == ' ' || c == '\'' || c == '"' || c == '$' || c == '`') s = "'" <> s <> "'"
      | otherwise = s

-- ---------------------------------------------------------------------------
-- The remote arm
-- ---------------------------------------------------------------------------

-- | The remote SSH executor. Workspace files live on the remote machine;
-- commands run via the SSH transport. File IO is implemented over SSH
-- (Option A in the plan: content piped over the SSH channel's
-- stdin/stdout). The 'SshConfig' is the validated, host-key-pinned config;
-- the 'RemoteRunner' is the existing SSH transport.
mkRemoteUntrustedIO :: SshConfig -> RemoteRunner -> UntrustedIO
mkRemoteUntrustedIO = mkRemoteUntrustedIOFromRunner

-- | Same as 'mkRemoteUntrustedIO' (the two names document the same
-- constructor). Provided for the wiring site, which threads the runner
-- explicitly.
mkRemoteUntrustedIOFromRunner :: SshConfig -> RemoteRunner -> UntrustedIO
mkRemoteUntrustedIOFromRunner sshCfg runner =
  -- The workdir root itself, resolved once as the SafePath for @.@. This
  -- is the single source of truth for the \"untrusted opcodes share one
  -- workspace root\" invariant on the remote arm: 'uioShellExec' /
  -- 'uioBinExec' default to it when the caller omits a cwd, so every
  -- opcode agrees on the same root (the remote @scWorkspace@), not the
  -- remote user's home or wherever the SSH server drops it.
  let wsRootPath = case mkSafePathRemote (wsRootFromCfg sshCfg) "." of
        Right sp -> getSafePath sp
        Left _   -> "/nonexistent-workdir-fail-closed"
  in UntrustedIO
  { uioReadFile = \rp scanBytes ->
      let rel = T.unpack (getRemotePath rp)
      in case mkSafePathRemoteAllowAbs (wsRootFromCfg sshCfg) rel of
           Left pe  -> pure (Left (UePath pe))
           Right sp -> do
             -- ssh ... -- head -c <scanBytes> <abspath>  (bounded read).
             -- The SafePath is the workspace-anchored absolute path on the
             -- remote machine; the SSH command reads from that path, not
             -- the remote user's home CWD.
             let absPath = getSafePath sp
                 cmd = T.pack ("head -c " <> show scanBytes <> " " <> shellQuote absPath)
             res <- runRemoteShellText Nothing runner sshCfg cmd
             pure (Right . lineWindowFromText =<< res)
  , uioWriteFile = \rp content mode _ceiling' -> do
      let rel       = T.unpack (getRemotePath rp)
          byteCount = BS.length (TE.encodeUtf8 content)
      case mkSafePathRemoteAllowAbs (wsRootFromCfg sshCfg) rel of
        Left pe  -> pure (Left (UePath pe))
        Right sp -> do
          -- ssh ... -- tee [-a] <abspath>   with content on stdin.
          -- The SafePath is the workspace-anchored absolute path.
          let absPath  = getSafePath sp
              teeFlag = case mode of WMWrite -> "" ; WMAppend -> "-a "
              cmd  = T.pack ("tee " <> teeFlag <> shellQuote absPath)
              argv = sshExecArgv sshCfg cmd
          res <- runRemoteStdin runner Nothing argv (TE.encodeUtf8 content)
          pure (either (Left . UeExec) (const (Right byteCount)) res)
  , uioPatchFile = \rp patch -> do
      let rel = T.unpack (getRemotePath rp)
      case mkSafePathRemoteAllowAbs (wsRootFromCfg sshCfg) rel of
        Left pe  -> pure (Left (UePath pe))
        Right sp -> case singleFilePatch patch of
          Left err -> pure (Left (UeIo err))
          Right () -> do
            -- Delegate to the remote host's own patch(1), with the diff on
            -- stdin. The file is never transported: the previous
            -- cat -> apply-in-process -> tee path put the whole file through
            -- this process, and the SSH transport caps a command's output at
            -- 50 kB, so any file above that size was silently truncated,
            -- patched from the truncated text, and written back corrupt. Now
            -- the file stays on the remote disk and only the diff crosses the
            -- wire, so that failure mode is gone rather than guarded against.
            --
            -- The command string is built from a fixed flag list plus the
            -- confined SafePath, never from agent-supplied text.
            let argv = sshExecArgv sshCfg (T.pack (unwords (patchArgv (getSafePath sp))))
            res <- runRemoteStdin runner Nothing argv (TE.encodeUtf8 patch)
            pure $ case res of
              Left e -> Left (UeExec e)
              Right out -> case patchExitAnnotation out of
                Nothing  -> Right ()
                Just msg -> Left (UeIo msg)
  , uioShellExec = \mSink cmd mCwd ->
      let prefixCd p = "cd " <> shellQuote p <> " && "
      in case mCwd of
        Nothing -> runRemoteShellText mSink runner sshCfg
                     (T.pack (prefixCd wsRootPath
                              <> T.unpack (textShellCommand cmd)))
        Just rp ->
          case mkSafePathRemote (wsRootFromCfg sshCfg) (T.unpack (getRemotePath rp)) of
            Left pe  -> pure (Left (UePath pe))
            Right sp ->
              let cdCmd = "cd " <> shellQuote (getSafePath sp)
                          <> " && " <> T.unpack (textShellCommand cmd)
              in runRemoteShellText mSink runner sshCfg (T.pack cdCmd)
  , uioBinExec = \mSink cs bin bargs mCwd ->
      let argv' = T.unpack (textBinName bin) : map (T.unpack . textBinArg) bargs
      in case resolveBinCwd (wsRootFromCfg sshCfg) mCwd of
           Left pe  -> pure (Left (UePath pe))
           Right cwdPath ->
             if wantsRemoteCapture cs
               then runRemoteCapture mSink runner sshCfg cs cwdPath argv' [] Nothing
               else let cmd = T.pack ("cd " <> shellQuote cwdPath <> " && "
                                    <> T.unpack (T.intercalate " " (map (T.pack . shellQuote) argv')))
                    in remotePlain cs (runRemoteShellText mSink runner sshCfg cmd)
  , uioProcessList = \mSink ->
      runRemoteShellText mSink runner sshCfg "ps -o pid=,cmd="
   , uioProcessKill = \mSink pid -> do
       res <- runRemoteShellText mSink runner sshCfg ("kill " <> T.pack (show pid))
       pure (const (Right ()) =<< res)
   , uioSearchFiles = \mSink pat mPath _limit ->
       let mRel = maybe "" (T.unpack . getRemotePath) mPath
       in case mkSafePathRemote (wsRootFromCfg sshCfg) mRel of
            Left pe  -> pure (Left (UePath pe))
            Right sp -> runRemoteShellText mSink runner sshCfg (buildRgCmd pat (Just sp))
    , uioShellExecEnv = \mSink extras cmd mCwd ->
       let prefixCd p = "cd " <> shellQuote p <> " && "
           cmdText = T.pack (T.unpack (textShellCommand cmd))
       in case mCwd of
         Nothing ->
           if hasSecretExtras extras
             then runRemoteShellStdinEnv mSink runner sshCfg
                    (T.pack (prefixCd wsRootPath)) extras cmdText
             else runRemoteShellTextEnv mSink runner sshCfg
                    (T.pack (prefixCd wsRootPath)) extras cmdText
         Just rp ->
           case mkSafePathRemote (wsRootFromCfg sshCfg) (T.unpack (getRemotePath rp)) of
             Left pe  -> pure (Left (UePath pe))
             Right sp ->
               let cdPart = T.pack ("cd " <> shellQuote (getSafePath sp) <> " && ")
               in if hasSecretExtras extras
                    then runRemoteShellStdinEnv mSink runner sshCfg cdPart extras cmdText
                    else runRemoteShellTextEnv mSink runner sshCfg cdPart extras cmdText
    , uioShellExecGitEnv = \mSink extras _mKnownHosts cmd mCwd ->
        -- Remote deploy-key path (simple approach): ssh -A forwards the
        -- SEAL agent to the remote machine. The remote git clone uses the
        -- default ssh + the forwarded agent + the remote machine's default
        -- known_hosts. No GIT_SSH_COMMAND, no remote known_hosts file.
        -- Strip SSH_AUTH_SOCK/SSH_AGENT_PID from the REMOTE env prefix
        -- (the forwarded agent replaces them). Keep them in the LOCAL
        -- ssh -A process env so the right agent is forwarded.
        let localEnv = [ (k, v) | (k, v) <- extras
                      , k == "SSH_AUTH_SOCK" || k == "SSH_AGENT_PID"
                      ]
            remoteExtras = [ (k, v) | (k, v) <- extras
                           , k /= "SSH_AUTH_SOCK"
                           , k /= "SSH_AGENT_PID"
                           ]
            remoteEnvPrefix = T.pack (renderEnvPrefix remoteExtras)
        in case mCwd of
          Nothing ->
            let prefixCd = "cd " <> shellQuote wsRootPath <> " && "
                fullCmd = T.pack prefixCd <> remoteEnvPrefix <> T.pack (T.unpack (textShellCommand cmd))
            in runRemoteShellForwardingEnvText mSink runner sshCfg localEnv fullCmd
          Just rp ->
            case mkSafePathRemote (wsRootFromCfg sshCfg) (T.unpack (getRemotePath rp)) of
              Left pe  -> pure (Left (UePath pe))
              Right sp ->
                let cdCmd = "cd " <> shellQuote (getSafePath sp) <> " && "
                    fullCmd = T.pack cdCmd <> remoteEnvPrefix <> T.pack (T.unpack (textShellCommand cmd))
                in runRemoteShellForwardingEnvText mSink runner sshCfg localEnv fullCmd
     , uioBinExecEnv = \mSink extras cs bin bargs mCwd ->
         let argv' = T.unpack (textBinName bin) : map (T.unpack . textBinArg) bargs
         in case resolveBinCwd (wsRootFromCfg sshCfg) mCwd of
            Left pe  -> pure (Left (UePath pe))
            Right cwdPath ->
              if wantsRemoteCapture cs
                then runRemoteCapture mSink runner sshCfg cs cwdPath argv' extras
                       (credentialPayload extras)
                else let cdPart = T.pack ("cd " <> shellQuote cwdPath <> " && ")
                         cmd = T.pack (T.unpack (T.intercalate " " (map (T.pack . shellQuote) argv')))
                     in remotePlain cs
                          (if hasSecretExtras extras
                             then runRemoteShellStdinEnv mSink runner sshCfg cdPart extras cmd
                             else runRemoteShellTextEnv mSink runner sshCfg cdPart extras cmd)
    , uioBinExecGitEnv = \mSink extras _mKnownHosts cs bin bargs mCwd ->
        -- Remote deploy-key path: mirrors uioShellExecGitEnv. Strip
        -- SSH_AUTH_SOCK/SSH_AGENT_PID from the REMOTE env prefix (the
        -- forwarded agent replaces them). Keep them in the LOCAL ssh -A
        -- process env so the right agent is forwarded.
        let localEnv = [ (k, v) | (k, v) <- extras
                      , k == "SSH_AUTH_SOCK" || k == "SSH_AGENT_PID"
                      ]
            remoteExtras = [ (k, v) | (k, v) <- extras
                           , k /= "SSH_AUTH_SOCK"
                           , k /= "SSH_AGENT_PID"
                           ]
            argv' = T.unpack (textBinName bin) : map (T.unpack . textBinArg) bargs
            remoteEnvPrefix = T.pack (renderEnvPrefix remoteExtras)
        in case resolveBinCwd (wsRootFromCfg sshCfg) mCwd of
           Left pe  -> pure (Left (UePath pe))
           Right cwdPath ->
             let cdPart = T.pack ("cd " <> shellQuote cwdPath <> " && ")
                 cmd = T.pack (T.unpack (T.intercalate " " (map (T.pack . shellQuote) argv')))
             in if wantsRemoteCapture cs
                  then runRemoteCapture mSink runner sshCfg cs cwdPath argv' remoteExtras
                         (credentialPayload extras)
                  else remotePlain cs
                  (runRemoteShellForwardingEnvText mSink runner sshCfg localEnv
                     (cdPart <> remoteEnvPrefix <> cmd))
    , uioWriteUpload = writeUploadRemote sshCfg runner
    , uioReadUpload = readUploadRemote sshCfg runner
    , uioProgramRun = \_ _ -> pure (Left (UeExec ExecNotImplemented))
   }

-- | A stub remote executor that fails-closed on every method (preserving
-- the pre-Phase-3 behavior). Used by the wiring site in @mode=remote@
-- before the real remote arm is constructed, or in tests that want to
-- prove a remote-mode call never reaches the local FS.
mkRemoteUntrustedIOStub :: UntrustedIO
mkRemoteUntrustedIOStub = UntrustedIO
  { uioReadFile    = \_ _      -> pure (Left (UeExec ExecNotImplemented))
  , uioWriteFile   = \_ _ _ _ -> pure (Left (UeExec ExecNotImplemented))
  , uioPatchFile   = \_ _      -> pure (Left (UeExec ExecNotImplemented))
  , uioShellExec   = \_ _ _    -> pure (Left (UeExec ExecNotImplemented))
  , uioBinExec     = \_ _ _ _ _ -> pure (Left (UeExec ExecNotImplemented))
  , uioProcessList = \_         -> pure (Left (UeExec ExecNotImplemented))
  , uioProcessKill = \_ _       -> pure (Left (UeExec ExecNotImplemented))
  , uioSearchFiles = \_ _ _ _   -> pure (Left (UeExec ExecNotImplemented))
  , uioShellExecEnv = \_ _ _ _  -> pure (Left (UeExec ExecNotImplemented))
  , uioShellExecGitEnv = \_ _ _ _ _ -> pure (Left (UeExec ExecNotImplemented))
  , uioBinExecEnv   = \_ _ _ _ _ _ -> pure (Left (UeExec ExecNotImplemented))
  , uioBinExecGitEnv = \_ _ _ _ _ _ _ -> pure (Left (UeExec ExecNotImplemented))
  , uioWriteUpload = \_ _       -> pure (Left (UeExec ExecNotImplemented))
  , uioReadUpload  = \_ _       -> pure (Left (UeExec ExecNotImplemented))
  , uioProgramRun  = \_ _      -> pure (Left (UeExec ExecNotImplemented))
  }

-- | A fail-closed stub that carries a descriptive reason (instead of the
-- content-free 'ExecNotImplemented'). Used by 'mkSessionExec' when the
-- remote workdir bootstrap fails — the model sees *why* every untrusted
-- opcode is failing, not just "ExecNotImplemented". The reason is wrapped
-- in 'ExecNotImplementedReason' so 'renderUntrustedErr' surfaces it.
mkRemoteUntrustedIOStubWithReason :: Text -> UntrustedIO
mkRemoteUntrustedIOStubWithReason reason =
  let err = UeExec (ExecNotImplementedReason reason)
  in UntrustedIO
  { uioReadFile    = \_ _      -> pure (Left err)
  , uioWriteFile   = \_ _ _ _ -> pure (Left err)
  , uioPatchFile   = \_ _      -> pure (Left err)
  , uioShellExec   = \_ _ _    -> pure (Left err)
  , uioBinExec     = \_ _ _ _ _ -> pure (Left err)
  , uioProcessList = \_         -> pure (Left err)
  , uioProcessKill = \_ _       -> pure (Left err)
  , uioSearchFiles = \_ _ _ _   -> pure (Left err)
  , uioShellExecEnv = \_ _ _ _  -> pure (Left err)
  , uioShellExecGitEnv = \_ _ _ _ _ -> pure (Left err)
  , uioBinExecEnv   = \_ _ _ _ _ _ -> pure (Left err)
  , uioBinExecGitEnv = \_ _ _ _ _ _ _ -> pure (Left err)
  , uioWriteUpload = \_ _       -> pure (Left err)
  , uioReadUpload  = \_ _       -> pure (Left err)
  , uioProgramRun  = \_ _      -> pure (Left err)
  }

-- | The workspace root for remote confinement. The 'SshConfig' carries
-- the remote workspace as a 'RemotePath'; we wrap it back into a
-- 'WorkspaceRoot' for 'mkSafePathRemote'.
wsRootFromCfg :: SshConfig -> WorkspaceRoot
wsRootFromCfg cfg = WorkspaceRoot (T.unpack (getRemotePath (scWorkspace cfg)))

-- | Resolve an optional cwd ('RemotePath') for BIN_EXEC into an absolute
-- 'FilePath' the executor can pass to the subprocess. Unlike
-- 'uioShellExec' (which confines ALL paths — relative and absolute —
-- under the workspace root via 'mkSafePathRemote'), BIN_EXEC treats an
-- ABSOLUTE cwd as a pass-through (the operator explicitly chose an
-- out-of-workspace directory); a RELATIVE cwd is SafePath-confined under
-- the workspace root (the default untrusted-confinement contract).
--
--   * 'Nothing' → the workspace root itself (the one-root invariant).
--   * 'Just rp' (absolute) → the path verbatim (no confinement).
--   * 'Just rp' (relative) → 'mkSafePathRemote'-confined under the root;
--     a @..@ escape or blocked name is rejected with 'Left'.
resolveBinCwd :: WorkspaceRoot -> Maybe RemotePath -> Either PathError FilePath
resolveBinCwd wsRoot mCwd =
  case mCwd of
    Nothing   -> Right wsRootPath
    Just rp ->
      let rel = T.unpack (getRemotePath rp)
      in if isAbsolute rel
           then Right rel
           else getSafePath <$> mkSafePathRemote wsRoot rel
  where
    wsRootPath = case mkSafePathRemote wsRoot "." of
      Right sp -> getSafePath sp
      Left _   -> "/nonexistent-workdir-fail-closed"

-- | Single-quote a 'String' for the remote shell (the path is already
-- SafePath-validated, but quoting is defense-in-depth against any
-- metacharacters the validator permits, e.g. spaces). Embedded single
-- quotes are escaped with the standard @'\''@ idiom so a value containing
-- a quote cannot break out of its single-quoted argv token — e.g.
-- @foo'bar@ becomes @'foo'\''bar'@, which the shell parses back to the
-- literal @foo'bar@ as a single token. Applied uniformly to all remote
-- paths and search patterns.
shellQuote :: String -> String
shellQuote s = "'" <> go s <> "'"
  where
    go []         = []
    go ('\'':rest) = "'\\''" <> go rest
    go (c:rest)    = c : go rest

-- | Render the env-override prefix for the remote arm: @env VAR='val'
-- VAR2='val2' @ (each value single-quoted via 'shellQuote' so a value
-- containing spaces / quotes / @$()@ is passed as a single token — the
-- @env@ command sets them before the command runs). The @env@ prefix is
-- portable (@ssh -A@ only forwards the agent socket; @SendEnv@/@SetEnv@
-- need server @AcceptEnv@ which is @none@ by default — design §4.4). The
-- caller appends the command after the prefix.
renderEnvPrefix :: [(String, String)] -> String
renderEnvPrefix extras =
  if null extras
    then ""
    else "env " <> unwords [ k <> "=" <> shellQuote v | (k, v) <- extras ] <> " "

-- | Smart-construct a 'ShellCommand', lifting a parse failure into an
-- 'UntrustedErr' (defensive — the inputs are already validated, so this
-- only fires on a NUL that slipped through). Returns 'Left' so the caller
-- can short-circuit; the message is uniform across the remote arm.
shellCmd :: Text -> Either UntrustedErr ShellCommand
shellCmd t = case mkShellCommand t of
  Left _  -> Left (UeExec ExecNotImplemented)
  Right c -> Right c

-- | Like 'runRemoteShellForwardingText' but with local env overrides
-- (MERGED over the inherited environment). Used by the remote deploy-key
-- clone path so the local @ssh -A@ process uses the SEAL agent's
-- @SSH_AUTH_SOCK@ (not the ambient one) — the forwarded agent then has
-- the deploy key loaded.
runRemoteShellForwardingEnvText
  :: Maybe OutputSink -> RemoteRunner -> SshConfig -> [(String, String)] -> Text
  -> IO (Either UntrustedErr Text)
runRemoteShellForwardingEnvText mSink runner cfg localEnv cmdText =
  case shellCmd cmdText of
    Left e    -> pure (Left e)
    Right cmd -> do
      let argv = sshExecArgvForwarding cfg (textShellCommand cmd)
      logExecDebug "[remote ssh -A]" argv Nothing localEnv
      res <- runRemoteEnv runner mSink localEnv argv
      pure (either (Left . UeExec) Right res)

-- | Run a remote shell command built from a 'Text' command string. The
-- 'shellCmd' parse failure is lifted to 'UeExec'; the 'runRemoteShell'
-- 'ExecError' is lifted to 'UeExec'. Uniform across the remote arm.
runRemoteShellText
  :: Maybe OutputSink -> RemoteRunner -> SshConfig -> Text -> IO (Either UntrustedErr Text)
runRemoteShellText mSink runner cfg cmdText =
  case shellCmd cmdText of
    Left e    -> pure (Left e)
    Right cmd -> do
      let argv = sshExecArgv cfg (textShellCommand cmd)
      logExecDebug "[remote ssh]" argv Nothing []
      res <- runRemoteShell mSink runner cfg cmd
      pure (either (Left . UeExec) Right res)

-- | Like 'runRemoteShellText' but with env overrides applied to the
-- SUBPROCESS. The caller supplies the @cd@ prefix and the command SEPARATELY;
-- the composed remote command is @\<cdPart\>env K='V' … \<cmd\>@ so the vars
-- scope to the trailing command — NOT to the @cd@.
--
-- Placement is security-relevant (the PAT-clone bug): a POSIX shell scopes a
-- leading @env@ assignment only to the single command that follows it, so an
-- env prefix BEFORE @\<cd\> && \<cmd\>@ binds nothing for @\<cmd\>@. This
-- mirrors the deploy-key path ('uioShellExecGitEnv'), which composes
-- @cd … && env … git …@ for the same reason.
--
-- The 'logExecDebug' call receives the command WITHOUT the env prefix and
-- the extras SEPARATELY so 'redactEnv' can redact secret-bearing keys before
-- rendering (design §3.7): the logged message must not contain any value
-- from a key in 'secretEnvKeys'.
runRemoteShellTextEnv
  :: Maybe OutputSink -> RemoteRunner -> SshConfig -> Text -> [(String, String)] -> Text
  -> IO (Either UntrustedErr Text)
runRemoteShellTextEnv mSink runner cfg cdPart extras cmd =
  let envPrefix = T.pack (renderEnvPrefix extras)
      fullCmdText = cdPart <> envPrefix <> cmd
      logCmdText = cdPart <> cmd
  in case shellCmd fullCmdText of
       Left e     -> pure (Left e)
       Right full -> do
         logCmd <- case shellCmd logCmdText of
           Left _   -> pure full
           Right l  -> pure l
         let argv = sshExecArgv cfg (textShellCommand logCmd)
         logExecDebug "[remote ssh]" argv Nothing extras
         res <- runRemoteShell mSink runner cfg full
         pure (either (Left . UeExec) Right res)

-- | Run a remote command with secret-bearing env vars piped over SSH
-- stdin (NOT embedded in the command string). Used by
-- 'uioShellExecEnv'/'uioBinExecEnv' when the extras contain any key in
-- 'secretEnvKeys' (GH_TOKEN, GIT_CONFIG_PARAMETERS, etc.).
--
-- The remote command is wrapped in a POSIX @sh -c@ that reads one
-- newline-separated value per @read -r KEY@, exports them, then @exec@s
-- the target command. The stdin payload is the raw values joined by
-- newlines (no shell quoting — @read -r@ handles arbitrary bytes except
-- NUL/newline, which tokens never contain).
--
-- Security: the secret values travel over the SSH channel's stdin pipe
-- (encrypted in transit, kernel-owned memory on both ends). They never
-- appear in the command string, so they are NOT visible in:
--   * the local @ssh@ process's argv (@\/proc\/<pid>\/cmdline@)
--   * the remote shell's command line (@\/proc@ on the untrusted machine)
--   * shell history (SSH commands are non-interactive)
--
-- The @cd@ prefix runs BEFORE the @sh -c@ wrapper (it's in the outer
-- command string, not inside the @sh -c@), so the cwd is set by the
-- remote shell before the inner @sh -c@ execs the target command. The
-- @exec@ replaces the inner shell, so the target command inherits the
-- cwd + the exported env vars.
--
-- The 'logExecDebug' call receives the command WITHOUT the secret
-- values (they're on stdin, not in the command string) and the extras
-- with redacted values (so the log shows which keys were set, not their
-- values). The stdin payload itself is NEVER logged.
runRemoteShellStdinEnv
  :: Maybe OutputSink -> RemoteRunner -> SshConfig -> Text -> [(String, String)] -> Text
  -> IO (Either UntrustedErr Text)
runRemoteShellStdinEnv mSink runner cfg cdPart extras cmd =
  let keys = map fst extras
      readCmds = T.intercalate "; " (map (\k -> T.pack ("read -r " <> k)) keys)
      exportList = T.unwords (map T.pack keys)
      -- Escape single quotes in cmd so it can be embedded inside the
      -- outer sh -c '...' wrapper (each ' becomes '\'' — the standard
      -- POSIX single-quote escape idiom).
      escapedCmd = T.replace "'" "'\\''" cmd
      innerCmd = "sh -c '" <> readCmds <> "; export " <> exportList
                 <> "; exec " <> escapedCmd <> "'"
      fullCmdText = cdPart <> innerCmd
      stdinPayload = BS.intercalate (BS.singleton 10) (map (TE.encodeUtf8 . T.pack . snd) extras) <> BS.singleton 10
  in case shellCmd fullCmdText of
       Left e     -> pure (Left e)
       Right full -> do
         let argv = sshExecArgv cfg (textShellCommand full)
         logExecDebug "[remote ssh -stdin]" argv Nothing extras
         res <- runRemoteStdin runner mSink argv stdinPayload
         pure (either (Left . UeExec) Right res)

-- | Build a 'LineWindow' from raw text (the remote arm returns raw
-- content via @cat@; the opcode renders it just like the local arm).
-- The text is split to lines and the whole thing is one window (no
-- truncation — the bounded read already enforced the byte ceiling).
lineWindowFromText :: Text -> LineWindow
lineWindowFromText txt =
  let ls = T.lines txt
      n  = length ls
  in LineWindow
       { lwLines     = ls
       , lwStart     = 0
       , lwEnd       = n
       , lwTotal     = n
       , lwHasMore   = False
       , lwTruncated = False
       }

-- ---------------------------------------------------------------------------
-- The cron program runner (local arm)
-- ---------------------------------------------------------------------------

-- | Run a cron schedule's program locally: @proc@ (RawCommand — no shell,
-- literal argv), the given working directory, the inherited environment,
-- @std_in = NoStream@ (a program that reads stdin gets EOF), and a single
-- attempt bounded by 'psLimit' seconds.
--
-- Three things are deliberate (design D3):
--
--   * __stderr is drained on its own thread and discarded__. A sequential
--     read would block on a full pipe (64 KB) while the child blocks writing
--     stderr, and the run would die as a timeout instead of succeeding. It is
--     not stored: only the exit status or the timeout reason is.
--   * __the timeout is a single attempt__, not a retry: 'race' the run
--     against @threadDelay psLimit@; the loser is cancelled, which trips the
--     bracket cleanup's process-group kill. A retry would defeat the time
--     limit the caller asked for.
--   * __a timed-out run keeps what it printed__: the stdout drain publishes
--     its kept prefix and running count into an 'IORef' as it reads, and the
--     timeout arm reads that after cancelling — so the cancelled thread's
--     output is not lost.
runLocalProgram :: Maybe OutputSink -> ProgramSpec -> IO (Either UntrustedErr ProgramOutcome)
runLocalProgram mSink spec = do
  inherited <- getEnvironment
  let program = T.unpack (textBinName (psProgram spec))
      args    = map (T.unpack . textBinArg) (psArgs spec)
      cp = (proc program args)
             { std_in = NoStream, std_out = CreatePipe, std_err = CreatePipe
             , cwd = Just (psWorkdir spec), env = Just inherited
             , create_group = True }
  logExecDebug "[local program]" (program : args) (Just (psWorkdir spec)) []
  outRef <- newIORef ("", 0 :: Int)
  res <- try @IOException $
    withManagedProcess cp $ \ph _mIn mOut mErr -> do
      withAsync (maybe (pure ()) (drainCharsBoundedTo mSink outRef 4000) mOut) $ \aOut ->
        withAsync (maybe (pure ()) drainDiscarding mErr) $ \aErr -> do
          let waited = do
                ec <- waitForProcess ph
                wait aOut
                wait aErr
                pure ec
          race (threadDelay (max 0 (psLimit spec) * 1_000_000)) waited
  case res of
    Left ioErr -> pure (Left (UeIo (T.pack (show ioErr))))
    Right outcome -> do
      (kept, total) <- readIORef outRef
      pure $ Right $ case outcome of
        Left () -> ProgramOutcome (PeTimedOut (psLimit spec)) kept total
        Right ec -> ProgramOutcome (PeExited (exitCodeNumber ec)) kept total

-- | The exit status as the requirements speak of it: 0 for success.
exitCodeNumber :: ExitCode -> Int
exitCodeNumber ExitSuccess = 0
exitCodeNumber (ExitFailure n) = n

-- | Read a stream to end of file and drop it. Never accumulates, never
-- closes the pipe — so the child is never SIGPIPEed by its own stderr.
drainDiscarding :: Handle -> IO ()
drainDiscarding h = go
  where
    go = do
      chunk <- BS.hGetSome h 32768
      unless (BS.null chunk) go
