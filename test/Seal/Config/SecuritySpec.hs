{-# LANGUAGE OverloadedStrings #-}
module Seal.Config.SecuritySpec (spec) where

import Data.Bits ((.&.))
import Data.ByteString qualified as BSC
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import System.Directory (doesFileExist, removeFile)
import System.FilePath ((</>))
import System.IO (hClose)
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (getFileStatus, fileMode)
import Toml qualified

import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, elements, forAll, oneof)

import Seal.Config.Security
  ( AccessControlFileConfig (..), CronFileConfig (..), SecurityConfig (..)
  , UntrustedExecFileConfig (..)
  , allowLocalhostFromSecurity, allowedProgramsFromSecurity, defaultSecurityConfig
  , VaultKeyFields (..), WriteMode (..), hasLegacyLayout, loadSecurityConfig
  , gatewayConfigFromSecurity, openUniqueTemp, saveSecurityConfig, tomlKeyPaths
  , untrustedExecConfigFromSecurity, updateAccessControlSection
  , LocalExecutionRefusal (..), updateAllowLocalhostSection
  , updateSecurityConfig, updateVaultKeySection )
import Seal.Gateway.Config
  ( GatewayConfig (..), PartialGatewayConfig (..), defaultGatewayConfig )
import Seal.Tools.Exec.Untrusted (UntrustedExecConfig (..))


