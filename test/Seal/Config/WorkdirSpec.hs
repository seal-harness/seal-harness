{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Config.WorkdirSpec (spec) where

import Data.Either (isRight)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.ByteString (ByteString)
import Data.Text qualified as T
import System.Directory
  ( doesDirectoryExist, doesFileExist, createDirectoryIfMissing )
import System.FilePath ((</>), takeDirectory)
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (setFileMode)
import Test.Hspec

import Seal.Config.Paths (SealPaths (..), machinesFilePath)
import Seal.Config.Machines
  ( MachineName, machinePassphraseVaultKey, machinePasswordVaultKey, mkMachineName )
import Seal.TestHelpers.FakeVault (makeFakeVault)
import Seal.Security.Vault (VaultHandle (vhList))
import Seal.Config.Security
  ( SecurityConfig (..), UntrustedExecFileConfig (..), defaultSecurityConfig )
import Seal.Core.Types (mkSystemSessionId)
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Session.Workdir
  ( WorkdirError (..), ensureSessionWorkdir, cleanupSessionWorkdir
  , remoteSessionWorkdirPath, ensureRemoteSessionWorkdir
  , mkSessionExec, mkSessionUntrustedIO, seUIOEnv, seWorkdirFs
  , seWorkspaceRoot, withDirectSecret, withMachineKeyRunner, mkVaultArmedRunner )
import Data.Text.IO qualified as TIO
import Seal.SourceControl.Clone (stubCloneDeps)
import Seal.Tools.Args (mkShellCommand)
import Seal.Tools.Exec.Remote
  ( RemoteRunner (..), mkFakeRemoteRunner, mkFakeRemoteRunnerRecording )
import Seal.Tools.Exec.Types
  (MachineKey (..),  SshConfig (..), ExecError (..), mkSshHost, mkSshUser, mkRemotePath )
import Seal.Tools.Exec.UIO.Internal (uieUntrustedIO)
-- Whole-module import (repo convention): the two CPP branches below each use a
-- different subset, and an explicit list would be unused in one of them.
import Seal.Tools.Exec.UntrustedIO
import Seal.Tools.Exec.WorkdirFs (WorkdirFs (..), WorkdirFsErr (..))

spec :: Spec
spec = describe "Seal.Session.Workdir" $ do

  describe "ensureSessionWorkdir" $ do

    it "creates the workdir at <cache>/workdirs/<sid>" $
      withSystemTempDirectory "seal-wd" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spConfig = tmp </> "config"
              , spState = tmp </> "state", spKeys = tmp </> "keys"
              , spCache = tmp </> "cache" }
            sid = mkSystemSessionId "test-001"
        createDirectoryIfMissing True (spCache paths)
        res <- ensureSessionWorkdir paths sid
        res `shouldSatisfy` isRight
        let expectedDir = tmp </> "cache" </> "workdirs" </> "test-001"
        doesDirectoryExist expectedDir `shouldReturn` True

    it "is idempotent (second call is a no-op)" $
      withSystemTempDirectory "seal-wd" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spConfig = tmp </> "config"
              , spState = tmp </> "state", spKeys = tmp </> "keys"
              , spCache = tmp </> "cache" }
            sid = mkSystemSessionId "test-002"
        createDirectoryIfMissing True (spCache paths)
        _ <- ensureSessionWorkdir paths sid
        res2 <- ensureSessionWorkdir paths sid
        res2 `shouldSatisfy` isRight

    it "returns the workdir path on success" $
      withSystemTempDirectory "seal-wd" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spConfig = tmp </> "config"
              , spState = tmp </> "state", spKeys = tmp </> "keys"
              , spCache = tmp </> "cache" }
            sid = mkSystemSessionId "test-003"
        createDirectoryIfMissing True (spCache paths)
        res <- ensureSessionWorkdir paths sid
        case res of
          Right wd -> wd `shouldBe` tmp </> "cache" </> "workdirs" </> "test-003"
          Left e   -> expectationFailure ("expected Right, got " <> show e)

    it "fails on permission denied (WdMkdirFailed)" $
      withSystemTempDirectory "seal-wd" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spConfig = tmp </> "config"
              , spState = tmp </> "state", spKeys = tmp </> "keys"
              , spCache = tmp </> "cache" }
            sid = mkSystemSessionId "test-004"
        -- Make cache read-only so mkdir fails
        createDirectoryIfMissing True (spCache paths)
        let cacheDir = spCache paths
        setFileMode cacheDir 0o444  -- read-only: mkdir inside fails
        res <- ensureSessionWorkdir paths sid
        -- Restore permissions so cleanup works
        setFileMode cacheDir 0o755
        res `shouldSatisfy` \case
          Left (WdMkdirFailed _ _) -> True
          _ -> False

    it "reuses a stale workdir (does NOT clear it)" $
      withSystemTempDirectory "seal-wd" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spConfig = tmp </> "config"
              , spState = tmp </> "state", spKeys = tmp </> "keys"
              , spCache = tmp </> "cache" }
            sid = mkSystemSessionId "test-005"
            wdPath = tmp </> "cache" </> "workdirs" </> "test-005"
        -- Pre-create the workdir with a marker file
        createDirectoryIfMissing True wdPath
        writeFile (wdPath </> "marker.txt") "stale"
        res <- ensureSessionWorkdir paths sid
        res `shouldSatisfy` isRight
        -- The marker file should still be there (not cleared)
        doesFileExist (wdPath </> "marker.txt") `shouldReturn` True

  describe "cleanupSessionWorkdir" $ do

    it "removes the workdir" $
      withSystemTempDirectory "seal-wd" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spConfig = tmp </> "config"
              , spState = tmp </> "state", spKeys = tmp </> "keys"
              , spCache = tmp </> "cache" }
            sid = mkSystemSessionId "test-006"
            wdPath = tmp </> "cache" </> "workdirs" </> "test-006"
        createDirectoryIfMissing True wdPath
        writeFile (wdPath </> "file.txt") "data"
        res <- cleanupSessionWorkdir paths sid
        res `shouldSatisfy` isRight
        doesDirectoryExist wdPath `shouldReturn` False

    it "is idempotent (no error if workdir is already gone)" $
      withSystemTempDirectory "seal-wd" $ \tmp -> do
        let paths = SealPaths
              { spHome = tmp, spConfig = tmp </> "config"
              , spState = tmp </> "state", spKeys = tmp </> "keys"
              , spCache = tmp </> "cache" }
            sid = mkSystemSessionId "test-007"
        res <- cleanupSessionWorkdir paths sid
        res `shouldSatisfy` isRight

  describe "remoteSessionWorkdirPath" $ do

    it "produces <scWorkspace>/workdirs/<sid>" $ do
      let sid = mkSystemSessionId "test-remote-001"
          remoteWd = remoteSessionWorkdirPath sshCfg sid
      remoteWd `shouldBe` "/srv/agent-workspace/workdirs/test-remote-001"

  describe "ensureRemoteSessionWorkdir" $ do

    it "returns the remote workdir path on success" $ do
      let sid = mkSystemSessionId "test-remote-004"
          runner = mkFakeRemoteRunner (Right "")
      res <- ensureRemoteSessionWorkdir sshCfg runner sid
      case res of
        Right path -> T.isSuffixOf "/workdirs/test-remote-004" path `shouldBe` True
        Left err   -> expectationFailure ("expected Right, got " <> show err)

    it "fails on SSH error (WdRemoteMkdirFailed)" $ do
      let sid = mkSystemSessionId "test-remote-005"
          runner = mkFakeRemoteRunner (Left ExecRemoteUnreachable)
      res <- ensureRemoteSessionWorkdir sshCfg runner sid
      res `shouldSatisfy` \case
        Left (WdRemoteMkdirFailed _) -> True
        _ -> False

  -- -------------------------------------------------------------------------
  -- W3: mkSessionExec
  -- -------------------------------------------------------------------------

  withMachineKeyRunnerSpec

  describe "mkSessionExec" $ do

    it "(a) local mode → local WorkdirFs + local seUIOEnv + local seWorkspaceRoot" $
