{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.Types.MessageSource
  ( ConversationId (..)
  , mkConversationId
  , conversationIdText
  , UserId (..)
  , mkUserId
  , userIdText
  , MessageSource (..)
  , mkMessageSource
  , maxConversationIdLen
  , maxUserIdLen
  , maxOpenEntries
  , maxOpenFieldLen
  ) where

import Data.Aeson (FromJSON, ToJSON)
import Data.Char (isControl)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)

import Seal.Gateway.Types.ChannelKind (ChannelKind)

maxConversationIdLen :: Int
maxConversationIdLen = 256

maxUserIdLen :: Int
maxUserIdLen = 256

maxOpenEntries :: Int
maxOpenEntries = 32

maxOpenFieldLen :: Int
maxOpenFieldLen = 256

-- | A server-derived, transport-scoped conversation key. NEVER read from a
-- message body — always minted from authenticated transport metadata (e.g.
-- the Signal peer's phone number + UUID, the web session's authenticated
-- principal). Smart-constructed; the predicate bounds length and charset so
-- an attacker cannot bloat the transcript or exhaust a cursor map.
newtype ConversationId = ConversationId Text
  deriving stock (Eq, Ord, Show)
  deriving newtype (ToJSON, FromJSON)

mkConversationId :: Text -> Either Text ConversationId
mkConversationId t
  | T.null t              = Left "conversation id is empty"
  | T.length t > maxConversationIdLen
                          = Left ("conversation id too long (>" <> T.pack (show maxConversationIdLen) <> ")")
  | T.head t == '.'       = Left "conversation id must not start with '.'"
  | not (T.all validConvChar t)
                          = Left "conversation id has invalid characters"
  | otherwise             = Right (ConversationId t)

validConvChar :: Char -> Bool
validConvChar c =
  c `Set.member` convChars
  where
    convChars :: Set Char
    convChars = Set.fromList
      $ ['A'..'Z'] <> ['a'..'z'] <> ['0'..'9'] <> "_-:+"

conversationIdText :: ConversationId -> Text
conversationIdText (ConversationId t) = t

newtype UserId = UserId Text
  deriving stock (Eq, Ord, Show)
  deriving newtype (ToJSON, FromJSON)

mkUserId :: Text -> Either Text UserId
mkUserId t
  | T.null t              = Left "user id is empty"
  | T.length t > maxUserIdLen
                          = Left ("user id too long (>" <> T.pack (show maxUserIdLen) <> ")")
  | not (T.all validUserChar t)
                          = Left "user id has invalid characters"
  | otherwise             = Right (UserId t)

validUserChar :: Char -> Bool
validUserChar c = c `Set.member` userChars
  where
    userChars :: Set Char
    userChars = Set.fromList
      $ ['A'..'Z'] <> ['a'..'z'] <> ['0'..'9'] <> "_+-:"

userIdText :: UserId -> Text
userIdText (UserId t) = t

data MessageSource = MessageSource
  { msConversationId :: ConversationId
  , msChannelKind    :: ChannelKind
  , msUserId         :: Maybe UserId
  , msOpen           :: Map Text Text
  } deriving stock (Eq, Show, Generic)
  deriving anyclass (ToJSON, FromJSON)

mkMessageSource
  :: ConversationId
  -> ChannelKind
  -> Maybe UserId
  -> Map Text Text
  -> Either Text MessageSource
mkMessageSource cid kind mUid open0
  | Map.size open0 > maxOpenEntries
      = Left ("open metadata map has too many entries (>" <> T.pack (show maxOpenEntries) <> ")")
  | Map.member "conversationId" open0
      = Left "open field key 'conversationId' is reserved"
  | otherwise =
      let open1 = Map.mapKeys stripControl open0
          open2 = Map.map stripControl open1
      in if anyTooLong open2
           then Left ("open field key/value too long (>" <> T.pack (show maxOpenFieldLen) <> ")")
           else Right MessageSource
                  { msConversationId = cid
                  , msChannelKind    = kind
                  , msUserId         = mUid
                  , msOpen           = open2
                  }
  where
    anyTooLong m = any (\(k,v) -> T.length k > maxOpenFieldLen || T.length v > maxOpenFieldLen)
                       (Map.toList m)

stripControl :: Text -> Text
stripControl = T.filter (not . isControl)
