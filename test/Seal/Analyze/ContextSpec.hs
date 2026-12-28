{-# LANGUAGE OverloadedStrings #-}
-- | Tests for 'Seal.Analyze.Context' (design §3, §9 tests 4–12, 34–38).
module Seal.Analyze.ContextSpec (spec) where

import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime (..), addUTCTime)
import Test.Hspec

import Seal.Analyze.Context
import Seal.Analyze.Types (BlockTag (..), MessageRole (..), blockTagText)
import Seal.Core.Types (ModelId (..))
import Seal.Providers.Class
import Seal.Transcript.Entries
  ( EnvelopeDelta (..), EntryKind (..), EntryRecord (..) )

t0 :: UTCTime
t0 = UTCTime (read "2026-12-06") 0

at :: Int -> UTCTime
at n = addUTCTime (fromIntegral n) t0

mk :: EntryKind -> Int -> EntryRecord
mk k n = EntryRecord
  { erId = "", erTimestamp = at n, erKind = k, erConvLen = 0
  , erEnvelope = Nothing, erUsage = Nothing, erStop = Nothing
  , erDurationMs = Nothing, erHarness = Nothing, erCorrelation = Nothing
  , erMeta = Map.empty }

envFull :: Text -> EntryRecord -> EntryRecord
envFull model e = e
  { erEnvelope = Just (EnvelopeDelta (Just (ModelId model))
                       (Just (Just "sys")) (Just []) (Just ToolAuto)
                       (Just 1000)) }

harnessInv :: Int -> Text -> A.Value -> EntryRecord
harnessInv n op input = (mk EKHarness n)
  { erMeta = Map.fromList
      [ ("op", A.object ["name" .= op])
      , ("input", input) ] }

harnessResult :: Int -> Text -> A.Value -> EntryRecord
harnessResult n op input = (mk EKHarness n)
  { erMeta = Map.fromList
      [ ("op", A.object ["name" .= op])
      , ("input", input)
      , ("result", A.object ["ok" .= True]) ] }

