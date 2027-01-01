{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.Types.Core
  ( TrustLevel (..)
  , ProviderId (..)
  , ModelId (..)
  , ToolCallId (..)
  , OpName (..)
  , SessionId
  , mkSessionId
  , mkSystemSessionId
  , sessionIdText
  , isValidSessionId
  , SendMode (..)
  , SendPlainOutcome (..)
  , PlainSendRequest (..)
  ) where

import Data.Aeson (FromJSON, ToJSON)
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)

data TrustLevel = Untrusted | Trusted | Audited
  deriving stock (Eq, Ord, Show, Enum, Bounded, Generic)
  deriving anyclass (ToJSON, FromJSON)

newtype ProviderId = ProviderId Text
  deriving stock (Eq, Ord, Show)
  deriving newtype (ToJSON, FromJSON)

newtype ModelId = ModelId Text
  deriving stock (Eq, Ord, Show)
  deriving newtype (ToJSON, FromJSON)

newtype ToolCallId = ToolCallId Text
  deriving stock (Eq, Ord, Show)
  deriving newtype (ToJSON, FromJSON)

newtype OpName = OpName Text
  deriving stock (Eq, Ord, Show)
  deriving newtype (ToJSON, FromJSON)

-- | Opaque session label. No parse invariant on construction history, but a
-- single strict predicate guards every path-join / network boundary.
newtype SessionId = SessionId Text
  deriving stock (Eq, Ord, Show)
  deriving newtype (ToJSON, FromJSON)

isValidSessionId :: Text -> Bool
isValidSessionId t =
  not (T.null t)
    && T.head t /= '.'
    && T.all (`elem` chars) t
  where
    chars = ['A' .. 'Z'] <> ['a' .. 'z'] <> ['0' .. '9'] <> "_-"

mkSessionId :: Text -> Either Text SessionId
mkSessionId t
  | isValidSessionId t = Right (SessionId t)
  | otherwise          = Left ("invalid session id: " <> T.pack (show t))

mkSystemSessionId :: Text -> SessionId
mkSystemSessionId t
  | isValidSessionId t = SessionId t
  | otherwise          = error ("mkSystemSessionId: invalid session id: " <> T.unpack t)

sessionIdText :: SessionId -> Text
sessionIdText (SessionId t) = t

data SendMode
  = SendAnswersQuestion
  | SendQueued
  deriving stock (Eq, Show)

data SendPlainOutcome
  = SPOStarted
  | SPOQueued
  | SPOAnswered Text
  | SPOError Text
  deriving stock (Eq, Show)

data PlainSendRequest = PlainSendRequest
  { psrFrom    :: SessionId
  , psrTo      :: SessionId
  , psrMessage :: Text
  , psrMode    :: SendMode
  } deriving stock (Eq, Show)
