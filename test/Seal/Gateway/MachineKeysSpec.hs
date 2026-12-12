{-# LANGUAGE OverloadedStrings #-}
-- | Pending-key promotion, crash recovery and sweeping. These tests drive
-- 'Seal.Gateway.MachineKeys' directly: the key material is opaque bytes (no
-- ssh-keygen needed), and each "crash" is a hand-built journal plus the files a
-- crash at that phase would leave behind.
module Seal.Gateway.MachineKeysSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time.Clock (UTCTime)
import Data.Time.Clock.POSIX (posixSecondsToUTCTime)
import System.Directory
  ( createDirectoryIfMissing, doesFileExist, renameFile, setModificationTime )
import System.FilePath (takeDirectory, (</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Config.Machines
  ( MachineFileConfig (..), MachineName, MachinesConfig (..)
  , defaultMachinesConfig, generatedKeyPath, machineNameText
  , machinePassphraseVaultKey, mkMachineName, pendingMachineKeyDir
  , pendingMachineKeyPath, pendingOldPassVaultKey, pendingPassphraseVaultKey
  , saveMachinesConfig )
import Seal.Config.Paths (SealPaths (..), machineKeysDir)
import Seal.Gateway.MachineKeys
  ( commitMachineAuth, recoverPendingMachineKeyPromotions, sweepPendingMachineKeys )
import Seal.Security.Vault (VaultHandle (..))
import Seal.Security.Vault.Age (VaultError)
import Seal.TestHelpers.FakeVault (makeFakeVault)

spec :: Spec
spec = describe "Seal.Gateway.MachineKeys" $ do
  describe "commitMachineAuth" $ do
    it "promotes the pending pair, moves the passphrase, and cleans up" $
      withKeysEnv $ \paths vh -> do
        let token = tok 'a'
            pendingKey = pendingMachineKeyPath paths token
            finalKey = generatedKeyPath paths web
        writePair pendingKey "NEW-PRIVATE" "NEW-PUB"
        putVault vh (pendingPassphraseVaultKey token) "new-pass"
        eRes <- commitMachineAuth paths vh web token (configFor web (Just finalKey))
        eRes `shouldBe` Right ()
        doesFileExist finalKey `shouldReturn` True
        doesFileExist (finalKey <> ".pub") `shouldReturn` True
        doesFileExist pendingKey `shouldReturn` False
        vhGet vh (machinePassphraseVaultKey web) `shouldReturn` Right "new-pass"
        vhGet vh (pendingPassphraseVaultKey token) >>= \r -> r `shouldSatisfy` missing
        vhGet vh (pendingOldPassVaultKey token) >>= \r -> r `shouldSatisfy` missing
        doesFileExist (journalOf paths token) `shouldReturn` False

    it "refuses a malformed token" $
      withKeysEnv $ \paths vh -> do
        eRes <- commitMachineAuth paths vh web "../escape" (configFor web Nothing)
        eRes `shouldSatisfy` isLeftText

    it "refuses when the pending key was already discarded" $
      withKeysEnv $ \paths vh -> do
        eRes <- commitMachineAuth paths vh web (tok 'b') (configFor web Nothing)
        eRes `shouldSatisfy` isLeftText

  describe "recovery" $ do
    it "rolls a backed-up replace-generated promotion back, restoring old key and passphrase" $
      withKeysEnv $ \paths vh -> do
        let token = tok 'c'
            finalKey = generatedKeyPath paths web
            oldKey = pendingMachineKeyDir paths </> ("old-" <> T.unpack token)
        writePair finalKey "OLD-PRIVATE" "OLD-PUB"
        movePair finalKey oldKey
        writePair (pendingMachineKeyPath paths token) "NEW-PRIVATE" "NEW-PUB"
        putVault vh (machinePassphraseVaultKey web) "old-pass"
        putVault vh (pendingPassphraseVaultKey token) "new-pass"
        putVault vh (pendingOldPassVaultKey token) "old-pass"
        seedConfig paths web (Just finalKey)
        writeJournal paths token "web" "backed-up"
        recoverPendingMachineKeyPromotions paths (Just vh)
        readKey finalKey `shouldReturn` "OLD-PRIVATE"
        readKey (pendingMachineKeyPath paths token) `shouldReturn` "NEW-PRIVATE"
        vhGet vh (machinePassphraseVaultKey web) `shouldReturn` Right "old-pass"
        doesFileExist oldKey `shouldReturn` False
        doesFileExist (journalOf paths token) `shouldReturn` False

    it "rolls forward a completed swap whose config names the final key" $
      withKeysEnv $ \paths vh -> do
        let token = tok 'd'
            finalKey = generatedKeyPath paths web
        writePair finalKey "NEW-PRIVATE" "NEW-PUB"
        putVault vh (pendingPassphraseVaultKey token) "new-pass"
        putVault vh (machinePassphraseVaultKey web) "new-pass"
        seedConfig paths web (Just finalKey)
        writeJournal paths token "web" "secret"
        recoverPendingMachineKeyPromotions paths (Just vh)
        readKey finalKey `shouldReturn` "NEW-PRIVATE"
        vhGet vh (pendingPassphraseVaultKey token) >>= \r -> r `shouldSatisfy` missing
        doesFileExist (journalOf paths token) `shouldReturn` False

    it "rolls back an Add whose config was never written" $
      withKeysEnv $ \paths vh -> do
        let token = tok 'e'
            finalKey = generatedKeyPath paths web
        writePair finalKey "NEW-PRIVATE" "NEW-PUB"
        putVault vh (pendingPassphraseVaultKey token) "new-pass"
        putVault vh (machinePassphraseVaultKey web) "new-pass"
        saveMachinesConfig paths defaultMachinesConfig `shouldReturn` Right ()
        writeJournal paths token "web" "swapped"
        recoverPendingMachineKeyPromotions paths (Just vh)
        readKey (pendingMachineKeyPath paths token) `shouldReturn` "NEW-PRIVATE"
        doesFileExist finalKey `shouldReturn` False
        vhGet vh (machinePassphraseVaultKey web) >>= \r -> r `shouldSatisfy` missing
        doesFileExist (journalOf paths token) `shouldReturn` False

    it "leaves everything alone when the vault is not open" $
      withKeysEnv $ \paths _vh -> do
        let token = tok 'f'
            finalKey = generatedKeyPath paths web
        writePair finalKey "NEW-PRIVATE" "NEW-PUB"
        seedConfig paths web (Just finalKey)
        writeJournal paths token "web" "secret"
        recoverPendingMachineKeyPromotions paths Nothing
        doesFileExist finalKey `shouldReturn` True
        doesFileExist (journalOf paths token) `shouldReturn` True

    it "ignores a journal naming a path that is not a machine name" $
      withKeysEnv $ \paths vh -> do
        let token = tok '1'
        writePair (pendingMachineKeyPath paths token) "P" "PUB"
        writeJournal paths token "../escape" "swapped"
        recoverPendingMachineKeyPromotions paths (Just vh)
        doesFileExist (journalOf paths token) `shouldReturn` True
        readKey (pendingMachineKeyPath paths token) `shouldReturn` "P"

  describe "sweepPendingMachineKeys" $ do
    it "reaps old pending keys and their vault entry, but keeps young ones" $
      withKeysEnv $ \paths vh -> do
        let oldTok = tok '2'
            youngTok = tok '3'
        writePair (pendingMachineKeyPath paths oldTok) "OLD" "OLDPUB"
        writePair (pendingMachineKeyPath paths youngTok) "YOUNG" "YOUNGPUB"
        setModificationTime (pendingMachineKeyPath paths oldTok) (epochPlus 7200)
        putVault vh (pendingPassphraseVaultKey oldTok) "p"
        putVault vh (pendingPassphraseVaultKey youngTok) "p"
        sweepPendingMachineKeys paths (Just vh)
        doesFileExist (pendingMachineKeyPath paths oldTok) `shouldReturn` False
        doesFileExist (pendingMachineKeyPath paths youngTok) `shouldReturn` True
        vhGet vh (pendingPassphraseVaultKey oldTok) >>= \r -> r `shouldSatisfy` missing
        vhGet vh (pendingPassphraseVaultKey youngTok) `shouldReturn` Right "p"

    it "skips a token with a live journal" $
      withKeysEnv $ \paths vh -> do
        let token = tok '4'
        writePair (pendingMachineKeyPath paths token) "P" "PUB"
        setModificationTime (pendingMachineKeyPath paths token) (epochPlus 7200)
        writeJournal paths token "web" "started"
        sweepPendingMachineKeys paths (Just vh)
        doesFileExist (pendingMachineKeyPath paths token) `shouldReturn` True

    it "reaps an orphaned pending vault entry whose file is gone" $
      withKeysEnv $ \paths vh -> do
        putVault vh (pendingPassphraseVaultKey (tok '5')) "p"
        putVault vh (pendingOldPassVaultKey (tok '5')) "p"
        sweepPendingMachineKeys paths (Just vh)
        vhGet vh (pendingPassphraseVaultKey (tok '5')) >>= \r -> r `shouldSatisfy` missing
        vhGet vh (pendingOldPassVaultKey (tok '5')) >>= \r -> r `shouldSatisfy` missing

    it "does not touch the working key of a machine named pending" $
      withKeysEnv $ \paths vh -> do
        let machineKey = machineKeysDir paths </> "pending"
        writePair machineKey "WORKING" "WORKINGPUB"
        seedConfigText paths "pending" machineKey
        sweepPendingMachineKeys paths (Just vh)
        readKey machineKey `shouldReturn` "WORKING"

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------

web :: MachineName
web = machine "web"

machine :: Text -> MachineName
machine raw = case mkMachineName raw of
  Right n -> n
  Left e  -> error (T.unpack e)

withKeysEnv :: (SealPaths -> VaultHandle -> IO a) -> IO a
withKeysEnv body = withSystemTempDirectory "seal-machine-keys" $ \tmp -> do
  let paths = SealPaths
        { spHome = tmp </> "home"
        , spState = tmp </> "state"
        , spConfig = tmp </> "config"
        , spKeys = tmp </> "home" </> "keys"
        , spCache = tmp </> "cache"
        }
  createDirectoryIfMissing True (spHome paths)
  vh <- makeFakeVault []
  body paths vh

configFor :: MachineName -> Maybe FilePath -> MachinesConfig
configFor name mKey =
  defaultMachinesConfig
    { mcMachines = Map.singleton (machineNameText name) (row mKey) }

row :: Maybe FilePath -> MachineFileConfig
row k = MachineFileConfig
  { mfcHost = Just "web.example.com"
  , mfcUser = Just "seal"
  , mfcPort = Just 22
  , mfcIdentity = Nothing
  , mfcKey = k
  , mfcAuth = Nothing
  , mfcOs = Nothing
  , mfcWorkspace = Just "/srv/w"
  }

seedConfig :: SealPaths -> MachineName -> Maybe FilePath -> IO ()
seedConfig paths name mKey =
  saveMachinesConfig paths (configFor name mKey) `shouldReturn` Right ()

seedConfigText :: SealPaths -> Text -> FilePath -> IO ()
seedConfigText paths rawName key =
  saveMachinesConfig paths defaultMachinesConfig
    { mcMachines = Map.singleton rawName (row (Just key)) }
    `shouldReturn` Right ()

tok :: Char -> Text
tok c = T.replicate 32 (T.singleton c)

journalOf :: SealPaths -> Text -> FilePath
journalOf paths token =
  pendingMachineKeyDir paths </> ("promotion-" <> T.unpack token)

writeJournal :: SealPaths -> Text -> Text -> Text -> IO ()
writeJournal paths token machineName phase = do
  createDirectoryIfMissing True (pendingMachineKeyDir paths)
  BL.writeFile (journalOf paths token) $ BL.fromStrict $ BC.pack $
    "{\"machine\":\"" <> T.unpack machineName <> "\",\"token\":\""
      <> T.unpack token <> "\",\"phase\":\"" <> T.unpack phase <> "\"}"

writePair :: FilePath -> Text -> Text -> IO ()
writePair key priv pub = do
  createDirectoryIfMissing True (takeDirectory key)
  writeFile key (T.unpack priv)
  writeFile (key <> ".pub") (T.unpack pub)

movePair :: FilePath -> FilePath -> IO ()
movePair from to = do
  createDirectoryIfMissing True (takeDirectory to)
  renameFile from to
  renameFile (from <> ".pub") (to <> ".pub")

readKey :: FilePath -> IO String
readKey = readFile

putVault :: VaultHandle -> Text -> Text -> IO ()
putVault vh key value =
  vhPut vh key (TE.encodeUtf8 value) `shouldReturn` Right ()

missing :: Either VaultError ByteString -> Bool
missing = either (const True) (const False)

epochPlus :: Integer -> UTCTime
epochPlus secs = posixSecondsToUTCTime (fromIntegral secs)

isLeftText :: Either Text () -> Bool
isLeftText = either (const True) (const False)
