{-# LANGUAGE OverloadedStrings #-}
-- | The profile row model, the category ADT, and the single sanitiser every
-- text field must pass through (design §4, §8).
--
-- This module is deliberately dependency-light: it knows nothing about
-- transcripts, files, or the harness. Every @Text@ field of a 'ProfileRow' is
-- constructed through 'sanitizeField', so there is no way to build a row that
-- carries an unfiltered value — which is what makes the design's "one
-- construction point" claim literally true rather than aspirational.
module Seal.Profile.Types
  ( Category (..)
  , categoryText
  , ProfileRow (..)
  , sanitizeField
  , boundFor
  , mkLabel
  , labelBound
  , labelEllipsis
  , csvNeutralise
  , renderDuration
  ) where

import Data.Char (GeneralCategory (..), generalCategory, isControl)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime)

-- | One of the five ways an interval of wall-clock time is attributed. The
-- constructor order gives the report a stable tiebreak under @deriving Ord@.
data Category
  = CatModel        -- ^ request -> response: waiting on the provider.
  | CatTool         -- ^ an opcode running.
  | CatHumanWait    -- ^ @ASK_HUMAN@, or an approval gate.
  | CatBetweenTurns -- ^ after one turn ends, before the next begins.
  | CatUnaccounted  -- ^ the honest residual.
  deriving stock (Eq, Ord, Show, Enum, Bounded)

-- | The literal spelling shared by the text report and the CSV's @category@
-- column. Pinned here so the two cannot drift.
categoryText :: Category -> Text
categoryText = \case
  CatModel        -> "model"
  CatTool         -> "tool"
  CatHumanWait    -> "human-wait"
  CatBetweenTurns -> "between-turns"
  CatUnaccounted  -> "unaccounted"

-- | One row per timed interval. Timestamps are the events' timestamps rounded
-- to the millisecond, so adjacent rows share an exact boundary and the CSV's
-- @duration_ms@ column telescopes to the reported span with no drift.
data ProfileRow = ProfileRow
  { prSource     :: !Text
  , prSessionId  :: !(Maybe Text)
  , prParent     :: !(Maybe Text)
  , prTurn       :: !Int
  , prSeq        :: !Int
  , prCategory   :: !Category
  , prOpcode     :: !(Maybe Text)
  , prProgram    :: !(Maybe Text)
  , prRepo       :: !(Maybe Text)
  , prMachine    :: !(Maybe Text)
  , prModel      :: !(Maybe Text)
  , prLabel      :: !(Maybe Text)
  , prStart      :: !UTCTime
  , prEnd        :: !UTCTime
  , prDurationMs :: !Int
  , prOk         :: !Bool
  , prTokensIn   :: !(Maybe Int)
  , prTokensOut  :: !(Maybe Int)
  , prStop       :: !(Maybe Text)
  } deriving stock (Eq, Show)

-- | The bound declared for each field, by name. Design §8: every @Text@ field
-- declares its own bound beside it — there is no list held elsewhere, which is
-- how @prSource@/@prSessionId@/@prParent@/@prModel@ escaped the guarantee in an
-- earlier draft.
--
-- An unrecognised field name gets the smallest bound, so a field added without
-- a declared bound is visibly truncated rather than silently unbounded.
boundFor :: Text -> Int
boundFor name = case name of
  "prSource"    -> 512
  "prSessionId" -> 64
  "prParent"    -> 64
  "prOpcode"    -> 64
  "prProgram"   -> 64
  "prRepo"      -> 256
  "prMachine"   -> 64
  "prModel"     -> 128
  "prStop"      -> 32
  "prLabel"     -> labelBound
  _             -> 32

-- | The label's text bound: 59 characters, so appending the ellipsis yields
-- exactly the frozen 60-character width. Bounding at 60 would let the sanitiser
-- eat the marker.
labelBound :: Int
labelBound = 59

-- | U+2026 HORIZONTAL ELLIPSIS, appended only when the cut bites.
labelEllipsis :: Text
labelEllipsis = "\8230"

-- | Build the slowest-events label for an exec row: the command's first line,
-- sanitised, cut to 'labelBound', with the ellipsis appended **after** the cut
-- (never before — the sanitiser would eat it).
--
-- The program is deliberately *not* included: it has its own column, and
-- repeating it would print it twice on every exec row (operator amendment).
mkLabel :: Text -> Text
mkLabel raw =
  let firstLine = T.takeWhile (/= '\n') raw
      scrubbed  = sanitizeField labelBound firstLine
      wasCut    = T.length firstLine > labelBound
  in if wasCut then scrubbed <> labelEllipsis else scrubbed

-- | The one sanitiser. Every @Text@ that leaves the tool passes through it.
--
-- Three operations, in this order:
--
--   1. replace @\\r@ and @\\n@ with a space, so a value cannot forge a report
--      line (@mkBinName@ accepts newlines in a binary name, so this is a real
--      input shape, not a hypothetical);
--   2. drop @Cc@ (control, incl. ESC), @Cf@ (bidi/zero-width) and @Zl@/@Zp@
--      (line/paragraph separators — @Cc@ and @Cf@ do not cover them);
--   3. take the field's bound.
--
-- 'csvNeutralise' is deliberately **not** applied here: it belongs to the CSV
-- cell writer, so the text report does not grow a stray apostrophe.
sanitizeField :: Int -> Text -> Text
sanitizeField bound =
    T.take bound
  . T.filter keep
  . T.map (\c -> if c == '\n' || c == '\r' then ' ' else c)
  where
    -- Cc (control), Cf (format/bidi), Zl (line separator), Zp (paragraph
    -- separator). Data.Char has no isFormat/isSeparator predicates, so the
    -- general category is matched directly.
    keep c = case generalCategory c of
      Control  -> False
      Format   -> False
      LineSeparator      -> False
      ParagraphSeparator -> False
      _        -> not (isControl c)

-- | Neutralise a CSV cell against spreadsheet formula evaluation. RFC 4180
-- quoting is orthogonal to this: a cell beginning with @=@ executes in
-- Excel/Sheets/Numbers. @duckdb@ keeps the apostrophe as one extra leading
-- character (design §5.2 says so rather than glossing it).
csvNeutralise :: Text -> Text
csvNeutralise t = case T.uncons t of
  Just (c, _) | c `elem` ("=+-@\t\r" :: String) -> "'" <> t
  _                                            -> t

-- | Render a millisecond duration humanised, at a fixed width so columns line
-- up: @1h 04m 32s@ above an hour, @4m 32.1s@ above a minute, @432.1ms@ below.
renderDuration :: Int -> Text
renderDuration ms
  | ms < 0 = "0.0ms"
  | ms >= 3600000 =
      let (h, rest)  = ms `divMod` 3600000
          (m, rest') = rest `divMod` 60000
          s          = rest' `div` 1000
      in pad2 h <> "h " <> pad2 m <> "m " <> pad2 s <> "s"
  | ms >= 60000 =
      let (m, rest) = ms `divMod` 60000
          tenths    = rest `div` 100
      in T.pack (show m) <> "m " <> T.pack (show (tenths `div` 10))
           <> "." <> T.pack (show (tenths `mod` 10)) <> "s"
  | ms >= 1000 =
      let tenths = ms `div` 100
      in T.pack (show (tenths `div` 10)) <> "."
           <> T.pack (show (tenths `mod` 10)) <> "s"
  | otherwise = T.pack (show ms) <> "ms"
  where
    pad2 n = if n < 10 then "0" <> T.pack (show n) else T.pack (show n)
