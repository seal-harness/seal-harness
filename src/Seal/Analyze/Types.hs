{-# LANGUAGE OverloadedStrings #-}
-- | The profile row model, the category ADT, and the single sanitiser every
-- text field must pass through (design §4, §8).
--
-- This module is deliberately dependency-light: it knows nothing about
-- transcripts, files, or the harness. Every @Text@ field of a 'ProfileRow' is
-- constructed through 'sanitizeField', so there is no way to build a row that
-- carries an unfiltered value — which is what makes the design's "one
-- construction point" claim literally true rather than aspirational.
module Seal.Analyze.Types
  ( Category (..)
  , categoryText
  , MessageRole (..)
  , messageRoleText
  , BlockTag (..)
  , blockTagText
  , ProfileRow (..)
  , sanitizeField
  , sanitizeFieldNamed
  , boundFor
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

-- | The role of a message, as a closed ADT (design §4, §8). A @ContentBlock@
-- list is never @show@n or re-encoded to learn this: 'Role' has exactly two
-- constructors, so the vocabulary is type-level.
data MessageRole
  = RoleUser
  | RoleAssistant
  deriving stock (Eq, Ord, Show, Enum, Bounded)

-- | The literal spelling of a role (the CSV @message_role@ column and the
-- report's message table): @User@ / @Assistant@.
messageRoleText :: MessageRole -> Text
messageRoleText = \case
  RoleUser      -> "User"
  RoleAssistant -> "Assistant"

-- | The kind of a content block, as a closed ADT (design §4, §8): five
-- constructors, so the tag vocabulary cannot drift and a block's text can
-- never leak into a row. The tag names are lowercased (and hyphenated) in the
-- report; the CSV's @message_blocks@ joins them with a comma.
data BlockTag
  = TagText
  | TagThinking
  | TagToolUse
  | TagToolResult
  | TagAttachment
  deriving stock (Eq, Ord, Show, Enum, Bounded)

-- | The literal spelling of a block tag: @text@, @thinking@, @tool-use@,
-- @tool-result@, @attachment@.
blockTagText :: BlockTag -> Text
blockTagText = \case
  TagText       -> "text"
  TagThinking   -> "thinking"
  TagToolUse    -> "tool-use"
  TagToolResult -> "tool-result"
  TagAttachment -> "attachment"

-- | One row per timed interval. Timestamps are the events' timestamps rounded
-- to the millisecond, so adjacent rows share an exact boundary and the CSV's
-- @duration_ms@ column telescopes to the reported span with no drift.
--
-- The ten @prMessage*@/@prCtx*@ fields (design §4) are all 'Maybe': 'Nothing'
-- means the row created no message, or the figure does not apply to it.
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
  , prStart      :: !UTCTime
  , prEnd        :: !UTCTime
  , prDurationMs :: !Int
  , prOk         :: !Bool
  , prTokensIn   :: !(Maybe Int)
  , prTokensOut  :: !(Maybe Int)
  , prStop       :: !(Maybe Text)
  , prMessageIndex   :: !(Maybe Int)       -- ^ 0-based conversation.jsonl line the row created
  , prMessageRole    :: !(Maybe MessageRole)
  , prMessageBlocks  :: !(Maybe [BlockTag]) -- ^ in order; closed ADT, never a ContentBlock
  , prMessageBytes   :: !(Maybe Int)       -- ^ summed block content lengths — counted, never emitted
  , prMessageTokens  :: !(Maybe Int)       -- ^ the loop's estimateTokenCount for this message alone
  , prCtxEstimate    :: !(Maybe Int)       -- ^ estimate of what was SENT at this request
  , prCtxWindow      :: !(Maybe Int)
  , prCtxBudget      :: !(Maybe Int)
  , prCtxTruncated   :: !(Maybe Bool)
  , prCtxKept        :: !(Maybe Int)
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
  "prMessageRole"   -> 8
  "prMessageBlocks" -> 64
  -- The SourceSummary header fields (rendered verbatim in the header line).
  "ssPath"      -> 512
  "ssSessionId" -> 64
  "ssParent"    -> 64
  "ssProvider"  -> 64
  "ssModel"     -> 128
  "ssChannel"   -> 64
  _             -> 32

-- | Sanitise a field whose bound is declared in 'boundFor' — the form every
-- call site uses (design §8, finding 141: a value-level test cannot see a
-- literal bound, so the call sites name the field instead of passing a
-- number). @sanitizeFieldNamed "prRepo" t == sanitizeField (boundFor "prRepo") t@.
sanitizeFieldNamed :: Text -> Text -> Text
sanitizeFieldNamed name = sanitizeField (boundFor name)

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
