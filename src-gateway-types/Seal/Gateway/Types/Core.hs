{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE OverloadedStrings #-}
-- | Shared leaf vocabulary for the gateway API contract. These types are
-- the wire-protocol primitives: 'SessionId', 'TrustLevel', 'ProviderId',
-- 'ModelId', 'ToolCallId', 'OpName'. They have no internal Seal
-- dependencies — only external packages (aeson, text).
--
-- Both the server ('seal-server') and channel clients ('seal-chat-channels')
-- import these. This module is the canonical home; 'Seal.Core.Types' in the
-- server re-exports from here.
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

-- | Total constructor for known-safe system strings (e.g. @"web"@,
-- @"manual"@). Calls 'isValidSessionId' internally and errors on
-- failure — it does NOT bypass validation. Use only for compile-time-
-- known literals; runtime-derived strings should use 'mkSessionId' (the
-- 'Either'-returning variant).
mkSystemSessionId :: Text -> SessionId
mkSystemSessionId t
  | isValidSessionId t = SessionId t
  | otherwise          = error ("mkSystemSessionId: invalid session id: " <> T.unpack t)

sessionIdText :: SessionId -> Text
sessionIdText (SessionId t) = t

-- | Whether a plain message may answer the session's open question.
-- @SendAnswersQuestion@ (the web default) offers the text as the answer
-- to a pending 'ASK_HUMAN' first; @SendQueued@ always starts a turn.
data SendMode
  = SendAnswersQuestion
  | SendQueued
  deriving stock (Eq, Show)

-- | The outcome of a plain-text send (no slash commands, no attachments).
-- Used by the @SESSION_SEND@ opcode's callback. The full web-path
-- 'SendOutcome' (in 'Seal.Gateway.Send') is a superset that also covers
-- slash-command output and attachment errors; this slim type avoids
-- pulling gateway types into the ISA layer.
data SendPlainOutcome
  = SPOStarted        -- ^ turn started immediately (session was idle)
  | SPOQueued         -- ^ message queued behind a running turn
  | SPOAnswered Text  -- ^ consumed as answer to a pending question
  | SPOError Text     -- ^ send failed (e.g. session not found)
  deriving stock (Eq, Show)

-- | A plain-text send requested by an opcode: who is sending, who receives,
-- the text, and how it may be delivered.
--
-- The sender is a field of its own rather than inferred from the process, so
-- the gateway can record provenance — which session wrote this message — for
-- a message no person wrote. It is attribution only: the opcode has already
-- decided whether the send is allowed, and nothing about the receiver's
-- behaviour depends on it.
--
-- A record rather than another positional argument: 'psrFrom' and 'psrTo' are
-- both 'SessionId', so a positional pair lets a caller silently swap them, and
-- a swap here would attribute a message to the wrong session.
data PlainSendRequest = PlainSendRequest
  { psrFrom    :: SessionId
  , psrTo      :: SessionId
  , psrMessage :: Text
  , psrMode    :: SendMode
  } deriving stock (Eq, Show)
