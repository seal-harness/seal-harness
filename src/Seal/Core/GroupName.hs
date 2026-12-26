{-# LANGUAGE OverloadedStrings #-}
-- | Group names for agent definitions and skills.
--
-- A group becomes one directory level under the agents or skills folder
-- (@\<root\>\/\<group\>\/\<id\>.md@), so it must be a plain name: letters,
-- digits, @-@ and @_@ only, not starting with @-@, at most
-- 'maxGroupNameLength' characters. Callers strip surrounding spaces first;
-- an empty (stripped) group means "no group" and is not checked here.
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

-- | The longest group name accepted.
maxGroupNameLength :: Int
maxGroupNameLength = 64

-- | The rule, worded for a refusal message.
groupNameRule :: Text
groupNameRule =
  "a group is a plain name: letters, digits, - and _ only, not starting with -, at most "
    <> T.pack (show maxGroupNameLength) <> " characters"

-- | 'Right' for a plain group name; 'Left' naming the rule otherwise.
checkGroupName :: Text -> Either Text ()
checkGroupName g
  | isPlainGroupName g = Right ()
  | otherwise = Left ("invalid group " <> T.pack (show g) <> ": " <> groupNameRule)

-- | Whether the text is a plain group name.
isPlainGroupName :: Text -> Bool
isPlainGroupName g =
  not (T.null g)
    && T.length g <= maxGroupNameLength
    && not ("-" `T.isPrefixOf` g)
    && T.all allowed g
  where
    allowed c = isAsciiLower c || isAsciiUpper c || isDigit c || c == '-' || c == '_'

-- | The problem with the @group@ field of a JSON object, if any. An absent,
-- non-string or empty (after stripping) group is not a problem: it means
-- "no group" or "keep the current one".
groupFieldProblem :: Value -> Maybe Text
groupFieldProblem (Object o) = case KeyMap.lookup (Key.fromText "group") o of
  Just (String t) ->
    let g = T.strip t
    in if T.null g then Nothing else either Just (const Nothing) (checkGroupName g)
  _ -> Nothing
groupFieldProblem _ = Nothing

-- | 'checkGroupName' for an optional group: 'Nothing' or an empty (stripped)
-- group means "no group" and passes.
checkOptionalGroup :: Maybe Text -> Either Text ()
checkOptionalGroup mg = case T.strip <$> mg of
  Just g | not (T.null g) -> checkGroupName g
  _ -> Right ()
