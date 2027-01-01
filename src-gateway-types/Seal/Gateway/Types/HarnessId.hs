{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.Types.HarnessId
  ( HarnessId (..)
  , parseHarnessId
  , harnessIdToText
  , isValidHarnessIdText
  ) where

import Data.Aeson (FromJSON, ToJSON)
import Data.Text (Text)
import Data.Text qualified as T
import Data.UUID.Types qualified as U
import GHC.Generics (Generic)

newtype HarnessId = HarnessId Text
  deriving stock (Eq, Ord, Show, Generic)
  deriving newtype (ToJSON, FromJSON)

harnessIdToText :: HarnessId -> Text
harnessIdToText (HarnessId t) = t

parseHarnessId :: Text -> Either Text HarnessId
parseHarnessId t
  | isValidHarnessIdText t = Right (HarnessId t)
  | otherwise              = Left ("invalid HarnessId: " <> t)

isValidHarnessIdText :: Text -> Bool
isValidHarnessIdText t =
  case U.fromString (T.unpack t) of
    Just _  -> True
    Nothing -> False