{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.ContextWarningSpec (spec) where

import Data.Text qualified as T
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck

import Seal.Agent.ContextTruncation

occ :: Int -> Int -> Maybe ContextOccupancy
occ used window = Just (ContextOccupancy used window)

percentOf :: Int -> Int -> Int -> Maybe Int
percentOf threshold used window =
  fmap _contextWarning_percent (contextWarning threshold (occ used window))

spec :: Spec
spec = describe "contextWarning" $ do
  describe "the threshold decides" $ do
    it "is Nothing below the threshold" $
      percentOf 80 100000 200000 `shouldBe` Nothing
    it "warns exactly at the threshold" $
      percentOf 50 100000 200000 `shouldBe` Just 50
    it "warns above the threshold" $
      percentOf 80 170000 200000 `shouldBe` Just 85
    it "is Nothing for a threshold outside 1..100" $ do
      contextWarning 0 (occ 190000 200000) `shouldBe` Nothing
      contextWarning 101 (occ 190000 200000) `shouldBe` Nothing

  describe "no measurement, no warning" $ do
    it "is Nothing when no usage was reported" $
      contextWarning 1 Nothing `shouldBe` Nothing
    it "is Nothing for an unknown window" $ do
      contextWarning 1 (occ 500000 0) `shouldBe` Nothing
      contextWarning 1 (occ 500000 (-1)) `shouldBe` Nothing

  describe "rounds half up, like the web status bar" $ do
    -- These are the cases truncation got wrong: `div` would give 80 and 84.
    it "161000/200000 is 81, not 80" $ percentOf 1 161000 200000 `shouldBe` Just 81
    it "169000/200000 is 85, not 84" $ percentOf 1 169000 200000 `shouldBe` Just 85
    it "168200/200000 is 84" $ percentOf 1 168200 200000 `shouldBe` Just 84
    it "2000/3000 is 67" $ percentOf 1 2000 3000 `shouldBe` Just 67

  describe "clamps at 100" $ do
    it "a measurement above the window reads as 100" $
      percentOf 1 220000 200000 `shouldBe` Just 100
    it "exactly full reads as 100" $
      percentOf 1 200000 200000 `shouldBe` Just 100

  describe "renderContextWarning" $ do
    it "is the one sentence every surface shows" $
      fmap renderContextWarning (contextWarning 1 (occ 168200 200000))
        `shouldBe` Just
          "This session is at 84% of the model's context window (168.2k of 200k). \
          \Older messages may start being dropped. Start a new session when you can."
    it "has no markdown characters" $ do
      let t = maybe "" renderContextWarning (contextWarning 1 (occ 168200 200000))
      t `shouldSatisfy` (not . T.isInfixOf "*")
      t `shouldSatisfy` (not . T.isInfixOf "_")
      t `shouldSatisfy` (not . T.isInfixOf "`")
      t `shouldSatisfy` (not . T.isInfixOf "#")

  describe "compactCount" $ do
    it "shows no unit below 1000" $ compactCount 999 `shouldBe` "999"
    it "promotes to k, one decimal" $ do
      compactCount 1000 `shouldBe` "1k"
      compactCount 8200 `shouldBe` "8.2k"
      compactCount 200000 `shouldBe` "200k"
    it "promotes k to M when rounding reaches 1000" $
      compactCount 999960 `shouldBe` "1M"
    it "promotes through M and B" $ do
      compactCount 132005500 `shouldBe` "132M"
      compactCount 529323900 `shouldBe` "529.3M"
      compactCount 2500000000 `shouldBe` "2.5B"

  describe "properties" $ do
    prop "the percent is always in 0..100 and rendering never throws" $
      \(Positive used) (Positive window) ->
        let w = window `mod` 2000000 + 1
            u = used `mod` (2 * w + 1)
        in case contextWarning 1 (occ u w) of
             Nothing -> property True
             Just cw ->
               property (_contextWarning_percent cw >= 0
                         && _contextWarning_percent cw <= 100
                         && not (T.null (renderContextWarning cw)))
