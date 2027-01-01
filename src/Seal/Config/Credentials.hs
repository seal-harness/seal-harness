{-# LANGUAGE OverloadedStrings #-}
module Seal.Config.Credentials
  ( CredentialsFile (..)
  , credentialsCodec
  , normalizeCredentialsTable
  , decodeCredentials
  , encodeCredentials
  , loadCredentials
  , saveCredentials
  , createCredentialsFile
  , updateCredentialsFile
  , MigrationOutcome (..)
  , migrateLegacyCredentials
  , enrollCredential
  , credentialsVersion
  ) where

import Control.Concurrent.MVar (withMVar)
import Control.Exception (IOException, displayException, try)
import Data.ByteString qualified as BS
import Data.HashMap.Strict qualified as HashMap
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.IO qualified as TIO
import System.Directory (doesFileExist, renameFile)
import System.FilePath (takeBaseName, takeDirectory)
import System.IO (hClose, openBinaryTempFile)
import System.Posix.Files (setFileMode)
import System.Posix.IO
  ( OpenFileFlags (creat, exclusive), OpenMode (WriteOnly), defaultFileFlags
  , fdToHandle, openFd )
import Validation (Validation (..))

import Toml ((.=))
import Toml qualified

import Seal.Config.Security
  ( CredentialFileConfig (..), WriteMode (DropCredentials), credentialCodec
  , fixNode, loadSecurityConfig, raiseMode, readLegacyCredentials, restoreMode
  , saveSecurityConfig, securityWriteLock )

data CredentialsFile = CredentialsFile
  { crdVersion     :: !Int
  , crdCredentials :: !(Map Text CredentialFileConfig)
  } deriving stock (Eq, Show)

credentialsCodec :: Toml.TomlCodec CredentialsFile
credentialsCodec = CredentialsFile
  <$> Toml.int "version" .= crdVersion
  <*> Toml.tableMap Toml._KeyText (Toml.table credentialCodec) "credentials"
        .= crdCredentials

normalizeCredentialsTable :: Toml.TOML -> Toml.TOML
normalizeCredentialsTable toml =
  toml { Toml.tomlTables =
           HashMap.adjust (fixNode "credentials") "credentials" (Toml.tomlTables toml) }

encodeCredentials :: CredentialsFile -> Text
encodeCredentials = Toml.encode credentialsCodec

decodeCredentials :: Text -> Either Text CredentialsFile
decodeCredentials raw = case Toml.parse raw of
  Left err -> Left (Toml.unTomlParseError err)
  Right toml -> case Toml.runTomlCodec credentialsCodec
                       (normalizeCredentialsTable toml) of
    Success file -> Right file
    Failure errs -> Left (Toml.prettyTomlDecodeErrors errs)

loadCredentials :: FilePath -> IO (Either Text (Maybe CredentialsFile))
loadCredentials path = do
  exists <- doesFileExist path
  if not exists
    then pure (Right Nothing)
    else do
      raw <- TIO.readFile path
      pure (Just <$> decodeCredentials raw)

saveCredentials :: FilePath -> CredentialsFile -> IO ()
saveCredentials path file = do
  let dir = takeDirectory path
  (tmp, h) <- openBinaryTempFile dir (takeBaseName path <> ".tmp")
  BS.hPut h (TE.encodeUtf8 (encodeCredentials file))
  hClose h
  setFileMode tmp 0o600
  renameFile tmp path

credentialsVersion :: Int
credentialsVersion = 1

createCredentialsFile :: FilePath -> Map Text CredentialFileConfig -> IO (Either Text ())
createCredentialsFile path creds =
  withMVar securityWriteLock $ \_ -> createCredentialsFileUnlocked path creds

createCredentialsFileUnlocked :: FilePath -> Map Text CredentialFileConfig -> IO (Either Text ())
createCredentialsFileUnlocked path creds
  | Map.null creds = pure (Left emptyStoreRefusal)
  | otherwise = do
      exists <- doesFileExist path
      if exists
        then pure (Left (existsRefusal path))
        else do
          opened <- try (openFd path WriteOnly defaultFileFlags
                           { creat = Just 0o600, exclusive = True })
          case opened of
            Left (err :: IOException) -> pure (Left (T.pack path
              <> ": could not create the credential store: "
              <> T.pack (displayException err)))
            Right fd -> do
              h <- fdToHandle fd
              BS.hPut h (TE.encodeUtf8
                           (encodeCredentials (CredentialsFile credentialsVersion creds)))
              hClose h
              setFileMode path 0o600
              pure (Right ())

updateCredentialsFile
  :: FilePath
  -> (Map Text CredentialFileConfig -> Either Text (Map Text CredentialFileConfig))
  -> IO (Either Text ())
updateCredentialsFile path f =
  withMVar securityWriteLock $ \_ -> updateCredentialsFileUnlocked path f

updateCredentialsFileUnlocked
  :: FilePath
  -> (Map Text CredentialFileConfig -> Either Text (Map Text CredentialFileConfig))
  -> IO (Either Text ())
updateCredentialsFileUnlocked path f = do
  loaded <- loadCredentials path
  case loaded of
    Left err          -> pure (Left err)
    Right Nothing     -> pure (Left (missingRefusal path))
    Right (Just file) -> case f (crdCredentials file) of
      Left err -> pure (Left err)
      Right creds
        | Map.null creds -> pure (Left emptyStoreRefusal)
        | otherwise -> do
            let updated = file { crdCredentials = creds }
            case decodeCredentials (encodeCredentials updated) of
              Right back | back == updated ->
                saveCredentials path updated >> pure (Right ())
              _ -> pure (Left roundTripRefusal)

emptyStoreRefusal :: Text
emptyStoreRefusal =
  "refusing to write an empty credential store: removing the last credential \
  \would lock the gateway out with no way back in"

existsRefusal :: FilePath -> Text
existsRefusal path =
  "refusing to create the credential store: " <> T.pack path <> " already exists"

missingRefusal :: FilePath -> Text
missingRefusal path =
  "refusing to update the credential store: " <> T.pack path <> " does not exist"

roundTripRefusal :: Text
roundTripRefusal =
  "refusing to write credentials.toml: the encoded document does not round-trip \
  \the new credential map"

data MigrationOutcome
  = NothingToMigrate
  | Migrated !Int
  deriving stock (Eq, Show)

migrateLegacyCredentials
  :: FilePath
  -> FilePath
  -> Bool
  -> IO (Either Text MigrationOutcome)
migrateLegacyCredentials securityPath credentialsPath force = do
  securityExists <- doesFileExist securityPath
  if not securityExists
    then pure (Right NothingToMigrate)
    else do
      raw <- TIO.readFile securityPath
      case readLegacyCredentials raw of
        Left err -> pure (Left ("could not read the pre-split credential tables: " <> err))
        Right legacy
          | Map.null legacy -> pure (Right NothingToMigrate)
          | otherwise -> do
              storeExists <- doesFileExist credentialsPath
              if storeExists && not force
                then pure (Left (storeExistsRefusal credentialsPath))
                else do
                  written <-
                    if storeExists
                      then pure (Right ())
                      else createCredentialsFile credentialsPath (Map.map markLegacy legacy)
                  case written of
                    Left err -> pure (Left err)
                    Right () -> dropTables raw >> pure (Right (Migrated (Map.size legacy)))
  where
    markLegacy cfg = cfg { cfcAddedVia = Just "legacy" }

    dropTables _raw = do
      loaded <- loadSecurityConfig securityPath
      case loaded of
        Left err -> pure (Left err)
        Right cfg -> do
          saveSecurityConfig securityPath cfg DropCredentials

storeExistsRefusal :: FilePath -> Text
storeExistsRefusal path =
  "refusing to migrate: " <> T.pack path <> " already exists.\n"
    <> "  It is the only copy of credentials the gateway can sign in with, so it is\n"
    <> "  never overwritten. Re-run with --force to drop the stale tables in\n"
    <> "  security.toml and keep the existing store."

enrollCredential
  :: FilePath
  -> FilePath
  -> Map Text CredentialFileConfig
  -> IO (Either Text ())
enrollCredential securityPath credentialsPath creds =
  withMVar securityWriteLock $ \_ -> do
    raised <- raiseMode securityPath
    case raised of
      Left err -> pure (Left err)
      Right witness -> do
        written <- writeStoreUnlocked credentialsPath creds
        case written of
          Right () -> pure (Right ())
          Left err -> do
            _ <- restoreMode securityPath witness
            pure (Left err)

writeStoreUnlocked :: FilePath -> Map Text CredentialFileConfig -> IO (Either Text ())
writeStoreUnlocked path creds = do
  exists <- doesFileExist path
  if exists
    then updateCredentialsFileUnlocked path (Right . Map.union creds)
    else createCredentialsFileUnlocked path creds
