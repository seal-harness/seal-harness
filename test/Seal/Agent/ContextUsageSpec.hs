{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.ContextUsageSpec (spec) where

import Data.Aeson (object)
import Data.Text (Text)
import Data.Text qualified as T
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck

import Seal.Agent.ContextUsage
import Seal.Attachment (AttachmentKind (..), AttachmentRef (..), ImageSize (..), mkUploadName)
import Seal.Core.Types (OpName (..))
import Seal.Providers.Class

-- | Generate a message with a text content block of the given size.
mkTextMsg :: Role -> Text -> Message
mkTextMsg role text = Message role [CbText text]

-- | Arbitrary non-empty text for QuickCheck.
newtype NonEmptyText = NonEmptyText Text deriving stock (Eq, Show)

instance Arbitrary NonEmptyText where
  arbitrary = NonEmptyText . T.pack <$> listOf1 (elements "abcdefghij ")

unknownCost :: TokenCost
unknownCost = TokenCost ImageCostUnknown True

anthropicCost :: TokenCost
anthropicCost = TokenCost ImageCostAnthropic True

spec :: Spec
spec = do
  describe "Seal.Agent.ContextUsage" $ do

    describe "estimateTokenCount" $ do
      it "returns >= 0 for empty messages and no system prompt" $
        estimateTokenCount unknownCost Nothing [] [] `shouldSatisfy` (>= 0)

      it "returns >= 0 for empty messages with empty system" $
        estimateTokenCount unknownCost (Just "") [] [] `shouldSatisfy` (>= 0)

      it "estimates tokens for system prompt only (chars/4)" $ do
        let sys = T.replicate 400 "x"  -- 400 chars → ~100 tokens
        estimateTokenCount unknownCost (Just sys) [] [] `shouldSatisfy` (> 80)

      it "estimates tokens for messages" $ do
        let msgs = [mkTextMsg User (T.replicate 400 "a")]  -- 400 chars → ~100 tokens
        estimateTokenCount unknownCost Nothing msgs [] `shouldSatisfy` (> 80)

      it "estimates tokens for tool definitions" $ do
        let tools = [ToolDefinition (OpName "SOME_OP") (T.replicate 400 "d") (object [])]
        estimateTokenCount unknownCost Nothing [] tools `shouldSatisfy` (> 80)

      it "scales with message count" $ do
        let small = [mkTextMsg User "hello"]
            large = replicate 100 (mkTextMsg User "hello")
            s = estimateTokenCount unknownCost Nothing small []
            l = estimateTokenCount unknownCost Nothing large []
        l `shouldSatisfy` (> s)

      prop "always returns non-negative" $ \(NonEmptyText t) ->
        estimateTokenCount unknownCost (Just t) [mkTextMsg User t] [] >= 0

    describe "thinking on the wire" $ do
      it "does not count CbThinking when the provider drops it" $ do
        let m = Message Assistant [CbThinking (T.replicate 400 "x")]
            dropped = TokenCost ImageCostUnknown False
        estimateTokenCount dropped Nothing [m] [] `shouldBe` 0
        estimateTokenCount unknownCost Nothing [m] [] `shouldBe` 100

      it "counts every other block unchanged when thinking is dropped" $ do
        let m = Message Assistant [CbThinking (T.replicate 400 "x"), CbText (T.replicate 400 "a")]
            dropped = TokenCost ImageCostUnknown False
        estimateTokenCount dropped Nothing [m] []
          `shouldBe` estimateTokenCount unknownCost Nothing [Message Assistant [CbText (T.replicate 400 "a")]] []

      it "maps provider labels case-insensitively" $ do
        thinkingOnWireFor "anthropic" `shouldBe` True
        thinkingOnWireFor "Anthropic" `shouldBe` True
        thinkingOnWireFor "ollama" `shouldBe` True
        thinkingOnWireFor "ollama-cloud" `shouldBe` False
        thinkingOnWireFor "OpenRouter" `shouldBe` False
        thinkingOnWireFor "openai" `shouldBe` False
        thinkingOnWireFor "openai-compatible" `shouldBe` False
        thinkingOnWireFor "my-instance" `shouldBe` True

      it "builds a TokenCost from the label and model" $ do
        _tokenCost_thinking (tokenCostFor "ollama-cloud" "gpt-4o") `shouldBe` False
        _tokenCost_image (tokenCostFor "anthropic" "claude-opus-4-8")
          `shouldBe` ImageCostAnthropic

    describe "imageTokenEstimate" $ do
      it "keeps the old fixed cost for an image of unknown size" $
        imageTokenEstimate ImageCostAnthropic Nothing `shouldBe` legacyImageTokens
      it "counts an Anthropic image by its pixels, capped" $ do
        imageTokenEstimate ImageCostAnthropic (Just (ImageSize 200 200)) `shouldBe` 54
        imageTokenEstimate ImageCostAnthropic (Just (ImageSize 1000 1000)) `shouldBe` 1334
        imageTokenEstimate ImageCostAnthropic (Just (ImageSize 4000 3000)) `shouldBe` 1600
      it "counts an OpenAI image by 512-pixel tiles after scaling" $ do
        imageTokenEstimate ImageCostOpenAI (Just (ImageSize 1024 1024)) `shouldBe` 765
        imageTokenEstimate ImageCostOpenAI (Just (ImageSize 2048 4096)) `shouldBe` 1105
        imageTokenEstimate ImageCostOpenAI (Just (ImageSize 100 100)) `shouldBe` 255
      it "takes the larger estimate for an unknown model" $
        imageTokenEstimate ImageCostUnknown (Just (ImageSize 1000 1000)) `shouldBe` 1334
      prop "is positive and never above the larger known estimate" $ \(Positive w) (Positive h) ->
        let sz = Just (ImageSize (min 8000 w) (min 8000 h))
            u = imageTokenEstimate ImageCostUnknown sz
        in u > 0 && u >= imageTokenEstimate ImageCostAnthropic sz && u >= imageTokenEstimate ImageCostOpenAI sz

    describe "imageCostModelFor" $
      it "picks the cost model from the provider and model" $ do
        imageCostModelFor "anthropic" "claude-opus-4-8" `shouldBe` ImageCostAnthropic
        imageCostModelFor "openrouter" "anthropic/claude-sonnet-4" `shouldBe` ImageCostAnthropic
        imageCostModelFor "openrouter" "openai/gpt-4o" `shouldBe` ImageCostOpenAI
        imageCostModelFor "openrouter" "openai/o4-mini" `shouldBe` ImageCostOpenAI
        imageCostModelFor "ollama" "llava" `shouldBe` ImageCostUnknown

    describe "estimateTokenCount with images" $
      it "counts a sized image by its estimate and an old one at the fixed cost" $ do
        let ref = AttachmentRef "att_1" "cat.png"
              (either (error . T.unpack) id (mkUploadName "abc-cat.png")) KindImage "image/png" 3 "abc"
            withImage px = [Message User [CbAttachment (ref px) (ImageData (Just "PNG"))]]
        estimateTokenCount anthropicCost Nothing (withImage (Just (ImageSize 200 200))) [] `shouldBe` 54
        estimateTokenCount anthropicCost Nothing (withImage Nothing) [] `shouldBe` legacyImageTokens
