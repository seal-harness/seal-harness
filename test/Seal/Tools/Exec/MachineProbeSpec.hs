{-# LANGUAGE OverloadedStrings #-}
-- | The connection test and OS discovery.
--
-- The properties worth pinning are the /distinctions/: an unpinned host key is
-- not "unreachable", and "nothing answered" is not "the key was rejected". Those
-- are the sentences the operator acts on, so a regression that collapsed them
-- would still pass a test that only asserted "failed".
module Seal.Tools.Exec.MachineProbeSpec (spec) where

import Data.Text qualified as T
import Test.Hspec

import Seal.Tools.Exec.MachineProbe
  ( MachineOs (..), ctFailure, ctOk, osText, parseOsProbe, probeCommand
  , probeMachineConnection, probeOperatingSystem )
import Seal.Tools.Exec.Remote (mkFakeRemoteRunner)
import Seal.Tools.Exec.Types
  ( ExecError (..), MachineKey (..), SshConfig (..), mkRemotePath, mkSshHost, mkSshUser )

spec :: Spec
spec = describe "Seal.Tools.Exec.MachineProbe" $ do

  describe "parseOsProbe" $ do

    it "reads Darwin as macOS" $
      parseOsProbe "os=Darwin\narch=arm64\nrelease=25.0.0\ndistro=" `shouldBe` Just OsDarwin

    it "reads Linux as Linux" $
      parseOsProbe "os=Linux\narch=x86_64\ndistro=Ubuntu 24.04\n" `shouldBe` Just OsLinux

    -- A BSD is not Linux. Recording it verbatim is the only honest answer; the
    -- alternative is a consumer that confidently uses apt on FreeBSD.
    it "carries an unrecognised system through rather than guessing" $
      parseOsProbe "os=FreeBSD\narch=amd64\n" `shouldBe` Just (OsOther "FreeBSD")

    it "is Nothing when the line says nothing about the system" $ do
      parseOsProbe "" `shouldBe` Nothing
      parseOsProbe "arch=x86_64\nrelease=6.1\n" `shouldBe` Nothing

    it "ignores surrounding whitespace and blank lines" $
      parseOsProbe "\n  os = Darwin \n\n" `shouldBe` Just OsDarwin

    it "round-trips through osText" $
      map (\o -> parseOsProbe ("os=" <> osText o) ) [OsLinux, OsDarwin, OsOther "SunOS"]
        `shouldBe` map Just [OsLinux, OsDarwin, OsOther "SunOS"]

  describe "probeCommand" $ do

    it "asks a POSIX shell only, with no bashisms or GNU-only flags" $ do
      -- A probe that needs bash cannot be the first thing run on an unknown
      -- machine. These are the constructs that would break on a slim image.
      probeCommand `shouldSatisfy` not . T.isInfixOf "[["
      probeCommand `shouldSatisfy` not . T.isInfixOf "pipefail"
      probeCommand `shouldSatisfy` T.isInfixOf "uname -s"
      probeCommand `shouldSatisfy` T.isInfixOf "uname -m"

    it "does not fail the whole probe when a file is missing" $
      -- /etc/os-release is absent on macOS and BSD; the redirection is guarded.
      probeCommand `shouldSatisfy` T.isInfixOf "2>/dev/null"

  describe "probeOperatingSystem" $ do

    it "reports the OS a machine answers with" $ do
      let cfg = sshCfg { scKnownHosts = "/tmp/does-not-matter" }
      mOs <- probeOperatingSystem (mkFakeRemoteRunner (Right "os=Linux\narch=aarch64\n")) cfg
      mOs `shouldBe` Just OsLinux

    it "is Nothing when the machine does not answer, never a guess" $ do
      let cfg = sshCfg { scKnownHosts = "/tmp/does-not-matter" }
      mOs <- probeOperatingSystem (mkFakeRemoteRunner (Left ExecRemoteUnreachable)) cfg
      mOs `shouldBe` Nothing

    it "is Nothing when the answer is unreadable" $ do
      let cfg = sshCfg { scKnownHosts = "/tmp/does-not-matter" }
      mOs <- probeOperatingSystem (mkFakeRemoteRunner (Right "command not found")) cfg
      mOs `shouldBe` Nothing

  describe "probeMachineConnection" $ do

    -- The distinctions the operator acts on. An unpinned host is not an
    -- unreachable machine, and saying so is the reason to have a test at all.
    it "reports an unconfirmed host key as such, not as unreachable" $ do
      let cfg = sshCfg { scKnownHosts = "/tmp/seal-probe-spec-no-such-file" }
      test <- probeMachineConnection (mkFakeRemoteRunner (Right "os=Linux\n")) cfg
      ctOk test `shouldBe` False
      ctFailure test `shouldSatisfy` maybe False (T.isInfixOf "host key")

sshCfg :: SshConfig
sshCfg = SshConfig
  { scHost       = either (error "fixture") id (mkSshHost "exec.internal")
  , scUser       = either (error "fixture") id (mkSshUser "agent")
  , scPort       = 22
  , scKey        = MkNone
  , scKnownHosts = "/tmp/seal-probe-spec-known-hosts"
  , scWorkspace  = either (error "fixture") id (mkRemotePath "/srv/ws")
  }
