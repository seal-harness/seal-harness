{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
-- | Tests for 'Seal.Profile.Types' and 'Seal.Profile.Analyse'.
--
-- The classification table is asserted one branch at a time, and the two bugs
-- that measurement found in earlier drafts are pinned as their own tests:
--
--   * the turn-boundary rule — classifying by the from-event attributed
--     531 371 s of operator idle time to tool time;
--   * the approval-wait rule — a human at an approval prompt was reported as
--     the opcode running. There are **0** approval entries in the real corpus,
--     so this is covered synthetically and nowhere else.
module Seal.Profile.AnalyseSpec (spec) where

import Data.Char (GeneralCategory (..), generalCategory)
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time
  ( UTCTime (..), addUTCTime )
import Test.Hspec
import Test.Hspec.QuickCheck (prop)

import Seal.Profile.Analyse
  ( Source (..), acceptedMachine, analyseSource, classify, decodeEntries
  , deriveProgram, normaliseRepo, roundedMs )
import Seal.Profile.Types
  ( Category (..), ProfileRow (..), boundFor, categoryText, labelBound, mkLabel
  , renderDuration, sanitizeField )
import Seal.Providers.Class (StopReason (..))
import Seal.TestHelpers.Arbitrary ()  -- Arbitrary Text instance
import Seal.Transcript.Entries
  ( EntryKind (..), EntryRecord (..), emptyEnvelopeDelta )

-- | True for a character the sanitiser must keep: no newline, and no Cc, Cf,
-- Zl or Zp (design §8).
clean :: Char -> Bool
clean c = c /= '\n' && c /= '\r'
  && generalCategory c `notElem`
       [ Control, Format, LineSeparator, ParagraphSeparator ]

t0 :: UTCTime
t0 = UTCTime (read "2026-12-06") 0

at :: Int -> UTCTime
at n = addUTCTime (fromIntegral n) t0

-- | A minimal entry. Only the fields 'classify' and 'analyseSource' read are
-- set by callers; everything else is a neutral default.
mk :: EntryKind -> Int -> EntryRecord
mk k n = EntryRecord
  { erId = ""
  , erTimestamp = at n
  , erKind = k
  , erConvLen = 0
  , erEnvelope = Nothing
  , erUsage = Nothing
  , erStop = Nothing
  , erDurationMs = Nothing
  , erHarness = Nothing
  , erCorrelation = Nothing
  , erMeta = Map.empty
  }

-- | A request that opens a turn (carries an envelope).
turnStart :: Int -> EntryRecord
turnStart n = (mk EKRequest n) { erEnvelope = Just delta }
  where delta = emptyEnvelopeDelta

contRequest :: Int -> EntryRecord
contRequest = mk EKRequest

response :: Int -> StopReason -> EntryRecord
response n s = (mk EKResponse n) { erStop = Just s }

harnessOp :: Int -> Text -> EntryRecord
harnessOp n op = (mk EKHarness n)
  { erMeta = Map.fromList [("op", A.object ["name" .= op])] }

harnessApproval :: Int -> Text -> EntryRecord
harnessApproval n op = (mk EKHarness n)
  { erMeta = Map.fromList
      [ ("op", A.object ["name" .= op])
      , ("approval", A.object ["scope" .= ("once" :: Text)])
      ] }

src :: [EntryRecord] -> Source
src es = Source
  { srcPath = "entries.jsonl"
  , srcSessionId = Nothing
  , srcParent = Nothing
  , srcProvider = Nothing
  , srcModel = Just "model-x"
  , srcChannel = Nothing
  , srcRepo = Nothing
  , srcEntries = es
  , srcBadLines = 0
  }

spec :: Spec
spec = describe "Seal.Profile" $ do

  describe "Types.sanitizeField (design §8)" $ do

    it "replaces newlines so a value cannot forge a report line" $
      sanitizeField 64 "make\n\nData quality: 0 unattributed"
        `shouldBe` "make  Data quality: 0 unattributed"

    it "replaces carriage returns too" $
      sanitizeField 64 "a\rb" `shouldBe` "a b"

    it "drops Cc (control), including ESC" $
      sanitizeField 64 "ok\ESC[31mred" `shouldBe` "ok[31mred"

    it "drops Cf (bidi/format), including U+202E and U+200B" $
      sanitizeField 64 "ab\x202E\&cd\x200B\&ef" `shouldBe` "abcdef"

    it "drops Zl/Zp separators (U+2028, U+2029)" $
      sanitizeField 64 "a\x2028\&b\x2029\&c" `shouldBe` "abc"

    it "caps the length at the given bound" $
      T.length (sanitizeField 8 "abcdefghijklmno") `shouldBe` 8

    prop "output has no Cc/Cf/Zl/Zp, no newline, and respects the bound" $
      \(t :: Text) (b :: Int) ->
        let b' = abs b `mod` 200
            out = sanitizeField b' t
        in T.all clean out && T.length out <= b'

    prop "is idempotent" $ \(t :: Text) (b :: Int) ->
      let b' = abs b `mod` 200
      in sanitizeField b' (sanitizeField b' t) == sanitizeField b' t

  describe "Types.mkLabel (operator amendment)" $ do

    it "appends an ellipsis only when the cut bit, staying within 60" $ do
      let out = mkLabel (T.replicate 100 "x")
      T.length out `shouldBe` 60
      T.takeEnd 1 out `shouldBe` "\8230"

    it "leaves a short command unchanged and unmarked" $
      mkLabel "make check" `shouldBe` "make check"

    it "uses only the first line" $
      mkLabel "make check\nrm -rf /" `shouldBe` "make check"

  describe "Types.boundFor" $ do

    it "declares the bounds the design table specifies" $ do
      boundFor "prSource" `shouldBe` 512
      boundFor "prLabel" `shouldBe` labelBound
      boundFor "prMachine" `shouldBe` 64

    it "gives an undeclared field the smallest bound rather than none" $
      boundFor "prNotAField" `shouldBe` 32

  describe "Types.categoryText" $ do

    it "uses the hyphenated literals the CSV and report share" $
      map categoryText [CatModel, CatTool, CatHumanWait, CatBetweenTurns, CatUnaccounted]
        `shouldBe` ["model", "tool", "human-wait", "between-turns", "unaccounted"]

  describe "Types.renderDuration" $ do

    it "renders hours, minutes and seconds above an hour" $
      renderDuration 3872000 `shouldBe` "01h 04m 32s"

    it "renders minutes and tenths above a minute" $
      renderDuration 272100 `shouldBe` "4m 32.1s"

    it "renders seconds and tenths above a second" $
      renderDuration 43210 `shouldBe` "43.2s"

    it "renders sub-second values in milliseconds" $
      renderDuration 432 `shouldBe` "432ms"

    it "never renders a negative duration" $
      renderDuration (-5) `shouldBe` "0.0ms"

  describe "Analyse.decodeEntries" $ do

    it "counts undecodable lines instead of dropping them silently" $ do
      let good = T.concat
            [ "{\"id\":\"\",\"ts\":\"2026-01-01T00:00:00Z\","
            , "\"kind\":\"harness\",\"convLen\":0}" ]
          (es, bad) = decodeEntries (good <> "\nnot json\n")
      (length es, bad) `shouldBe` (1, 1)

    it "empty input yields nothing to report" $
      decodeEntries "" `shouldBe` ([], 0)

  describe "Analyse.classify (design §2.1)" $ do

    it "rule 1: a turn start at the to-event wins — the 531 371 s bug" $
      classify (harnessOp 1 "SHELL_EXEC") (turnStart 2) `shouldBe` CatBetweenTurns

    it "rule 1: request(env) -> request(env) is between-turns" $
      classify (turnStart 1) (turnStart 2) `shouldBe` CatBetweenTurns

    it "rule 2: response(StopToolUse) -> approval is human-wait, not tool" $
      classify (response 1 StopToolUse) (harnessApproval 2 "SHELL_EXEC")
        `shouldBe` CatHumanWait

    it "rule 2: an approval entry -> its invocation is human-wait (from-end)" $
      classify (harnessApproval 1 "SHELL_EXEC") (harnessOp 2 "SHELL_EXEC")
        `shouldBe` CatHumanWait

    it "rule 2: the common shape — a prior op result -> approval is human-wait" $
      classify (harnessOp 1 "FILE_READ") (harnessApproval 2 "SHELL_EXEC")
        `shouldBe` CatHumanWait

    it "rule 3: request -> response is model" $
      classify (turnStart 1) (response 2 StopEnd) `shouldBe` CatModel

    it "rule 3: a continuation request -> response is model" $
      classify (contRequest 1) (response 2 StopEnd) `shouldBe` CatModel

    it "rule 3: request -> request with no response is unaccounted" $
      classify (contRequest 1) (contRequest 2) `shouldBe` CatUnaccounted

    it "rule 3: response(StopToolUse) -> harness is tool" $
      classify (response 1 StopToolUse) (harnessOp 2 "FILE_READ") `shouldBe` CatTool

    it "rule 3: response(StopEnd) -> harness is between-turns, not tool" $
      classify (response 1 StopEnd) (harnessOp 2 "FILE_READ")
        `shouldBe` CatBetweenTurns

    it "rule 3: harness with an op is tool" $
      classify (harnessOp 1 "FILE_READ") (harnessOp 2 "FILE_READ") `shouldBe` CatTool

    it "rule 3: ASK_HUMAN is human-wait" $
      classify (harnessOp 1 "ASK_HUMAN") (harnessOp 2 "FILE_READ")
        `shouldBe` CatHumanWait

  describe "the two approval shapes, as one sequence (design §9 test 6)" $ do

    it "request -> response -> approval -> invocation is model, human-wait, human-wait" $
      let es = [ turnStart 0, response 1 StopToolUse
               , harnessApproval 2 "SHELL_EXEC", harnessOp 3 "SHELL_EXEC" ]
      in zipWith classify es (drop 1 es)
           `shouldBe` [CatModel, CatHumanWait, CatHumanWait]

  describe "Analyse.deriveProgram" $ do

    it "takes a BIN_EXEC's binary" $
      deriveProgram "BIN_EXEC" (A.object ["binary" .= ("git" :: Text)])
        `shouldBe` Just "git"

    it "strips a leading cd &&" $
      deriveProgram "SHELL_EXEC"
        (A.object ["command" .= ("cd /x && make check" :: Text)])
        `shouldBe` Just "make"

    it "strips a leading subshell" $
      deriveProgram "SHELL_EXEC"
        (A.object ["command" .= ("(make check > f 2>&1; true)" :: Text)])
        `shouldBe` Just "make"

    it "strips leading VAR=value assignments" $
      deriveProgram "SHELL_EXEC"
        (A.object ["command" .= ("VAR=1 timeout 600 nix develop" :: Text)])
        `shouldBe` Just "timeout"

    it "returns nothing for a bare cd" $
      deriveProgram "SHELL_EXEC" (A.object ["command" .= ("cd /x" :: Text)])
        `shouldBe` Nothing

    it "reads no input for a non-exec opcode" $
      deriveProgram "FILE_READ" (A.object ["binary" .= ("git" :: Text)])
        `shouldBe` Nothing

  describe "Analyse.normaliseRepo" $ do

    it "normalises the three spellings of one repo to the same value" $ do
      let a = normaliseRepo "https://github.com/o/r.git"
          b = normaliseRepo "git@github.com:o/r.git"
          c = normaliseRepo "github.com/o/r"
      a `shouldBe` b
      b `shouldBe` c

    it "strips a credential-bearing query parameter" $
      normaliseRepo "https://host/o/r?private_token=SECRET"
        `shouldNotSatisfy` T.isInfixOf "SECRET"

    it "strips userinfo" $
      normaliseRepo "https://user:token@host/o/r"
        `shouldNotSatisfy` T.isInfixOf "token"

  describe "Analyse.acceptedMachine" $ do

    it "keeps the reserved literal local (21 295/21 295 real values)" $
      acceptedMachine "local" `shouldBe` Just "local"

    it "keeps a valid machine name" $
      acceptedMachine "arrakis" `shouldBe` Just "arrakis"

    it "rejects the raw string from the resolution-failure path" $
      acceptedMachine "not a valid name!" `shouldBe` Nothing

  describe "Analyse.analyseSource" $ do

    it "partitions the span exactly — durations telescope" $ do
      let es = [ turnStart 0, response 1 StopToolUse, harnessOp 2 "FILE_READ"
               , response 3 StopToolUse, harnessOp 4 "BIN_EXEC"
               , turnStart 6 ]
          rows = analyseSource (src es)
          total = sum (map prDurationMs rows)
          spanMs = fromIntegral (roundedMs (at 6) - roundedMs (at 0))
      total `shouldBe` spanMs

    it "folds pre-anchor intervals into turn 1 and numbers turns from 1" $ do
      let es = [ harnessOp 0 "SETUP_REPO", turnStart 1, response 2 StopEnd ]
          rows = analyseSource (src es)
      map prTurn rows `shouldBe` [1, 1]
      minimum (map prTurn rows) `shouldBe` 1

    it "attributes tool intervals to the opcode that ran" $ do
      let es = [ response 0 StopToolUse, harnessOp 1 "FILE_READ", turnStart 2 ]
          rows = analyseSource (src es)
      map prCategory rows `shouldBe` [CatTool, CatBetweenTurns]

    it "a zero-event source yields zero rows" $
      analyseSource (src []) `shouldBe` []

    it "keeps local in the machine column rather than blanking it" $ do
      let e = (harnessOp 0 "FILE_READ")
                { erMeta = Map.fromList
                    [ ("op", A.object ["name" .= ("FILE_READ" :: Text)])
                    , ("machine", A.String "local") ] }
          rows = analyseSource (src [e, turnStart 1])
      map prMachine rows `shouldBe` [Just "local"]

    it "marks an absent model outcome as ok — 44 075 responses have none" $ do
      let r = response 1 StopEnd           -- no meta at all
          rows = analyseSource (src [turnStart 0, r])
      case rows of
        (row : _) -> prOk row `shouldBe` True
        []        -> expectationFailure "expected at least one row"
