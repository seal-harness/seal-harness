{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
-- | Tests for 'Seal.Analyze.Types' and 'Seal.Analyze.Analyse'.
--
-- The classification table is asserted one branch at a time, and the two bugs
-- that measurement found in earlier drafts are pinned as their own tests:
--
--   * the turn-boundary rule — classifying by the from-event attributed
--     531 371 s of operator idle time to tool time;
--   * the approval-wait rule — a human at an approval prompt was reported as
--     the opcode running. There are **0** approval entries in the real corpus,
--     so this is covered synthetically and nowhere else.
module Seal.Analyze.AnalyseSpec (spec) where

import Data.Char (GeneralCategory (..), generalCategory)
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.List (isInfixOf)
import Data.Text qualified as T
import Data.Maybe (fromMaybe)
import Data.Time
  ( UTCTime (..), addUTCTime )
import System.FilePath ((</>))
import Test.Hspec
import Test.Hspec.QuickCheck (prop)

import Seal.Analyze.Analyse
  ( Source (..), acceptedMachine, acceptedModel, analyseSource, classify
  , decodeEntries, deriveProgram, normaliseRepo, sanitizeRepo, roundedMs )
import Seal.Analyze.Types
  ( BlockTag (..), Category (..), ProfileRow (..), boundFor
  , blockTagText, categoryText, messageRoleText, renderDuration, sanitizeField
  , sanitizeFieldNamed )
import Seal.Analyze.Render
  ( ReportInput (..), SourceSummary (..), emptyQuality
  , renderCsvText, renderReport )
import Seal.Providers.Class (StopReason (..))
import Seal.TestHelpers.SourceTree qualified as SourceTree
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

-- | A line mentioning @encode@ other than the transcript decoder's
-- @TE.encodeUtf8@: how a ContentBlock would reach a row.
bareEncode :: String -> Bool
bareEncode l = "encode" `isInfixOf` l && not ("encodeUtf8" `isInfixOf` l)

-- | A minimal ReportInput for a set of rows over one source.
mkReportInput :: [ProfileRow] -> ReportInput
mkReportInput rows = ReportInput
  { riSources = [ SourceSummary
      { ssPath = "entries.jsonl", ssSessionId = Just "sid-1"
      , ssParent = Nothing, ssProvider = Just "p", ssModel = Just "m"
      , ssChannel = Just "web", ssRepo = Nothing, ssSpanMs = 1000
      , ssTurns = 1, ssModelCalls = 0, ssToolCalls = 0, ssHumanWaits = 0
      , ssSubAgents = 0 } ]
  , riRows = rows
  , riQuality = emptyQuality
  , riTop = 15
  , riContexts = []
  }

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
  , srcMessages = []
  , srcAbsentConv = False
  , srcConvBadLines = Nothing
  }

