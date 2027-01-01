{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Tools.Exec.MachineProbeSpec (spec) where

import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Text (Text)
import Data.Text qualified as T
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Logging.Global (setGlobalLogger, unsetGlobalLogger)
import Seal.Logging.Logger (closeSealLogger, newSealLoggerWithScribe)
import Seal.Tools.Exec.MachineProbe
  ( MachineOs (..), ctFailure, ctOk, osText, parseOsProbe, probeCommand
  , probeMachineConnection, probeOperatingSystem )
import Seal.Tools.Exec.Remote (classifySshFailure, mkFakeRemoteRunner, sanitiseSshReason)
import Seal.Tools.Exec.Types
  ( ExecError (..), MachineKey (..), SshConfig (..), mkRemotePath, mkSshHost, mkSshUser )

import Katip (Severity (..), Scribe (..), permitItem, jsonFormat, Verbosity (V2))

spec :: Spec
spec = do
  describe "parseOsProbe" $ do
    it "reads Darwin as macOS" $
      parseOsProbe "os=Darwin\narch=arm64\nrelease=25.0.0\ndistro=" `shouldBe` Just OsDarwin

    it "reads Linux as Linux" $
      parseOsProbe "os=Linux\narch=x86_64\ndistro=Ubuntu 24.04\n" `shouldBe` Just OsLinux

    it "carries an unrecognised system through rather than guessing" $
      parseOsProbe "os=FreeBSD\narch=amd64\n" `shouldBe` Just (OsOther "FreeBSD")

    it "is Nothing when the line says nothing about the system" $ do
      parseOsProbe "" `shouldBe` Nothing
      parseOsProbe "arch=x86_64\nrelease=6.1\n" `shouldBe` Nothing

    it "ignores surrounding whitespace and blank lines" $
      parseOsProbe "\n  os = Darwin \n\n" `shouldBe` Just OsDarwin

    it "round-trips through osText" $
      map (\o -> parseOsProbe ("os=" <> osText o)) [OsLinux, OsDarwin, OsOther "SunOS"]
        `shouldBe` map Just [OsLinux, OsDarwin, OsOther "SunOS"]

  describe "probeCommand" $ do
    it "asks a POSIX shell only, with no bashisms or GNU-only flags" $ do
      probeCommand `shouldSatisfy` not . T.isInfixOf "[["
      probeCommand `shouldSatisfy` not . T.isInfixOf "pipefail"
      probeCommand `shouldSatisfy` T.isInfixOf "uname -s"
      probeCommand `shouldSatisfy` T.isInfixOf "uname -m"

    it "does not fail the whole probe when a file is missing" $
      probeCommand `shouldSatisfy` T.isInfixOf "2>/dev/null"

  describe "probeOperatingSystem" $ do
    it "reports the OS a machine answers with" $ do
      mOs <- probeOperatingSystem (mkFakeRemoteRunner (Right "os=Linux\narch=aarch64\n")) sshCfg
      mOs `shouldBe` Just OsLinux

    it "is Nothing when the machine does not answer, never a guess" $ do
      mOs <- probeOperatingSystem (mkFakeRemoteRunner (Left ExecRemoteUnreachable)) sshCfg
      mOs `shouldBe` Nothing

    it "is Nothing when the answer is unreadable" $ do
      mOs <- probeOperatingSystem (mkFakeRemoteRunner (Right "command not found")) sshCfg
      mOs `shouldBe` Nothing

  describe "probeMachineConnection" $ do
    it "reports an unconfirmed host key as such, not as unreachable" $ do
      test <- probeMachineConnection (mkFakeRemoteRunner (Right "os=Linux\n")) unpinnedCfg
      ctOk test `shouldBe` False
      ctFailure test `shouldSatisfy` maybe False (T.isInfixOf "host key")

  describe "classifySshFailure" $ do
    it "names a rejected key as an auth failure, keeping ssh's reason" $
      classifySshFailure "agent@host: Permission denied (publickey)."
        `shouldBe` ExecAuthFailed "agent@host: Permission denied (publickey)."

    it "recognises exhausting the authentication attempts" $
      classifySshFailure "Received disconnect: Too many authentication failures"
        `shouldSatisfy` \case ExecAuthFailed _ -> True; _ -> False

    it "still distinguishes an unknown host key" $
      classifySshFailure "Host key verification failed."
        `shouldBe` ExecHostKeyUnknown

    -- This fixture is ssh's real stderr, captured from a deliberate
    -- host-key mismatch (`ssh-keyscan` a different host, relabelled), not a
    -- hand-written one-liner. That distinction is the whole point: ssh emits
    -- BOTH "REMOTE HOST IDENTIFICATION HAS CHANGED" and "Host key verification
    -- failed." on the same failure, so a single-sentinel string cannot tell
    -- the guards apart and a test built from one passes while production
    -- misclassifies.
    --
    -- Getting this wrong is not cosmetic. 'ExecHostKeyUnknown' is the TOFU
    -- adoption candidate: it sends the operator to a "confirm this new host
    -- key" prompt. A changed key is the man-in-the-middle case and must never
    -- offer adoption.
    it "refuses a changed host key using ssh's real, multi-line stderr" $
      classifySshFailure realStderrHostKeyChanged
        `shouldBe` ExecHostKeyMismatch

    it "refuses a changed host key when only the strict-checking line is left" $
      classifySshFailure
        "Host key for 192.168.80.6 has changed and you have requested strict checking.\nHost key verification failed."
        `shouldBe` ExecHostKeyMismatch

    it "still treats a never-pinned host as the adoption candidate" $
      classifySshFailure
        "No ED25519 host key is known for 192.168.80.6 and you have requested strict checking.\nHost key verification failed."
        `shouldBe` ExecHostKeyUnknown

    it "reports a genuine transport failure as unreachable" $
      classifySshFailure "ssh: connect to host b.example.com port 22: Connection refused"
        `shouldBe` ExecRemoteUnreachable

    it "carries the reason a human needs, not the first line ssh emitted" $ do
      let real = T.unlines
            [ "/home/doug/.ssh/config line 52: Unsupported option \"gssapiauthentication\""
            , "Pseudo-terminal will not be allocated because stdin is not a terminal."
            , "Warning: Permanently added '192.168.80.3' (ED25519) to the list of known hosts."
            , "doug@192.168.80.3: Permission denied (publickey)."
            ]
      case classifySshFailure real of
        ExecAuthFailed why -> do
          why `shouldSatisfy` T.isInfixOf "Permission denied"
          why `shouldSatisfy` not . T.isInfixOf "Unsupported option"
          why `shouldSatisfy` not . T.isInfixOf "Pseudo-terminal"
        other -> expectationFailure ("expected an auth failure, got " <> show other)

    it "reports a DNS failure as unreachable" $
      classifySshFailure "ssh: Could not resolve hostname nope.invalid"
        `shouldBe` ExecRemoteUnreachable

  describe "probe logging" $ do
    it "logs the target, pin lookup, and successful outcome" $
      withSystemTempDirectory "seal-probe-log" $ \dir -> do
        let knownHosts = dir </> "known_hosts"
        writeFile knownHosts
          "exec.internal ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl\n"
        (test, lines_) <- withCaptureGlobalLogger $
          probeMachineConnection (mkFakeRemoteRunner (Right "os=Linux\narch=x86_64\n"))
            sshCfg { scKnownHosts = knownHosts }
        ctOk test `shouldBe` True
        let allText = T.unlines lines_
        allText `shouldSatisfy` ("agent@exec.internal" `T.isInfixOf`)
        allText `shouldSatisfy` ("port=22" `T.isInfixOf`)
        allText `shouldSatisfy` ("pin=Pinned" `T.isInfixOf`)
        allText `shouldSatisfy` ("ok=True" `T.isInfixOf`)
        allText `shouldSatisfy` ("os=linux" `T.isInfixOf`)

    it "logs the failure classification when the command does not run" $ do
      (test, lines_) <- withCaptureGlobalLogger $
        probeMachineConnection
          (mkFakeRemoteRunner (Left (ExecAuthFailed "agent@host: Permission denied (publickey).")))
          sshCfg { scKnownHosts = "/tmp/seal-probe-spec-no-such-file" }
      ctOk test `shouldBe` False
      let allText = T.unlines lines_
      allText `shouldSatisfy` ("ok=False" `T.isInfixOf`)
      allText `shouldSatisfy` ("host key" `T.isInfixOf`)

  describe "sanitiseSshReason" $ do
    it "keeps the first meaningful line only" $
      sanitiseSshReason "line one: Permission denied\nline two\nline three"
        `shouldBe` "line one: Permission denied"

    it "skips the banner art" $
      sanitiseSshReason "@@@@@@@@@@@@@@@@@\nWARNING: something\nreal reason here"
        `shouldBe` "real reason here"

    it "bounds the length so one bad line cannot flood the log" $
      T.length (sanitiseSshReason (T.replicate 5000 "x")) `shouldSatisfy` (<= 300)

    it "redacts anything shaped like key material" $ do
      let line = sanitiseSshReason "bad key AAAAB3NzaC1yc2EAAAADAQABAAABgQ+/abcdefghijklmnop"
      line `shouldSatisfy` T.isInfixOf "<redacted>"
      line `shouldSatisfy` not . T.isInfixOf "AAAAB3NzaC1yc2E"

    it "never returns empty, so a log line is never blank" $
      sanitiseSshReason "" `shouldSatisfy` (not . T.null)

sshCfg :: SshConfig
sshCfg = SshConfig
  { scHost       = either (error "fixture") id (mkSshHost "exec.internal")
  , scUser       = either (error "fixture") id (mkSshUser "agent")
  , scPort       = 22
  , scKey        = MkNone
  , scKnownHosts = "/tmp/seal-probe-spec-known-hosts"
  , scWorkspace  = either (error "fixture") id (mkRemotePath "/srv/ws")
  }

unpinnedCfg :: SshConfig
unpinnedCfg = sshCfg { scKnownHosts = "/tmp/seal-probe-spec-no-such-file" }


withCaptureGlobalLogger :: IO a -> IO (a, [Text])
withCaptureGlobalLogger action = do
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

realStderrHostKeyChanged :: T.Text
realStderrHostKeyChanged = T.intercalate "\n"
    [ "@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@"
    , "@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @"
    , "@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@"
    , "IT IS POSSIBLE THAT SOMEONE IS DOING SOMETHING NASTY!"
    , "Someone could be eavesdropping on you right now (man-in-the-middle attack)!"
    , "It is also possible that a host key has just been changed."
    , "The fingerprint for the ED25519 key sent by the remote host is"
    , "SHA256:adCc74tmQipj310dTvBLiS9pAorPT99j2Y1eGA2vMM8."
    , "Please contact your system administrator."
    , "Add correct host key in ~/.ssh/known_hosts to get rid of this message."
    , "Offending ED25519 key in ~/.ssh/known_hosts:2"
    , "Host key for 192.168.80.6 has changed and you have requested strict checking."
    , "Host key verification failed."
    ]
