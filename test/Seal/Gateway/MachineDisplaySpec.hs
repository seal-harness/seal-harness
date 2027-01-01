{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.MachineDisplaySpec (spec) where

import Data.Aeson (Value (..))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Time (UTCTime (..), fromGregorian)
import Data.Text (Text)
import Data.Text qualified as T
import Test.Hspec
import Control.Monad (forM_)

import Seal.Config.Machines (MachineName, machineNameText, mkMachineName)
import Seal.Core.Types (mkSessionId)
import Seal.Session.Mark (SessionMark (..), markWire)
import Seal.Gateway.SessionJson (SessionExtras (..), sessionInfoJson)
import Seal.Gateway.Transcript (SessionEntryFacts (..))
import Seal.Session.Meta (SessionMeta (..))

spec :: Spec
spec = describe "WU-11 machine display surfaces" $ do

  describe "sessionInfoJson (T-STR-12)" $ do

    it "emits the recorded machine" $
      machineField (sessionInfoJson Nothing Nothing noFacts (SessionExtras MarkActive Nothing) (meta (Just alpha)))
        `shouldBe` Just (machineNameText alpha)

    it "never emits null — a legacy session reports a machine, not a blank" $ do
      case machineField (sessionInfoJson Nothing Nothing noFacts (SessionExtras MarkActive Nothing) (meta Nothing)) of
        Nothing -> expectationFailure "machine field absent"
        Just t  -> T.null t `shouldBe` False

    it "agrees with the raw record, so the two surfaces cannot drift" $
      machineField (sessionInfoJson Nothing Nothing noFacts (SessionExtras MarkActive Nothing) (meta (Just alpha)))
        `shouldBe` (machineNameText <$> smMachine (meta (Just alpha)))

    it "an unrecorded session uses the resolved fallback, not a hardcoded local" $ do
      machineField (sessionInfoJson (Just alpha) Nothing noFacts (SessionExtras MarkActive Nothing) (meta Nothing))
        `shouldBe` Just (machineNameText alpha)

    it "an unrecorded session reports `local` only when no fallback is known" $ do
      machineField (sessionInfoJson Nothing Nothing noFacts (SessionExtras MarkActive Nothing) (meta Nothing))
        `shouldBe` Just "local"

  describe "the mark field" $ do
    it "carries each of the four words" $
      forM_ [MarkActive, MarkOnHold, MarkDone, MarkAbandoned] $ \m ->
        markField (sessionInfoJson Nothing Nothing noFacts (SessionExtras m Nothing) (meta Nothing))
          `shouldBe` Just (markWire m)

    it "is never null and never a blank" $
      markField (sessionInfoJson Nothing Nothing noFacts (SessionExtras MarkActive Nothing) (meta Nothing))
        `shouldBe` Just "active"

markField :: Value -> Maybe Text
markField (Object o) = case KeyMap.lookup (Key.fromText "mark") o of
  Just (String t) -> Just t
  _               -> Nothing
markField _ = Nothing

machineField :: Value -> Maybe Text
machineField (Object o) = case KeyMap.lookup (Key.fromText "machine") o of
  Just (String t) -> Just t
  _               -> Nothing
machineField _ = Nothing

meta :: Maybe MachineName -> SessionMeta
meta mM = SessionMeta
  { smId              = either (error "fixture id") id
                          (mkSessionId "20260101-000000-001")
  , smProvider        = "anthropic"
  , smModel           = "claude-sonnet-4"
  , smChannel         = "web"
  , smParent          = Nothing
  , smAgent           = Nothing
  , smSystemOverride  = Nothing
  , smAgentName       = Nothing
  , smDescription     = Nothing
  , smSealFrontMatter = True
  , smRepoUrl         = Nothing
  , smMachine         = mM
  , smRepoBranch      = Nothing
  , smBranchedFrom    = Nothing, smAgentChosen = False, smModelChosen = False
  , smCreatedAt       = sampleTime
  , smLastActive      = sampleTime
  }

noFacts :: SessionEntryFacts
noFacts = SessionEntryFacts
  { sefLastUserMessageAt = Nothing
  , sefTokensUsed = Nothing
  , sefLastEntryAt = Nothing
  , sefNewestEntry = Nothing
  , sefTokensTotal = Nothing
  , sefToolCalls = Nothing
  }

-- | A fixed timestamp: the display assertions do not depend on time.
sampleTime :: UTCTime
sampleTime = UTCTime (fromGregorian 2026 1 1) 0

alpha :: MachineName
alpha = case mkMachineName "alpha" of
  Right n -> n
  Left e  -> error ("fixture: " <> T.unpack e)
