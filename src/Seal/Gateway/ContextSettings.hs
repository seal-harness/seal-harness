{-# LANGUAGE OverloadedStrings #-}
-- | The context-warning threshold as a settings page sees it: the JSON for
-- @GET \/api\/settings\/context@ and the checked change for @PUT@.
--
-- Pure: the route handlers in 'Seal.Gateway.API' read and write the settings
-- file. Only that human-driven route changes this threshold; no opcode can.
--
-- The same contract as 'Seal.Gateway.AttachmentSettings', with one setting:
-- an unknown key refuses the whole change, @null@ clears the key back to the
-- default, an out-of-range or non-integral value is refused with the range in
-- the sentence, and an empty section becomes 'Nothing'.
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

-- | The wire key of the one setting.
warnKey :: Text
warnKey = "warnAtPercent"

-- | @{warnAtPercent, defaults, bounds}@: the threshold IN EFFECT (an
-- out-of-range value in the file shows as its default, because that is what
-- will actually happen), the built-in default, and the allowed @{min, max}@.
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

-- | Apply a @PUT@ body to the config: an object holding @warnAtPercent@, a
-- whole number within its bounds, or @null@ to go back to the default. Any
-- other key, or a value of another kind or out of range, refuses the whole
-- change.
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
