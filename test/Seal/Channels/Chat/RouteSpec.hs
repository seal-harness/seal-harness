{-# LANGUAGE OverloadedStrings #-}
-- | Tests for 'Seal.Channels.Chat.Route.route' — the pure Layer-1 routing
-- for chat channels. Mirrors the existing 'Seal.Routing.Route' test cases
-- to verify behavioral parity.
module Seal.Channels.Chat.RouteSpec (spec) where

import Control.Monad (when)
import Data.Text qualified as T
import Test.Hspec (Spec, describe, it, shouldBe)

import Seal.Channels.Chat.Route
  ( ChatRoute (..)
  , route
  , parseTabFocus
  )
import Seal.Gateway.Types.Tab (TabIndex, tabIndexFromText)

-- | Helper: make a 'TabIndex' from a char, crashing on invalid (test-only).
mkIdxC :: Char -> TabIndex
mkIdxC c = case tabIndexFromText (T.singleton c) of
  Right i -> i
  Left e  -> error ("test mkIdxC: " <> show e)

-- | Helper: make a 'TabIndex' from a digit 0-9 (test-only).
mkIdxD :: Int -> TabIndex
mkIdxD n = mkIdxC (toEnum (fromEnum '0' + n))

-- | Helper: make a 'TabIndex' from a tab id token (test-only).
mkIdxFrom :: T.Text -> TabIndex
mkIdxFrom t = case tabIndexFromText t of
  Right i -> i
  Left e  -> error ("test mkIdxFrom: " <> show e)

spec :: Spec
spec = do
  describe "route" $ do
    it "routes /0 to ChatFocus 0" $
      route "/0" `shouldBe` Right (ChatFocus (mkIdxD 0))

    it "routes /9 to ChatFocus 9" $
      route "/9" `shouldBe` Right (ChatFocus (mkIdxD 9))

    it "routes /a to ChatFocus 10" $
      route "/a" `shouldBe` Right (ChatFocus (mkIdxC 'a'))

    it "routes /z to ChatFocus 35" $
      route "/z" `shouldBe` Right (ChatFocus (mkIdxC 'z'))

    it "routes /36 to ChatFocus 36 (a two-char id with a digit)" $
      route "/36" `shouldBe` Right (ChatFocus (mkIdxFrom "36"))

    it "a two-letter word is never a tab id: /bg still routes as the bg command" $
      route "/bg" `shouldBe` Right (ChatBackground "")

    it "routes /0 payload to ChatInject 0 payload" $
      route "/0 hello world" `shouldBe` Right (ChatInject (mkIdxD 0) "hello world")

    it "routes /a payload to ChatInject 10 payload" $
      route "/a do something" `shouldBe` Right (ChatInject (mkIdxC 'a') "do something")

    it "routes /tab to ChatCurrentTab" $
      route "/tab" `shouldBe` Right ChatCurrentTab

    it "routes /new to ChatNewSession with empty args" $
      route "/new" `shouldBe` Right (ChatNewSession "")

    it "routes /new -p anthropic to ChatNewSession with args" $
      route "/new -p anthropic" `shouldBe` Right (ChatNewSession "-p anthropic")

    it "routes /last to ChatLast with empty args" $
      route "/last" `shouldBe` Right (ChatLast "")

    it "routes /last b to ChatLast \"b\"" $
      route "/last b" `shouldBe` Right (ChatLast "b")

    it "routes /last b 3 to ChatLast \"b 3\"" $
      route "/last b 3" `shouldBe` Right (ChatLast "b 3")

    it "routes /last b 2 junk to ChatLast verbatim (extra tokens ignored later)" $
      route "/last b 2 junk" `shouldBe` Right (ChatLast "b 2 junk")

    it "matches /last case-insensitively (command word only)" $
      route "/LAST b" `shouldBe` Right (ChatLast "b")

    it "does NOT treat /lasty as /last" $
      route "/lasty" `shouldBe` Right (ChatSlash "lasty")

    it "still routes /l to ChatFocus (no collision with /last)" $
      route "/l" `shouldBe` Right (ChatFocus (mkIdxC 'l'))

    it "routes /vault to ChatSlash" $
      route "/vault" `shouldBe` Right (ChatSlash "vault")

    it "routes /help to ChatSlash" $
      route "/help" `shouldBe` Right (ChatSlash "help")

    it "routes /tab focus 3 to ChatSlash (deferred)" $
      route "/tab focus 3" `shouldBe` Right (ChatSlash "tab focus 3")

    it "routes /tab list to ChatTabList (rendered client-side)" $
      route "/tab list" `shouldBe` Right ChatTabList

    it "matches /tab list case-insensitively" $
      route "/TAB LIST" `shouldBe` Right ChatTabList

    it "tolerates a trailing space on /tab list" $
      route "/tab list " `shouldBe` Right ChatTabList

    it "collapses internal whitespace in /tab list" $
      route "/tab  list" `shouldBe` Right ChatTabList

    it "does NOT match /tab list with a trailing argument" $
      route "/tab list extra" `shouldBe` Right (ChatSlash "tab list extra")

    it "does NOT match bare /tab with a trailing space (unchanged)" $
      route "/tab " `shouldBe` Right (ChatSlash "tab ")

    it "routes plain text to ChatPlain" $
      route "hello world" `shouldBe` Right (ChatPlain "hello world")

    it "routes empty string to ChatPlain empty" $
      route "" `shouldBe` Right (ChatPlain "")

    it "routes bare / to ChatPlain /" $
      route "/" `shouldBe` Right (ChatPlain "/")

    it "routes /0 followed by whitespace to ChatFocus (not Inject)" $
      route "/0 " `shouldBe` Right (ChatFocus (mkIdxD 0))

    it "routes /vault with args to ChatSlash with args" $
      route "/vault unlock" `shouldBe` Right (ChatSlash "vault unlock")

    it "does NOT route /vault as Inject v ault (no space after v)" $
      route "/vault" `shouldNotBe` Right (ChatInject (mkIdxC 'v') "ault")

  describe "route — /bg (background sessions)" $ do
    it "routes a bare /bg to ChatBackground with an empty prompt" $
      route "/bg" `shouldBe` Right (ChatBackground "")

    it "routes /bg with a prompt to ChatBackground" $
      route "/bg hi there" `shouldBe` Right (ChatBackground "hi there")

    it "routes /bg with a quoted prompt verbatim (quotes preserved)" $
      route "/bg \"quoted thing\"" `shouldBe` Right (ChatBackground "\"quoted thing\"")

    it "recognises /bg case-insensitively" $
      route "/BG x" `shouldBe` Right (ChatBackground "x")

    it "keeps the text after the first space verbatim" $
      route "/bg  extra" `shouldBe` Right (ChatBackground " extra")

    it "does NOT route /bgx (the first word must be exactly bg)" $
      route "/bgx" `shouldBe` Right (ChatSlash "bgx")

    it "still routes /b as a tab focus (the /bg case does not shadow it)" $
      route "/b" `shouldBe` Right (ChatFocus (mkIdxC 'b'))

  describe "parseTabFocus" $ do
    it "parses /tab focus 3" $
      parseTabFocus "/tab focus 3" `shouldBe` Just (mkIdxD 3)

    it "parses /tab focus a (case-insensitive)" $
      parseTabFocus "/TAB FOCUS A" `shouldBe` Just (mkIdxC 'a')

    it "returns Nothing for /tab list" $
      parseTabFocus "/tab list" `shouldBe` Nothing

    it "returns Nothing for plain text" $
      parseTabFocus "hello" `shouldBe` Nothing

    it "returns Nothing for /3 (not /tab focus)" $
      parseTabFocus "/3" `shouldBe` Nothing

-- | A helper that asserts a value is NOT equal to another.
shouldNotBe :: (Show a, Eq a) => a -> a -> IO ()
shouldNotBe actual unexpected =
  when (actual == unexpected) $
    fail ("expected NOT " <> show unexpected <> " but got " <> show actual)
