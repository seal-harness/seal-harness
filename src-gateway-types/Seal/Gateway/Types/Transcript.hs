{-# LANGUAGE DeriveGeneric #-}
module Seal.Gateway.Types.Transcript
  ( Direction (..)
  , TranscriptEntry (..)
  , encodeEntryRaw
  ) where

import Data.Aeson (FromJSON, ToJSON, Value)
import Data.Aeson qualified as A
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict (Map)
import Data.Text (Text)
import Data.Time (UTCTime)
import GHC.Generics (Generic)

import Seal.Gateway.Types.Core (ModelId)
import Seal.Gateway.Types.AesonUtils (stripPrefixToJSON, stripPrefixParseJSON)

data Direction = Request | Response
  deriving stock (Eq, Show, Generic)

instance ToJSON Direction where toJSON = stripPrefixToJSON
instance FromJSON Direction where parseJSON = stripPrefixParseJSON

data TranscriptEntry = TranscriptEntry
  { teId :: Text
  , teTimestamp :: UTCTime
  , teModel :: Maybe ModelId
  , teDirection :: Direction
  , tePayload :: Value
  , teDurationMs :: Maybe Int
  , teCorrelation :: Maybe Text
  , teConvLen :: !(Maybe Int)
  , teMeta :: Map Text Value
  } deriving stock (Eq, Show, Generic)

instance ToJSON TranscriptEntry where toJSON = stripPrefixToJSON
instance FromJSON TranscriptEntry where parseJSON = stripPrefixParseJSON

encodeEntryRaw :: TranscriptEntry -> ByteString
encodeEntryRaw = BL.toStrict . A.encode
