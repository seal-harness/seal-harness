{-# LANGUAGE OverloadedStrings #-}
module Seal.Security.WebAuthn.Types
  ( AccessMode (..)
  , accessModeText
  , parseAccessMode
  , CosePublicKey (..)
  , Credential (..)
  ) where

import Data.ByteString (ByteString)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime)

data AccessMode
  = AccessUnconfigured
  | AccessOpen
  | AccessPasskey
  deriving stock (Eq, Show)

accessModeText :: AccessMode -> Text
accessModeText mode = case mode of
  AccessUnconfigured -> "unconfigured"
  AccessOpen         -> "open"
  AccessPasskey      -> "passkey"

parseAccessMode :: Text -> Either Text AccessMode
parseAccessMode t = case T.strip (T.toLower t) of
  "none"    -> Right AccessOpen
  "passkey" -> Right AccessPasskey
  other     -> Left ("invalid access_control.mode \"" <> other
                      <> "\" (expected \"passkey\" or \"none\")")

newtype CosePublicKey = CosePublicKey ByteString
  deriving stock (Eq, Show)

data Credential = Credential
  { credId        :: ByteString
  , credPublicKey :: CosePublicKey
  , credSignCount :: Int
  , credLabel     :: Text
  , credCreatedAt :: UTCTime
  , credRpId      :: Text
  , credAddedVia  :: Maybe Text
  } deriving stock (Eq, Show)
