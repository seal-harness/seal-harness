{-# LANGUAGE OverloadedStrings #-}
module Seal.Skills.Prompt
  ( availableSkillsBlock
  , injectAvailableSkills
  , availableSkillsBudget
  ) where

import Data.List (groupBy, sortOn)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Skills.Backend (SkillBackend (..))
import Seal.Skills.Types (Skill (..), skillIdText, bareSkillIdText)

availableSkillsBudget :: Int
availableSkillsBudget = 4096

availableSkillsBlock :: [Skill] -> Text
availableSkillsBlock [] = ""
availableSkillsBlock skills =
  truncateBlock availableSkillsBudget (fullBlock skills)

fullBlock :: [Skill] -> Text
fullBlock skills =
  "<available_skills>\n"
  <> T.intercalate "\n\n" (map renderGroup grouped)
  <> "\n\nCall SKILL_MANAGE with action=\"load\" and an id to read a skill's full body before relying on it."
  <> "\n</available_skills>"
  where
    sorted = sortOn (\s -> (groupKey s, skillIdText (skId s))) skills
    grouped = groupBy (\a b -> groupKey a == groupKey b) sorted
    groupKey s = fromMaybe "" (skGroup s)

renderGroup :: [Skill] -> Text
renderGroup [] = ""
renderGroup group@(s:_) =
  header <> "\n" <> T.intercalate "\n" [ "- " <> entryId x <> ": " <> desc x | x <- group ]
  where
    header = case skGroup s of
      Just g  -> "## " <> g
      Nothing -> "## Skills"
    desc x = let d = skDescription x in if T.null d then "(no description)" else d
    entryId x = case skGroup x of
      Just _  -> bareSkillIdText (skId x)
      Nothing -> skillIdText (skId x)

truncateBlock :: Int -> Text -> Text
truncateBlock budget block
  | T.length block <= budget = block
  | otherwise =
      T.take budget block
        <> "\n[...catalog truncated at "
        <> T.pack (show budget)
        <> " chars; "
        <> T.pack (show (T.length block - budget))
        <> " more chars elided...]"

injectAvailableSkills
  :: SkillBackend
  -> Maybe Text
  -> IO (Maybe Text)
injectAvailableSkills backend mPrompt = do
  skills <- sbList backend
  let block = availableSkillsBlock skills
  if T.null block
    then pure mPrompt
    else pure (Just (case mPrompt of
                        Nothing  -> block
                        Just base -> base <> "\n\n" <> block))
