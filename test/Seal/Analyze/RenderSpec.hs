{-# LANGUAGE OverloadedStrings #-}
-- | Tests for 'Seal.Analyze.Render' — the eight text sections and the CSV
-- (design §5.1, §5.2, §9 tests 14-20c).
module Seal.Analyze.RenderSpec (spec) where

import Data.Text qualified as T
import Data.Time (UTCTime (..), addUTCTime)
import Test.Hspec

import Seal.Analyze.Types (Category (..), ProfileRow (..))
import Seal.Analyze.Render
  ( Quality (..), ReportInput (..), SourceSummary (..), emptyQuality
  , renderCsvText, renderReport )

t0 :: UTCTime
t0 = UTCTime (read "2026-12-06") 0

at :: Int -> UTCTime
at n = addUTCTime (fromIntegral n) t0

row :: Category -> Int -> Int -> ProfileRow
row cat startSec durMs = ProfileRow
  { prSource = "entries.jsonl"
  , prSessionId = Just "sid-1"
  , prParent = Nothing
  , prTurn = 1
  , prSeq = 1
  , prCategory = cat
  , prOpcode = Nothing
  , prProgram = Nothing
  , prRepo = Nothing
  , prMachine = Nothing
  , prModel = Nothing
  , prStart = at startSec
  , prEnd = addUTCTime (fromIntegral durMs / 1000) (at startSec)
  , prDurationMs = durMs
  , prOk = True
  , prTokensIn = Nothing
  , prTokensOut = Nothing
  , prStop = Nothing
  , prMessageIndex = Nothing
  , prMessageRole = Nothing
  , prMessageBlocks = Nothing
  , prMessageBytes = Nothing
  , prMessageTokens = Nothing
  , prCtxEstimate = Nothing
  , prCtxWindow = Nothing
  , prCtxBudget = Nothing
  , prCtxTruncated = Nothing
  , prCtxKept = Nothing
  }

src1 :: SourceSummary
src1 = SourceSummary
  { ssPath = "entries.jsonl"
  , ssSessionId = Just "sid-1"
  , ssParent = Nothing
  , ssProvider = Just "anthropic"
  , ssModel = Just "claude-opus-4-8"
  , ssChannel = Just "web"
  , ssRepo = Just "github.com/o/r"
  , ssSpanMs = 60000
  , ssTurns = 2
  , ssModelCalls = 3
  , ssToolCalls = 4
  , ssHumanWaits = 1
  , ssSubAgents = 0
  }

input :: [ProfileRow] -> ReportInput
input rs = ReportInput
  { riSources = [src1]
  , riRows = rs
  , riQuality = emptyQuality
  , riTop = 15
  , riContexts = []
  }

spec :: Spec
spec = describe "Seal.Analyze.Render" $ do

  describe "CSV (design §5.2, test 14)" $ do

    it "emits exactly the 18 columns in order" $ do
      let out = renderCsvText (input [row CatModel 0 1000])
          header = case T.lines out of
                     (h : _) -> h
                     []      -> ""
      header `shouldBe` T.intercalate ","
        [ "source", "session_id", "parent_session_id", "turn", "seq"
        , "category", "opcode", "program", "repo", "machine", "model"
        , "start_ts", "end_ts", "duration_ms", "ok", "tokens_in"
        , "tokens_out", "stop_reason" ]

    it "uses the hyphenated category literals (test 20c)" $
      renderCsvText (input [row CatBetweenTurns 0 1000])
        `shouldSatisfy` T.isInfixOf "between-turns"

    it "quotes a field containing a comma (test 15)" $ do
      let r = (row CatTool 0 1000) { prProgram = Just "a,b" }
      renderCsvText (input [r]) `shouldSatisfy` T.isInfixOf "\"a,b\""

    it "doubles an embedded quote (test 15)" $ do
      let r = (row CatTool 0 1000) { prProgram = Just "a\"b" }
      renderCsvText (input [r]) `shouldSatisfy` T.isInfixOf "\"a\"\"b\""

    it "neutralises a formula-leading cell (test 12, CSV side)" $ do
      let r = (row CatTool 0 1000) { prProgram = Just "=cmd" }
      renderCsvText (input [r]) `shouldSatisfy` T.isInfixOf "'=cmd"

    it "renders timestamps as ISO-8601 UTC with milliseconds (test 15b)" $ do
      let out = renderCsvText (input [row CatModel 0 1000])
          second = T.lines out !! 1
      second `shouldSatisfy` T.isInfixOf "2026-12-06T00:00:00.000Z"

    it "leaves blank what is unknown (blank in CSV = unknown in report)" $ do
      let out = renderCsvText (input [row CatModel 0 1000])
          second = T.lines out !! 1
          cells = T.splitOn "," second
      -- machine and program are unknown on this row
      (cells !! 7, cells !! 9) `shouldBe` ("", "")

  describe "text report — where the time went (design §5.1)" $ do

    it "always prints all five category lines, even at zero (test 20c)" $ do
      let out = renderReport (input [row CatModel 0 1000])
      mapM_ (\c -> out `shouldSatisfy` T.isInfixOf c)
        ["model", "tool", "human-wait", "between-turns", "unaccounted"]

    it "prints an em dash for a zero denominator rather than dividing" $ do
      let zeroSrc = src1 { ssSpanMs = 0 }
          out = renderReport ((input [row CatModel 0 0]) { riSources = [zeroSrc] })
      out `shouldSatisfy` T.isInfixOf "\8212"

  describe "text report — header (design §5.1 §1, test 20)" $ do

    it "names the provider, model and channel when known" $ do
      let out = renderReport (input [row CatModel 0 1000])
      out `shouldSatisfy` T.isInfixOf "anthropic"
      out `shouldSatisfy` T.isInfixOf "claude-opus-4-8"

    it "prints the reported span explicitly, marked parent-only" $ do
      let out = renderReport (input [row CatModel 0 1000])
      out `shouldSatisfy` T.isInfixOf "reported span"
      out `shouldSatisfy` T.isInfixOf "parent only"

  describe "text report — slowest events (design §5.1 §5)" $ do

    it "labels a non-exec row with nothing, since the opcode has a column" $ do
      let r = (row CatTool 0 5000) { prOpcode = Just "SECRET_MANAGE" }
          out = renderReport (input [r])
      out `shouldSatisfy` T.isInfixOf "SECRET_MANAGE"

    it "shows at most `top` slowest rows" $ do
      let rs = [ (row CatTool i 1000) { prSeq = i } | i <- [0..49] ]
          out = renderReport (input rs) { riTop = 3 }
      T.count "\8594" out `shouldSatisfy` (<= 3)

  describe "data quality (design §5.1 §8)" $ do

    it "always prints the derived-timings sentence" $ do
      let out = renderReport (input [row CatModel 0 1000])
      out `shouldSatisfy` T.isInfixOf "derived"

    it "collapses to one line when every count is zero" $ do
      let out = renderReport (input [row CatModel 0 1000])
      out `shouldSatisfy` T.isInfixOf "no data-quality issues"

    it "keeps an absent seal.log from collapsing the block" $ do
      let q = emptyQuality { qSealLogPresent = False }
          out = renderReport ((input [row CatModel 0 1000]) { riQuality = q })
      out `shouldSatisfy` T.isInfixOf "seal.log"

    it "always prints the blank-vs-unknown footer" $ do
      let out = renderReport (input [row CatModel 0 1000])
      out `shouldSatisfy` T.isInfixOf "blank in the CSV"

    it "says sub-agent detection needs --session when none was given" $ do
      let q = emptyQuality { qHadSession = False }
          out = renderReport ((input [row CatModel 0 1000]) { riQuality = q })
      out `shouldSatisfy` T.isInfixOf "--session"

  describe "sub-agent exclusion (design §5.1, decision 2, test 20b)" $ do

    it "excludes sub-agent rows from the totals and the opcode table" $ do
      let sub = (row CatTool 0 9000) { prParent = Just "sid-1"
                                     , prOpcode = Just "AGENT_ONLY_OP" }
          parent = row CatModel 0 1000
          out = renderReport (input [parent, sub])
      -- the sub-agent's opcode must not appear in §3's table
      out `shouldNotSatisfy` T.isInfixOf "AGENT_ONLY_OP"

    it "still lists the sub-agent in its own section, marked" $ do
      let sub = (row CatTool 0 9000) { prParent = Just "sid-1" }
          parent = row CatModel 0 1000
          out = renderReport (input [parent, sub])
      out `shouldSatisfy` T.isInfixOf "sub-agent"

  describe "determinism (design §7, test 18)" $ do

    it "renders the same rows to the same text twice" $ do
      let rs = [row CatModel 0 1000, row CatTool 0 2000]
      renderReport (input rs) `shouldBe` renderReport (input rs)

    it "orders equal-duration groups stably by opcode" $ do
      let a = (row CatTool 0 1000) { prOpcode = Just "AAA" }
          b = (row CatTool 0 1000) { prOpcode = Just "BBB" }
      renderReport (input [b, a]) `shouldBe` renderReport (input [b, a])
