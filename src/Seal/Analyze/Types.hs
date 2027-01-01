{-# LANGUAGE OverloadedStrings #-}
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

data Category
  = CatModel
  | CatTool
  | CatHumanWait
  | CatBetweenTurns
  | CatUnaccounted
  deriving stock (Eq, Ord, Show, Enum, Bounded)

categoryText :: Category -> Text
categoryText = \case
  CatModel        -> "model"
  CatTool         -> "tool"
  CatHumanWait    -> "human-wait"
  CatBetweenTurns -> "between-turns"
  CatUnaccounted  -> "unaccounted"

data MessageRole
  = RoleUser
  | RoleAssistant
  deriving stock (Eq, Ord, Show, Enum, Bounded)

messageRoleText :: MessageRole -> Text
messageRoleText = \case
  RoleUser      -> "User"
  RoleAssistant -> "Assistant"

data BlockTag
  = TagText
  | TagThinking
  | TagToolUse
  | TagToolResult
  | TagAttachment
  deriving stock (Eq, Ord, Show, Enum, Bounded)

blockTagText :: BlockTag -> Text
blockTagText = \case
  TagText       -> "text"
  TagThinking   -> "thinking"
  TagToolUse    -> "tool-use"
  TagToolResult -> "tool-result"
  TagAttachment -> "attachment"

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
  , prMessageIndex   :: !(Maybe Int)
  , prMessageRole    :: !(Maybe MessageRole)
  , prMessageBlocks  :: !(Maybe [BlockTag])
  , prMessageBytes   :: !(Maybe Int)
  , prMessageTokens  :: !(Maybe Int)
  , prCtxEstimate    :: !(Maybe Int)
  , prCtxWindow      :: !(Maybe Int)
  , prCtxBudget      :: !(Maybe Int)
  , prCtxTruncated   :: !(Maybe Bool)
  , prCtxKept        :: !(Maybe Int)
  } deriving stock (Eq, Show)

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
  "ssPath"      -> 512
  "ssSessionId" -> 64
  "ssParent"    -> 64
  "ssProvider"  -> 64
  "ssModel"     -> 128
  "ssChannel"   -> 64
  _             -> 32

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
    keep c = case generalCategory c of
      Control  -> False
      Format   -> False
      LineSeparator      -> False
      ParagraphSeparator -> False
      _        -> not (isControl c)

csvNeutralise :: Text -> Text
csvNeutralise t = case T.uncons t of
  Just (c, _) | c `elem` ("=+-@\t\r" :: String) -> "'" <> t
  _                                            -> t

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
