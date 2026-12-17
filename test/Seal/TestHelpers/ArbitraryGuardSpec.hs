{-# LANGUAGE OverloadedStrings #-}
-- | Guards on the @Arbitrary@ instances in
-- 'Seal.TestHelpers.Arbitrary' themselves.
--
-- These exist because of a measured pathologically slow test suite: the
-- 'Message' generator was built out of nested 'listOf' calls, and QuickCheck's
-- size parameter grows with the number of successful tests. Each level
-- multiplies, so by size 100 a generated @[Message]@ reached megabytes of
-- text. That made trivial properties — @appendMessages written new ===
-- written <> new@ — take ~6 s each and allocate tens of GB, and one module
-- became 27 % of the suite's total execution time.
--
-- See docs/test-suite-time-audit-2026-12-14.md. The properties below are
-- deliberately about the *generators*, so a future edit that reintroduces
-- unbounded nesting fails here with a clear message rather than silently
-- making the suite slow again.
module Seal.TestHelpers.ArbitraryGuardSpec (spec) where

import Control.Monad (unless)
import Data.Text qualified as T
import Test.Hspec
import Test.QuickCheck
import Test.QuickCheck.Gen (unGen)
import Test.QuickCheck.Random (mkQCGen)

import Seal.Providers.Class (ContentBlock (..), Message (..), Role (..))
import Seal.TestHelpers.Arbitrary ()

-- | The largest total text a single generated 'Message' may carry at the
-- largest size any generator can be run at.
--
-- The generator's own bounds give a theoretical maximum of roughly 8 content
-- blocks x 8 tool-result parts x 64 characters, plus JSON overhead, so ~4.5k.
-- This ceiling sits above that and far below the pathology it exists to catch:
-- before the bounds were added the same measure reached 325,106 characters at
-- size 100 (and averaged 7 MB at QuickCheck's real default sizing). The point
-- is to catch a return to kilobyte-to-megabyte territory, not to pin an exact
-- distribution.
maxMessageChars :: Int
maxMessageChars = 8000

-- | The size that actually matters. QuickCheck defaults to growing 0→100 over
-- a 100-case run; this is the top of that range.
maxGenSize :: Int
maxGenSize = 100

-- | Total characters in a message, counting structure (role, ids) as well as
-- text, so the measure cannot be gamed by moving text between fields.
messageChars :: Message -> Int
messageChars = length . show

-- | Draw @n@ values at a fixed size.
--
-- Sampled from a fixed seed rather than 'generate': these guards assert that
-- specific shapes are reachable, so a random draw that happens not to hit one
-- makes the suite flaky (the empty-string check failed ~4.6% of runs, since
-- @Text@ picks its length uniformly from 0-64 and 200 draws can all miss 0).
sampleAt :: Int -> Gen a -> IO [a]
sampleAt n g = pure (unGen (vectorOf n g) (mkQCGen 42) maxGenSize)

-- | Fail with a useful message unless the predicate holds.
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
      -- Text is the leaf that every composite generator is built from, so an
      -- unbounded Text alone makes 'Message' and 'ContentBlock' unbounded
      -- regardless of how they are written.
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
      -- Seal.Cron.TypesSpec's "slugify result is at most 32 chars" property
      -- only means something if the generator can produce an input longer
      -- than 32 characters.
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
      -- Guards against a constructor silently dropping out of the generator,
      -- which would quietly narrow every property written over 'Message'.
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

    -- Pre-existing gap, found while writing this guard: the generator has
    -- never produced these two, so no property over 'Message' has ever
    -- exercised thinking blocks or attachments. Left pending rather than
    -- silently asserted away, and rather than widening this change (it would
    -- change what existing properties see).
    it "generates CbThinking" $
      pendingWith "Arbitrary ContentBlock does not generate CbThinking (pre-existing)"

    it "generates CbAttachment" $
      pendingWith "Arbitrary ContentBlock does not generate CbAttachment (pre-existing)"
