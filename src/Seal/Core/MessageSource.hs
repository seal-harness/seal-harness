module Seal.Core.MessageSource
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

import Seal.Gateway.Types.MessageSource