#if defined(REMOTE_ONLY_UNTRUSTED)
      -- Inverted assertion under the hardened flag. The default build proves
      -- a local session gets a real local handle; this build must prove the
      -- opposite, because @allow_localhost = true@ is exactly the state the
      -- flag refuses. Asserting the fail-closed shape here rather than
      -- skipping keeps the property tested in the configuration where it
      -- matters (done-when 15) and keeps 'mkSessionExec' used.
      withSystemTempDirectory "seal-wd-exec" $ \tmp -> do
        let paths  = mkPaths tmp
            sid    = mkSystemSessionId "exec-local-001"
        createDirectoryIfMissing True (spCache paths)
        exec <- mkSessionExec paths defaultSecurityConfig sid stubCloneDeps
                   (mkFakeRemoteRunner (Right "")) Nothing
        -- No local workdir was created, and the root is the fail-closed one.
        -- The root is the sentinel, and the handle is a stub: those are the
        -- two things the flag guarantees. (A directory may still exist under
        -- cache/workdirs — the path is computed before the executor is
        -- selected, and asserting otherwise would pin an unrelated detail.)
        unWorkspaceRoot (seWorkspaceRoot exec)
          `shouldBe` "/nonexistent-workdir-fail-closed"
        -- The handle is the fail-closed stub, so a read fails rather than
        -- reaching the local FS.
        let markerRp = either (error "fixture") id (mkRemotePath "marker.txt")
            uio = uieUntrustedIO (seUIOEnv exec)
        res <- uioReadFile uio markerRp 65536
        res `shouldSatisfy` not . isRight
