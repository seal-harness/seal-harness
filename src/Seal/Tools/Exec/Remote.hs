{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RankNTypes #-}
-- | The remote SSH executor (the 'EbRemote' arm of 'ExecBackend'). Shells
-- out to the system @ssh@ binary via fixed argv (no shell interpreter)
-- with **mandatory host-key pinning**: @StrictHostKeyChecking=yes@ and a
-- pinned @UserKnownHostsFile@. A host-key mismatch is a hard security
-- failure ('ExecHostKeyMismatch'), never bypassed. Batch mode
-- (@BatchMode=yes@) prevents interactive prompts (a headless run cannot
-- confirm a new host key, so adoption fail-closes).
--
-- == Connection multiplexing
--
-- Every invocation joins one of TWO DISJOINT @ControlMaster=auto@ pools,
-- keyed by the 'ControlPath' suffix:
--
--   * @m-%C@ — plain sessions (never @-A@): discovery snapshots, file
--     reads/writes, shell execs.
--   * @a-%C@ — agent-forwarding sessions only (the git-credential ops that
--     pass @-A@).
--
-- The split preserves the §5.6 opt-in invariant: agent forwarding over a
-- multiplexed connection requires the /master/ process to have been started
-- with @-A@, so a plain op can never ride an agent-forwarding master (and a
-- forwarding op never upgrades the shared plain pool). The first op to each
-- pool pays the TCP + key-exchange + auth handshake; every subsequent op for
-- ~10 minutes ('ControlPersist') rides the persistent master socket — turning
-- N serialized round trips from N handshakes into 1 + N fast channel opens.
--
-- Security posture is unchanged: the master itself was established under the
-- same pinning options (same argv shape ⇒ same config), @BatchMode=yes@
-- still forbids interactive prompts, and a stale socket (master killed) is
-- detected by @ControlMaster=auto@, which falls back to a fresh direct
-- connection. The socket directory is private (mode 0700) under @~/.seal/@.
module Seal.Tools.Exec.Remote
  ( sshExecArgv
  , classifySshFailure
  , sanitiseSshReason
  , sshExecArgvForwarding
  , runRemoteShell
  , RemoteRunner (..)
  , mkRealRemoteRunner
  , mkFakeRemoteRunner
  , mkFakeRemoteRunnerRecording
  ) where

import Control.Exception (throwIO, try)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.IORef
import Data.List (find)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Directory (createDirectoryIfMissing, getHomeDirectory)
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO (Handle, hClose)
import System.IO.Unsafe (unsafePerformIO)
import System.Posix.Files (setFileMode)
import System.Process
  ( CreateProcess (..), StdStream (..), proc, waitForProcess
  )

import Seal.Tools.Args (ShellCommand, textShellCommand)
import Seal.Tools.Exec.Proc
  ( readBoundedMaybe, readToSink, readBoundedBytesMaybe, withManagedProcess )
import Seal.Tools.OutputLog (OutputSink)
import Seal.Tools.Exec.Types
import Seal.Logging.Global (globalLogIO)
import Seal.Security.Scrub (scrubDetail, scrubbedText)

import Katip qualified as K (ls)
import Katip (Severity (..))

-- | Build the fixed argv for an SSH exec. The argv is:
--
-- @ssh -o StrictHostKeyChecking=yes -o BatchMode=yes -o
-- UserKnownHostsFile=\<pinned\> [-p \<port\>] [-i \<identity\>] user\@host
-- -- \<command\>@
--
-- The @--@ separator guards against option injection from the command
-- (the validated 'ShellCommand' is passed as a single arg, not
-- interpreted as ssh flags). No @-c@ shell interpreter — the command runs
-- as the remote user's default shell, but the command string is a single
-- argv element (ssh itself passes it to the remote shell, but the
-- *local* argv is fixed, no shell wrapping).
--
-- Agent forwarding is OFF (no @-A@) — this is the default for all
-- non-credential ops (SHELL_EXEC, file writes, process ops). Git-credential
-- ops (clone/fetch/pull/push with a deploy key) use 'sshExecArgvForwarding'
-- to opt in to @-A@ so the forwarded @SSH_AUTH_SOCK@ reaches the remote
-- @git@. A blanket @-A@ would widen the signing-oracle surface; opt-in
-- per git-op is the security-critical invariant (design §5.6, W2 DoD).
sshExecArgv :: SshConfig -> Text -> [String]
sshExecArgv cfg cmd =
  [ "ssh"
  , "-o", "StrictHostKeyChecking=yes"
  , "-o", "UserKnownHostsFile=" <> scKnownHosts cfg
  ]
  <> authArgs
  <> muxArgs "m"
  <> portArg
  <> identityArg
  <> [ userAtHost
     , "--"
     , T.unpack cmd
     ]
  where
    userAtHost = T.unpack (getSshUser (scUser cfg)) <> "@"
                 <> T.unpack (getSshHost (scHost cfg))
    portArg = case scPort cfg of
      22 -> []
      p  -> ["-p", show p]
    -- Naming a key must make it the ONLY identity offered. Without these two
    -- options ssh keeps the agent and all five default identity files in play,
    -- and the named key competes inside MaxAuthTries=6 — the most likely cause
    -- of #424. Verified via @ssh -G@: @-i <p> -o IdentitiesOnly=yes -o
    -- IdentityAgent=none@ yields exactly one @identityfile@ and @identityagent
    -- none@.
    --
    -- Conditional on the key being configured, never unconditional:
    -- @IdentitiesOnly=yes@ with NO @-i@ suppresses the agent keys you want on
    -- macOS's bundled ssh (the trap documented at SourceControl/Clone.hs:479).
    identityArg = case keyFilePath (scKey cfg) of
      Nothing -> []
      Just f  -> ["-i", f, "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none"]
    authArgs = renderAuthOptions (scKey cfg)

-- | Render the mode-owned options as ssh argv. 'authOptions' is the single
-- owner of @BatchMode@; see its note.
renderAuthOptions :: MachineKey -> [String]
renderAuthOptions key =
  concatMap (\(k, v) -> ["-o", k <> "=" <> v]) (authOptions key)

-- | Variant of 'sshExecArgv' that adds @-A@ (forward the agent). Used by
-- git-credential ops (clone/fetch/pull/push with a deploy key) so the
-- remote @git@ can sign via the forwarded @SSH_AUTH_SOCK@. The @-A@ is
-- opt-in per git-op — non-credential remote ops use 'sshExecArgv' (no
-- @-A@) to keep the signing-oracle surface minimal (design §5.6).
--
-- The remote arm of 'uioShellExecGitEnv' (UntrustedIO.hs) uses this for
-- deploy-key ops. The @SSH_AUTH_SOCK@ /
-- @SSH_AGENT_PID@ are stripped from the env prefix (the forwarded socket
-- replaces them) and the @known_hosts@ content is written to a remote
-- temp file so @GIT_SSH_COMMAND@'s @UserKnownHostsFile=@ resolves on the
-- remote machine. PAT ops work on both executors (token in argv, no
-- agent).
sshExecArgvForwarding :: SshConfig -> Text -> [String]
sshExecArgvForwarding cfg cmd =
  [ "ssh" ]
  <> ["-A" | not (isPasswordKey (scKey cfg))]
  <> [ "-o", "StrictHostKeyChecking=yes"
     , "-o", "UserKnownHostsFile=" <> scKnownHosts cfg
     ]
  <> renderAuthOptions (scKey cfg)
  <> muxArgs "a"
  <> portArg
  <> identityArg
  <> [ userAtHost
     , "--"
     , T.unpack cmd
     ]
  where
    userAtHost = T.unpack (getSshUser (scUser cfg)) <> "@"
                 <> T.unpack (getSshHost (scHost cfg))
    portArg = case scPort cfg of
      22 -> []
      p  -> ["-p", show p]
    -- Same exclusivity as 'sshExecArgv'; see the note there.
    identityArg = case keyFilePath (scKey cfg) of
      Nothing -> []
      Just f  -> ["-i", f, "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none"]

-- | Password machines have no agent identity to forward.
isPasswordKey :: MachineKey -> Bool
isPasswordKey = \case
  MkPassword _ -> True
  _            -> False

-- | The multiplexing options for one master pool. @pool@ is @\"m\"@ (plain)
-- or @\"a\"@ (agent-forwarding); the ControlPath suffix keeps the pools
-- disjoint. @%C@ is ssh's hash of |local host|local port|remote host|remote
-- port, so each target gets its own master even within one pool.
muxArgs :: String -> [String]
muxArgs pool =
  [ "-o", "ControlMaster=auto"
  , "-o", "ControlPath=" <> sshMuxBaseDir </> (pool <> "-%C")
  , "-o", "ControlPersist=600"
  ]

-- | The absolute mux socket directory, @~/.seal/ssh-mux@ (mode 0700),
-- created once at first use. An absolute path (not a @~@-form) so the argv
-- builder stays pure without relying on ssh's tilde expansion of @-o@
-- values; 'ensureMuxDir' re-ensures it before every spawn.
{-# NOINLINE sshMuxBaseDir #-}
sshMuxBaseDir :: FilePath
sshMuxBaseDir = unsafePerformIO $ do
  home <- getHomeDirectory
  let d = home </> ".seal" </> "ssh-mux"
  ensureMuxDirAt d
  pure d

-- | Idempotently create the mux socket directory with private permissions.
ensureMuxDirAt :: FilePath -> IO ()
ensureMuxDirAt d = do
  createDirectoryIfMissing True d
  setFileMode d 0o700

-- | The SSH runner seam — a record of two IO actions:
--
--   * 'runRemote' runs an argv with no stdin (the existing path, used by
--     'runRemoteShell' and the command opcodes).
--   * 'runRemoteStdin' runs an argv with a stdin payload (used by the
--     remote 'UntrustedIO' arm for file writes — the content is piped
--     over the SSH channel, never interpolated into the command string).
--
-- The real implementation ('mkRealRemoteRunner') uses 'System.Process';
-- tests supply a fake (via 'mkFakeRemoteRunner' or
-- 'mkFakeRemoteRunnerRecording') that simulates unreachable /
-- host-key-mismatch / canned-stdout, and records the argv + stdin for
-- assertions.
data RemoteRunner = RemoteRunner
  { runRemote      :: Maybe OutputSink -> [String] -> IO (Either ExecError Text)
  , runRemoteStdin :: Maybe OutputSink -> [String] -> ByteString -> IO (Either ExecError Text)
  , runRemoteStdinEnv :: Maybe OutputSink -> [(String, String)] -> [String] -> ByteString
                      -> IO (Either ExecError Text)
    -- ^ Stdin, plus local env overrides for the @ssh@ process. The sibling of
    -- 'runRemoteEnv' for the payload-carrying seam: without it a caller that
    -- needs BOTH (the askpass environment and a stdin payload) had to pick one,
    -- and the secret-bearing paths picked stdin. See 'armRunner' in
    -- "Seal.Session.Workdir" — the askpass env is a property of the transport,
    -- not of the call, so it has to ride whichever seam the call uses.
  , runRemoteEnv   :: Maybe OutputSink -> [(String, String)] -> [String] -> IO (Either ExecError Text)
    -- ^ Run an argv with local env overrides MERGED over the inherited
    -- environment. Used by the deploy-key remote clone path: the local
    -- @ssh -A@ process needs the SEAL agent's @SSH_AUTH_SOCK@ (not the
    -- ambient one) so the forwarded agent has the deploy key loaded.
  , runRemoteBytes :: [String] -> IO (Either ExecError (ByteString, Bool))
    -- ^ Like 'runRemote' but returns raw 'ByteString' (no UTF-8 decode).
    -- Used by the file explorer's download endpoint so binary files are
    -- served without UTF-8 corruption from the transport's lenient decode.
  , runRemoteStream :: forall r. [String] -> (Handle -> IO r) -> IO (Either ExecError r)
    -- ^ Run an argv and hand the stdout 'Handle' to a callback that decides
    -- how much to read. No 50K cap — used for chunked downloads (WU-1).
  }

-- | The real SSH runner via 'System.Process'. Fail-closed: any IOError or
-- non-zero exit becomes a structured 'ExecError'. Exit code 255 with a
-- "Host key verification failed" stderr → 'ExecHostKeyMismatch' (hard
-- failure, never bypassed).
mkRealRemoteRunner :: RemoteRunner
mkRealRemoteRunner = RemoteRunner
  { runRemote      = \mSink -> runReal mSink Nothing []
  , runRemoteStdin = \mSink argv stdinBytes -> runReal mSink (Just stdinBytes) [] argv
  , runRemoteStdinEnv = \mSink env argv stdinBytes ->
      runReal mSink (Just stdinBytes) env argv
  , runRemoteStream = runRealStream Nothing []
  , runRemoteEnv   = (`runReal` Nothing)
  , runRemoteBytes = runRealBytes Nothing []
  }
  where
    runReal :: Maybe OutputSink -> Maybe ByteString -> [(String, String)] -> [String] -> IO (Either ExecError Text)
    runReal mSink mStdin envExtras argv = do
      -- Re-ensure the mux socket dir before every spawn (guards against a
      -- mid-run deletion; ssh fatals if ControlPath is uncreatable).
      ensureMuxDirAt sshMuxBaseDir
      let (program, args) = case argv of
            (p : as) -> (p, as)
            []       -> error "runReal: empty argv (unreachable)"
          cp0 = (proc program args)
                  { std_out = CreatePipe, std_err = CreatePipe
                  , create_group = True
                  }
          -- ^ @create_group = True@ puts the ssh child in its own POSIX
          -- process group so 'withManagedProcess' can kill the whole group
          -- on cleanup (SIGTERM → grace → SIGKILL). Killing the local ssh
          -- process closes the SSH channel, which terminates the remote
          -- command (design Risks §2 — a backgrounded remote child via
          -- @setsid ... &@ survives, accepted v1 limitation).
          cp1 = case mStdin of
            Nothing -> cp0 { std_in = NoStream }
            Just _  -> cp0 { std_in = CreatePipe }
      mEnv <- case envExtras of
        [] -> pure Nothing
        xs -> Just <$> mergeEnvReal xs
      let cp = cp1 { env = mEnv }
          maxOutput = 50_000  -- bounded output cap (Task 4)
      res <- try @IOError
             (withManagedProcess cp $ \ph mIn mOut mErr -> do
                -- Pipe the stdin payload (if any) to the process and close
                -- the write end so the remote @cat@/@tee@ sees EOF.
                case (mIn, mStdin) of
                  (Just hIn, Just bs) -> do
                    BS.hPut hIn bs
                    hClose hIn
                  _ -> pure ()
                (out, _) <- readToSink mSink mOut maxOutput
                (err, _) <- readToSink mSink mErr maxOutput
                ec  <- waitForProcess ph
                pure (ec, out, err))
      case res of
        Left ioErr -> do
          logSshLaunchFailure argv ioErr
          pure (Left ExecRemoteUnreachable)  -- launch fail = unreachable
        Right (ExitSuccess, out, _) -> pure (Right out)
        Right (ExitFailure 255, _, err) -> do
          -- 255 is ssh itself failing, for any reason. Classify it rather than
          -- collapsing every case to "unreachable"; the old behaviour is why a
          -- rejected key looked identical to a dead network.
          let classified = classifySshFailure err
          logSshFailure argv "exit=255" err classified
          pure (Left classified)
        Right (ExitFailure 127, _, err) -> do
          logSshFailure argv "exit=127" err ExecRemoteUnreachable
          pure (Left ExecRemoteUnreachable)  -- ssh not on PATH
        Right (ExitFailure n, out, err) -> do
          let formatted = formatExitResult n out err
          logRemoteResult (Right formatted)
          pure (Right formatted)  -- remote command's own exit code, propagated by ssh

    -- | Like 'runReal' but returns raw 'ByteString' (no UTF-8 decode).
    -- Used by the file explorer's download endpoint so binary files are
    -- served without corruption. Error handling mirrors 'runReal' but
    -- on non-zero exit the formatted error text is discarded (the file
    -- explorer maps all exec failures to 'FeExec' regardless).
    runRealBytes :: Maybe ByteString -> [(String, String)] -> [String]
                 -> IO (Either ExecError (ByteString, Bool))
    runRealBytes mStdin envExtras argv = do
      ensureMuxDirAt sshMuxBaseDir
      let (program, args) = case argv of
            (p : as) -> (p, as)
            []       -> error "runRealBytes: empty argv (unreachable)"
          cp0 = (proc program args)
                  { std_out = CreatePipe, std_err = CreatePipe
                  , create_group = True
                  }
          cp1 = case mStdin of
            Nothing -> cp0 { std_in = NoStream }
            Just _  -> cp0 { std_in = CreatePipe }
      mEnv <- case envExtras of
        [] -> pure Nothing
        xs -> Just <$> mergeEnvReal xs
      let cp = cp1 { env = mEnv }
          maxOutput = 50_000
      res <- try @IOError
             (withManagedProcess cp $ \ph mIn mOut mErr -> do
                case (mIn, mStdin) of
                  (Just hIn, Just bs) -> do
                    BS.hPut hIn bs
                    hClose hIn
                  _ -> pure ()
                (outBytes, outTruncated) <-
                  readBoundedBytesMaybe mOut maxOutput
                _errText <- readBoundedMaybe mErr maxOutput
                ec <- waitForProcess ph
                pure (ec, outBytes, outTruncated, _errText))
      case res of
        Left ioErr -> do
          logSshLaunchFailure argv ioErr
          pure (Left ExecRemoteUnreachable)
        Right (ExitSuccess, out, trunc, _) -> pure (Right (out, trunc))
        Right (ExitFailure 255, _, _, err) -> do
          let classified = classifySshFailure err
          logSshFailure argv "exit=255" err classified
          pure (Left classified)
        Right (ExitFailure n, _, _, err) -> do
          logSshFailure argv ("exit=" <> T.pack (show n)) err ExecRemoteUnreachable
          pure (Left ExecRemoteUnreachable)

    -- | Run an argv and hand the stdout 'Handle' to a callback that decides
    -- how much to read (NO 50K cap). Used by the file explorer's chunked
    -- download path ('feReadRange') so 4 MiB chunks are not truncated.
    -- Error handling mirrors 'runRealBytes': a launch failure or non-zero
    -- exit becomes 'ExecRemoteUnreachable' (the file explorer maps all exec
    -- failures to 'FeExec' regardless). The child is reaped by
    -- 'withManagedProcess' after the callback returns.
    runRealStream :: forall r. Maybe ByteString -> [(String, String)] -> [String]
                  -> (Handle -> IO r) -> IO (Either ExecError r)
    runRealStream mStdin envExtras argv action = do
      ensureMuxDirAt sshMuxBaseDir
      let (program, args) = case argv of
            (p : as) -> (p, as)
            []       -> error "runRealStream: empty argv (unreachable)"
          cp0 = (proc program args)
                  { std_out = CreatePipe, std_err = CreatePipe
                  , create_group = True
                  }
          cp1 = case mStdin of
            Nothing -> cp0 { std_in = NoStream }
            Just _  -> cp0 { std_in = CreatePipe }
      mEnv <- case envExtras of
        [] -> pure Nothing
        xs -> Just <$> mergeEnvReal xs
      let cp = cp1 { env = mEnv }
      res <- try @IOError
             (withManagedProcess cp $ \ph mIn mOut mErr -> do
                case (mIn, mStdin) of
                  (Just hIn, Just bs) -> do
                    BS.hPut hIn bs
                    hClose hIn
                  _ -> pure ()
                -- This runner always sets std_out = CreatePipe, so the handle
                -- is present; the Maybe shape is for capture's caller-supplied
                -- combined stream. Absence is reported as a transport failure
                -- rather than silently returning no bytes.
                r <- case mOut of
                       Just hOut -> action hOut
                       Nothing   -> throwIO (userError "runRealStream: stdout not piped")
                _errText <- readBoundedMaybe mErr 50_000
                ec <- waitForProcess ph
                pure (ec, r, _errText))
      case res of
        Left ioErr -> do
          logSshLaunchFailure argv ioErr
          pure (Left ExecRemoteUnreachable)
        Right (ExitSuccess, r, _) -> pure (Right r)
        Right (ExitFailure n, _, err) -> do
          logSshFailure argv ("exit=" <> T.pack (show n)) err ExecRemoteUnreachable
          pure (Left ExecRemoteUnreachable)

-- | Classify a failed @ssh@ (exit 255) into an 'ExecError' that names what
-- actually went wrong, keeping ssh's own sentence.
--
-- Why this exists: @ssh@ uses 255 for *every* failure of its own — DNS, refused
-- connection, timeout, unknown host key, and a rejected key. Collapsing them to
-- "unreachable" told the operator to check the network when the machine was
-- fine and the key was not in its @authorized_keys@. That is precisely the
-- confusion #424 was filed about, reproduced in the error message itself.
--
-- The returned 'Text' is ssh's reason, sanitised by 'sanitiseSshReason': first
-- line only, bounded, and with anything shaped like a secret removed. It is for
-- a log and for the operator; it never reaches the model (see
-- 'Seal.ISA.Ops.Machine.execErrorToMachineError').
classifySshFailure :: Text -> ExecError
classifySshFailure err
  -- ORDER MATTERS, and this guard must stay first.
  --
  -- When a host key has *changed*, ssh prints BOTH the "REMOTE HOST
  -- IDENTIFICATION HAS CHANGED" banner and, on the final line, "Host key
  -- verification failed." Both guards below match that one stderr. Testing the
  -- unknown-key sentinel first therefore classified a real mismatch as
  -- 'ExecHostKeyUnknown' — and 'ExecHostKeyUnknown' is the TOFU adoption
  -- candidate, so a possible man-in-the-middle would have been handed the
  -- add-this-key prompt. The two cases are indistinguishable by substring
  -- alone; only the order separates them.
  --
  -- The regression was invisible to a unit test built from a one-line string,
  -- which cannot express that real ssh emits both lines. See
  -- @realStderrHostKeyChanged@ in MachineProbeSpec for the captured fixture.
  | any (`T.isInfixOf` err)
      [ "REMOTE HOST IDENTIFICATION HAS CHANGED"
      , "has changed and you have requested strict checking" ] = ExecHostKeyMismatch
  | "Host key verification failed" `T.isInfixOf` err = ExecHostKeyUnknown
  -- A rejected key. ssh says "Permission denied (publickey)" or, when it tried
  -- too many, "Too many authentication failures" — the latter being the exact
  -- symptom of offering a named key alongside the agent and five defaults.
  | any (`T.isInfixOf` err)
      [ "Permission denied"
      , "Too many authentication failures"
      , "no mutual signature algorithm"
      ] = ExecAuthFailed (sanitiseSshReason err)
  -- Everything else really is a transport problem.
  | otherwise = ExecRemoteUnreachable

-- | Reduce ssh's stderr to one bounded, safe line.
--
-- ssh's stderr can echo the @-i@ path, the user, and (with a misconfigured
-- helper) a passphrase. What is wanted for diagnosis is the reason, not the
-- material, so this keeps the first meaningful line and redacts any token that
-- could be a secret.
sanitiseSshReason :: Text -> Text
sanitiseSshReason raw = redactLikelySecrets (T.take 300 (lineOfInterest ls))
  where
    ls = [ T.strip l | l <- T.lines raw, not (T.null (T.strip l)) ]

    -- Pick the line that explains the failure, not the first line printed.
    -- ssh is chatty: a warning about ~/.ssh/config, a note about pseudo-terminals
    -- and a known-hosts notice all precede the actual reason, and reporting the
    -- first of them told an operator about an unrelated option while their key
    -- was being refused.
    lineOfInterest = fromMaybe fallback . find isReason

    -- The phrases ssh uses when it is explaining a failure to authenticate or
    -- connect. Order does not matter: the first match in the output wins.
    isReason l = any (`T.isInfixOf` l)
      [ "Permission denied"
      , "Too many authentication failures"
      , "Host key verification failed"
      , "REMOTE HOST IDENTIFICATION HAS CHANGED"
      , "has changed and you have requested strict checking"
      , "no mutual signature algorithm"
      , "Could not resolve hostname"
      , "Connection refused"
      , "Connection timed out"
      , "Operation timed out"
      , "Network is unreachable"
      , "Connection closed"
      , "Broken pipe"
      , "No route to host"
      ]

    -- Nothing recognised: keep the last line, which is where ssh puts a
    -- one-line summary, rather than the first, which is usually a warning.
    fallback = fromMaybe "ssh failed without a message"
                 (listToMaybe (reverse (filter (not . isChrome) ls)))

    -- Banner art and warnings that never explain anything.
    isChrome l = T.all (== '@') l || "WARNING:" `T.isPrefixOf` l

