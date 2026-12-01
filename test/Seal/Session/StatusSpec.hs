{-# LANGUAGE OverloadedStrings #-}
-- | Tests for the session parking status: the closed vocabulary, its exact
-- lowercase wire words, and the settable order the sidebar menu depends on.
--
-- Pure only — the filesystem behaviour lives in 'Seal.Session.StoreSpec'.
module Seal.Session.StatusSpec (spec) where

import Data.Text qualified as T
import Test.Hspec
import Test.QuickCheck

import Seal.TestHelpers.Arbitrary ()
import Seal.Session.Status
  ( SessionStatus (..)
  , parseSessionStatus
  , sessionStatusWire
  , settableStatuses
  )


spec :: Spec
spec = do
  describe "sessionStatusWire" $ do
    it "produces the exact wire vocabulary the requirements fix" $
      map sessionStatusWire [minBound .. maxBound]
        `shouldBe` [ "recent", "backlog", "icebox", "finished", "canceled"
                   , "archived" ]

    it "is lowercase-only (the vocabulary is exact, not case-folded)" $
      mapM_ (\s -> sessionStatusWire s `shouldSatisfy` T.all isLowerAscii)
            [minBound .. maxBound :: SessionStatus]

  describe "parseSessionStatus" $ do
    it "round-trips every constructor" $
      property $ \s ->
        parseSessionStatus (sessionStatusWire s) == Just s

    it "rejects the empty string" $
      parseSessionStatus "" `shouldBe` Nothing

    it "rejects capitalised variants (no case folding)" $
      mapM_ (\w -> parseSessionStatus w `shouldBe` Nothing)
        [ "Recent", "Backlog", "RECENT", "Icebox", "Finished", "Canceled"
        , "Archived" ]

    it "rejects trailing/leading whitespace" $
      mapM_ (\w -> parseSessionStatus w `shouldBe` Nothing)
        [ "backlog ", " backlog", " recent\t" ]

    it "rejects 'active' — it is derived from tab presence, never settable" $
      parseSessionStatus "active" `shouldBe` Nothing

    it "rejects unknown words" $
      mapM_ (\w -> parseSessionStatus w `shouldBe` Nothing)
        [ "done", "todo", "next", "someday", "backlog\n" ]

  describe "settableStatuses" $ do
    it "is the exact ordered list the menu renders" $
      settableStatuses `shouldBe`
        [ StRecent, StBacklog, StIcebox, StFinished, StCanceled, StArchived ]

    it "covers every constructor exactly once" $ do
      settableStatuses `shouldMatchList` [minBound .. maxBound]

    it "puts Recent first (the ordinary recent list is the first menu item)" $
      case settableStatuses of
        (StRecent : _) -> pure ()
        other          -> expectationFailure ("Recent is not first: " <> show other)

    it "puts Archived last (its section is last in the sidebar)" $
      case reverse settableStatuses of
        (StArchived : _) -> pure ()
        other            -> expectationFailure ("Archived is not last: " <> show other)

    it "agrees with parseSessionStatus for every entry" $
      mapM_ (\s -> parseSessionStatus (sessionStatusWire s) `shouldBe` Just s)
            settableStatuses

isLowerAscii :: Char -> Bool
isLowerAscii c = c `elem` ['a' .. 'z']
