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
        createDirectoryIfMissing True (spCache paths)
        let cacheDir = spCache paths
        setFileMode cacheDir 0o444
        res <- ensureSessionWorkdir paths sid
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
        createDirectoryIfMissing True wdPath
        writeFile (wdPath </> "marker.txt") "stale"
        res <- ensureSessionWorkdir paths sid
        res `shouldSatisfy` isRight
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

  withMachineKeyRunnerSpec

  describe "mkSessionExec" $ do

    it "(a) local mode → local WorkdirFs + local seUIOEnv + local seWorkspaceRoot" $
#if defined(REMOTE_ONLY_UNTRUSTED)
      withSystemTempDirectory "seal-wd-exec" $ \tmp -> do
        let paths  = mkPaths tmp
            sid    = mkSystemSessionId "exec-local-001"
        createDirectoryIfMissing True (spCache paths)
        exec <- mkSessionExec paths defaultSecurityConfig sid stubCloneDeps
                   (mkFakeRemoteRunner (Right "")) Nothing
        unWorkspaceRoot (seWorkspaceRoot exec)
          `shouldBe` "/nonexistent-workdir-fail-closed"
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
        let expectedWd = tmp </> "cache" </> "workdirs" </> "exec-local-001"
        unWorkspaceRoot (seWorkspaceRoot exec) `shouldBe` expectedWd
        doesDirectoryExist expectedWd `shouldReturn` True
        let markerRp = either (error "fixture") id (mkRemotePath "marker.txt")
        writeFile (expectedWd </> "marker.txt") "hello"
        wfsDoesFileExist (seWorkdirFs exec) markerRp `shouldReturn` True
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
      let expectedRemoteWd =
            "/srv/agent-workspace/workdirs/exec-remote-001"
      unWorkspaceRoot (seWorkspaceRoot exec) `shouldBe` expectedRemoteWd
      let rp = either (error "fixture") id (mkRemotePath "anyfile.txt")
      _ <- wfsDoesFileExist (seWorkdirFs exec) rp
      let uio = uieUntrustedIO (seUIOEnv exec)
          cmdShell = case mkShellCommand "echo hi" of
            Right c -> c
            Left _e -> error "fixture: mkShellCommand failed"
      _ <- uioShellExec uio Nothing cmdShell Nothing
      recorded <- readIORef callsRef
      recorded `shouldNotBe` []
      length recorded `shouldSatisfy` (> 1)

    it "(c) no machine configured + local execution off → both stubs, runner NOT invoked" $
      withSystemTempDirectory "seal-wd-nomachine" $ \tmp -> do
      callsRef <- newIORef []
      let runner = mkFakeRemoteRunnerRecording callsRef (Right "")
          paths  = mkPathsRemote tmp
          sid    = mkSystemSessionId "exec-remote-misconfigured-001"
          secCfg = defaultSecurityConfig
                     { scUntrustedExec = Just (UntrustedExecFileConfig False False) }
      exec <- mkSessionExec paths secCfg sid stubCloneDeps runner Nothing
      readIORef callsRef `shouldReturn` []
      let rp = either (error "fixture") id (mkRemotePath "anyfile.txt")
      wfsReadFile (seWorkdirFs exec) rp `shouldReturn` Left WfsStub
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
      let rp = either (error "fixture") id (mkRemotePath "anyfile.txt")
      wfsReadFile (seWorkdirFs exec) rp `shouldReturn` Left WfsStub
      unWorkspaceRoot (seWorkspaceRoot exec) `shouldBe` "/nonexistent-workdir-fail-closed"

    it "(d) local mode + workdir mkdir fails → both stubs (fail-closed parity)" $
      withSystemTempDirectory "seal-wd-exec-fail" $ \tmp -> do
        let paths  = mkPaths tmp
            sid    = mkSystemSessionId "exec-local-fail-001"
            secCfg = defaultSecurityConfig
        createDirectoryIfMissing True (spCache paths)
        setFileMode (spCache paths) 0o444
        exec <- mkSessionExec paths secCfg sid stubCloneDeps
                   (mkFakeRemoteRunner (Right "")) Nothing
        setFileMode (spCache paths) 0o755
        let rp = either (error "fixture") id (mkRemotePath "anyfile.txt")
        wfsReadFile (seWorkdirFs exec) rp `shouldReturn` Left WfsStub
        unWorkspaceRoot (seWorkspaceRoot exec) `shouldBe` "/nonexistent-workdir-fail-closed"

    it "(e) mkSessionUntrustedIO ≡ uieUntrustedIO . seUIOEnv <$> mkSessionExec (back-compat)" $
