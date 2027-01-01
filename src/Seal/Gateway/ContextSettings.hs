{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ContextSettings
  ( contextSettingsJson
  , applyContextSettings
  ) where

import Data.Aeson (Value (..), object, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Aeson.Types (parseJSON, parseMaybe)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Config.File

warnKey :: Text
warnKey = "warnAtPercent"

contextSettingsJson :: RuntimeConfig -> Value
contextSettingsJson cfg = object
  [ Key.fromText warnKey .= threshold
  , "defaults" .= object [ Key.fromText warnKey .= defaultWarnAtPercent ]
  , "bounds" .= object
      [ Key.fromText warnKey .= object
          [ "min" .= _limitBounds_min warnAtPercentBounds
          , "max" .= _limitBounds_max warnAtPercentBounds ]
      ]
  ]
  where
    threshold = fst (resolveContextThreshold cfg)

applyContextSettings :: Value -> RuntimeConfig -> Either Text RuntimeConfig
applyContextSettings body cfg = case body of
  Object o -> do
    case [ k | k <- map Key.toText (KeyMap.keys o), k /= warnKey ] of
      (k : _) -> Left ("unknown setting: " <> k)
      [] -> pure ()
    section <- case KeyMap.lookup (Key.fromText warnKey) o of
      Nothing -> Right (sectionOf cfg)
      Just Null -> Right (ContextFileConfig Nothing False)
      Just v@(Number _)
        | Just i <- parseMaybe parseJSON v
        , i >= _limitBounds_min warnAtPercentBounds
        , i <= _limitBounds_max warnAtPercentBounds ->
            Right (ContextFileConfig (Just i) False)
      Just _ -> Left (warnKey <> " must be a whole number from "
        <> tshow (_limitBounds_min warnAtPercentBounds) <> " to "
        <> tshow (_limitBounds_max warnAtPercentBounds))
    pure cfg { rcContext = if section == ContextFileConfig Nothing False then Nothing else Just section }
  _ -> Left "the body must be a JSON object"
  where
    sectionOf = fromMaybe (ContextFileConfig Nothing False) . rcContext
    tshow :: Int -> Text
    tshow = T.pack . show
