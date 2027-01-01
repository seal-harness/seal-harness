{-# LANGUAGE OverloadedStrings #-}
module Seal.Harness.Observer
  ( observeClaudeCode
  ) where

import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Harness.Registry (Liveness (..))

observeClaudeCode :: Text -> Map Text Text -> Liveness
observeClaudeCode screen markers
  | not hasSealId && paneDead        = LvExited
  | not hasSealId                    = LvOrphaned
  | T.isInfixOf "Thinking" stripped  = LvThinking
  | T.isInfixOf "Working" stripped   = LvThinking
  | isAwaiting screen                 = LvAwaitingInput
  | otherwise                        = LvIdle
  where
    hasSealId = Map.member "seal_id" markers
    paneDead  = Map.lookup "pane_dead" markers == Just "1"
    stripped  = T.strip screen
    isAwaiting s =
      let ll = T.strip (lastLine s)
      in ll == ">" || ll == ">"
         || T.isInfixOf "? (y/n)" s
         || T.isInfixOf "? Yes/No" s
         || T.isInfixOf "Press Enter" s

lastLine :: Text -> Text
lastLine s = case filter (not . T.null) (T.lines s) of
  []  -> ""
  xs  -> last xs

