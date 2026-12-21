{-# LANGUAGE OverloadedStrings #-}
module Seal.Tools.Exec.HostKeyAdoptionSpec (spec) where

import Control.Concurrent (forkIO, newEmptyMVar, putMVar, takeMVar, threadDelay)
import Control.Exception (throwIO)
import Data.IORef
import Data.List (isInfixOf)
import Data.Text (Text)
import Data.Text qualified as T
import System.Directory (doesFileExist)
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Config.Machines (MachineName, machineNameText, mkMachineName)
import Seal.Core.Types (SessionId, mkSystemSessionId)
import Seal.Tools.Exec.HostKeyAdoption
import Seal.Tools.Exec.HostKeyAdoption.Internal
import Seal.Tools.Exec.Types
  (MachineKey (..),  SshConfig (..), mkRemotePath, mkSshHost, mkSshUser )

spec :: Spec
spec = describe "Seal.Tools.Exec.HostKeyAdoption" $ do

  describe "adoption outcomes (injected seams)" $ do
    it "adopts when the human approves: appends one line + notice" $
      withSystemTempDirectory "seal-known-hosts" $ \tmp -> do
        let knownHosts = tmp <> "/known_hosts"
            cfg = baseCfg
              { hkcProbe = \_ -> pure (Right sampleInfo)
              , hkcConfirm = \_ _ -> pure Confirmed
              }
        notices <- newIORef ([] :: [Text])
        let cfg' = cfg { hkcNotify = \_ nm -> modifyIORef' notices (<> [machineNameText nm]) }
        result <- runAdopt knownHosts cfg'
        result `shouldBe` Adopted
        exists <- doesFileExist knownHosts
        exists `shouldBe` True
        content <- readFile knownHosts
        content `shouldSatisfy` ("Itestkeydata" `isInfixOf`)
        readIORef notices `shouldReturn` ["alpha"]

    it "returns Declined when the human refuses; writes nothing" $
      withSystemTempDirectory "seal-known-hosts" $ \tmp -> do
        let knownHosts = tmp <> "/known_hosts"
        result <- runAdopt knownHosts baseCfg { hkcConfirm = \_ _ -> pure Rejected }
        result `shouldBe` Declined
        doesFileExist knownHosts `shouldReturn` False

    it "returns TimedOut when the human does not answer" $
      withSystemTempDirectory "seal-known-hosts" $ \tmp -> do
        let knownHosts = tmp <> "/known_hosts"
        result <- runAdopt knownHosts baseCfg { hkcConfirm = \_ _ -> pure ConfirmTimedOut }
        result `shouldBe` TimedOut
        doesFileExist knownHosts `shouldReturn` False

    it "refuses to pin the harness's own key (self-key guard)" $
      withSystemTempDirectory "seal-known-hosts" $ \tmp -> do
        let knownHosts = tmp <> "/known_hosts"
            cfg = baseCfg
              { hkcSelfKey = \_ -> pure True
              , hkcConfirm = \_ _ -> pure Confirmed
              }
        result <- runAdopt knownHosts cfg
        result `shouldBe` SelfKeyRefused
        doesFileExist knownHosts `shouldReturn` False

    it "treats an already-pinned matching key as Adopted without prompting" $
      withSystemTempDirectory "seal-known-hosts" $ \tmp -> do
        let knownHosts = tmp <> "/known_hosts"
            pinned = T.pack "192.168.0.104 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItestkeydata"
        writeFile knownHosts (T.unpack pinned <> "\n")
        prompts <- newIORef (0 :: Int)
        let cfg = baseCfg
              { hkcPinLookup = \_ -> pure (Pinned [pinned])
              , hkcConfirm = \_ _ -> modifyIORef' prompts (+1) >> pure Confirmed
              }
        result <- runAdopt knownHosts cfg
        result `shouldBe` Adopted
        readIORef prompts `shouldReturn` 0

    it "refuses a differing pinned key without prompting" $
      withSystemTempDirectory "seal-known-hosts" $ \tmp -> do
        let knownHosts = tmp <> "/known_hosts"
            pinned = T.pack "192.168.0.104 ssh-ed25519 AAAADIFFERENTKEY"
        writeFile knownHosts (T.unpack pinned <> "\n")
        prompts <- newIORef (0 :: Int)
        let cfg = baseCfg
              { hkcPinLookup = \_ -> pure (Pinned [pinned])
              , hkcConfirm = \_ _ -> modifyIORef' prompts (+1) >> pure Confirmed
              }
        result <- runAdopt knownHosts cfg
        result `shouldBe` DifferentKey
        readIORef prompts `shouldReturn` 0

    it "treats a @revoked pin as DifferentKey (never prompts)" $
      withSystemTempDirectory "seal-known-hosts" $ \tmp -> do
        let knownHosts = tmp <> "/known_hosts"
            revoked = "@revoked 192.168.0.104 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItestkeydata"
        result <- runAdopt knownHosts baseCfg { hkcPinLookup = \_ -> pure (Pinned [revoked]) }
        result `shouldBe` DifferentKey

    it "fails closed when the pin lookup fails" $
      withSystemTempDirectory "seal-known-hosts" $ \tmp -> do
        let knownHosts = tmp <> "/known_hosts"
        result <- runAdopt knownHosts baseCfg { hkcPinLookup = \_ -> pure LookupFailed }
        result `shouldBe` ProbeFailed

    it "refuses an equal-pinned key that is the harness's own" $
      withSystemTempDirectory "seal-known-hosts" $ \tmp -> do
        let knownHosts = tmp <> "/known_hosts"
            pinned = T.pack "192.168.0.104 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItestkeydata"
        writeFile knownHosts (T.unpack pinned <> "\n")
        result <- runAdopt knownHosts baseCfg
          { hkcPinLookup = \_ -> pure (Pinned [pinned])
          , hkcSelfKey = \_ -> pure True
          }
        result `shouldBe` SelfKeyRefused

    it "returns AppendFailed when the pin write throws" $
      withSystemTempDirectory "seal-known-hosts" $ \tmp -> do
        -- The temp directory itself is a directory, so readFile/appendFile throw.
        result <- runAdopt tmp baseCfg { hkcConfirm = \_ _ -> pure Confirmed }
        result `shouldBe` AppendFailed

    it "stores TimedOut and does not re-prompt in the same session" $
      withSystemTempDirectory "seal-known-hosts" $ \tmp -> do
        let knownHosts = tmp <> "/known_hosts"
        prompts <- newIORef (0 :: Int)
        st <- newAdoptionState
        let cfg = baseCfg { hkcConfirm = \_ _ -> modifyIORef' prompts (+1) >> pure ConfirmTimedOut }
            hka = newHostKeyAdoption st (sid "s1") cfg
        r1 <- hkaAdopt hka (sid "s1") (machine "alpha") (sshCfg knownHosts)
        r2 <- hkaAdopt hka (sid "s1") (machine "alpha") (sshCfg knownHosts)
        r1 `shouldBe` TimedOut
        r2 `shouldBe` TimedOut
        readIORef prompts `shouldReturn` 1

    it "does not store a ProbeFailed: a retry attempts again" $
      withSystemTempDirectory "seal-known-hosts" $ \tmp -> do
        let knownHosts = tmp <> "/known_hosts"
        attempts <- newIORef (0 :: Int)
        prompts <- newIORef (0 :: Int)
        st <- newAdoptionState
        let cfg = baseCfg
              { hkcProbe = \_ -> do
                  modifyIORef' attempts (+1)
                  a <- readIORef attempts
                  pure (if a == 1 then Left "probe failed" else Right sampleInfo)
              , hkcConfirm = \_ _ -> modifyIORef' prompts (+1) >> pure Confirmed
              }
            hka = newHostKeyAdoption st (sid "s1") cfg
        r1 <- hkaAdopt hka (sid "s1") (machine "alpha") (sshCfg knownHosts)
        r2 <- hkaAdopt hka (sid "s1") (machine "alpha") (sshCfg knownHosts)
        r1 `shouldBe` ProbeFailed
        r2 `shouldBe` Adopted
        readIORef prompts `shouldReturn` 1

    it "treats a just-pinned key as Adopted without a second prompt" $
      withSystemTempDirectory "seal-known-hosts" $ \tmp -> do
        let knownHosts = tmp <> "/known_hosts"
            pinned = T.pack "192.168.0.104 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItestkeydata"
        pinRef <- newIORef NoPins
        prompts <- newIORef (0 :: Int)
        st <- newAdoptionState
        let cfg = baseCfg
              { hkcPinLookup = \_ -> readIORef pinRef
              , hkcConfirm = \_ _ -> modifyIORef' prompts (+1) >> pure Confirmed
              }
            hka = newHostKeyAdoption st (sid "s1") cfg
        r1 <- hkaAdopt hka (sid "s1") (machine "alpha") (sshCfg knownHosts)
        writeIORef pinRef (Pinned [pinned])
        r2 <- hkaAdopt hka (sid "s1") (machine "alpha") (sshCfg knownHosts)
        r1 `shouldBe` Adopted
        r2 `shouldBe` Adopted
        readIORef prompts `shouldReturn` 1

    it "prompts the human-facing session, not the exec session" $
      withSystemTempDirectory "seal-known-hosts" $ \tmp -> do
        let knownHosts = tmp <> "/known_hosts"
        prompted <- newIORef ([] :: [SessionId])
        st <- newAdoptionState
        let cfg = baseCfg
              { hkcConfirm = \s _ -> modifyIORef' prompted (<> [s]) >> pure Confirmed }
            hka = newHostKeyAdoption st (sid "human") cfg
        r <- hkaAdopt hka (sid "exec-child") (machine "alpha") (sshCfg knownHosts)
        r `shouldBe` Adopted
        readIORef prompted `shouldReturn` [sid "human"]

    it "does not notify on refusal" $
      withSystemTempDirectory "seal-known-hosts" $ \tmp -> do
        let knownHosts = tmp <> "/known_hosts"
        notices <- newIORef (0 :: Int)
        result <- runAdopt knownHosts baseCfg
          { hkcConfirm = \_ _ -> pure Rejected
          , hkcNotify = \_ _ -> modifyIORef' notices (+1)
          }
        result `shouldBe` Declined
        readIORef notices `shouldReturn` 0

    it "returns AppendFailed when the pin file cannot be written" $
      withSystemTempDirectory "seal-known-hosts" $ \tmp -> do
        let knownHosts = tmp <> "/missing-dir/known_hosts"
        result <- runAdopt knownHosts baseCfg { hkcConfirm = \_ _ -> pure Confirmed }
        result `shouldBe` AppendFailed

    it "suppresses a same-session re-prompt after a refusal" $
      withSystemTempDirectory "seal-known-hosts" $ \tmp -> do
        let knownHosts = tmp <> "/known_hosts"
        prompts <- newIORef (0 :: Int)
        st <- newAdoptionState
        let cfg = baseCfg
              { hkcConfirm = \_ _ -> modifyIORef' prompts (+1) >> pure Rejected }
            hka = newHostKeyAdoption st (sid "s1") cfg
        r1 <- hkaAdopt hka (sid "s1") (machine "alpha") (sshCfg knownHosts)
        r2 <- hkaAdopt hka (sid "s1") (machine "alpha") (sshCfg knownHosts)
        r1 `shouldBe` Declined
        r2 `shouldBe` Declined
        readIORef prompts `shouldReturn` 1

    it "does not change Adopted when the notice throws" $
      withSystemTempDirectory "seal-known-hosts" $ \tmp -> do
        let knownHosts = tmp <> "/known_hosts"
            cfg = baseCfg
              { hkcConfirm = \_ _ -> pure Confirmed
              , hkcNotify = \_ _ -> throwIO (userError "notice failed")
              }
        result <- runAdopt knownHosts cfg
        result `shouldBe` Adopted

    it "shares one state across per-session handles (single-flight)" $
      withSystemTempDirectory "seal-known-hosts" $ \tmp -> do
        let knownHosts = tmp <> "/known_hosts"
        st <- newAdoptionState
        prompts <- newIORef (0 :: Int)
        started <- newEmptyMVar
        release <- newEmptyMVar
        done1 <- newEmptyMVar
        done2 <- newEmptyMVar
        let cfg = baseCfg
              { hkcConfirm = \_ _ -> do
                  modifyIORef' prompts (+1)
                  putMVar started ()
                  takeMVar release
                  pure Confirmed
              }
            hkaA = newHostKeyAdoption st (sid "s1") cfg
            hkaB = newHostKeyAdoption st (sid "s2") cfg
            cfgSsh = sshCfg knownHosts
        _ <- forkIO $ hkaAdopt hkaA (sid "s1") (machine "alpha") cfgSsh >>= putMVar done1
        takeMVar started
        _ <- forkIO $ hkaAdopt hkaB (sid "s2") (machine "alpha") cfgSsh >>= putMVar done2
        threadDelay 50000
        putMVar release ()
        r1 <- takeMVar done1
        r2 <- takeMVar done2
        r1 `shouldBe` Adopted
        r2 `shouldBe` Adopted
        readIORef prompts `shouldReturn` 1

  describe "stub" $
    it "fails closed as TimedOut" $ do
      r <- hkaAdopt mkHostKeyAdoptionStub (sid "s1") (machine "alpha") (sshCfg "/tmp/irrelevant")
      r `shouldBe` TimedOut

  describe "production pin lookup" $ do
    it "finds a pinned host, and reports NoPins for an absent file or unknown host" $
      withSystemTempDirectory "seal-known-hosts" $ \tmp -> do
        let knownHosts = tmp <> "/known_hosts"
        absent <- queryPinnedHost (sshCfg knownHosts)
        absent `shouldBe` NoPins
        writeFile knownHosts
          "192.168.0.104 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItestkeydata\n"
        found <- queryPinnedHost (sshCfg knownHosts)
        case found of
          Pinned ls -> ls `shouldSatisfy` (not . null)
          other     -> expectationFailure ("expected Pinned, got " <> show other)
        let otherCfg = (sshCfg knownHosts)
              { scHost = either (error "fixture") id (mkSshHost "10.9.9.9") }
        other <- queryPinnedHost otherCfg
        other `shouldBe` NoPins

    it "passes -- before the host to ssh-keyscan" $ do
      sshKeyscanArgv (sshCfg "/tmp/irrelevant")
        `shouldContain` ["--", "192.168.0.104"]

  describe "pure helpers" $ do
    it "parses the SHA256 token from ssh-keygen -lf output" $
      parseSshKeygenFingerprint "256 SHA256:abc123 comment (ED25519)"
        `shouldBe` Just "SHA256:abc123"

    it "extracts the first host-key line and blob" $ do
      let output = "# 192.168.0.104:22 SSH-2.0-OpenSSH_9.9\n\
                   \192.168.0.104 ssh-ed25519 AAAAtestblob\n"
      extractFirstKeyLine output
        `shouldBe` Just ("ssh-ed25519", "192.168.0.104 ssh-ed25519 AAAAtestblob")

    it "extracts every key line, ignoring the banner comments" $ do
      let output = "# 192.168.0.104:22 SSH-2.0-OpenSSH_9.9\n\
                   \192.168.0.104 ssh-rsa AAAArsablob\n\
                   \192.168.0.104 ecdsa-sha2-nistp256 AAAAecblob\n\
                   \192.168.0.104 ssh-ed25519 AAAAedblob\n"
      extractKeys output `shouldBe`
        [ ("ssh-rsa", "192.168.0.104 ssh-rsa AAAArsablob", "AAAArsablob")
        , ("ecdsa-sha2-nistp256", "192.168.0.104 ecdsa-sha2-nistp256 AAAAecblob", "AAAAecblob")
        , ("ssh-ed25519", "192.168.0.104 ssh-ed25519 AAAAedblob", "AAAAedblob")
        ]

    it "chooses the same key type whichever order ssh-keyscan printed them" $ do
      let key kt blob = sampleInfo
            { hkiKeyType = kt
            , hkiKeyBlob = blob
            , hkiKeyLine = "192.168.0.104 " <> kt <> " " <> blob
            }
          ed = key "ssh-ed25519" "AAAAedblob"
          ec = key "ecdsa-sha2-nistp256" "AAAAecblob"
          rs = key "ssh-rsa" "AAAArsablob"
      fmap hkiKeyType (chooseHostKey [rs, ec, ed]) `shouldBe` Just "ssh-ed25519"
      fmap hkiKeyType (chooseHostKey [ed, rs, ec]) `shouldBe` Just "ssh-ed25519"
      fmap hkiKeyType (chooseHostKey [ec, ed, rs]) `shouldBe` Just "ssh-ed25519"
      fmap hkiKeyType (chooseHostKey [rs, ec]) `shouldBe` Just "ecdsa-sha2-nistp256"
      fmap hkiKeyType (chooseHostKey [rs]) `shouldBe` Just "ssh-rsa"
      chooseHostKey [] `shouldBe` Nothing

    it "renders the frozen four-line prompt exactly" $ do
      let info = sampleInfo { hkiMachine = Just (machine "mac-mini")
                            , hkiHost = "mac-mini.lan"
                            , hkiKeyType = "ssh-ed25519"
                            , hkiFingerprint = "SHA256:9xQ7fA" }
      buildAdoptionPrompt info `shouldBe` T.unlines
        [ "machine \"mac-mini\" is not yet known."
        , "  host: mac-mini.lan"
        , "  key:  ssh-ed25519 SHA256:9xQ7fA"
        , "Trust this key? [y/N]"
        ]

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------

sampleInfo :: HostKeyInfo
sampleInfo = HostKeyInfo
  { hkiMachine = Nothing
  , hkiHost = "zoe@192.168.0.104"
  , hkiKeyType = "ssh-ed25519"
  , hkiKeyLine = "192.168.0.104 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItestkeydata"
  , hkiKeyBlob = "AAAAC3NzaC1lZDI1NTE5AAAAItestkeydata"
  , hkiFingerprint = "SHA256:TestFingerprint1234"
  }

baseCfg :: HostKeyAdoptionConfig
baseCfg = HostKeyAdoptionConfig
  { hkcProbe = \_ -> pure (Right sampleInfo)
  , hkcPinLookup = \_ -> pure NoPins
  , hkcSelfKey = \_ -> pure False
  , hkcConfirm = \_ _ -> pure Rejected
  , hkcNotify = \_ _ -> pure ()
  }

runAdopt :: FilePath -> HostKeyAdoptionConfig -> IO AdoptionOutcome
runAdopt knownHosts cfg = do
  st <- newAdoptionState
  let hka = newHostKeyAdoption st (sid "s1") cfg
  hkaAdopt hka (sid "s1") (machine "alpha") (sshCfg knownHosts)

sid :: Text -> SessionId
sid = mkSystemSessionId

sshCfg :: FilePath -> SshConfig
sshCfg knownHosts = SshConfig
  { scHost       = either (error "fixture") id (mkSshHost "192.168.0.104")
  , scUser       = either (error "fixture") id (mkSshUser "zoe")
  , scPort       = 22
  , scKey   = MkNone
  , scKnownHosts = knownHosts
  , scWorkspace  = either (error "fixture") id (mkRemotePath "/Users/zoe/sandbox")
  }

machine :: Text -> MachineName
machine t = case mkMachineName t of
  Right n -> n
  Left e  -> error ("fixture: mkMachineName " <> T.unpack t <> ": " <> T.unpack e)
