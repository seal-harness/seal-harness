{-# LANGUAGE OverloadedStrings #-}
module Seal.Config.CredentialsSpec (spec) where

import Data.Bits ((.&.))
import Data.ByteString qualified as BS
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (fileMode, getFileStatus)

import Control.Concurrent.Async (concurrently)

import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck
  ( Arbitrary (..), Gen, chooseInt, elements, ioProperty, listOf, oneof, vectorOf )

import Seal.Config.Credentials
  ( CredentialsFile (..), MigrationOutcome (..), createCredentialsFile
  , enrollCredential, loadCredentials, migrateLegacyCredentials, saveCredentials
  , updateCredentialsFile )
import Seal.Config.Security
  ( AccessControlFileConfig (..), CredentialFileConfig (..), SecurityConfig (..)
  , WriteMode (PreserveCredentials), defaultSecurityConfig, hasLegacyLayout
  , loadSecurityConfig, saveSecurityConfig )

spec :: Spec
spec = describe "Seal.Config.Credentials" $ do

  describe "credentialsCodec" $ do
    prop "round-trips a credential map" $ \(ArbCredMap creds) -> ioProperty $
      withSystemTempDirectory "seal-credentials-test" $ \dir -> do
        let path = dir </> "credentials.toml"
        saveCredentials path (CredentialsFile 1 creds)
        loaded <- loadCredentials path
        pure (loaded == Right (Just (CredentialsFile 1 creds)))

  describe "loadCredentials" $ do
    it "decodes a hand-written [credentials.<id>]-only file" $
      withSystemTempDirectory "seal-credentials-test" $ \dir -> do
        let path = dir </> "credentials.toml"
        TIO.writeFile path idiomaticFixture
        loadCredentials path `shouldReturn`
          Right (Just (CredentialsFile 1 (Map.singleton idiomaticId idiomaticCredential)))

    it "decodes a file that carries an explicit [credentials] header" $
      withSystemTempDirectory "seal-credentials-test" $ \dir -> do
        let path = dir </> "credentials.toml"
        TIO.writeFile path explicitHeaderFixture
        loadCredentials path `shouldReturn`
          Right (Just (CredentialsFile 1 (Map.singleton idiomaticId idiomaticCredential)))

  describe "createCredentialsFile" $ do
    it "creates a store that did not exist, mode 0600" $
      withSystemTempDirectory "seal-credentials-test" $ \dir -> do
        let path = dir </> "credentials.toml"
        createCredentialsFile path idiomaticCreds `shouldReturn` Right ()
        loadCredentials path `shouldReturn`
          Right (Just (CredentialsFile 1 idiomaticCreds))
        stat <- getFileStatus path
        (fileMode stat .&. 0o777) `shouldBe` 0o600

  describe "createCredentialsFile / updateCredentialsFile refusals" $ do
    it "create refuses an existing file, update refuses a missing one, both refuse an empty result" $
      withSystemTempDirectory "seal-credentials-test" $ \dir -> do
        let path = dir </> "credentials.toml"

        -- (1) update refuses a missing file, and must not create one.
        updateCredentialsFile path Right
          `shouldRefuseWith` "does not exist"
        doesFileExist path `shouldReturn` False

        createCredentialsFile path idiomaticCreds `shouldReturn` Right ()
        original <- BS.readFile path
        createCredentialsFile path otherCreds
          `shouldRefuseWith` "already exists"
        BS.readFile path `shouldReturn` original

        createCredentialsFile path Map.empty
          `shouldRefuseWith` "empty"
        updateCredentialsFile path (const (Right Map.empty))
          `shouldRefuseWith` "empty"
        BS.readFile path `shouldReturn` original

    it "refuses when the callback rejects the change" $
      withSystemTempDirectory "seal-credentials-test" $ \dir -> do
        let path = dir </> "credentials.toml"
        createCredentialsFile path idiomaticCreds `shouldReturn` Right ()
        original <- BS.readFile path
        updateCredentialsFile path (const (Left "the last usable credential cannot be removed"))
          `shouldRefuseWith` "last usable credential"
        BS.readFile path `shouldReturn` original

    it "keeps the format version and the entries it did not touch" $
      withSystemTempDirectory "seal-credentials-test" $ \dir -> do
        let path = dir </> "credentials.toml"
            both = Map.fromList [(idiomaticId, idiomaticCredential), (otherId, otherCredential)]
        createCredentialsFile path idiomaticCreds `shouldReturn` Right ()
        updateCredentialsFile path (Right . Map.insert otherId otherCredential)
          `shouldReturn` Right ()
        loadCredentials path `shouldReturn` Right (Just (CredentialsFile 1 both))

  describe "migrateLegacyCredentials" $ do
    mapM_ migratesEveryCredential [(False, "header tables"), (True, "dotted keys")]

    it "is idempotent: a second run has nothing to do" $
      withSystemTempDirectory "seal-credentials-test" $ \dir -> do
        let securityPath = dir </> "security.toml"
            storePath    = dir </> "credentials.toml"
        TIO.writeFile securityPath (legacySecurityFixture False)
        migrateLegacyCredentials securityPath storePath False
          `shouldReturn` Right (Migrated 2)
        migrateLegacyCredentials securityPath storePath False
          `shouldReturn` Right NothingToMigrate

    it "never overwrites an existing store, even with --force" $
      withSystemTempDirectory "seal-credentials-test" $ \dir -> do
        let securityPath = dir </> "security.toml"
            storePath    = dir </> "credentials.toml"
        TIO.writeFile securityPath (legacySecurityFixture False)
        createCredentialsFile storePath otherCreds `shouldReturn` Right ()
        original <- BS.readFile storePath
        migrateLegacyCredentials securityPath storePath False
          `shouldRefuseWith` "already exists"
        BS.readFile storePath `shouldReturn` original
        migrateLegacyCredentials securityPath storePath True
          `shouldReturn` Right (Migrated 2)
        BS.readFile storePath `shouldReturn` original
        raw <- TIO.readFile securityPath
        hasLegacyLayout raw `shouldBe` False

    it "does nothing when security.toml holds no credential tables" $
      withSystemTempDirectory "seal-credentials-test" $ \dir -> do
        let securityPath = dir </> "security.toml"
            storePath    = dir </> "credentials.toml"
        TIO.writeFile securityPath "[access_control]\nmode = \"passkey\"\n"
        migrateLegacyCredentials securityPath storePath False
          `shouldReturn` Right NothingToMigrate
        doesFileExist storePath `shouldReturn` False

  describe "enrollCredential" $ do
    it "raises the mode and writes the credential" $
      withSystemTempDirectory "seal-credentials-test" $ \dir -> do
        let securityPath = dir </> "security.toml"
            storePath    = dir </> "credentials.toml"
        TIO.writeFile securityPath "[access_control]\nmode = \"none\"\n"
        enrollCredential securityPath storePath idiomaticCreds
          `shouldReturn` Right ()
        modeOf securityPath `shouldReturn` Just (Just "passkey")
        loadCredentials storePath `shouldReturn`
          Right (Just (CredentialsFile 1 idiomaticCreds))

    it "a failed credential write restores the mode" $
      withSystemTempDirectory "seal-credentials-test" $ \dir -> do
        let securityPath = dir </> "security.toml"
            storePath    = dir </> "credentials.toml"
        TIO.writeFile securityPath "[access_control]\nmode = \"none\"\n"
        TIO.writeFile storePath "this is not toml [[["
        result <- enrollCredential securityPath storePath idiomaticCreds
        case result of
          Left _  -> pure ()
          Right () -> expectationFailure "the write should have failed"
        modeOf securityPath `shouldReturn` Just (Just "none")

    it "does not restore over a mode someone else changed" $
      withSystemTempDirectory "seal-credentials-test" $ \dir -> do
        let securityPath = dir </> "security.toml"
            storePath    = dir </> "credentials.toml"
        TIO.writeFile securityPath "[access_control]\nmode = \"none\"\n"
        TIO.writeFile storePath "this is not toml [[["
        _ <- enrollCredential securityPath storePath idiomaticCreds
        writeValidSection securityPath (Just "none")
        modeOf securityPath `shouldReturn` Just (Just "none")

    it "two interleaved ceremonies cannot leave mode = none beside a credential" $
      withSystemTempDirectory "seal-credentials-test" $ \dir -> do
        let securityPath = dir </> "security.toml"
            storePath    = dir </> "credentials.toml"
        TIO.writeFile securityPath "[access_control]\nmode = \"none\"\n"
        (a, b) <- concurrently
          (enrollCredential securityPath storePath idiomaticCreds)
          (enrollCredential securityPath storePath otherCreds)
        (a, b) `shouldSatisfy` \(x, y) -> x == Right () && y == Right ()
        modeOf securityPath `shouldReturn` Just (Just "passkey")
        loaded <- loadCredentials storePath
        case loaded of
          Right (Just file) ->
            Map.keys (crdCredentials file) `shouldBe` [idiomaticId, otherId]
          other -> expectationFailure ("store: " <> show other)



modeOf :: FilePath -> IO (Maybe (Maybe T.Text))
modeOf path = do
  loaded <- loadSecurityConfig path
  pure $ case loaded of
    Left _    -> Nothing
    Right cfg -> Just (scAccessControl cfg >>= acfcMode)

writeValidSection :: FilePath -> Maybe T.Text -> IO ()
writeValidSection path mode =
  saveSecurityConfig path
    (defaultSecurityConfig { scAccessControl = Just AccessControlFileConfig
        { acfcMode = mode, acfcOrigin = Nothing, acfcRpId = Nothing } })
    PreserveCredentials
    `shouldReturn` Right ()

newtype ArbCredMap = ArbCredMap (Map Text CredentialFileConfig)
  deriving stock Show

instance Arbitrary ArbCredMap where
  arbitrary = ArbCredMap . Map.fromList <$> listOf genEntry
  shrink _ = []

genEntry :: Gen (Text, CredentialFileConfig)
genEntry = (,) <$> genCredentialId <*> genCredential

genCredentialId :: Gen Text
genCredentialId = T.pack <$> vectorOf 22 (elements base64UrlChars)

base64UrlChars :: [Char]
base64UrlChars = ['A' .. 'Z'] <> ['a' .. 'z'] <> ['0' .. '9'] <> "-_"

textChars :: [Char]
textChars = ['A' .. 'Z'] <> ['a' .. 'z'] <> ['0' .. '9'] <> " _-.:/+"

genCredential :: Gen CredentialFileConfig
genCredential = CredentialFileConfig
  <$> genB64 86
  <*> chooseInt (0, 1000000)
  <*> genText
  <*> genTimestamp
  <*> genHost
  <*> oneof [pure Nothing, Just <$> genAddedVia]

genB64 :: Int -> Gen Text
genB64 n = T.pack <$> vectorOf n (elements base64UrlChars)

genText :: Gen Text
genText = T.pack <$> listOf (elements textChars)

genHost :: Gen Text
genHost = T.pack <$> listOf (elements (['a' .. 'z'] <> "."))

genTimestamp :: Gen Text
genTimestamp = do
  y  <- chooseInt (1970, 2100)
  mo <- chooseInt (1, 12)
  d  <- chooseInt (1, 28)
  h  <- chooseInt (0, 23)
  mi <- chooseInt (0, 59)
  s  <- chooseInt (0, 59)
  pure (T.pack (pad 4 y <> "-" <> pad 2 mo <> "-" <> pad 2 d <> "T"
                 <> pad 2 h <> ":" <> pad 2 mi <> ":" <> pad 2 s <> "Z"))
  where
    pad w v = let s = show v in replicate (w - length s) '0' <> s

genAddedVia :: Gen Text
genAddedVia = elements ["cli_token", "cli_window", "assertion", "legacy"]

idiomaticFixture :: Text
idiomaticFixture = T.unlines
  [ "version = 1"
  , ""
  , "[credentials." <> idiomaticId <> "]"
  , "public_key = \"" <> T.replicate 86 "A" <> "\""
  , "sign_count = 0"
  , "label = \"laptop\""
  , "created_at = \"2026-10-30T14:00:00Z\""
  , "rp_id = \"localhost\""
  , "added_via = \"cli_token\""
  ]

explicitHeaderFixture :: Text
explicitHeaderFixture = T.unlines
  [ "version = 1"
  , ""
  , "[credentials]"
  , ""
  , "[credentials." <> idiomaticId <> "]"
  , "public_key = \"" <> T.replicate 86 "A" <> "\""
  , "sign_count = 0"
  , "label = \"laptop\""
  , "created_at = \"2026-10-30T14:00:00Z\""
  , "rp_id = \"localhost\""
  , "added_via = \"cli_token\""
  ]

idiomaticId :: Text
idiomaticId = T.replicate 22 "A"

idiomaticCredential :: CredentialFileConfig
idiomaticCredential = CredentialFileConfig
  { cfcPublicKey = T.replicate 86 "A"
  , cfcSignCount = 0
  , cfcLabel     = "laptop"
  , cfcCreatedAt = "2026-10-30T14:00:00Z"
  , cfcRpId      = "localhost"
  , cfcAddedVia  = Just "cli_token"
  }

idiomaticCreds :: Map Text CredentialFileConfig
idiomaticCreds = Map.singleton idiomaticId idiomaticCredential

otherId :: Text
otherId = T.replicate 22 "B"

otherCredential :: CredentialFileConfig
otherCredential = idiomaticCredential { cfcLabel = "desktop" }

otherCreds :: Map Text CredentialFileConfig
otherCreds = Map.singleton otherId otherCredential


legacyIdA, legacyIdB :: T.Text
legacyIdA = T.replicate 22 "A"
legacyIdB = T.replicate 22 "B"

legacySecurityFixture :: Bool -> T.Text
legacySecurityFixture dotted = T.unlines $
  [ "[access_control]"
  , "mode = \"passkey\""
  ] <> credentialLines legacyIdA "laptop" 3 <> credentialLines legacyIdB "desktop" 0
  where
    credentialLines :: T.Text -> T.Text -> Int -> [T.Text]
    credentialLines ident label signCount
      | dotted =
          [ "credentials." <> ident <> ".public_key = \"" <> T.replicate 86 "A" <> "\""
          , "credentials." <> ident <> ".sign_count = " <> T.pack (show signCount)
          , "credentials." <> ident <> ".label = \"" <> label <> "\""
          , "credentials." <> ident <> ".created_at = \"2026-10-30T14:00:00Z\""
          , "credentials." <> ident <> ".rp_id = \"localhost\""
          ]
      | otherwise =
          [ ""
          , "[access_control.credentials." <> ident <> "]"
          , "public_key = \"" <> T.replicate 86 "A" <> "\""
          , "sign_count = " <> T.pack (show signCount)
          , "label = \"" <> label <> "\""
          , "created_at = \"2026-10-30T14:00:00Z\""
          , "rp_id = \"localhost\""
          ]

migratesEveryCredential :: (Bool, String) -> Spec
migratesEveryCredential (dotted, spelling) =
  it ("moves every credential, marks it legacy, and removes the table (" <> spelling <> ")") $
    withSystemTempDirectory "seal-credentials-test" $ \dir -> do
      let securityPath = dir </> "security.toml"
          storePath    = dir </> "credentials.toml"
      TIO.writeFile securityPath (legacySecurityFixture dotted)
      migrateLegacyCredentials securityPath storePath False
        `shouldReturn` Right (Migrated 2)
      loaded <- loadCredentials storePath
      case loaded of
        Left err -> expectationFailure ("store: " <> T.unpack err)
        Right Nothing -> expectationFailure "store was not created"
        Right (Just file) -> do
          crdVersion file `shouldBe` 1
          Map.keys (crdCredentials file) `shouldBe` [legacyIdA, legacyIdB]
          fmap cfcLabel (Map.lookup legacyIdA (crdCredentials file)) `shouldBe` Just "laptop"
          fmap cfcSignCount (Map.lookup legacyIdA (crdCredentials file)) `shouldBe` Just 3
          fmap cfcCreatedAt (Map.lookup legacyIdB (crdCredentials file))
            `shouldBe` Just "2026-10-30T14:00:00Z"
          fmap cfcRpId (Map.lookup legacyIdB (crdCredentials file))
            `shouldBe` Just "localhost"
          fmap cfcAddedVia (Map.lookup legacyIdA (crdCredentials file))
            `shouldBe` Just (Just "legacy")
      raw <- TIO.readFile securityPath
      hasLegacyLayout raw `shouldBe` False

shouldRefuseWith :: Show a => IO (Either Text a) -> Text -> Expectation
shouldRefuseWith action needle = action >>= \case
  Left msg -> msg `shouldSatisfy` T.isInfixOf needle
  Right ok -> expectationFailure
    ("expected a refusal mentioning " <> show needle <> ", got Right " <> show ok)
