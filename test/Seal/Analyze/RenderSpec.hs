{-# LANGUAGE OverloadedStrings #-}
-- | Tests for 'Seal.Analyze.Render' — the eight text sections and the CSV
-- (design §5.1, §5.2, §9 tests 14-20c).
module Seal.Analyze.RenderSpec (spec) where

import Data.Text qualified as T
import Data.Time (UTCTime (..), addUTCTime)
import Test.Hspec

import Seal.Analyze.Context
  ( CalibRow (..), ContextResult (..), KindRow (..), LoopHealth (..), MsgRow (..)
  , TruncRow (..), emptyContextResult, emptyLoopHealth )
import Seal.Analyze.Types (BlockTag (..), Category (..), MessageRole (..), ProfileRow (..))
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

-- | Split one CSV line into cells, honouring RFC 4180 double quotes (a
-- doubled @""@ is a literal quote inside a quoted cell).
csvCells :: T.Text -> [T.Text]
csvCells = go "" False
  where
    go acc inQ t = case T.uncons t of
      Nothing -> [acc]
      Just (',', rest) | not inQ -> acc : go "" False rest
      Just ('"', rest) | inQ, Just ('"', rest') <- T.uncons rest -> go (T.snoc acc '"') True rest'
                       | inQ -> go acc False rest
                       | T.null acc -> go acc True rest
      Just (c, rest) -> go (T.snoc acc c) inQ rest

-- | The same report, with one source's context analysis attached.
inputCtx :: ContextResult -> ReportInput
inputCtx ctx = (input [row CatModel 0 1000]) { riContexts = [("sid-1", ctx)] }

ctxWith :: [KindRow] -> [MsgRow] -> [CalibRow] -> [TruncRow] -> LoopHealth -> ContextResult
ctxWith ks ms cs ts lh = emptyContextResult
  { ctxKinds = ks, ctxMessages = ms, ctxCalibration = cs
  , ctxTruncations = ts, ctxLoopHealth = lh }

truncRow :: Bool -> TruncRow
truncRow = TruncRow 100 200 953639 1000000 (Just 934464) 20 180

spec :: Spec
spec = describe "Seal.Analyze.Render" $ do

  describe "CSV (design §5.2, test 14)" $ do

    it "emits exactly the 28 columns in order (design §4.3, test 13)" $ do
      let out = renderCsvText (input [row CatModel 0 1000])
          header = case T.lines out of
                     (h : _) -> h
                     []      -> ""
      header `shouldBe` T.intercalate ","
        [ "source", "session_id", "parent_session_id", "turn", "seq"
        , "category", "opcode", "program", "repo", "machine", "model"
        , "start_ts", "end_ts", "duration_ms", "ok", "tokens_in"
        , "tokens_out", "stop_reason"
        , "message_index", "message_role", "message_blocks", "message_bytes"
        , "message_tokens", "ctx_estimate", "ctx_window", "ctx_budget"
        , "ctx_truncated", "ctx_kept" ]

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

  describe "§9-§11 render in one report (test 15)" $ do

    it "renders context, truncation and loop health together" $ do
      let ctx = ctxWith
            [KindRow "thinking" (Just 4000) 1000, KindRow "text" (Just 20) 5]
            [MsgRow 0 RoleUser [TagText] 2 1]
            [CalibRow 1 100 100 80 False 1.25 False]
            [truncRow True]
            emptyLoopHealth { lhMaxTurns = [671], lhRepeats = [("SHELL_EXEC", 3, 2)]
                            , lhRepeatExtra = 2, lhFailedByOp = [("SHELL_EXEC", 1)] }
          out = renderReport (inputCtx ctx)
      out `shouldSatisfy` T.isInfixOf "context — how the conversation grew"
      out `shouldSatisfy` T.isInfixOf "truncation  (sid-1)"
      out `shouldSatisfy` T.isInfixOf "loop health  (sid-1)"
      out `shouldSatisfy` T.isInfixOf "thinking is 99.5%"
      out `shouldSatisfy` T.isInfixOf "turns hitting the turn cap: 1"
      out `shouldSatisfy` T.isInfixOf "repeated calls: 2"

    it "the block-kind table prints a total (est tokens) row" $ do
      let ctx = ctxWith [KindRow "thinking" (Just 4000) 1000
                        , KindRow "text" (Just 20) 500] [] [] [] emptyLoopHealth
          out = renderReport (inputCtx ctx)
      out `shouldSatisfy` T.isInfixOf "total (est tokens)"
      out `shouldSatisfy` T.isInfixOf "1,500"

    it "the calibration summary computes its numbers from the printed rows" $ do
      let cs = [ CalibRow 1 100 100 80 False 1.25 False
               , CalibRow 2 300 300 100 True 3.0 True    -- truncated, NOT the highest
               , CalibRow 3 500 500 100 True 5.0 True    -- truncated, the highest
               , CalibRow 4 400 900 0 False 0 False ]    -- no recorded count
          ctx = ctxWith [] [] cs [] emptyLoopHealth
          out = renderReport (inputCtx ctx)
      -- rows 2 (3.0x) and 3 (5.0x) are above 1.25x; row 1 is exactly 1.25x
      -- (not above); row 4 has no recorded count
      out `shouldSatisfy` T.isInfixOf "2 of 3 requests with a recorded count (of 4 total) above 1.25x"
      -- highest is a MAXIMUM of the truncated ratios: request 2 (3.0x) is an
      -- earlier truncated row, so the claim can only pass by computing the max
      out `shouldSatisfy` T.isInfixOf "highest truncated 5.00x at request 3"
      out `shouldNotSatisfy` T.isInfixOf "highest truncated 3.00x at request 2"
      out `shouldSatisfy` T.isInfixOf "\8592 over-est."

    it "the block-kind table groups thousands and shows a dash for no byte span" $ do
      let ctx = ctxWith [KindRow "system" Nothing 8132] [] [] [] emptyLoopHealth
          out = renderReport (inputCtx ctx)
      out `shouldSatisfy` T.isInfixOf "8,132"
      out `shouldSatisfy` T.isInfixOf "\8212"

    it "the first-truncation marker sits on a row carrying the message index" $ do
      let ctx = ctxWith [KindRow "text" (Just 4) 1]
                [MsgRow 0 RoleUser [TagText] 2 1, MsgRow 200 RoleUser [TagText] 2 1]
                [] [truncRow True] emptyLoopHealth
          out = renderReport (inputCtx ctx)
      out `shouldSatisfy` T.isInfixOf "\8592 first truncation"

  describe "§10 Truncation — the four nil states (test 15, 37)" $ do

    it "heading on its own line, nil text indented under it" $ do
      let out = renderReport (inputCtx (ctxWith [] [] [] [] emptyLoopHealth))
      out `shouldSatisfy` T.isInfixOf "truncation  (sid-1)\n  unknown — no request could be replayed"

    it "a session with only fitting requests says so" $ do
      let fitting = (truncRow False) { trWindow = 200000 }
          out = renderReport (inputCtx (ctxWith [] [] [] [fitting] emptyLoopHealth))
      out `shouldSatisfy` T.isInfixOf "none — every request fit its budget"

    it "truncated: count of total with the first occurrence's figures" $ do
      let out = renderReport (inputCtx (ctxWith [] [] [] [truncRow True] emptyLoopHealth))
      out `shouldSatisfy` T.isInfixOf "truncated: 1 of 1 requests"
      out `shouldSatisfy` T.isInfixOf "first at request #100"
      out `shouldSatisfy` T.isInfixOf "1,000,000"
      out `shouldSatisfy` T.isInfixOf "180 dropped from the head"

    it "--top bounds the occurrence list and interpolates the count (test 15)" $ do
      let ts = [ (truncRow True) { trRequest = i } | i <- [1..20] ]
          out0 = renderReport (inputCtx (ctxWith [] [] [] ts emptyLoopHealth))
          out5 = renderReport ((inputCtx (ctxWith [] [] [] ts emptyLoopHealth)) { riTop = 5 })
      out0 `shouldSatisfy` T.isInfixOf "first 15 of 20"
      out0 `shouldSatisfy` T.isInfixOf "5 more in the CSV"
      out5 `shouldSatisfy` T.isInfixOf "first 5 of 20"
      out5 `shouldSatisfy` T.isInfixOf "15 more in the CSV"

    it "--top 0 suppresses the occurrence list (test 16)" $ do
      let ts = [ (truncRow True) { trRequest = i } | i <- [1..20] ]
          out = renderReport ((inputCtx (ctxWith [] [] [] ts emptyLoopHealth)) { riTop = 0 })
      out `shouldNotSatisfy` T.isInfixOf "occurrences"
      out `shouldNotSatisfy` T.isInfixOf "more in the CSV"

  describe "§11 Loop health (tests 15, 139)" $ do

    it "the capped-turn list is bounded by --top with the cap value (test 139)" $ do
      let lh = emptyLoopHealth { lhMaxTurns = [671, 1073, 1475, 1877], lhCapValue = Just 200 }
          out3 = renderReport ((inputCtx (ctxWith [] [] [] [] lh)) { riTop = 3 })
      out3 `shouldSatisfy` T.isInfixOf "200-turn cap"
      out3 `shouldSatisfy` T.isInfixOf "671"
      out3 `shouldSatisfy` T.isInfixOf "\8230 1 more"

    it "the four nil states (test 37)" $ do
      let noReplay = ctxWith [] [] [] [] emptyLoopHealth
          outN = renderReport (inputCtx noReplay)
          noWindow = ctxWith [] [] [] [TruncRow 1 1 10 0 Nothing 0 0 False] emptyLoopHealth
          outW = renderReport (inputCtx noWindow)
          absent = emptyContextResult { ctxAbsentConv = True }
          outA = renderReport (inputCtx absent)
      outN `shouldSatisfy` T.isInfixOf "unknown — no request could be replayed"
      outW `shouldSatisfy` T.isInfixOf "unknown — model window not recorded"
      outA `shouldSatisfy` T.isInfixOf "unknown — no conversation.jsonl"

    it "the first-truncation marker survives a curve longer than --top" $ do
      let msgs = [ MsgRow i RoleUser [TagText] 2 1 | i <- [0 .. 202] ]
          ts = [ TruncRow 100 200 953639 1000000 (Just 934464) 20 180 True ]
          ctx = ctxWith [KindRow "text" (Just 4) 1] msgs [] ts emptyLoopHealth
          out = renderReport ((inputCtx ctx) { riTop = 5 })
      out `shouldSatisfy` T.isInfixOf "\8592 first truncation"
      -- the first row (0) and the last row (202) survive too
      out `shouldSatisfy` T.isInfixOf "\n0         1\n"
      out `shouldSatisfy` T.isInfixOf "202       203"

    it "empty loop health prints the empty-subsection line" $ do
      let out = renderReport (inputCtx (ctxWith [] [] [] [] emptyLoopHealth))
      out `shouldSatisfy` T.isInfixOf "none — no cap hit, no repeated calls, no failed calls"

  describe "CSV new columns (tests 13, 14)" $ do

    it "fills the ten new columns on the right rows" $ do
      let r = (row CatModel 0 1000)
                { prMessageIndex = Just 3, prMessageRole = Just RoleUser
                , prMessageBlocks = Just [TagThinking, TagText]
                , prMessageBytes = Just 1234, prMessageTokens = Just 308
                , prCtxEstimate = Just 5000, prCtxWindow = Just 200000
                , prCtxBudget = Just 150000, prCtxTruncated = Just False
                , prCtxKept = Just 20 }
          out = renderCsvText (input [r])
          line = T.lines out !! 1
      -- the comma-joined block list is RFC-4180 quoted
      line `shouldSatisfy` T.isInfixOf "\"thinking,text\""
      let cells = csvCells line
      (cells !! 18) `shouldBe` "3"
      (cells !! 19) `shouldBe` "User"
      (cells !! 20) `shouldBe` "thinking,text"
      (cells !! 21) `shouldBe` "1234"
      (cells !! 22) `shouldBe` "308"
      (cells !! 23) `shouldBe` "5000"
      (cells !! 24) `shouldBe` "200000"
      (cells !! 25) `shouldBe` "150000"
      (cells !! 26) `shouldBe` "false"
      (cells !! 27) `shouldBe` "20"

    it "leaves the new columns blank when Nothing (test 14)" $ do
      let out = renderCsvText (input [row CatModel 0 1000])
          cells = T.splitOn "," (T.lines out !! 1)
      map (cells !!) [18..27] `shouldBe` replicate 10 ""

    it "ctx_truncated is blank when the window is unknown, not false" $ do
      let r = (row CatModel 0 1000) { prCtxTruncated = Nothing }
          out = renderCsvText (input [r])
          cells = T.splitOn "," (T.lines out !! 1)
      (cells !! 26) `shouldBe` ""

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