#if defined(REMOTE_ONLY_UNTRUSTED)
      withSystemTempDirectory "seal-wd-exec-bc" $ \tmp -> do
        let paths  = mkPaths tmp
            sid    = mkSystemSessionId "exec-bc-001"
        createDirectoryIfMissing True (spCache paths)
        uio1 <- mkSessionUntrustedIO paths defaultSecurityConfig sid
        exec <- mkSessionExec paths defaultSecurityConfig sid stubCloneDeps
                   (mkFakeRemoteRunner (Right "")) Nothing
        let uio2 = uieUntrustedIO (seUIOEnv exec)
            rp   = either (error "fixture") id (mkRemotePath "marker.txt")
        (e1, e2) <- (,) <$> uioReadFile uio1 rp 65536
                         <*> uioReadFile uio2 rp 65536
        e1 `shouldSatisfy` not . isRight
        e2 `shouldSatisfy` not . isRight
        e1 `shouldBe` e2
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
        let expectedWd = tmp </> "cache" </> "workdirs" </> "exec-bc-001"
        writeFile (expectedWd </> "marker.txt") "hi"
        let markerRp = either (error "fixture") id (mkRemotePath "marker.txt")
        r1 <- uioReadFile uio1 markerRp 65536
        r2 <- uioReadFile uio2 markerRp 65536
        r1 `shouldSatisfy` isRight
        r2 `shouldSatisfy` isRight
        rStub <- uioReadFile mkRemoteUntrustedIOStub markerRp 65536
        rStub `shouldSatisfy` \case Left _ -> True; Right _ -> False
#endif

sshCfg :: SshConfig
sshCfg = SshConfig
  { scHost       = either (error "fixture") id (mkSshHost "exec.internal")
  , scUser       = either (error "fixture") id (mkSshUser "agent")
  , scPort       = 22
  , scKey   = MkNone
  , scKnownHosts = "/home/agent/.ssh/known_hosts"
  , scWorkspace  = either (error "fixture") id (mkRemotePath "/srv/agent-workspace")
  }

withMachineTempDir :: (FilePath -> IO a) -> IO a
withMachineTempDir = withSystemTempDirectory "seal-wd-machkey"

mkPaths :: FilePath -> SealPaths
mkPaths tmp = SealPaths
  { spHome = tmp, spConfig = tmp </> "config"
  , spState = tmp </> "state", spKeys = tmp </> "keys"
  , spCache = tmp </> "cache" }

mkPathsRemote :: FilePath -> SealPaths
mkPathsRemote tmp = SealPaths
  { spHome = tmp </> "remote-home"
  , spConfig = tmp </> "remote-home" </> "config"
  , spState = tmp </> "remote-state"
  , spKeys = tmp </> "remote-keys"
  , spCache = tmp </> "remote-cache" }

remoteSecurityConfig :: SecurityConfig
remoteSecurityConfig = defaultSecurityConfig
  { scUntrustedExec = Just (UntrustedExecFileConfig False False) }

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

unWorkspaceRoot :: WorkspaceRoot -> FilePath
unWorkspaceRoot (WorkspaceRoot p) = p