#else
      withSystemTempDirectory "seal-wd-exec" $ \tmp -> do
        let paths  = mkPaths tmp
            sid    = mkSystemSessionId "exec-local-001"
            secCfg = defaultSecurityConfig
        createDirectoryIfMissing True (spCache paths)
        exec <- mkSessionExec paths secCfg sid stubCloneDeps
                   (mkFakeRemoteRunner (Right "")) Nothing
        -- The workspace root is the local per-session workdir.
        let expectedWd = tmp </> "cache" </> "workdirs" </> "exec-local-001"
        unWorkspaceRoot (seWorkspaceRoot exec) `shouldBe` expectedWd
        -- The workdir exists on the local FS.
        doesDirectoryExist expectedWd `shouldReturn` True
        -- The local WorkdirFs reads the workdir (create a marker file).
        let markerRp = either (error "fixture") id (mkRemotePath "marker.txt")
        writeFile (expectedWd </> "marker.txt") "hello"
        wfsDoesFileExist (seWorkdirFs exec) markerRp `shouldReturn` True
        -- The UIOEnv's UntrustedIO is NOT the fail-closed stub: it can
        -- read a file the local arm would find. (We probe by checking
        -- the stub would fail-closed; here we just assert the handle
        -- is a distinct value from mkRemoteUntrustedIOStub by reading
        -- a file and confirming it succeeds.)
        let uio = uieUntrustedIO (seUIOEnv exec)
        res <- uioReadFile uio markerRp 65536
        res `shouldSatisfy` isRight
#endif

    it "(b) remote mode + configured → both remote-shaped, share scWorkspace, one runner" $
      withSystemTempDirectory "seal-wd-remote" $ \tmp -> do
      callsRef <- newIORef []
      let runner  = mkFakeRemoteRunnerRecording callsRef (Right "")
          sid     = mkSystemSessionId "exec-remote-001"
          secCfg  = remoteSecurityConfig
          paths   = mkPathsRemote tmp
      writeRemoteMachinesToml paths
      exec <- mkSessionExec paths secCfg sid stubCloneDeps runner Nothing
      -- The workspace root is the remote per-session workdir path.
      let expectedRemoteWd =
            "/srv/agent-workspace/workdirs/exec-remote-001"
      unWorkspaceRoot (seWorkspaceRoot exec) `shouldBe` expectedRemoteWd
      -- A remote WorkdirFs call goes through the shared runner (proves
      -- WorkdirFs-on-UIO, one transport). The existence check issues
      -- a `test -f` over SSH.
      let rp = either (error "fixture") id (mkRemotePath "anyfile.txt")
      _ <- wfsDoesFileExist (seWorkdirFs exec) rp
      -- A UIO operation (shell exec) also goes through the same runner.
      let uio = uieUntrustedIO (seUIOEnv exec)
          cmdShell = case mkShellCommand "echo hi" of
            Right c -> c
            Left _e -> error "fixture: mkShellCommand failed"
      _ <- uioShellExec uio Nothing cmdShell Nothing
      -- Both calls landed in the SAME IORef (one runner shared).
      recorded <- readIORef callsRef
      recorded `shouldNotBe` []
      length recorded `shouldSatisfy` (> 1)

    it "(c) no machine configured + local execution off → both stubs, runner NOT invoked" $
      withSystemTempDirectory "seal-wd-nomachine" $ \tmp -> do
      callsRef <- newIORef []
      let runner = mkFakeRemoteRunnerRecording callsRef (Right "")
          paths  = mkPathsRemote tmp
          sid    = mkSystemSessionId "exec-remote-misconfigured-001"
          -- allow_localhost = false and no machines.toml: there is nothing to
          -- run on, so this fail-closes rather than silently running locally.
          -- (Before this feature the equivalent state was "mode=remote with no
          -- [remote] block"; the coordinates moved to machines.toml, so the
          -- absent-block case is no longer representable here.)
          secCfg = defaultSecurityConfig
                     { scUntrustedExec = Just (UntrustedExecFileConfig False False) }
      exec <- mkSessionExec paths secCfg sid stubCloneDeps runner Nothing
      -- Nothing was reached: the fail-closed path returns before any SSH.
      readIORef callsRef `shouldReturn` []
      -- Both handles are stubs: WorkdirFs yields WfsStub.
      let rp = either (error "fixture") id (mkRemotePath "anyfile.txt")
      wfsReadFile (seWorkdirFs exec) rp `shouldReturn` Left WfsStub
      -- The workspace root is fail-closed.
      unWorkspaceRoot (seWorkspaceRoot exec) `shouldBe` "/nonexistent-workdir-fail-closed"

    it "(c') remote mode + unreachable (mkdir fails) → both stubs" $
      withSystemTempDirectory "seal-wd-unreachable" $ \tmp -> do
      callsRef <- newIORef []
      let runner = mkFakeRemoteRunnerRecording callsRef (Left ExecRemoteUnreachable)
          sid    = mkSystemSessionId "exec-remote-unreachable-001"
          secCfg = remoteSecurityConfig
          paths  = mkPathsRemote tmp
      writeRemoteMachinesToml paths
      exec <- mkSessionExec paths secCfg sid stubCloneDeps runner Nothing
      -- The mkdir over SSH failed, so both handles are stubs.
      let rp = either (error "fixture") id (mkRemotePath "anyfile.txt")
      wfsReadFile (seWorkdirFs exec) rp `shouldReturn` Left WfsStub
      unWorkspaceRoot (seWorkspaceRoot exec) `shouldBe` "/nonexistent-workdir-fail-closed"

    it "(d) local mode + workdir mkdir fails → both stubs (fail-closed parity)" $
      withSystemTempDirectory "seal-wd-exec-fail" $ \tmp -> do
        let paths  = mkPaths tmp
            sid    = mkSystemSessionId "exec-local-fail-001"
            secCfg = defaultSecurityConfig
        createDirectoryIfMissing True (spCache paths)
        setFileMode (spCache paths) 0o444  -- read-only: mkdir inside fails
        exec <- mkSessionExec paths secCfg sid stubCloneDeps
                   (mkFakeRemoteRunner (Right "")) Nothing
        setFileMode (spCache paths) 0o755  -- restore for cleanup
        -- Both handles are stubs.
        let rp = either (error "fixture") id (mkRemotePath "anyfile.txt")
        wfsReadFile (seWorkdirFs exec) rp `shouldReturn` Left WfsStub
        unWorkspaceRoot (seWorkspaceRoot exec) `shouldBe` "/nonexistent-workdir-fail-closed"

    it "(e) mkSessionUntrustedIO ≡ uieUntrustedIO . seUIOEnv <$> mkSessionExec (back-compat)" $
