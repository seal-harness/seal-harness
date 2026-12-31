{-# LANGUAGE OverloadedStrings #-}
module Seal.Cron.ProgramSpec (spec) where

import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Test.Hspec
import Test.QuickCheck

import Seal.Cron.Program
import Seal.Tools.Args (textBinArg)

spec :: Spec
spec = do
  describe "splitProgramArgs" $ do
    it "splits on runs of whitespace" $
      fmap (map textBinArg) (splitProgramArgs "  a   b\tc\n") `shouldBe` Right ["a", "b", "c"]

    it "returns no words for empty or whitespace-only input" $ do
      fmap (map textBinArg) (splitProgramArgs "") `shouldBe` Right []
      fmap (map textBinArg) (splitProgramArgs "   \t ") `shouldBe` Right []

    it "passes shell metacharacters through as literal words" $
      fmap (map textBinArg) (splitProgramArgs "a;b && $HOME * 'q' \"r\"")
        `shouldBe` Right ["a;b", "&&", "$HOME", "*", "'q'", "\"r\""]

    it "refuses a NUL byte in a word" $
      splitProgramArgs "ok a\0b" `shouldSatisfy` isLeft

    it "rejoining and re-splitting the words yields the same words" $
      property $ \(w :: [Word']) ->
        let ws = take 8 w
            joined = T.unwords (map unWord ws)
        in fmap (map textBinArg) (splitProgramArgs joined) == Right (map unWord ws)

  describe "isAllowedProgram" $ do
    it "accepts a path that is in the set" $
      isAllowedProgram (Set.fromList ["/usr/bin/printf"]) "/usr/bin/printf" `shouldBe` True

    it "refuses a path that is not in the set" $
      isAllowedProgram (Set.fromList ["/usr/bin/printf"]) "/usr/bin/true" `shouldBe` False

    it "an empty set refuses everything" $
      property $ \(p :: String) ->
        not (isAllowedProgram Set.empty (filter (/= '\0') p))

  describe "pathInside" $ do
    it "is true for the root itself and for anything under it" $ do
      pathInside "/h/.seal" "/h/.seal" `shouldBe` True
      pathInside "/h/.seal" "/h/.seal/keys" `shouldBe` True

    it "is false for a sibling whose name merely starts like the root" $
      pathInside "/h/.seal" "/h/.sealx" `shouldBe` False

    it "is false for an unrelated path" $
      pathInside "/h/.seal" "/h/other" `shouldBe` False

    it "does not silently normalise '..': the caller canonicalizes first" $
      pathInside "/h/.seal" "/h/x/../.seal/keys" `shouldBe` False

  describe "renderOutputPrefix" $ do
    it "keeps 3,999 code points with no cut" $ do
      let t = T.replicate 3999 "a"
      renderOutputPrefix t 3999 `shouldBe` (t, False)

    it "keeps 4,000 code points with no cut" $ do
      let t = T.replicate 4000 "a"
      renderOutputPrefix t 4000 `shouldBe` (t, False)

    it "cuts 4,001 code points to 4,000 and says so" $ do
      let t = T.replicate 4001 "a"
      let (kept, cut) = renderOutputPrefix t 4001
      T.length kept `shouldBe` 4000
      cut `shouldBe` True

    it "keeps at most 4,000 code points and reports the cut from the total" $
      property $ \(Positive (n :: Int)) ->
        let printedTotal = n `mod` 9000
            t = T.replicate printedTotal "a"
            (kept, cut) = renderOutputPrefix t printedTotal
        in T.length kept <= 4000 && cut == (printedTotal > 4000)

  describe "renderSessionPrompt" $ do
    it "starts with the lead-in and cannot start with '/'" $
      property $ \(AnyText s) ->
        let p = renderSessionPrompt s (T.length s) ""
        in not ("/" `T.isPrefixOf` p) && "The scheduled program printed:" `T.isPrefixOf` p

    it "never starts with '/' for outputs beginning '/', '#' or whitespace" $
      mapM_
        (\s -> ("/" `T.isPrefixOf` renderSessionPrompt s (T.length s) "") `shouldBe` False)
        ["/new", "# head", "   indented", "\n/new", "normal"]

    it "puts the cut line in only when the output was cut, with a grouped number" $ do
      let cut = renderSessionPrompt "printed" 12340 "msg"
      ("… cut off (12,340 characters in all)" `T.isInfixOf` cut) `shouldBe` True
      let whole = renderSessionPrompt "printed" 6 "msg"
      ("cut off" `T.isInfixOf` whole) `shouldBe` False
      ("printed" `T.isInfixOf` whole) `shouldBe` True
      ("msg" `T.isInfixOf` whole) `shouldBe` True

    it "omits the message when it is empty" $ do
      let p = renderSessionPrompt "printed" 7 ""
      ("printed" `T.isInfixOf` p) `shouldBe` True
      ("printed" `T.isSuffixOf` T.stripEnd p) `shouldBe` True

  describe "programFailureText" $ do
    it "renders a non-zero exit as the requirement's words" $
      programFailureText (PeExited 2) `shouldBe` "exited with status 2"

    it "renders a timeout with the seconds it was given" $
      programFailureText (PeTimedOut 120) `shouldBe` "stopped after 120 seconds"

  describe "programPathShape" $ do
    it "accepts a bare name, an absolute path, a ~/ path and a ./ path" $
      mapM_ (\p -> programPathShape p `shouldBe` Right ())
        ["check-mail", "/usr/bin/printf", "~/bin/check-mail", "./run.sh"]

    it "refuses empty, over-long, NUL, newline and other relative paths" $ do
      programPathShape "" `shouldSatisfy` isLeft
      programPathShape (T.replicate 256 "a") `shouldSatisfy` isLeft
      programPathShape "a\0b" `shouldSatisfy` isLeft
      programPathShape "a\nb" `shouldSatisfy` isLeft
      programPathShape "dir/tool" `shouldSatisfy` isLeft
      programPathShape "../tool" `shouldSatisfy` isLeft

-- | Any text at all (QuickCheck has no 'Arbitrary' for 'Text' here).
newtype AnyText = AnyText Text
  deriving stock (Show)

instance Arbitrary AnyText where
  arbitrary = AnyText . T.pack <$> arbitrary

-- | A QuickCheck-friendly wrapper for a whitespace-free word (no NUL, and it
-- must survive a split/rejoin round trip as one word).
newtype Word' = Word' Text
  deriving stock (Show)

unWord :: Word' -> Text
unWord (Word' t) = t

instance Arbitrary Word' where
  arbitrary = do
    n <- choose (1, 6)
    cs <- vectorOf n (elements ['a' .. 'f'])
    pure (Word' (T.pack cs))

isLeft :: Either a b -> Bool
isLeft (Left _) = True
isLeft (Right _) = False
