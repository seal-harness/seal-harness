{-# LANGUAGE OverloadedStrings #-}
module Seal.Core.AllowList
  ( AllowList (..)
  , isAllowed
  , allowListCodec
  ) where

import Data.Set qualified as Set
import Data.Text (Text)
import Toml qualified

import Seal.Gateway.Types.AllowList

allowListCodec :: Toml.TomlCodec (AllowList Text)
allowListCodec = Toml.dimap toList fromList (Toml.dioptional (Toml.arrayOf Toml._Text "allow_from"))
  where
    toList :: AllowList Text -> Maybe [Text]
    toList AllowAll       = Nothing
    toList (AllowOnly xs) = Just (Set.toList xs)
    fromList :: Maybe [Text] -> AllowList Text
    fromList Nothing   = AllowAll
    fromList (Just xs) = AllowOnly (Set.fromList xs)
