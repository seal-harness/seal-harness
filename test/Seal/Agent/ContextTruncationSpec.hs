{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.ContextTruncationSpec (spec) where

import Data.Aeson (object)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import System.FilePath ((</>))
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck

import Seal.Agent.ContextTruncation
import Seal.Agent.Loop (defaultMaxTokens)
import Seal.Attachment (AttachmentKind (..), AttachmentRef (..), ImageSize (..), mkUploadName)
import Seal.Core.Types (OpName (..), ToolCallId (..))
import Seal.Providers.Class
import Seal.Providers.ContextWindow (modelContextWindow)
import Seal.TestHelpers.SourceTree qualified as SourceTree

-- | Generate a message with a text content block of the given size.
mkTextMsg :: Role -> Text -> Message
mkTextMsg role text = Message role [CbText text]

-- | Arbitrary non-empty text for QuickCheck.
newtype NonEmptyText = NonEmptyText Text deriving stock (Eq, Show)

instance Arbitrary NonEmptyText where
  arbitrary = NonEmptyText . T.pack <$> listOf1 (elements "abcdefghij ")

spec :: Spec
spec = do
  describe "Seal.Agent.ContextTruncation" $ do

    describe "estimateTokenCount" $ do
      it "returns >= 0 for empty messages and no system prompt" $
        estimateTokenCount ImageCostUnknown Nothing [] [] `shouldSatisfy` (>= 0)

      it "returns >= 0 for empty messages with empty system" $
        estimateTokenCount ImageCostUnknown (Just "") [] [] `shouldSatisfy` (>= 0)

      it "estimates tokens for system prompt only (chars/4)" $ do
        let sys = T.replicate 400 "x"  -- 400 chars → ~100 tokens
        estimateTokenCount ImageCostUnknown (Just sys) [] [] `shouldSatisfy` (> 80)

      it "estimates tokens for messages" $ do
        let msgs = [mkTextMsg User (T.replicate 400 "a")]  -- 400 chars → ~100 tokens
        estimateTokenCount ImageCostUnknown Nothing msgs [] `shouldSatisfy` (> 80)

      it "estimates tokens for tool definitions" $ do
        let tools = [ToolDefinition (OpName "SOME_OP") (T.replicate 400 "d") (object [])]
        estimateTokenCount ImageCostUnknown Nothing [] tools `shouldSatisfy` (> 80)

      it "scales with message count" $ do
        let small = [mkTextMsg User "hello"]
            large = replicate 100 (mkTextMsg User "hello")
            s = estimateTokenCount ImageCostUnknown Nothing small []
            l = estimateTokenCount ImageCostUnknown Nothing large []
        l `shouldSatisfy` (> s)

      prop "always returns non-negative" $ \(NonEmptyText t) ->
        estimateTokenCount ImageCostUnknown (Just t) [mkTextMsg User t] [] >= 0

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
        estimateTokenCount ImageCostAnthropic Nothing (withImage (Just (ImageSize 200 200))) [] `shouldBe` 54
        estimateTokenCount ImageCostAnthropic Nothing (withImage Nothing) [] `shouldBe` legacyImageTokens

    describe "truncateMessages" $ do
      it "returns messages unchanged when under budget" $ do
        let msgs = [mkTextMsg User "hello", mkTextMsg Assistant "hi"]
        truncateMessages defaultTruncationConfig 10000 msgs
          `shouldBe` msgs

      it "drops oldest messages when over budget" $ do
        let msgs = [ mkTextMsg User "old message that is quite long indeed"
                   , mkTextMsg User "new message"
                   ]
            budget = estimateTokenCount ImageCostUnknown Nothing [mkTextMsg User "new message"] []
            result = truncateMessages defaultTruncationConfig budget msgs
        -- The newest message should be preserved
        result `shouldSatisfy` any (\m -> "new message" `T.isInfixOf` msgContentText m)

      it "inserts a truncation notice when truncation occurs" $ do
        let msgs = replicate 50 (mkTextMsg User (T.replicate 100 "x"))
            budget = 50  -- very small, forces truncation
            result = truncateMessages defaultTruncationConfig budget msgs
            noticeTexts = [t | Message _ blocks <- result, CbText t <- blocks
                             , truncationNotice `T.isInfixOf` t]
        noticeTexts `shouldNotSatisfy` null

      it "does not insert a truncation notice when messages fit" $ do
        let msgs = [mkTextMsg User "hello", mkTextMsg Assistant "hi"]
            budget = 10000
            result = truncateMessages defaultTruncationConfig budget msgs
            noticeTexts = [t | Message _ blocks <- result, CbText t <- blocks
                             , truncationNotice `T.isInfixOf` t]
        noticeTexts `shouldBe` []

      it "preserves the most recent messages" $ do
        let msgs = map (\i -> mkTextMsg User ("msg-" <> T.pack (show i)))
                        [1 .. 30 :: Int]
                    <> [mkTextMsg User "final"]
            budget = 50  -- very small, forces truncation
            result = truncateMessages defaultTruncationConfig budget msgs
        -- "final" should always be in the result
        result `shouldSatisfy` any (\m -> "final" `T.isInfixOf` msgContentText m)

      it "produces fewer messages than input when truncation occurs" $ do
        let msgs = replicate 50 (mkTextMsg User (T.replicate 100 "x"))
            budget = 50  -- very small, forces truncation
            result = truncateMessages defaultTruncationConfig budget msgs
        length result `shouldSatisfy` (< length msgs)

      it "preserves the last tool-use + tool-result pair (not split)" $ do
        -- Construct a list where the truncation boundary falls between
        -- a tool-use and tool-result. With keepRecent=20 and 25 messages,
        -- the first 5 are dropped. Place tool-use at position 5 (last
        -- dropped) and tool-result at position 6 (first kept). The
        -- alignToolPair function should pull back the tool-use.
        let big = mkTextMsg User (T.replicate 200 "x")  -- ~50 tokens each
            toolUse = Message Assistant
              [CbToolUse (ToolCallId "tc1") (OpName "SOME_OP") (object [])]
            toolResult = Message User
              [CbToolResult (ToolCallId "tc1") [TrpText "result"] False]
            -- 4 big (dropped) + toolUse (pos 5, last dropped) + toolResult
            -- (pos 6, first kept) + 19 big (kept) = 25 total
            msgs = replicate 4 big <> [toolUse, toolResult] <> replicate 19 big
            budget = 100  -- forces truncation (25 messages × ~50 tokens = ~1250)
            result = truncateMessages defaultTruncationConfig budget msgs
            hasUse = any hasToolUseBlock result
            hasResult = any hasToolResultBlock result
        -- If the tool-use is present, the tool-result must also be present
        -- (and vice versa) — never split a tool-use/tool-result pair.
        (hasUse && hasResult) || (not hasUse && not hasResult)
          `shouldBe` True
        -- When the budget is very small, both may be dropped together
        -- (by shrinkToFit's dropOne) — the invariant is "not split", not
        -- "always preserved".

      it "alignToolPair positively pulls back tool-use at boundary" $ do
        -- Use a budget large enough to keep the tool pair after alignToolPair
        -- pulls it back, but small enough to trigger truncation of the
        -- oldest messages. With 25 messages and keepRecent=20, the first 5
        -- are dropped. Place tool-use at position 5 (last dropped) and
        -- tool-result at position 6 (first kept). With a generous budget,
        -- shrinkToFit won't drop the tool pair.
        let small = mkTextMsg User "short"  -- ~1 token each
            toolUse = Message Assistant
              [CbToolUse (ToolCallId "tc1") (OpName "SOME_OP") (object [])]
            toolResult = Message User
              [CbToolResult (ToolCallId "tc1") [TrpText "result"] False]
            -- 5 small (dropped) + toolUse (pos 6, last dropped) + toolResult
            -- (pos 7, first kept) + 19 small (kept) = 26 total
            -- Wait: keepRecent=20, so last 20 kept = [toolResult, small×19]
            -- dropped = first 6 = [small×5, toolUse]
            -- alignToolPair sees toolResult at front of kept, pulls back toolUse
            msgs = replicate 5 small <> [toolUse, toolResult] <> replicate 19 small
            -- Budget: enough for ~22 messages of ~1 token each + notice (~42 tokens)
            budget = 100
            result = truncateMessages defaultTruncationConfig budget msgs
        -- The tool-use should be present (pulled back by alignToolPair)
        any hasToolUseBlock result `shouldBe` True
        -- The tool-result should be present
        any hasToolResultBlock result `shouldBe` True

      it "aggressive mode keeps only the last aggressiveKeepCount messages" $ do
        let msgs = map (\i -> mkTextMsg User ("msg-" <> T.pack (show i)))
                        [1 .. 20 :: Int]
            result = aggressiveTruncate msgs
        length result `shouldBe` aggressiveKeepCount
        -- The last message should be preserved
        result `shouldSatisfy` any (\m -> "msg-20" `T.isInfixOf` msgContentText m)

      it "aggressive mode returns all messages if fewer than aggressiveKeepCount" $ do
        let msgs = [mkTextMsg User "a", mkTextMsg User "b"]
        aggressiveTruncate msgs `shouldBe` msgs

      prop "never returns more messages than input" $ \(NonEmptyText t) ->
        let msgs = replicate 10 (mkTextMsg User t)
            budget = 1  -- very small budget
            result = truncateMessages defaultTruncationConfig budget msgs
        in length result <= length msgs

      prop "result fits within budget or is minimum viable" $ \(NonEmptyText t) ->
        let msgs = replicate 5 (mkTextMsg User t)
            budget = max 1 (estimateTokenCount ImageCostUnknown Nothing [mkTextMsg User t] [])
            result = truncateMessages defaultTruncationConfig budget msgs
            resultTokens = estimateTokenCount ImageCostUnknown Nothing result []
            -- The truncation notice is a constant overhead (always 1 extra
            -- message when truncation occurs). The minimum result is
            -- notice + minKeep content messages.
            minResultLen = tcMinKeep defaultTruncationConfig + 1
        in resultTokens <= budget || length result <= minResultLen

    describe "planRequest" $ do
      -- The old inline computation from Seal.Agent.Loop, kept here as the
      -- oracle for the equivalence test (design §9 test 1).
      let tools = [] :: [ToolDefinition]
          imageCost = ImageCostUnknown
          oldInline :: Text -> Int -> Maybe Text -> [Message] -> ([Message], Int, Bool, Maybe Int)
          oldInline modelText maxTok mSystem msgs =
            let window = modelContextWindow modelText
                est = estimateTokenCount imageCost mSystem msgs tools
                needs = window > 0 && est > window - maxTok
                sysTools = estimateTokenCount imageCost mSystem [] tools
                send = if needs
                         then truncateMessages defaultTruncationConfig { tcImageCost = imageCost }
                                (window - maxTok - sysTools) msgs
                         else msgs
                budget = if window <= 0 then Nothing else Just (window - maxTok - sysTools)
            in (send, est, needs, budget)
          noticeMsg = textMsg User truncationNotice

      describe "equivalence with the loop's old inline computation (test 1)" $ do
        it "agrees over a matrix of (window, cap, system, messages)" $ do
          let models = ["claude-opus-4-8", "gpt-4o-mini", "llama3", "unknown-model"] :: [Text]
              caps = [0, 1000, 65536] :: [Int]
              systems = [ Nothing, Just (T.replicate 400 "s") ]
              msgSets =
                [ []
                , [mkTextMsg User "hi"]
                , [mkTextMsg User "hello", mkTextMsg Assistant "hi there"]
                , replicate 8 (mkTextMsg User (T.replicate 1600 "m"))
                , replicate 40 (mkTextMsg User (T.replicate 8000 "m"))
                , replicate 120 (mkTextMsg User (T.replicate 8000 "m"))
                ]
              cases = [ (m, c, s, ms)
                      | m <- models, c <- caps, s <- systems, ms <- msgSets ]
          -- Non-vacuity: the matrix must be non-empty and must include both
          -- a truncating and a non-truncating case.
          length cases `shouldSatisfy` (> 100)
          let flags = [ needs | (m, c, s, ms) <- cases, let (_, _, needs, _) = oldInline m c s ms ]
          or flags `shouldBe` True
          and flags `shouldBe` False
          mapM_ (\(m, c, s, ms) -> do
              let p = planRequest imageCost m s ms tools c
                  (send, est, needs, budget) = oldInline m c s ms
              (rpModel p, rpWindow p, rpImageCost p, rpEstimate p, rpMaxTokens p)
                `shouldBe` (m, modelContextWindow m, imageCost, est, c)
              (rpTruncate p, rpBudget p, rpSend p)
                `shouldBe` (needs, budget, send)
              rpKept p `shouldBe` length (rpSend p)
              rpTotal p `shouldBe` length ms
            ) cases

      describe "unknown model, window = 0 (test 2)" $ do
        it "does not truncate, reports no budget, and sends the list unchanged" $ do
          let msgs = replicate 50 (mkTextMsg User (T.replicate 5000 "x"))
              p = planRequest imageCost "unknown-model" Nothing msgs tools defaultMaxTokens
              (send, _, needs, _) = oldInline "unknown-model" defaultMaxTokens Nothing msgs
          rpWindow p `shouldBe` 0
          rpTruncate p `shouldBe` False
          rpBudget p `shouldBe` Nothing
          rpSend p `shouldBe` msgs
          rpSend p `shouldBe` send
          rpKept p `shouldBe` length msgs
          rpKept p `shouldBe` length send
          rpTotal p `shouldBe` length msgs
          rpDropped p `shouldBe` 0
          needs `shouldBe` False

      describe "truncating (test 3)" $ do
        it "an 8-message list forced to tcMinKeep keeps 3 and drops 6" $ do
          -- llama3's window (8192) is below defaultMaxTokens (65536), so the
          -- budget is negative and shrinkToFit stops at tcMinKeep.
          let msgs = replicate 8 (mkTextMsg User (T.replicate 400 "m"))
              p = planRequest imageCost "llama3" Nothing msgs tools defaultMaxTokens
          rpTruncate p `shouldBe` True
          rpTotal p `shouldBe` 8
          rpKept p `shouldBe` 3
          rpKept p `shouldSatisfy` (>= 3)
          rpDropped p `shouldBe` 6
          rpDropped p `shouldBe` rpTotal p - rpKept p + 1
          case rpSend p of
            (m0 : _) -> m0 `shouldBe` noticeMsg
            [] -> expectationFailure "planRequest returned an empty send list"
          length (rpSend p) `shouldBe` rpKept p

        it "drops 0 when the conversation was not shrunk (rpTotal below tcMinKeep)" $ do
          let msgs = [mkTextMsg User "a", mkTextMsg User "b"]
              p = planRequest imageCost "llama3" Nothing msgs tools defaultMaxTokens
          rpTruncate p `shouldBe` True
          rpTotal p `shouldBe` 2
          rpKept p `shouldBe` 3
          rpDropped p `shouldBe` 0
          -- The notice is present, so the arithmetic form also yields 0;
          -- the by-length comparison would have misfired on the dropped
          -- count for a larger list (the 8-message case above).
          rpDropped p `shouldBe` rpTotal p - rpKept p + 1

        it "keeps the arithmetic consistent for any small list" $
          property $ \(Positive (n0 :: Int)) (Positive (size0 :: Int)) ->
            let n = 1 + (n0 `mod` 30)
                size = 1 + size0 `mod` 4000
                msgs = replicate (2 + n) (mkTextMsg User (T.replicate size "z"))
                p = planRequest imageCost "llama3" Nothing msgs tools defaultMaxTokens
                noticePresent = case rpSend p of
                  (m0 : _) -> m0 == noticeMsg
                  [] -> False
            in rpTotal p == length msgs
                 && rpKept p == length (rpSend p)
                 && rpDropped p >= 0
                 && rpKept p >= 3
                 && (not noticePresent || rpDropped p == rpTotal p - rpKept p + 1)
                 && (noticePresent || rpDropped p == 0)

      describe "exports and wiring (test 27)" $ do
        it "planRequest is exported, Loop.hs calls it, and defaultMaxTokens is unchanged" $ do
          root <- SourceTree.sourceRootFor "Seal.Agent.ContextTruncation"
          ct <- TIO.readFile (root </> "src/Seal/Agent/ContextTruncation.hs")
          lp <- TIO.readFile (root </> "src/Seal/Agent/Loop.hs")
          -- Non-vacuity: both sources must have actually been read.
          T.length ct `shouldSatisfy` (> 1000)
          T.length lp `shouldSatisfy` (> 1000)
          ct `shouldSatisfy` T.isInfixOf "planRequest"
          lp `shouldSatisfy` T.isInfixOf "planRequest"
          lp `shouldSatisfy` T.isInfixOf "rpSend"
          lp `shouldNotSatisfy` T.isInfixOf "truncateMessages"
          lp `shouldSatisfy` T.isInfixOf "defaultMaxTokens = 65536"
          defaultMaxTokens `shouldBe` 65536
  where
    -- Helpers
    msgContentText :: Message -> Text
    msgContentText (Message _ blocks) =
      T.intercalate "\n" [t | CbText t <- blocks]

    hasToolUseBlock :: Message -> Bool
    hasToolUseBlock (Message _ blocks) = any isUse blocks
      where isUse CbToolUse{} = True
            isUse _ = False

    hasToolResultBlock :: Message -> Bool
    hasToolResultBlock (Message _ blocks) = any isResult blocks
      where isResult CbToolResult{} = True
            isResult _ = False