-- | Last-ditch redaction of anything that looks like secret material in a log
-- line. 'redactEnv' handles known variable NAMES; this handles a value that
-- arrived inside a message.
redactLikelySecrets :: Text -> Text
redactLikelySecrets =
  T.unwords . map redactOne . T.words
  where
    redactOne w
      | "PRIVATE KEY" `T.isInfixOf` w = "<redacted>"
      | T.length w >= 32 && T.any (`elem` ("+/=" :: String)) w && T.any (`elem` ['A'..'Z']) w
          = "<redacted>"
      | otherwise = w

-- | Emit a katip log line for the result of a remote SSH exec. Transport
-- failures (launch fail, exit 255, exit 127) log at 'WarningS' with the
-- ssh argv, exit status, and redacted stderr so an operator can see what
-- ssh itself reported. A non-zero remote-command exit logs at 'DebugS'
-- (the command ran but failed — the formatted output with the exit code
-- is logged for diagnosis). Success (exit 0) is NOT logged (the common
-- case; logging every successful exec would be noise).
logRemoteResult :: Either ExecError Text -> IO ()
logRemoteResult result =
  case result of
    Left err ->
      globalLogIO WarningS (K.ls ("[remote ssh] transport failure: " <> T.pack (show err)))
    Right formatted
      | "[exit code: " `T.isInfixOf` formatted ->
          globalLogIO DebugS (K.ls ("[remote ssh] remote command failed: " <> T.strip formatted))
      | otherwise -> pure ()  -- success (exit 0) — no log

