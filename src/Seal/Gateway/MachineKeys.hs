{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.MachineKeys
  ( machineKeysLock
  , commitMachineAuth
  , recoverPendingMachineKeyPromotions
  , sweepPendingMachineKeys
  ) where

import Control.Applicative ((<|>))
import Control.Concurrent (MVar, newMVar)
import Control.Exception (IOException, SomeException, try)
import Control.Monad (forM_, unless, void, when)
import Data.Aeson (FromJSON (..), ToJSON (..), object, (.=), (.:), withObject)
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.List (isPrefixOf)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock (UTCTime, diffUTCTime, getCurrentTime)
import System.Directory
  ( createDirectoryIfMissing, doesDirectoryExist, doesFileExist, getModificationTime
  , listDirectory, removeFile, renameFile )
import System.FilePath (splitDirectories, takeDirectory, (</>))
import System.IO.Unsafe (unsafePerformIO)

import Seal.Config.Machines
  ( MachineName, MachineFileConfig (mfcKey), MachinesConfig (..), generatedKeyPath, isValidPendingToken
  , loadMachinesConfig, machineNameText, machinePassphraseVaultKey, mkMachineName
  , pendingMachineKeyDir, pendingMachineKeyPath, pendingOldPassVaultKey
  , pendingPassphraseVaultKey, saveMachinesConfig )
import Seal.Config.Paths (SealPaths, machineKeysDir)
import Seal.Security.Vault (VaultHandle (..))
import Seal.Security.Vault.Age (VaultError)

{-# NOINLINE machineKeysLock #-}
machineKeysLock :: MVar ()
machineKeysLock = unsafePerformIO (newMVar ())

data Phase = PhaseStarted | PhaseBackedUp | PhaseSwapped | PhaseSecret
  deriving stock (Eq, Ord, Show)

phaseText :: Phase -> Text
phaseText = \case
  PhaseStarted  -> "started"
  PhaseBackedUp -> "backed-up"
  PhaseSwapped  -> "swapped"
  PhaseSecret   -> "secret"

parsePhase :: Text -> Maybe Phase
parsePhase = \case
  "started"   -> Just PhaseStarted
  "backed-up" -> Just PhaseBackedUp
  "swapped"   -> Just PhaseSwapped
  "secret"    -> Just PhaseSecret
  _           -> Nothing

data Journal = Journal
  { jMachine :: !Text
  , jToken   :: !Text
  , jPhase   :: !Phase
  }

instance ToJSON Journal where
  toJSON j = object
    [ "machine" .= jMachine j
    , "token" .= jToken j
    , "phase" .= phaseText (jPhase j)
    ]

instance FromJSON Journal where
  parseJSON = withObject "Journal" $ \o -> do
    machine <- o .: "machine"
    token <- o .: "token"
    phaseText' <- o .: "phase"
    case parsePhase phaseText' of
      Nothing -> fail "unknown journal phase"
      Just phase -> pure (Journal machine token phase)

journalPath :: SealPaths -> Text -> FilePath
journalPath paths token =
  pendingMachineKeyDir paths </> ("promotion-" <> T.unpack token)

writeJournal :: SealPaths -> Journal -> IO ()
writeJournal paths j = do
  let dir = pendingMachineKeyDir paths
      path = journalPath paths (jToken j)
      tmp = path <> ".tmp"
  createDirectoryIfMissing True dir
  BL.writeFile tmp (A.encode j)
  renameFile tmp path

readJournal :: FilePath -> IO (Maybe Journal)
readJournal path = do
  eBytes <- try @IOException (BL.readFile path)
  pure $ case eBytes of
    Left _     -> Nothing
    Right body -> A.decode body

removeJournal :: SealPaths -> Text -> IO ()
removeJournal paths token = removeIfExists (journalPath paths token)

removeIfExists :: FilePath -> IO ()
removeIfExists path = void (try (removeFile path) :: IO (Either IOException ()))

moveIfExists :: FilePath -> FilePath -> IO ()
moveIfExists src dst = do
  exists <- doesFileExist src
  when exists $ do
    createDirectoryIfMissing True (takeDirectory dst)
    renameFile src dst

movePendingToFinal :: FilePath -> FilePath -> IO ()
movePendingToFinal pending final = do
  pendingExists <- doesFileExist pending
  finalExists <- doesFileExist final
  when pendingExists $ do
    if finalExists
      then removeIfExists pending
      else do
        createDirectoryIfMissing True (takeDirectory final)
        renameFile pending final

vaultUsable :: VaultHandle -> IO Bool
vaultUsable vh = do
  result <- try (vhList vh) :: IO (Either SomeException (Either VaultError [Text]))
  pure $ case result of
    Right (Right _) -> True
    _               -> False

vhDeleteIgnore :: VaultHandle -> Text -> IO ()
vhDeleteIgnore vh key =
  void (try (vhDelete vh key) :: IO (Either SomeException (Either VaultError ())))

vaultClosedMsg :: Text
vaultClosedMsg =
  "the vault is not open, so Seal cannot store a passphrase. Unlock the "
    <> "vault and try again."

commitMachineAuth
  :: SealPaths
  -> VaultHandle
  -> MachineName
  -> Text
  -> MachinesConfig
  -> IO (Either Text ())
commitMachineAuth paths vh name token cfg
  | not (isValidPendingToken token) =
      pure (Left "that pending key token is not valid; press Create key again")
  | otherwise = do
      usable <- vaultUsable vh
      if not usable
        then pure (Left vaultClosedMsg)
        else do
          hasKey <- doesFileExist pendingKey
          hasPub <- doesFileExist pendingPub
          if hasKey && hasPub
            then promotePaths
            else pure (Left "that key is no longer pending; press Create key again")
  where
    pendingKey = pendingMachineKeyPath paths token
    pendingPub = pendingKey <> ".pub"
    finalKey = generatedKeyPath paths name
    finalPub = finalKey <> ".pub"
    oldKey = pendingMachineKeyDir paths </> ("old-" <> T.unpack token)
    oldPub = oldKey <> ".pub"
    journal = Journal (machineNameText name) token

    promotePaths = do
      writeJournal paths (journal PhaseStarted)
      eBackup <- backupPassphrase
      case eBackup of
        Left why -> do
          removeJournal paths token
          pure (Left why)
        Right () -> do
          when (isUnder (machineKeysDir paths) finalKey) $ do
            moveIfExists finalKey oldKey
            moveIfExists finalPub oldPub
          writeJournal paths (journal PhaseBackedUp)
          createDirectoryIfMissing True (takeDirectory finalKey)
          renameFile pendingKey finalKey
          renameFile pendingPub finalPub
          writeJournal paths (journal PhaseSwapped)
          ePendingPass <- vhGet vh (pendingPassphraseVaultKey token)
          case ePendingPass of
            Left _ -> do
              rollBack paths vh name token PhaseSwapped
              pure (Left "the pending key's passphrase is gone; press Create key again")
            Right bytes -> do
              ePut <- vhPut vh (machinePassphraseVaultKey name) bytes
              case ePut of
                Left _ -> do
                  rollBack paths vh name token PhaseSwapped
                  pure (Left vaultClosedMsg)
                Right () -> do
                  writeJournal paths (journal PhaseSecret)
                  eSave <- saveMachinesConfig paths cfg
                  case eSave of
                    Left why -> do
                      rollBack paths vh name token PhaseSecret
                      pure (Left why)
                    Right () -> do
                      cleanupForward paths vh name token
                      pure (Right ())

    backupPassphrase = do
      eExisting <- vhGet vh (machinePassphraseVaultKey name)
      case eExisting of
        Left _ -> pure (Right ())
        Right bytes -> do
          ePut <- vhPut vh (pendingOldPassVaultKey token) bytes
          pure $ case ePut of
            Left _ -> Left "could not back up the current machine passphrase"
            Right () -> Right ()

cleanupForward :: SealPaths -> VaultHandle -> MachineName -> Text -> IO ()
cleanupForward paths vh _name token = do
  vhDeleteIgnore vh (pendingPassphraseVaultKey token)
  vhDeleteIgnore vh (pendingOldPassVaultKey token)
  let oldKey = pendingMachineKeyDir paths </> ("old-" <> T.unpack token)
      pendingKey = pendingMachineKeyPath paths token
  removeIfExists oldKey
  removeIfExists (oldKey <> ".pub")
  removeIfExists pendingKey
  removeIfExists (pendingKey <> ".pub")
  removeJournal paths token

recoverPendingMachineKeyPromotions :: SealPaths -> Maybe VaultHandle -> IO ()
recoverPendingMachineKeyPromotions paths mVault = case mVault of
  Nothing -> pure ()
  Just vh -> do
    usable <- vaultUsable vh
    when usable $ do
      let dir = pendingMachineKeyDir paths
      exists <- doesDirectoryExist dir
      when exists $ do
        entries <- listDirectory dir
        forM_ (filter ("promotion-" `isPrefixOf`) entries) $ \entry -> do
          let token = T.pack (drop (length ("promotion-" :: String)) entry)
          when (isValidPendingToken token) $ do
            mJournal <- readJournal (dir </> entry)
            case mJournal of
              Nothing -> pure ()
              Just j -> case mkMachineName (jMachine j) of
                Left _ -> pure ()
                Right name -> recoverOne paths vh name token (jPhase j)

recoverOne :: SealPaths -> VaultHandle -> MachineName -> Text -> Phase -> IO ()
recoverOne paths vh name token phase = do
  eCfg <- loadMachinesConfig paths
  case eCfg of
    Left _ -> pure ()
    Right cfg -> do
      let finalKey = generatedKeyPath paths name
          configuredKey = Map.lookup (machineNameText name) (mcMachines cfg) >>= mfcKey
      finalExists <- doesFileExist finalKey
      let forward = phase >= PhaseSwapped
                      && configuredKey == Just finalKey
                      && finalExists
      if forward
        then rollForward paths vh name token
        else rollBack paths vh name token phase

rollForward :: SealPaths -> VaultHandle -> MachineName -> Text -> IO ()
rollForward paths vh name token = do
  let finalKey = generatedKeyPath paths name
      finalPub = finalKey <> ".pub"
      pendingKey = pendingMachineKeyPath paths token
  movePendingToFinal pendingKey finalKey
  movePendingToFinal (pendingKey <> ".pub") finalPub
  ePass <- vhGet vh (pendingPassphraseVaultKey token)
  case ePass of
    Right bytes -> void (vhPut vh (machinePassphraseVaultKey name) bytes)
    Left _      -> pure ()
  cleanupForward paths vh name token

rollBack :: SealPaths -> VaultHandle -> MachineName -> Text -> Phase -> IO ()
rollBack paths vh name token phase = do
  let finalKey = generatedKeyPath paths name
      finalPub = finalKey <> ".pub"
      pendingKey = pendingMachineKeyPath paths token
      oldKey = pendingMachineKeyDir paths </> ("old-" <> T.unpack token)
  when (phase >= PhaseSwapped) $ do
    moveIfExists finalKey pendingKey
    moveIfExists finalPub (pendingKey <> ".pub")
  moveIfExists oldKey finalKey
  moveIfExists (oldKey <> ".pub") finalPub
  restorePassphrase vh name token phase
  removeIfExists oldKey
  removeIfExists (oldKey <> ".pub")
  removeJournal paths token

restorePassphrase :: VaultHandle -> MachineName -> Text -> Phase -> IO ()
restorePassphrase vh name token phase = do
  eOld <- vhGet vh (pendingOldPassVaultKey token)
  case eOld of
    Right bytes -> void (vhPut vh (machinePassphraseVaultKey name) bytes)
    Left _
      | phase >= PhaseBackedUp -> vhDeleteIgnore vh (machinePassphraseVaultKey name)
      | otherwise -> pure ()
  vhDeleteIgnore vh (pendingOldPassVaultKey token)

-- | Reap pending keys abandoned for more than an hour, and orphaned pending
-- vault entries whose file and journal are both gone. Only names that validate
-- as tokens are considered; a live journal always wins. Failures are ignored:
-- a sweep must never block a boot.
sweepPendingMachineKeys :: SealPaths -> Maybe VaultHandle -> IO ()
sweepPendingMachineKeys paths mVault = do
  now <- getCurrentTime
  let dir = pendingMachineKeyDir paths
  exists <- doesDirectoryExist dir
  entries <- if exists then listDirectory dir else pure []
  forM_ entries $ \entry -> do
    let token = T.pack entry
    when (isValidPendingToken token) $ do
      hasJournal <- doesFileExist (journalPath paths token)
      unless hasJournal $ do
        eMtime <- try (getModificationTime (pendingMachineKeyPath paths token))
                    :: IO (Either IOException UTCTime)
        case eMtime of
          Right mtime | diffUTCTime now mtime > 3600 -> do
            removeIfExists (pendingMachineKeyPath paths token)
            removeIfExists (pendingMachineKeyPath paths token <> ".pub")
            forM_ mVault $ \vh -> vhDeleteIgnore vh (pendingPassphraseVaultKey token)
          _ -> pure ()
  case mVault of
    Nothing -> pure ()
    Just vh -> do
      usable <- vaultUsable vh
      when usable $ do
        eKeys <- vhList vh
        case eKeys of
          Left _ -> pure ()
          Right keys -> forM_ keys $ \key ->
            case tokenOf key of
              Nothing -> pure ()
              Just token
                | not (isValidPendingToken token) -> pure ()
                | otherwise -> do
                    hasFile <- doesFileExist (pendingMachineKeyPath paths token)
                    hasPub <- doesFileExist (pendingMachineKeyPath paths token <> ".pub")
                    hasJournal <- doesFileExist (journalPath paths token)
                    unless (hasFile || hasPub || hasJournal) $
                      vhDeleteIgnore vh key
  where
    tokenOf key =
      T.stripPrefix "machine-pending-key-passphrase:" key
        <|> T.stripPrefix "machine-pending-oldpass:" key

isUnder :: FilePath -> FilePath -> Bool
isUnder parent child =
  let p = splitDirectories parent
      c = splitDirectories child
  in take (length p) c == p && length c > length p
