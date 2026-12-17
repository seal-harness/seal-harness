{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}
-- | The validated 'TabIndex' (0..655) — the single index type reused
-- everywhere (TabList slots, /N routing, /tab close <N>, /tab focus <N>).
-- Smart-constructed so an out-of-range index fails to compile into any path.
-- Plus 'TabKind', the closed enumeration of tab kinds.
--
-- Canonical home for the gateway API contract; 'Seal.Handles.Tab' in the
-- server re-exports from here.
--
-- The terse spelling of an index (@'tabIndexToText'@) is one character
-- (@0-9a-z@) for the first 36, then two characters. A two-character id
-- ALWAYS contains a digit, so it can never be an English word: no
-- @\/\<word\>@ command can be shadowed by a tab address, and no command
-- name can be read as a tab (36*36 - 26*26 = 620 two-character ids,
-- 656 slots in all).
module Seal.Gateway.Types.Tab
  ( TabIndex (..)
  , mkTabIndex
  , tabIndexToInt
  , tabIndexToText
  , tabIndexFromText
  , maxTabIndex
  , maxTabCount
  , TabKind (..)
  ) where

import Data.Aeson (FromJSON, ToJSON)
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)

-- | The characters a tab id is spelled with, in value order: @0@-@9@ then
-- @a@-@z@.
tabAlphabet :: Text
tabAlphabet = "0123456789abcdefghijklmnopqrstuvwxyz"

alphabetSize :: Int
alphabetSize = T.length tabAlphabet  -- 36

-- | How many single-character ids there are: @0-9a-z@ = 36 (indices 0..35).
singleCharCount :: Int
singleCharCount = alphabetSize

-- | How many digit-bearing two-character ids there are: every pair over the
-- alphabet that contains at least one digit = 36*36 - 26*26 = 620.
twoCharCount :: Int
twoCharCount = alphabetSize * alphabetSize - (alphabetSize - 10) * (alphabetSize - 10)

-- | The maximum tab index (0-based): 655. 656 slots total.
maxTabIndex :: Int
maxTabIndex = singleCharCount + twoCharCount - 1

-- | How many tabs the list can hold ('maxTabIndex' + 1).
maxTabCount :: Int
maxTabCount = maxTabIndex + 1

-- | A validated tab index: 0..655 (the terse grammar maps 0-9a-z to 0..35,
-- then the 620 two-character digit-bearing ids to 36..655).
-- Smart-constructed; the predicate rejects <0 and >655.
newtype TabIndex = TabIndex Int
  deriving stock (Eq, Ord, Show, Generic)
  deriving anyclass (ToJSON, FromJSON)

mkTabIndex :: Int -> Either Text TabIndex
mkTabIndex n
  | n < 0           = Left ("tab index out of range: " <> T.pack (show n))
  | n > maxTabIndex = Left ("tab index out of range: " <> T.pack (show n))
  | otherwise       = Right (TabIndex n)

tabIndexToInt :: TabIndex -> Int
tabIndexToInt (TabIndex n) = n

-- | The alphabet position of a tab char, or 'Nothing' for anything else.
alphabetIndex :: Char -> Maybe Int
alphabetIndex c = T.findIndex (== c) tabAlphabet

-- | The char at an alphabet position.
alphabetChar :: Int -> Char
alphabetChar n = T.index tabAlphabet n

-- | The terse spelling of a tab index: one character for 0..35 (@0@..@9@,
-- @a@..@z@), else two characters of which at least one is a digit.
tabIndexToText :: TabIndex -> Text
tabIndexToText (TabIndex n)
  | n < singleCharCount = T.singleton (alphabetChar n)
  | otherwise =
      let (a, b) = twoCharAt (n - singleCharCount)
      in T.pack [alphabetChar a, alphabetChar b]

-- | Split a two-character id's offset (0..619) into its two alphabet
-- positions. First character a digit (36 choices of second), else the second
-- character a digit (10 choices, first is one of 26 letters).
twoCharAt :: Int -> (Int, Int)
twoCharAt m
  | m < 10 * alphabetSize = (m `div` alphabetSize, m `mod` alphabetSize)
  | otherwise =
      let k = m - 10 * alphabetSize
      in (10 + k `div` 10, k `mod` 10)

-- | The offset of a valid two-character pair, or 'Nothing' when neither
-- character is a digit. Inverse of 'twoCharAt'.
twoCharOffset :: Int -> Int -> Maybe Int
twoCharOffset a b
  | a < 0 || b < 0 || a >= alphabetSize || b >= alphabetSize = Nothing
  | a < 10    = Just (a * alphabetSize + b)
  | b < 10    = Just (10 * alphabetSize + (a - 10) * 10 + b)
  | otherwise = Nothing  -- two letters: a word, never a tab id

-- | Parse a tab id: one character of the alphabet, or two of which at least
-- one is a digit. Case-insensitive, and tolerant of surrounding whitespace (a
-- chat line carries its own trailing @\n@). 'Left' for anything else —
-- including a two-letter word, so no @\/\<word\>@ command can be read as a
-- tab.
tabIndexFromText :: Text -> Either Text TabIndex
tabIndexFromText raw =
  case T.unpack (T.toCaseFold (T.strip raw)) of
    [c] -> maybe bad mkTabIndex (alphabetIndex c)
    [c1, c2] -> case (alphabetIndex c1, alphabetIndex c2) of
      (Just a, Just b) -> maybe bad (mkTabIndex . (+ singleCharCount)) (twoCharOffset a b)
      _ -> bad
    _ -> bad
  where
    bad = Left ("not a tab id: " <> T.strip raw)

-- | The closed enumeration of tab kinds.
data TabKind
  = KindAi | KindProvider | KindHarness | KindShell | KindSsh | KindTmux
  deriving stock (Eq, Show, Enum, Bounded, Generic)
  deriving anyclass (ToJSON, FromJSON)
