{-# LANGUAGE FlexibleContexts #-}
module Seal.Gateway.Types.AesonUtils
  (
    stripPrefixToJSON
  , stripPrefixParseJSON
  , stripPrefixOptions
  , stripLensPrefixCamel
  ) where

import Data.Aeson
import Data.Aeson.Types
import Data.Char
import GHC.Generics

stripPrefixToJSON
  :: (Generic a, GToJSON Zero (Rep a)) => a -> Value
stripPrefixToJSON = genericToJSON stripPrefixOptions

stripPrefixParseJSON
  :: (Generic a, GFromJSON Zero (Rep a)) => Value -> Parser a
stripPrefixParseJSON = genericParseJSON stripPrefixOptions

stripPrefixOptions :: Options
stripPrefixOptions = defaultOptions { fieldLabelModifier = stripLensPrefixCamel }

stripLensPrefixCamel :: String -> String
stripLensPrefixCamel fieldName =
  case dropWhile isLower fieldName of
    ""           -> fieldName
    firstUpper:rest -> toLower firstUpper : rest