-- | Warning line for a transport failure, carrying enough detail to tell what
-- ssh itself saw. The command after @--@ is replaced by a placeholder: it can
-- carry token-bearing material (for example a git URL), and it is not what
-- failed when ssh exits before running it.
logSshFailure :: [String] -> Text -> Text -> ExecError -> IO ()
logSshFailure argv status err classified =
  globalLogIO WarningS (K.ls
    ( "[remote ssh] transport failure: " <> T.pack (show classified)
      <> "; " <> status
      <> "; ssh=" <> describeSshArgv argv
      <> "; stderr=" <> detailOrNone (sanitiseSshDetail err)))

-- | Warning line for a failure to spawn the local child at all (missing ssh,
-- permission error). Without the exception text the operator only saw
-- "unreachable".
logSshLaunchFailure :: [String] -> IOError -> IO ()
logSshLaunchFailure argv ioErr =
  globalLogIO WarningS (K.ls
    ( "[remote ssh] transport failure: " <> T.pack (show ExecRemoteUnreachable)
      <> "; could not launch: " <> sanitiseSshDetail (T.pack (show ioErr))
      <> "; ssh=" <> describeSshArgv argv))

describeSshArgv :: [String] -> Text
describeSshArgv argv =
  case break (== "--") argv of
    (opts, _ : _) -> sanitiseSshDetail (T.pack (show opts)) <> " -- <command omitted>"
    (opts, [])    -> sanitiseSshDetail (T.pack (show opts))

