{-# LANGUAGE OverloadedStrings #-}
module Seal.Memory.Path
  ( MemoryPath (..)
  , mkMemoryPath
  , memoryPathText
  , memoryPathSegments
  ) where

import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T

newtype MemoryPath = MemoryPath Text
  deriving stock (Eq, Ord, Show)

mdExtension :: Text
mdExtension = ".md"

segmentChars :: [Char]
segmentChars = ['A' .. 'Z'] <> ['a' .. 'z'] <> ['0' .. '9'] <> "_-"

stripMdSuffix :: Text -> Text
stripMdSuffix t = fromMaybe t (T.stripSuffix mdExtension t)

isValidSegment :: Text -> Bool
isValidSegment seg =
  not (T.null seg)
    && T.head seg /= '.'
    && T.all (`elem` segmentChars) seg

validationRules :: Text
validationRules =
  "memory paths are extension-less and '/'-separated, relative to active/;"
    <> " each segment must be non-empty and use only letters, digits,"
    <> " underscore or hyphen (charset: A-Z a-z 0-9 _ -), with no leading dot"
    <> " and no \".\" or \"..\" segment. A single trailing \".md\" is accepted"
    <> " and stripped — the store appends \".md\" itself, so omit it."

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

mkMemoryPath :: Text -> Either Text MemoryPath
mkMemoryPath raw
  | isValidCanonical canonical = Right (MemoryPath canonical)
  | otherwise = Left ("invalid memory path: " <> raw <> " — " <> validationRules)
  where
    canonical = stripMdSuffix raw

memoryPathText :: MemoryPath -> Text
memoryPathText (MemoryPath t) = t

memoryPathSegments :: MemoryPath -> [Text]
memoryPathSegments (MemoryPath t) = T.splitOn "/" t
