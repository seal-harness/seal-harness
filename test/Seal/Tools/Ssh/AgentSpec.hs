{-# LANGUAGE OverloadedStrings #-}
-- | Tests for 'Seal.Tools.Ssh.Agent' — the SSH-agent capability seam.
--
-- The FD-leak regression test (#88): 'mkRealSshAgentHandle' must build its
-- 'CreateProcess' records with @close_fds = True@ so ssh-agent does NOT
-- inherit seal's TCP sockets (the WS stream port) + transcript file
-- handles. Without this, a crashed seal leaves ssh-agent holding the
-- gateway's ports hostage (the root cause of the original
-- "Address already in use" bug).
module Seal.Tools.Ssh.AgentSpec (spec) where

import Data.ByteString qualified as BS
import Data.ByteString.Base64 qualified as B64
import Test.Hspec

import Seal.Tools.Ssh.Agent

spec :: Spec
spec = describe "Seal.Tools.Ssh.Agent" $ do
  describe "mkRealSshAgentHandle (FD-leak regression — #88)" $ do
    it "ssh-agent CreateProcess has close_fds = True" $
      agentCreateProcessCloseFds `shouldBe` True

    it "ssh-add CreateProcess has close_fds = True" $
      addKeyCreateProcessCloseFds `shouldBe` True

    it "ssh-agent -k CreateProcess has close_fds = True" $
      killCreateProcessCloseFds `shouldBe` True

  describe "keyFileAlgorithm (pure, no subprocess)" $ do
    it "reads an unencrypted ed25519 key" $
      keyFileAlgorithm (opensshKey "ssh-ed25519" "none" "none" "")
        `shouldBe` Just "ssh-ed25519"

    it "reads an on-disk PEM-armored OpenSSH key" $
      keyFileAlgorithm (armor (opensshKey "ssh-ed25519" "none" "none" ""))
        `shouldBe` Just "ssh-ed25519"

    it "reads an encrypted ed25519 key without a passphrase" $
      keyFileAlgorithm (opensshKey "ssh-ed25519" "aes256-ctr" "bcrypt" "SALT")
        `shouldBe` Just "ssh-ed25519"

    it "reads ecdsa-sha2-nistp384" $
      keyFileAlgorithm (opensshKey "ecdsa-sha2-nistp384" "none" "none" "")
        `shouldBe` Just "ecdsa-sha2-nistp384"

    it "reads ecdsa-sha2-nistp256" $
      keyFileAlgorithm (opensshKey "ecdsa-sha2-nistp256" "none" "none" "")
        `shouldBe` Just "ecdsa-sha2-nistp256"

    it "returns Nothing for a legacy PEM RSA key" $
      keyFileAlgorithm "-----BEGIN RSA PRIVATE KEY-----\nAAAA\n-----END RSA PRIVATE KEY-----\n"
        `shouldBe` Nothing

    it "returns Nothing for junk" $
      keyFileAlgorithm "this is not a key" `shouldBe` Nothing

    it "returns Nothing for a truncated key" $
      keyFileAlgorithm (BS.take 10 (opensshKey "ssh-ed25519" "none" "none" ""))
        `shouldBe` Nothing

    it "returns Nothing for empty input" $
      keyFileAlgorithm BS.empty `shouldBe` Nothing
  where
    u32 :: Int -> BS.ByteString
    u32 n = BS.pack
      [ fromIntegral (n `div` 16777216)
      , fromIntegral ((n `div` 65536) `mod` 256)
      , fromIntegral ((n `div` 256) `mod` 256)
      , fromIntegral (n `mod` 256)
      ]
    str :: BS.ByteString -> BS.ByteString
    str s = u32 (BS.length s) <> s
    armor raw =
      "-----BEGIN OPENSSH PRIVATE KEY-----\n"
        <> B64.encode raw
        <> "\n-----END OPENSSH PRIVATE KEY-----\n"
    opensshKey alg cipher kdf kdfopt =
      "openssh-key-v1\0"
        <> str cipher <> str kdf <> str kdfopt
        <> u32 1
        <> str (str alg <> str "KEYDATA")
