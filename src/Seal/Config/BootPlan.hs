{-# LANGUAGE OverloadedStrings #-}
module Seal.Config.BootPlan
  ( BindCoordinates (..)
  , BootInputs (..)
  , CredentialsPresence (..)
  , BootRefusal (..)
  , bootRefusalMessage
  , BootPlan (..)
  , preflight
  , bootPlan
  ) where

import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import System.Directory (doesFileExist)

import Seal.Config.Credentials
  ( CredentialsFile (..), credentialsVersion, loadCredentials )
import Seal.Config.Paths
  ( SealPaths, credentialsFilePath, securityFilePath )
import Seal.Config.Security
  ( AccessControlFileConfig (..), SecurityConfig (..), decodeSecurityConfig
  , CredentialFileConfig, hasLegacyLayout )
import Seal.Security.AccessControl
  ( CredentialAvailability (..), credentialAvailability, credentialFromFile
  , isLoopbackHost, resolveCoordinates )
import Seal.Security.EnrollmentGrant (GrantSource (..))
import Seal.Security.WebAuthn.Types (AccessMode (..), Credential, parseAccessMode)

data BindCoordinates = BindCoordinates
  { bcHost :: !Text
  , bcPort :: !Int
  } deriving stock (Eq, Show)

data BootInputs = BootInputs
  { biSecurityRaw :: !Text
  , biSection     :: !(Maybe AccessControlFileConfig)
  , biCredentials :: !CredentialsPresence
  } deriving stock (Eq, Show)

data CredentialsPresence
  = CredentialsAbsent
  | CredentialsPresent !Int !(Map Text CredentialFileConfig)
  | CredentialsInvalid Text
  deriving stock (Eq, Show)

data BootRefusal
  = BrSecurityUnparseable Text
  | BrLegacyLayout
  | BrCredentialsInvalid Text
  | BrCredentialsEmpty
  | BrCredentialsVersion !Int
  | BrModeInvalid Text
  | BrCoordinatesInvalid Text
  | BrUnsafeBind Text
  | BrPublicBindWithLoopbackOrigin
  deriving stock (Eq, Show)

bootRefusalMessage :: BootRefusal -> Text
bootRefusalMessage refusal = case refusal of
  BrSecurityUnparseable err ->
    "security.toml could not be read: " <> err
      <> "\n  Fix ~/.seal/security.toml by hand; `seal serve` will not start until it parses."
  BrLegacyLayout ->
    "security.toml still holds the pre-split [access_control.credentials] tables.\n"
      <> "  Run `seal access-control migrate-credentials` to move them to credentials.toml."
  BrCredentialsInvalid err ->
    "credentials.toml could not be read: " <> err
      <> "\n  Run `seal access-control reset --yes` (with the daemon stopped) and enroll again."
  BrCredentialsEmpty ->
    "credentials.toml exists but holds no credentials.\n"
      <> "  The store is never written empty on purpose; treat this as corruption.\n"
      <> "  Run `seal access-control reset --yes` (with the daemon stopped) and enroll again."
  BrCredentialsVersion version ->
    "credentials.toml has format version " <> tshow version
      <> ", which this build does not understand.\n"
      <> "  Upgrade seal, or restore a backup of ~/.seal/credentials.toml."
  BrModeInvalid raw ->
    "access_control.mode is \"" <> raw <> "\", which is not a valid mode.\n"
      <> "  Use \"passkey\" (the default) or \"none\"."
  BrCoordinatesInvalid err ->
    "[access_control] origin/rp_id are unusable: " <> err
      <> "\n  Set origin to an absolute URL (or unset it for a loopback bind)."
  BrUnsafeBind reason ->
    "refusing to serve passkey-protected access with an unusable origin: " <> reason
      <> "\n  Bind a loopback address, or run behind a TLS reverse proxy and set "
      <> "[access_control] origin to its https:// URL."
  BrPublicBindWithLoopbackOrigin ->
    "the gateway binds a non-loopback address but [access_control] origin is a "
      <> "loopback URL.\n"
      <> "  Browsers reaching it from another machine cannot use a localhost "
      <> "origin, and the setup window would be reachable from the network.\n"
      <> "  Set origin to the address clients actually use."

data BootPlan = BootPlan
  { bpMode      :: !AccessMode
  , bpOrigin    :: !(Maybe Text)
  , bpRpId      :: !(Maybe Text)
  , bpCreds     :: !(Map Text Credential)
  , bpMintGrant :: !(Maybe GrantSource)
  } deriving stock (Eq, Show)

preflight :: SealPaths -> IO (Either BootRefusal BootInputs)
preflight paths = do
  securityExists <- doesFileExist (securityFilePath paths)
  raw <- if securityExists then TIO.readFile (securityFilePath paths) else pure ""
  creds <- credentialsPresence paths
  pure (Right BootInputs
    { biSecurityRaw = raw
    , biSection     = either (const Nothing) scAccessControl (decodeSecurityConfig raw)
    , biCredentials = creds })

credentialsPresence :: SealPaths -> IO CredentialsPresence
credentialsPresence paths = do
  loaded <- loadCredentials (credentialsFilePath paths)
  pure $ case loaded of
    Left err               -> CredentialsInvalid err
    Right Nothing          -> CredentialsAbsent
    Right (Just file)      -> CredentialsPresent (crdVersion file) (crdCredentials file)

bootPlan :: BindCoordinates -> BootInputs -> Either BootRefusal BootPlan
bootPlan coords inputs = do
  case decodeSecurityConfig (biSecurityRaw inputs) of
    Left err -> Left (BrSecurityUnparseable err)
    Right _  -> Right ()
  if hasLegacyLayout (biSecurityRaw inputs) then Left BrLegacyLayout else Right ()
  creds <- plannedCredentials (biCredentials inputs)
  mode <- plannedMode inputs creds
  (origin, rpId) <- case resolveCoordinates (bcHost coords) (bcPort coords)
                                            (biSection inputs) mode of
    Left err -> Left (BrCoordinatesInvalid err)
    Right resolved -> Right resolved
  checkBind coords mode origin rpId
  pure BootPlan
    { bpMode      = mode
    , bpOrigin    = origin
    , bpRpId      = rpId
    , bpCreds     = creds
    , bpMintGrant = mintFor mode rpId creds
    }

-- | The credential map, or a refusal. The version is checked before anything
-- else: a future format must not be read with this build's assumptions.
plannedCredentials :: CredentialsPresence -> Either BootRefusal (Map Text Credential)
plannedCredentials presence = case presence of
  CredentialsAbsent        -> Right Map.empty
  CredentialsInvalid err   -> Left (BrCredentialsInvalid err)
  CredentialsPresent v raw
    | v /= credentialsVersion -> Left (BrCredentialsVersion v)
    | Map.null raw            -> Left BrCredentialsEmpty
    | otherwise               -> case traverse credentialFromFile (Map.toList raw) of
        Left err -> Left (BrCredentialsInvalid err)
        Right ok -> Right (Map.fromList ok)

plannedMode :: BootInputs -> Map Text Credential -> Either BootRefusal AccessMode
plannedMode inputs creds = case biSection inputs >>= acfcMode of
  Nothing
    | Map.null creds -> Right AccessUnconfigured
    | otherwise      -> Right AccessPasskey
  Just raw -> case parseAccessMode raw of
    Left err  -> Left (BrModeInvalid err)
    Right mode -> Right mode

checkBind
  :: BindCoordinates -> AccessMode -> Maybe Text -> Maybe Text
  -> Either BootRefusal ()
checkBind coords mode origin rpId
  | not loopbackBind && maybe False isLoopbackHost rpId =
      Left BrPublicBindWithLoopbackOrigin
  | mode == AccessPasskey && not loopbackBind && not originIsHttps =
      Left (BrUnsafeBind "the bind address is not loopback and the origin is not https")
  | otherwise = Right ()
  where
    loopbackBind = isLoopbackHost (bcHost coords)
    originIsHttps = maybe False ("https://" `T.isPrefixOf`) origin

mintFor :: AccessMode -> Maybe Text -> Map Text Credential -> Maybe GrantSource
mintFor mode rpId creds = case mode of
  AccessUnconfigured -> Just CliToken
  AccessOpen         -> Just CliToken
  AccessPasskey      -> case credentialAvailability rpId creds of
    Usable       -> Nothing
    NoCredentials -> Just CliToken
    UnusableOnly -> Just CliToken
tshow :: Show a => a -> Text
tshow = T.pack . show
