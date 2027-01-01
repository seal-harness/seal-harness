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
    identityArg = case keyFilePath (scKey cfg) of
      Nothing -> []
      Just f  -> ["-i", f, "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none"]
    authArgs = renderAuthOptions (scKey cfg)

renderAuthOptions :: MachineKey -> [String]
renderAuthOptions key =
  concatMap (\(k, v) -> ["-o", k <> "=" <> v]) (authOptions key)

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
    identityArg = case keyFilePath (scKey cfg) of
      Nothing -> []
      Just f  -> ["-i", f, "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none"]

isPasswordKey :: MachineKey -> Bool
isPasswordKey = \case
  MkPassword _ -> True
  _            -> False

muxArgs :: String -> [String]
muxArgs pool =
  [ "-o", "ControlMaster=auto"
  , "-o", "ControlPath=" <> sshMuxBaseDir </> (pool <> "-%C")
  , "-o", "ControlPersist=600"
  ]

{-# NOINLINE sshMuxBaseDir #-}
sshMuxBaseDir :: FilePath
sshMuxBaseDir = unsafePerformIO $ do
  home <- getHomeDirectory
  let d = home </> ".seal" </> "ssh-mux"
  ensureMuxDirAt d
  pure d

ensureMuxDirAt :: FilePath -> IO ()
ensureMuxDirAt d = do
  createDirectoryIfMissing True d
  setFileMode d 0o700

data RemoteRunner = RemoteRunner
  { runRemote      :: Maybe OutputSink -> [String] -> IO (Either ExecError Text)
  , runRemoteStdin :: Maybe OutputSink -> [String] -> ByteString -> IO (Either ExecError Text)
  , runRemoteStdinEnv :: Maybe OutputSink -> [(String, String)] -> [String] -> ByteString
                      -> IO (Either ExecError Text)
  , runRemoteEnv   :: Maybe OutputSink -> [(String, String)] -> [String] -> IO (Either ExecError Text)
  , runRemoteBytes :: [String] -> IO (Either ExecError (ByteString, Bool))
  , runRemoteStream :: forall r. [String] -> (Handle -> IO r) -> IO (Either ExecError r)
  }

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
      ensureMuxDirAt sshMuxBaseDir
      let (program, args) = case argv of
            (p : as) -> (p, as)
            []       -> error "runReal: empty argv (unreachable)"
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
                (out, _) <- readToSink mSink mOut maxOutput
                (err, _) <- readToSink mSink mErr maxOutput
                ec  <- waitForProcess ph
                pure (ec, out, err))
      case res of
        Left ioErr -> do
          logSshLaunchFailure argv ioErr
          pure (Left ExecRemoteUnreachable)
        Right (ExitSuccess, out, _) -> pure (Right out)
        Right (ExitFailure 255, _, err) -> do
          let classified = classifySshFailure err
          logSshFailure argv "exit=255" err classified
          pure (Left classified)
        Right (ExitFailure 127, _, err) -> do
          logSshFailure argv "exit=127" err ExecRemoteUnreachable
          pure (Left ExecRemoteUnreachable)
        Right (ExitFailure n, out, err) -> do
          let formatted = formatExitResult n out err
          logRemoteResult (Right formatted)
          pure (Right formatted)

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

classifySshFailure :: Text -> ExecError
classifySshFailure err
  | any (`T.isInfixOf` err)
      [ "REMOTE HOST IDENTIFICATION HAS CHANGED"
      , "has changed and you have requested strict checking" ] = ExecHostKeyMismatch
  | "Host key verification failed" `T.isInfixOf` err = ExecHostKeyUnknown
  | any (`T.isInfixOf` err)
      [ "Permission denied"
      , "Too many authentication failures"
      , "no mutual signature algorithm"
      ] = ExecAuthFailed (sanitiseSshReason err)
  | otherwise = ExecRemoteUnreachable

sanitiseSshReason :: Text -> Text
sanitiseSshReason raw = redactLikelySecrets (T.take 300 (lineOfInterest ls))
  where
    ls = [ T.strip l | l <- T.lines raw, not (T.null (T.strip l)) ]

    lineOfInterest = fromMaybe fallback . find isReason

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

    fallback = fromMaybe "ssh failed without a message"
                 (listToMaybe (reverse (filter (not . isChrome) ls)))

    isChrome l = T.all (== '@') l || "WARNING:" `T.isPrefixOf` l

redactLikelySecrets :: Text -> Text
redactLikelySecrets =
  T.unwords . map redactOne . T.words
  where
    redactOne w
      | "PRIVATE KEY" `T.isInfixOf` w = "<redacted>"
      | T.length w >= 32 && T.any (`elem` ("+/=" :: String)) w && T.any (`elem` ['A'..'Z']) w
          = "<redacted>"
      | otherwise = w

logRemoteResult :: Either ExecError Text -> IO ()
logRemoteResult result =
  case result of
    Left err ->
      globalLogIO WarningS (K.ls ("[remote ssh] transport failure: " <> T.pack (show err)))
    Right formatted
      | "[exit code: " `T.isInfixOf` formatted ->
          globalLogIO DebugS (K.ls ("[remote ssh] remote command failed: " <> T.strip formatted))
      | otherwise -> pure ()

logSshFailure :: [String] -> Text -> Text -> ExecError -> IO ()
logSshFailure argv status err classified =
  globalLogIO WarningS (K.ls
    ( "[remote ssh] transport failure: " <> T.pack (show classified)
      <> "; " <> status
      <> "; ssh=" <> describeSshArgv argv
      <> "; stderr=" <> detailOrNone (sanitiseSshDetail err)))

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

sanitiseSshDetail :: Text -> Text
sanitiseSshDetail =
  scrubbedText . scrubDetail (Just [])
    . T.unlines . map redactLikelySecrets . T.lines

runRemoteShell :: Maybe OutputSink -> RemoteRunner -> SshConfig -> ShellCommand -> IO (Either ExecError Text)
runRemoteShell mSink runner cfg cmd =
  let argv = sshExecArgv cfg (textShellCommand cmd)
  in runRemote runner mSink argv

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

mergeEnvReal :: [(String, String)] -> IO [(String, String)]
mergeEnvReal overrides =
  Map.toList . Map.union (Map.fromList overrides) . Map.fromList <$> getEnvironment
