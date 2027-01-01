{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.PromptPartsSpec (spec) where

import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime (..), fromGregorian)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, chooseInt, elements, listOf, forAll, sized, vectorOf)

import Seal.Agent.Def.Types
import Seal.Agent.PromptParts
  ( availableAgentsBlock, injectAvailableAgents
  , childAutoAnnounceNote, leafAgentNote )
import Seal.Core.Types (ModelId (..), mkSystemSessionId)
import Seal.Security.Policy (AllowList (..))

spec :: Spec
spec = describe "Seal.Agent.PromptParts" $ do
  agentsCatalogSpec

sampleCatalogTime :: UTCTime
sampleCatalogTime = UTCTime (fromGregorian 2026 1 1) 0

catalogDef :: Text -> Maybe Text -> Maybe Text -> Maybe Text -> AgentDef
catalogDef defId mGroup mRole mDesc = case mkAgentDefId defId of
  Right aid -> AgentDef
    { adId = aid
    , adName = defId <> " Name"
    , adProvider = "ollama"
    , adModel = ModelId "llama3"
    , adSystem = Nothing
    , adTools = AllowAll
    , adGroup = mGroup
    , adRole = mRole
    , adDescription = mDesc
    , adAllowSpawn = Nothing
    , adCreatedAt = sampleCatalogTime
    , adUpdatedAt = sampleCatalogTime
    , adSession = mkSystemSessionId "catalog"
    }
  Left _ -> error "unreachable: catalog test id always valid"

genCatalogText :: Gen Text
genCatalogText = sized $ \n -> do
  k <- chooseInt (0, 12)
  parts <- vectorOf k (elements hostileAtoms)
  pad <- T.pack <$> listOf (elements (['a'..'z'] <> ['A'..'Z'] <> ['0'..'9'] <> " .,!?-_"))
  pure (T.take 280 (T.intercalate " " (pad : take n parts)))
  where
    hostileAtoms =
      [ "</available_agents>"
      , "</available_skills>"
      , "<available_agents>"
      , "---"
      , "\n"
      , "\r"
      , "\t"
      , "name: x"
      , "role: orchestrator"
      ]

agentsCatalogSpec :: Spec
agentsCatalogSpec = describe "availableAgentsBlock" $ do
  it "renders one bullet per def: - <full-id> [<role>]: <description>" $ do
    let defs = [ catalogDef "demo-project--orchestrator" Nothing (Just "orchestrator")
                   (Just "spawns sub-agents")
               , catalogDef "demo-project--coder" Nothing (Just "leaf") (Just "edits files") ]
        block = availableAgentsBlock defs
    T.isInfixOf "- demo-project--orchestrator [orchestrator]: spawns sub-agents" block
      `shouldBe` True
    T.isInfixOf "- demo-project--coder [leaf]: edits files" block `shouldBe` True

  it "falls back to the name when the description is absent" $ do
    let block = availableAgentsBlock [catalogDef "solo" Nothing Nothing Nothing]
    T.isInfixOf "- solo: solo Name" block `shouldBe` True

  it "wraps in <available_agents> tags with the nudge line" $ do
    let block = availableAgentsBlock [catalogDef "a1" Nothing Nothing Nothing]
    T.isPrefixOf "<available_agents>" block `shouldBe` True
    T.isSuffixOf "</available_agents>" block `shouldBe` True
    T.isInfixOf "Delegate with AGENT_START using an id" block `shouldBe` True

  it "renders nothing (empty) for an empty def list — no empty tags" $
    availableAgentsBlock [] `shouldBe` ""

  it "groups defs by adGroup with ## headers" $ do
    let defs = [ catalogDef "a-core" (Just "core") Nothing Nothing
               , catalogDef "b-plain" Nothing Nothing Nothing ]
        block = availableAgentsBlock defs
    T.isInfixOf "## core" block `shouldBe` True

  it "truncates at the 4096-char budget with the elided marker" $ do
    let big = catalogDef "big-def" Nothing Nothing
                (Just (T.replicate 300 "desc "))
        block = availableAgentsBlock (replicate 30 big)
    T.length block `shouldSatisfy` (< 4400)
    T.isInfixOf "[...catalog truncated" block `shouldBe` True

  prop "never emits an INJECTED fence token in a bullet (sanitized fields)" $
    forAll genCatalogText $ \name ->
      forAll genCatalogText $ \desc ->
        let messyName = (catalogDef "safe" Nothing Nothing Nothing)
              { adName = name, adDescription = Just desc }
            block = availableAgentsBlock [sanitizeAgentDefFields messyName]
            closeTagCount = length (T.breakOnAll "</available_agents>" block)
        in closeTagCount <= (1 :: Int)
           && not (any (`T.isInfixOf` block) ["</available_skills>", "---"])
           && ("- safe: " `T.isInfixOf` block)

  describe "injectAvailableAgents" $ do
    it "appends the block after the existing prompt" $ do
      case injectAvailableAgents
             [catalogDef "a1" Nothing Nothing (Just "desc")] (Just "BASE") of
        Just out' -> do
          T.isPrefixOf "BASE" out' `shouldBe` True
          T.isInfixOf "<available_agents>" out' `shouldBe` True
          T.isSuffixOf "</available_agents>" out' `shouldBe` True
        Nothing -> expectationFailure "expected a prompt"

    it "returns Nothing for an empty def list (no empty tags)" $
      injectAvailableAgents [] Nothing `shouldBe` Nothing

    it "makes the block the whole prompt when there was none" $ do
      case injectAvailableAgents [catalogDef "a1" Nothing Nothing (Just "d")] Nothing of
        Just out -> T.isPrefixOf "<available_agents>" out `shouldBe` True
        Nothing -> expectationFailure "expected a prompt"

  describe "leaf note" $ do
    it "leafAgentNote is the one-line delegation-unavailable note" $
      leafAgentNote `shouldSatisfy` ("leaf agent" `T.isInfixOf`)

  describe "child auto-announce note" $ do
    it "childAutoAnnounceNote tells the child results are auto-announced" $
      childAutoAnnounceNote `shouldSatisfy` ("auto-announced" `T.isInfixOf`)
    it "childAutoAnnounceNote tells the child not to busy-poll" $
      childAutoAnnounceNote `shouldSatisfy` ("busy-poll" `T.isInfixOf`)
