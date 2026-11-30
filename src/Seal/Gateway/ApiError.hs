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