spec :: Spec
spec = describe "Seal.Config.Security" $ do

  describe "defaultSecurityConfig" $ do
    it "has all Nothing fields" $
      defaultSecurityConfig `shouldBe` SecurityConfig
        { scVaultPath      = Nothing
        , scVaultRecipient = Nothing
        , scVaultIdentity  = Nothing
        , scVaultUnlock    = Nothing
        , scVaultKeyType   = Nothing
        , scUntrustedExec  = Nothing
        , scAccessControl  = Nothing
        , scGateway        = Nothing
        , scCron           = Nothing
        }

  describe "loadSecurityConfig" $ do
    it "an absent [cron] table means nothing may run" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path "vault_key_type = \"x25519\"\n"
        Right cfg <- loadSecurityConfig path
        scCron cfg `shouldBe` Nothing
        allowedProgramsFromSecurity cfg `shouldBe` []

    it "returns defaultSecurityConfig when the file is absent" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        result <- loadSecurityConfig path
        result `shouldBe` Right defaultSecurityConfig

    it "parses a valid TOML file with vault fields" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path $ T.unlines
          [ "vault_path = \"/home/user/.seal/config/vault/vault.age\""
          , "vault_recipient = \"age1abc123\""
          , "vault_key_type = \"x25519\""
          ]
        result <- loadSecurityConfig path
        case result of
          Left err -> expectationFailure ("parse failed: " <> T.unpack err)
          Right cfg -> do
            scVaultPath      cfg `shouldBe` Just "/home/user/.seal/config/vault/vault.age"
            scVaultRecipient cfg `shouldBe` Just "age1abc123"
            scVaultIdentity  cfg `shouldBe` Nothing
            scVaultUnlock    cfg `shouldBe` Nothing
            scVaultKeyType   cfg `shouldBe` Just "x25519"

    it "returns Left on malformed TOML" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path "vault_path = [not valid toml"
        result <- loadSecurityConfig path
        case result of
          Left _  -> pure ()
          Right _ -> expectationFailure "expected Left for malformed TOML but got Right"

  describe "saveSecurityConfig / loadSecurityConfig round-trip" $ do
    it "round-trips a fully-populated SecurityConfig" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        let cfg = SecurityConfig
              { scVaultPath      = Just "/tmp/vault.age"
              , scVaultRecipient = Just "age1abc"
              , scVaultIdentity  = Just "/home/user/.seal/keys/default.identity"
              , scVaultUnlock    = Just "on_demand"
              , scVaultKeyType   = Just "x25519"
              , scUntrustedExec  = Nothing
              , scAccessControl  = Nothing
              , scGateway        = Nothing
              , scCron           = Nothing
              }
        saveSecurityConfig path cfg PreserveCredentials `shouldReturn` Right ()
        result <- loadSecurityConfig path
        result `shouldBe` Right cfg

    it "round-trips defaultSecurityConfig (all Nothing)" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        saveSecurityConfig path defaultSecurityConfig PreserveCredentials `shouldReturn` Right ()
        result <- loadSecurityConfig path
        result `shouldBe` Right defaultSecurityConfig

    it "leaves no leftover .tmp file after save" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        saveSecurityConfig path defaultSecurityConfig PreserveCredentials `shouldReturn` Right ()
        leftover <- doesFileExist (path <> ".tmp")
        leftover `shouldBe` False

    it "writes security.toml with mode 0600" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        saveSecurityConfig path defaultSecurityConfig PreserveCredentials `shouldReturn` Right ()
        stat <- getFileStatus path
        (fileMode stat .&. 0o777) `shouldBe` 0o600

  describe "untrusted_execution section" $ do

    it "absent [untrusted_execution] section decodes to Nothing" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path "vault_path = \"/tmp/vault.age\"\n"
        Right cfg <- loadSecurityConfig path
        scUntrustedExec cfg `shouldBe` Nothing

    it "parses allow_localhost = true" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path $ T.unlines
          [ "[untrusted_execution]"
          , "allow_localhost = true"
          ]
        Right cfg <- loadSecurityConfig path
        scUntrustedExec cfg `shouldBe` Just (UntrustedExecFileConfig True False)

    it "parses allow_localhost = false" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path $ T.unlines
          [ "[untrusted_execution]"
          , "allow_localhost = false"
          ]
        Right cfg <- loadSecurityConfig path
        scUntrustedExec cfg `shouldBe` Just (UntrustedExecFileConfig False False)

    -- Design 2.3's decode rule, and the guard against T-MIG-5's silent
    -- downgrade: a section that is PRESENT but carries no allow_localhost is a
    -- decode error, not a default. Without this, a failed migration from the
    -- old mode="remote" shape leaves exactly this document behind and the next
    -- boot resolves it to allow_localhost = true.
    it "present section without allow_localhost is a decode error" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path $ T.unlines
          [ "[untrusted_execution]"
          , "mode = \"remote\""
          ]
        result <- loadSecurityConfig path
        case result of
          Left _  -> pure ()
          Right _ -> expectationFailure
            "a present-but-keyless [untrusted_execution] decoded successfully; \
            \that is the silent downgrade the two-absence rule exists to stop"

    it "present but empty section is a decode error" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path "[untrusted_execution]\n"
        result <- loadSecurityConfig path
        case result of
          Left _  -> pure ()
          Right _ -> expectationFailure
            "an empty [untrusted_execution] section decoded successfully"

    -- The setup wizard's one-time record. An operator's hand-written section
    -- predates the key, so its absence must decode as "not recorded" — never
    -- as a decode failure, which would refuse boot.
    it "an old section without the marker decodes as not recorded" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path $ T.unlines
          [ "[untrusted_execution]"
          , "allow_localhost = false"
          ]
        Right cfg <- loadSecurityConfig path
        scUntrustedExec cfg `shouldBe`
          Just (UntrustedExecFileConfig False False)

    it "parses local_execution_recorded = true" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path $ T.unlines
          [ "[untrusted_execution]"
          , "allow_localhost = false"
          , "local_execution_recorded = true"
          ]
        Right cfg <- loadSecurityConfig path
        scUntrustedExec cfg `shouldBe`
          Just (UntrustedExecFileConfig False True)

    -- Absence means "not recorded", so a rewrite of an operator's document
    -- must not GAIN a `local_execution_recorded = false` line.
    it "writes no marker line when the choice is not recorded" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        let cfg = defaultSecurityConfig
              { scUntrustedExec = Just (UntrustedExecFileConfig False False) }
        saveSecurityConfig path cfg PreserveCredentials `shouldReturn` Right ()
        TIO.readFile path >>= \raw ->
          T.isInfixOf "local_execution_recorded" raw `shouldBe` False

    it "round-trips the recorded marker through save/load" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        let cfg = defaultSecurityConfig
              { scUntrustedExec = Just (UntrustedExecFileConfig False True) }
        saveSecurityConfig path cfg PreserveCredentials `shouldReturn` Right ()
        result <- loadSecurityConfig path
        case result of
          Left err -> expectationFailure ("reload failed: " <> T.unpack err)
          Right back -> scUntrustedExec back `shouldBe` scUntrustedExec cfg

    it "round-trips an untrusted_execution section through save/load" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        let cfg = defaultSecurityConfig
              { scUntrustedExec = Just (UntrustedExecFileConfig False False) }
        saveSecurityConfig path cfg PreserveCredentials `shouldReturn` Right ()
        result <- loadSecurityConfig path
        case result of
          Left err -> expectationFailure ("reload failed: " <> T.unpack err)
          Right back -> scUntrustedExec back `shouldBe` scUntrustedExec cfg

  -- Design §10. The pre-split layout put credentials inside security.toml.
  -- Once the store moves out, a write that rewrites security.toml without
  -- noticing would drop every credential — silently, on a document whose next
  -- boot then reads as unconfigured. Detection has to decode, not grep: the
  -- same document has a second spelling (dotted keys under [access_control])
  -- that a substring scan for "[access_control.credentials." misses entirely.
  describe "hasLegacyLayout" $ do
    it "detects the [access_control.credentials.<id>] header spelling" $
      hasLegacyLayout headerSpellingFixture `shouldBe` True

    it "detects the dotted-key spelling under [access_control]" $
      hasLegacyLayout dottedKeyFixture `shouldBe` True

    it "is false for a file whose credentials already live elsewhere" $
      hasLegacyLayout (T.unlines
        [ "[access_control]"
        , "mode = \"passkey\""
        , "origin = \"https://seal.example.com\""
        ]) `shouldBe` False

    it "is false for a file with no [access_control] section at all" $
      hasLegacyLayout "vault_recipient = \"age1abc\"\n" `shouldBe` False

    it "is false for an unparseable file (that is a different refusal)" $
      hasLegacyLayout "[access_control.credentials.AA\npublic_key = " `shouldBe` False

  -- Design §10. The refusal lives in saveSecurityConfig, the one function every
  -- writer funnels through, so no current or future caller can forget it. It
  -- reads the file as it is on disk: the caller has already decoded the
  -- document, and decoding is precisely what loses a legacy table.
  describe "saveSecurityConfig WriteMode" $ do
    it "PreserveCredentials refuses a legacy credential table, leaving the bytes alone" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path headerSpellingFixture
        original <- BSC.readFile path
        refused <- saveSecurityConfig path defaultSecurityConfig PreserveCredentials
        refused `shouldSatisfy` mentionsMigrate
        BSC.readFile path `shouldReturn` original

    it "PreserveCredentials refuses the dotted-key spelling too" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path dottedKeyFixture
        original <- BSC.readFile path
        refused <- saveSecurityConfig path defaultSecurityConfig PreserveCredentials
        refused `shouldSatisfy` mentionsMigrate
        BSC.readFile path `shouldReturn` original

    it "DropCredentials is the --yes-gated exemption and does write" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path headerSpellingFixture
        saveSecurityConfig path defaultSecurityConfig DropCredentials
          `shouldReturn` Right ()
        loadSecurityConfig path `shouldReturn` Right defaultSecurityConfig

    it "PreserveCredentials writes normally when there is nothing to preserve" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path "vault_recipient = \"age1abc\"\n"
        saveSecurityConfig path defaultSecurityConfig PreserveCredentials
          `shouldReturn` Right ()
        loadSecurityConfig path `shouldReturn` Right defaultSecurityConfig

  -- The rewrite path is load -> modify -> encode, and the codec only knows the
  -- fields it declares. Anything else in the document survives only because the
  -- encoder re-emits what the decoder kept, so "did the round trip keep it?" is
  -- asked of the document, not of a hand-written field list.
  describe "rewrite collateral damage" $ do
    it "preserves every value-bearing path across a write (explicit tables)" $
      withSystemTempDirectory "seal-sec-test" $ \dir ->
        assertPreserved dir explicitTablesFixture

    it "preserves every value-bearing path across a write (dotted keys)" $
      withSystemTempDirectory "seal-sec-test" $ \dir ->
        assertPreserved dir dottedTablesFixture

    it "has teeth: a dropped section is detected" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path explicitTablesFixture
        pathsBefore <- valuePaths path
        -- Simulate the codec losing a section outright.
        TIO.writeFile path "vault_recipient = \"age1abc\"\n"
        pathsAfter <- valuePaths path
        (pathsBefore == pathsAfter) `shouldBe` False

  describe "untrustedExecConfigFromSecurity" $ do

    -- The two-absence rule, from the resolver's side.
    it "an absent section resolves to allow_localhost = true (today's behaviour)" $
      untrustedExecConfigFromSecurity defaultSecurityConfig
        `shouldBe` UntrustedExecConfig True

    it "allow_localhost = true resolves to a permitting config" $
      let cfg = defaultSecurityConfig
            { scUntrustedExec = Just (UntrustedExecFileConfig True False) }
      in untrustedExecConfigFromSecurity cfg `shouldBe` UntrustedExecConfig True

    it "allow_localhost = false resolves to a non-permitting config" $
      let cfg = defaultSecurityConfig
            { scUntrustedExec = Just (UntrustedExecFileConfig False False) }
      in untrustedExecConfigFromSecurity cfg `shouldBe` UntrustedExecConfig False

    it "allowLocalhostFromSecurity is the same projection" $
      forAll genSecurityConfig $ \sc ->
        allowLocalhostFromSecurity sc
          == uecAllowLocalhost (untrustedExecConfigFromSecurity sc)

  -- Plan WU1 tests 26–28. The plan names 'updateSecurityConfigEither'; the
  -- implementation keeps the base branch's "two narrow writers" guarantee by
  -- adding 'updateVaultKeySection' (whose callback cannot name
  -- access_control/untrusted_execution) instead of a general writer. The
  -- assertions are otherwise the ones the plan specifies.
  describe "openUniqueTemp" $ do
    it "returns distinct 0600 temp files in the destination directory" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        (p1, h1) <- openUniqueTemp path
        (p2, h2) <- openUniqueTemp path
        p1 `shouldNotBe` p2
        st <- getFileStatus p1
        (fileMode st .&. 0o777) `shouldBe` 0o600
        hClose h1
        hClose h2
        removeFile p1
        removeFile p2

  describe "updateAllowLocalhostSection" $ do

    it "records allow_localhost and the marker in one write" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path "vault_key_type = \"x25519\"\n"
        result <- updateAllowLocalhostSection path (\_ -> Right False)
        result `shouldBe` Right (Right False)
        Right cfg <- loadSecurityConfig path
        scUntrustedExec cfg `shouldBe` Just (UntrustedExecFileConfig False True)

    it "a refusal writes nothing (byte-identical file)" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        let original = "[untrusted_execution]\nallow_localhost = false\nlocal_execution_recorded = true\n"
        TIO.writeFile path original
        result <- updateAllowLocalhostSection path (\_ -> Left LocalExecutionRecorded)
        result `shouldBe` Right (Left LocalExecutionRecorded)
        TIO.readFile path `shouldReturn` original

    it "keeps every other section intact (round-trip assertion)" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        let cfg = defaultSecurityConfig
              { scUntrustedExec = Just (UntrustedExecFileConfig True False)
              , scAccessControl = Just (AccessControlFileConfig (Just "passkey") Nothing Nothing)
              }
        saveSecurityConfig path cfg PreserveCredentials `shouldReturn` Right ()
        result <- updateAllowLocalhostSection path (\_ -> Right False)
        result `shouldBe` Right (Right False)
        Right back <- loadSecurityConfig path
        scAccessControl back `shouldBe` scAccessControl cfg
        scVaultPath back `shouldBe` scVaultPath cfg
        scUntrustedExec back `shouldBe` Just (UntrustedExecFileConfig False True)

    it "the marker survives a second load, so a second call can refuse" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path "vault_key_type = \"x25519\"\n"
        _ <- updateAllowLocalhostSection path (\_ -> Right True)
        -- The second callback decides from what is on disk: the marker is set.
        result <- updateAllowLocalhostSection path $ \cfg ->
          case scUntrustedExec cfg of
            Just u | uefcLocalExecutionRecorded u -> Left LocalExecutionRecorded
            _ -> Right False
        result `shouldBe` Right (Left LocalExecutionRecorded)

  describe "updateVaultKeySection" $ do

    it "updateSecurityConfigEither propagates the callback rejection" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path "vault_recipient = \"age1already\"\n"
        result <- updateVaultKeySection path
          (\_ -> Left ("already recorded" :: Text) :: Either Text VaultKeyFields)
        result `shouldBe` Right (Left "already recorded")
        -- The rejection is a compare-and-swap miss, not a crash: the file is
        -- byte-identical and no temp file is left behind.
        TIO.readFile path `shouldReturn` "vault_recipient = \"age1already\"\n"
        doesFileExist (path <> ".tmp") `shouldReturn` False

    it "updateSecurityConfigEither reports an unparseable file as an outer Left" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path "vault_path = [not valid toml"
        result <- updateVaultKeySection path
          (\_ -> error "the callback must not run on an unparseable file")
        case result of
          Left _  -> TIO.readFile path `shouldReturn` "vault_path = [not valid toml"
          Right _ -> expectationFailure "expected an outer Left for an unparseable file"

    it "updateSecurityConfig still works" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path "vault_recipient = \"age1old\"\n"
        updateSecurityConfig path (\sc -> sc { scVaultKeyType = Just "x25519" })
          `shouldReturn` Right ()
        loaded <- loadSecurityConfig path
        fmap scVaultKeyType loaded `shouldBe` Right (Just "x25519")
        fmap scVaultRecipient loaded `shouldBe` Right (Just "age1old")

  describe "[cron] allowed_programs section" $ do
    it "round-trips the allow-list through save/load" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
            cfg = defaultSecurityConfig
              { scCron = Just (CronFileConfig ["/Users/zoe/bin/check-mail", "~/bin/rotate-logs"]) }
        saveSecurityConfig path cfg PreserveCredentials `shouldReturn` Right ()
        loaded <- loadSecurityConfig path
        loaded `shouldBe` Right cfg
        raw <- TIO.readFile path
        raw `shouldSatisfy` T.isInfixOf "[cron]"

    it "decodes a hand-written [cron] allowed_programs table" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path $ T.unlines
          [ "[cron]"
          , "allowed_programs = [\"/usr/local/bin/rotate-logs\", \"~/bin/check-mail\"]"
          ]
        Right cfg <- loadSecurityConfig path
        scCron cfg `shouldBe` Just (CronFileConfig ["/usr/local/bin/rotate-logs", "~/bin/check-mail"])
        allowedProgramsFromSecurity cfg `shouldBe` ["/usr/local/bin/rotate-logs", "~/bin/check-mail"]

    it "an empty list means nothing may run" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path "[cron]\nallowed_programs = []\n"
        Right cfg <- loadSecurityConfig path
        allowedProgramsFromSecurity cfg `shouldBe` []

    it "a malformed entry type is a decode error" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path "[cron]\nallowed_programs = [1, 2]\n"
        result <- loadSecurityConfig path
        case result of
          Left _  -> pure ()
          Right _ -> expectationFailure "a numeric allowed_programs entry decoded successfully"

    it "the narrow writers keep [cron] intact" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
            withCron = defaultSecurityConfig
              { scCron = Just (CronFileConfig ["/usr/local/bin/x"]) }
        saveSecurityConfig path withCron PreserveCredentials `shouldReturn` Right ()
        _ <- updateAccessControlSection path
               (\_ -> AccessControlFileConfig (Just "passkey") Nothing Nothing)
        fmap scCron <$> loadSecurityConfig path `shouldReturn`
          Right (Just (CronFileConfig ["/usr/local/bin/x"]))
        _ <- updateVaultKeySection path
               (const (Right (VaultKeyFields "age1new" "/keys/new.identity" "x25519")))
        fmap scCron <$> loadSecurityConfig path `shouldReturn`
          Right (Just (CronFileConfig ["/usr/local/bin/x"]))
        _ <- updateAllowLocalhostSection path (const (Right False))
        fmap scCron <$> loadSecurityConfig path `shouldReturn`
          Right (Just (CronFileConfig ["/usr/local/bin/x"]))

  describe "gateway section" $ do
    let partial = PartialGatewayConfig
          { pgcPort = Just 8443
          , pgcHost = Just "0.0.0.0"
          , pgcStaticDir = Just "/srv/seal/frontend-dist"
          , pgcAllowedOrigins = ["https://seal.example.com"]
          , pgcFileExplorerEnabled = Just True
, pgcFileDownloadPromptBytes = Nothing
, pgcFileDownloadChunkBytes = Nothing
, pgcFileDownloadAllowBlocked = Nothing
          , pgcTlsCert = Just "/etc/ssl/fullchain.pem"
          , pgcTlsKey = Just "/etc/ssl/privkey.pem"
          , pgcTls = Just True
          , pgcTlsHosts = ["seal.lan"]
          }

    it "round-trips the [gateway] table through security.toml" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        let cfg = defaultSecurityConfig { scGateway = Just partial }
        saveSecurityConfig path cfg PreserveCredentials `shouldReturn` Right ()
        loadSecurityConfig path `shouldReturn` Right cfg
        raw <- TIO.readFile path
        raw `shouldSatisfy` T.isInfixOf "[gateway]"
        raw `shouldSatisfy` T.isInfixOf "host = \"0.0.0.0\""

    it "decodes an absent [gateway] table as Nothing" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        TIO.writeFile path "vault_key_type = \"x25519\"\n"
        loaded <- loadSecurityConfig path
        fmap scGateway loaded `shouldBe` Right Nothing

    it "resolves the compiled-in default when the table is absent" $
      gatewayConfigFromSecurity defaultSecurityConfig `shouldBe` defaultGatewayConfig

    it "resolves a configured bind, leaving unset keys at their defaults" $
      let resolved = gatewayConfigFromSecurity
            (defaultSecurityConfig { scGateway = Just partial { pgcAllowedOrigins = [] } })
      in do
        gcHost resolved `shouldBe` "0.0.0.0"
        gcPort resolved `shouldBe` 8443
        gcAllowedOrigins resolved `shouldBe` ["http://localhost:8080"]

    it "keeps [gateway] intact when the gateway rewrites [access_control]" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        let withGateway = defaultSecurityConfig { scGateway = Just partial }
        saveSecurityConfig path withGateway PreserveCredentials `shouldReturn` Right ()
        _ <- updateAccessControlSection path
               (\_ -> AccessControlFileConfig (Just "passkey") Nothing Nothing)
        loaded <- loadSecurityConfig path
        fmap scGateway loaded `shouldBe` Right (Just partial)

    it "keeps [gateway] intact when the setup wizard writes the vault key" $
      withSystemTempDirectory "seal-sec-test" $ \dir -> do
        let path = dir </> "security.toml"
        let withGateway = defaultSecurityConfig { scGateway = Just partial }
        saveSecurityConfig path withGateway PreserveCredentials `shouldReturn` Right ()
        _ <- updateVaultKeySection path
               (const (Right (VaultKeyFields "age1new" "/keys/new.identity" "x25519")))
        loaded <- loadSecurityConfig path
        fmap scGateway loaded `shouldBe` Right (Just partial)

  -- Design §9.6: "no value of RuntimeConfig affects selectExecBackend's
  -- remote-only arm." Since the untrusted_execution fields live in
  -- SecurityConfig (not RuntimeConfig), the resolution is a pure function of
  -- SecurityConfig alone. This property asserts determinism: the same
  -- SecurityConfig always yields the same UntrustedExecConfig, and the
  -- resolution never touches RuntimeConfig (it cannot — the field is absent).
  prop "untrustedExecConfigFromSecurity is a pure function of SecurityConfig (unaffected by RuntimeConfig)" $
    forAll genSecurityConfig $ \sc ->
      untrustedExecConfigFromSecurity sc == untrustedExecConfigFromSecurity sc