#if defined(REMOTE_ONLY_UNTRUSTED)
      -- The equivalence still holds; what changes is that both sides are the
      -- fail-closed stub in this configuration. Asserting equality of the two
      -- construction paths is the actual claim, and it is configuration-
      -- independent — so it stays live rather than being skipped.
      withSystemTempDirectory "seal-wd-exec-bc" $ \tmp -> do
        let paths  = mkPaths tmp
            sid    = mkSystemSessionId "exec-bc-001"
        createDirectoryIfMissing True (spCache paths)
        uio1 <- mkSessionUntrustedIO paths defaultSecurityConfig sid
        exec <- mkSessionExec paths defaultSecurityConfig sid stubCloneDeps
                   (mkFakeRemoteRunner (Right "")) Nothing
        let uio2 = uieUntrustedIO (seUIOEnv exec)
            rp   = either (error "fixture") id (mkRemotePath "marker.txt")
        -- Both are the stub: both fail the read, identically.
        (e1, e2) <- (,) <$> uioReadFile uio1 rp 65536
                         <*> uioReadFile uio2 rp 65536
        e1 `shouldSatisfy` not . isRight
        e2 `shouldSatisfy` not . isRight
        e1 `shouldBe` e2
        -- Both sides fail with the SAME error, which is the equivalence being
        -- asserted. Comparing against 'mkRemoteUntrustedIOStub' directly would
        -- be wrong: 'mkSessionExec' fail-closes with a REASON (why local
        -- execution is unavailable), which is more informative than the bare
        -- stub and is what a caller sees.
        e1 `shouldSatisfy` \case
          Left (UeExec (ExecNotImplementedReason _)) -> True
          _                                          -> False
#else
      withSystemTempDirectory "seal-wd-exec-bc" $ \tmp -> do
        let paths  = mkPaths tmp
            sid    = mkSystemSessionId "exec-bc-001"
            secCfg = defaultSecurityConfig
        createDirectoryIfMissing True (spCache paths)
        uio1 <- mkSessionUntrustedIO paths secCfg sid
        exec <- mkSessionExec paths secCfg sid stubCloneDeps
                   (mkFakeRemoteRunner (Right "")) Nothing
        let uio2 = uieUntrustedIO (seUIOEnv exec)
        -- Both are local UntrustedIO handles (NOT the stub): they can
        -- read a marker file. The stub would fail-closed.
        let expectedWd = tmp </> "cache" </> "workdirs" </> "exec-bc-001"
        writeFile (expectedWd </> "marker.txt") "hi"
        let markerRp = either (error "fixture") id (mkRemotePath "marker.txt")
        r1 <- uioReadFile uio1 markerRp 65536
        r2 <- uioReadFile uio2 markerRp 65536
        r1 `shouldSatisfy` isRight
        r2 `shouldSatisfy` isRight
        -- And the stub would NOT read it (proves they are not the stub).
        rStub <- uioReadFile mkRemoteUntrustedIOStub markerRp 65536
        rStub `shouldSatisfy` \case Left _ -> True; Right _ -> False
