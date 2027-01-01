{-# LANGUAGE OverloadedStrings #-}
module Seal.Skills.Autoload
  ( injectAutoloadSkill
  , injectCodegraphSkill
  , renderSkillForPrompt
  ) where

import Data.Text (Text)

import Seal.Skills.Backend (SkillBackend (..))
import Seal.Skills.Types (Skill (..), mkSkillId, skillIdText)

codegraphSkillId :: Text
codegraphSkillId = "codegraph"

injectAutoloadSkill
  :: SkillBackend
  -> Maybe Text
  -> Maybe Text
  -> IO (Maybe Text)
injectAutoloadSkill _ Nothing prompt = pure prompt
injectAutoloadSkill backend (Just skillIdText_) prompt = do
  case mkSkillId skillIdText_ of
    Left _err -> pure prompt
    Right sid -> do
      mSkill <- sbRead backend sid
      case mSkill of
        Nothing    -> pure prompt
        Just skill -> pure (Just (renderSkillForPrompt prompt skill))

renderSkillForPrompt :: Maybe Text -> Skill -> Text
renderSkillForPrompt mPrompt skill =
  case mPrompt of
    Nothing    -> rendered
    Just base  -> base <> "\n\n" <> rendered
  where
    rendered =
      "# Auto-loaded skill: " <> skillIdText (skId skill) <> "\n\n"
      <> skBody skill

injectCodegraphSkill
  :: Maybe Text
  -> Maybe Text
  -> Maybe Text
injectCodegraphSkill Nothing prompt = prompt
injectCodegraphSkill (Just body) prompt =
  let rendered = "# Auto-loaded skill: " <> codegraphSkillId <> "\n\n" <> body
  in case prompt of
       Nothing   -> Just rendered
       Just base -> Just (base <> "\n\n" <> rendered)