detailOrNone :: Text -> Text
detailOrNone t = if T.null (T.strip t) then "(none)" else t

-- | Bounded, secret-redacted ssh output for a diagnostic log line. Unlike
-- 'sanitiseSshReason', which keeps one line for an operator sentence, this
-- keeps the whole message (up to the scrubber's cap) so a warning about
-- ~/.ssh/config or a multiplexing failure is not lost behind the final line.
sanitiseSshDetail :: Text -> Text
sanitiseSshDetail =
  scrubbedText . scrubDetail (Just [])
    . T.unlines . map redactLikelySecrets . T.lines

-- | Run a shell command via the remote SSH executor. The command is a
-- validated 'ShellCommand' (NUL rejected). Returns the stdout or a
-- structured 'ExecError'. Agent forwarding is OFF (no @-A@); the
-- git-credential path uses the forwarding exec variants instead.
runRemoteShell :: Maybe OutputSink -> RemoteRunner -> SshConfig -> ShellCommand -> IO (Either ExecError Text)
runRemoteShell mSink runner cfg cmd =
  let argv = sshExecArgv cfg (textShellCommand cmd)
  in runRemote runner mSink argv

-- | A fake 'RemoteRunner' that always returns a canned result (the
-- 'Either' is supplied by the caller). The argv + stdin are ignored.
-- Useful for the unreachable / host-key-mismatch tests.
mkFakeRemoteRunner :: Either ExecError Text -> RemoteRunner
mkFakeRemoteRunner canned = RemoteRunner
  { runRemote      = \_sink _argv -> pure canned
  , runRemoteStdin = \_sink _argv _stdin -> pure canned
  , runRemoteStdinEnv = \_sink _env _argv _stdin -> pure canned
  , runRemoteStream = \_argv _action -> pure (Left ExecRemoteUnreachable)
  , runRemoteEnv   = \_sink _env _argv -> pure canned
  , runRemoteBytes = \_argv -> pure $ case canned of
      Left e  -> Left e
      Right t -> Right (TE.encodeUtf8 t, False)
  }

-- | A fake 'RemoteRunner' that records every call's argv + stdin into an
-- 'IORef' (oldest-last) and returns a canned result. Used by the remote
-- 'UntrustedIO' tests to assert the SSH argv + piped content are correct
-- (file ops go through SSH, not the local FS). The recorded entry is
-- @(argv, mStdin)@ — 'Nothing' for the no-stdin path, @'Just' bytes@ for
-- the stdin path.
mkFakeRemoteRunnerRecording
  :: IORef [([String], Maybe ByteString)]
  -> Either ExecError Text
  -> RemoteRunner
mkFakeRemoteRunnerRecording ref canned = RemoteRunner
  { runRemote      = \_sink argv -> do
      modifyIORef' ref (++ [(argv, Nothing)])
      pure canned
  , runRemoteStdin = \_sink argv stdin -> do
      modifyIORef' ref (++ [(argv, Just stdin)])
      pure canned
  , runRemoteStdinEnv = \_sink _env argv stdin -> do
      modifyIORef' ref (++ [(argv, Just stdin)])
      pure canned
  , runRemoteStream = \argv _action -> do
      modifyIORef' ref (++ [(argv, Nothing)])
      pure (Left ExecRemoteUnreachable)
  , runRemoteEnv = \_sink _env argv -> do
      modifyIORef' ref (++ [(argv, Nothing)])
      pure canned
  , runRemoteBytes = \argv -> do
      modifyIORef' ref (++ [(argv, Nothing)])
      pure $ case canned of
        Left e  -> Left e
        Right t -> Right (TE.encodeUtf8 t, False)
  }

-- | Merge env overrides over the inherited environment (overrides win).
-- Mirrors 'mergeEnv' in 'UntrustedIO.hs' but kept local to avoid a
-- circular import.
mergeEnvReal :: [(String, String)] -> IO [(String, String)]
mergeEnvReal overrides =
  Map.toList . Map.union (Map.fromList overrides) . Map.fromList <$> getEnvironment