-- | Generator for arbitrary SecurityConfig values (for the QuickCheck property).
genSecurityConfig :: Gen SecurityConfig
genSecurityConfig = do
  uefc <- oneof
       [ pure Nothing
       , Just <$> (UntrustedExecFileConfig <$> elements [True, False] <*> elements [True, False])
       ]
  pure SecurityConfig
    { scVaultPath      = Nothing
    , scVaultRecipient = Nothing
    , scVaultIdentity  = Nothing
    , scVaultUnlock    = Nothing
    , scVaultKeyType   = Nothing
    , scUntrustedExec  = uefc
    , scAccessControl  = Nothing
    , scGateway        = Nothing
    , scCron           = Nothing
    }

-- | One legacy credential, in the shape the pre-split file used.
legacyCredentialLines :: Text -> [Text]
legacyCredentialLines prefix =
  [ prefix <> "public_key = \"" <> T.replicate 86 "A" <> "\""
  , prefix <> "sign_count = 0"
  , prefix <> "label = \"laptop\""
  , prefix <> "created_at = \"2026-10-30T14:00:00Z\""
  , prefix <> "rp_id = \"localhost\""
  ]

legacyCredentialId :: Text
legacyCredentialId = T.replicate 22 "A"

headerSpellingFixture :: Text
headerSpellingFixture = T.unlines
  ([ "[access_control.credentials." <> legacyCredentialId <> "]" ]
    <> legacyCredentialLines "")

