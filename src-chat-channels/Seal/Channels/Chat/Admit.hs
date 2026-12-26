{-# LANGUAGE OverloadedStrings #-}
-- | Admission control for inbound chat-channel messages.
--
-- The single place that decides whether a message from a given sender is
-- allowed to enter the harness. Both live adapters
-- ('Seal.Channels.Chat.Signal', 'Seal.Channels.Chat.Telegram') call this from
-- their reader loop, so the two channels cannot drift apart.
--
-- Why this exists: @allow_from@ was parsed, validated, threaded all the way to
-- the channel and then never read. 'Seal.Gateway.Types.AllowList.isAllowed'
-- had no production call site at all, so every sender was processed as if
-- allow-listed, and one message permanently retargeted the channel's replies
-- into that sender's chat (issue #332).
--
-- The decision is deliberately a pure function over the allow-list and the
-- sender identity, so it is testable without a platform and so the caller
-- cannot accidentally check it after mutating state: the adapters consult it
-- /before/ writing the reply target.
module Seal.Channels.Chat.Admit
  ( Admission (..)
  , admission
  , describeRejection
  ) where

import Data.Text (Text)

import Seal.Gateway.Types.AllowList (AllowList (..), isAllowed)
import Seal.Gateway.Types.MessageSource (UserId, userIdText)

-- | The outcome of the admission decision.
data Admission
  = Admitted
  | -- | @allow_from@ is a non-empty list and the transport reported no sender
    -- identity. An unidentifiable sender is not an allow-listed sender, so
    -- this fails closed.
    RejectedNoIdentity
  | -- | @allow_from@ is a non-empty list and the sender is not on it.
    RejectedNotAllowed
  deriving stock (Eq, Show)

-- | Decide whether a message from @mSender@ may be processed under @allow@.
--
-- An absent or empty @allow_from@ ('AllowAll') admits everyone — that is the
-- long-standing meaning of the field, and changing it would silently lock out
-- every deployment whose config predates enforcement.
admission :: AllowList UserId -> Maybe UserId -> Admission
admission AllowAll _ = Admitted
admission (AllowOnly _) Nothing = RejectedNoIdentity
admission allow@(AllowOnly _) (Just uid)
  | isAllowed uid allow = Admitted
  | otherwise           = RejectedNotAllowed

-- | The operator-visible one-line record of a rejection, or 'Nothing' when the
-- message was admitted (nothing to report).
--
-- Carries the channel and the sender identity — needed to tell a
-- misconfigured deployment from a probing stranger — and deliberately never
-- the message body, which may carry anything. The reason is included so the
-- two failure modes are distinguishable in a log: a sender that is present
-- but not allowed, versus a transport that reported no identity at all.
describeRejection :: Text -> Maybe UserId -> Admission -> Maybe Text
describeRejection _         _    Admitted = Nothing
describeRejection channel mUid reason = Just $
  "[channel] rejected message from " <> who <> " on " <> channel <> " (" <> why <> ")"
  where
    who = maybe "unknown sender" userIdText mUid
    -- Total by construction: 'Admitted' returned 'Nothing' above, so the only
    -- reachable forms here are the two rejections.
    why = case reason of
      RejectedNoIdentity   -> "no sender identity"
      RejectedNotAllowed   -> "not on allow_from"
