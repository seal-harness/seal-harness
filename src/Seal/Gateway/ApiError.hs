{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiError
  ( ApiErrorCode (..)
  , apiErrorCodeText
  , parseApiErrorCode
  , allApiErrorCodes
  , codeForStatus
  , apiErrorJson
  , apiErrorJsonWith
  ) where

import Data.Aeson (FromJSON (..), ToJSON (..), Value, object, withText, (.=))
import Data.Text (Text)
import Data.Text qualified as T
import Network.HTTP.Types (Status, statusCode)

data ApiErrorCode
  = ErrBadRequest
  | ErrUnauthenticated
  | ErrForbidden
  | ErrNotFound
  | ErrConflict
  | ErrNotImplemented
  | ErrInternal
  | ErrSessionNotFound
  | ErrVaultLocked
  | ErrSettingsUnreadable
  | ErrAgeMissing
  | ErrNeedsTerminal
  | ErrKeyNoAnswer
  | ErrKeyCheckFailed
  | ErrVaultExists
  | ErrSetupInProgress
  | ErrVaultUnreadable
  | ErrConfigWriteFailed
  | ErrVaultNotOpen
  | ErrStaleVersion
  | ErrSetupRecorded
  | ErrHardenedBuild
  | ErrKeyPassphraseRequired
  deriving stock (Eq, Show, Enum, Bounded)

apiErrorCodeText :: ApiErrorCode -> Text
apiErrorCodeText = \case
  ErrBadRequest -> "bad_request"
  ErrUnauthenticated -> "unauthenticated"
  ErrForbidden -> "forbidden"
  ErrNotFound -> "not_found"
  ErrConflict -> "conflict"
  ErrNotImplemented -> "not_implemented"
  ErrInternal -> "internal"
  ErrSessionNotFound -> "session_not_found"
  ErrVaultLocked -> "vault_locked"
  ErrSettingsUnreadable -> "settings_unreadable"
  ErrAgeMissing -> "age_missing"
  ErrNeedsTerminal -> "needs_terminal"
  ErrKeyNoAnswer -> "key_no_answer"
  ErrKeyCheckFailed -> "key_check_failed"
  ErrVaultExists -> "vault_exists"
  ErrSetupInProgress -> "setup_in_progress"
  ErrVaultUnreadable -> "vault_unreadable"
  ErrConfigWriteFailed -> "config_write_failed"
  ErrVaultNotOpen -> "vault_not_open"
  ErrStaleVersion -> "stale_version"
  ErrSetupRecorded -> "setup_recorded"
  ErrHardenedBuild -> "hardened_build"
  ErrKeyPassphraseRequired -> "key_passphrase_required"

allApiErrorCodes :: [ApiErrorCode]
allApiErrorCodes = [minBound .. maxBound]

parseApiErrorCode :: Text -> Maybe ApiErrorCode
parseApiErrorCode t = lookup t [ (apiErrorCodeText c, c) | c <- allApiErrorCodes ]

instance ToJSON ApiErrorCode where
  toJSON = toJSON . apiErrorCodeText

instance FromJSON ApiErrorCode where
  parseJSON = withText "ApiErrorCode" $ \t ->
    maybe (fail ("unknown error code: " <> T.unpack t)) pure (parseApiErrorCode t)

codeForStatus :: Status -> ApiErrorCode
codeForStatus st = case statusCode st of
  401 -> ErrUnauthenticated
  403 -> ErrForbidden
  404 -> ErrNotFound
  409 -> ErrConflict
  501 -> ErrNotImplemented
  n | n >= 500 -> ErrInternal
    | otherwise -> ErrBadRequest

apiErrorJson :: ApiErrorCode -> Text -> Value
apiErrorJson code msg = object [ "error" .= msg, "code" .= code ]

apiErrorJsonWith :: ApiErrorCode -> Text -> Value -> Value
apiErrorJsonWith code msg details = object [ "error" .= msg, "code" .= code, "details" .= details ]
