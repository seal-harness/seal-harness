{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TemplateHaskell #-}
module Seal.Config.Templates
  ( configTomlTemplate
  , securityTomlTemplate
  , machinesTomlTemplate
  , ensureConfigTemplates
  ) where

import Control.Exception (IOException, bracketOnError, displayException, try)
import Control.Monad (void)
import Data.ByteString qualified as BS
import Data.Either (lefts, rights)
import Data.Maybe (catMaybes)
import Data.FileEmbed (embedFile)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.IO qualified as TIO
import Language.Haskell.TH.Syntax (qAddDependentFile)
import System.Directory (createDirectoryIfMissing, doesFileExist, removeFile)
import System.FilePath (takeDirectory)
import System.IO (hClose)
import System.IO.Error (isAlreadyExistsError)
import System.Posix.Files (createLink, setFileMode)

import Seal.Config.Migrate (configHasLegacySecurityFields)
import Seal.Config.Paths
  ( SealPaths, configFilePath, machinesFilePath, securityFilePath )
import Seal.Config.Security (openUniqueTemp)

configTomlTemplate :: Text
configTomlTemplate = TE.decodeUtf8 $(do
  qAddDependentFile "config/templates/config.toml"
  embedFile "config/templates/config.toml")

securityTomlTemplate :: Text

machinesTomlTemplate :: Text
machinesTomlTemplate = TE.decodeUtf8 $(do
  qAddDependentFile "config/templates/machines.toml"
  embedFile "config/templates/machines.toml")
securityTomlTemplate = TE.decodeUtf8 $(do
  qAddDependentFile "config/templates/security.toml"
  embedFile "config/templates/security.toml")

data FileSensitivity = SecretFile | PlainFile
  deriving stock (Eq, Show)

-- | Write whichever of the two templates is missing.
--
-- Returns the files it created and the problems it hit. A failure is per-file:
-- an unwritable @config.toml@ does not stop @security.toml@ from being written,
-- and neither failure is thrown at the caller — a missing template must never
-- stop the harness from booting.
ensureConfigTemplates :: SealPaths -> IO ([FilePath], [Text])
ensureConfigTemplates paths = do
  cfgOutcome <- seedFile (configFilePath paths) configTomlTemplate PlainFile
  secOutcome <- seedSecurity paths
  machOutcome <- seedFile (machinesFilePath paths) machinesTomlTemplate SecretFile
  let created = catMaybes (rights [cfgOutcome, secOutcome, machOutcome])
      problems = lefts [cfgOutcome, secOutcome, machOutcome]
  pure (created, problems)

seedSecurity :: SealPaths -> IO (Either Text (Maybe FilePath))
seedSecurity paths = do
  carries <- configCarriesLegacyFields (configFilePath paths)
  case carries of
    Left err -> pure (Left err)
    Right True  -> pure (Right Nothing)
    Right False -> seedFile (securityFilePath paths) securityTomlTemplate SecretFile

configCarriesLegacyFields :: FilePath -> IO (Either Text Bool)
configCarriesLegacyFields path = do
  exists <- doesFileExist path
  if not exists
    then pure (Right False)
    else do
      read' <- try (TIO.readFile path) :: IO (Either IOException Text)
      pure $ case read' of
        Left err       -> Left (describeReadError path err)
        Right contents -> Right (configHasLegacySecurityFields contents)

seedFile :: FilePath -> Text -> FileSensitivity -> IO (Either Text (Maybe FilePath))
seedFile path contents sensitivity = do
  outcome <- try go :: IO (Either IOException (Maybe FilePath))
  pure $ case outcome of
    Left err      -> Left (describeWriteError path err)
    Right created -> Right created
  where
    go :: IO (Maybe FilePath)
    go = do
      exists <- doesFileExist path
      if exists
        then pure Nothing
        else do
          createDirectoryIfMissing True (takeDirectory path)
          bracketOnError (openUniqueTemp path) cleanup $ \(tmp, h) -> do
            BS.hPutStr h (TE.encodeUtf8 contents)
            hClose h
            case sensitivity of
              SecretFile -> setFileMode tmp 0o600
              PlainFile  -> pure ()
            installed <- try (createLink tmp path) :: IO (Either IOException ())
            ignoreIO (removeFile tmp)
            case installed of
              Right () -> pure (Just path)
              Left err
                | isAlreadyExistsError err -> pure Nothing
                | otherwise               -> ioError err

    cleanup (tmp, h) = do
      ignoreIO (hClose h)
      ignoreIO (removeFile tmp)

    ignoreIO action = void (try action :: IO (Either IOException ()))

describeWriteError :: FilePath -> IOException -> Text
describeWriteError path err =
  "could not write " <> T.pack path <> ": " <> T.pack (displayException err)

describeReadError :: FilePath -> IOException -> Text
describeReadError path err =
  "could not read " <> T.pack path <> ": " <> T.pack (displayException err)
