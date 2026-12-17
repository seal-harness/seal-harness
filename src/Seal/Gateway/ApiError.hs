{-# LANGUAGE OverloadedStrings #-}
-- | Stable error codes for API error replies. Every error body carries the
-- existing human-readable @error@ text plus a fixed lowercase @code@, so a
-- client can choose its own wording per code instead of showing the
-- server's text. Codes are only ever added, never renamed or removed.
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

-- | One stable error code.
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
    -- ^ The vault is locked (or not open), so a secret could not be read or
    -- written.
  | ErrSettingsUnreadable
    -- ^ The settings file exists but can't be read, so nothing was shown or
    -- changed.
  | ErrAgeMissing
    -- ^ Vault setup: the encryption tool is not installed.
  | ErrNeedsTerminal
    -- ^ Vault setup: the hardware-key tool needs a terminal.
  | ErrKeyNoAnswer
    -- ^ Vault setup: the hardware key did not answer the test.
  | ErrKeyCheckFailed
    -- ^ Vault setup: the key failed its encrypt and decrypt test, or the
    -- recorded key could not be loaded.
  | ErrVaultExists
    -- ^ Vault setup: a vault key is already recorded.
  | ErrSetupInProgress
    -- ^ Vault setup: another setup is running.
  | ErrVaultUnreadable
    -- ^ Vault setup: the vault file can't be opened with the key.
  | ErrConfigWriteFailed
    -- ^ Vault setup: the key could not be recorded in the settings.
  | ErrVaultNotOpen
    -- ^ A key could not be saved because no vault is open.
  | ErrStaleVersion
    -- ^ A save named the version it was read at, and the item was changed
    -- since; nothing was saved.
  | ErrSetupRecorded
    -- ^ Setup: the local-execution choice has already been recorded once.
  | ErrNoWorkingMachine
    -- ^ Setup: turning local execution off needs a machine Seal has reached.
  | ErrHardenedBuild
    -- ^ Setup: this remote-only-untrusted build has no local executor.
  | ErrKeyPassphraseRequired
    -- ^ A machine's key file is encrypted and no passphrase was supplied. The
    -- client asks the human for one and retries. A code rather than a phrase
    -- so no part of the client depends on matching an English sentence.
  deriving stock (Eq, Show, Enum, Bounded)

-- | The code's wire word.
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
  ErrNoWorkingMachine -> "no_working_machine"
  ErrHardenedBuild -> "hardened_build"
  ErrKeyPassphraseRequired -> "key_passphrase_required"

-- | Every code, in declaration order.
allApiErrorCodes :: [ApiErrorCode]
allApiErrorCodes = [minBound .. maxBound]

-- | Read a code from its wire word.
parseApiErrorCode :: Text -> Maybe ApiErrorCode
parseApiErrorCode t = lookup t [ (apiErrorCodeText c, c) | c <- allApiErrorCodes ]

instance ToJSON ApiErrorCode where
  toJSON = toJSON . apiErrorCodeText

instance FromJSON ApiErrorCode where
  parseJSON = withText "ApiErrorCode" $ \t ->
    maybe (fail ("unknown error code: " <> T.unpack t)) pure (parseApiErrorCode t)

-- | The code for an error reply that has no more specific one, from its
-- HTTP status.
codeForStatus :: Status -> ApiErrorCode
codeForStatus st = case statusCode st of
  401 -> ErrUnauthenticated
  403 -> ErrForbidden
  404 -> ErrNotFound
  409 -> ErrConflict
  501 -> ErrNotImplemented
  n | n >= 500 -> ErrInternal
    | otherwise -> ErrBadRequest

-- | An error body: @{"error": <text>, "code": <code>}@.
apiErrorJson :: ApiErrorCode -> Text -> Value
apiErrorJson code msg = object [ "error" .= msg, "code" .= code ]

-- | An error body that also carries @details@, e.g. the item as it is
-- stored now.
apiErrorJsonWith :: ApiErrorCode -> Text -> Value -> Value
apiErrorJsonWith code msg details = object [ "error" .= msg, "code" .= code, "details" .= details ]
