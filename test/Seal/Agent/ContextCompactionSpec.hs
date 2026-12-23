{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.ContextCompactionSpec (spec) where

import Data.Aeson (object)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Test.Hspec

import Seal.Agent.ContextCompaction
import Seal.Agent.Injection (Injection (..), injectionMarker)
import Seal.Core.Types (OpName (..), ToolCallId (..))
import Seal.Providers.Class

mkUser :: Text -> Message
mkUser text = Message User [CbText text]

mkAssistant :: Text -> Message
mkAssistant text = Message Assistant [CbText text]

mkToolUse :: Text -> Message
mkToolUse toolId =
  Message Assistant [CbToolUse (ToolCallId toolId) (OpName "TEST_OP") (object [])]

mkToolResult :: Text -> Text -> Bool -> Message
mkToolResult toolId text isError =
  Message User [CbToolResult (ToolCallId toolId) [TrpText text] isError]

bigText :: Int -> Text
bigText n = T.replicate n "x"

sectionText :: SummaryCheckpoint -> SummarySection -> Text
sectionText cp sec =
  Map.findWithDefault "" sec (_summaryCheckpoint_sections cp)

checkedCheckpoint :: Text -> SummaryCheckpoint
checkedCheckpoint input =
  either (error . T.unpack) id (parseCheckpoint input)

spec :: Spec
spec = describe "Seal.Agent.ContextCompaction" $ do

  describe "trigger threshold" $ do
    it "is a percentage of the usable window, not the raw window" $ do
      let cfg = defaultCompactionConfig
            { _compactionConfig_contextWindow = 100000
            , _compactionConfig_outputReserve = 20000
            , _compactionConfig_triggerPercent = 85
            , _compactionConfig_safetyReserve = 0
            }
      usableWindowTokens cfg `shouldBe` 80000
      compactionTriggerTokens cfg `shouldBe` 68000

    it "caps the trigger at usable minus safety reserve" $ do
      let cfg = defaultCompactionConfig
            { _compactionConfig_contextWindow = 100000
            , _compactionConfig_outputReserve = 20000
            , _compactionConfig_triggerPercent = 85
            , _compactionConfig_safetyReserve = 40000
            }
      compactionTriggerTokens cfg `shouldBe` 40000

    it "reports due at or above the trigger, and not below" $ do
      let cfg = defaultCompactionConfig
            { _compactionConfig_contextWindow = 100000
            , _compactionConfig_outputReserve = 20000
            , _compactionConfig_safetyReserve = 0
            }
      compactionDue cfg 67999 `shouldBe` Nothing
      compactionDue cfg 68000 `shouldBe` Just CompactThreshold
      compactionDue cfg (-1) `shouldBe` Nothing

    it "fires the memory flush a soft margin before compaction" $ do
      let cfg = defaultCompactionConfig
            { _compactionConfig_contextWindow = 100000
            , _compactionConfig_outputReserve = 20000
            , _compactionConfig_safetyReserve = 0
            , _compactionConfig_memoryFlushEnabled = True
            , _compactionConfig_memoryFlushSoftMarginTokens = 4000
            }
      memoryFlushDue cfg 63999 `shouldBe` False
      memoryFlushDue cfg 64000 `shouldBe` True
      memoryFlushDue cfg
        { _compactionConfig_memoryFlushEnabled = False } 68000 `shouldBe` False

  describe "pruneOldToolResults" $ do
    it "elides old large tool results but keeps recent results intact" $ do
      let cfg = defaultCompactionConfig
            { _compactionConfig_pruneKeepRecentToolResults = 2
            , _compactionConfig_pruneToolResultMinChars = 200
            , _compactionConfig_toolResultPreviewLines = 2
            , _compactionConfig_toolResultPreviewChars = 1000
            }
          oldText =
            T.intercalate "\n"
              (["header line"] <> replicate 40 "a longer line of old output")
          recentText = bigText 500
          msgs =
            [ mkToolResult "tc-old" oldText True
            , mkToolResult "tc-recent-1" "small recent output" False
            , mkToolResult "tc-recent-2" recentText False
            ]
          pruned = pruneOldToolResults cfg msgs
      case pruned of
        [oldResult, recent1, recent2] -> do
          let oldContent = T.intercalate "\n" [t | CbToolResult _ [TrpText t] _ <- msgContent oldResult]
          oldContent `shouldSatisfy` T.isInfixOf "[tool output elided -"
          oldContent `shouldSatisfy` T.isInfixOf "a longer line of old output"
          oldContent `shouldSatisfy` not . T.isInfixOf "header line"
          T.length oldContent `shouldSatisfy` (< T.length oldText)
          recent1 `shouldBe` mkToolResult "tc-recent-1" "small recent output" False
          recent2 `shouldBe` mkToolResult "tc-recent-2" recentText False
          case msgContent oldResult of
            [CbToolResult cid _ isError] -> do
              cid `shouldBe` ToolCallId "tc-old"
              isError `shouldBe` True
            other -> expectationFailure ("unexpected blocks: " <> show other)
        other -> expectationFailure ("unexpected prune result: " <> show other)

    it "leaves short tool output unchanged" $ do
      let cfg = defaultCompactionConfig
            { _compactionConfig_pruneKeepRecentToolResults = 0
            , _compactionConfig_pruneToolResultMinChars = 200
            }
          msgs = [mkToolResult "tc-short" "short" False]
      pruneOldToolResults cfg msgs `shouldBe` msgs

    it "never makes an elided tool result longer than the original" $ do
      let cfg = defaultCompactionConfig
            { _compactionConfig_pruneToolResultMinChars = 10
            , _compactionConfig_toolResultPreviewLines = 30
            , _compactionConfig_toolResultPreviewChars = 4000
            }
          texts = ["0123456789", "0123456789abcdef", bigText 100, bigText 10000]
      mapM_ (\t -> T.length (elideToolText cfg t) `shouldSatisfy` (<= T.length t)) texts

  describe "safeCutIndices" $ do
    it "never cuts between a tool use and its result" $ do
      let msgs =
            [ mkUser "hello"
            , mkToolUse "tc1"
            , mkToolResult "tc1" "output" False
            , mkAssistant "done"
            ]
      safeCutIndices msgs `shouldBe` [0, 1, 3, 4]

  describe "planCompaction" $ do
    it "splits head, middle, and tail at safe boundaries" $ do
      let cfg = defaultCompactionConfig
            { _compactionConfig_headProtectMessages = 2
            , _compactionConfig_keepRecentTokens = 4
            , _compactionConfig_tailMinMessages = 1
            , _compactionConfig_pruneKeepRecentToolResults = 10
            , _compactionConfig_summaryWindow = 1000
            }
          m0 = mkUser "first"
          m1 = mkAssistant "second"
          m2 = mkUser "third request"
          m3 = mkToolUse "tc1"
          m4 = mkToolResult "tc1" "tool output" False
          m5 = mkAssistant "final answer"
          plan = planCompaction cfg CompactManual Nothing [m0, m1, m2, m3, m4, m5]
      _compactionPlan_head plan `shouldBe` [m0, m1]
      _compactionPlan_toSummarize plan `shouldBe` [m2, m3, m4]
      _compactionPlan_tail plan `shouldBe` [m5]
      _compactionPlan_preservedUserMessages plan `shouldBe` [m2]
      _compactionPlan_memoryFlushRequired plan `shouldBe` True
      let tailTokens = _compactionPlan_originalTokens
            (planCompaction cfg CompactManual Nothing (_compactionPlan_tail plan))
      tailTokens `shouldSatisfy` (<= 4)

    it "advances the protected head past a tool-use boundary" $ do
      let cfg = defaultCompactionConfig
            { _compactionConfig_headProtectMessages = 3
            , _compactionConfig_keepRecentTokens = 100000
            }
          m0 = mkUser "first"
          m1 = mkAssistant "second"
          m2 = mkToolUse "tc1"
          m3 = mkToolResult "tc1" "output" False
          m4 = mkAssistant "last"
          plan = planCompaction cfg CompactManual Nothing [m0, m1, m2, m3, m4]
      _compactionPlan_head plan `shouldBe` [m0, m1, m2, m3]
      _compactionPlan_toSummarize plan `shouldBe` []

    it "uses a smaller tail on overflow" $ do
      let cfg = defaultCompactionConfig
            { _compactionConfig_headProtectMessages = 0
            , _compactionConfig_tailMinMessages = 0
            , _compactionConfig_keepRecentTokens = 1000
            , _compactionConfig_overflowTailTokens = 250
            }
          msgs = replicate 10 (mkAssistant (bigText 400))
          normal = planCompaction cfg CompactThreshold Nothing msgs
          overflow = planCompaction cfg CompactOverflow Nothing msgs
      length (_compactionPlan_tail normal) `shouldBe` 10
      length (_compactionPlan_tail overflow) `shouldBe` 2
      _compactionPlan_tail overflow
        `shouldBe` drop 8 msgs

    it "chunks a large middle to fit the summarizer window" $ do
      let cfg = defaultCompactionConfig
            { _compactionConfig_headProtectMessages = 0
            , _compactionConfig_tailMinMessages = 0
            , _compactionConfig_keepRecentTokens = 1
            , _compactionConfig_summaryWindow = 100
            , _compactionConfig_summarySafetyMargin = 1.2
            , _compactionConfig_chunkBaseRatio = 0.4
            , _compactionConfig_chunkMinRatio = 0.15
            }
          msgs = replicate 6 (mkAssistant (bigText 80))
          lastMessage = case reverse msgs of
            (m : _) -> m
            [] -> mkAssistant ""
          plan = planCompaction cfg CompactManual Nothing msgs
          chunks = _compactionPlan_chunks plan
      _compactionPlan_tail plan `shouldBe` [lastMessage]
      length (_compactionPlan_toSummarize plan) `shouldBe` 5
      length chunks `shouldBe` 5
      map _compactionChunk_index chunks `shouldBe` [1 .. 5]
      map _compactionChunk_total chunks `shouldBe` replicate 5 5
      map (length . _compactionChunk_messages) chunks `shouldBe` replicate 5 1
      mapM_ (\chunk -> _compactionChunk_prompt chunk
                         `shouldSatisfy` T.isInfixOf ("part "
                           <> T.pack (show (_compactionChunk_index chunk))
                           <> " of 5")) chunks
      case _compactionPlan_mergePrompt plan of
        Nothing -> expectationFailure "expected a merge prompt for multiple chunks"
        Just mergeText ->
          mergeText `shouldSatisfy` T.isInfixOf "Merge the part summaries"

  describe "verbatim user messages" $ do
    it "keeps human messages, drops harness injections and tool-only messages" $ do
      let cfg = defaultCompactionConfig { _compactionConfig_maxVerbatimUserChars = 2000 }
          injection = Message User [CbText (injectionMarker InTruncationNotice)]
          toolOnly = mkToolResult "tc1" "output" False
          human = mkUser "please fix the bug"
      selectVerbatimUserMessages cfg [injection, toolOnly, human]
        `shouldBe` [human]

    it "trims very long user messages to an opening plus a pointer" $ do
      let cfg = defaultCompactionConfig { _compactionConfig_maxVerbatimUserChars = 50 }
          long = mkUser (T.replicate 100 "a")
          preserved = selectVerbatimUserMessages cfg [long]
      case preserved of
        [Message User blocks] ->
          case blocks of
            [CbText t] -> do
              T.length t `shouldSatisfy` (< 200)
              t `shouldSatisfy` T.isInfixOf "user message truncated after 50 of 100 chars"
              T.take 50 t `shouldBe` T.replicate 50 "a"
            other -> expectationFailure ("unexpected blocks: " <> show other)
        other -> expectationFailure ("unexpected preserved messages: " <> show other)

  describe "structured checkpoint" $ do
    it "parses and renders the fixed schema round-trip" $ do
      let input =
            "<state_snapshot>\
            \<objective>ship it</objective>\
            \<next_step>run tests</next_step>\
            \</state_snapshot>"
          cp = checkedCheckpoint input
      sectionText cp SummaryObjective `shouldBe` "ship it"
      sectionText cp SummaryNextStep `shouldBe` "run tests"
      parseCheckpoint (renderCheckpoint cp) `shouldBe` Right cp
      renderCheckpoint emptySummaryCheckpoint `shouldBe` ""

    it "rejects a summary without a state snapshot" $ do
      parseCheckpoint "<scratchpad>thinking</scratchpad>"
        `shouldSatisfy` isLeft

    it "merges fresh non-empty sections over the previous checkpoint" $ do
      let previous = checkedCheckpoint
            "<state_snapshot><objective>old objective</objective><next_step>old step</next_step></state_snapshot>"
          fresh = checkedCheckpoint
            "<state_snapshot><objective></objective><next_step>new step</next_step></state_snapshot>"
          merged = mergeCheckpoints previous fresh
      sectionText merged SummaryObjective `shouldBe` "old objective"
      sectionText merged SummaryNextStep `shouldBe` "new step"

  describe "summary prompts" $ do
    it "carries the schema, preserve list, previous checkpoint, and origin" $ do
      let previous = checkedCheckpoint
            "<state_snapshot><objective>old objective</objective></state_snapshot>"
          userMsg = (mkUser "fix bug")
            { msgOrigin = Just (MessageOrigin "signal" (Just "u1") Nothing Nothing Nothing) }
          prompt = summaryPrompt defaultCompactionConfig (Just previous) 1 1 [userMsg]
      prompt `shouldSatisfy` T.isInfixOf "<state_snapshot>"
      prompt `shouldSatisfy` T.isInfixOf "<objective>:"
      prompt `shouldSatisfy` T.isInfixOf "MUST PRESERVE"
      prompt `shouldSatisfy` T.isInfixOf "UUIDs"
      prompt `shouldSatisfy` T.isInfixOf "previous checkpoint"
      prompt `shouldSatisfy` T.isInfixOf "old objective"
      prompt `shouldSatisfy` T.isInfixOf "fix bug"
      prompt `shouldSatisfy` T.isInfixOf "[from signal:u1]"

    it "builds a merge prompt from actual part summaries" $ do
      let previous = checkedCheckpoint
            "<state_snapshot><objective>old objective</objective></state_snapshot>"
          prompt = mergeSummaryPrompt (Just previous) ["part one", "part two"]
      prompt `shouldSatisfy` T.isInfixOf "old objective"
      prompt `shouldSatisfy` T.isInfixOf "<part_summary index=\"1\">"
      prompt `shouldSatisfy` T.isInfixOf "part one"
      prompt `shouldSatisfy` T.isInfixOf "part two"

  describe "finalizeCompaction" $ do
    it "splices head, checkpoint, verbatim users, and tail, and shrinks" $ do
      let cfg = defaultCompactionConfig
            { _compactionConfig_headProtectMessages = 1
            , _compactionConfig_keepRecentTokens = 10
            , _compactionConfig_tailMinMessages = 0
            , _compactionConfig_pruneKeepRecentToolResults = 10
            , _compactionConfig_summaryWindow = 100000
            }
          m0 = mkUser "head task"
          m1 = mkAssistant (bigText 400)
          m2 = mkUser "middle request"
          m3 = mkAssistant (bigText 400)
          m4 = mkUser "tail"
          plan = planCompaction cfg CompactManual Nothing [m0, m1, m2, m3, m4]
          summary = checkedCheckpoint
            "<state_snapshot>\
            \<objective>do the thing</objective>\
            \<last_user_request>middle request</last_user_request>\
            \</state_snapshot>"
      case finalizeCompaction cfg plan summary of
        Left err -> expectationFailure (T.unpack err)
        Right result -> do
          _compactionResult_head result `shouldBe` [m0]
          _compactionResult_preservedUserMessages result `shouldBe` [m2]
          _compactionResult_tail result `shouldBe` [m4]
          _compactionResult_checkpointText result
            `shouldSatisfy` T.isInfixOf "<objective>"
          _compactionResult_projectedTokens result
            `shouldSatisfy` (< _compactionResult_originalTokens result)

    it "merges a previous checkpoint when updating" $ do
      let cfg = defaultCompactionConfig
            { _compactionConfig_headProtectMessages = 1
            , _compactionConfig_keepRecentTokens = 10
            , _compactionConfig_tailMinMessages = 0
            }
          previous = checkedCheckpoint
            "<state_snapshot><objective>keep me</objective></state_snapshot>"
          plan = planCompaction cfg CompactManual (Just previous)
            (replicate 5 (mkAssistant (bigText 400)))
          fresh = checkedCheckpoint
            "<state_snapshot><next_step>continue</next_step></state_snapshot>"
      case finalizeCompaction cfg plan fresh of
        Left err -> expectationFailure (T.unpack err)
        Right result -> do
          sectionText (_compactionResult_summary result) SummaryObjective
            `shouldBe` "keep me"
          sectionText (_compactionResult_summary result) SummaryNextStep
            `shouldBe` "continue"

    it "rejects a compaction that does not shrink the context" $ do
      let cfg = defaultCompactionConfig
            { _compactionConfig_headProtectMessages = 1
            , _compactionConfig_keepRecentTokens = 10
            , _compactionConfig_tailMinMessages = 0
            , _compactionConfig_summaryWindow = 100000
            }
          msgs =
            [ mkUser "head task"
            , mkAssistant (bigText 400)
            , mkUser "middle request"
            , mkAssistant (bigText 400)
            , mkUser "tail"
            ]
          plan = planCompaction cfg CompactManual Nothing msgs
          huge = checkedCheckpoint
            ("<state_snapshot><objective>" <> bigText 5000 <> "</objective></state_snapshot>")
      finalizeCompaction cfg plan huge
        `shouldSatisfy` isLeft

  where
    isLeft :: Either a b -> Bool
    isLeft (Left _) = True
    isLeft (Right _) = False
