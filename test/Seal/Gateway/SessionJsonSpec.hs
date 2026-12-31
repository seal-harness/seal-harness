{-# LANGUAGE OverloadedStrings #-}
-- | WU-3 — @autoSummary@ carries the session's own title.
--
-- The wire has always carried @autoSummary@ as @null@. This spec pins the two
-- obligations of that field: it is the session's own title when the session has
-- one, and it never displaces the person's @description@ — both are emitted and
-- the display cascade decides which wins.
module Seal.Gateway.SessionJsonSpec (spec) where

import Data.Aeson (Value (..))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Text (Text)
import Data.Time (UTCTime (..), fromGregorian)
import Test.Hspec

import Seal.Core.Types (mkSessionId)
import Seal.Gateway.SessionJson (SessionExtras (..), sessionInfoJson)
import Seal.Gateway.Transcript (SessionEntryFacts (..))
import Seal.Session.Mark (SessionMark (..))
import Seal.Session.Meta (SessionMeta (..))

spec :: Spec
spec = describe "sessionInfoJson autoSummary (WU-3)" $ do

  it "emits the session's own title as autoSummary" $
    stringField "autoSummary"
      (sessionInfoJson Nothing Nothing noFacts
        (SessionExtras MarkActive (Just "Flaky auth test in CI")) fixtureMeta)
      `shouldBe` Just "Flaky auth test in CI"

  it "emits null for autoSummary when the session has no own title" $
    let v = sessionInfoJson Nothing Nothing noFacts
              (SessionExtras MarkActive Nothing) fixtureMeta
    in KeyMap.lookup (Key.fromText "autoSummary") (sessionObject v)
         `shouldBe` Just Null

  it "emits both description and autoSummary when both are set" $ do
    let v = sessionInfoJson Nothing Nothing noFacts
              (SessionExtras MarkActive (Just "Theirs"))
              (fixtureMeta { smDescription = Just "Mine" })
    stringField "description" v `shouldBe` Just "Mine"
    stringField "autoSummary" v `shouldBe` Just "Theirs"

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

sessionObject :: Value -> KeyMap.KeyMap Value
sessionObject (Object o) = o
sessionObject _          = KeyMap.empty

-- | The string value at @key@, or 'Nothing' when absent or not a string.
stringField :: Text -> Value -> Maybe Text
stringField key v = case KeyMap.lookup (Key.fromText key) (sessionObject v) of
  Just (String t) -> Just t
  _               -> Nothing

fixtureMeta :: SessionMeta
fixtureMeta = SessionMeta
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
  , smMachine         = Nothing
  , smRepoBranch      = Nothing
  , smBranchedFrom    = Nothing, smAgentChosen = False, smModelChosen = False
  , smCreatedAt       = sampleTime
  , smLastActive      = sampleTime
  }

-- | A session with no entries yet.
noFacts :: SessionEntryFacts
noFacts = SessionEntryFacts
  { sefLastUserMessageAt = Nothing
  , sefTokensUsed = Nothing
  , sefLastEntryAt = Nothing
  , sefNewestEntry = Nothing
  , sefTokensTotal = Nothing
  , sefToolCalls = Nothing
  }

sampleTime :: UTCTime
sampleTime = UTCTime (fromGregorian 2026 1 1) 0
