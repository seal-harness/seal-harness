{-# LANGUAGE OverloadedStrings #-}
module Seal.Handles.TabSpec (spec) where

import Data.Char (isDigit)
import Data.Either (isLeft, isRight)
import Data.Text qualified as T
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck

import Seal.Handles.Tab

mk :: Int -> TabIndex
mk n = case mkTabIndex n of
  Right i -> i
  Left _  -> error ("mkTabIndex " <> show n <> " unexpectedly failed")

spec :: Spec
spec = describe "Seal.Handles.Tab" $ do
  describe "mkTabIndex" $ do
    it "accepts 0" $ mkTabIndex 0 `shouldSatisfy` isRight
    it "accepts 35" $ mkTabIndex 35 `shouldSatisfy` isRight
    it "accepts 36 (first two-char id)" $ mkTabIndex 36 `shouldSatisfy` isRight
    it "accepts maxTabIndex" $ mkTabIndex maxTabIndex `shouldSatisfy` isRight
    it "rejects maxTabIndex + 1" $ mkTabIndex (maxTabIndex + 1) `shouldSatisfy` isLeft
    it "rejects -1" $ mkTabIndex (-1) `shouldSatisfy` isLeft

  describe "tabIndexToText / tabIndexFromText" $ do
    it "0 -> \"0\"" $ tabIndexToText (mk 0) `shouldBe` "0"
    it "9 -> \"9\"" $ tabIndexToText (mk 9) `shouldBe` "9"
    it "10 -> \"a\"" $ tabIndexToText (mk 10) `shouldBe` "a"
    it "35 -> \"z\"" $ tabIndexToText (mk 35) `shouldBe` "z"
    it "36 -> \"00\" (first two-char id)" $ tabIndexToText (mk 36) `shouldBe` "00"
    it "37 -> \"01\"" $ tabIndexToText (mk 37) `shouldBe` "01"
    it "71 -> \"0z\"" $ tabIndexToText (mk 71) `shouldBe` "0z"
    it "72 -> \"10\"" $ tabIndexToText (mk 72) `shouldBe` "10"
    it "395 -> \"9z\"" $ tabIndexToText (mk 395) `shouldBe` "9z"
    it "396 -> \"a0\"" $ tabIndexToText (mk 396) `shouldBe` "a0"
    it "maxTabIndex -> \"z9\"" $ tabIndexToText (mk maxTabIndex) `shouldBe` "z9"
    it "fromText \"0\" -> Right 0" $ tabIndexFromText "0" `shouldBe` Right (mk 0)
    it "fromText \"Z\" (case-insensitive) -> Right 35" $ tabIndexFromText "Z" `shouldBe` Right (mk 35)
    it "fromText \"14\" -> Right (36 + 1*36 + 4)" $ tabIndexFromText "14" `shouldBe` Right (mk (36 + 40))
    it "fromText \"36\" -> Right (36 + 3*36 + 6)" $ tabIndexFromText "36" `shouldBe` Right (mk (36 + 114))
    it "fromText \"A0\" (case-insensitive) -> Right 396" $ tabIndexFromText "A0" `shouldBe` Right (mk 396)
    it "fromText \"!\" -> Left" $ tabIndexFromText "!" `shouldSatisfy` isLeft
    it "rejects a two-letter word (never a tab id)" $
      tabIndexFromText "bg" `shouldSatisfy` isLeft
    it "rejects a three-char token" $ tabIndexFromText "1a0" `shouldSatisfy` isLeft
    it "rejects an empty token" $ tabIndexFromText "" `shouldSatisfy` isLeft
    it "tolerates surrounding whitespace" $ tabIndexFromText " 1a\n" `shouldBe` Right (mk 82)
    prop "round-trips for every index" $ \n ->
      n >= 0 && n <= maxTabIndex ==>
        tabIndexFromText (tabIndexToText (mk n)) === Right (mk n)
    prop "a two-char id always contains a digit" $
      forAll (choose (maxTabIndex `div` 2 + 1, maxTabIndex)) $ \n ->
        T.any isDigit (tabIndexToText (mk n))
    prop "a two-letter word is never a tab id" $
      forAll (elements ['a'..'z']) $ \c1 ->
        forAll (elements ['a'..'z']) $ \c2 ->
          tabIndexFromText (T.pack [c1, c2]) `shouldSatisfy` isLeft

  describe "TabKind" $ do
    it "has six constructors" $
      [minBound .. maxBound :: TabKind]
        `shouldBe` [KindAi, KindProvider, KindHarness, KindShell, KindSsh, KindTmux]