withMachineKeyRunnerSpec :: Spec
withMachineKeyRunnerSpec =
  describe "withMachineKeyRunner" $ around withMachineTempDir $ do

  it "leaves the runner alone when the machine has no key" $ \wd -> do
    seen <- newIORef []
    let cfg = sshCfg { scKey = MkNone }
    out <- rightRunner (withMachineKeyRunner (mkPaths wd) testMachineName Nothing cfg (recorder seen))
    runRemote out Nothing ["ssh", "x"] `shouldReturn` Right "ok"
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

  it "finds a supplied key's passphrase under the machine name" $ \wd -> do
    vault <- makeFakeVault [(testVaultKey, "s3cret")]
    seen <- newIORef []
    let cfg = sshCfg { scKey = MkSupplied "/k/id" Nothing }
    out <- rightRunner (withMachineKeyRunner (mkPaths wd) testMachineName (Just vault) cfg (recorder seen))
    runRemote out Nothing ["ssh", "x"] `shouldReturn` Right "ok"
    envs <- readIORef seen
    last envs `shouldContain` [("SEAL_ASKPASS_SECRET", "s3cret")]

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

  it "arms the explorer's runner from the vault ref, including a vault opened later" $ \wd -> do
    vault <- makeFakeVault [("vk", "s3cret")]
    seen <- newIORef []
    ref <- newIORef (Nothing :: Maybe VaultHandle)
    let cfg = sshCfg { scKey = MkGenerated "/k/gen" "vk" }
        runner = mkVaultArmedRunner (mkPaths wd) testMachineName (readIORef ref) cfg (recorder seen)
    runRemote runner Nothing ["ssh", "x"] `shouldReturn` Right "ok"
    readIORef seen `shouldReturn` [[]]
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
    runRemoteStdin out Nothing ["ssh", "x"] "payload" `shouldReturn` Right "ok"
    readIORef payloads `shouldReturn` ["payload"]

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

testMachineName :: MachineName
testMachineName = either (error "fixture") id (mkMachineName "builder")

testVaultKey :: T.Text
testVaultKey = machinePassphraseVaultKey testMachineName

recorder :: IORef [[(String, String)]] -> RemoteRunner
recorder seen = RemoteRunner
  { runRemote      = \mSink argv -> runRemoteEnv (recorder seen) mSink [] argv
  , runRemoteStdin = \_sink _argv _stdin -> pure (Right "ok")
  , runRemoteStdinEnv = \_sink _env _argv _stdin -> pure (Right "ok")
  , runRemoteStream = \_argv _act -> pure (Left ExecRemoteUnreachable)
  , runRemoteEnv   = \_sink env _argv -> modifyIORef' seen (env :) >> pure (Right "ok")
  , runRemoteBytes = \_argv -> pure (Left ExecRemoteUnreachable)
  }

stdinRecorder :: IORef [ByteString] -> RemoteRunner
stdinRecorder payloads = RemoteRunner
  { runRemote      = \_sink _argv -> pure (Right "ok")
  , runRemoteStdin = \_sink _argv bytes -> modifyIORef' payloads (bytes :) >> pure (Right "ok")
  , runRemoteStdinEnv = \_sink _env _argv bytes -> modifyIORef' payloads (bytes :) >> pure (Right "ok")
  , runRemoteStream = \_argv _act -> pure (Left ExecRemoteUnreachable)
  , runRemoteEnv   = \_sink _env _argv -> pure (Right "ok")
  , runRemoteBytes = \_argv -> pure (Left ExecRemoteUnreachable)
  }

argvRecorder :: IORef [[String]] -> RemoteRunner
argvRecorder seen = RemoteRunner
  { runRemote      = \_sink argv -> modifyIORef' seen (argv :) >> pure (Right "ok")
  , runRemoteStdin = \_sink _argv _stdin -> pure (Right "ok")
  , runRemoteStdinEnv = \_sink _env _argv _stdin -> pure (Right "ok")
  , runRemoteStream = \_argv _act -> pure (Left ExecRemoteUnreachable)
  , runRemoteEnv   = \_sink _env argv -> modifyIORef' seen (argv :) >> pure (Right "ok")
  , runRemoteBytes = \_argv -> pure (Left ExecRemoteUnreachable)
  }

stdinArgvRecorder :: IORef [[String]] -> RemoteRunner
stdinArgvRecorder seen = RemoteRunner
  { runRemote      = \_sink _argv -> pure (Right "ok")
  , runRemoteStdin = \_sink argv _stdin -> modifyIORef' seen (argv :) >> pure (Right "ok")
  , runRemoteStdinEnv = \_sink _env argv _stdin -> modifyIORef' seen (argv :) >> pure (Right "ok")
  , runRemoteStream = \_argv _act -> pure (Left ExecRemoteUnreachable)
  , runRemoteEnv   = \_sink _env _argv -> pure (Right "ok")
  , runRemoteBytes = \_argv -> pure (Left ExecRemoteUnreachable)
  }
