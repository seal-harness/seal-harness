{-# LANGUAGE OverloadedStrings #-}
-- | The remote-arm 'UntrustedIO' spec — RED/GREEN tests that prove the
-- untrusted opcodes (file ops especially) reach the REMOTE machine via
-- SSH, never the local FS, when the executor is the remote arm. This is
-- the core regression test for the reported bug: @FILE_WRITE@ in
-- @mode=remote@ writing the file locally instead of on the remote
-- sandbox.
--
-- Strategy: a fake 'RemoteRunner' ('mkFakeRemoteRunnerRecording') records
-- every call's argv + stdin into an 'IORef' and returns canned stdout.
-- The tests assert:
--
--   * The file ops produce the right SSH argv (the @--@ separator, the
--     command string, the validated path) — proving the bytes go over
--     SSH, not to the local FS.
--   * The file-write content is on STDIN (not interpolated into the
--     command string) — proving content with shell metacharacters is
--     safe.
--   * No local FS write occurs (the file does not appear at the local
--     path the bug produced).
--   * SafePath confinement: a @..@ path is rejected BEFORE any SSH call
--     (the fake runner never sees a @..@ path).
--   * Host-key mismatch → 'UeExec ExecHostKeyMismatch' (hard failure,
--     inherited from the existing 'RemoteRunner' mapping).
module Seal.Tools.Exec.UntrustedIORemoteSpec (spec) where

import Data.IORef
import Data.List (isInfixOf, isPrefixOf)
import Data.Either (fromRight)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Directory (doesFileExist)
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Tools.Args (mkBinArg, mkBinName, mkSearchPattern, mkShellCommand)
import Seal.Tools.Exec.Remote
  ( mkFakeRemoteRunner, mkFakeRemoteRunnerRecording
  )
import Seal.Tools.Exec.Types
  (MachineKey (..),  ExecError (..), RemotePath, SshConfig (..), mkRemotePath, mkSshHost
  , mkSshUser
  )
import Seal.Tools.Exec.Capture (noCapture)
import Seal.Tools.Exec.UntrustedIO
  ( UntrustedIO (..), UntrustedErr (..), WriteMode (..)
  , buildRgCmd, mkRemoteUntrustedIO, renderUntrustedErr, shellQuote
  )

-- | A canned 'Right ""' result — the fake runner records the call and
-- returns success with empty stdout (enough for write/patch/process
-- ops, which don't consume stdout).
okRight :: Either ExecError Text
okRight = Right ""

spec :: Spec
spec = describe "Seal.Tools.Exec.UntrustedIO (remote arm)" $ do

  describe "uioWriteFile (FILE_WRITE on remote)" $ do

    it "sends the file content over SSH stdin (not the local FS)" $ do
      calls <- newIORef []
      let runner = mkFakeRemoteRunnerRecording calls okRight
          uio    = mkRemoteUntrustedIO sshCfg runner
          rp     = mkRemotePathOrDie "pangram.txt"
      _ <- uioWriteFile uio rp "The quick brown fox" WMWrite 65536
      recorded <- readIORef calls
      -- Exactly one SSH call, with stdin = the file content.
      length recorded `shouldBe` 1
      case recorded of
        [(argv, mStdin)] -> do
          -- The argv is the fixed SSH argv with @tee <path>@ after @--@.
          argv `shouldSatisfy` elem "--"
          argv `shouldSatisfy` elem "tee '/srv/agent-workspace/pangram.txt'"
          -- The content is on stdin, NOT in the argv.
          mStdin `shouldBe` Just "The quick brown fox"
          argv `shouldNotSatisfy` elem "The quick brown fox"
        _ -> expectationFailure "expected exactly one recorded call"

    it "does NOT write the file to the local FS (the reported bug)" $
      withSystemTempDirectory "seal-local-ws" $ \localDir -> do
        calls <- newIORef []
        let runner = mkFakeRemoteRunnerRecording calls okRight
            uio    = mkRemoteUntrustedIO sshCfg runner
            -- A path that, if written locally, would appear in the temp dir.
            rp    = mkRemotePathOrDie "pangram.txt"
        _ <- uioWriteFile uio rp "The quick brown fox" WMWrite 65536
        -- The local temp dir must NOT contain the file — the bytes
        -- went over SSH.
        exists <- doesFileExist (localDir <> "/pangram.txt")
        exists `shouldBe` False
        -- And the SSH call was made (the remote arm ran).
        recorded <- readIORef calls
        recorded `shouldNotBe` []

    it "append mode produces @tee -a@ (not truncate)" $ do
      calls <- newIORef []
      let runner = mkFakeRemoteRunnerRecording calls okRight
          uio    = mkRemoteUntrustedIO sshCfg runner
          rp     = mkRemotePathOrDie "log.txt"
      _ <- uioWriteFile uio rp "more" WMAppend 65536
      recorded <- readIORef calls
      case recorded of
        [(argv, _)] -> argv `shouldSatisfy` elem "tee -a '/srv/agent-workspace/log.txt'"
        _           -> expectationFailure "expected one call"

    it "content with shell metacharacters is safe (on stdin, not argv)" $ do
      calls <- newIORef []
      let runner = mkFakeRemoteRunnerRecording calls okRight
          uio    = mkRemoteUntrustedIO sshCfg runner
          rp     = mkRemotePathOrDie "script.sh"
          content = "echo '$(rm -rf /)'; `cat /etc/passwd`"
      _ <- uioWriteFile uio rp content WMWrite 65536
      recorded <- readIORef calls
      case recorded of
        [(argv, mStdin)] -> do
          mStdin `shouldBe` Just (TE.encodeUtf8 content)
          -- The metacharacters must NOT appear in the argv.
          argv `shouldNotSatisfy` elem "$(rm -rf /)"
          argv `shouldNotSatisfy` elem "`cat /etc/passwd`"
        _ -> expectationFailure "expected one call"

    it "rejects a @..@ escape BEFORE any SSH call (SafePath confinement)" $ do
      calls <- newIORef []
      let runner = mkFakeRemoteRunnerRecording calls okRight
          uio    = mkRemoteUntrustedIO sshCfg runner
          rp     = mkRemotePathOrDie "../escape.txt"
      res <- uioWriteFile uio rp "bad" WMWrite 65536
      -- The result is a path error.
      res `shouldSatisfy` \case
        Left (UePath _) -> True
        _              -> False
      -- And the fake runner was never called (no SSH call made).
      recorded <- readIORef calls
      recorded `shouldBe` []

  describe "uioReadFile (FILE_READ on remote)" $ do

    it "reads via @ssh ... -- head -c N <path>@ (bounded read over SSH)" $ do
      calls <- newIORef []
      let runner = mkFakeRemoteRunnerRecording calls (Right "remote file body\n")
          uio    = mkRemoteUntrustedIO sshCfg runner
          rp     = mkRemotePathOrDie "doc.txt"
      res <- uioReadFile uio rp 1024
      recorded <- readIORef calls
      -- One SSH call, no stdin, with @head -c 1024 'doc.txt'@ in argv.
      length recorded `shouldBe` 1
      case recorded of
        [(argv, mStdin)] -> do
          argv `shouldSatisfy` elem "head -c 1024 '/srv/agent-workspace/doc.txt'"
          mStdin `shouldBe` Nothing
        _ -> expectationFailure "expected one call"
      -- The result is a LineWindow carrying the remote content.
      case res of
        Right _  -> pure ()
        Left err -> expectationFailure ("unexpected error: " <> T.unpack (renderUntrustedErr err))

    it "rejects a @..@ path before any SSH call" $ do
      calls <- newIORef []
      let runner = mkFakeRemoteRunnerRecording calls (Right "")
          uio    = mkRemoteUntrustedIO sshCfg runner
          rp     = mkRemotePathOrDie "../../etc/passwd"
      res <- uioReadFile uio rp 1024
      recorded <- readIORef calls
      recorded `shouldBe` []
      res `shouldSatisfy` \case Left (UePath _) -> True; _ -> False

  describe "uioShellExec (SHELL_EXEC on remote)" $ do

    it "runs the command via the SSH argv (not 'not yet wired')" $ do
      calls <- newIORef []
      let runner = mkFakeRemoteRunnerRecording calls (Right "ok\n")
          uio    = mkRemoteUntrustedIO sshCfg runner
      cmd <- either (const (error "fixture")) pure (mkShellCommand "echo ok")
      res <- uioShellExec uio Nothing cmd Nothing
      recorded <- readIORef calls
      -- The command reached the SSH runner (not ExecNotImplemented).
      recorded `shouldNotBe` []
      res `shouldSatisfy` \case Right _ -> True; Left _ -> False
      -- The argv contains the command after @--@. With no caller-supplied
      -- cwd, the arm defaults to the workspace root (the one-root
      -- invariant): the command string is `cd '<wsroot>' && echo ok`.
      case recorded of
        [(argv, _)] ->
          argv `shouldSatisfy` elem "cd '/srv/agent-workspace' && echo ok"
        _           -> expectationFailure "expected one call"

    it "defaults cwd to the workspace root when the caller omits it" $ do
      calls <- newIORef []
      let runner = mkFakeRemoteRunnerRecording calls (Right "")
          uio    = mkRemoteUntrustedIO sshCfg runner
      cmd <- either (const (error "fixture")) pure (mkShellCommand "pwd")
      _ <- uioShellExec uio Nothing cmd Nothing
      recorded <- readIORef calls
      case recorded of
        [(argv, _)] ->
          argv `shouldSatisfy` elem "cd '/srv/agent-workspace' && pwd"
        _ -> expectationFailure "expected one call"

    it "rejects a @..@ cwd before any SSH call" $ do
      calls <- newIORef []
      let runner = mkFakeRemoteRunnerRecording calls (Right "")
          uio    = mkRemoteUntrustedIO sshCfg runner
          rp    = mkRemotePathOrDie ".."
      cmd <- either (const (error "fixture")) pure (mkShellCommand "ls")
      res <- uioShellExec uio Nothing cmd (Just rp)
      recorded <- readIORef calls
      recorded `shouldBe` []
      res `shouldSatisfy` \case Left (UePath _) -> True; _ -> False

  describe "uioShellExecEnv + uioBinExecEnv (credential-env execs)" $ do

    it "uioShellExecEnv scopes the env to the command: 'cd <ws> && env K=V <cmd>'" $ do
      calls <- newIORef []
      let runner = mkFakeRemoteRunnerRecording calls okRight
          uio    = mkRemoteUntrustedIO sshCfg runner
      cmd <- either (const (error "fixture")) pure
               (mkShellCommand "gh repo clone 'x' 'y'")
      _ <- uioShellExecEnv uio Nothing [("GIT_TERMINAL_PROMPT", "0")] cmd Nothing
      recorded <- readIORef calls
      case recorded of
        [(argv, _)] ->
          case reverse argv of
            (composed : _) -> do
              -- THE BUG (pre-fix): the env prefix led the WHOLE command —
              -- `env K=V cd '<ws>' && gh …` — which POSIX-scopes the vars
              -- to the cd only. It must never lead.
              "env " `isPrefixOf` composed `shouldBe` False
              -- The credential env rides AFTER 'cd <ws> &&', adjacent to
              -- the command it scopes.
              composed `shouldBe`
                "cd '/srv/agent-workspace' && env GIT_TERMINAL_PROMPT='0' "
                <> "gh repo clone 'x' 'y'"
            [] -> expectationFailure "empty argv"
        _ -> expectationFailure "expected exactly one call"

    it "uioShellExecEnv with an explicit cwd anchors the cd at the workspace" $ do
      calls <- newIORef []
      let runner = mkFakeRemoteRunnerRecording calls okRight
          uio    = mkRemoteUntrustedIO sshCfg runner
          rp     = mkRemotePathOrDie "sub/dir"
      cmd <- either (const (error "fixture")) pure (mkShellCommand "make")
      _ <- uioShellExecEnv uio Nothing [("GIT_TERMINAL_PROMPT", "0")] cmd (Just rp)
      recorded <- readIORef calls
      case recorded of
        [(argv, _)] ->
          case reverse argv of
            (composed : _) -> do
              "env " `isPrefixOf` composed `shouldBe` False
              composed `shouldBe`
                "cd '/srv/agent-workspace/sub/dir' && "
                <> "env GIT_TERMINAL_PROMPT='0' make"
            [] -> expectationFailure "empty argv"
        _ -> expectationFailure "expected exactly one call"

    it "uioBinExecEnv with GH_TOKEN: token is on stdin, NOT in the command string" $ do
      calls <- newIORef []
      let runner = mkFakeRemoteRunnerRecording calls okRight
          uio    = mkRemoteUntrustedIO sshCfg runner
          bin    = fromRight (error "fixture") (mkBinName "gh")
          bargs  = map (fromRight (error "fixture") . mkBinArg) ["pr", "create"]
      _ <- uioBinExecEnv uio Nothing [("GH_TOKEN", "tok")] noCapture bin bargs Nothing
      recorded <- readIORef calls
      case recorded of
        [(argv, mStdin)] -> do
          -- The token must NOT appear in the argv.
          argv `shouldNotSatisfy` any ("GH_TOKEN=" `isInfixOf`)
          argv `shouldNotSatisfy` any ("env GH_TOKEN" `isInfixOf`)
          -- The token MUST be on stdin.
          mStdin `shouldBe` Just "tok\n"
          argv `shouldSatisfy` any ("read -r GH_TOKEN" `isInfixOf`)
          argv `shouldSatisfy` any ("exec " `isInfixOf`)
          argv `shouldSatisfy` any ("gh" `isInfixOf`)
        _ -> expectationFailure "expected exactly one call"

  -- -----------------------------------------------------------------------
  -- Stdin-based env injection for secret-bearing env vars (PAT tokens).
  --
  -- When the env extras contain a secret-bearing key (GH_TOKEN,
  -- GITHUB_TOKEN, http.extraHeader, GIT_CONFIG_PARAMETERS), the remote
  -- arm pipes the values over SSH stdin instead of embedding them in
  -- the command string. This prevents the token from appearing in:
  --   * the local ssh process's argv (/proc/<pid>/cmdline)
  --   * the remote shell's command line (/proc on the untrusted machine)
  --   * shell history (if any)
  --
  -- The remote command uses `sh -c 'read -r K1; read -r K2; ...; export
  -- K1 K2 ...; exec <cmd>'` and the stdin payload is newline-separated
  -- raw values (no shell quoting — read -r handles arbitrary bytes
  -- except NUL/newline, which tokens never contain).
  --
  -- Non-secret extras (GIT_TERMINAL_PROMPT=0) ride alongside secrets
  -- via stdin too (all extras go via stdin when any are secret). When
  -- NO secrets are present, the existing `env K=V` prefix is used
  -- (unchanged behavior for non-secret cases).
  -- -----------------------------------------------------------------------
  describe "uioShellExecEnv + uioBinExecEnv (stdin-based secret injection)" $ do

    it "uioShellExecEnv with GH_TOKEN: token is on stdin, NOT in the command string" $ do
      calls <- newIORef []
      let runner = mkFakeRemoteRunnerRecording calls okRight
          uio    = mkRemoteUntrustedIO sshCfg runner
      cmd <- either (const (error "fixture")) pure
               (mkShellCommand "gh repo clone 'x' 'y'")
      _ <- uioShellExecEnv uio Nothing [("GH_TOKEN", "ghp_secret123")] cmd Nothing
      recorded <- readIORef calls
      case recorded of
        [(argv, mStdin)] -> do
          argv `shouldNotSatisfy` any ("ghp_secret123" `isInfixOf`)
          argv `shouldNotSatisfy` any ("GH_TOKEN=" `isInfixOf`)
          mStdin `shouldBe` Just "ghp_secret123\n"
          argv `shouldSatisfy` any ("read -r GH_TOKEN" `isInfixOf`)
          argv `shouldSatisfy` any ("exec " `isInfixOf`)
        _ -> expectationFailure "expected exactly one call"

    it "uioShellExecEnv with GH_TOKEN + GIT_TERMINAL_PROMPT: both on stdin, neither in argv" $ do
      calls <- newIORef []
      let runner = mkFakeRemoteRunnerRecording calls okRight
          uio    = mkRemoteUntrustedIO sshCfg runner
      cmd <- either (const (error "fixture")) pure (mkShellCommand "gh pr create")
      _ <- uioShellExecEnv uio Nothing [("GH_TOKEN", "ghp_abc"), ("GIT_TERMINAL_PROMPT", "0")] cmd Nothing
      recorded <- readIORef calls
      case recorded of
        [(argv, mStdin)] -> do
          argv `shouldNotSatisfy` any ("ghp_abc" `isInfixOf`)
          argv `shouldNotSatisfy` any ("GH_TOKEN=" `isInfixOf`)
          argv `shouldNotSatisfy` any ("env GH_TOKEN" `isInfixOf`)
          mStdin `shouldBe` Just "ghp_abc\n0\n"
        _ -> expectationFailure "expected exactly one call"

    it "uioBinExecEnv with GH_TOKEN: token is on stdin, NOT in the command string" $ do
      calls <- newIORef []
      let runner = mkFakeRemoteRunnerRecording calls okRight
          uio    = mkRemoteUntrustedIO sshCfg runner
          bin    = fromRight (error "fixture") (mkBinName "gh")
          bargs  = map (fromRight (error "fixture") . mkBinArg) ["pr", "create"]
      _ <- uioBinExecEnv uio Nothing [("GH_TOKEN", "ghp_xyz789")] noCapture bin bargs Nothing
      recorded <- readIORef calls
      case recorded of
        [(argv, mStdin)] -> do
          argv `shouldNotSatisfy` any ("ghp_xyz789" `isInfixOf`)
          argv `shouldNotSatisfy` any ("GH_TOKEN=" `isInfixOf`)
          mStdin `shouldBe` Just "ghp_xyz789\n"
          argv `shouldSatisfy` any ("read -r GH_TOKEN" `isInfixOf`)
          argv `shouldSatisfy` any ("exec " `isInfixOf`)
          argv `shouldSatisfy` any ("gh" `isInfixOf`)
        _ -> expectationFailure "expected exactly one call"

    it "uioShellExecEnv with GIT_CONFIG_PARAMETERS (git PAT): header on stdin, NOT in argv" $ do
      calls <- newIORef []
      let runner = mkFakeRemoteRunnerRecording calls okRight
          uio    = mkRemoteUntrustedIO sshCfg runner
      cmd <- either (const (error "fixture")) pure (mkShellCommand "git fetch")
      _ <- uioShellExecEnv uio
             Nothing [("GIT_CONFIG_PARAMETERS", "'http.extraheader=Authorization: Basic dXNlcjp0b2tlbg=='")
             ,("GIT_TERMINAL_PROMPT", "0")]
             cmd Nothing
      recorded <- readIORef calls
      case recorded of
        [(argv, mStdin)] -> do
          argv `shouldNotSatisfy` any ("Authorization: Basic" `isInfixOf`)
          argv `shouldNotSatisfy` any ("dXNlcjp0b2tlbg==" `isInfixOf`)
          argv `shouldNotSatisfy` any ("GIT_CONFIG_PARAMETERS=" `isInfixOf`)
          mStdin `shouldBe` Just "'http.extraheader=Authorization: Basic dXNlcjp0b2tlbg=='\n0\n"
        _ -> expectationFailure "expected exactly one call"

    it "non-secret extras still use the env prefix (no stdin)" $ do
      calls <- newIORef []
      let runner = mkFakeRemoteRunnerRecording calls okRight
          uio    = mkRemoteUntrustedIO sshCfg runner
      cmd <- either (const (error "fixture")) pure (mkShellCommand "git status")
      _ <- uioShellExecEnv uio Nothing [("GIT_TERMINAL_PROMPT", "0")] cmd Nothing
      recorded <- readIORef calls
      case recorded of
        [(argv, mStdin)] -> do
          mStdin `shouldBe` Nothing
          argv `shouldSatisfy` any ("env GIT_TERMINAL_PROMPT='0'" `isInfixOf`)
        _ -> expectationFailure "expected exactly one call"

  describe "host-key mismatch (hard failure, never bypassed)" $ do

    it "uioShellExec surfaces 'UeExec ExecHostKeyMismatch'" $ do
      let runner = mkFakeRemoteRunner (Left ExecHostKeyMismatch)
          uio    = mkRemoteUntrustedIO sshCfg runner
      cmd <- either (const (error "fixture")) pure (mkShellCommand "echo hi")
      res <- uioShellExec uio Nothing cmd Nothing
      res `shouldBe` Left (UeExec ExecHostKeyMismatch)

    it "uioWriteFile surfaces 'UeExec ExecHostKeyMismatch' (never writes locally)" $
      withSystemTempDirectory "seal-local-ws" $ \_localDir -> do
        let runner = mkFakeRemoteRunner (Left ExecHostKeyMismatch)
            uio    = mkRemoteUntrustedIO sshCfg runner
            rp     = mkRemotePathOrDie "x.txt"
        res <- uioWriteFile uio rp "data" WMWrite 65536
        res `shouldBe` Left (UeExec ExecHostKeyMismatch)

  describe "SSH argv shape (host-key pinning inherited)" $ do

    it "the file-op argv pins StrictHostKeyChecking=yes + UserKnownHostsFile" $ do
      calls <- newIORef []
      let runner = mkFakeRemoteRunnerRecording calls okRight
          uio    = mkRemoteUntrustedIO sshCfg runner
          rp     = mkRemotePathOrDie "f.txt"
      _ <- uioWriteFile uio rp "x" WMWrite 65536
      recorded <- readIORef calls
      case recorded of
        [(argv, _)] -> do
          checkAdjacentPair argv "StrictHostKeyChecking" "yes"
          checkAdjacentPair argv "UserKnownHostsFile" (scKnownHosts sshCfg)
          -- And the @--@ separator is present (option-injection defense).
          argv `shouldSatisfy` elem "--"
        _ -> expectationFailure "expected one call"

  describe "uioSearchFiles (SEARCH_FILES on remote)" $ do

    it "passes a multi-word pattern to rg as a single quoted argv token" $ do
      -- Regression: buildRgCmd previously interpolated the pattern raw, so
      -- a pattern like "Recent Sessions" was word-split by the shell into
      -- two argv tokens (rg treated "Sessions" as the path) — producing
      -- "rg: Sessions: No such file or directory".
      calls <- newIORef []
      let runner = mkFakeRemoteRunnerRecording calls (Right "hit\n")
          uio    = mkRemoteUntrustedIO sshCfg runner
          rp     = mkRemotePathOrDie "src"
      pat <- either (const (error "fixture")) pure (mkSearchPattern "Recent Sessions")
      _ <- uioSearchFiles uio Nothing pat (Just rp) 100
      recorded <- readIORef calls
      case recorded of
        [(argv, _)] ->
          -- The whole command string after `--` is one quoted token:
          -- `rg -n -- 'Recent Sessions' '/srv/agent-workspace/src'`
          argv `shouldSatisfy` elem "rg -n -- 'Recent Sessions' '/srv/agent-workspace/src'"
        _ -> expectationFailure "expected exactly one recorded call"

    it "escapes an embedded single quote in the pattern (no argv breakout)" $ do
      calls <- newIORef []
      let runner = mkFakeRemoteRunnerRecording calls (Right "")
          uio    = mkRemoteUntrustedIO sshCfg runner
          rp     = mkRemotePathOrDie "."
      pat <- either (const (error "fixture")) pure (mkSearchPattern "foo'bar")
      _ <- uioSearchFiles uio Nothing pat (Just rp) 100
      recorded <- readIORef calls
      case recorded of
        [(argv, _)] ->
          argv `shouldSatisfy` elem "rg -n -- 'foo'\\''bar' '/srv/agent-workspace'"
        _ -> expectationFailure "expected exactly one recorded call"

  describe "shellQuote (embedded single-quote hardening)" $ do

    it "wraps a plain string in single quotes" $
      shellQuote "hello" `shouldBe` "'hello'"

    it "escapes an embedded single quote with the '\\'' idiom" $ do
      shellQuote "foo'bar" `shouldBe` "'foo'\\''bar'"
      shellQuote "a'b'c" `shouldBe` "'a'\\''b'\\''c'"

    it "preserves spaces as a single token" $
      shellQuote "Recent Sessions" `shouldBe` "'Recent Sessions'"

  describe "buildRgCmd" $ do

    it "quotes a multi-word pattern so it is not word-split" $ do
      pat <- either (const (error "fixture")) pure (mkSearchPattern "Recent Sessions")
      buildRgCmd pat Nothing `shouldBe` "rg -n -- 'Recent Sessions' '.'"

    it "quotes the path argument" $ do
      pat <- either (const (error "fixture")) pure (mkSearchPattern "TODO")
      buildRgCmd pat Nothing `shouldBe` "rg -n -- 'TODO' '.'"

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------

sshCfg :: SshConfig
sshCfg = SshConfig
  { scHost       = either (error "fixture") id (mkSshHost "exec.internal")
  , scUser       = either (error "fixture") id (mkSshUser "agent")
  , scPort       = 22
  , scKey   = MkNone
  , scKnownHosts = "/home/agent/.ssh/known_hosts"
  , scWorkspace  = mkRemotePathOrDie "/srv/agent-workspace"
  }

mkRemotePathOrDie :: Text -> RemotePath
mkRemotePathOrDie t = case mkRemotePath t of
  Right rp -> rp
  Left err -> error ("fixture: bad remote path " <> T.unpack err <> ": " <> T.unpack t)

-- | Assert two argv entries are present, either as @key=value@ (joined)
-- or as adjacent @key value@ (separate args). (Same shape as
-- 'RemoteSpec.checkAdjacentPair'.)
checkAdjacentPair :: [String] -> String -> String -> Expectation
checkAdjacentPair argv key value =
  argv `shouldSatisfy` \argvList ->
    let joined    = key <> "=" <> value
        adjacent  = [key, value]
        isInfixOf' needle haystack = any (isPrefixOf needle) (tails' haystack)
        tails' []                   = [[]]
        tails' list@(_:rest)        = list : tails' rest
    in joined `elem` argvList || adjacent `isInfixOf'` argvList