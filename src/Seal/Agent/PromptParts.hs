{-# LANGUAGE OverloadedStrings #-}
-- | Behavioral guidance blocks that stay in the prompt, plus the
-- @\<available_agents\>@ catalog.
--
-- The general working rules (batching calls, calling tools rather than
-- narrating, finishing the work, @BIN_EXEC@ for @git@/@gh@) live in the
-- @seal-usage@ skill body, not here: one copy, and the operator edits it
-- as text. What remains is the per-spawn note only a child session needs.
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

-- ---------------------------------------------------------------------------
-- W3 (issue #154): the <available_agents> catalog
-- ---------------------------------------------------------------------------

-- | The per-def catalog budget (chars). Matches the skills catalog
-- (4096) — with repo-prefixed ids and 256-char descriptions, ~19
-- metaswarm agents fit comfortably; truncation is observable via the
-- marker, and AGENT_DEF_LIST always stays complete.
availableAgentsBudget :: Int
availableAgentsBudget = 4096

-- | The one-line note injected into a LEAF child's prompt instead of the
-- catalog (the child's registry has no spawn capability, so advertising
-- agents it cannot delegate to would waste turns).
leafAgentNote :: Text
leafAgentNote = "You are a leaf agent; delegation is not available."

-- | The note injected into a SPAWNING child's prompt telling it that its
-- results will be auto-announced to its parent and that it should not
-- busy-poll for its own status. Push-based completion delivery means the
-- child never needs to check its own status — the harness handles
-- upward notification automatically.
childAutoAnnounceNote :: Text
childAutoAnnounceNote =
  "Your results will be auto-announced to your parent. Do not busy-poll \
  \for your own status."

-- | The untruncated @\<available_agents\>@ catalog block: one bullet per
-- def (@- \<full-id\> [\<role\>]: \<description|name-fallback\>@), grouped
-- by 'adGroup' with @## \<group\>@ headers (ungrouped defs fall under
-- @## Agents@), ending with the AGENT_START nudge line. The block is
-- truncated to 'availableAgentsBudget' with the elided-count marker.
-- The empty list renders @\"\"@ (the caller skips injection — no empty
-- tags are ever emitted). Bullets always use the FULL merged-backend id
-- (workdir-prefixed where applicable) — that is what AGENT_START accepts.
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

-- | Render one group's section: a header line (the group name, or
-- \"Agents\" for the ungrouped section) followed by the @- id [role]: text@
-- bullets.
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

-- | Truncate the block to the budget, appending the elided count when
-- truncation occurs (character boundary — 'Text' is Unicode-correct).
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

-- | Append the @\<available_agents\>@ catalog to the resolved system
-- prompt. Pure over the def list (the caller passes 'adbList' from the
-- per-turn union backend). Returns the prompt unchanged (no catalog)
-- when the list is empty, so no empty tags are ever emitted. The catalog
-- is appended AFTER everything else (skills catalog last per the
-- cache-friendly ordering; agents follow).
injectAvailableAgents :: [AgentDef] -> Maybe Text -> Maybe Text
injectAvailableAgents defs mPrompt =
  let block = availableAgentsBlock defs
  in if T.null block
       then mPrompt
       else pure (case mPrompt of
                    Nothing  -> block
                    Just base -> base <> "\n\n" <> block)
