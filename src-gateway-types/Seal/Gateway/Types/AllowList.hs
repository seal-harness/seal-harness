{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
module Seal.Gateway.Types.AllowList
  ( AllowList (..)
  , isAllowed
  ) where

import Data.Aeson (FromJSON, ToJSON)
import Data.Set (Set)
import Data.Set qualified as Set
import GHC.Generics (Generic)

data AllowList a = AllowAll | AllowOnly (Set a)
  deriving stock (Eq, Show, Generic)
  deriving anyclass (ToJSON, FromJSON)

isAllowed :: Ord a => a -> AllowList a -> Bool
isAllowed _ AllowAll      = True
isAllowed x (AllowOnly s) = x `Set.member` s