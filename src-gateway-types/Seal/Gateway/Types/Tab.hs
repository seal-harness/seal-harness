{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}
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

tabAlphabet :: Text
tabAlphabet = "0123456789abcdefghijklmnopqrstuvwxyz"

alphabetSize :: Int
alphabetSize = T.length tabAlphabet

singleCharCount :: Int
singleCharCount = alphabetSize

twoCharCount :: Int
twoCharCount = alphabetSize * alphabetSize - (alphabetSize - 10) * (alphabetSize - 10)

maxTabIndex :: Int
maxTabIndex = singleCharCount + twoCharCount - 1

maxTabCount :: Int
maxTabCount = maxTabIndex + 1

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

alphabetIndex :: Char -> Maybe Int
alphabetIndex c = T.findIndex (== c) tabAlphabet

alphabetChar :: Int -> Char
alphabetChar n = T.index tabAlphabet n

tabIndexToText :: TabIndex -> Text
tabIndexToText (TabIndex n)
  | n < singleCharCount = T.singleton (alphabetChar n)
  | otherwise =
      let (a, b) = twoCharAt (n - singleCharCount)
      in T.pack [alphabetChar a, alphabetChar b]

twoCharAt :: Int -> (Int, Int)
twoCharAt m
  | m < 10 * alphabetSize = (m `div` alphabetSize, m `mod` alphabetSize)
  | otherwise =
      let k = m - 10 * alphabetSize
      in (10 + k `div` 10, k `mod` 10)

twoCharOffset :: Int -> Int -> Maybe Int
twoCharOffset a b
  | a < 0 || b < 0 || a >= alphabetSize || b >= alphabetSize = Nothing
  | a < 10    = Just (a * alphabetSize + b)
  | b < 10    = Just (10 * alphabetSize + (a - 10) * 10 + b)
  | otherwise = Nothing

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

data TabKind
  = KindAi | KindProvider | KindHarness | KindShell | KindSsh | KindTmux
  deriving stock (Eq, Show, Enum, Bounded, Generic)
  deriving anyclass (ToJSON, FromJSON)
