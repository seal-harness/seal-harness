{-# LANGUAGE OverloadedStrings #-}
-- | The memory path model. 'MemoryPath' is a smart-constructed newtype that
-- validates directory-hierarchy paths for memory files under
-- @~\/.seal\/memory\/active\/@. Paths are relative, @\/@-separated, and use
-- the charset @[A-Za-z0-9_-]+@ per segment (the same charset as the former
-- 'MemoryId', extended to allow @\/@ as a directory separator).
--
-- The path the agent provides does NOT include the @.md@ extension — the
-- store appends it. So @"projects\/pureclaw\/architecture"@ maps to
-- @active\/projects\/pureclaw\/architecture.md@ on disk. Because that
-- convention is easy to miss, a /single/ trailing @.md@ is accepted and
-- stripped (@"notes\/bar.md"@ is the same path as @"notes\/bar"@); only the
-- final @.md@ is stripped, so @"foo.tar.md"@ is still rejected — @.tar@ is
-- not a valid segment. See issue #373.
--
-- Validation rejects:
--   * empty paths
--   * leading or trailing slashes
--   * @..@ or @.@ segments (path traversal)
--   * segments with leading dots (e.g. @.hidden@)
--   * segments with characters outside @[A-Za-z0-9_-]+@
--   * double slashes (empty segments)
--   * anything with a non-@.md@ extension (only one trailing @.md@ is
--     stripped; @\"foo.tar.md\"@ fails because of the remaining @.tar@)
module Seal.Memory.Path
  ( MemoryPath (..)
  , mkMemoryPath
  , isValidMemoryPath
  , memoryPathText
  , memoryPathSegments
  ) where

import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T

-- | Opaque memory path. Smart-constructed via 'mkMemoryPath'; the charset
-- predicate guards every segment.
newtype MemoryPath = MemoryPath Text
  deriving stock (Eq, Ord, Show)

-- | The file extension the store appends itself. A single trailing instance
-- of this is accepted-and-stripped by 'mkMemoryPath'.
mdExtension :: Text
mdExtension = ".md"

-- | The valid character set for each path segment (same as the former
-- 'MemoryId' charset).
segmentChars :: [Char]
segmentChars = ['A' .. 'Z'] <> ['a' .. 'z'] <> ['0' .. '9'] <> "_-"

-- | Strip one trailing @.md@, if present. Only the final suffix is removed:
-- @"foo.tar.md"@ becomes @"foo.tar"@, which then fails segment validation.
stripMdSuffix :: Text -> Text
stripMdSuffix t = fromMaybe t (T.stripSuffix mdExtension t)

-- | Validate a segment: non-empty, no leading dot, only allowed chars.
isValidSegment :: Text -> Bool
isValidSegment seg =
  not (T.null seg)
    && T.head seg /= '.'
    && T.all (`elem` segmentChars) seg

-- | The rules, spelled out for a rejection message. Names the charset and
-- the extension convention, so a denial explains itself (#373).
validationRules :: Text
validationRules =
  "memory paths are extension-less and '/'-separated, relative to active/;"
    <> " each segment must be non-empty and use only letters, digits,"
    <> " underscore or hyphen (charset: A-Z a-z 0-9 _ -), with no leading dot"
    <> " and no \".\" or \"..\" segment. A single trailing \".md\" is accepted"
    <> " and stripped — the store appends \".md\" itself, so omit it."

-- | Whether a path is acceptable after the @.md@ convention is applied.
-- See module docs for the rules.
isValidMemoryPath :: Text -> Bool
isValidMemoryPath = isValidCanonical . stripMdSuffix

-- | The canonical (extension-less) validator. Internal: callers go through
-- 'isValidMemoryPath' / 'mkMemoryPath' so the @.md@ stripping stays in one
-- place.
isValidCanonical :: Text -> Bool
isValidCanonical t =
  not (T.null t)
    && not (T.isPrefixOf "/" t)
    && not (T.isSuffixOf "/" t)
    && not ("//" `T.isInfixOf` t)
    && all isValidSegment segments
    && not (any (\seg -> seg == ".." || seg == ".") segments)
  where
    segments = T.splitOn "/" t

-- | Smart constructor for 'MemoryPath'. Accepts a single trailing @.md@ and
-- stores the extension-less form; the rejection text states the rules.
mkMemoryPath :: Text -> Either Text MemoryPath
mkMemoryPath raw
  | isValidCanonical canonical = Right (MemoryPath canonical)
  | otherwise = Left ("invalid memory path: " <> raw <> " — " <> validationRules)
  where
    canonical = stripMdSuffix raw

-- | Extract the raw 'Text' from a 'MemoryPath'.
memoryPathText :: MemoryPath -> Text
memoryPathText (MemoryPath t) = t

-- | Split a 'MemoryPath' into its directory segments.
memoryPathSegments :: MemoryPath -> [Text]
memoryPathSegments (MemoryPath t) = T.splitOn "/" t
