{-# LANGUAGE OverloadedStrings #-}
module Seal.Core.GroupName
  ( checkGroupName
  , isPlainGroupName
  , groupFieldProblem
  , checkOptionalGroup
  , maxGroupNameLength
  , groupNameRule
  ) where

import Data.Aeson (Value (..))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.Text (Text)
import Data.Text qualified as T

maxGroupNameLength :: Int
maxGroupNameLength = 64

groupNameRule :: Text
groupNameRule =
  "a group is a plain name: letters, digits, - and _ only, not starting with -, at most "
    <> T.pack (show maxGroupNameLength) <> " characters"

checkGroupName :: Text -> Either Text ()
checkGroupName g
  | isPlainGroupName g = Right ()
  | otherwise = Left ("invalid group " <> T.pack (show g) <> ": " <> groupNameRule)

isPlainGroupName :: Text -> Bool
isPlainGroupName g =
  not (T.null g)
    && T.length g <= maxGroupNameLength
    && not ("-" `T.isPrefixOf` g)
    && T.all allowed g
  where
    allowed c = isAsciiLower c || isAsciiUpper c || isDigit c || c == '-' || c == '_'

groupFieldProblem :: Value -> Maybe Text
groupFieldProblem (Object o) = case KeyMap.lookup (Key.fromText "group") o of
  Just (String t) ->
    let g = T.strip t
    in if T.null g then Nothing else either Just (const Nothing) (checkGroupName g)
  _ -> Nothing
groupFieldProblem _ = Nothing

checkOptionalGroup :: Maybe Text -> Either Text ()
checkOptionalGroup mg = case T.strip <$> mg of
  Just g | not (T.null g) -> checkGroupName g
  _ -> Right ()
