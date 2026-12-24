{-# LANGUAGE OverloadedStrings #-}
-- | Rendering: profile rows in, the text report or the CSV out. Pure — the
-- same rows always render to the same bytes (design §7).
--
-- The two output shapes live in one module because they must agree on three
-- things: the category literals, the blank-vs-unknown convention, and the
-- reported-span denominator. Keeping them together makes divergence a
-- compile-time concern rather than a testing-time one.
module Seal.Analyze.Render
  ( ReportInput (..)
  , SourceSummary (..)
  , Quality (..)
  , emptyQuality
  , renderReport
  , renderCsvText
  , renderCsvBuilder
  , reportedSpanMs
  , wallCoveredMs
  , pctText
  , percentile
  ) where

import Data.ByteString (ByteString)
import Data.ByteString.Builder (Builder, charUtf8, toLazyByteString)
import Data.ByteString.Lazy qualified as BL
import Data.List (sortOn)
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Ord (Down (..))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime, defaultTimeLocale, diffUTCTime, formatTime)
import Numeric (showFFloat)

import Seal.Analyze.Context (ContextResult (..))
import Seal.Analyze.Types
  ( Category (..), ProfileRow (..), categoryText, csvNeutralise, renderDuration )

-- | Per-source figures for the header.
data SourceSummary = SourceSummary
  { ssPath       :: !Text
  , ssSessionId  :: !(Maybe Text)
  , ssParent     :: !(Maybe Text)
  , ssProvider   :: !(Maybe Text)
  , ssModel      :: !(Maybe Text)
  , ssChannel    :: !(Maybe Text)
  , ssRepo       :: !(Maybe Text)
  , ssSpanMs     :: !Int
  , ssTurns      :: !Int
  , ssModelCalls :: !Int
  , ssToolCalls  :: !Int
  , ssHumanWaits :: !Int
  , ssSubAgents  :: !Int
  } deriving stock (Eq, Show)

-- | The data-quality counters (design §5.1 §8). Two are flags rather than
-- counts, and either keeps the block from collapsing.
data Quality = Quality
  { qUnattributed     :: !Int
  , qBadLines         :: !Int
  , qUnpairedRequests :: !Int
  , qSubAgentSources  :: !Int
  , qSealLogPresent   :: !Bool
  , qHadSession       :: !Bool
  , qProgramParseFail :: !Int
  , qMachineRejected  :: !Int
  , qConvAbsent       :: !Int   -- ^ session directories with no conversation.jsonl
  , qNoReplay         :: !Int   -- ^ requests that could not be replayed (absent/unknown envelope)
  } deriving stock (Eq, Show)

emptyQuality :: Quality
emptyQuality = Quality
  { qUnattributed = 0
  , qBadLines = 0
  , qUnpairedRequests = 0
  , qSubAgentSources = 0
  , qSealLogPresent = True
  , qHadSession = True
  , qProgramParseFail = 0
  , qMachineRejected = 0
  , qConvAbsent = 0
  , qNoReplay = 0
  }

-- | Everything the report needs.
data ReportInput = ReportInput
  { riSources :: ![SourceSummary]
  , riRows    :: ![ProfileRow]
  , riQuality :: !Quality
  , riTop     :: !Int
  -- | The per-source context results (design §5.1): the three new sections
  -- render from these. Empty when no conversation.jsonl was available.
  , riContexts :: ![(Text, ContextResult)]
  } deriving stock (Eq, Show)

-- | The denominator: the sum, over **non-sub-agent** sources, of each source's
-- span. This is exactly what the CSV's @duration_ms@ column totals after
-- filtering @parent_session_id = ""@, which is what makes constraint 5 and
-- Done-when 2 mechanically checkable.
reportedSpanMs :: ReportInput -> Int
reportedSpanMs ri = sum [ ssSpanMs s | s <- riSources ri, isNothing (ssParent s) ]

-- | Wall clock covered: @max end - min start@ across **all** sources, children
-- included. Answers "how long was this sitting on my machine", which is a
-- different question from the reported span, and it is never a denominator.
wallCoveredMs :: ReportInput -> Int
wallCoveredMs ri = case riRows ri of
  [] -> 0
  rs -> let starts = map prStart rs
            ends   = map prEnd rs
            lo     = minimum starts
            hi     = maximum ends
        in max 0 (round (realToFrac (diffUTCTime hi lo) * 1000 :: Double))

-- | Rows from non-sub-agent sources: what the totals and the §2–§6 tables
-- cover. A child's rows are in the CSV (marked) but never in these totals,
-- which is operator decision 2.
parentRows :: ReportInput -> [ProfileRow]
parentRows ri = [ r | r <- riRows ri, isNothing (prParent r) ]

