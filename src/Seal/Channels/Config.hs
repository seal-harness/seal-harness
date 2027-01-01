{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Config
  (
    ChannelId (..)
  , mkChannelId
  , channelIdText
  , isValidChannelId
  , ChannelConfig (..)
  , ResolvedChannel (..)
  , channelConfigCodec
  , keyChannelIdBiMap
  , restrictChannelKind
  , telegramVaultKeyFor
  , resolveChannelConfig
  , fromSignalConfig
  , fromTelegramConfig
  ) where
import Data.Bifunctor (first)

import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Toml ((.=))
import Toml qualified
import Toml.Codec.BiMap (BiMap (..), TomlBiMap, TomlBiMapError (..))
import Toml.Parser (parseKey, unTomlParseError)
import Toml.Type.Key (Key)
import Toml.Type.Printer (prettyKey)

import Seal.Core.AllowList (AllowList (..), allowListCodec)
import Seal.Core.ChannelKind (ChannelKind (..), channelKindFromText, channelKindToText)
import Seal.Core.MessageSource (UserId)
import Seal.Signal.Config
  ( SignalAccount
  , SignalConfig (..)
  , defaultSignalConfig
  , resolveSignalConfig
  )
import Seal.Telegram.Config
  ( TelegramConfig (..)
  , TelegramToken
  , defaultTelegramConfig
  , resolveTelegramConfig
  )

newtype ChannelId = ChannelId Text
  deriving stock (Eq, Ord, Show)

isValidChannelId :: Text -> Bool
isValidChannelId t =
  not (T.null t)
    && T.head t /= '-'
    && T.all validIdChar t
  where
    validIdChar :: Char -> Bool
    validIdChar c = c `Set.member` idChars
    idChars :: Set Char
    idChars = Set.fromList
      $ ['A'..'Z'] <> ['a'..'z'] <> ['0'..'9'] <> "_-"

mkChannelId :: Text -> Either Text ChannelId
mkChannelId t
  | isValidChannelId t = Right (ChannelId t)
  | otherwise          = Left ("invalid channel id: " <> T.pack (show t))

channelIdText :: ChannelId -> Text
channelIdText (ChannelId t) = t

data ChannelConfig = ChannelConfig
  { ccKind           :: ChannelKind
  , ccLabel          :: Maybe Text
  , ccAccount        :: Maybe Text
  , ccToken          :: Maybe Text
  , ccTextChunkLimit :: Maybe Int
  , ccAllowFrom      :: AllowList Text
  } deriving stock (Eq, Show)

data ResolvedChannel
  = ResolvedSignal SignalAccount Int (AllowList UserId)
  | ResolvedTelegram TelegramToken Int (AllowList UserId)
  deriving stock (Eq, Show)

restrictChannelKind :: Text -> Either Text ChannelKind
restrictChannelKind t = case channelKindFromText t of
  Just Signal   -> Right Signal
  Just Telegram -> Right Telegram
  Just _        -> Left ("invalid channel kind: " <> t <> " (only signal/telegram allowed)")
  Nothing       -> Left ("unknown channel kind: " <> t)

channelConfigCodec :: Toml.TomlCodec ChannelConfig
channelConfigCodec = ChannelConfig
  <$> Toml.textBy channelKindToText restrictChannelKind "kind"  .= ccKind
  <*> Toml.dioptional (Toml.text "label")                      .= ccLabel
  <*> Toml.dioptional (Toml.text "account")                    .= ccAccount
  <*> Toml.dioptional (Toml.text "token")                      .= ccToken
  <*> Toml.dioptional (Toml.int "text_chunk_limit")            .= ccTextChunkLimit
  <*> allowListCodec                                            .= ccAllowFrom

keyChannelIdBiMap :: TomlBiMap Key ChannelId
keyChannelIdBiMap = BiMap
  { forward  = first (ArbitraryError . ("invalid channel id key: " <>) . T.pack . show)
                . mkChannelId . prettyKey
  , backward = first (ArbitraryError . unTomlParseError) . parseKey . channelIdText
  }

telegramVaultKeyFor :: ChannelId -> Text
telegramVaultKeyFor cid =
  if channelIdText cid == "telegram"
    then "TELEGRAM_BOT_TOKEN"
    else "TELEGRAM_BOT_TOKEN_" <> channelIdText cid

resolveChannelConfig
  :: ChannelId
  -> ChannelConfig
  -> Maybe Text
  -> Either Text ResolvedChannel
resolveChannelConfig _ cc mVaultToken =
  case ccKind cc of
    Signal -> do
      (acct, limit, allow) <- resolveSignalConfig (Just (signalConfigFromChannel cc)) Nothing
      Right (ResolvedSignal acct limit allow)
    Telegram -> do
      (token, limit, allow) <- resolveTelegramConfig (Just (telegramConfigFromChannel cc)) mVaultToken
      Right (ResolvedTelegram token limit allow)
    _ -> Left "unsupported channel kind (only signal/telegram allowed)"

signalConfigFromChannel :: ChannelConfig -> SignalConfig
signalConfigFromChannel cc = defaultSignalConfig
  { scAccount        = ccAccount cc
  , scTextChunkLimit = ccTextChunkLimit cc
  , scAllowFrom      = ccAllowFrom cc
  }

telegramConfigFromChannel :: ChannelConfig -> TelegramConfig
telegramConfigFromChannel cc = defaultTelegramConfig
  { tcToken         = ccToken cc
  , tcTextChunkLimit = ccTextChunkLimit cc
  , tcAllowFrom     = ccAllowFrom cc
  }

fromSignalConfig :: SignalConfig -> ChannelConfig
fromSignalConfig sc = ChannelConfig
  { ccKind           = Signal
  , ccLabel          = Nothing
  , ccAccount        = scAccount sc
  , ccToken          = Nothing
  , ccTextChunkLimit = scTextChunkLimit sc
  , ccAllowFrom      = scAllowFrom sc
  }

fromTelegramConfig :: TelegramConfig -> ChannelConfig
fromTelegramConfig tc = ChannelConfig
  { ccKind           = Telegram
  , ccLabel          = Nothing
  , ccAccount        = Nothing
  , ccToken          = tcToken tc
  , ccTextChunkLimit = tcTextChunkLimit tc
  , ccAllowFrom      = tcAllowFrom tc
  }
