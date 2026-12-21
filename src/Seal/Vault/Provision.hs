{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TupleSections #-}
{-# OPTIONS_GHC -Wno-partial-fields #-}
-- | The vault provisioning core: one place that turns a backend choice into a
-- recorded key, a fresh vault file, and a live 'VaultHandle'.
--
-- == What this module is
--
-- The CLI's @\/vault setup@ and the web setup wizard's @POST \/api\/setup\/vault@
-- both end up here. It performs the eight ordered steps of design §7.4:
--
-- 1. pre-check (config parses, no key recorded, no vault file) — no lock held;
-- 2. take the @O_CREAT|O_EXCL@ setup lock next to @security.toml@ (0600, stale
--    after 30 s);
-- 3. obtain the key from the injected 'SetupKeygen' seam;
-- 4. build the encryptor and round-trip a nonce (under 'timeout': a YubiKey
--    can sit waiting for a touch or a PIN);
-- 5. record the three vault fields through the narrow CAS writer;
-- 6. @vhInit@ the vault at the configured path;
-- 7. @vhList@ it, so success is never reported for a file this key cannot read;
-- 8. publish the handle in the runtime's 'IORef'.
--
-- Every partial state the ordering can produce is benign and resumable
-- (@resume@ is the one-click recovery for "key recorded, no vault file"),
-- which is why @VaultSpecResume@ is carved out of both the CAS write and the
-- "key already recorded" refusal.
--
-- == What this module is not
--
-- It does not authenticate the caller and it does not read key material back
-- out. @~\/.seal\/@ is writable by the operator's own processes, so a same-UID
-- local process that could call this could already edit @security.toml@
-- directly; this endpoint adds no capability for that class. Cross-UID and
-- LAN peers are covered by the gateway's passkey middleware, not here. See
-- design §7.3 and the PR body's residual-threat paragraph.
--
-- == Leakage rule
--
-- 'renderProvisionError' is the only rendering of a 'ProvisionError' that may
-- reach a response body, and it never echoes the constructor's detail text:
-- the detail can contain an identity path, a vault path, or @age@'s stderr.
-- The one permitted path-bearing field is the 'ProvisionNeedsTty' hint, which
-- is a runnable command built by 'defaultProvisionDeps' from the tilde form of
-- the keys directory (design §7.2 permits an absolute form for mutation errors
-- when @SEAL_HOME@ is non-default).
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

-- ---------------------------------------------------------------------------
-- Types
-- ---------------------------------------------------------------------------

-- | What the caller asked for. Mirrors the wire shapes in design §9.2.
data VaultSpec
  = VaultSpecLocal
  | VaultSpecYubiKey { vsTouch :: Bool, vsPin :: Bool }
  | VaultSpecUser { vsRecipient :: AgeRecipient, vsIdentity :: VaultIdentityPath }
  | VaultSpecResume
  deriving stock (Eq, Show)

-- | A key the operator already has, supplied for recovery. A path is validated
-- by 'mkVaultIdentityPath'; text is saved under the keys directory (0600) by
-- the injected seam before it is used.
data RecoveryKey
  = RecoveryKeyPath VaultIdentityPath
  | RecoveryKeyText Text
  deriving stock (Eq, Show)

-- | Everything that can go wrong, as a value. The handler maps these to HTTP
-- statuses (design §9.2); nothing here carries a response-ready message — that
-- is 'renderProvisionError'\'s job.
data ProvisionError
  = ProvisionAlreadyExists
  | ProvisionInProgress
  | ProvisionKeygenMissing Text
    -- ^ @age-keygen@ \/ @age-plugin-yubikey@ is not on PATH.
  | ProvisionNeedsTty Text
    -- ^ The plugin needs a terminal; carries the runnable command.
  | ProvisionInvalidInput Text
  | ProvisionRoundTripFailed Text
    -- ^ Detail is for the log. The rendered reason is fixed.
  | ProvisionKeygenFailed Text
  | ProvisionVaultInitFailed
  | ProvisionVaultUnreadable
  | ProvisionKeyMismatch
    -- ^ A supplied key is valid but does not open the vault on this machine.
  | ProvisionConfigWriteFailed Text
  deriving stock (Eq, Show)

-- | What the caller gets to see: the public recipient and the display label.
-- Never the identity path, never the vault path, never any key material.
data ProvisionOutcome = ProvisionOutcome
  { poRecipient :: Text
  , poKeyType   :: Text
  } deriving stock (Eq, Show)

-- | How a key is obtained. Injected so the core is testable without
-- @age-keygen@ or a YubiKey on the machine.
data SetupKeygen = SetupKeygen
  { skLocal :: IO (Either ProvisionError ResolvedKey)
  , skYubi  :: Text -> Bool -> Bool -> IO (Either ProvisionError ResolvedKey)
    -- ^ name, touch, pin. The name is always the server-side literal
    -- @\"default\"@ (never request-derived).
  , skUser  :: AgeRecipient -> VaultIdentityPath -> Either Text ResolvedKey
  }

-- | How the encryptor is built and verified.
data SetupEncryptor = SetupEncryptor
  { seMk     :: AgeRecipient -> AgeIdentity -> IO (Either VaultError VaultEncryptor)
  , seVerify :: VaultEncryptor -> IO (Either Text ())
    -- ^ Encrypt/decrypt a nonce. This is the only real check of a recipient's
    -- bech32 checksum (a wrong-but-well-formed key fails here).
  }

data ProvisionDeps = ProvisionDeps
  { pdKeygen      :: SetupKeygen
  , pdEncryptor   :: SetupEncryptor
  , pdWriteConfig :: (SecurityConfig -> Either ProvisionError VaultKeyFields)
                  -> IO (Either Text (Either ProvisionError VaultKeyFields))
    -- ^ The narrow CAS writer. Its callback sees the current config inside the
    -- write lock, so "no key appeared between the pre-check and now" is a real
    -- compare-and-swap, not a read-then-write race.
  , pdLockPath    :: FilePath
  , pdSaveIdentityText :: Text -> IO (Either Text FilePath)
    -- ^ Save pasted key text under the keys directory (0600) and return its
    -- path. The only writer of key material added by the recovery path.
  , pdRecipientFromIdentity :: FilePath -> IO (Either Text Text)
    -- ^ The public recipient for an identity file, so recovery asks for one
    -- thing (a key) rather than a path and a matching public key.
  , pdMoveAside :: FilePath -> IO (Either Text FilePath)
    -- ^ Rename a vault file to a timestamped @.aside-…@ sibling. The only
    -- filesystem write the "start this vault over" action adds.
  }

-- ---------------------------------------------------------------------------
-- Request parsing
-- ---------------------------------------------------------------------------

-- | Parse a setup request body. Pure shape checks happen here; the two
-- user-supplied credentials go through their smart constructors, so nothing
-- unvalidated can reach a 'VaultSpec'.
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
    -- The CLI's default for both policies is "on", so an omitted field means
    -- "true" — the safe reading (a missing touch requirement would otherwise
    -- silently downgrade the token).
    "yubikey" -> PBBackendYubi
      <$> o .:? "touch" .!= True
      <*> o .:? "pin" .!= True
    "user"    -> PBBackendUser <$> o .: "recipient" <*> o .: "identity_path"
    other     -> fail ("unknown backend: " <> T.unpack other)

-- ---------------------------------------------------------------------------
-- Provisioning
-- ---------------------------------------------------------------------------

-- | Run the eight ordered steps of design §7.4.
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

-- | Record a key the operator already has. This is the deliberate bypass of
-- the "a recipient is already recorded" CAS, and it is only reached from the
-- setup wizard's broken-vault states:
--
-- * when a vault file exists, the key must open it ('vhList' decrypts it) — a
--   key that does not is refused with 'ProvisionKeyMismatch' and nothing is
--   written;
-- * when no vault file exists, any valid key is accepted and the vault is
--   created (the key is round-tripped first, as creation always does);
-- * a vault that the *current* key already opens is left alone.
--
-- On success the recorded triple is replaced and the opened handle published.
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

-- | The 'ResolvedKey' for a recovery-supplied pair.
resolvedKey :: FilePath -> AgeRecipient -> ResolvedKey
resolvedKey identityPath recipient =
  ResolvedKey (recipientText recipient) (T.pack identityPath) (keyTypeFor recipient)

recipientText :: AgeRecipient -> Text
recipientText (AgeRecipient recipient) = recipient

-- | Move the current vault file aside and make a fresh one under a new key.
-- Nothing is deleted; the moved file keeps whatever its old key could open.
-- A vault the current key already opens is refused: a healthy vault is left
-- alone (design constraint).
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

-- | The recovery path deliberately overwrites a recorded key; the caller has
-- already established that the current one is unusable (or absent).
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

-- | Does the key recorded in the config open the vault file? Uses the same
-- on-demand read the wizard's key-fit probe uses.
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

-- | The display label for a recovery-supplied key. The exact backend is not
-- recorded anywhere else, so a YubiKey recipient is named by its prefix.
keyTypeFor :: AgeRecipient -> Text
keyTypeFor (AgeRecipient recipient)
  | "age1yubikey1" `T.isPrefixOf` recipient = "yubikey"
  | otherwise = "user"

-- | Derive the public recipient from an identity file. The @age-keygen@
-- comment line is preferred (no subprocess); the tool is the fallback.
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

-- | Save pasted key text as an identity file under the keys directory. Written
-- @O_CREAT|O_EXCL|0600@ so the secret is never briefly world-readable, and
-- never to a name that already exists.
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

-- | Move a vault file beside itself as @vault.age.aside-<date>-<time>@. A name
-- that already exists gets a numeric suffix; nothing is overwritten.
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

-- | Steps 5–8, plus the @resume@ carve-out: @resume@ writes no config (the key
-- is already there) but still creates and verifies the vault file.
recordKey
  :: ProvisionDeps -> VaultSpec -> ResolvedKey
  -> IO (Either ProvisionError ())
recordKey deps spec key = case spec of
  VaultSpecResume -> pure (Right ())
  _ -> do
    result <- pdWriteConfig deps $ \current ->
      -- The CAS: a recipient that appeared since the pre-check means another
      -- writer won; refuse rather than overwrite a live vault's key.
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
        -- 'UnlockOnDemand' (the CLI's choice): a freshly created vault has an
        -- empty cache, and 'vhList' below must reach the disk rather than
        -- report 'VaultLocked' for a vault that is perfectly readable.
        , vcUnlock  = UnlockOnDemand
        }
  h <- openVault vaultCfg encryptor
  initialized <- vhInit h
  case initialized of
    Left _ -> pure (Left ProvisionVaultInitFailed)
    Right () -> do
      -- Step 7: never report success for a file this key cannot read. The file
      -- is left in place (it may hold data a different key can open).
      readable <- vhList h
      case readable of
        Left _ -> pure (Left ProvisionVaultUnreadable)
        Right _ -> do
          writeIORef handleRef (Just h)
          withMVar machineKeysLock $ \_ -> do
            recoverPendingMachineKeyPromotions paths (Just h)
            sweepPendingMachineKeys paths (Just h)
          pure (Right (ProvisionOutcome (rkRecipient key) (rkKeyType key)))

-- | Step 1: refuse before taking any lock or writing anything.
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

-- | Step 3. @resume@ takes the recorded key: that is the whole point of the
-- state (V5: key recorded, vault file missing).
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

-- | Step 4, under a timeout: a YubiKey identity can block on a touch or a PIN.
roundTrip :: SetupEncryptor -> VaultEncryptor -> IO (Either ProvisionError ())
roundTrip encryptorDeps encryptor = do
  outcome <- timeout roundTripTimeoutMicros (seVerify encryptorDeps encryptor)
  pure $ case outcome of
    Nothing -> Left (ProvisionRoundTripFailed "round-trip verify timed out")
    Just (Left err) -> Left (ProvisionRoundTripFailed err)
    Just (Right ()) -> Right ()

-- | A touch plus a PIN prompt. Deliberately generous: this is a human-in-the-
-- loop path, and a timeout here is a failed setup, not a hung gateway.
roundTripTimeoutMicros :: Int
roundTripTimeoutMicros = 60 * 1000 * 1000

-- ---------------------------------------------------------------------------
-- Setup lock
-- ---------------------------------------------------------------------------

-- | Hold the setup lock for the duration of the action, or report that another
-- setup holds it. Released in a bracket, so an exception cannot leave the
-- operator locked out for the 30 s stale window.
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
        -- It vanished between the failed create and this stat: treat it as
        -- stale so the single retry below gets a fresh chance.
        Left _   -> pure True
        Right st -> do
          alive <- holderAlive
          now <- getPOSIXTime
          pure (not alive && now - modificationTimeHiRes st > staleLockSeconds)

    -- The recorded holder is a running process. An unreadable or empty lock
    -- (one from an older version, say) has no known holder.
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

-- ---------------------------------------------------------------------------
-- Rendering
-- ---------------------------------------------------------------------------

-- | The only rendering of a 'ProvisionError' allowed into a response body:
-- a fixed reason plus (sometimes) a copy-pasteable next step.
--
-- The detail text of every constructor is deliberately dropped here — it is
-- the caller's job to log it. Details can contain an identity path, a vault
-- path, or @age@'s stderr.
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
  -- A refused own-key field is named, so the form can mark it; the
  -- validator's own text (which may echo the input) is never rendered.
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

-- ---------------------------------------------------------------------------
-- Production wiring
-- ---------------------------------------------------------------------------

-- | The real seams: @age-keygen@, the non-interactive @age-plugin-yubikey@
-- core, the narrow CAS writer, and the @age@ round-trip.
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

-- | The nonce is fixed on purpose: this checks that the key can encrypt and
-- decrypt *something*, and a fixed value makes a failure reproducible.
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
