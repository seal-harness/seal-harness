{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TupleSections #-}
{-# OPTIONS_GHC -Wno-partial-fields #-}
module Seal.Vault.Provision
  ( VaultSpec (..)
  , ProvisionError (..)
  , ProvisionOutcome (..)
  , RecoveryKey (..)
  , SetupKeygen (..)
  , SetupEncryptor (..)
  , ProvisionDeps (..)
  , parseVaultSpec
  , provisionVault
  , provisionExistingKey
  , startOverVault
  , withSetupLock
  , renderProvisionError
  , defaultProvisionDeps
  ) where

import Control.Exception (IOException, SomeException, finally, try)
import Control.Monad (void)
import Data.Aeson (Value, withObject, (.:), (.:?))
import Data.Aeson.Types (Parser, parseMaybe, (.!=))
import Data.ByteString (ByteString)
import Data.IORef (IORef, writeIORef)
import Data.Maybe (fromMaybe)
import Control.Concurrent.MVar (withMVar)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.IO qualified as TIO
import Data.Time.Clock.POSIX (POSIXTime, getPOSIXTime, posixSecondsToUTCTime)
import Data.Time.Format (defaultTimeLocale, formatTime)
import System.Directory
  ( createDirectoryIfMissing, doesFileExist, doesPathExist, findExecutable
  , removeFile, renameFile )
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.IO (hClose, readFile')
import System.Posix.Files (getFileStatus, modificationTimeHiRes, setFileMode)
import System.Posix.IO
  ( OpenFileFlags (exclusive, creat), OpenMode (WriteOnly), closeFd
  , defaultFileFlags, fdToHandle, openFd )
import System.Posix.Process (getProcessID)
import System.Posix.Signals (nullSignal, signalProcess)
import System.Timeout (timeout)
import Text.Read (readMaybe)

import Seal.Config.Paths
  ( SealPaths (spKeys), securityFilePath, vaultFilePath )
import Seal.Config.Security
  ( SecurityConfig (..), VaultKeyFields (..), loadSecurityConfig
  , updateVaultKeySection )
import Seal.Security.Path
  ( ensureKeysRoot, getSafeKeyPath, mkSafeKeyPath )
import Seal.Gateway.MachineKeys
  ( machineKeysLock, recoverPendingMachineKeyPromotions, sweepPendingMachineKeys )
import Seal.Security.Vault
  ( UnlockMode (UnlockOnDemand), VaultConfig (..)
  , VaultHandle (..), openVault )
import Seal.Security.Vault.Age
  ( AgeIdentity (..), AgeRecipient (..), VaultEncryptor (..), VaultError (..)
  , mkAgeEncryptor, mkAgeRecipient )
import Seal.Vault.Backend
  ( KeySetupFailure (..), ResolvedKey (..), parsePluginRecipient
  , readProcessNoInput, setupLocalAgeKey
  , setupUserSuppliedFrom, setupYubiKeyCore )
import Seal.Vault.IdentityPath
  ( VaultIdentityPath, mkVaultIdentityPath, vaultIdentityPathText )

data VaultSpec
  = VaultSpecLocal
  | VaultSpecYubiKey { vsTouch :: Bool, vsPin :: Bool }
  | VaultSpecUser { vsRecipient :: AgeRecipient, vsIdentity :: VaultIdentityPath }
  | VaultSpecResume
  deriving stock (Eq, Show)

data RecoveryKey
  = RecoveryKeyPath VaultIdentityPath
  | RecoveryKeyText Text
  deriving stock (Eq, Show)

data ProvisionError
  = ProvisionAlreadyExists
  | ProvisionInProgress
  | ProvisionKeygenMissing Text
  | ProvisionNeedsTty Text
  | ProvisionInvalidInput Text
  | ProvisionRoundTripFailed Text
  | ProvisionKeygenFailed Text
  | ProvisionVaultInitFailed
  | ProvisionVaultUnreadable
  | ProvisionKeyMismatch
  | ProvisionConfigWriteFailed Text
  deriving stock (Eq, Show)

data ProvisionOutcome = ProvisionOutcome
  { poRecipient :: Text
  , poKeyType   :: Text
  } deriving stock (Eq, Show)

data SetupKeygen = SetupKeygen
  { skLocal :: IO (Either ProvisionError ResolvedKey)
  , skYubi  :: Text -> Bool -> Bool -> IO (Either ProvisionError ResolvedKey)
  , skUser  :: AgeRecipient -> VaultIdentityPath -> Either Text ResolvedKey
  }

data SetupEncryptor = SetupEncryptor
  { seMk     :: AgeRecipient -> AgeIdentity -> IO (Either VaultError VaultEncryptor)
  , seVerify :: VaultEncryptor -> IO (Either Text ())
  }

data ProvisionDeps = ProvisionDeps
  { pdKeygen      :: SetupKeygen
  , pdEncryptor   :: SetupEncryptor
  , pdWriteConfig :: (SecurityConfig -> Either ProvisionError VaultKeyFields)
                  -> IO (Either Text (Either ProvisionError VaultKeyFields))
  , pdLockPath    :: FilePath
  , pdSaveIdentityText :: Text -> IO (Either Text FilePath)
  , pdRecipientFromIdentity :: FilePath -> IO (Either Text Text)
  , pdMoveAside :: FilePath -> IO (Either Text FilePath)
  }

parseVaultSpec :: Value -> IO (Either ProvisionError VaultSpec)
parseVaultSpec v =
  case parseMaybe parseBackend v of
    Nothing -> pure (Left (ProvisionInvalidInput "request body must name a backend"))
    Just PBBackendLocal  -> pure (Right VaultSpecLocal)
    Just PBBackendResume -> pure (Right VaultSpecResume)
    Just (PBBackendYubi touch pin) -> pure (Right (VaultSpecYubiKey touch pin))
    Just (PBBackendUser rawRecipient rawIdentity) ->
      case mkAgeRecipient rawRecipient of
        Left err -> pure (Left (ProvisionInvalidInput ("recipient: " <> err)))
        Right recipient -> do
          identity <- mkVaultIdentityPath (T.unpack rawIdentity)
          pure $ case identity of
            Left err -> Left (ProvisionInvalidInput ("identity_path: " <> err))
            Right path -> Right (VaultSpecUser recipient path)

-- | The pure half of 'parseVaultSpec', kept separate so the 'IO' smart
-- constructors do not have to live inside a 'Parser'.
data ParsedBackend
  = PBBackendLocal
  | PBBackendResume
  | PBBackendYubi Bool Bool
  | PBBackendUser Text Text

parseBackend :: Value -> Parser ParsedBackend
parseBackend = withObject "vault setup request" $ \o -> do
  backend <- o .: "backend"
  case T.toLower backend of
    "local"   -> pure PBBackendLocal
    "resume"  -> pure PBBackendResume
    "yubikey" -> PBBackendYubi
      <$> o .:? "touch" .!= True
      <*> o .:? "pin" .!= True
    "user"    -> PBBackendUser <$> o .: "recipient" <*> o .: "identity_path"
    other     -> fail ("unknown backend: " <> T.unpack other)

provisionVault
  :: SealPaths
  -> IORef (Maybe VaultHandle)
  -> ProvisionDeps
  -> VaultSpec
  -> IO (Either ProvisionError ProvisionOutcome)
provisionVault paths handleRef deps spec = do
  loaded <- loadSecurityConfig (securityFilePath paths)
  case loaded of
    Left err -> pure (Left (ProvisionConfigWriteFailed err))
    Right cfg -> do
      checked <- precheck paths spec cfg
      case checked of
        Left err -> pure (Left err)
        Right () -> withSetupLock (pdLockPath deps) $ do
          keyResult <- obtainKey deps cfg spec
          case keyResult of
            Left err -> pure (Left err)
            Right key -> buildVerifyWriteInit key
  where
    buildVerifyWriteInit key = do
      built <- seMk (pdEncryptor deps)
        (AgeRecipient (rkRecipient key))
        (AgeIdentity (rkIdentity key))
      case built of
        Left verr -> pure (Left (ProvisionKeygenFailed (vaultErrorText verr)))
        Right encryptor -> do
          verified <- roundTrip (pdEncryptor deps) encryptor
          case verified of
            Left err -> pure (Left err)
            Right () -> do
              written <- recordKey deps spec key
              case written of
                Left err -> pure (Left err)
                Right () -> initAndPublish paths handleRef key encryptor

provisionExistingKey
  :: SealPaths
  -> IORef (Maybe VaultHandle)
  -> ProvisionDeps
  -> RecoveryKey
  -> IO (Either ProvisionError ProvisionOutcome)
provisionExistingKey paths handleRef deps keyInput = do
  loaded <- loadSecurityConfig (securityFilePath paths)
  case loaded of
    Left err -> pure (Left (ProvisionConfigWriteFailed err))
    Right cfg -> withSetupLock (pdLockPath deps) $ do
      let vaultPath = vaultPathFor paths cfg
      vaultExists <- doesFileExist vaultPath
      alreadyWorks <- if vaultExists then currentKeyOpens deps cfg vaultPath else pure False
      if alreadyWorks
        then pure (Left ProvisionAlreadyExists)
        else do
          identityResult <- case keyInput of
            RecoveryKeyPath path -> pure (Right (vaultIdentityPathText path))
            RecoveryKeyText text -> pdSaveIdentityText deps text
          case identityResult of
            Left err -> pure (Left (ProvisionInvalidInput ("identity_text: " <> err)))
            Right identityPath -> do
              recipientResult <- pdRecipientFromIdentity deps identityPath
              case recipientResult of
                Left err -> pure (Left (ProvisionInvalidInput ("identity_path: " <> err)))
                Right rawRecipient -> case mkAgeRecipient rawRecipient of
                  Left err -> pure (Left (ProvisionInvalidInput ("recipient: " <> err)))
                  Right recipient -> do
                    built <- seMk (pdEncryptor deps) recipient
                      (AgeIdentity (T.pack identityPath))
                    case built of
                      Left verr -> pure (Left (ProvisionKeygenFailed (vaultErrorText verr)))
                      Right encryptor
                        | vaultExists -> do
                            h <- openVault
                              (VaultConfig vaultPath (keyTypeFor recipient) UnlockOnDemand)
                              encryptor
                            listed <- try @SomeException (vhList h)
                            case listed of
                              Right (Right _) -> do
                                replaced <- replaceKeyFields deps
                                  (resolvedKey identityPath recipient)
                                case replaced of
                                  Left err -> pure (Left err)
                                  Right () -> do
                                    writeIORef handleRef (Just h)
                                    withMVar machineKeysLock $ \_ -> do
                                      recoverPendingMachineKeyPromotions paths (Just h)
                                      sweepPendingMachineKeys paths (Just h)
                                    pure (Right
                                      (ProvisionOutcome (recipientText recipient)
                                        (keyTypeFor recipient)))
                              _ -> pure (Left ProvisionKeyMismatch)
                        | otherwise -> do
                            verified <- roundTrip (pdEncryptor deps) encryptor
                            case verified of
                              Left err -> pure (Left err)
                              Right () -> do
                                let resolved = resolvedKey identityPath recipient
                                replaced <- replaceKeyFields deps resolved
                                case replaced of
                                  Left err -> pure (Left err)
                                  Right () ->
                                    initAndPublish paths handleRef resolved encryptor

resolvedKey :: FilePath -> AgeRecipient -> ResolvedKey
resolvedKey identityPath recipient =
  ResolvedKey (recipientText recipient) (T.pack identityPath) (keyTypeFor recipient)

recipientText :: AgeRecipient -> Text
recipientText (AgeRecipient recipient) = recipient

startOverVault
  :: SealPaths
  -> IORef (Maybe VaultHandle)
  -> ProvisionDeps
  -> VaultSpec
  -> IO (Either ProvisionError (ProvisionOutcome, Maybe FilePath))
startOverVault paths handleRef deps spec = do
  loaded <- loadSecurityConfig (securityFilePath paths)
  case loaded of
    Left err -> pure (Left (ProvisionConfigWriteFailed err))
    Right cfg -> withSetupLock (pdLockPath deps) $ do
      let vaultPath = vaultPathFor paths cfg
      vaultExists <- doesFileExist vaultPath
      alreadyWorks <- if vaultExists then currentKeyOpens deps cfg vaultPath else pure False
      if alreadyWorks
        then pure (Left ProvisionAlreadyExists)
        else do
          asideResult <- if vaultExists
            then fmap (fmap Just) (pdMoveAside deps vaultPath)
            else pure (Right Nothing)
          case asideResult of
            Left err -> pure (Left (ProvisionConfigWriteFailed err))
            Right aside -> do
              keyResult <- case spec of
                VaultSpecResume ->
                  pure (Left (ProvisionInvalidInput "start over needs a new key"))
                _ -> obtainKey deps cfg spec
              case keyResult of
                Left err -> pure (Left err)
                Right key -> do
                  built <- seMk (pdEncryptor deps)
                    (AgeRecipient (rkRecipient key))
                    (AgeIdentity (rkIdentity key))
                  case built of
                    Left verr -> pure (Left (ProvisionKeygenFailed (vaultErrorText verr)))
                    Right encryptor -> do
                      verified <- roundTrip (pdEncryptor deps) encryptor
                      case verified of
                        Left err -> pure (Left err)
                        Right () -> do
                          replaced <- replaceKeyFields deps key
                          case replaced of
                            Left err -> pure (Left err)
                            Right () -> do
                              outcome <- initAndPublish paths handleRef key encryptor
                              pure (fmap (, aside) outcome)

replaceKeyFields :: ProvisionDeps -> ResolvedKey -> IO (Either ProvisionError ())
replaceKeyFields deps key = do
  result <- pdWriteConfig deps $ \_ -> Right VaultKeyFields
    { vkfRecipient = rkRecipient key
    , vkfIdentity  = T.unpack (rkIdentity key)
    , vkfKeyType   = rkKeyType key
    }
  pure $ case result of
    Left err -> Left (ProvisionConfigWriteFailed err)
    Right (Left rejection) -> Left rejection
    Right (Right _) -> Right ()

currentKeyOpens :: ProvisionDeps -> SecurityConfig -> FilePath -> IO Bool
currentKeyOpens deps cfg vaultPath =
  case (scVaultRecipient cfg, scVaultIdentity cfg) of
    (Just recipient, Just identity) -> do
      resolved <- seMk (pdEncryptor deps)
        (AgeRecipient recipient) (AgeIdentity identity)
      case resolved of
        Left _ -> pure False
        Right encryptor -> do
          let vaultCfg = VaultConfig
                { vcPath = vaultPath
                , vcKeyType = fromMaybe "unknown" (scVaultKeyType cfg)
                , vcUnlock = UnlockOnDemand
                }
          h <- openVault vaultCfg encryptor
          result <- try @SomeException (vhList h)
          pure $ case result of
            Right (Right _) -> True
            _               -> False
    _ -> pure False

keyTypeFor :: AgeRecipient -> Text
keyTypeFor (AgeRecipient recipient)
  | "age1yubikey1" `T.isPrefixOf` recipient = "yubikey"
  | otherwise = "user"

recipientFromIdentityFile :: FilePath -> IO (Either Text Text)
recipientFromIdentityFile path = do
  contents <- try @IOException (readFile' path)
  case contents of
    Left err -> pure (Left ("identity file is not readable: " <> T.pack (show err)))
    Right text -> case commentRecipient text of
      Just recipient -> pure (Right recipient)
      Nothing -> ageKeygenRecipient path
  where
    commentRecipient text =
      case [ T.strip (T.drop (T.length "# public key:") line)
           | line <- T.lines (T.pack text)
           , "# public key:" `T.isPrefixOf` T.strip line ] of
        (recipient:_) -> Just recipient
        [] -> parsePluginRecipient (T.pack text)

ageKeygenRecipient :: FilePath -> IO (Either Text Text)
ageKeygenRecipient path = do
  found <- findExecutable "age-keygen"
  case found of
    Nothing -> pure (Left "age-keygen is not installed, so the recipient cannot be read")
    Just _ -> do
      (exitCode, stdout, _) <- readProcessNoInput "age-keygen" ["-y", path]
      let recipient = T.strip (TE.decodeUtf8Lenient stdout)
      pure $ if exitCode == ExitSuccess && not (T.null recipient)
        then Right recipient
        else Left "age-keygen could not read this identity file"

saveIdentityTextUnderKeys :: SealPaths -> Text -> IO (Either Text FilePath)
saveIdentityTextUnderKeys paths raw
  | T.null (T.strip raw) = pure (Left "the pasted key is empty")
  | otherwise = do
      keysRoot <- ensureKeysRoot (spKeys paths)
      rel <- freshRecoveredName (spKeys paths)
      pathResult <- mkSafeKeyPath keysRoot rel
      case pathResult of
        Left err -> pure (Left (T.pack (show err)))
        Right safePath -> do
          let path = getSafeKeyPath safePath
          written <- try @IOException $ do
            fd <- openFd path WriteOnly defaultFileFlags
              { exclusive = True, creat = Just 0o600 }
            h <- fdToHandle fd
            TIO.hPutStr h (T.stripEnd raw <> "\n")
            hClose h
            setFileMode path 0o600
          pure $ case written of
            Left err -> Left ("could not save the pasted key: " <> T.pack (show err))
            Right () -> Right path
  where
    freshRecoveredName keysDir = go (0 :: Int)
      where
        go n = do
          let rel = "recovered" <> (if n == 0 then "" else "-" <> show n) <> ".identity"
          taken <- doesPathExist (keysDir </> rel)
          if taken then go (n + 1) else pure rel

moveVaultAside :: FilePath -> IO (Either Text FilePath)
moveVaultAside path = do
  now <- getPOSIXTime
  let stamp = formatTime defaultTimeLocale "%Y%m%d-%H%M%S"
        (posixSecondsToUTCTime now)
      base = path <> ".aside-" <> stamp
  target <- freeName base (0 :: Int)
  renamed <- try @IOException (renameFile path target)
  pure $ case renamed of
    Left err -> Left ("could not move the vault aside: " <> T.pack (show err))
    Right () -> Right target
  where
    freeName base n = do
      let candidate = if n == 0 then base else base <> "-" <> show n
      taken <- doesPathExist candidate
      if taken then freeName base (n + 1) else pure candidate

recordKey
  :: ProvisionDeps -> VaultSpec -> ResolvedKey
  -> IO (Either ProvisionError ())
recordKey deps spec key = case spec of
  VaultSpecResume -> pure (Right ())
  _ -> do
    result <- pdWriteConfig deps $ \current ->
      case scVaultRecipient current of
        Just _  -> Left ProvisionAlreadyExists
        Nothing -> Right VaultKeyFields
          { vkfRecipient = rkRecipient key
          , vkfIdentity  = T.unpack (rkIdentity key)
          , vkfKeyType   = rkKeyType key
          }
    pure $ case result of
      Left err -> Left (ProvisionConfigWriteFailed err)
      Right (Left rejection) -> Left rejection
      Right (Right _) -> Right ()

initAndPublish
  :: SealPaths
  -> IORef (Maybe VaultHandle)
  -> ResolvedKey
  -> VaultEncryptor
  -> IO (Either ProvisionError ProvisionOutcome)
initAndPublish paths handleRef key encryptor = do
  loaded <- loadSecurityConfig (securityFilePath paths)
  let configuredPath = either (const Nothing) scVaultPath loaded
      vaultPath = maybe (vaultFilePath paths) T.unpack configuredPath
      vaultCfg = VaultConfig
        { vcPath    = vaultPath
        , vcKeyType = rkKeyType key
        , vcUnlock  = UnlockOnDemand
        }
  h <- openVault vaultCfg encryptor
  initialized <- vhInit h
  case initialized of
    Left _ -> pure (Left ProvisionVaultInitFailed)
    Right () -> do
      readable <- vhList h
      case readable of
        Left _ -> pure (Left ProvisionVaultUnreadable)
        Right _ -> do
          writeIORef handleRef (Just h)
          withMVar machineKeysLock $ \_ -> do
            recoverPendingMachineKeyPromotions paths (Just h)
            sweepPendingMachineKeys paths (Just h)
          pure (Right (ProvisionOutcome (rkRecipient key) (rkKeyType key)))

precheck :: SealPaths -> VaultSpec -> SecurityConfig -> IO (Either ProvisionError ())
precheck paths spec cfg = case spec of
  VaultSpecResume -> case (scVaultRecipient cfg, scVaultIdentity cfg) of
    (Just _, Just _) -> noVaultFile
    _ -> pure (Left (ProvisionInvalidInput
           "resume requires a recorded vault key; there is nothing to resume"))
  _ -> case scVaultRecipient cfg of
    Just _  -> pure (Left ProvisionAlreadyExists)
    Nothing -> noVaultFile
  where
    noVaultFile = do
      exists <- doesFileExist (vaultPathFor paths cfg)
      pure (if exists then Left ProvisionAlreadyExists else Right ())

vaultPathFor :: SealPaths -> SecurityConfig -> FilePath
vaultPathFor paths cfg = maybe (vaultFilePath paths) T.unpack (scVaultPath cfg)

obtainKey
  :: ProvisionDeps -> SecurityConfig -> VaultSpec
  -> IO (Either ProvisionError ResolvedKey)
obtainKey deps cfg spec = case spec of
  VaultSpecLocal -> skLocal (pdKeygen deps)
  VaultSpecYubiKey touch pin -> skYubi (pdKeygen deps) "default" touch pin
  VaultSpecUser recipient identity ->
    pure (either (Left . ProvisionInvalidInput) Right
            (skUser (pdKeygen deps) recipient identity))
  VaultSpecResume -> case (scVaultRecipient cfg, scVaultIdentity cfg) of
    (Just recipient, Just identity) ->
      pure (Right (ResolvedKey recipient identity
                     (fromMaybe "unknown" (scVaultKeyType cfg))))
    _ -> pure (Left (ProvisionInvalidInput "no recorded vault key to resume"))

roundTrip :: SetupEncryptor -> VaultEncryptor -> IO (Either ProvisionError ())
roundTrip encryptorDeps encryptor = do
  outcome <- timeout roundTripTimeoutMicros (seVerify encryptorDeps encryptor)
  pure $ case outcome of
    Nothing -> Left (ProvisionRoundTripFailed "round-trip verify timed out")
    Just (Left err) -> Left (ProvisionRoundTripFailed err)
    Just (Right ()) -> Right ()

roundTripTimeoutMicros :: Int
roundTripTimeoutMicros = 60 * 1000 * 1000

withSetupLock
  :: FilePath
  -> IO (Either ProvisionError a)
  -> IO (Either ProvisionError a)
withSetupLock lockPath action = do
  acquired <- acquireSetupLock lockPath
  if acquired
    then action `finally` removeIfExists lockPath
    else pure (Left ProvisionInProgress)

-- | @O_CREAT|O_EXCL@ with mode 0600. A concurrent gateway gets @EEXIST@ from
-- the kernel — there is no check-then-create window. The lock records the
-- holder's process id. A lock older than 'staleLockSeconds' is assumed to be
-- debris from a crashed process and is reclaimed once — unless its holder is
-- still running: a setup waiting on a key touch or PIN (up to a minute) can
-- hold the lock past the stale window, and a second setup must not start
-- beside it.
acquireSetupLock :: FilePath -> IO Bool
acquireSetupLock lockPath = do
  createDirectoryIfMissing True (takeDirectory lockPath)
  created <- tryCreate
  if created
    then pure True
    else do
      stale <- isStale
      if stale
        then removeIfExists lockPath >> tryCreate
        else pure False
  where
    tryCreate = do
      result <- try @IOException
        (openFd lockPath WriteOnly defaultFileFlags { exclusive = True, creat = Just 0o600 })
      case result of
        Left _   -> pure False
        Right fd -> do
          closeFd fd
          pid <- getProcessID
          void (try @IOException (writeFile lockPath (show pid)))
          pure True

    isStale = do
      result <- try @IOException (getFileStatus lockPath)
      case result of
        Left _   -> pure True
        Right st -> do
          alive <- holderAlive
          now <- getPOSIXTime
          pure (not alive && now - modificationTimeHiRes st > staleLockSeconds)

    holderAlive = do
      contents <- try @IOException (readFile' lockPath)
      case contents of
        Right txt | Just pid <- readMaybe txt ->
          either (const False) (const True)
            <$> try @IOException (signalProcess nullSignal (fromInteger pid))
        _ -> pure False

staleLockSeconds :: POSIXTime
staleLockSeconds = 30

removeIfExists :: FilePath -> IO ()
removeIfExists path = void (try @IOException (removeFile path))

renderProvisionError :: ProvisionError -> (Text, Maybe Text)
renderProvisionError = \case
  ProvisionAlreadyExists ->
    ( "a vault key is already recorded; nothing was changed"
    , Just "use the \"resume\" backend to finish an interrupted setup" )
  ProvisionInProgress ->
    ( "another vault setup is already running"
    , Just "wait a few seconds and retry" )
  ProvisionKeygenMissing _ ->
    ( "a required key-generation tool is not installed"
    , Just "install age-keygen or age-plugin-yubikey, then retry" )
  ProvisionNeedsTty command ->
    ( "this vault backend needs an interactive terminal"
    , Just command )
  ProvisionInvalidInput detail
    | "recipient:" `T.isPrefixOf` detail ->
        ( "recipient: not a valid age public key"
        , Just "paste the public key that age-keygen printed" )
    | "identity_path:" `T.isPrefixOf` detail ->
        ( "identity_path: not a usable path to a key file"
        , Just "give the full path of the key file, starting with /" )
    | otherwise ->
        ( "the request is not a valid vault setup request"
        , Just "send {\"backend\":\"local\"}, \"yubikey\", \"user\" or \"resume\"" )
  ProvisionRoundTripFailed _ ->
    ( "the new key failed its encrypt/decrypt round-trip; nothing was written"
    , Just "check that the identity file belongs to the recipient, then retry" )
  ProvisionKeygenFailed _ ->
    ( "key generation failed; nothing was written"
    , Just "see the gateway log for the tool's output" )
  ProvisionVaultInitFailed ->
    ( "the vault file could not be created"
    , Just "check permissions on the seal config directory" )
  ProvisionVaultUnreadable ->
    ( "the vault file could not be opened with the new key; it was left in place"
    , Just "remove the vault file if it is a leftover from an interrupted setup" )
  ProvisionKeyMismatch ->
    ( "identity_path: that key does not open the vault on this machine; nothing was changed"
    , Just "use the key this vault was made with, or start this vault over" )
  ProvisionConfigWriteFailed _ ->
    ( "the vault key could not be recorded in security.toml"
    , Just "check permissions on the seal home directory" )

vaultErrorText :: VaultError -> Text
vaultErrorText err = case err of
  VaultBackendError msg -> msg
  VaultLocked -> "vault is locked"
  VaultNotFound -> "vault file not found"
  VaultAlreadyExists -> "vault already exists"
  VaultKeyNotFound key -> "secret not found: " <> key

defaultProvisionDeps :: SealPaths -> ProvisionDeps
defaultProvisionDeps paths = ProvisionDeps
  { pdKeygen = SetupKeygen
      { skLocal = do
          found <- findExecutable "age-keygen"
          case found of
            Nothing -> pure (Left (ProvisionKeygenMissing "age-keygen"))
            Just _  -> either (Left . ProvisionKeygenFailed) Right
                         <$> setupLocalAgeKey paths "default"
      , skYubi = \name touch pin ->
          mapKeygenFailure <$> setupYubiKeyCore paths name touch pin
      , skUser = setupUserSuppliedFrom
      }
  , pdEncryptor = SetupEncryptor
      { seMk     = mkAgeEncryptor
      , seVerify = roundTripVerify
      }
  , pdWriteConfig = updateVaultKeySection (securityFilePath paths)
  , pdLockPath    = securityFilePath paths <> ".lock"
  , pdSaveIdentityText = saveIdentityTextUnderKeys paths
  , pdRecipientFromIdentity = recipientFromIdentityFile
  , pdMoveAside = moveVaultAside
  }
  where
    mapKeygenFailure failure = case failure of
      Left (KeySetupMissing binary) -> Left (ProvisionKeygenMissing binary)
      Left (KeySetupNeedsTty command) -> Left (ProvisionNeedsTty command)
      Left (KeySetupFailed detail) -> Left (ProvisionKeygenFailed detail)
      Right key -> Right key

roundTripNonce :: ByteString
roundTripNonce = "seal-vault-round-trip"

roundTripVerify :: VaultEncryptor -> IO (Either Text ())
roundTripVerify encryptor = do
  encrypted <- veEncrypt encryptor roundTripNonce
  case encrypted of
    Left err -> pure (Left ("encrypt failed: " <> vaultErrorText err))
    Right ciphertext -> do
      decrypted <- veDecrypt encryptor ciphertext
      pure $ case decrypted of
        Left err -> Left ("decrypt failed: " <> vaultErrorText err)
        Right plain
          | plain == roundTripNonce -> Right ()
          | otherwise -> Left "decrypt returned different bytes"