spec :: Spec
spec = describe "Seal.Analyze.Context" $ do

  describe "message ledger (test 4)" $ do

    it "mrEstTokens is the loop's own estimateTokenCount on one message" $ do
      -- 400 chars of text -> 100 tokens by the loop's chars/4 rule.
      let m = Message User [CbText (T.replicate 400 "a")]
          r = analyseContext "anthropic" [] [m]
      case ctxMessages r of
        [row] -> mrEstTokens row `shouldBe` 100
        []    -> expectationFailure "no ledger row"
        _     -> expectationFailure "more than one row"

    it "carries the role, the block tags, and the byte count" $ do
      let m = Message Assistant [CbThinking "abc", CbText "de"]
          r = analyseContext "anthropic" [] [m]
      case ctxMessages r of
        (row : _) -> do
          mrRole row `shouldBe` RoleAssistant
          mrBlocks row `shouldBe` [TagThinking, TagText]
          mrBytes row `shouldBe` 5
        [] -> expectationFailure "no ledger row"

    it "indexes messages from 0" $ do
      let ms = [Message User [CbText "a"], Message Assistant [CbText "b"]]
          r = analyseContext "anthropic" [] ms
      map mrIndex (ctxMessages r) `shouldBe` [0, 1]

  describe "attribution (test 5)" $ do

    it "a harness convLen = 1 owns message 0 (the SETUP_REPO case)" $ do
      let h = (mk EKHarness 0) { erConvLen = 1 }
          req = envFull "m" (mk EKRequest 1) { erConvLen = 1 }
      map fst (attributeMessages [h, req]) `shouldBe` [0]

    it "a request convLen = k advances the cursor" $ do
      let req = envFull "m" (mk EKRequest 0) { erConvLen = 3 }
      map fst (attributeMessages [req]) `shouldBe` [0, 1, 2]

    it "convLen = 0 owns none (the preamble)" $
      map fst (attributeMessages [envFull "m" (mk EKRequest 0)]) `shouldBe` []

    it "a cursor behind the written count never rewinds" $ do
      let req = envFull "m" (mk EKRequest 0) { erConvLen = 5 }
          notice = (mk EKHarness 1) { erConvLen = 2 }
      length (attributeMessages [req, notice]) `shouldBe` 7

  describe "block-kind table (test 7)" $ do

    it "aggregates bytes and tokens by tag, largest first" $ do
      let ms = [ Message User [CbThinking (T.replicate 400 "x")]
               , Message Assistant [CbText "hi"] ]
          r = analyseContext "anthropic" [] ms
          kinds = ctxKinds r
      case kinds of
        (first : _) -> krName first `shouldBe` "thinking"
        [] -> expectationFailure "no kind rows"

    it "adds system and tool-definitions from the first envelope" $ do
      let req = envFull "m" (mk EKRequest 0) { erConvLen = 0 }
          r = analyseContext "anthropic" [req] []
      map krName (ctxKinds r) `shouldSatisfy` (\ns -> "system" `elem` ns && "tool-definitions" `elem` ns)

    it "every block tag renders as its hyphenated literal" $
      map blockTagText [minBound .. maxBound]
        `shouldBe` ["text", "thinking", "tool-use", "tool-result", "attachment"]

  describe "truncation replay (test 9)" $ do

    it "a fitting session yields all trTruncated = False" $ do
      let req = envFull "m" (mk EKRequest 0) { erConvLen = 1 }
          ms = [Message User [CbText "hello"]]
          r = analyseContext "anthropic" [req] ms
      map trTruncated (ctxTruncations r) `shouldBe` [False]

    it "excludes the convLen = 0 preamble and counts it (test 6)" $ do
      let pre = envFull "m" (mk EKRequest 0) { erConvLen = 0 }
          req = envFull "m" (mk EKRequest 1) { erConvLen = 1 }
          r = analyseContext "anthropic" [pre, req] [Message User [CbText "x"]]
      length (ctxTruncations r) `shouldBe` 1
      ctxPreambleCount r `shouldBe` 1

  describe "loop health (test 10)" $ do

    it "two max_turns responses yield two indices" $ do
      let resp1 = (mk EKResponse 1) { erMeta = Map.fromList [("outcome", A.String "max_turns")], erConvLen = 5 }
          resp2 = (mk EKResponse 2) { erMeta = Map.fromList [("outcome", A.String "max_turns")], erConvLen = 9 }
          r = analyseContext "m" [resp1, resp2] []
      lhMaxTurns (ctxLoopHealth r) `shouldBe` [5, 9]

    it "3 identical invocations yield lhRepeatExtra == 2" $ do
      let v = A.object ["a" .= (1 :: Int)]
          es = [harnessInv 0 "SHELL_EXEC" v, harnessInv 1 "SHELL_EXEC" v, harnessInv 2 "SHELL_EXEC" v]
          r = analyseContext "m" es []
      lhRepeatExtra (ctxLoopHealth r) `shouldBe` 2

    it "a result entry with the same input adds nothing" $ do
      let v = A.object ["a" .= (1 :: Int)]
          es = [harnessInv 0 "SHELL_EXEC" v, harnessResult 1 "SHELL_EXEC" v]
          r = analyseContext "m" es []
      lhRepeatExtra (ctxLoopHealth r) `shouldBe` 0

    it "an error on the invocation does not exclude it" $ do
      let v = A.object ["a" .= (1 :: Int)]
          e1 = (harnessInv 0 "SHELL_EXEC" v) { erMeta = Map.insert "error" (A.String "boom") (erMeta (harnessInv 0 "SHELL_EXEC" v)) }
          e2 = harnessInv 1 "SHELL_EXEC" v
          r = analyseContext "m" [e1, e2] []
      lhRepeatExtra (ctxLoopHealth r) `shouldBe` 1

    it "a different input is not a repeat" $ do
      let es = [ harnessInv 0 "SHELL_EXEC" (A.object ["a" .= (1 :: Int)])
               , harnessInv 1 "SHELL_EXEC" (A.object ["a" .= (2 :: Int)]) ]
          r = analyseContext "m" es []
      lhRepeatExtra (ctxLoopHealth r) `shouldBe` 0

    it "failed calls are counted by opcode" $ do
      let e1 = (harnessInv 0 "FILE_READ" (A.object []))
                 { erMeta = Map.insert "error" (A.String "x") (erMeta (harnessInv 0 "FILE_READ" (A.object []))) }
          r = analyseContext "m" [e1] []
      lhFailedByOp (ctxLoopHealth r) `shouldBe` [("FILE_READ", 1)]

  describe "calibration (test 8)" $ do

    it "pairs a response with its preceding request only when no response intervened" $ do
      let req = (envFull "m" (mk EKRequest 0)) { erConvLen = 1 }
          resp = (mk EKResponse 1) { erUsage = Just (Usage 100 10) }
          r = analyseContext "anthropic" [req, resp] [Message User [CbText "hi"]]
      length (ctxCalibration r) `shouldBe` 1
      case ctxCalibration r of
        (c : _) -> crRecorded c `shouldBe` 100
        []      -> expectationFailure "no calibration row"

    it "a response with no usage yields no CalibRow" $ do
      let req = (envFull "m" (mk EKRequest 0)) { erConvLen = 1 }
          resp = mk EKResponse 1
          r = analyseContext "anthropic" [req, resp] [Message User [CbText "hi"]]
      ctxCalibration r `shouldBe` []

    it "anchors on the previous response when the envelope matches" $ do
      let m0 = Message User [CbText (T.replicate (260000 * 4) "a")]
          m1 = Message Assistant [CbThinking (T.replicate (600000 * 4) "t")]
          m2 = Message Assistant [CbText "ok"]
          req1 = (envFull "deepseek-v4" (mk EKRequest 0)) { erConvLen = 2 }
          resp1 = (mk EKResponse 1)
            { erUsage = Just (Usage 264000 10), erConvLen = 3 }
          req2 = (envFull "deepseek-v4" (mk EKRequest 2)) { erConvLen = 3 }
          resp2 = (mk EKResponse 3)
            { erUsage = Just (Usage 264010 10), erConvLen = 3 }
          r = analyseContext "anthropic" [req1, resp1, req2, resp2] [m0, m1, m2]
      case ctxCalibration r of
        (_ : c2 : _) -> do
          crAnchored c2 `shouldBe` True
          crTruncated c2 `shouldBe` False
          -- crEstimate stays the from-scratch estimate, not the anchored figure
          crEstimate c2 `shouldSatisfy` (> 800000)
          crFull c2 `shouldSatisfy` (< 300000)
        other -> expectationFailure ("expected two calibration rows, got "
                                       <> show (length other))
      map trTruncated (ctxTruncations r) `shouldBe` [True, False]

  describe "the module is pure (guarded separately)" $ do

    it "repeats group on canonicalKey per opcode, never emitting the key" $ do
      let v = A.object ["secret" .= ("TOKEN-VALUE-9f3a" :: Text)]
          es = [harnessInv 0 "SECRET_MANAGE" v, harnessInv 1 "SECRET_MANAGE" v]
          r = analyseContext "m" es []
          shown = T.pack (show (ctxLoopHealth r))
      -- The opcode + counts are emitted; the key (and therefore the value) is not.
      lhRepeats (ctxLoopHealth r) `shouldBe` [("SECRET_MANAGE", 2, 1)]
      shown `shouldNotSatisfy` T.isInfixOf "TOKEN-VALUE-9f3a"