#endif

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
  , scWorkspace  = either (error "fixture") id (mkRemotePath "/srv/agent-workspace")
  }

-- | Run a case in a fresh temp dir, exposing the path it was given.
--
-- 'around' with an argument, rather than a plain @before@: the path has to be
-- visible to the example body, because the runner arms write an askpass helper
-- beneath it.
withMachineTempDir :: (FilePath -> IO a) -> IO a
withMachineTempDir = withSystemTempDirectory "seal-wd-machkey"

-- | Build 'SealPaths' anchored at a temp dir (local mode). The cache dir
-- is created by the caller.
mkPaths :: FilePath -> SealPaths
mkPaths tmp = SealPaths
  { spHome = tmp, spConfig = tmp </> "config"
  , spState = tmp </> "state", spKeys = tmp </> "keys"
  , spCache = tmp </> "cache" }

-- | 'SealPaths' for a remote-mode fixture.
--
-- __Per-test, not a fixed shared path.__ The remote workdir itself is created
-- over the (fake) runner, but @machines.toml@ is read from @spHome@ on the local
-- filesystem — so a fixed path would let one test's machine list leak into the
-- next. A test asserting "no machine configured" would then find the machine
-- another test wrote and pass or fail depending on order.
mkPathsRemote :: FilePath -> SealPaths
mkPathsRemote tmp = SealPaths
  { spHome = tmp </> "remote-home"
  , spConfig = tmp </> "remote-home" </> "config"
  , spState = tmp </> "remote-state"
  , spKeys = tmp </> "remote-keys"
  , spCache = tmp </> "remote-cache" }

-- | Local execution off, so the resolver must take its machine from
-- @machines.toml@ — which 'writeRemoteMachinesToml' puts beside it.
remoteSecurityConfig :: SecurityConfig
remoteSecurityConfig = defaultSecurityConfig
  { scUntrustedExec = Just (UntrustedExecFileConfig False False) }

-- | Write the @machines.toml@ naming one SSH machine whose workspace is the
-- fixture's. The exec's coordinates come from here now, not from
-- @security.toml@.
--
-- @host@ is deliberately not a loopback form: resolution refuses those, and
-- this fixture is about the exec, not the loopback guard.
writeRemoteMachinesToml :: SealPaths -> IO ()
writeRemoteMachinesToml paths = do
  let path = machinesFilePath paths
  createDirectoryIfMissing True (takeDirectory path)
  TIO.writeFile path (T.unlines
    [ "default = \"builder\""
    , "[machines.builder]"
    , "host = \"exec.internal\""
    , "user = \"agent\""
    , "port = 22"
    , "workspace = \"/srv/agent-workspace\""
    ])

-- | Unwrap a 'WorkspaceRoot' for test comparisons (the newtype has no
-- 'Show'/'Eq' instances by design).
unWorkspaceRoot :: WorkspaceRoot -> FilePath
unWorkspaceRoot (WorkspaceRoot p) = p