subAgentRows :: ReportInput -> [ProfileRow]
subAgentRows ri = [ r | r <- riRows ri, isJust (prParent r) ]

-- | A percentage of the reported span, or an em dash when it is zero.
pctText :: Int -> Int -> Text
pctText total denominator
  | denominator <= 0 = "\8212"
  | otherwise =
      T.pack (showFFloat (Just 1)
                (100 * fromIntegral total / fromIntegral denominator :: Double) "")
        <> "%"

-- | Nearest-rank percentile: the @k@th percentile is the value at rank
-- @ceil(k/100 * n)@ in the sorted list. Nearest-rank is chosen deliberately —
-- the result is always a duration that actually occurred, which is what an
-- operator comparing against a build log wants. Interpolation would invent a
-- number nothing ever took.
percentile :: Int -> [Int] -> Int
percentile _ [] = 0
percentile k xs =
  let s    = sortOn id xs
      n    = length s
      rank = max 1 (ceiling (fromIntegral k * fromIntegral n / 100 :: Double))
      idx  = min (n - 1) (rank - 1)
  in s !! idx

-- | Render the whole text report.
renderReport :: ReportInput -> Text
renderReport ri = T.unlines . concat $
  [ headerSection ri
  , categorySection ri
  , opcodeSection ri
  , programSection ri
  , slowestSection ri
  , repoSection ri
  , subAgentSection ri
  , qualitySection ri
  ]

-- ── §1 header ───────────────────────────────────────────────────────────

headerSection :: ReportInput -> [Text]
headerSection ri =
  [ "seal analyze"
  , T.replicate 64 "-"
  ]
  <> map sourceLine (riSources ri)
  <> [ ""
     , "reported span " <> renderDuration (reportedSpanMs ri)
         <> " across " <> tshow (length parents) <> " sources (parent only)"
     , "wall clock covered " <> renderDuration (wallCoveredMs ri)
     , "turns " <> tshow (sum (map ssTurns parents))
         <> " | model calls " <> tshow (sum (map ssModelCalls parents))
         <> " | tool calls " <> tshow (sum (map ssToolCalls parents))
         <> " | human-wait " <> tshow (sum (map ssHumanWaits parents))
         <> " | sub-agent transcripts " <> tshow (sum (map ssSubAgents (riSources ri)))
     , "" ]
  where
    parents = [ s | s <- riSources ri, isNothing (ssParent s) ]

    sourceLine s = T.intercalate "  "
      [ ssPath s
      , "session=" <> fromMaybe "unknown" (ssSessionId s)
      , "provider=" <> fromMaybe "unknown" (ssProvider s)
      , "model=" <> fromMaybe "unknown" (ssModel s)
      , "channel=" <> fromMaybe "unknown" (ssChannel s)
      , "repo=" <> fromMaybe "unknown" (ssRepo s)
      , "span=" <> renderDuration (ssSpanMs s)
      ]

-- ── §2 where the time went ──────────────────────────────────────────────

-- | §2 overrides the "omit an empty section" rule: five lines always print.
-- "Where the time went" is the question the report exists to answer, and
-- silently omitting it would read as a bug.
categorySection :: ReportInput -> [Text]
categorySection ri =
  [ "where the time went"
  , pad 14 "category" <> pad 12 "total" <> "pct" ]
  <> map line allCategories
  <> [ "" ]
  where
    rows = parentRows ri
    denominator = reportedSpanMs ri
    allCategories = [minBound .. maxBound] :: [Category]

    line c =
      let t = sum [ prDurationMs r | r <- rows, prCategory r == c ]
      in pad 14 (categoryText c) <> pad 12 (renderDuration t)
           <> pctText t denominator

-- ── §3 by opcode ────────────────────────────────────────────────────────

opcodeSection :: ReportInput -> [Text]
opcodeSection ri =
  if null groups then [] else
    [ "by opcode"
    , pad 22 "opcode" <> pad 8 "count" <> pad 12 "total"
        <> pad 10 "mean" <> pad 10 "p50" <> pad 10 "p95" <> "max" ]
    <> map statLine groups <> [ "" ]
  where
    groups = groupDurations prOpcode [ r | r <- parentRows ri, prCategory r == CatTool ]

-- ── §4 by program ───────────────────────────────────────────────────────

