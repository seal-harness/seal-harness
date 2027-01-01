{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Chat.Admit
  ( Admission (..)
  , admission
  , describeRejection
  ) where

import Data.Text (Text)

import Seal.Gateway.Types.AllowList (AllowList (..), isAllowed)
import Seal.Gateway.Types.MessageSource (UserId, userIdText)

data Admission
  = Admitted
  |
    RejectedNoIdentity
  |
    RejectedNotAllowed
  deriving stock (Eq, Show)

admission :: AllowList UserId -> Maybe UserId -> Admission
admission AllowAll _ = Admitted
admission (AllowOnly _) Nothing = RejectedNoIdentity
admission allow@(AllowOnly _) (Just uid)
  | isAllowed uid allow = Admitted
  | otherwise           = RejectedNotAllowed

describeRejection :: Text -> Maybe UserId -> Admission -> Maybe Text
describeRejection _         _    Admitted = Nothing
describeRejection channel mUid reason = Just $
  "[channel] rejected message from " <> who <> " on " <> channel <> " (" <> why <> ")"
  where
    who = maybe "unknown sender" userIdText mUid
    why = case reason of
      RejectedNoIdentity   -> "no sender identity"
      RejectedNotAllowed   -> "not on allow_from"
