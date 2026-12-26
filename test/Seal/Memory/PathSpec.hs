{-# LANGUAGE OverloadedStrings #-}
module Seal.Memory.PathSpec (spec) where

import Data.Either (isLeft)
import Data.Text (Text)
import Data.Text qualified as T
import Test.Hspec
import Test.QuickCheck

import Seal.Memory.Path
import Seal.TestHelpers.Arbitrary ()

spec :: Spec
spec = describe "Seal.Memory.Path" $ do
  describe "mkMemoryPath" $ do
    it "accepts a simple single-segment path" $ do
      mkMemoryPath "preferences" `shouldBe` Right (MemoryPath "preferences")

    it "accepts a multi-segment hierarchical path" $ do
      mkMemoryPath "projects/pureclaw/architecture"
        `shouldBe` Right (MemoryPath "projects/pureclaw/architecture")

    it "round-trips through memoryPathText" $
      property $ \case
        MemoryPath t -> mkMemoryPath t === Right (MemoryPath t)

    it "rejects an empty path" $
      mkMemoryPath "" `shouldSatisfy` isLeft

    it "rejects a path with .. segment" $
      mkMemoryPath "../etc" `shouldSatisfy` isLeft

    it "rejects a path with . segment" $
      mkMemoryPath "./foo" `shouldSatisfy` isLeft

    it "rejects a path with a leading-dot segment" $
      mkMemoryPath ".hidden" `shouldSatisfy` isLeft

    it "rejects an absolute path (leading slash)" $
      mkMemoryPath "/abs/path" `shouldSatisfy` isLeft

    it "rejects a path with a trailing slash" $
      mkMemoryPath "foo/" `shouldSatisfy` isLeft

    it "rejects a path with disallowed characters" $ do
      mkMemoryPath "foo bar" `shouldSatisfy` isLeft
      mkMemoryPath "foo:bar" `shouldSatisfy` isLeft

    it "rejects a path with double slashes" $
      mkMemoryPath "foo//bar" `shouldSatisfy` isLeft

  -- Issue #373: agents write paths ending in .md; the store appends the
  -- extension itself, so a single trailing .md is accepted and stripped.
  describe "mkMemoryPath .md suffix" $ do
    it "accepts and strips a single trailing .md" $ do
      mkMemoryPath "foo.md" `shouldBe` Right (MemoryPath "foo")
      mkMemoryPath "notes/bar.md" `shouldBe` Right (MemoryPath "notes/bar")

    it "leaves a bare (extension-less) path unchanged" $ do
      mkMemoryPath "foo" `shouldBe` Right (MemoryPath "foo")
      mkMemoryPath "notes/bar" `shouldBe` Right (MemoryPath "notes/bar")

    it "still rejects foo.tar.md — only the final .md is stripped" $ do
      mkMemoryPath "foo.tar.md" `shouldSatisfy` isLeft
      mkMemoryPath "notes/bar.v2.md" `shouldSatisfy` isLeft

    it "rejects a doubly-suffixed path (.md.md)" $
      mkMemoryPath "foo.md.md" `shouldSatisfy` isLeft

    it "rejects a bare .md (empty stem)" $
      mkMemoryPath ".md" `shouldSatisfy` isLeft

    it "explains the charset and the extension rule in the rejection" $
      case mkMemoryPath "foo bar.md" of
        Left err -> do
          T.isInfixOf "A-Z a-z 0-9 _ -" err `shouldBe` True
          T.isInfixOf ".md" err `shouldBe` True
        Right p -> expectationFailure ("expected a rejection, got " <> show p)

    it "property: a single .md suffix never changes an accepted path" $
      forAll genBarePath $ \p -> conjoin
        [ counterexample ("generated path: " <> show p) (isRight' (mkMemoryPath p))
        , mkMemoryPath (p <> ".md") === mkMemoryPath p
        ]

    it "property: an invalid bare path stays invalid with .md appended" $
      forAll genBarePath $ \p ->
        mkMemoryPath (p <> "!.md") `shouldSatisfy` isLeft

  describe "memoryPathSegments" $ do
    it "splits a path into segments" $ do
      memoryPathSegments <$> mkMemoryPath "a/b/c"
        `shouldBe` Right ["a", "b", "c"]

    it "returns a single-element list for a bare path" $ do
      memoryPathSegments <$> mkMemoryPath "simple"
        `shouldBe` Right ["simple"]

    it "returns the stripped segments for a .md-suffixed path" $ do
      memoryPathSegments <$> mkMemoryPath "a/b.md"
        `shouldBe` Right ["a", "b"]

-- | A valid segment character, mirrored here so the generators produce paths
-- that are valid by construction (independent of the implementation).
segmentCharGen :: Gen Char
segmentCharGen = elements (['A' .. 'Z'] <> ['a' .. 'z'] <> ['0' .. '9'] <> "_-")

genSegment :: Gen Text
genSegment = do
  n <- choose (1, 8)
  T.pack <$> vectorOf n segmentCharGen

-- | A non-empty, '/'-separated path of valid segments (no .md suffix).
genBarePath :: Gen Text
genBarePath = do
  n <- choose (1, 3)
  T.intercalate "/" <$> vectorOf n genSegment

isRight' :: Either a b -> Bool
isRight' (Right _) = True
isRight' (Left _)  = False
