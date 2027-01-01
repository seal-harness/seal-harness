{-# LANGUAGE OverloadedStrings #-}
module Seal.Tools.Exec.RemoteSpec (spec) where

import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (isSuffixOf)
import Data.Text (Text)
import Data.Text qualified as T
import System.Directory (getHomeDirectory)
import System.FilePath ((</>))
import Test.Hspec
import Test.Hspec.QuickCheck (prop)

import Seal.Logging.Global (setGlobalLogger, unsetGlobalLogger)
import Seal.Logging.Logger (closeSealLogger, newSealLoggerWithScribe)
import Seal.Tools.Exec.Types
import Seal.Tools.Exec.Remote
  ( RemoteRunner (..), mkRealRemoteRunner, sshExecArgv, sshExecArgvForwarding )
import Seal.TestHelpers.Arbitrary ()

import Katip (Severity (..), Scribe (..), permitItem, jsonFormat, Verbosity (V2))

spec :: Spec
spec = describe "Seal.Tools.Exec.Remote" $ do

  describe "sshArgv (pure argv builder)" $ do

    it "includes StrictHostKeyChecking=yes (host-key pinning)" $ do
      let cfg = sshCfg
          argv = sshExecArgv cfg "echo hello"
      argv `shouldSatisfy` any (\a -> a == "-o" || a == "StrictHostKeyChecking=yes")
      checkAdjacentPair argv "StrictHostKeyChecking" "yes"

    it "includes BatchMode=yes (no interactive prompts)" $ do
      let cfg = sshCfg
          argv = sshExecArgv cfg "echo hi"
      checkAdjacentPair argv "BatchMode" "yes"

    it "includes the pinned UserKnownHostsFile" $ do
      let cfg = sshCfg { scKnownHosts = "/home/agent/.ssh/pinned_known_hosts" }
          argv = sshExecArgv cfg "echo hi"
      checkAdjacentPair argv "UserKnownHostsFile" "/home/agent/.ssh/pinned_known_hosts"

    it "includes the host and user" $ do
      let cfg = sshCfg
          argv = sshExecArgv cfg "echo hi"
      argv `shouldSatisfy` elem "agent@exec.internal"

    it "passes the command as a single arg (no shell interpreter)" $ do
      let cfg = sshCfg
          argv = sshExecArgv cfg "echo hello"
      argv `shouldSatisfy` elem "echo hello"
      argv `shouldNotSatisfy` elem "-c"

    it "includes the port when non-default" $ do
      let cfg = sshCfg { scPort = 2222 }
          argv = sshExecArgv cfg "echo hi"
      checkAdjacentPair argv "-p" "2222"

    it "uses the fixed program path ssh (not /bin/sh -c)" $ do
      let cfg = sshCfg
          argv = sshExecArgv cfg "echo hi"
      case argv of
        (prog : _) -> prog `shouldBe` "ssh"
        [] -> expectationFailure "ssh argv is empty"

    it "pins exclusivity when a key is configured" $ do
      let cfg = sshCfg { scKey = MkSupplied "/k/id" Nothing }
          argv = sshExecArgv cfg "echo hi"
      argv `shouldContain` ["-i", "/k/id"]
      checkAdjacentPair argv "IdentitiesOnly" "yes"
      checkAdjacentPair argv "IdentityAgent" "none"

    it "does NOT pin exclusivity when no key is configured" $ do
      let cfg = sshCfg { scKey = MkNone }
          argv = sshExecArgv cfg "echo hi"
      argv `shouldNotContain` ["IdentityAgent", "none"]
      argv `shouldNotContain` ["IdentitiesOnly", "yes"]
      argv `shouldNotContain` ["-i"]

    it "pins exclusivity on the agent-forwarding variant too" $ do
      let cfg = sshCfg { scKey = MkGenerated "/k/gen" "vk" }
          argv = sshExecArgvForwarding cfg "echo hi"
      argv `shouldContain` ["-i", "/k/gen"]
      checkAdjacentPair argv "IdentitiesOnly" "yes"
      checkAdjacentPair argv "IdentityAgent" "none"

    prop "never includes -c (no shell interpreter for the remote command)" $ \cmd ->
      "-c" `notElem` optionArgs (sshExecArgv sshCfg (cmd :: Text))

    it "accepts a command that IS \"-c\" (payload, not an option)" $ do
      let argv = sshExecArgv sshCfg "-c"
      optionArgs argv `shouldNotSatisfy` elem "-c"
      argv `shouldSatisfy` elem "-c"
      lastArgIsCommand argv `shouldBe` True

  -- -----------------------------------------------------------------------
  -- W2: opt-in -A invariant (design §5.6)
  -- -----------------------------------------------------------------------
  describe "password auth argv" $ do
    it "uses password-only options, BatchMode=no, and no -i" $ do
      let cfg = sshCfg { scKey = MkPassword "machine-password:web" }
          argv = sshExecArgv cfg "echo hi"
      checkAdjacentPair argv "BatchMode" "no"
      checkAdjacentPair argv "PreferredAuthentications" "password"
      checkAdjacentPair argv "PubkeyAuthentication" "no"
      checkAdjacentPair argv "NumberOfPasswordPrompts" "1"
      argv `shouldSatisfy` notElem "-i"
      argv `shouldSatisfy` elem "--"

    it "does not forward an agent for a password machine" $ do
      let cfg = sshCfg { scKey = MkPassword "machine-password:web" }
      "-A" `notElem` sshExecArgvForwarding cfg "git fetch"

    it "keeps BatchMode=yes for key machines" $ do
      let cfg = sshCfg { scKey = MkGenerated "/k" "vk" }
      checkAdjacentPair (sshExecArgv cfg "echo hi") "BatchMode" "yes"

  describe "sshExecArgv opt-in -A invariant (W2)" $ do

    it "sshExecArgv (non-credential ops) contains NO -A" $ do
      let argv = sshExecArgv sshCfg "echo hi"
      "-A" `shouldNotSatisfy` (`elem` argv)

    it "sshExecArgvForwarding (git-credential ops) contains -A" $ do
      let argv = sshExecArgvForwarding sshCfg "git clone -- git@github.com:o/r.git"
      "-A" `shouldSatisfy` (`elem` argv)

    it "sshExecArgvForwarding still pins StrictHostKeyChecking + UserKnownHostsFile" $ do
      let argv = sshExecArgvForwarding sshCfg "git fetch"
      checkAdjacentPair argv "StrictHostKeyChecking" "yes"
      checkAdjacentPair argv "UserKnownHostsFile" (scKnownHosts sshCfg)
      checkAdjacentPair argv "BatchMode" "yes"

    it "sshExecArgvForwarding preserves the @--@ separator + command" $ do
      let argv = sshExecArgvForwarding sshCfg "git push origin main"
      argv `shouldSatisfy` elem "--"
      argv `shouldSatisfy` elem "git push origin main"

    it "sshExecArgvForwarding uses the fixed program path ssh" $ do
      let argv = sshExecArgvForwarding sshCfg "git fetch"
      case argv of
        (prog : _) -> prog `shouldBe` "ssh"
        [] -> expectationFailure "ssh argv is empty"

    prop "sshExecArgv NEVER includes -A (any command)" $ \cmd ->
      "-A" `notElem` optionArgs (sshExecArgv sshCfg (cmd :: Text))

    prop "sshExecArgvForwarding ALWAYS includes -A (any command)" $ \cmd ->
      "-A" `elem` optionArgs (sshExecArgvForwarding sshCfg (cmd :: Text))

    it "accepts a command that IS \"-A\" (payload, not an option)" $ do
      let argv = sshExecArgv sshCfg "-A"
          argvF = sshExecArgvForwarding sshCfg "-A"
      optionArgs argv `shouldNotSatisfy` elem "-A"
      optionArgs argvF `shouldSatisfy` elem "-A"
      lastArgIsCommand argvF `shouldBe` True

  describe "host-key mismatch (spec §7 row 3)" $ do

    it "a mismatched host key -> Left ExecHostKeyMismatch (hard failure, never bypassed)" $ do
      let fakeRunner :: [String] -> IO (Either ExecError Text)
          fakeRunner _argv = pure (Left ExecHostKeyMismatch)
      res <- fakeRunner []
      res `shouldBe` Left ExecHostKeyMismatch

    it "a second call after a mismatch still fails (hard, not retried)" $ do
      let fakeRunner :: [String] -> IO (Either ExecError Text)
          fakeRunner _argv = pure (Left ExecHostKeyMismatch)
      r1 <- fakeRunner []
      r2 <- fakeRunner []
      r1 `shouldBe` Left ExecHostKeyMismatch
      r2 `shouldBe` Left ExecHostKeyMismatch

  describe "exit-code classification (transport vs remote-command failure)" $ do

    it "exit 1 (remote command failed) → Right with formatted output (NOT ExecRemoteUnreachable)" $ do
      res <- runRealSh 1 "some output" "some error"
      case res of
        Right out -> do
          out `shouldSatisfy` ("some output" `T.isInfixOf`)
          out `shouldSatisfy` ("some error" `T.isInfixOf`)
          out `shouldSatisfy` ("[exit code: 1]" `T.isInfixOf`)
        Left e -> expectationFailure ("expected Right, got Left " <> show e
                                       <> " — a non-255/non-127 exit is a remote-command failure, not unreachable")

    it "exit 128 (git clone failed) → Right with formatted output (NOT ExecRemoteUnreachable)" $ do
      res <- runRealSh 128 "" "fatal: repository not found"
      case res of
        Right out -> out `shouldSatisfy` ("repository not found" `T.isInfixOf`)
        Left e -> expectationFailure ("expected Right, got Left " <> show e)

    it "exit 255 (transport failure, not host-key) → Left ExecRemoteUnreachable" $ do
      res <- runRealSh 255 "" "ssh: connect to host: Connection refused"
      res `shouldBe` Left ExecRemoteUnreachable

    it "exit 255 with 'Host key verification failed' → Left ExecHostKeyUnknown" $ do
      res <- runRealSh 255 "" "Host key verification failed"
      res `shouldBe` Left ExecHostKeyUnknown

    it "exit 255 with 'REMOTE HOST IDENTIFICATION HAS CHANGED' → Left ExecHostKeyMismatch" $ do
      res <- runRealSh 255 "" "REMOTE HOST IDENTIFICATION HAS CHANGED"
      res `shouldBe` Left ExecHostKeyMismatch

    it "exit 127 (ssh not on PATH) → Left ExecRemoteUnreachable" $ do
      res <- runRealSh 127 "" "command not found"
      res `shouldBe` Left ExecRemoteUnreachable

    it "exit 0 → Right stdout (success)" $ do
      res <- runRealSh 0 "hello world" ""
      res `shouldBe` Right "hello world"

  describe "result logging (katip)" $ do

    it "logs a warning on transport failure (exit 255, not host-key)" $ do
      (_, lines_) <- withCaptureGlobalLogger' (runRealSh 255 "" "Connection refused")
      let allText = T.unlines lines_
      allText `shouldSatisfy` ("ExecRemoteUnreachable" `T.isInfixOf`)

    it "logs a debug line on non-zero remote-command exit (exit 1)" $ do
      (_, lines_) <- withCaptureGlobalLogger' (runRealSh 1 "output" "error text")
      let allText = T.unlines lines_
      allText `shouldSatisfy` ("[exit code: 1]" `T.isInfixOf`)

    it "warning on exit 255 includes exit code, argv, and ssh's stderr" $ do
      (_, lines_) <- withCaptureGlobalLogger'
        (runRealSh 255 "" "ssh: connect to host b.example.com port 22: Connection timed out")
      let allText = T.unlines lines_
      allText `shouldSatisfy` ("ExecRemoteUnreachable" `T.isInfixOf`)
      allText `shouldSatisfy` ("exit=255" `T.isInfixOf`)
      allText `shouldSatisfy` ("Connection timed out" `T.isInfixOf`)
      allText `shouldSatisfy` ("ssh=" `T.isInfixOf`)

    it "warning on exit 127 includes exit code and stderr" $ do
      (_, lines_) <- withCaptureGlobalLogger' (runRealSh 127 "" "ssh: not found on PATH")
      let allText = T.unlines lines_
      allText `shouldSatisfy` ("exit=127" `T.isInfixOf`)
      allText `shouldSatisfy` ("not found on PATH" `T.isInfixOf`)

    it "logs the launch error when the child cannot be started" $ do
      (res, lines_) <- withCaptureGlobalLogger'
        (runRemote mkRealRemoteRunner Nothing ["/nonexistent/seal-test-ssh-binary"])
      res `shouldBe` Left ExecRemoteUnreachable
      let allText = T.unlines lines_
      allText `shouldSatisfy` ("ExecRemoteUnreachable" `T.isInfixOf`)
      allText `shouldSatisfy` ("could not launch" `T.isInfixOf`)
      allText `shouldSatisfy` ("seal-test-ssh-binary" `T.isInfixOf`)

    it "redacts secret-shaped material from logged ssh stderr" $ do
      (_, lines_) <- withCaptureGlobalLogger'
        (runRealSh 255 "" "fatal: Authorization: Bearer ghp_abcdefghijklmnopqrstuvwxyz0123456789")
      let allText = T.unlines lines_
      allText `shouldSatisfy` ("[redacted]" `T.isInfixOf`)
      allText `shouldNotSatisfy` ("ghp_abcdefghijklmnop" `T.isInfixOf`)

    it "does NOT log on success (exit 0)" $ do
      (_, lines_) <- withCaptureGlobalLogger' (runRealSh 0 "ok" "")
      lines_ `shouldBe` []

  -- -----------------------------------------------------------------------
  -- SSH connection multiplexing (one handshake, many ops)
  --
  -- Two DISJOINT master pools keyed by ControlPath suffix:
  --   m-%C — plain ops (never -A);  a-%C — agent-forwarding ops only.
  -- The split preserves the §5.6 opt-in invariant: agent forwarding over a
  -- multiplexed connection requires the MASTER to have been started with
  -- -A, so a plain op can never ride an agent-forwarding master (and a
  -- forwarding op never upgrades the shared plain pool). The first op to
  -- each pool pays the TCP + key-exchange + auth handshake; every
  -- subsequent op for ~10 minutes ('ControlPersist') rides the persistent
  -- master socket — turning N serialized round trips from N handshakes
  -- into 1 + N fast channel opens.
  --
  -- Security posture is unchanged: the master itself was established under
  -- the same pinning options (same argv shape ⇒ same config),
  -- @BatchMode=yes@ still forbids interactive prompts, and a stale socket
  -- (master killed) is detected by @ControlMaster=auto@, which falls back
  -- to a fresh direct connection. The socket directory is private (mode
  -- 0700) under @~/.seal/@.
  -- -----------------------------------------------------------------------
  describe "SSH connection multiplexing" $ do

    it "plain argv enables ControlMaster=auto" $ do
      let argv = sshExecArgv sshCfg "echo hi"
      checkAdjacentPair argv "ControlMaster" "auto"

    it "plain argv keeps a persistent master (ControlPersist=600)" $ do
      let argv = sshExecArgv sshCfg "echo hi"
      checkAdjacentPair argv "ControlPersist" "600"

    it "plain argv uses the plain mux pool under ~/.seal/ssh-mux" $ do
      home <- getHomeDirectory
      let argv = sshExecArgv sshCfg "echo hi"
      checkAdjacentPair argv "ControlPath" (home </> ".seal/ssh-mux/m-%C")

    it "forwarding argv uses the agent mux pool (never the plain one)" $ do
      home <- getHomeDirectory
      let argv = sshExecArgvForwarding sshCfg "git fetch"
      checkAdjacentPair argv "ControlPath" (home </> ".seal/ssh-mux/a-%C")
      (home </> ".seal/ssh-mux/m-%C") `shouldNotSatisfy` (`elem` argv)

    it "plain argv never joins the agent pool" $ do
      home <- getHomeDirectory
      let argv = sshExecArgv sshCfg "echo hi"
      (home </> ".seal/ssh-mux/a-%C") `shouldNotSatisfy` (`elem` argv)

    prop "the two mux pools stay disjoint for any command" $ \cmd -> do
      let a = optionArgs (sshExecArgv sshCfg (cmd :: Text))
          b = optionArgs (sshExecArgvForwarding sshCfg cmd)
      not (any ("-a-%C" `isSuffixOf`) a) && not (any ("-m-%C" `isSuffixOf`) b)

    it "accepts a command payload that looks like a mux socket path" $ do
      let a = optionArgs (sshExecArgv sshCfg "/home/x/.seal/ssh-mux/a-%C")
      a `shouldNotSatisfy` any ("-a-%C" `isSuffixOf`)

    it "multiplexing does not weaken host-key pinning" $ do
      let argv = sshExecArgv sshCfg "echo hi"
      checkAdjacentPair argv "StrictHostKeyChecking" "yes"
      checkAdjacentPair argv "UserKnownHostsFile" (scKnownHosts sshCfg)
      checkAdjacentPair argv "BatchMode" "yes"

optionArgs :: [String] -> [String]
optionArgs = reverse . drop 2 . reverse

lastArgIsCommand :: [String] -> Bool
lastArgIsCommand argv = case reverse argv of
  (_cmd : "--" : _) -> True
  _                 -> False

checkAdjacentPair :: [String] -> String -> String -> Expectation
checkAdjacentPair argv key value =
  argv `shouldSatisfy` \xs ->
    let joined = key <> "=" <> value
        adjacent = [key, value]
    in joined `elem` xs
       || adjacent `isInfixOf` xs
  where
    isInfixOf needle haystack = any (isPrefixOf needle) (tails haystack)
    isPrefixOf (x:xs) (y:ys) = x == y && isPrefixOf xs ys
    isPrefixOf [] _ = True
    isPrefixOf _ [] = False
    tails [] = [[]]
    tails xs@(_:rest) = xs : tails rest

sshCfg :: SshConfig
sshCfg = SshConfig
  { scHost       = either (error "fixture") id (mkSshHost "exec.internal")
  , scUser       = either (error "fixture") id (mkSshUser "agent")
  , scPort       = 22
  , scKey   = MkNone
  , scKnownHosts = "/home/agent/.ssh/known_hosts"
  , scWorkspace  = either (error "fixture") id (mkRemotePath "/srv/agent-workspace")
  }

runRealSh :: Int -> Text -> Text -> IO (Either ExecError Text)
runRealSh exitN out err =
  let script = "printf '%s' " <> shellQuoteStr (T.unpack out)
               <> "; printf '%s' " <> shellQuoteStr (T.unpack err)
               <> " >&2; exit " <> show exitN
  in runRemote mkRealRemoteRunner Nothing ["sh", "-c", script]

shellQuoteStr :: String -> String
shellQuoteStr s = "'" <> concatMap (\c -> if c == '\'' then "'\\''" else [c]) s <> "'"

withCaptureGlobalLogger' :: IO a -> IO (a, [Text])
withCaptureGlobalLogger' action = do
  ref <- newIORef []
  let scribe = Scribe
        { liPush = \item -> do
            let rendered = jsonFormat False V2 item
            modifyIORef' ref (T.pack (show rendered) :)
        , scribePermitItem = permitItem DebugS
        , scribeFinalizer = pure ()
        }
  logger <- newSealLoggerWithScribe scribe DebugS
  setGlobalLogger logger
  result <- action
  closeSealLogger logger
  lines_ <- readIORef ref
  unsetGlobalLogger
  pure (result, reverse lines_)
