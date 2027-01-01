{-# LANGUAGE OverloadedStrings #-}
module Seal.Signal.Config
  ( SignalAccount (..)
  , mkSignalAccount
  , signalAccountText
  , SignalConfig (..)
  , defaultSignalConfig
  , defaultSignalChunkLimit
  , resolveSignalConfig
  , signalConfigCodec
  ) where

import Control.Applicative ((<|>))
import Data.Maybe (fromMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Toml ((.=))
import Toml qualified

import Seal.Core.AllowList (AllowList (..), allowListCodec)
import Seal.Core.MessageSource (UserId, mkUserId)

newtype SignalAccount = SignalAccount Text
  deriving stock (Eq, Show)

mkSignalAccount :: Text -> Either Text SignalAccount
mkSignalAccount t
  | T.null t        = Left "signal account is empty"
  | T.head t == '-' = Left "signal account must not start with '-' (option injection)"
  | not (T.all validAccountChar t)
                    = Left "signal account has invalid characters"
  | otherwise       = Right (SignalAccount t)

validAccountChar :: Char -> Bool
validAccountChar c = c `Set.member` accountChars
  where
    accountChars :: Set Char
    accountChars = Set.fromList
      $ ['A'..'Z'] <> ['a'..'z'] <> ['0'..'9'] <> "+-:_"

signalAccountText :: SignalAccount -> Text
signalAccountText (SignalAccount t) = t

data SignalConfig = SignalConfig
  { scAccount        :: Maybe Text
  , scTextChunkLimit :: Maybe Int
  , scAllowFrom      :: AllowList Text
  } deriving stock (Eq, Show)

defaultSignalChunkLimit :: Int
defaultSignalChunkLimit = 4000

defaultSignalConfig :: SignalConfig
defaultSignalConfig = SignalConfig
  { scAccount = Nothing
  , scTextChunkLimit = Just defaultSignalChunkLimit
  , scAllowFrom = AllowAll
  }

signalConfigCodec :: Toml.TomlCodec SignalConfig
signalConfigCodec = SignalConfig
  <$> Toml.dioptional (Toml.text "account")         .= scAccount
  <*> Toml.dioptional (Toml.int "text_chunk_limit") .= scTextChunkLimit
  <*> allowListCodec                                 .= scAllowFrom

resolveSignalConfig
  :: Maybe SignalConfig -> Maybe Text
  -> Either Text (SignalAccount, Int, AllowList UserId)
resolveSignalConfig mSection mVaultAccount =
  case mVaultAccount <|> (mSection >>= scAccount) of
    Nothing -> Left "signal: no account configured (set [signal].account or supply via vault)"
    Just acctRaw -> do
      acct <- mkSignalAccount acctRaw
      let sigCfg = fromMaybe defaultSignalConfig mSection
          limit  = fromMaybe defaultSignalChunkLimit (scTextChunkLimit sigCfg)
      allowUserId <- mapAllowUserId (scAllowFrom sigCfg)
      Right (acct, limit, allowUserId)

mapAllowUserId :: AllowList Text -> Either Text (AllowList UserId)
mapAllowUserId AllowAll = Right AllowAll
mapAllowUserId (AllowOnly txts) = do
  uids <- traverse mkUserIdText (Set.toList txts)
  Right (AllowOnly (Set.fromList uids))
  where
    mkUserIdText t = case mkUserId t of
      Right u  -> Right u
      Left err -> Left ("signal allow_from has invalid user id " <> T.pack (show t) <> ": " <> err)
