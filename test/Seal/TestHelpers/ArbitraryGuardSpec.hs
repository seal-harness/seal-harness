{-# LANGUAGE OverloadedStrings #-}
module Seal.TestHelpers.ArbitraryGuardSpec (spec) where

import Control.Monad (unless)
import Data.Text qualified as T
import Test.Hspec
import Test.QuickCheck
import Test.QuickCheck.Gen (unGen)
import Test.QuickCheck.Random (mkQCGen)

import Seal.Providers.Class (ContentBlock (..), Message (..), Role (..))
import Seal.TestHelpers.Arbitrary ()

maxMessageChars :: Int
maxMessageChars = 8000

maxGenSize :: Int
maxGenSize = 100

messageChars :: Message -> Int
messageChars = length . show

sampleAt :: Int -> Gen a -> IO [a]
sampleAt n g = pure (unGen (vectorOf n g) (mkQCGen 42) maxGenSize)

expectThat :: String -> Int -> (Int -> Bool) -> Expectation
expectThat what n p =
  unless (p n) $ expectationFailure (what <> ": " <> show n)

spec :: Spec
spec = describe "Seal.TestHelpers.Arbitrary" $ do

  describe "Message generator is bounded at QuickCheck's maximum size" $ do

    it "a generated Message stays small" $ do
      msgs <- sampleAt 50 (arbitrary :: Gen Message)
      let biggest = maximum (map messageChars msgs)
      expectThat "largest generated Message (chars)" biggest (<= maxMessageChars)

    it "a generated ContentBlock stays small" $ do
      blocks <- sampleAt 50 (arbitrary :: Gen ContentBlock)
      let biggest = maximum (map (length . show) blocks)
      expectThat "largest generated ContentBlock (chars)" biggest (<= maxMessageChars)

    it "a generated Text stays small enough to keep composition bounded" $ do
      texts <- sampleAt 50 (arbitrary :: Gen T.Text)
      let biggest = maximum (map T.length texts)
      expectThat "largest generated Text (chars)" biggest (<= 256)

  describe "Text generator still has the variety the specs rely on" $ do
    -- The bound must not flatten the generator: these are the shapes that
    -- existing properties depend on being able to reach.

    it "produces the empty string" $ do
      texts <- sampleAt 200 (arbitrary :: Gen T.Text)
      T.empty `elem` texts `shouldBe` True

    it "produces multi-character strings" $ do
      texts <- sampleAt 200 (arbitrary :: Gen T.Text)
      any ((> 8) . T.length) texts `shouldBe` True

    it "can exceed slugify's 32-character truncation point" $ do
      texts <- sampleAt 200 (arbitrary :: Gen T.Text)
      any ((> 32) . T.length) texts `shouldBe` True

  describe "Message generator still reaches the shapes the specs rely on" $ do

    it "generates both roles" $ do
      msgs <- sampleAt 100 (arbitrary :: Gen Message)
      let roles = map msgRole msgs
      User `elem` roles `shouldBe` True
      Assistant `elem` roles `shouldBe` True

    it "generates a message with no content blocks" $ do
      msgs <- sampleAt 200 (arbitrary :: Gen Message)
      any (null . msgContent) msgs `shouldBe` True

    it "generates multi-block messages" $ do
      msgs <- sampleAt 200 (arbitrary :: Gen Message)
      any ((> 1) . length . msgContent) msgs `shouldBe` True

    it "generates the ContentBlock constructors the generator claims to" $ do
      blocks <- sampleAt 300 (arbitrary :: Gen ContentBlock)
      let isText CbText{} = True
          isText _ = False
          isToolUse CbToolUse{} = True
          isToolUse _ = False
          isToolResult CbToolResult{} = True
          isToolResult _ = False
      any isText blocks `shouldBe` True
      any isToolUse blocks `shouldBe` True
      any isToolResult blocks `shouldBe` True

    it "generates CbThinking" $
      pendingWith "Arbitrary ContentBlock does not generate CbThinking (pre-existing)"

    it "generates CbAttachment" $
      pendingWith "Arbitrary ContentBlock does not generate CbAttachment (pre-existing)"
