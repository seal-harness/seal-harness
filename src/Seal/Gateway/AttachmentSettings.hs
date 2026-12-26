{-# LANGUAGE OverloadedStrings #-}
-- | The attachment limits as a settings page sees them: the JSON for
-- @GET \/api\/settings\/attachments@ and the checked change for @PUT@.
--
-- Pure: the route handlers in 'Seal.Gateway.API' read and write the
-- settings file. Only that human-driven route changes these limits; no
-- opcode can.
module Seal.Gateway.AttachmentSettings
  ( attachmentSettingsJson
  , applyAttachmentSettings
  ) where

import Data.Aeson (Value (..), object, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Foldable (foldlM)
import Data.Aeson.Types (parseJSON, parseMaybe)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Attachment (AttachmentLimits (..), defaultAttachmentLimits)
import Seal.Config.File

-- | One setting: its wire key, its bounds, its value in the limits, and how
-- to set it in the file section.
data Setting = Setting
  { _setting_key :: !Text
  , _setting_bounds :: !LimitBounds
  , _setting_value :: AttachmentLimits -> Int
  , _setting_set :: Maybe Int -> AttachmentsFileConfig -> AttachmentsFileConfig
  }

settings :: [Setting]
settings =
  [ Setting
      { _setting_key = "maxUnsentMbPerSession"
      , _setting_bounds = unsentMbBounds
      , _setting_value = megabytes . _attachmentLimits_maxUnsentBytesPerSession
      , _setting_set = \v c -> c { afcMaxUnsentMbPerSession = v }
      }
  , Setting
      { _setting_key = "maxFileMb"
      , _setting_bounds = fileMbBounds
      , _setting_value = megabytes . _attachmentLimits_maxFileBytes
      , _setting_set = \v c -> c { afcMaxFileMb = v }
      }
  , Setting
      { _setting_key = "maxFilesPerMessage"
      , _setting_bounds = filesPerMessageBounds
      , _setting_value = _attachmentLimits_maxFilesPerMessage
      , _setting_set = \v c -> c { afcMaxFilesPerMessage = v }
      }
  ]
  where
    megabytes n = n `div` (1024 * 1024)

-- | @{maxUnsentMbPerSession, maxFileMb, maxFilesPerMessage, defaults,
-- bounds}@: the limits in effect (an out-of-range value in the file shows
-- as its default), the built-in defaults, and each setting's @{min, max}@.
attachmentSettingsJson :: RuntimeConfig -> Value
attachmentSettingsJson cfg = object $
  [ Key.fromText (_setting_key s) .= _setting_value s limits | s <- settings ]
  <> [ "defaults" .= object
         [ Key.fromText (_setting_key s) .= _setting_value s defaultAttachmentLimits | s <- settings ]
     , "bounds" .= object
         [ Key.fromText (_setting_key s) .= object
             [ "min" .= _limitBounds_min (_setting_bounds s)
             , "max" .= _limitBounds_max (_setting_bounds s) ]
         | s <- settings ]
     ]
  where
    limits = fst (resolveAttachmentLimits cfg)

-- | Apply a @PUT@ body to the config: an object holding any of the three
-- keys, each a whole number within its bounds, or @null@ to go back to the
-- default. A key left out keeps its value. Any other key, or a value of
-- another kind or out of range, refuses the whole change.
applyAttachmentSettings :: Value -> RuntimeConfig -> Either Text RuntimeConfig
applyAttachmentSettings body cfg = case body of
  Object o -> do
    let known = [ _setting_key s | s <- settings ]
    case [ k | k <- map Key.toText (KeyMap.keys o), k `notElem` known ] of
      (k : _) -> Left ("unknown setting: " <> k)
      [] -> pure ()
    section <- foldlM (applyOne o) (sectionOf cfg) settings
    pure cfg { rcAttachments = if section == emptyAttachmentsFileConfig then Nothing else Just section }
  _ -> Left "the body must be a JSON object"
  where
    sectionOf c = fromMaybe emptyAttachmentsFileConfig (rcAttachments c)
    applyOne o section s = case KeyMap.lookup (Key.fromText (_setting_key s)) o of
      Nothing -> Right section
      Just Null -> Right (_setting_set s Nothing section)
      Just v@(Number _)
        | Just i <- parseMaybe parseJSON v
        , i >= _limitBounds_min (_setting_bounds s)
        , i <= _limitBounds_max (_setting_bounds s) -> Right (_setting_set s (Just i) section)
      Just _ -> Left (_setting_key s <> " must be a whole number from "
        <> tshow (_limitBounds_min (_setting_bounds s)) <> " to " <> tshow (_limitBounds_max (_setting_bounds s)))
    tshow :: Int -> Text
    tshow = T.pack . show
