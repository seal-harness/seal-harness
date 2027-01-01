{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Chat.ToolRender
  ( opEmoji
  , formatToolLine
  ) where

import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T

newtype OpName = OpName Text
  deriving stock (Eq, Ord, Show)

formatToolLine :: Set OpName -> Text -> Text -> Text
formatToolLine secretOps name input =
  opEmoji name <> " " <> name <> " " <> inputDisplay
  where
    inputDisplay
      | OpName name `Set.member` secretOps = "<redacted>"
      | otherwise = truncateInput input
    truncateInput t =
      if T.length t > 120
        then T.take 120 t <> "..."
        else t

opEmoji :: Text -> Text
opEmoji name = case name of
  "SHELL_EXEC"       -> "\x1F4BB"
  "BIN_EXEC"         -> "\x2699\xFE0F"
  "FILE_READ"        -> "\x1F4D6"
  "FILE_WRITE"       -> "\x270D\xFE0F"
  "FILE_PATCH"       -> "\x1F527"
  "SEARCH_FILES"     -> "\x1F50E"
  "WEB_SEARCH"       -> "\x1F50D"
  "WEB_FETCH"        -> "\x1F4C4"
  "SETUP_REPO"       -> "\x1F4E5"
  "SECRET_MANAGE"    -> "\x1F5DD"
  "MEMORY_WRITE"     -> "\x1F9E0"
  "MEMORY_READ"      -> "\x1F9E0"
  "MEMORY_LIST"      -> "\x1F9E0"
  "MEMORY_SEARCH"    -> "\x1F9E0"
  "MEMORY_ARCHIVE"   -> "\x1F9E0"
  "MEMORY_MANAGE"    -> "\x1F9E0"
  "SKILL_WRITE"      -> "\x1F4DD"
  "SKILL_LOAD"       -> "\x1F4DA"
  "SKILL_LIST"       -> "\x1F4DA"
  "SKILL_DELETE"     -> "\x1F4DA"
  "SKILL_MANAGE"     -> "\x1F4DA"
  "AGENT_DEF_WRITE"  -> "\x1F916"
  "AGENT_DEF_READ"   -> "\x1F916"
  "AGENT_DEF_LIST"   -> "\x1F916"
  "AGENT_DEF_DELETE" -> "\x1F916"
  "AGENT_DEF_MANAGE" -> "\x1F916"
  "AGENT_INSTANCES"  -> "\x1F916"
  "AGENT_MANAGE"     -> "\x1F916"
  "AGENT_START"      -> "\x1F680"
  "AGENT_STATUS"     -> "\x1F916"
  "AGENT_STOP"       -> "\x1F6D1"
  "AGENT_INTERRUPT"  -> "\x270B"
  "SHOW_HUMAN"       -> "\x1F4E2"
  "ASK_HUMAN"        -> "\x2753"
  "PROCESS_MANAGE"   -> "\x2699\xFE0F"
  "HARNESS_LIST"     -> "\x1F5A5\xFE0F"
  "HARNESS_START"    -> "\x1F5A5\xFE0F"
  "HARNESS_STOP"     -> "\x1F5A5\xFE0F"
  "OPCODE_DESCRIBE"  -> "\x1F50E"
  "OPCODE_LIST"      -> "\x1F4CB"
  "SESSION_MANAGE"   -> "\x1F4AC"
  _                  -> "\x26A1"