programSection :: ReportInput -> [Text]
programSection ri =
  if null groups then [] else
    [ "by program   (not exec) = non-command calls"
    , pad 22 "program" <> pad 8 "count" <> pad 12 "total"
        <> pad 10 "mean" <> pad 10 "p50" <> pad 10 "p95" <> "max" ]
    <> map statLine ordered <> [ "" ]
  where
    execRows = [ r | r <- parentRows ri, prCategory r == CatTool ]
    groups = groupDurations (Just . fromMaybe "(not exec)" . prProgram) execRows
    -- `(not exec)` last regardless of size, so it never buries a real program.
    ordered = sortOn (\(k, _) -> (k == "(not exec)", negate (totalOf k))) groups
    totalOf k = maybe 0 sum (lookup k groups)

-- ── §5 slowest events ───────────────────────────────────────────────────

slowestSection :: ReportInput -> [Text]
slowestSection ri
  | riTop ri <= 0 = []
  | null rows = []
  | otherwise =
      [ "slowest events"
      , pad 14 "category" <> pad 22 "opcode" <> pad 14 "program"
          <> pad 12 "duration" <> "at" ]
      <> map line top
      <> [ "" ]
  where
    rows = parentRows ri
    top  = take (riTop ri) (sortOn (Down . prDurationMs) rows)
    line r = pad 14 (categoryText (prCategory r))
          <> pad 22 (fromMaybe "-" (prOpcode r))
          <> pad 14 (fromMaybe "-" (prProgram r))
          <> pad 12 (renderDuration (prDurationMs r))
          <> "\8594 " <> isoTime (prStart r)

-- ── §6 by repo ──────────────────────────────────────────────────────────

repoSection :: ReportInput -> [Text]
repoSection ri
  | length distinct <= 1 = []
  | otherwise =
      [ "by repo"
      , pad 34 "repo" <> pad 12 "total" ]
      <> [ pad 34 rp <> renderDuration (totalFor rp) | rp <- distinct ]
      <> [ "" ]
  where
    rows = parentRows ri
    distinct = distinctOfSorted [ fromMaybe "" (prRepo r) | r <- rows, isJust (prRepo r) ]
    totalFor rp = sum [ prDurationMs r | r <- rows, prRepo r == Just rp ]

-- ── §7 by sub-agent ─────────────────────────────────────────────────────

subAgentSection :: ReportInput -> [Text]
subAgentSection ri
  | null subs = []
  | otherwise =
      [ "by sub-agent"
      , "A sub-agent runs alongside its parent. Its time is listed here only;"
      , "it is not included in the totals above." ]
      <> [ pad 34 sid <> renderDuration (totalFor sid) | sid <- distinct ]
      <> [ "" ]
  where
    subs = subAgentRows ri
    distinct = distinctOfSorted [ fromMaybe "" (prParent r) | r <- subs ]
    totalFor sid = sum [ prDurationMs r | r <- subs, prParent r == Just sid ]

-- ── §8 data quality ─────────────────────────────────────────────────────

qualitySection :: ReportInput -> [Text]
qualitySection ri =
  [ "data quality"
  , "All timings are derived by differencing event timestamps; nothing is recorded."
  ]
  <> (if allZero then [ "no data-quality issues" ] else detail)
  <> [ "blank in the CSV = unknown in this report", "" ]
  where
    q = riQuality ri

    allZero = qUnattributed q == 0 && qBadLines q == 0 && qUnpairedRequests q == 0
              && qProgramParseFail q == 0 && qMachineRejected q == 0
              && qConvAbsent q == 0 && qNoReplay q == 0
              && qSealLogPresent q && qHadSession q

    detail = concat
      [ [ "unattributed intervals: " <> tshow (qUnattributed q) | qUnattributed q /= 0 ]
      , [ "events that failed to decode: " <> tshow (qBadLines q) | qBadLines q /= 0 ]
      , [ "requests with no response: " <> tshow (qUnpairedRequests q)
          | qUnpairedRequests q /= 0 ]
      , [ "sub-agent transcripts read: " <> tshow (qSubAgentSources q)
          | qSubAgentSources q /= 0 ]
      , [ "a source has no seal.log beside it (never required)" | not (qSealLogPresent q) ]
      , [ "sub-agent detection needs --session; none given" | not (qHadSession q) ]
      , [ "commands whose program failed to parse: " <> tshow (qProgramParseFail q)
          | qProgramParseFail q /= 0 ]
      , [ "machine values rejected as unvalidated: " <> tshow (qMachineRejected q)
          <> " (not a recognised machine name; recorded raw by a failed"
          <> " resolution path)" | qMachineRejected q /= 0 ]
      , [ "session directories with no conversation.jsonl: " <> tshow (qConvAbsent q)
          <> " (context sections omitted for them)" | qConvAbsent q /= 0 ]
      , [ "requests that could not be replayed (no usable envelope): "
          <> tshow (qNoReplay q) | qNoReplay q /= 0 ]
      ]

