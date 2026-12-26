{-# LANGUAGE FlexibleContexts #-}
-- | Aeson encoding helpers shared across Seal's JSON serializations.
--
-- The @stripPrefix*@ family below handles Seal's record-field convention:
-- fields use a leading-lowercase prefix (@teId@, @crModel@, @cbInputSchema@,
-- @msgRole@, @uInput@, …), so the helpers drop the leading run of lowercase
-- letters (the lens prefix) and lowercase the first remaining char, yielding
-- @id@, @model@, @inputSchema@, @role@, @input@, … — matching the camelCase
-- keys the hand-written @EntryRecord@ / @EnvelopeDelta@ / @SessionMeta@
-- instances already use.
--
-- Canonical home; 'Seal.Util.AesonUtils' in the server re-exports from
-- here.
module Seal.Gateway.Types.AesonUtils
  ( -- * Strip-leading-lowercase-prefix helpers (Seal's convention)
    stripPrefixToJSON
  , stripPrefixParseJSON
  , stripPrefixOptions
  , stripLensPrefixCamel
  ) where

import Data.Aeson
import Data.Aeson.Types
import Data.Char
import GHC.Generics

-- ---------------------------------------------------------------------------
-- Strip-leading-lowercase-prefix helpers (Seal's convention)
-- ---------------------------------------------------------------------------

-- | Generic 'ToJSON' using 'stripPrefixOptions' — strips the leading run
-- of lowercase letters (the lens prefix) from each record field and
-- lowercases the first remaining char, keeping camelCase for the rest.
--   @teId → id@, @crMaxTokens → maxTokens@, @cbInputSchema → inputSchema@,
--   @msgRole → role@, @uInput → input@.
stripPrefixToJSON
  :: (Generic a, GToJSON Zero (Rep a)) => a -> Value
stripPrefixToJSON = genericToJSON stripPrefixOptions

-- | Generic 'FromJSON' using 'stripPrefixOptions'. See 'stripPrefixToJSON'.
stripPrefixParseJSON
  :: (Generic a, GFromJSON Zero (Rep a)) => Value -> Parser a
stripPrefixParseJSON = genericParseJSON stripPrefixOptions

-- | 'Options' that strip the leading lowercase lens prefix from record
-- field names (camelCase preserved). Constructor tags are left as-is
-- (Seal's enums encode as bare tags like @"User"@ / @"Request"@).
stripPrefixOptions :: Options
stripPrefixOptions = defaultOptions { fieldLabelModifier = stripLensPrefixCamel }

-- | Drop the leading run of lowercase letters, then lowercase the first
-- remaining character. Examples:
--
--   * @teId       → id@
--   * @teTimestamp → timestamp@
--   * @crMaxTokens → maxTokens@
--   * @cbInputSchema → inputSchema@
--   * @cbForId    → forId@
--   * @msgRole    → role@
--   * @uInput     → input@
--   * @tdName     → name@
--   * @rsContent  → content@
--
-- Field names with no leading lowercase run (e.g. already-@lowerCamel@
-- keys produced by hand-written instances) are returned unchanged except
-- for the (no-op) first-char lowercasing.
stripLensPrefixCamel :: String -> String
stripLensPrefixCamel fieldName =
  case dropWhile isLower fieldName of
    ""           -> fieldName
    firstUpper:rest -> toLower firstUpper : rest
