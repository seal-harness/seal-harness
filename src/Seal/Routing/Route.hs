{-# LANGUAGE OverloadedStrings #-}
module Seal.Routing.Route
  ( ParseError (..)
  , RoutingDecision (..)
  , route
  , terseSynopsis
  ) where

import Data.Text (Text)
import Data.Text qualified as T

import Seal.Handles.Tab (TabIndex, tabIndexFromText)
import Seal.Tabs.Types (TabSlashCommand (..))

newtype ParseError = ParseError Text
  deriving stock (Eq, Show)

data RoutingDecision
  = Focus TabIndex
  | Inject TabIndex Text
  | Plain Text
  | TabCommand TabSlashCommand
  | CurrentTab
  | NewSession Text
  | SlashCommand Text
  deriving stock (Eq, Show)

route :: Text -> Either ParseError RoutingDecision
route t
  | T.null t             = Right (Plain t)
  | T.head t /= '/'      = Right (Plain t)
  | otherwise            =
      let rest = T.drop 1 t
          (tok, after) = T.break (== ' ') rest
      in if T.null rest
           then Right (Plain "/")
           else case tabIndexFromText tok of
             Right idx -> Right (focusOrInject idx after)
             Left _ | rest == "tab" ->
                  Right CurrentTab
               | rest == "new" || T.isPrefixOf "new " rest ->
                  Right (NewSession (stripNewPrefix rest))
               | otherwise ->
                  Right (SlashCommand rest)

stripNewPrefix :: Text -> Text
stripNewPrefix rest =
  if rest == "new"
    then ""
    else T.drop 1 (snd (T.breakOn " " rest))

focusOrInject :: TabIndex -> Text -> RoutingDecision
focusOrInject idx after
  | T.null (T.strip after) = Focus idx
  | otherwise               =
      let payload = T.drop 1 after
      in Inject idx payload

terseSynopsis :: Text
terseSynopsis = "/N [payload]  Switch to tab N (0-9a-z, or two chars with a digit), or inject payload into it"