{-# LANGUAGE OverloadedStrings #-}
module Seal.Audit.Predicate
  ( shouldAudit
  , extractAction
  , extractTargetId
  ) where

import Data.Aeson (Value, withObject, (.:))
import Data.Aeson.Types (parseMaybe)
import Control.Applicative ((<|>))
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set

import Seal.Core.Types (OpName (..))

auditedActions :: Map OpName (Set Text)
auditedActions = Map.fromList
  [ (OpName "SKILL_MANAGE", Set.fromList ["write", "delete"])
  , (OpName "AGENT_DEF_MANAGE", Set.fromList ["write", "delete"])
  , (OpName "SECRET_MANAGE", Set.fromList ["put", "delete"])
  , (OpName "MEMORY_MANAGE", Set.fromList ["write", "archive"])
  ]

shouldAudit :: OpName -> Maybe Text -> Bool
shouldAudit opName mAction =
  case mAction of
    Nothing -> False
    Just action -> case Map.lookup opName auditedActions of
      Nothing -> False
      Just allowed -> Set.member action allowed

extractAction :: Value -> Maybe Text
extractAction = parseMaybe (withObject "input" (.: "action"))

extractTargetId :: Value -> Text
extractTargetId v =
  let mId = parseMaybe (withObject "input" (.: "id")) v
      mName = parseMaybe (withObject "input" (.: "name")) v
      mPath = parseMaybe (withObject "input" (.: "path")) v
  in fromMaybe "-" (mId <|> mName <|> mPath)
