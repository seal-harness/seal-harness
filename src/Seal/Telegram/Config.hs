{-# LANGUAGE OverloadedStrings #-}
module Seal.Telegram.Config
  ( TelegramToken (..)
  , mkTelegramToken
  , telegramTokenText
  , TelegramConfig (..)
  , defaultTelegramConfig
  , defaultTelegramChunkLimit
  , resolveTelegramConfig
  , telegramConfigCodec
  , telegramVaultKey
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

telegramVaultKey :: Text
telegramVaultKey = "TELEGRAM_BOT_TOKEN"

newtype TelegramToken = TelegramToken Text
  deriving stock (Eq, Show)

mkTelegramToken :: Text -> Either Text TelegramToken
mkTelegramToken t
  | T.null t        = Left "telegram token is empty"
  | T.head t == '-' = Left "telegram token must not start with '-' (option injection)"
  | not (T.all validTokenChar t)
                     = Left "telegram token has invalid characters"
  | otherwise       = Right (TelegramToken t)

validTokenChar :: Char -> Bool
validTokenChar c = c `Set.member` tokenChars
  where
    tokenChars :: Set Char
    tokenChars = Set.fromList
      $ ['A'..'Z'] <> ['a'..'z'] <> ['0'..'9'] <> "+-:_"

telegramTokenText :: TelegramToken -> Text
telegramTokenText (TelegramToken t) = t

data TelegramConfig = TelegramConfig
  { tcToken         :: Maybe Text
  , tcTextChunkLimit :: Maybe Int
  , tcAllowFrom     :: AllowList Text
  } deriving stock (Eq, Show)

defaultTelegramChunkLimit :: Int
defaultTelegramChunkLimit = 3900

defaultTelegramConfig :: TelegramConfig
defaultTelegramConfig = TelegramConfig
  { tcToken = Nothing
  , tcTextChunkLimit = Just defaultTelegramChunkLimit
  , tcAllowFrom = AllowAll
  }

telegramConfigCodec :: Toml.TomlCodec TelegramConfig
telegramConfigCodec = TelegramConfig
  <$> Toml.dioptional (Toml.text "token")            .= tcToken
  <*> Toml.dioptional (Toml.int "text_chunk_limit")  .= tcTextChunkLimit
  <*> allowListCodec                                  .= tcAllowFrom

resolveTelegramConfig
  :: Maybe TelegramConfig -> Maybe Text
  -> Either Text (TelegramToken, Int, AllowList UserId)
resolveTelegramConfig mSection mVaultToken =
  case mVaultToken <|> (mSection >>= tcToken) of
    Nothing -> Left "telegram: no token configured (set [telegram].token or supply via vault)"
    Just tokenRaw -> do
      token <- mkTelegramToken tokenRaw
      let tgCfg = fromMaybe defaultTelegramConfig mSection
          limit  = fromMaybe defaultTelegramChunkLimit (tcTextChunkLimit tgCfg)
      allowUserId <- mapAllowUserId (tcAllowFrom tgCfg)
      Right (token, limit, allowUserId)

mapAllowUserId :: AllowList Text -> Either Text (AllowList UserId)
mapAllowUserId AllowAll = Right AllowAll
mapAllowUserId (AllowOnly txts) = do
  uids <- traverse mkUserIdText (Set.toList txts)
  Right (AllowOnly (Set.fromList uids))
  where
    mkUserIdText t = case mkUserId t of
      Right u  -> Right u
      Left err -> Left ("telegram allow_from has invalid user id " <> T.pack (show t) <> ": " <> err)