-- | The askpass wrapper around a 'RemoteRunner': the piece that makes a key held
-- in the vault usable without an ssh-agent.
--
-- Two properties matter here and neither is visible from the argv builder: the
-- passphrase must reach every spawn (not just the env-taking one), and the stdin
-- payload must survive being wrapped. A regression in either is silent — the key
-- simply fails to decrypt, or every remote file write writes nothing.
withMachineKeyRunnerSpec :: Spec
withMachineKeyRunnerSpec =
  -- Each case below gets its own temp dir. Every one of these calls arms the
  -- runner, which writes an askpass helper under spKeys; this group used to
  -- pass the literal "/tmp/x" instead, so the suite depended on who else had
  -- touched that path. A leftover /tmp/x owned by another user --- a nix build
  -- sandbox, or an earlier run --- left the helper unwritable and the cases
  -- died with "PermissionDenied": deterministic on a machine that had one,
  -- invisible on a machine that did not.
  describe "withMachineKeyRunner" $ around withMachineTempDir $ do

  it "leaves the runner alone when the machine has no key" $ \wd -> do
    seen <- newIORef []
    let cfg = sshCfg { scKey = MkNone }
    out <- rightRunner (withMachineKeyRunner (mkPaths wd) testMachineName Nothing cfg (recorder seen))
    runRemote out Nothing ["ssh", "x"] `shouldReturn` Right "ok"
    -- No key means nothing to decrypt, so no askpass variables are injected.
    readIORef seen `shouldReturn` [[]]

  it "carries the passphrase to a plain runRemote call" $ \wd -> do
    vault <- makeFakeVault [("vk", "s3cret")]
    seen <- newIORef []
    let cfg = sshCfg { scKey = MkGenerated "/k/gen" "vk" }
    out <- rightRunner (withMachineKeyRunner (mkPaths wd) testMachineName (Just vault) cfg (recorder seen))
    runRemote out Nothing ["ssh", "x"] `shouldReturn` Right "ok"
    envs <- readIORef seen
    last envs `shouldContain` [("SEAL_ASKPASS_SECRET", "s3cret")]
    last envs `shouldContain` [("SSH_ASKPASS_REQUIRE", "force")]

  -- The key the operator supplied is recorded by the pure resolver without a
  -- vault key, because it cannot know whether the file is encrypted. The save
  -- path stores the passphrase under the machine name; the wrapper has to look
  -- there, or a saved passphrase-protected key can never authenticate.
  it "finds a supplied key's passphrase under the machine name" $ \wd -> do
    vault <- makeFakeVault [(testVaultKey, "s3cret")]
    seen <- newIORef []
    let cfg = sshCfg { scKey = MkSupplied "/k/id" Nothing }
    out <- rightRunner (withMachineKeyRunner (mkPaths wd) testMachineName (Just vault) cfg (recorder seen))
    runRemote out Nothing ["ssh", "x"] `shouldReturn` Right "ok"
    envs <- readIORef seen
    last envs `shouldContain` [("SEAL_ASKPASS_SECRET", "s3cret")]

  -- The bug: ssh does not consult SSH_ASKPASS while BatchMode=yes is set, so
  -- the passphrase was supplied to a process that would never read it and every
  -- encrypted key failed as "Permission denied". Turning batch mode off is only
  -- safe because the auth method is pinned to publickey, so the helper can only
  -- ever be asked for the key's passphrase, never a login password.
  it "turns off BatchMode for a passphrase-armed spawn and pins publickey auth" $ \wd -> do
    vault <- makeFakeVault [("vk", "s3cret")]
    seen <- newIORef []
    let cfg = sshCfg { scKey = MkGenerated "/k/gen" "vk" }
    out <- rightRunner (withMachineKeyRunner (mkPaths wd) testMachineName (Just vault) cfg (argvRecorder seen))
    runRemote out Nothing ["ssh", "-o", "BatchMode=yes", "-o", "UserKnownHostsFile=x"]
      `shouldReturn` Right "ok"
    argv <- last <$> readIORef seen
    argv `shouldSatisfy` elem "BatchMode=no"
    argv `shouldSatisfy` notElem "BatchMode=yes"
    argv `shouldSatisfy` elem "PreferredAuthentications=publickey"

  it "leaves BatchMode alone when there is no passphrase to supply" $ \wd -> do
    seen <- newIORef []
    let cfg = sshCfg { scKey = MkSupplied "/k/id" Nothing }
    out <- rightRunner (withMachineKeyRunner (mkPaths wd) testMachineName Nothing cfg (argvRecorder seen))
    runRemote out Nothing ["ssh", "-o", "BatchMode=yes"] `shouldReturn` Right "ok"
    readIORef seen `shouldReturn` [["ssh", "-o", "BatchMode=yes"]]

  -- The file explorer builds its own runner at gateway boot, from a bare
  -- 'mkRealRemoteRunner'. Unlike every session's exec it was never armed, so on
  -- a machine whose ssh key has a passphrase the explorer could not
  -- authenticate — and when the multiplexed master is saturated ssh falls back
  -- to a direct dial, which is exactly when the passphrase is needed. The
  -- explorer then reported the failure as a refusal.
  it "arms the explorer's runner from the vault ref, including a vault opened later" $ \wd -> do
    vault <- makeFakeVault [("vk", "s3cret")]
    seen <- newIORef []
    ref <- newIORef (Nothing :: Maybe VaultHandle)
    let cfg = sshCfg { scKey = MkGenerated "/k/gen" "vk" }
        runner = mkVaultArmedRunner (mkPaths wd) testMachineName (readIORef ref) cfg (recorder seen)
    -- Nothing open yet: the call still runs (unarmed), it does not fail.
    runRemote runner Nothing ["ssh", "x"] `shouldReturn` Right "ok"
    readIORef seen `shouldReturn` [[]]
    -- The vault is opened after the runner was built (as the setup endpoint
    -- does): the next call is armed, because the ref is read per call.
    -- The recorder prepends, so the newest call's env is the head.
    writeIORef ref (Just vault)
    runRemote runner Nothing ["ssh", "x"] `shouldReturn` Right "ok"
    envs <- readIORef seen
    case envs of
      [newest, oldest] -> do
        oldest `shouldBe` []
        newest `shouldContain` [("SEAL_ASKPASS_SECRET", "s3cret")]
        newest `shouldContain` [("SSH_ASKPASS_REQUIRE", "force")]
      other -> expectationFailure
                 ("expected two recorded calls, got " <> show (length other))

  it "rewrites BatchMode for the explorer's armed spawn" $ \wd -> do
    vault <- makeFakeVault [("vk", "s3cret")]
    seen <- newIORef []
    ref <- newIORef (Just vault)
    let cfg = sshCfg { scKey = MkGenerated "/k/gen" "vk" }
        runner = mkVaultArmedRunner (mkPaths wd) testMachineName (readIORef ref) cfg (argvRecorder seen)
    runRemote runner Nothing ["ssh", "-o", "BatchMode=yes"] `shouldReturn` Right "ok"
    argv <- last <$> readIORef seen
    argv `shouldSatisfy` elem "BatchMode=no"
    argv `shouldSatisfy` notElem "BatchMode=yes"

  it "keeps the caller's own env overrides alongside the askpass ones" $ \wd -> do
    vault <- makeFakeVault [("vk", "s3cret")]
    seen <- newIORef []
    let cfg = sshCfg { scKey = MkSupplied "/k/id" (Just "vk") }
    out <- rightRunner (withMachineKeyRunner (mkPaths wd) testMachineName (Just vault) cfg (recorder seen))
    runRemoteEnv out Nothing [("GIT_TERMINAL_PROMPT", "0")] ["ssh", "x"] `shouldReturn` Right "ok"
    envs <- readIORef seen
    last envs `shouldContain` [("GIT_TERMINAL_PROMPT", "0")]
    last envs `shouldContain` [("SEAL_ASKPASS_SECRET", "s3cret")]

  it "injects nothing for an unencrypted supplied key" $ \wd -> do
    seen <- newIORef []
    let cfg = sshCfg { scKey = MkSupplied "/k/id" Nothing }
    out <- rightRunner (withMachineKeyRunner (mkPaths wd) testMachineName Nothing cfg (recorder seen))
    runRemote out Nothing ["ssh", "x"] `shouldReturn` Right "ok"
    readIORef seen `shouldReturn` [[]]

  it "fails closed for a password machine with no stored password" $ \wd -> do
    seen <- newIORef []
    let cfg = sshCfg { scKey = MkPassword (machinePasswordVaultKey testMachineName) }
    out <- withMachineKeyRunner (mkPaths wd) testMachineName Nothing cfg (recorder seen)
    case out of
      Left _  -> pure ()
      Right _ -> expectationFailure "expected a password machine with no secret to fail closed"

  it "arms a stored password for the password arm" $ \wd -> do
    vault <- makeFakeVault [(machinePasswordVaultKey testMachineName, "pw")]
    seen <- newIORef []
    let cfg = sshCfg { scKey = MkPassword (machinePasswordVaultKey testMachineName) }
    out <- rightRunner (withMachineKeyRunner (mkPaths wd) testMachineName (Just vault) cfg (recorder seen))
    runRemote out Nothing ["ssh", "x"] `shouldReturn` Right "ok"
    envs <- readIORef seen
    last envs `shouldContain` [("SEAL_ASKPASS_SECRET", "pw")]

  it "withDirectSecret arms a typed password and writes nothing" $ \wd -> do
    vault <- makeFakeVault []
    seen <- newIORef []
    out <- withDirectSecret (mkPaths wd) "typed" (recorder seen)
    runRemote out Nothing ["ssh", "x"] `shouldReturn` Right "ok"
    envs <- readIORef seen
    last envs `shouldContain` [("SEAL_ASKPASS_SECRET", "typed")]
    vhList vault `shouldReturn` Right []

  it "passes the stdin payload through to the stdin seam" $ \wd -> do
    vault <- makeFakeVault [("vk", "s3cret")]
    payloads <- newIORef []
    let cfg = sshCfg { scKey = MkGenerated "/k/gen" "vk" }
    out <- rightRunner (withMachineKeyRunner (mkPaths wd) testMachineName (Just vault) cfg (stdinRecorder payloads))
    -- Routing this through the env seam instead would drop the payload and
    -- turn every remote file write into an empty write.
    runRemoteStdin out Nothing ["ssh", "x"] "payload" `shouldReturn` Right "ok"
    readIORef payloads `shouldReturn` ["payload"]

  -- The bug: the askpass wrapper armed only 'runRemote' and 'runRemoteEnv', so
  -- a secret-bearing call reached ssh unarmed. Every PAT clone and every @gh@
  -- call on a remote machine is secret-bearing — @GH_TOKEN@ is in
  -- 'secretEnvKeys', so it routes to the stdin seam — which is why SETUP_REPO
  -- could fail with "Permission denied" while a plain SHELL_EXEC on the same
  -- machine worked.
  --
  -- The rewrite is what makes an encrypted key usable at all: under
  -- @BatchMode=yes@ ssh never consults @SSH_ASKPASS@, so the passphrase is
  -- supplied to a process that will not read it. This pins the rewrite at the
  -- stdin seam specifically; the same assertion exists for the plain seam
  -- above, and that one passed while this one did not.
  it "arms the stdin seam: rewrites BatchMode for a passphrase-armed spawn" $ \wd -> do
    vault <- makeFakeVault [("vk", "s3cret")]
    seen <- newIORef []
    let cfg = sshCfg { scKey = MkGenerated "/k/gen" "vk" }
    out <- rightRunner
             (withMachineKeyRunner (mkPaths wd) testMachineName (Just vault) cfg
                (stdinArgvRecorder seen))
    runRemoteStdin out Nothing
      ["ssh", "-o", "BatchMode=yes", "-o", "UserKnownHostsFile=x"] "payload"
      `shouldReturn` Right "ok"
    argv <- last <$> readIORef seen
    argv `shouldSatisfy` elem "BatchMode=no"
    argv `shouldSatisfy` notElem "BatchMode=yes"
    argv `shouldSatisfy` elem "PreferredAuthentications=publickey"

