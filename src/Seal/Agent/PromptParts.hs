{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.PromptParts
  ( availableAgentsBlock
  , injectAvailableAgents
  , leafAgentNote
  , childAutoAnnounceNote
  ) where

import Data.List (groupBy, sortOn)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Agent.Def.Types (AgentDef (..), agentDefIdText)

availableAgentsBudget :: Int
availableAgentsBudget = 4096

leafAgentNote :: Text
leafAgentNote = "You are a leaf agent; delegation is not available."

childAutoAnnounceNote :: Text
childAutoAnnounceNote =
  "Your results will be auto-announced to your parent. Do not busy-poll \
  \for your own status."

availableAgentsBlock :: [AgentDef] -> Text
availableAgentsBlock [] = ""
availableAgentsBlock defs = truncateBlock budget (fullBlock defs)
  where
    budget = availableAgentsBudget
    fullBlock ds =
      "<available_agents>\n"
      <> T.intercalate "\n\n" (map renderGroup grouped)
      <> "\n\nDelegate with AGENT_START using an id before relying on an agent."
      <> "\n</available_agents>"
      where
        sorted = sortOn (\d -> (groupKey d, agentDefIdText (adId d))) ds
        grouped = groupBy (\a b -> groupKey a == groupKey b) sorted
        groupKey d = fromMaybe "" (adGroup d)

renderGroup :: [AgentDef] -> Text
renderGroup [] = ""
renderGroup group@(d0:_) =
  header <> "\n" <> T.intercalate "\n" (map bullet group)
  where
    header = case adGroup d0 of
      Just g  -> "## " <> g
      Nothing -> "## Agents"
    bullet d = "- " <> agentDefIdText (adId d) <> roleSuffix (adRole d)
               <> ": " <> primaryText d
    primaryText d = case adDescription d of
      Just desc | not (T.null (T.strip desc)) -> desc
      _         -> adName d
    roleSuffix (Just r) = " [" <> r <> "]"
    roleSuffix Nothing  = ""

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

injectAvailableAgents :: [AgentDef] -> Maybe Text -> Maybe Text
injectAvailableAgents defs mPrompt =
  let block = availableAgentsBlock defs
  in if T.null block
       then mPrompt
       else pure (case mPrompt of
                    Nothing  -> block
                    Just base -> base <> "\n\n" <> block)