-- ── CSV ─────────────────────────────────────────────────────────────────

-- | The CSV as text, for tests and small inputs.
renderCsvText :: ReportInput -> Text
renderCsvText = TE.decodeUtf8 . builderToBytes . renderCsvBuilder

builderToBytes :: Builder -> ByteString
builderToBytes = BL.toStrict . toLazyByteString

-- | The CSV as a streaming builder, one row per timed event.
renderCsvBuilder :: ReportInput -> Builder
renderCsvBuilder ri = headerRow <> foldMap rowBuilder (riRows ri)
  where
    headerRow = csvRow
      [ "source", "session_id", "parent_session_id", "turn", "seq"
      , "category", "opcode", "program", "repo", "machine", "model"
      , "start_ts", "end_ts", "duration_ms", "ok", "tokens_in"
      , "tokens_out", "stop_reason" ]

    rowBuilder r = csvRow
      [ prSource r
      , fromMaybe "" (prSessionId r)
      , fromMaybe "" (prParent r)
      , tshow (prTurn r)
      , tshow (prSeq r)
      , categoryText (prCategory r)
      , fromMaybe "" (prOpcode r)
      , fromMaybe "" (prProgram r)
      , fromMaybe "" (prRepo r)
      , fromMaybe "" (prMachine r)
      , fromMaybe "" (prModel r)
      , isoTime (prStart r)
      , isoTime (prEnd r)
      , tshow (prDurationMs r)
      , if prOk r then "true" else "false"
      , maybe "" tshow (prTokensIn r)
      , maybe "" tshow (prTokensOut r)
      , fromMaybe "" (prStop r)
      ]

-- | One CSV row: neutralise each cell, quote per RFC 4180, terminate with a
-- bare LF (deliberate: every reader accepts it and diffs stay clean).
csvRow :: [Text] -> Builder
csvRow cells = foldMap cell (zip [0 :: Int ..] cells) <> charUtf8 '\n'
  where
    cell (i, c) = (if i == 0 then mempty else charUtf8 ',')
                    <> byteUtf8 (quote (csvNeutralise c))

    byteUtf8 = foldMap charUtf8 . T.unpack

    quote c
      | T.any (`elem` (",\"\r\n" :: String)) c = "\"" <> T.replace "\"" "\"\"" c <> "\""
      | otherwise = c

-- | ISO-8601 UTC with milliseconds, which is what @duckdb@ casts straight to
-- @TIMESTAMPTZ@.
isoTime :: UTCTime -> Text
isoTime = T.pack . formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%S%3QZ"

-- ── helpers ─────────────────────────────────────────────────────────────

tshow :: Show a => a -> Text
tshow = T.pack . show

pad :: Int -> Text -> Text
pad n t = t <> T.replicate (max 1 (n - T.length t)) " "

-- | Render a group key without @show@'s quotes. Opcode and program names are
-- 'Text', so they print bare; anything else falls back to @show@.
plain :: Show a => a -> Text
plain v = case show v of
  ('"' : rest) | not (null rest), last rest == '"' -> T.pack (init rest)
  s -> T.pack s

-- | Group durations by a key, longest total first.
groupDurations :: Show k
               => (ProfileRow -> Maybe k) -> [ProfileRow] -> [(Text, [Int])]
groupDurations key rows =
  let keyed = [ (plain k, prDurationMs r) | r <- rows, Just k <- [key r] ]
      names = distinctOfSorted (map fst keyed)
      totalOf nm = sum [ d | (k, d) <- keyed, k == nm ]
  in sortOn (\(nm, _) -> Down (totalOf nm))
       [ (nm, [ d | (k, d) <- keyed, k == nm ]) | nm <- names ]

statLine :: (Text, [Int]) -> Text
statLine (name, ds) =
  let total = sum ds
      n     = length ds
      mean  = if n == 0 then 0 else total `div` n
      mx    = case ds of
                [] -> 0
                _  -> maximum ds
  in pad 22 name <> pad 8 (tshow n) <> pad 12 (renderDuration total)
       <> pad 10 (renderDuration mean) <> pad 10 (renderDuration (percentile 50 ds))
       <> pad 10 (renderDuration (percentile 95 ds)) <> renderDuration mx

distinctOfSorted :: [Text] -> [Text]
distinctOfSorted = foldr (\x acc -> if x `elem` acc then acc else x : acc) []
