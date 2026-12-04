{-# LANGUAGE OverloadedStrings #-}
module Seal.Security.ScrubSpec (spec) where

import Data.Aeson qualified as A
import Data.Text (Text)
import Data.Text qualified as T
import Test.Hspec
import Test.QuickCheck

import Seal.Security.Scrub

-- | A secret value as a vault might hold one: 8 to 40 letters and digits.
genSecret :: Gen Text
genSecret = do
  n <- chooseInt (8, 40)
  T.pack <$> vectorOf n (elements (['a' .. 'z'] <> ['A' .. 'Z'] <> ['0' .. '9']))

-- | Ordinary error text around the secret: printable ASCII, bounded.
genFiller :: Int -> Gen Text
genFiller maxLen = do
  n <- chooseInt (0, maxLen)
  T.pack <$> vectorOf n (elements (" :=\"{}/.,-_\n" <> ['a' .. 'z'] <> ['0' .. '9']))

scrubbed :: Maybe [Text] -> Text -> Text
scrubbed known = scrubbedText . scrubDetail known

spec :: Spec
spec = describe "Seal.Security.Scrub" $ do
  describe "known secret values" $ do
    it "replaces a known value wherever it sits" $ property $
      forAll genSecret $ \secret -> forAll (genFiller 200) $ \pre ->
        forAll (genFiller 200) $ \post ->
          not (secret `T.isInfixOf` scrubbed (Just [secret]) (pre <> secret <> post))

    it "removes a known value even when it straddles the length cap" $ property $
      forAll genSecret $ \secret -> forAll (chooseInt (1, 39)) $ \k ->
        let pad = T.replicate (detailCap - k) "."
            post = T.replicate 60 "t"
            out = scrubbed (Just [secret]) (pad <> secret <> post)
            rest = T.dropWhile (== '.') out
        in case T.stripSuffix "\n(cut)" rest of
             Just r -> r `T.isPrefixOf` ("[redacted]" <> post)
             Nothing -> False

    it "removes a known value that repeats past a very long text's cut" $ property $
      forAll genSecret $ \secret ->
        let out = scrubbed (Just [secret]) (T.replicate 3000 (secret <> " "))
        in T.all (`elem` (" \n(cut)" :: String)) (T.replace "[redacted]" "" out)

    it "never returns more than the cap" $ property $
      forAll (listOf genSecret) $ \secrets -> forAll (genFiller 9000) $ \t ->
        T.length (scrubbed (Just secrets) t) <= detailCap
          && T.length (scrubbed Nothing t) <= detailCap

    it "is idempotent" $ property $
      forAll (listOf genSecret) $ \secrets -> forAll (genFiller 6000) $ \t ->
        let first = scrubbed (Just secrets) t
        in scrubbed (Just secrets) first == first
             && scrubbed Nothing (scrubbed Nothing t) == scrubbed Nothing t

    it "ignores values too short to tell from ordinary text" $
      scrubbed (Just ["ab", ""]) "about a bad tab" `shouldBe` "about a bad tab"

  describe "token patterns" $ do
    it "hides an Authorization header's value" $
      scrubbed (Just []) "sent Authorization: Bearer abc.def-123\nnext line"
        `shouldBe` "sent Authorization: [redacted]\nnext line"
    it "hides a bearer token" $
      scrubbed (Just []) "token was bearer eyJhbGciOi.x_y z"
        `shouldBe` "token was bearer [redacted] z"
    it "hides api_key=, api-key: and JSON key values" $ do
      scrubbed (Just []) "GET /v1?api_key=abc123&model=x"
        `shouldBe` "GET /v1?api_key=[redacted]&model=x"
      scrubbed (Just []) "x-api-key: zzz999 rest"
        `shouldBe` "x-api-key: [redacted] rest"
      scrubbed (Just []) "{\"api_key\": \"s3cr3t value\", \"model\": \"m\"}"
        `shouldBe` "{\"api_key\": \"[redacted]\", \"model\": \"m\"}"
      scrubbed (Just []) "password=hunter2 ok"
        `shouldBe` "password=[redacted] ok"
    it "hides sk- style keys" $ do
      scrubbed (Just []) "Incorrect API key provided: sk-proj-AbCdEf123456. See docs"
        `shouldBe` "Incorrect API key provided: [redacted]. See docs"
      scrubbed (Just []) "key ghp_abcdefghijklmnop1234 used"
        `shouldBe` "key [redacted] used"
    it "keeps words that merely contain sk-" $
      scrubbed (Just []) "a risk-free task-runner" `shouldBe` "a risk-free task-runner"
    it "hides credentials in a URL" $ do
      scrubbed (Just []) "could not reach https://user:pa55@example.com/v1"
        `shouldBe` "could not reach https://[redacted]@example.com/v1"
      scrubbed (Just []) "git https://tok3n@github.com/x"
        `shouldBe` "git https://[redacted]@github.com/x"
    it "leaves a plain URL alone" $
      scrubbed (Just []) "see https://example.com/a@b" `shouldBe` "see https://example.com/a@b"
    it "keeps the provider's message readable" $
      scrubbed (Just []) "the provider returned HTTP 400: {\"error\":{\"message\":\"Unrecognized request argument supplied: stream_options\"}}"
        `shouldBe` "the provider returned HTTP 400: {\"error\":{\"message\":\"Unrecognized request argument supplied: stream_options\"}}"

  describe "the length cap" $ do
    it "cuts a long text and says so" $ do
      let out = scrubbed (Just []) (T.replicate 5000 "a")
      T.length out `shouldSatisfy` (<= detailCap)
      out `shouldSatisfy` T.isSuffixOf "(cut)"
    it "does not leave half a marker at the cut" $ do
      let out = scrubbed (Just ["SECRETVALUE1"]) (T.replicate (detailCap - 9) "a" <> "SECRETVALUE1 more text here")
      out `shouldSatisfy` (not . T.isInfixOf "[reda\n")

  describe "when the vault's values are not known" $ do
    it "removes patterns and says values could not be removed" $ do
      let out = scrubbed Nothing "Bearer abcdef1234 failed"
      out `shouldSatisfy` T.isPrefixOf "Bearer [redacted] failed"
      out `shouldSatisfy` T.isInfixOf "could not read the vault"

  describe "JSON" $ do
    it "round-trips" $ do
      let d = scrubDetail (Just ["SECRETVALUE1"]) "HTTP 400: SECRETVALUE1 unknown field"
      A.decode (A.encode d) `shouldBe` Just d
    it "cleans patterns again when read back" $
      fmap scrubbedText (A.decode "\"Bearer abcdef123456\"")
        `shouldBe` Just ("Bearer [redacted]" :: Text)
