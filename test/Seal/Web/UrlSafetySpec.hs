{-# LANGUAGE OverloadedStrings #-}
module Seal.Web.UrlSafetySpec (spec) where

import Data.Either (isLeft, isRight)
import Test.Hspec

import Seal.Web.UrlSafety (isSafeUrl, isAlwaysBlockedUrl, UrlSafetyError (..))

spec :: Spec
spec = describe "Seal.Web.UrlSafety" $ do

  describe "isSafeUrl (pure pre-checks)" $ do

    it "rejects a non-http scheme" $ do
      e <- isSafeUrl "ftp://example.com/file"
      e `shouldSatisfy` isLeftWith (\case UseInvalidScheme _ -> True; _ -> False)

    it "rejects a missing host" $ do
      e <- isSafeUrl "http:///path"
      e `shouldSatisfy` isLeftWith' UseNoHost

    it "blocks cloud metadata hostname metadata.google.internal" $ do
      e <- isSafeUrl "http://metadata.google.internal/computeMetadata/v1/"
      e `shouldSatisfy` isLeftWith' (UseBlockedHost "metadata.google.internal")

    it "blocks cloud metadata IP 169.254.169.254" $ do
      e <- isSafeUrl "http://169.254.169.254/latest/meta-data/"
      e `shouldSatisfy` isLeftWith' (UseBlockedIp "169.254.169.254")

    it "blocks AWS ECS task metadata IP 169.254.170.2" $ do
      e <- isSafeUrl "http://169.254.170.2/v2/metadata"
      e `shouldSatisfy` isLeftWith' (UseBlockedIp "169.254.170.2")

    it "blocks Alibaba Cloud metadata 100.100.100.200" $ do
      e <- isSafeUrl "http://100.100.100.200/latest/meta-data/"
      e `shouldSatisfy` isLeftWith' (UseBlockedIp "100.100.100.200")

    it "blocks loopback 127.0.0.1" $ do
      e <- isSafeUrl "http://127.0.0.1:8080/admin"
      e `shouldSatisfy` isLeftWith' (UseBlockedIp "127.0.0.1")

    it "blocks localhost (literal IP 127.0.0.1)" $ do
      e <- isSafeUrl "http://localhost:8080/admin"
      e `shouldSatisfy` isLeft

    it "blocks private 10.x.x.x" $ do
      e <- isSafeUrl "http://10.0.0.1/internal"
      e `shouldSatisfy` isLeftWith' (UseBlockedIp "10.0.0.1")

    it "blocks private 192.168.x.x" $ do
      e <- isSafeUrl "http://192.168.1.1/router"
      e `shouldSatisfy` isLeftWith' (UseBlockedIp "192.168.1.1")

    it "blocks private 172.16.x.x" $ do
      e <- isSafeUrl "http://172.16.0.1/internal"
      e `shouldSatisfy` isLeftWith' (UseBlockedIp "172.16.0.1")

    it "blocks CGNAT 100.64.x.x" $ do
      e <- isSafeUrl "http://100.64.0.1/vpn"
      e `shouldSatisfy` isLeftWith' (UseBlockedIp "100.64.0.1")

    it "blocks link-local 169.254.x.x (non-metadata)" $ do
      e <- isSafeUrl "http://169.254.1.1/test"
      e `shouldSatisfy` isLeftWith' (UseBlockedIp "169.254.1.1")

    it "blocks multicast 224.0.0.1" $ do
      e <- isSafeUrl "http://224.0.0.1/multicast"
      e `shouldSatisfy` isLeftWith' (UseBlockedIp "224.0.0.1")

    it "allows a public IP" $ do
      e <- isSafeUrl "http://93.184.216.34/"
      e `shouldSatisfy` isRight

    it "allows a public domain (passes pre-check; DNS may pass or fail)" $ do
      e <- isSafeUrl "https://example.com/page"
      e `shouldSatisfy` \case
        Left (UseDnsFailed _) -> True
        Left _                -> False
        Right _               -> True

    it "allows https URLs" $ do
      e <- isSafeUrl "https://example.com/page"
      e `shouldSatisfy` \case
        Left (UseInvalidScheme _) -> False
        _ -> True

  describe "isAlwaysBlockedUrl" $ do

    it "blocks metadata.google.internal" $
      isAlwaysBlockedUrl "http://metadata.google.internal/x" `shouldBe` True

    it "blocks 169.254.169.254" $
      isAlwaysBlockedUrl "http://169.254.169.254/x" `shouldBe` True

    it "does NOT block example.com" $
      isAlwaysBlockedUrl "https://example.com/x" `shouldBe` False

    it "blocks the bracketed IPv6 metadata literal [fd00:ec2::254]" $
      isAlwaysBlockedUrl "http://[fd00:ec2::254]/x" `shouldBe` True

    it "blocks a metadata IP carrying userinfo" $
      isAlwaysBlockedUrl "http://x@169.254.169.254/" `shouldBe` True

    it "blocks a metadata IP carrying a port" $
      isAlwaysBlockedUrl "http://169.254.169.254:80/" `shouldBe` True

  describe "isSafeUrl host parsing (D2.2)" $ do

    it "rejects a private IPv4 carrying userinfo as a blocked IP (not UseDnsFailed)" $ do
      e <- isSafeUrl "http://x@192.168.1.1/"
      e `shouldSatisfy` isLeftWith' (UseBlockedIp "192.168.1.1")

    it "rejects a bracketed IPv6 metadata literal as a blocked IP" $ do
      e <- isSafeUrl "http://[fd00:ec2::254]/x"
      e `shouldSatisfy` isLeftWith' (UseBlockedIp "fd00:ec2::254")

    -- Guard against over-blocking: the fix must not turn legitimate hosts
    -- into false positives.
    it "still allows 172.32.0.1 (outside 172.16/12)" $ do
      e <- isSafeUrl "http://172.32.0.1/page"
      e `shouldSatisfy` isRight

    it "still allows 100.128.0.1 (outside CGNAT)" $ do
      e <- isSafeUrl "http://100.128.0.1/page"
      e `shouldSatisfy` isRight

    it "still allows the public 93.184.216.34" $ do
      e <- isSafeUrl "http://93.184.216.34/"
      e `shouldSatisfy` isRight

    it "still allows a userinfo-carrying public host" $ do
      e <- isSafeUrl "http://user:pw@93.184.216.34/"
      e `shouldSatisfy` isRight

isLeftWith :: (UrlSafetyError -> Bool) -> Either UrlSafetyError a -> Bool
isLeftWith p (Left e) = p e
isLeftWith _ _ = False

isLeftWith' :: UrlSafetyError -> Either UrlSafetyError a -> Bool
isLeftWith' expected (Left e) = e == expected
isLeftWith' _ _ = False
