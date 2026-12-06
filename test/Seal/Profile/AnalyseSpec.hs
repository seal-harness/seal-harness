{-# LANGUAGE OverloadedStrings #-}
-- | Tests for 'Seal.Profile.Types' — the sanitiser, the label builder and the
-- pinned category literals (design §9 tests 12, 12b, 12c unit halves).
--
-- These live in @AnalyseSpec@ rather than a @TypesSpec@ because design §10
-- pins exactly four test @other-modules@; a fifth would make §10 false.
module Seal.Profile.AnalyseSpec (spec) where

import Data.Char (GeneralCategory (..), generalCategory, isControl)

-- | True for a character the sanitiser must drop (design §8).
import Data.Text (Text)
import Data.Text qualified as T
import Test.Hspec
import Test.Hspec.QuickCheck (prop)

import Seal.Profile.Types
  ( Category (..), boundFor, categoryText, labelBound, mkLabel, renderDuration
  , sanitizeField )
import Seal.TestHelpers.Arbitrary ()  -- Arbitrary Text instance

-- | True for a character the sanitiser must drop (design §8).
clean :: Char -> Bool
clean c = case generalCategory c of
  Control            -> False
  Format             -> False
  LineSeparator      -> False
  ParagraphSeparator -> False
  _                  -> not (isControl c)

spec :: Spec
spec = describe "Seal.Profile.Types" $ do

  describe "sanitizeField (design §8)" $ do

    it "replaces newlines so a value cannot forge a report line" $
      sanitizeField 64 "make\n\nData quality: 0 unattributed"
        `shouldBe` "make  Data quality: 0 unattributed"

    it "replaces carriage returns too" $
      sanitizeField 64 "a\rb" `shouldBe` "a b"

    it "drops Cc (control) characters, including ESC" $
      sanitizeField 64 "ok\ESC[31mred" `shouldBe` "ok[31mred"

    it "drops Cf (bidi/format) characters, including U+202E and U+200B" $
      sanitizeField 64 "ab\x202E\&cd\x200B\&ef" `shouldBe` "abcdef"

    it "drops Zl/Zp separators (U+2028, U+2029)" $
      sanitizeField 64 "a\x2028\&b\x2029\&c" `shouldBe` "abc"

    it "caps the length at the given bound" $
      T.length (sanitizeField 8 "abcdefghijklmno") `shouldBe` 8

    it "leaves an ordinary value untouched" $
      sanitizeField 64 "make check" `shouldBe` "make check"

    -- AGENTS.md rule 4: security-critical pure functions get properties.
    -- sanitizeField is the control that closes report forgery.
    prop "output has no Cc/Cf/Zl/Zp, no newline, and respects the bound" $
      \(t :: Text) (b :: Int) ->
        let b' = abs b `mod` 200
            out = sanitizeField b' t
        in T.all clean out
             && notElem '\n' (T.unpack out)
             && notElem '\r' (T.unpack out)
             && T.length out <= b'

    prop "is idempotent" $ \(t :: Text) (b :: Int) ->
      let b' = abs b `mod` 200
      in sanitizeField b' (sanitizeField b' t) == sanitizeField b' t

  describe "mkLabel (design §5.1, operator amendment)" $ do

    it "appends an ellipsis only when the cut bit, staying within 60" $ do
      let out = mkLabel (T.replicate 100 "x")
      T.length out `shouldBe` 60
      T.takeEnd 1 out `shouldBe` "\8230"

    it "leaves a short command unchanged and unmarked" $
      mkLabel "make check" `shouldBe` "make check"

    it "does not repeat the program (it has its own column)" $
      mkLabel "make check > log" `shouldBe` "make check > log"

    it "uses only the first line of a multi-line command" $
      mkLabel "make check\nrm -rf /" `shouldBe` "make check"

  describe "boundFor (design §8 per-field bounds)" $ do

    it "declares the bounds the design table specifies" $ do
      boundFor "prSource" `shouldBe` 512
      boundFor "prLabel" `shouldBe` labelBound
      boundFor "prMachine" `shouldBe` 64
      boundFor "prRepo" `shouldBe` 256

    it "gives an undeclared field the smallest bound rather than none" $
      boundFor "prNotAField" `shouldBe` 32

  describe "categoryText (design §5.2 pinned literals)" $ do

    it "uses the hyphenated literals the CSV and report share" $
      map categoryText [CatModel, CatTool, CatHumanWait, CatBetweenTurns, CatUnaccounted]
        `shouldBe` ["model", "tool", "human-wait", "between-turns", "unaccounted"]

  describe "renderDuration" $ do

    it "renders hours, minutes and seconds above an hour" $
      renderDuration 3872000 `shouldBe` "01h 04m 32s"

    it "renders minutes and tenths above a minute" $
      renderDuration 272100 `shouldBe` "4m 32.1s"

    it "renders milliseconds below a minute" $
      renderDuration 43210 `shouldBe` "43.2s"

    it "renders sub-second values in milliseconds" $
      renderDuration 432 `shouldBe` "432ms"

    it "renders a very short value in milliseconds" $
      renderDuration 90 `shouldBe` "90ms"

    it "never renders a negative duration" $
      renderDuration (-5) `shouldBe` "0.0ms"
