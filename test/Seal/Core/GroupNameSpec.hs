{-# LANGUAGE OverloadedStrings #-}
module Seal.Core.GroupNameSpec (spec) where

import Data.Aeson (Value (..), object, (.=))
import Data.Either (isLeft, isRight)
import Data.Maybe (isJust, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck

import Seal.Core.GroupName

spec :: Spec
spec = describe "Seal.Core.GroupName" $ do
  describe "checkGroupName" $ do
    it "accepts plain names" $
      mapM_ (\g -> checkGroupName g `shouldBe` Right ())
        ["core", "ops", "core-1", "g---roup", "my_tools", "A9", "x"]

    it "accepts a name of exactly the maximum length" $
      checkGroupName (T.replicate maxGroupNameLength "a") `shouldBe` Right ()

    it "refuses names that are not plain" $
      mapM_ (\g -> (g, isLeft (checkGroupName g)) `shouldBe` (g, True))
        [ "", "   ", ".", "..", "../x", "../../x", "/abs", "/", "a/b"
        , "a\\b", "\\x", ".hidden", "a.b", "a b", "tab\there", "-x"
        , "x\n", "caf\233", T.replicate (maxGroupNameLength + 1) "a"
        ]

    it "names the rule in the refusal" $
      case checkGroupName "../x" of
        Left msg -> msg `shouldSatisfy` T.isInfixOf "letters, digits"
        Right () -> expectationFailure "expected a refusal"

    prop "accepts exactly the names drawn from letters, digits, - and _ (no leading -)" $
      forAll genPlainName $ \g -> checkGroupName g === Right ()

    prop "refuses any name holding a character outside the allowed set" $
      forAll genPlainName $ \g -> forAll (elements "./\\ :~\0") $ \c ->
        forAll (choose (0, T.length g)) $ \i ->
          let (a, b) = T.splitAt i g in isLeft (checkGroupName (a <> T.singleton c <> b))

  describe "groupFieldProblem" $ do
    it "is Nothing when the group is absent, empty, or not a string" $ do
      groupFieldProblem (object []) `shouldSatisfy` isNothing
      groupFieldProblem (object ["group" .= ("" :: Text)]) `shouldSatisfy` isNothing
      groupFieldProblem (object ["group" .= ("  " :: Text)]) `shouldSatisfy` isNothing
      groupFieldProblem (object ["group" .= Null]) `shouldSatisfy` isNothing
      groupFieldProblem (String "x") `shouldSatisfy` isNothing

    it "is Nothing for a plain name, surrounding spaces stripped" $ do
      groupFieldProblem (object ["group" .= ("core" :: Text)]) `shouldSatisfy` isNothing
      groupFieldProblem (object ["group" .= (" core " :: Text)]) `shouldSatisfy` isNothing

    it "describes a group that is not a plain name" $
      mapM_ (\g -> groupFieldProblem (object ["group" .= (g :: Text)]) `shouldSatisfy` isJust)
        ["..", "../up", "a/b", "/abs", ".hidden", "a\\b"]

  describe "isPlainGroupName" $
    it "agrees with checkGroupName" $
      mapM_ (\g -> isPlainGroupName g `shouldBe` isRight (checkGroupName g))
        ["core", "..", "a/b", "", "x_y-z"]

-- | Plain names: 1..12 characters from the allowed set, not starting with @-@.
genPlainName :: Gen Text
genPlainName = do
  n <- choose (0, 11)
  first <- elements (letters <> digits <> "_")
  rest <- vectorOf n (elements (letters <> digits <> "_-"))
  pure (T.pack (first : rest))
  where
    letters = ['a' .. 'z'] <> ['A' .. 'Z']
    digits = ['0' .. '9']