rightRunner :: IO (Either T.Text RemoteRunner) -> IO RemoteRunner
rightRunner action = do
  outcome <- action
  case outcome of
    Right runner -> pure runner
    Left why -> expectationFailure ("withMachineKeyRunner refused: " <> T.unpack why)
                  >> error "rightRunner: refused"

-- | The machine the runner tests arm keys for.
testMachineName :: MachineName
testMachineName = either (error "fixture") id (mkMachineName "builder")

testVaultKey :: T.Text
testVaultKey = machinePassphraseVaultKey testMachineName

-- | A runner that records the env overrides each call carried.
recorder :: IORef [[(String, String)]] -> RemoteRunner
recorder seen = RemoteRunner
  { runRemote      = \mSink argv -> runRemoteEnv (recorder seen) mSink [] argv
  , runRemoteStdin = \_sink _argv _stdin -> pure (Right "ok")
  , runRemoteStdinEnv = \_sink _env _argv _stdin -> pure (Right "ok")
  , runRemoteStream = \_argv _act -> pure (Left ExecRemoteUnreachable)
  , runRemoteEnv   = \_sink env _argv -> modifyIORef' seen (env :) >> pure (Right "ok")
  , runRemoteBytes = \_argv -> pure (Left ExecRemoteUnreachable)
  }

