{-# LANGUAGE OverloadedStrings #-}
module Seal.Providers.ContextWindow
  ( modelContextWindow
  , modelMaxOutputTokens
  ) where

import Data.Text (Text)
import Data.Text qualified as T

modelContextWindow :: Text -> Int
modelContextWindow m
  | "claude-sonnet-" `T.isPrefixOf` m = 200000
  | "claude-opus-"   `T.isPrefixOf` m = 200000
  | "claude-haiku-"  `T.isPrefixOf` m = 200000
  | "gpt-4o-"        `T.isPrefixOf` m = 128000
  | "gpt-4-turbo"    `T.isPrefixOf` m = 128000
  | "llama3.1"       `T.isPrefixOf` m = 128000
  | "llama3"         `T.isPrefixOf` m = 8192
  | "glm-5"          `T.isPrefixOf` m = 1048576
  | "deepseek-v4"    `T.isPrefixOf` m = 1000000
  | otherwise                          = 0

modelMaxOutputTokens :: Text -> Int
modelMaxOutputTokens m
  | "claude-"   `T.isPrefixOf` m = 64000
  | "gpt-4o-"   `T.isPrefixOf` m = 16384
  | "llama3"    `T.isPrefixOf` m = 4096
  | "glm-5"     `T.isPrefixOf` m = 8192
  | otherwise                     = 0
