{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.Config
  ( GatewayConfig (..)
  , PartialGatewayConfig (..)
  , defaultGatewayConfig
  , gatewayConfigCodec
  , gatewayTableCodec
  , loadLegacyGatewayTable
  , withGatewayDefaults
  , tlsEnabled
  , effectiveTlsPaths
  , tlsConfigError
  , tlsOriginError
  , gatewayHostError
  , hostResolves
  , gatewayHostResolutionError
  ) where

import Control.Exception (IOException, try)
import Data.Char (isSpace)
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Network.Socket
  ( AddrInfo (..), AddrInfoFlag (AI_PASSIVE), SocketType (Stream), defaultHints
  , getAddrInfo )
import System.Directory (doesFileExist)
import Validation (Validation (..))

import Toml ((.=))
import Toml qualified

data GatewayConfig = GatewayConfig
  { gcPort           :: Int
  , gcHost           :: Text
  , gcStaticDir      :: Maybe Text
  , gcAllowedOrigins :: [Text]
  , gcFileExplorerEnabled :: Maybe Bool
  , gcFileDownloadPromptBytes :: Maybe Int
  , gcFileDownloadChunkBytes :: Maybe Int
  , gcFileDownloadAllowBlocked :: Maybe Bool
  , gcTlsCert        :: Maybe Text
  , gcTlsKey         :: Maybe Text
  , gcTls            :: Bool
  , gcTlsHosts       :: [Text]
  } deriving stock (Eq, Show)

defaultGatewayConfig :: GatewayConfig
defaultGatewayConfig = GatewayConfig
  { gcPort = 8080
  , gcHost = "localhost"
  , gcStaticDir = Nothing
  , gcAllowedOrigins = ["http://localhost:8080"]
  , gcFileExplorerEnabled = Nothing
  , gcFileDownloadPromptBytes = Nothing
  , gcFileDownloadChunkBytes = Nothing
  , gcFileDownloadAllowBlocked = Nothing
  , gcTlsCert = Nothing
  , gcTlsKey = Nothing
  , gcTls = False
  , gcTlsHosts = []
  }

gatewayHostError :: Text -> Maybe Text
gatewayHostError raw
  | T.null (T.strip raw) = Just (hostRefusal "it is empty or blank" emptyFix)
  | T.any isSpace raw    = Just (hostRefusal "it contains whitespace" spacedFix)
  | T.any (== '/') raw   = Just (hostRefusal "it looks like a URL or a path" bareFix)
  | T.any (`elem` bracketed) raw =
      Just (hostRefusal "it is bracketed"
             "write an IPv6 literal without brackets, e.g. \"::1\"")
  | otherwise = Nothing
  where
    bracketed = "[]" :: String
    emptyFix = "set a hostname (\"localhost\") or a wildcard (\"0.0.0.0\")"
    spacedFix = "remove the surrounding or embedded whitespace: \"localhost\""
    bareFix = "write the bare host or address, e.g. \"localhost\" or \"0.0.0.0\""

hostRefusal :: Text -> Text -> Text
hostRefusal why fix =
  "[gateway] host is not a bindable address: " <> why <> ".\n  " <> fix

hostResolves :: Text -> IO Bool
hostResolves raw = do
  let hints = defaultHints { addrFlags = [AI_PASSIVE], addrSocketType = Stream }
  resolved <-
    try (getAddrInfo (Just hints) (Just (T.unpack raw)) Nothing)
      :: IO (Either IOException [AddrInfo])
  pure (either (const False) (not . null) resolved)

gatewayHostResolutionError :: (Text -> IO Bool) -> Text -> IO (Maybe Text)
gatewayHostResolutionError resolves raw = do
  ok <- resolves raw
  pure $ if ok
    then Nothing
    else Just
      ("[gateway] host = \"" <> raw <> "\" does not resolve to any address.\n"
        <> "  Fix or remove the line (the default is \"localhost\"), or set\n"
        <> "  host = \"0.0.0.0\" to bind every interface.")

gatewayConfigCodec :: Toml.TomlCodec PartialGatewayConfig
gatewayConfigCodec = PartialGatewayConfig
  <$> Toml.dimap (fmap fromIntegral) (fmap fromIntegral) (Toml.dioptional (Toml.integer "port")) .= pgcPort
  <*> Toml.dioptional (Toml.text "host") .= pgcHost
  <*> Toml.dioptional (Toml.text "static_dir") .= pgcStaticDir
  <*> originsCodec .= pgcAllowedOrigins
  <*> Toml.dioptional (Toml.bool "file_explorer_enabled") .= pgcFileExplorerEnabled
  <*> Toml.dimap (fmap fromIntegral) (fmap fromIntegral) (Toml.dioptional (Toml.integer "file_download_prompt_bytes")) .= pgcFileDownloadPromptBytes
  <*> Toml.dimap (fmap fromIntegral) (fmap fromIntegral) (Toml.dioptional (Toml.integer "file_download_chunk_bytes")) .= pgcFileDownloadChunkBytes
  <*> Toml.dioptional (Toml.bool "file_download_allow_blocked") .= pgcFileDownloadAllowBlocked
  <*> Toml.dioptional (Toml.text "tls_cert") .= pgcTlsCert
  <*> Toml.dioptional (Toml.text "tls_key") .= pgcTlsKey
  <*> Toml.dioptional (Toml.bool "tls") .= pgcTls
  <*> hostsCodec .= pgcTlsHosts

gatewayTableCodec :: Toml.TomlCodec (Maybe PartialGatewayConfig)
gatewayTableCodec = Toml.dioptional (Toml.table gatewayConfigCodec "gateway")

loadLegacyGatewayTable :: FilePath -> IO (Maybe PartialGatewayConfig)
loadLegacyGatewayTable path = do
  exists <- doesFileExist path
  if not exists then pure Nothing else do
    outcome <- try (TIO.readFile path) :: IO (Either IOException Text)
    pure $ case outcome of
      Left _     -> Nothing
      Right text -> case Toml.parse text of
        Left _     -> Nothing
        Right toml -> case Toml.runTomlCodec gatewayTableCodec toml of
          Success table -> table
          Failure _     -> Nothing

data PartialGatewayConfig = PartialGatewayConfig
  { pgcPort           :: Maybe Int
  , pgcHost           :: Maybe Text
  , pgcStaticDir      :: Maybe Text
  , pgcAllowedOrigins :: [Text]
  , pgcFileExplorerEnabled :: Maybe Bool
  , pgcFileDownloadPromptBytes :: Maybe Int
  , pgcFileDownloadChunkBytes :: Maybe Int
  , pgcFileDownloadAllowBlocked :: Maybe Bool
  , pgcTlsCert        :: Maybe Text
  , pgcTlsKey         :: Maybe Text
  , pgcTls            :: Maybe Bool
  , pgcTlsHosts       :: [Text]
  } deriving stock (Eq, Show)

withGatewayDefaults :: PartialGatewayConfig -> GatewayConfig
withGatewayDefaults p = GatewayConfig
  { gcPort           = fromMaybe (gcPort defaultGatewayConfig) (pgcPort p)
  , gcHost           = fromMaybe (gcHost defaultGatewayConfig) (pgcHost p)
  , gcStaticDir      = pgcStaticDir p
  , gcAllowedOrigins = if null (pgcAllowedOrigins p)
                         then gcAllowedOrigins defaultGatewayConfig
                         else pgcAllowedOrigins p
  , gcFileExplorerEnabled = pgcFileExplorerEnabled p
  , gcFileDownloadPromptBytes = pgcFileDownloadPromptBytes p
  , gcFileDownloadChunkBytes = pgcFileDownloadChunkBytes p
  , gcFileDownloadAllowBlocked = pgcFileDownloadAllowBlocked p
  , gcTlsCert        = pgcTlsCert p
  , gcTlsKey         = pgcTlsKey p
  , gcTls            = fromMaybe False (pgcTls p)
  , gcTlsHosts       = pgcTlsHosts p
  }

originsCodec :: Toml.TomlCodec [Text]
originsCodec = Toml.dimap Just maybeToList (Toml.dioptional (Toml.arrayOf Toml._Text "allowed_origins"))
  where
    maybeToList Nothing   = []
    maybeToList (Just xs) = xs

hostsCodec :: Toml.TomlCodec [Text]
hostsCodec = Toml.dimap Just maybeToList (Toml.dioptional (Toml.arrayOf Toml._Text "tls_hosts"))
  where
    maybeToList Nothing   = []
    maybeToList (Just xs) = xs

tlsEnabled :: GatewayConfig -> Bool
tlsEnabled cfg = gcTls cfg || (isJust (gcTlsCert cfg) && isJust (gcTlsKey cfg))

effectiveTlsPaths :: FilePath -> FilePath -> GatewayConfig -> (FilePath, FilePath)
effectiveTlsPaths defaultCert defaultKey cfg =
  ( maybe defaultCert T.unpack (gcTlsCert cfg)
  , maybe defaultKey T.unpack (gcTlsKey cfg) )

tlsConfigError :: GatewayConfig -> Maybe Text
tlsConfigError cfg = case (gcTlsCert cfg, gcTlsKey cfg) of
  (Nothing, Nothing) -> Nothing
  (Just _, Just _)   -> Nothing
  (Just _, Nothing)  ->
    Just "[gateway] tls_cert is set but tls_key is not: both are required to serve HTTPS."
  (Nothing, Just _)  ->
    Just "[gateway] tls_key is set but tls_cert is not: both are required to serve HTTPS."

tlsOriginError :: Bool -> Maybe Text -> Maybe Text
tlsOriginError tls mOrigin
  | not tls = Nothing
  | otherwise = case mOrigin of
      Nothing -> Nothing
      Just o
        | "https://" `T.isPrefixOf` o -> Nothing
        | otherwise ->
            Just ("[gateway] tls_cert/tls_key are set but [access_control] origin is \""
                   <> o <> "\".\n  Clients will reach this gateway over https, so set origin to "
                   <> "the https URL they use (rp_id follows from its host).")
