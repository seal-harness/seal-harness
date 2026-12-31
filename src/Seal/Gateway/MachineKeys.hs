{-# LANGUAGE OverloadedStrings #-}
-- | Pending machine keys: the journaled three-store promotion from
-- @.pending\/\<token\>@ to the machine's final key, its crash recovery, and the
-- sweeper that reaps abandoned pending artefacts.
--
-- The promotion touches the keyfile(s), the machine vault key and
-- @machines.toml@. Crash model is a process crash: every write is a whole-file
-- write or an atomic rename, and the journal names only a validated machine
-- name and token, never a path. Recovery re-derives every path from the
-- validated name and the current configuration.
--
-- This module imports no other @Seal.Gateway.*@ module, so the boot paths
-- ("Seal.Command.Serve", "Seal.Gateway.Setup", "Seal.Vault.Provision") can call
-- recovery without an import cycle. The lock discipline is
-- @machinesWriteLock -> machineKeysLock@; this module owns 'machineKeysLock'
-- but never takes either lock itself, so a caller decides the scope.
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

-- | Serialises recovery, sweeps and promotions against each other. Boot hooks
-- take it alone; the API machine handlers take 'machinesWriteLock' first and
-- this second, so no promotion can race a config write.
{-# NOINLINE machineKeysLock #-}
machineKeysLock :: MVar ()
machineKeysLock = unsafePerformIO (newMVar ())

-- ---------------------------------------------------------------------------
-- Journal
-- ---------------------------------------------------------------------------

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

-- ---------------------------------------------------------------------------
-- Filesystem helpers
-- ---------------------------------------------------------------------------

removeIfExists :: FilePath -> IO ()
removeIfExists path = void (try (removeFile path) :: IO (Either IOException ()))

moveIfExists :: FilePath -> FilePath -> IO ()
moveIfExists src dst = do
  exists <- doesFileExist src
  when exists $ do
    createDirectoryIfMissing True (takeDirectory dst)
    renameFile src dst

-- | Move a pending artefact to its final path if the final one is not there.
-- When both exist the final one is authoritative and the pending copy is
-- discarded (a half-completed rename leaves a duplicate, never two keys).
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

-- ---------------------------------------------------------------------------
-- Vault helpers
-- ---------------------------------------------------------------------------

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

-- ---------------------------------------------------------------------------
-- Promotion
-- ---------------------------------------------------------------------------

-- | Promote a pending keypair into the machine's final location and save the
-- fully-formed configuration row. The caller must hold both 'machinesWriteLock'
-- and 'machineKeysLock', must have inserted the row into @cfg@, and must have
-- set @mfcKey@ to 'generatedKeyPath'.
--
-- A failure after the point of no return rolls the three stores back in
-- process; a process crash is handled by 'recoverPendingMachineKeyPromotions'.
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
      -- Step 2: journal the intent before touching anything.
      writeJournal paths (journal PhaseStarted)
      -- Step 3: always back up the current machine passphrase, then move a
      -- Seal-owned keyfile aside. A supplied encrypted key's passphrase lives
      -- under the same machine vault key even though its file is not moved.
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
          -- Step 4: the atomic swap of key and .pub (same filesystem).
          createDirectoryIfMissing True (takeDirectory finalKey)
          renameFile pendingKey finalKey
          renameFile pendingPub finalPub
          writeJournal paths (journal PhaseSwapped)
          -- Step 5: overwrite the machine passphrase with the pending one.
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
                  -- Step 6: the commit. The config write is what makes the new
                  -- key the machine's key.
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

-- | Step 7 of a successful promotion: no pending secret, old passphrase, old
-- file or journal is left behind.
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

-- ---------------------------------------------------------------------------
-- Recovery
-- ---------------------------------------------------------------------------

-- | Complete or undo every journaled promotion. Probes the vault with 'vhList'
-- and defers, deleting nothing, when it is closed or locked. Never trusts a
-- path from the journal: the machine name is re-validated and every path is
-- re-derived from it.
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
  -- If step 5 had not run yet, the machine still needs the pending passphrase.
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
  -- A key already swapped in must go back to pending BEFORE the old key is
  -- restored, so the restore is the only writer of the final path.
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
    -- At backed-up and later the backup step has completed, so no backup means
    -- there was no previous passphrase; remove any secret this promotion wrote.
    Left _
      | phase >= PhaseBackedUp -> vhDeleteIgnore vh (machinePassphraseVaultKey name)
      | otherwise -> pure ()
  vhDeleteIgnore vh (pendingOldPassVaultKey token)

-- ---------------------------------------------------------------------------
-- Sweeper
-- ---------------------------------------------------------------------------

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

-- | Is @child@ inside @parent@? A lexical prefix test, matching the API's
-- delete guard. The final path is derived from a validated machine name.
isUnder :: FilePath -> FilePath -> Bool
isUnder parent child =
  let p = splitDirectories parent
      c = splitDirectories child
  in take (length p) c == p && length c > length p
