{-# LANGUAGE OverloadedStrings #-}
module Seal.Session.MetaSpec (spec) where

import Data.Aeson (decode, encode, object, (.=))
import Data.Either (fromRight)
import Data.Time (UTCTime (..), fromGregorian, secondsToDiffTime)
import Test.Hspec

import Seal.Agent.Def.Types (mkAgentDefId)
import Seal.Config.Machines (localMachineName, machineNameText)
import Seal.Core.Types (mkSessionId, sessionIdText)
import Seal.Session.Meta (SessionMeta (..))

sampleTime :: UTCTime
sampleTime = UTCTime (fromGregorian 2026 7 1) (secondsToDiffTime 43200)

sampleMeta :: SessionMeta
sampleMeta =
  let sid = fromRight (error "bad id") (mkSessionId "20260701-120000-042")
  in SessionMeta
       { smId = sid, smProvider = "anthropic", smModel = "claude-opus-4-8"
       , smChannel = "cli", smParent = Nothing, smAgent = Nothing, smSystemOverride = Nothing, smAgentName = Nothing
       , smDescription = Nothing
       , smSealFrontMatter = True
       , smRepoUrl = Nothing
       ,smMachine    = Nothing
       , smRepoBranch = Nothing
       , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
       , smCreatedAt = sampleTime, smLastActive = sampleTime }

spec :: Spec
spec = describe "Seal.Session.Meta" $ do
  it "round-trips through JSON" $
    decode (encode sampleMeta) `shouldBe` Just sampleMeta

  it "uses snake_case keys and preserves the id text" $ do
    let m2 = decode (encode sampleMeta)
    fmap (sessionIdText . smId) m2 `shouldBe` Just "20260701-120000-042"

  it "defaults channel to \"cli\" when absent" $ do
    let j = object
              [ "id" .= ("20260701-120000-042" :: String)
              , "provider" .= ("anthropic" :: String)
              , "model" .= ("claude-opus-4-8" :: String)
              , "created_at" .= sampleTime
              , "last_active" .= sampleTime ]
    fmap smChannel (decode (encode j)) `shouldBe` Just "cli"

  it "defaults agent to Nothing when absent (backwards-compat)" $ do
    let j = object
              [ "id" .= ("20260701-120000-042" :: String)
              , "provider" .= ("anthropic" :: String)
              , "model" .= ("claude-opus-4-8" :: String)
              , "created_at" .= sampleTime
              , "last_active" .= sampleTime ]
    fmap smAgent (decode (encode j)) `shouldBe` Just Nothing

  it "reads a session written without agent_chosen as one whose agent nobody chose" $ do
    let j = object
              [ "id" .= ("20260701-120000-042" :: String)
              , "provider" .= ("anthropic" :: String)
              , "model" .= ("claude-opus-4-8" :: String)
              , "created_at" .= sampleTime
              , "last_active" .= sampleTime ]
    fmap smAgentChosen (decode (encode j)) `shouldBe` Just False

  it "keeps a session recorded on local on local" $
    fmap (fmap machineNameText . smMachine) (decode (encode sampleMeta { smMachine = Just localMachineName }))
      `shouldBe` Just (Just "local")

  it "reads a session written without model_chosen as one whose model nobody chose" $ do
    let j = object
              [ "id" .= ("20260701-120000-042" :: String)
              , "provider" .= ("anthropic" :: String)
              , "model" .= ("claude-opus-4-8" :: String)
              , "created_at" .= sampleTime
              , "last_active" .= sampleTime ]
    fmap smModelChosen (decode (encode j)) `shouldBe` Just False

  it "keeps a chosen model's mark through JSON" $
    fmap smModelChosen (decode (encode sampleMeta { smModelChosen = True })) `shouldBe` Just True

  it "keeps a chosen agent's mark through JSON" $
    fmap smAgentChosen (decode (encode sampleMeta { smAgentChosen = True })) `shouldBe` Just True

  it "round-trips smAgent = Just aid" $ do
    let aid = fromRight (error "bad agent id") (mkAgentDefId "zoe")
        m = sampleMeta { smAgent = Just aid }
    fmap smAgent (decode (encode m)) `shouldBe` Just (Just aid)

  it "round-trips smSystemOverride = Just t" $ do
    let m = sampleMeta { smSystemOverride = Just "be concise" }
    fmap smSystemOverride (decode (encode m)) `shouldBe` Just (Just "be concise")

  it "defaults smSystemOverride to Nothing when absent (backwards-compat)" $ do
    let j = object
              [ "id" .= ("20260701-120000-042" :: String)
              , "provider" .= ("anthropic" :: String)
              , "model" .= ("claude-opus-4-8" :: String)
              , "created_at" .= sampleTime
              , "last_active" .= sampleTime ]
    fmap smSystemOverride (decode (encode j)) `shouldBe` Just Nothing

  it "round-trips smAgentName = Just t" $ do
    let m = sampleMeta { smAgentName = Just "zoe" }
    fmap smAgentName (decode (encode m)) `shouldBe` Just (Just "zoe")

  it "defaults smAgentName to Nothing when absent (backwards-compat)" $ do
    let j = object
              [ "id" .= ("20260701-120000-042" :: String)
              , "provider" .= ("anthropic" :: String)
              , "model" .= ("claude-opus-4-8" :: String)
              , "created_at" .= sampleTime
              , "last_active" .= sampleTime ]
    fmap smAgentName (decode (encode j)) `shouldBe` Just Nothing

  it "round-trips smDescription = Just t" $ do
    let m = sampleMeta { smDescription = Just "my tab name" }
    fmap smDescription (decode (encode m)) `shouldBe` Just (Just "my tab name")

  it "defaults smDescription to Nothing when absent (backwards-compat)" $ do
    let j = object
              [ "id" .= ("20260701-120000-042" :: String)
              , "provider" .= ("anthropic" :: String)
              , "model" .= ("claude-opus-4-8" :: String)
              , "created_at" .= sampleTime
              , "last_active" .= sampleTime ]
    fmap smDescription (decode (encode j)) `shouldBe` Just Nothing

  it "round-trips smRepoUrl = Just t" $ do
    let m = sampleMeta { smRepoUrl = Just "https://github.com/seal-harness/seal-harness.git" }
    fmap smRepoUrl (decode (encode m)) `shouldBe` Just (Just "https://github.com/seal-harness/seal-harness.git")

  it "defaults smRepoUrl to Nothing when absent (backwards-compat)" $ do
    let j = object
              [ "id" .= ("20260701-120000-042" :: String)
              , "provider" .= ("anthropic" :: String)
              , "model" .= ("claude-opus-4-8" :: String)
              , "created_at" .= sampleTime
              , "last_active" .= sampleTime ]
    fmap smRepoUrl (decode (encode j)) `shouldBe` Just Nothing

  it "round-trips smRepoBranch = Just t" $ do
    let m = sampleMeta { smRepoBranch = Just "release/1.2" }
    fmap smRepoBranch (decode (encode m)) `shouldBe` Just (Just "release/1.2")

  it "defaults smRepoBranch to Nothing when absent (backwards-compat)" $ do
    let j = object
              [ "id" .= ("20260701-120000-042" :: String)
              , "provider" .= ("anthropic" :: String)
              , "model" .= ("claude-opus-4-8" :: String)
              , "repo_url" .= ("https://github.com/seal-harness/seal-harness.git" :: String)
              , "created_at" .= sampleTime
              , "last_active" .= sampleTime ]
    fmap smRepoBranch (decode (encode j)) `shouldBe` Just Nothing

  it "keeps the session a fork came from, and reads an older file as no fork" $ do
    let parent = fromRight (error "bad id") (mkSessionId "20260630-090000-001")
        m = sampleMeta { smBranchedFrom = Just parent }
    fmap smBranchedFrom (decode (encode m)) `shouldBe` Just (Just parent)
    let j = object
              [ "id" .= ("20260701-120000-042" :: String)
              , "provider" .= ("anthropic" :: String)
              , "model" .= ("claude-opus-4-8" :: String)
              , "created_at" .= sampleTime
              , "last_active" .= sampleTime ]
    fmap smBranchedFrom (decode (encode j)) `shouldBe` Just Nothing

  it "round-trips smSealFrontMatter = False" $ do
    let m = sampleMeta { smSealFrontMatter = False }
    fmap smSealFrontMatter (decode (encode m)) `shouldBe` Just False

  it "defaults smSealFrontMatter to True when absent (backwards-compat)" $ do
    -- A session.json written before the toggle existed has no
    -- 'seal_front_matter' key — it must load with the front matter ON.
    let j = object
              [ "id" .= ("20260701-120000-042" :: String)
              , "provider" .= ("anthropic" :: String)
              , "model" .= ("claude-opus-4-8" :: String)
              , "created_at" .= sampleTime
              , "last_active" .= sampleTime ]
    fmap smSealFrontMatter (decode (encode j)) `shouldBe` Just True

  it "defaults smParent to Nothing when absent (backwards-compat)" $ do
    -- A session.json written before the parent link existed has no
    -- 'parent' key — it must load as a top-level session.
    let j = object
              [ "id" .= ("20260701-120000-042" :: String)
              , "provider" .= ("anthropic" :: String)
              , "model" .= ("claude-opus-4-8" :: String)
              , "created_at" .= sampleTime
              , "last_active" .= sampleTime ]
    fmap smParent (decode (encode j)) `shouldBe` Just Nothing

  it "round-trips smParent = Just sid" $ do
    let sid = fromRight (error "bad id") (mkSessionId "20260601-120000-009")
        m = sampleMeta { smParent = Just sid }
    fmap smParent (decode (encode m)) `shouldBe` Just (Just sid)
