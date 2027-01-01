{-# LANGUAGE OverloadedStrings #-}
module Seal.Transcript.Entries
  ( EntryKind (..)
  , Envelope (..)
  , EnvelopeDelta (..)
  , EntryRecord (..)
  , emptyEnvelopeDelta
  , applyDelta
  , effectiveEnvelope
  , encodeEntryRecordRaw
  ) where

import Data.Aeson
  ( FromJSON (..), ToJSON (..), object, withObject, (.:), (.:?), (.=), (.!=) )
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Aeson.Types (withText)
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict (Map)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime)
import GHC.Generics (Generic)

import Seal.Core.Types (ModelId)
import Seal.Providers.Class (StopReason, ToolChoice (..), ToolDefinition (..), Usage (..))

data EntryKind
  = EKRequest
  | EKResponse
  | EKHarness
  | EKCompaction
  deriving stock (Eq, Show, Generic)

instance ToJSON EntryKind where
  toJSON EKRequest    = "request"
  toJSON EKResponse   = "response"
  toJSON EKHarness    = "harness"
  toJSON EKCompaction = "compaction"

instance FromJSON EntryKind where
  parseJSON = withText "EntryKind" $ \t ->
    case t of
      "request"    -> pure EKRequest
      "response"   -> pure EKResponse
      "harness"    -> pure EKHarness
      "compaction" -> pure EKCompaction
      _            -> fail ("unknown EntryKind: " <> T.unpack t)

data Envelope = Envelope
  { envModel      :: ModelId
  , envSystem     :: Maybe Text
  , envTools      :: [ToolDefinition]
  , envToolChoice :: ToolChoice
  , envMaxTokens  :: Int
  } deriving stock (Eq, Show)

data EnvelopeDelta = EnvelopeDelta
  { edModel      :: Maybe ModelId
  , edSystem     :: Maybe (Maybe Text)
  , edTools      :: Maybe [ToolDefinition]
  , edToolChoice :: Maybe ToolChoice
  , edMaxTokens  :: Maybe Int
  } deriving stock (Eq, Show)

emptyEnvelopeDelta :: EnvelopeDelta
emptyEnvelopeDelta = EnvelopeDelta Nothing Nothing Nothing Nothing Nothing

instance ToJSON EnvelopeDelta where
  toJSON d = object (catMaybes'
    [ ("model" .=)      <$> edModel d
    , ("tools" .=)      <$> edTools d
    , ("toolChoice" .=) <$> edToolChoice d
    , ("maxTokens" .=)  <$> edMaxTokens d
    ] <> systemField)
    where
      systemField = case edSystem d of
        Nothing       -> []
        Just Nothing  -> ["system" .= A.Null]
        Just (Just t) -> ["system" .= t]

instance FromJSON EnvelopeDelta where
  parseJSON = withObject "EnvelopeDelta" $ \o -> do
    let mSystem = case KeyMap.lookup (Key.fromString "system") o of
          Nothing -> Nothing
          Just v  -> Just (case v of
            A.Null     -> Nothing
            A.String t -> Just t
            _          -> Nothing)
    EnvelopeDelta
      <$> o .:? "model"
      <*> pure mSystem
      <*> o .:? "tools"
      <*> o .:? "toolChoice"
      <*> o .:? "maxTokens"

applyDelta :: Envelope -> EnvelopeDelta -> Envelope
applyDelta env d = Envelope
  { envModel      = fromMaybe (envModel env) (edModel d)
  , envSystem     = case edSystem d of
      Nothing     -> envSystem env
      Just system -> system
  , envTools      = fromMaybe (envTools env) (edTools d)
  , envToolChoice = fromMaybe (envToolChoice env) (edToolChoice d)
  , envMaxTokens  = fromMaybe (envMaxTokens env) (edMaxTokens d)
  }

effectiveEnvelope :: Envelope -> [EntryRecord] -> [(EntryRecord, Envelope)]
effectiveEnvelope = go
  where
    go _ [] = []
    go env (e : es) =
      let env' = case erKind e of
            EKRequest -> case erEnvelope e of
              Nothing -> env
              Just d  -> applyDelta env d
            _ -> env
      in (e, env') : go env' es

data EntryRecord = EntryRecord
  { erId          :: Text
  , erTimestamp   :: UTCTime
  , erKind        :: EntryKind
  , erConvLen     :: Int
  , erEnvelope    :: Maybe EnvelopeDelta
  , erUsage       :: Maybe Usage
  , erStop        :: Maybe StopReason
  , erDurationMs  :: Maybe Int
  , erHarness     :: Maybe Text
  , erCorrelation :: Maybe Text
  , erMeta        :: Map Text A.Value
  } deriving stock (Eq, Show)

instance ToJSON EntryRecord where
  toJSON e = object $
    [ "id"          .= erId e
    , "ts"          .= erTimestamp e
    , "kind"        .= erKind e
    , "convLen"     .= erConvLen e
    ] <> envelopeField <> responseFields <> harnessField <> commonFields
    where
      envelopeField   = maybe [] (\d -> ["envelope" .= d]) (erEnvelope e)
      responseFields  = case erKind e of
        EKResponse -> catMaybes'
          [ ("usage" .=)      <$> erUsage e
          , ("stop" .=)       <$> erStop e
          , ("durationMs" .=) <$> erDurationMs e
          ]
        _ -> []
      harnessField    = maybe [] (\h -> ["harness" .= h]) (erHarness e)
      commonFields    =
        catMaybes'
          [ ("correlation" .=) <$> erCorrelation e
          ] <> ["meta" .= erMeta e | not (null (erMeta e))]

instance FromJSON EntryRecord where
  parseJSON = withObject "EntryRecord" $ \o -> do
    kind <- o .: "kind"
    EntryRecord
      <$> o .:  "id"
      <*> o .:  "ts"
      <*> pure kind
      <*> o .:  "convLen"
      <*> o .:? "envelope"
      <*> o .:? "usage"
      <*> o .:? "stop"
      <*> o .:? "durationMs"
      <*> o .:? "harness"
      <*> o .:? "correlation"
      <*> o .:? "meta" .!= mempty

encodeEntryRecordRaw :: EntryRecord -> ByteString
encodeEntryRecordRaw = BL.toStrict . A.encode

catMaybes' :: [Maybe (a, b)] -> [(a, b)]
catMaybes' = foldr (\mx acc -> maybe acc (: acc) mx) []