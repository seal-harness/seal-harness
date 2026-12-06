{-# LANGUAGE OverloadedStrings #-}
module Seal.Session.StatusSpec (spec) where

import Data.List (sort)
import Data.Text qualified as T
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (elements, forAll)

import Seal.Session.Status
  ( SessionStatus (..), isParked, parseSessionStatus, sessionStatusWire
  , settableStatuses )

-- | Every constructor, enumerated through the derived 'Bounded'/'Enum'
-- instances rather than through 'settableStatuses' — so the round-trip
-- property stays an independent check that the vocabulary is complete.
allStatuses :: [SessionStatus]
allStatuses = [minBound .. maxBound]

spec :: Spec
spec = describe "Seal.Session.Status" $ do
  describe "the wire codec" $ do
    prop "round-trips every status through its wire word" $
      forAll (elements allStatuses) $ \s ->
        parseSessionStatus (sessionStatusWire s) == Just s

    it "writes exactly the four lowercase words the design names" $
      map sessionStatusWire allStatuses
        `shouldBe` ["active", "backlog", "done", "canceled"]

    it "rejects a word that is not lowercase (the codec is case-sensitive)" $ do
      parseSessionStatus "Backlog" `shouldBe` Nothing
      parseSessionStatus "BACKLOG" `shouldBe` Nothing

    it "rejects a leading space (there is no trimming of the front)" $
      parseSessionStatus " backlog" `shouldBe` Nothing

    it "rejects an unknown word and the empty string" $ do
      parseSessionStatus "icebox" `shouldBe` Nothing
      parseSessionStatus "" `shouldBe` Nothing

    it "rejects the writer's trailing newline on its own — stripping is the reader's job" $
      parseSessionStatus "backlog\n" `shouldBe` Nothing

    -- The writer/reader contract of design §1.4: the reader applies
    -- 'T.stripEnd' before 'parseSessionStatus'. Without that composition the
    -- word the writer writes would never read back, and the feature would be a
    -- silent no-op. 'readSessionStatus' pins the same tolerance through a real
    -- file in Seal.Session.StoreSpec.
    it "tolerates trailing whitespace once stripEnd has run (the reader's contract)" $ do
      parseSessionStatus (T.stripEnd "backlog\n") `shouldBe` Just StBacklog
      parseSessionStatus (T.stripEnd "done\n\n") `shouldBe` Just StDone
      parseSessionStatus (T.stripEnd "backlog ") `shouldBe` Just StBacklog

  describe "settableStatuses" $ do
    it "is the menu order the product decided, explicitly not a Bounded accident" $
      settableStatuses `shouldBe` [StActive, StBacklog, StDone, StCanceled]

    it "covers every constructor exactly once" $ do
      [ s | s <- allStatuses, length (filter (== s) settableStatuses) /= 1 ]
        `shouldBe` []
      sort settableStatuses `shouldBe` sort allStatuses

    it "includes StActive — hiding a row's own status is the frontend's job" $
      (StActive `elem` settableStatuses) `shouldBe` True

  describe "isParked" $
    it "is False only for active" $
      map isParked settableStatuses `shouldBe` [False, True, True, True]