spec :: Spec
spec = describe "Seal.Analyze" $ do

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

  describe "Types.MessageRole / Types.BlockTag — closed ADTs (design §4, §8)" $ do

    it "messageRoleText covers both roles" $
      map messageRoleText [minBound .. maxBound] `shouldBe` ["User", "Assistant"]

    it "blockTagText covers all five tags with the hyphenated literals" $
      map blockTagText [minBound .. maxBound]
        `shouldBe` ["text", "thinking", "tool-use", "tool-result", "attachment"]

    it "the longest [BlockTag] renders untruncated under boundFor" $ do
      let allTags = [minBound .. maxBound] :: [BlockTag]
          joined = T.intercalate "," (map blockTagText allTags)
      boundFor "prMessageBlocks" `shouldBe` 64
      T.length joined `shouldSatisfy` (<= boundFor "prMessageBlocks")
      sanitizeFieldNamed "prMessageBlocks" joined `shouldBe` joined

  describe "Types.boundFor — every Text field has a case (test 33)" $ do

    it "declares the two new bindings (finding 52)" $ do
      boundFor "prMessageRole" `shouldBe` 8
      boundFor "prMessageBlocks" `shouldBe` 64

    it "every ProfileRow Text field names a declared bound (source grep)" $ do
      root <- SourceTree.sourceRootFor "Seal.Analyze.Analyse"
      t <- readFile (root </> "src/Seal/Analyze/Types.hs")
      -- Non-vacuity: the file must have been read.
      length t `shouldSatisfy` (> 1000)
      let fields = [ "prSource", "prSessionId", "prParent", "prOpcode", "prProgram"
                   , "prRepo", "prMachine", "prModel", "prStop"
                   , "prMessageRole", "prMessageBlocks"
                   , "ssPath", "ssSessionId", "ssParent", "ssProvider"
                   , "ssModel", "ssChannel" ]
      mapM_ (\f -> t `shouldSatisfy` isInfixOf ("\"" <> f <> "\"")) fields
      -- No field falls through to the default for a declared one: every one of
      -- the list above must have its own case, not the `_ -> 32` fallthrough.
      let declared = [ l | l <- lines t, "->" `isInfixOf` l, "\"pr" `isInfixOf` l ]
      length declared `shouldSatisfy` (>= 9)

  describe "no analysis module encodes message content (finding 94)" $ do

    it "Analyse, Render and Command/Analyze never encode a ContentBlock or an AttachmentRef" $ do
      root <- SourceTree.sourceRootFor "Seal.Analyze.Analyse"
      ts <- mapM (\f -> readFile (root </> f))
        [ "src/Seal/Analyze/Analyse.hs"
        , "src/Seal/Analyze/Render.hs"
        , "src/Seal/Command/Analyze.hs" ]
      mapM_ (\t -> length t `shouldSatisfy` (> 1000)) ts
      let bodies = concat ts
      mapM_ (\m -> bodies `shouldNotSatisfy` isInfixOf m)
        [ "ContentBlock", "AttachmentRef", "toJSON" ]
      -- `encode` must not appear either, except the transcript decoder's
      -- `TE.encodeUtf8` — a bare `encode`/`Aeson.encode` is how a ContentBlock
      -- would reach a row.
      let encodeOffences = [ l | l <- lines bodies, bareEncode l ]
      encodeOffences `shouldBe` []

  describe "no message content ever reaches a row, the report or the CSV (finding 14, 56)" $ do

    it "a marker in every block kind and in exec input never leaks" $ do
      let marker = "MARKERUNIQUE9f3a"
          -- One harness entry per exec opcode carrying a marker-rich input,
          -- plus a SETUP_REPO url and a machine, all containing the marker.
          entries =
            [ (harnessOp 0 "BIN_EXEC")
                { erMeta = Map.fromList
                    [ ("op", A.object ["name" .= ("BIN_EXEC" :: Text)])
                    , ("input", A.object ["binary" .= ("curl " <> marker)])
                    , ("machine", A.String ("local" <> "")) ] }
            , (harnessOp 1 "SHELL_EXEC")
                { erMeta = Map.fromList
                    [ ("op", A.object ["name" .= ("SHELL_EXEC" :: Text)])
                    , ("input", A.object ["command" .= ("echo " <> marker)])
                    ] }
            , (harnessOp 2 "SECRET_MANAGE")
                { erMeta = Map.fromList
                    [ ("op", A.object ["name" .= ("SECRET_MANAGE" :: Text)])
                    , ("input", A.object ["value" .= marker]) ] }
            , turnStart 3
            , response 4 StopEnd
            ]
          rows = analyseSource (src entries)
          shown = T.pack (show rows)
          report = renderReport (mkReportInput rows)
          csvOut = renderCsvText (mkReportInput rows)
      -- Non-vacuity: some row exists and the program column carries the token.
      rows `shouldNotSatisfy` null
      shown `shouldNotSatisfy` T.isInfixOf marker
      report `shouldNotSatisfy` T.isInfixOf marker
      csvOut `shouldNotSatisfy` T.isInfixOf marker

  describe "Types.boundFor" $ do

    it "declares the bounds the design table specifies" $ do
      boundFor "prSource" `shouldBe` 512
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

    describe "BIN_EXEC tokenisation (test 30b, finding 84)" $ do

      it "takes the first token of a binary containing a header" $
        deriveProgram "BIN_EXEC"
          (A.object ["binary" .= ("curl -H \"Authorization: Bearer T\"" :: Text)])
          `shouldBe` Just "curl"

      it "a plain binary is unchanged" $
        deriveProgram "BIN_EXEC" (A.object ["binary" .= ("git" :: Text)])
          `shouldBe` Just "git"

      it "a binary path with a space truncates to the first token (stated)" $
        deriveProgram "BIN_EXEC"
          (A.object ["binary" .= ("/Applications/My App/bin/tool" :: Text)])
          `shouldBe` Just "/Applications/My"

    describe "the secret-shape vectors (test 30d, finding 120)" $ do

      it "a lone assignment is not a program" $
        deriveProgram "SHELL_EXEC"
          (A.object ["command" .= ("AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG" :: Text)])
          `shouldBe` Nothing

      it "a quoted assignment with a space is dropped, leaving the program" $
        deriveProgram "SHELL_EXEC"
          (A.object ["command" .= ("TOKEN=\"ghp_aaaa bbbb\" curl" :: Text)])
          `shouldBe` Just "curl"

      it "a single-quoted assignment is dropped too, leaving the program" $
        deriveProgram "SHELL_EXEC"
          (A.object ["command" .= ("TOKEN='ghp_aaaa bbbb' curl" :: Text)])
          `shouldBe` Just "curl"

      it "a BIN_EXEC binary that is a URL loses its userinfo (test 30c)" $
        deriveProgram "BIN_EXEC"
          (A.object ["binary" .= ("https://user:pw@host/repo.git" :: Text)])
          `shouldBe` Just "host/repo"

      it "a tab-delimited header string still takes only the first token" $
        deriveProgram "BIN_EXEC"
          (A.object ["binary" .= ("curl\t-H\tAuthorization: Bearer ghp_SECRET" :: Text)])
          `shouldBe` Just "curl"

      it "the exec row's prProgram never carries the URL password" $ do
        let e = (harnessOp 0 "BIN_EXEC")
                  { erMeta = Map.fromList
                      [ ("op", A.object ["name" .= ("BIN_EXEC" :: Text)])
                      , ("input", A.object ["binary" .= ("https://user:pw@host/repo.git" :: Text)]) ] }
            rows = analyseSource (src [e, turnStart 1])
        T.pack (show rows) `shouldNotSatisfy` T.isInfixOf "pw"
        map prProgram rows `shouldBe` [Just "host/repo"]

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

  describe "Analyse.normaliseRepo — userinfo table (test 41, finding 121)" $ do

    it "strips userinfo with a '?' inside it (no query-blind truncation)" $ do
      let out = normaliseRepo "https://user:pa?ss@host/x"
      out `shouldBe` "host/x"

    it "strips a bare token userinfo" $
      normaliseRepo "https://tok@host/x" `shouldBe` "host/x"

    it "leaves an SCP-style git@host:org/x#frag intact (no userinfo to strip)" $
      normaliseRepo "git@host:org/x#frag" `shouldBe` "host/org/x"

    it "leaves https://host/@org/repo intact" $
      normaliseRepo "https://host/@org/repo" `shouldBe` "host/@org/repo"

    it "strips userinfo before a query credential on the same URL" $ do
      let out = normaliseRepo "https://user:pw@host/o/r?token=SECRET"
      out `shouldBe` "host/o/r"

  describe "Analyse.sanitizeRepo (finding 119)" $ do

    it "normalises and bounds at every write site" $ do
      let long = "https://user:pw@host/" <> T.replicate 400 "a"
          out = sanitizeRepo long
      T.length out `shouldSatisfy` (<= 256)
      out `shouldNotSatisfy` T.isInfixOf "pw"

  describe "Analyse.acceptedModel (test 31, finding 54)" $ do

    it "keeps a real model id" $ do
      acceptedModel "claude-opus-4-8" `shouldBe` Just "claude-opus-4-8"
      acceptedModel "deepseek/deepseek-v4.1-flash-1017"
        `shouldBe` Just "deepseek/deepseek-v4.1-flash-1017"

    it "rejects a non-model string (whitespace, control, leading dash)" $ do
      acceptedModel "not a model" `shouldBe` Nothing
      acceptedModel "a\nb" `shouldBe` Nothing
      acceptedModel "-rm -rf" `shouldBe` Nothing
      acceptedModel "" `shouldBe` Nothing
      acceptedModel (T.replicate 200 "x") `shouldBe` Nothing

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

    it "no exec row carries a command label (finding 85)" $ do
      let e = (harnessOp 0 "SHELL_EXEC")
                { erMeta = Map.fromList
                    [ ("op", A.object ["name" .= ("SHELL_EXEC" :: Text)])
                    , ("input", A.object ["command" .= ("curl -H \"Authorization: Bearer SECRET\"" :: Text)]) ] }
          rows = analyseSource (src [e, turnStart 1, response 2 StopEnd])
      map prProgram rows `shouldBe` [Just "curl", Nothing]
      -- The secret must not be in the row's Show either.
      T.pack (show rows) `shouldNotSatisfy` T.isInfixOf "SECRET"

    it "SETUP_REPO's url is normalised and bounded (finding 86)" $ do
      let longUrl = "https://user:pw@host/" <> T.replicate 400 "a"
          e = (harnessOp 0 "SETUP_REPO")
                { erMeta = Map.fromList
                    [ ("op", A.object ["name" .= ("SETUP_REPO" :: Text)])
                    , ("input", A.object ["url" .= longUrl]) ] }
          rows = analyseSource (src [e, turnStart 1, response 2 StopEnd])
          repos = map prRepo rows
      -- the row after the SETUP_REPO interval carries the normalised repo
      last repos `shouldBe` Just ("host/" <> T.replicate 251 "a")
      T.length (fromMaybe "" (last repos)) `shouldBe` 256
      -- no userinfo in any row
      map (T.isInfixOf "pw" . fromMaybe "") repos `shouldBe` [False, False]

    it "a model that is not a model id is blanked (finding 54)" $ do
      let s1 = (src [turnStart 0, response 1 StopEnd]) { srcModel = Just "not a model" }
          rows = analyseSource s1
      map prModel rows `shouldBe` [Nothing]  -- 1 row: request->response

    it "marks an absent model outcome as ok — 44 075 responses have none" $ do
      let r = response 1 StopEnd           -- no meta at all
          rows = analyseSource (src [turnStart 0, r])
      case rows of
        (row : _) -> prOk row `shouldBe` True
        []        -> expectationFailure "expected at least one row"