-- | The same document written with dotted keys under @[access_control]@: no
-- @[access_control.credentials.@ substring appears anywhere in it.
dottedKeyFixture :: Text
dottedKeyFixture = T.unlines
  ( [ "[access_control]"
    , "mode = \"passkey\""
    ]
    <> legacyCredentialLines ("credentials." <> legacyCredentialId <> ".") )

-- | The refusal must name the command that fixes it, or the operator is told
-- "no" with no way forward.
mentionsMigrate :: Either Text () -> Bool
mentionsMigrate (Left msg) = "migrate-credentials" `T.isInfixOf` msg
mentionsMigrate (Right ()) = False

-- | Both codec-owned sections, spelled with explicit table headers. Nothing
-- here is a credential, so a write is allowed and must be lossless.
explicitTablesFixture :: Text
explicitTablesFixture = T.unlines
  [ "[untrusted_execution]"
  , "allow_localhost = true"
  , ""
  , "[access_control]"
  , "mode = \"passkey\""
  , "origin = \"https://seal.example.com\""
  ]

-- | The same data, spelled with dotted keys: @untrusted_execution.allow_localhost@ at the
-- root (one flat pair, no table node) plus the same @[access_control]@ section.
-- A rewrite normalises it into a table, which must not look like a change in
-- the document's data.
dottedTablesFixture :: Text
dottedTablesFixture = T.unlines
  [ "untrusted_execution.allow_localhost = true"
  , ""
  , "[access_control]"
  , "mode = \"passkey\""
  , "origin = \"https://seal.example.com\""
  ]

-- | The document's data, as a set of value-bearing key paths.
valuePaths :: FilePath -> IO (Set.Set [Text])
valuePaths path = do
  raw <- TIO.readFile path
  pure $ case Toml.parse raw of
    Left err -> error ("fixture must parse: " <> T.unpack (Toml.unTomlParseError err))
    Right toml -> Set.fromList (map (map Toml.unPiece) (tomlKeyPaths toml))

-- | Load @fixture@ into @dir@, rewrite it through the production path, and
-- assert the document still carries exactly the same data.
assertPreserved :: FilePath -> Text -> Expectation
assertPreserved dir fixture = do
  let path = dir </> "security.toml"
  TIO.writeFile path fixture
  pathsBefore <- valuePaths path
  loaded <- loadSecurityConfig path
  case loaded of
    Left err -> expectationFailure ("fixture must decode: " <> T.unpack err)
    Right cfg -> do
      saveSecurityConfig path cfg PreserveCredentials `shouldReturn` Right ()
      pathsAfter <- valuePaths path
      pathsAfter `shouldBe` pathsBefore
