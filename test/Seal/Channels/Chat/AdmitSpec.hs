{-# LANGUAGE OverloadedStrings #-}
-- | Tests for 'Seal.Channels.Chat.Admit' — the inbound admission policy.
--
-- The policy is the single decision point for both live chat channels, so it
-- is a pure function and is tested here directly. The adapters' own specs
-- assert the wiring: that the decision runs before the reply-target write.
module Seal.Channels.Chat.AdmitSpec (spec) where

import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Test.Hspec (Spec, describe, it, shouldBe, shouldSatisfy)
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Arbitrary (..), counterexample, elements, listOf, (===), (==>))

import Seal.Channels.Chat.Admit
  ( Admission (..), admission, describeRejection )
import Seal.Gateway.Types.AllowList (AllowList (..))
import Seal.Gateway.Types.MessageSource (UserId, mkUserId)

uid :: Text -> UserId
uid t = case mkUserId t of Right u -> u; Left _ -> error ("bad uid: " <> T.unpack t)

alice, bob :: UserId
alice = uid "111"
bob   = uid "999"

-- | A 'UserId' that is valid by construction, for the properties.
--
-- A bare 'UserId' has no 'Arbitrary' instance, and one derived over the
-- underlying 'Text' would happily produce a string 'mkUserId' rejects — not a
-- value the policy can ever be called with. The generator draws from the
-- accepted charset and appends a discriminator, so distinct samples really are
-- distinct (the "outside the allow-list" property needs two unequal ids).
newtype AnyUid = AnyUid { unAnyUid :: UserId }
  deriving stock (Show)

instance Arbitrary AnyUid where
  arbitrary = do
    n <- (fromIntegral :: Integer -> Int) <$> arbitrary
    letters <- listOf (elements ['a' .. 'z'])
    -- All characters come from 'mkUserId'\'s accepted set, so every sample is
    -- a legal sender identity, and the numeric discriminator keeps samples
    -- distinct.
    pure (AnyUid (uid (T.pack (take 12 letters <> show n))))
  shrink _ = []

spec :: Spec
spec = do
  describe "admission" $ do
    it "admits anyone when allow_from is absent (AllowAll)" $ do
      admission AllowAll Nothing `shouldBe` Admitted
      admission AllowAll (Just bob) `shouldBe` Admitted

    it "admits a sender on the allow-list" $
      admission (AllowOnly (Set.singleton alice)) (Just alice) `shouldBe` Admitted

    it "rejects a sender not on the allow-list" $
      admission (AllowOnly (Set.singleton alice)) (Just bob) `shouldBe` RejectedNotAllowed

    it "rejects an unidentifiable sender, failing closed" $ do
      -- An unidentifiable sender is not an allow-listed sender.
      admission (AllowOnly (Set.singleton alice)) Nothing `shouldBe` RejectedNoIdentity

    -- The properties assert the policy against the set-membership semantics
    -- of 'isAllowed', for arbitrary identities — no generator gymnastics
    -- needed, because 'admission' consumes an already-built 'UserId'.
    prop "AllowAll admits every sender, identifiable or not" $ \(AnyUid u) ->
      admission AllowAll (Just u) === Admitted

    prop "a member of the allow-list is always admitted" $ \(AnyUid u) ->
      counterexample (show u) $
        admission (AllowOnly (Set.singleton u)) (Just u) === Admitted

    prop "a sender outside the allow-list is never admitted" $ \(AnyUid allowed) (AnyUid other) ->
      allowed /= other ==>
        counterexample (show (allowed, other)) $
          admission (AllowOnly (Set.singleton allowed)) (Just other)
            === RejectedNotAllowed

    prop "a non-empty allow-list never admits an unidentifiable sender" $ \(AnyUid u) ->
      admission (AllowOnly (Set.singleton u)) Nothing === RejectedNoIdentity

  describe "describeRejection" $ do
    it "says nothing when the message was admitted" $
      describeRejection "telegram" (Just bob) Admitted `shouldBe` Nothing

    it "names the channel and the rejected sender" $ do
      let msg = fromMaybe "" (describeRejection "telegram" (Just bob) RejectedNotAllowed)
      msg `shouldSatisfy` T.isInfixOf "telegram"
      msg `shouldSatisfy` T.isInfixOf "999"

    it "distinguishes a missing identity from a disallowed one" $ do
      let noId  = fromMaybe "" (describeRejection "signal" Nothing RejectedNoIdentity)
          notOn = fromMaybe "" (describeRejection "signal" (Just bob) RejectedNotAllowed)
      noId `shouldSatisfy` T.isInfixOf "no sender identity"
      notOn `shouldSatisfy` T.isInfixOf "not on allow_from"
      (noId == notOn) `shouldBe` False

    it "never contains a message body, because it is never given one" $ do
      -- Structural guarantee: the only inputs are the channel, the identity
      -- and the reason, so no body can leak into the log.
      let msg = fromMaybe "" (describeRejection "telegram" (Just bob) RejectedNotAllowed)
      msg `shouldSatisfy` (not . T.isInfixOf "let me in")
