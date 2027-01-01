{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.Types.Stream
  ( BrokerEvent (..)
  , ChangedArea (..)
  , changedFrameType
  , FocusOp (..)
  , RequestEntriesOp (..)
  , ClientMessage (..)
  , ServerEvent (..)
  , decodeServerEvent
  , StreamErrorCode (..)
  ) where

import Data.Aeson (Value, (.:), (.:?))
import Data.Aeson qualified as A
import Data.Maybe (fromMaybe)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Control.Applicative ((<|>))

import Seal.Gateway.Types.Core (SessionId, mkSessionId)

data BrokerEvent
  = BeEntryRecorded SessionId Value
  | BeEntryUpdate SessionId Value
  | BeHarnessStatus Value
  | BeListsSnapshot Value
  | BeAsk SessionId Value
  | BeAskResolved SessionId Value
  | BeActivity SessionId Value
  | BeAgentDefsChanged
  | BeSkillsChanged
  | BeReposChanged
  | BeHealth Value
  | BeChanged ChangedArea
  | BeMachinesChanged
  deriving stock (Eq, Show)

data ChangedArea
  = ChangedProviders
  | ChangedSecrets
  | ChangedChannels
  | ChangedAttachments
  | ChangedContext
  | ChangedSchedules
  | ChangedAccess
  deriving stock (Eq, Show, Enum, Bounded)

changedFrameType :: ChangedArea -> Text
changedFrameType = \case
  ChangedAccess -> "access-changed"
  ChangedSchedules -> "schedules-changed"
  ChangedAttachments -> "attachments-changed"
  ChangedContext -> "context-changed"
  ChangedChannels -> "channels-changed"
  ChangedSecrets -> "secrets-changed"
  ChangedProviders -> "providers-changed"

data FocusOp = FocusOp
  { foSession :: Text
  , foSince   :: Maybe Text
  }
  deriving stock (Eq, Show)

instance A.FromJSON FocusOp where
  parseJSON = A.withObject "focus" $ \o ->
    FocusOp
      <$> (o .: "sessionId" <|> o .: "session")
      <*> (o .:? "since")

instance A.ToJSON FocusOp where
  toJSON (FocusOp sess mSince) = A.object
    ( [ "op" A..= ("focus" :: Text)
      , "sessionId" A..= sess
      ]
      <> maybe [] (\s -> ["since" A..= s]) mSince
    )

data RequestEntriesOp = RequestEntriesOp
  { reoSessionId :: Text
  , reoBefore    :: Maybe Text
  , reoLimit     :: Maybe Int
  } deriving stock (Eq, Show)

instance A.FromJSON RequestEntriesOp where
  parseJSON = A.withObject "request-entries" $ \o ->
    RequestEntriesOp
      <$> o .: "sessionId"
      <*> o .:? "before"
      <*> o .:? "limit"

data ClientMessage = CmFocus FocusOp | CmRequestEntries RequestEntriesOp
  deriving stock (Eq, Show)

instance A.FromJSON ClientMessage where
  parseJSON = A.withObject "ClientMessage" $ \o -> do
    mOp <- o .:? "op"
    case (mOp :: Maybe Text) of
      Just "focus"           -> CmFocus <$> A.parseJSON (A.Object o)
      Just "request-entries" -> CmRequestEntries <$> A.parseJSON (A.Object o)
      Nothing                -> CmFocus <$> A.parseJSON (A.Object o)
      _                      -> fail "unknown op"

decodeServerEvent :: BL.ByteString -> Maybe ServerEvent
decodeServerEvent bs = A.decode bs >>= parseServerEvent

data ServerEvent
  = SeHello Text Text
  | SeHeartbeat
  | SeEntry SessionId Value
  | SeEntryUpdate SessionId Value
  | SeActivity SessionId Value
  | SeReplayEnd SessionId (Maybe Text)
  | SeLists Value
  | SeAsk SessionId Value
  | SeAskResolved SessionId Value
  | SeAgentDefsChanged
  | SeSkillsChanged
  | SeReposChanged
  | SeEntriesChunk SessionId Value
  | SeError StreamErrorCode Text
  deriving stock (Eq, Show)

data StreamErrorCode
  = SecInvalidOp
  | SecInvalidFrame
  | SecSessionNotFound
  | SecFrameTooLarge
  | SecReplayFailed
  | SecReplayAborted
  | SecInternal
  deriving stock (Eq, Show)

instance A.ToJSON StreamErrorCode where
  toJSON = \case
    SecInvalidOp      -> A.String "invalid-op"
    SecInvalidFrame   -> A.String "invalid-frame"
    SecSessionNotFound -> A.String "session-not-found"
    SecFrameTooLarge  -> A.String "frame-too-large"
    SecReplayFailed   -> A.String "replay-failed"
    SecReplayAborted  -> A.String "replay-aborted"
    SecInternal       -> A.String "internal"

instance A.FromJSON StreamErrorCode where
  parseJSON = A.withText "StreamErrorCode" $ \case
    "invalid-op"        -> pure SecInvalidOp
    "invalid-frame"     -> pure SecInvalidFrame
    "session-not-found" -> pure SecSessionNotFound
    "frame-too-large"   -> pure SecFrameTooLarge
    "replay-failed"     -> pure SecReplayFailed
    "replay-aborted"    -> pure SecReplayAborted
    "internal"          -> pure SecInternal
    other               -> fail ("unknown stream error code: " <> show other)

parseServerEvent :: Value -> Maybe ServerEvent
parseServerEvent (A.Object o) =
  case KeyMap.lookup (Key.fromText "type") o of
    Just (A.String t) -> case t of
      "hello" -> SeHello
        <$> (asText =<< KeyMap.lookup (Key.fromText "protocolVersion") o)
        <*> (asText =<< KeyMap.lookup (Key.fromText "serverStartedAt") o)
      "heartbeat" -> Just SeHeartbeat
      "entry" -> SeEntry
        <$> (asSessionId =<< KeyMap.lookup (Key.fromText "sessionId") o)
        <*> pure (fromMaybe A.Null (KeyMap.lookup (Key.fromText "entry") o))
      "entry-update" -> SeEntryUpdate
        <$> (asSessionId =<< KeyMap.lookup (Key.fromText "sessionId") o)
        <*> pure (fromMaybe A.Null (KeyMap.lookup (Key.fromText "entry") o))
      "activity" -> SeActivity
        <$> (asSessionId =<< KeyMap.lookup (Key.fromText "sessionId") o)
        <*> pure (fromMaybe A.Null (KeyMap.lookup (Key.fromText "activity") o))
      "replay-end" -> SeReplayEnd
        <$> (asSessionId =<< KeyMap.lookup (Key.fromText "sessionId") o)
        <*> pure (asText =<< KeyMap.lookup (Key.fromText "lastEntryId") o)
      "lists" -> Just (SeLists (A.Object o))
      "ask" -> SeAsk
        <$> (asSessionId =<< KeyMap.lookup (Key.fromText "sessionId") o)
        <*> pure (fromMaybe A.Null (KeyMap.lookup (Key.fromText "ask") o))
      "ask_resolved" -> SeAskResolved
        <$> (asSessionId =<< KeyMap.lookup (Key.fromText "sessionId") o)
        <*> pure (fromMaybe A.Null (KeyMap.lookup (Key.fromText "ask") o))
      "agent-defs-changed" -> Just SeAgentDefsChanged
      "skills-changed" -> Just SeSkillsChanged
      "repos-changed" -> Just SeReposChanged
      "entries-chunk" -> SeEntriesChunk
        <$> (asSessionId =<< KeyMap.lookup (Key.fromText "sessionId") o)
        <*> pure (A.Object o)
      "error" -> SeError
        <$> (asErrCode =<< KeyMap.lookup (Key.fromText "code") o)
        <*> pure (fromMaybe "" (asText =<< KeyMap.lookup (Key.fromText "message") o))
      _ -> Nothing
    _ -> Nothing
parseServerEvent _ = Nothing

asText :: Value -> Maybe Text
asText (A.String t) = Just t
asText _ = Nothing

asSessionId :: Value -> Maybe SessionId
asSessionId (A.String t) =
  case mkSessionId t of Right s -> Just s; Left _ -> Nothing
asSessionId _ = Nothing

asErrCode :: Value -> Maybe StreamErrorCode
asErrCode v = case A.fromJSON v of
  A.Success c -> Just c
  A.Error _   -> Nothing
