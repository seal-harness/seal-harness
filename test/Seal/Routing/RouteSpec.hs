{-# LANGUAGE OverloadedStrings #-}
module Seal.Routing.RouteSpec (spec) where

import Data.Text qualified as T
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck

import Seal.Handles.Tab
import Seal.Routing.Route
import Seal.TestHelpers.Arbitrary ()  -- Arbitrary Text

mk :: Int -> TabIndex
mk n = case mkTabIndex n of
  Right i -> i
  Left _  -> error ("mkTabIndex " <> show n <> " failed")

spec :: Spec
spec = describe "Seal.Routing.Route" $ do
  describe "terse /N grammar" $ do
    it "/0 -> Focus 0" $ route "/0" `shouldBe` Right (Focus (mk 0))
    it "/z -> Focus 35" $ route "/z" `shouldBe` Right (Focus (mk 35))
    it "/1 -> Focus 1" $ route "/1" `shouldBe` Right (Focus (mk 1))
    it "/1 hello -> Inject 1 hello" $ route "/1 hello" `shouldBe` Right (Inject (mk 1) "hello")
    it "/a payload -> Inject 10 payload" $ route "/a payload" `shouldBe` Right (Inject (mk 10) "payload")
    it "/0  -> Focus 0 (trailing space ignored)" $ route "/0 " `shouldBe` Right (Focus (mk 0))
    it "/1  multiple   spaces -> Inject 1 (preserved)" $
      route "/1  multiple   spaces" `shouldBe` Right (Inject (mk 1) " multiple   spaces")

  describe "/tab commands (bare = CurrentTab; subcommands deferred to the registry)" $ do
    it "/tab -> CurrentTab" $ route "/tab" `shouldBe` Right CurrentTab
    it "/tab list -> SlashCommand tab list" $
      route "/tab list" `shouldBe` Right (SlashCommand "tab list")
    it "/tab close 0 -> SlashCommand tab close 0" $
      route "/tab close 0" `shouldBe` Right (SlashCommand "tab close 0")

  describe "other /commands" $ do
    it "/help -> SlashCommand help" $ route "/help" `shouldBe` Right (SlashCommand "help")
    it "/ping -> SlashCommand ping" $ route "/ping" `shouldBe` Right (SlashCommand "ping")
    it "/vault setup -> SlashCommand vault (with args)" $
      route "/vault setup" `shouldBe` Right (SlashCommand "vault setup")

  describe "/new (carries args)" $ do
    it "/new -> NewSession with empty args" $
      route "/new" `shouldBe` Right (NewSession "")
    it "/new anything -> NewSession carrying args" $
      route "/new anything" `shouldBe` Right (NewSession "anything")
    it "/new -p anthropic -> NewSession carrying flags" $
      route "/new -p anthropic" `shouldBe` Right (NewSession "-p anthropic")
    it "/newbot -> SlashCommand (not NewSession; /new must be alone or space-delimited)" $
      route "/newbot" `shouldBe` Right (SlashCommand "newbot")

  describe "plain text" $ do
    it "hello -> Plain hello" $ route "hello" `shouldBe` Right (Plain "hello")
    it "empty -> Plain empty" $ route "" `shouldBe` Right (Plain "")
    it "text with slashes inside -> Plain" $
      route "a/b/c" `shouldBe` Right (Plain "a/b/c")

  describe "multi-char disambiguation" $ do
    it "/vault -> SlashCommand vault (not Inject, no space after v)" $
      route "/vault" `shouldBe` Right (SlashCommand "vault")
    it "/vault setup -> SlashCommand vault setup" $
      route "/vault setup" `shouldBe` Right (SlashCommand "vault setup")
    it "/36 -> Focus 150 (two digits IS a tab id: 36 + 3*36 + 6)" $
      route "/36" `shouldBe` Right (Focus (mk 150))
    it "/bg -> SlashCommand bg (a two-letter word is never a tab id)" $
      route "/bg" `shouldBe` Right (SlashCommand "bg")
    it "/bg hello -> SlashCommand bg hello" $
      route "/bg hello" `shouldBe` Right (SlashCommand "bg hello")
    it "/1a hello -> Inject 82 hello (36 + 1*36 + 10)" $
      route "/1a hello" `shouldBe` Right (Inject (mk 82) "hello")
    it "/zz -> SlashCommand zz (two letters, not a tab id)" $
      route "/zz" `shouldBe` Right (SlashCommand "zz")
    it "/36x -> SlashCommand 36x (not a tab id)" $
      route "/36x" `shouldBe` Right (SlashCommand "36x")
    it "/! -> SlashCommand !" $
      route "/!" `shouldBe` Right (SlashCommand "!")
    it "/tabx -> SlashCommand tabx (tab prefix but not a whole word)" $
      route "/tabx" `shouldBe` Right (SlashCommand "tabx")

  describe "QuickCheck" $ do
    prop "/N for valid N never routes to Plain or SlashCommand" $
      forAll (elements ['0'..'9']) $ \c ->
        case route (T.singleton '/' <> T.singleton c) of
          Right (Focus _) -> True
          _               -> False
    prop "/N payload for valid N always routes to Inject" $
      forAll (elements (['0'..'9'] ++ ['a'..'j'])) $ \c ->
        forAll (arbitrary `suchThat` (\t -> not (T.null t) && not (T.null (T.strip t)))) $ \payload ->
          case route (T.singleton '/' <> T.singleton c <> " " <> payload) of
            Right (Inject _ _) -> True
            _                  -> False
    prop "plain text (no leading /) always routes to Plain" $
      \t -> not (T.isPrefixOf "/" t) ==> route t === Right (Plain t)