-- | A runner that records the stdin payload each stdin call carried.
stdinRecorder :: IORef [ByteString] -> RemoteRunner
stdinRecorder payloads = RemoteRunner
  { runRemote      = \_sink _argv -> pure (Right "ok")
  , runRemoteStdin = \_sink _argv bytes -> modifyIORef' payloads (bytes :) >> pure (Right "ok")
  , runRemoteStdinEnv = \_sink _env _argv bytes -> modifyIORef' payloads (bytes :) >> pure (Right "ok")
  , runRemoteStream = \_argv _act -> pure (Left ExecRemoteUnreachable)
  , runRemoteEnv   = \_sink _env _argv -> pure (Right "ok")
  , runRemoteBytes = \_argv -> pure (Left ExecRemoteUnreachable)
  }

-- | A runner that records the argv each call carried (oldest-last).
argvRecorder :: IORef [[String]] -> RemoteRunner
argvRecorder seen = RemoteRunner
  { runRemote      = \_sink argv -> modifyIORef' seen (argv :) >> pure (Right "ok")
  , runRemoteStdin = \_sink _argv _stdin -> pure (Right "ok")
  , runRemoteStdinEnv = \_sink _env _argv _stdin -> pure (Right "ok")
  , runRemoteStream = \_argv _act -> pure (Left ExecRemoteUnreachable)
  , runRemoteEnv   = \_sink _env argv -> modifyIORef' seen (argv :) >> pure (Right "ok")
  , runRemoteBytes = \_argv -> pure (Left ExecRemoteUnreachable)
  }

-- | A runner that records the argv each *stdin* call carried (oldest-last).
--
-- Separate from 'argvRecorder', which deliberately records only the plain and
-- env seams: arming the stdin seam is a property of its own, and asserting it
-- needs a recorder that sees that seam at all. The stdin seam is the one a
-- secret-bearing call routes through, so this is the seam where an unarmed ssh
-- turns into a "Permission denied" on a real machine.
stdinArgvRecorder :: IORef [[String]] -> RemoteRunner
stdinArgvRecorder seen = RemoteRunner
  { runRemote      = \_sink _argv -> pure (Right "ok")
  , runRemoteStdin = \_sink argv _stdin -> modifyIORef' seen (argv :) >> pure (Right "ok")
  , runRemoteStdinEnv = \_sink _env argv _stdin -> modifyIORef' seen (argv :) >> pure (Right "ok")
  , runRemoteStream = \_argv _act -> pure (Left ExecRemoteUnreachable)
  , runRemoteEnv   = \_sink _env _argv -> pure (Right "ok")
  , runRemoteBytes = \_argv -> pure (Left ExecRemoteUnreachable)
  }
