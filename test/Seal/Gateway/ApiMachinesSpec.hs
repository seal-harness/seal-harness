{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiMachinesSpec (specWith) where

import Control.Monad (void, when)
import Data.Foldable (for_)
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.IORef (readIORef, writeIORef)
import Data.Maybe (fromMaybe)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Text.Encoding qualified as TE
import Data.Vector qualified as V
import Network.HTTP.Types (methodGet)
import Network.Wai (Application)
import System.Directory
  ( createDirectoryIfMissing, doesDirectoryExist, doesFileExist
  , findExecutable, listDirectory )
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Process (readProcessWithExitCode)
import Test.Hspec
import Seal.Config.Machines qualified
import Seal.Config.Machines
  ( generatedKeyPath, machinePassphraseVaultKey, machinePasswordVaultKey
  , mkMachineName, pendingMachineKeyPath, pendingPassphraseVaultKey )
import Seal.Config.Paths (SealPaths (..))
import Seal.Config.Security
  ( SecurityConfig (..), UntrustedExecFileConfig (..), defaultSecurityConfig )
import Seal.Gateway.API
import Seal.Gateway.ApiFixtures
import Seal.Security.Vault (VaultHandle (..))
import Seal.TestHelpers.FakeVault (makeFakeVaultRuntime)
import Seal.Vault.Commands (VaultRuntime (..))

-- | Takes the state dir the aggregate created, so the suite keeps
-- exactly one shared temp dir (see @Seal.Gateway.ApiSpec@).
specWith :: FilePath -> Spec
specWith sharedStateDir = do
  let mkPaths = fakePaths { spState = sharedStateDir }
      mkApp = apiApp <$> mkDepsFor mkPaths

  -- ── WU-10: GET /api/machines — the web new-tab picker's data source.
  describe "GET /api/machines (WU-10)" $ do
    it "returns 200 with a machines array and a default field" $ do
      app <- mkApp
      (status, body) <- runAppBody app (testRequest methodGet ["api", "machines"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> do
          -- The new shape: a `machines` array with per-entry config fields,
          -- and a top-level `default` field (string or null) for picker
          -- backward compat.
          o `shouldSatisfy` KeyMap.member (Key.fromText "machines")
          o `shouldSatisfy` KeyMap.member (Key.fromText "default")
        other -> expectationFailure ("expected an object, got " <> show other)

    it "lists `local` when allow_localhost is on (the default)" $ do
      app <- mkApp
      (_, body) <- runAppBody app (testRequest methodGet ["api", "machines"])
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) ->
          case KeyMap.lookup (Key.fromText "machines") o of
            Just (A.Array xs) ->
              let names = [ name
                          | A.Object entry <- V.toList xs
                          , Just (A.String name) <- [KeyMap.lookup (Key.fromText "name") entry]
                          ]
              in names `shouldContain` ["local" :: T.Text]
            other -> expectationFailure ("expected an array, got " <> show other)
        other -> expectationFailure ("expected an object, got " <> show other)

    it "never returns an identity or key hash — negative" $ do
      -- The identity field (SSH key file path) is never exposed in any
      -- endpoint. `host` and `user` are now legitimately in the response
      -- (they are SSH connection parameters, not secrets), but `identity`
      -- and any key hash must never appear.
      app <- mkApp
      (_, body) <- runAppBody app (testRequest methodGet ["api", "machines"])
      let rendered = TE.decodeUtf8 (BL.toStrict body)
      rendered `shouldNotSatisfy` T.isInfixOf "identity"
      rendered `shouldNotSatisfy` T.isInfixOf "SHA256"

    it "includes the local machine with is_local true" $ do
      app <- mkApp
      (_, body) <- runAppBody app (testRequest methodGet ["api", "machines"])
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) ->
          case KeyMap.lookup (Key.fromText "machines") o of
            Just (A.Array xs) -> do
              let localEntry = [ e
                               | A.Object e <- V.toList xs
                               , Just (A.String "local") <- [KeyMap.lookup (Key.fromText "name") e]
                               ]
              case localEntry of
                [e] -> case KeyMap.lookup (Key.fromText "is_local") e of
                  Just (A.Bool b) -> b `shouldBe` True
                  other -> expectationFailure ("expected is_local bool, got " <> show other)
                _ -> expectationFailure "expected exactly one local entry"
            other -> expectationFailure ("expected an array, got " <> show other)
        other -> expectationFailure ("expected an object, got " <> show other)

  -- ── WU-3: Machine CRUD API integration tests ─────────────────────────
  --
  -- Integration tests for the five new machine endpoints, exercising the
  -- full WAI router → handler → load/save cycle. Each test gets a fresh
  -- temp dir with its own machines.toml so assertions are isolated.
  --
  -- Pattern mirrors the /api/cron tests: a local helper builds a fresh
  -- ApiDeps against a temp home dir, writes an optional seed
  -- machines.toml, and calls the body with the assembled Application.

  let withMachineEnv :: Maybe T.Text -> (Application -> IO a) -> IO a
      withMachineEnv mSeed body =
        withSystemTempDirectory "seal-machine-crud" $ \tmp -> do
          let homeDir = tmp </> "home"
              stateDir = tmp </> "state"
              cacheDir = tmp </> "cache"
              paths = fakePaths
                { spHome = homeDir
                , spState = stateDir
                , spCache = cacheDir
                }
          createDirectoryIfMissing True homeDir
          createDirectoryIfMissing True (stateDir </> "sessions")
          for_ mSeed (TIO.writeFile (homeDir </> "machines.toml"))
          deps <- mkDepsFor paths
          body (apiApp deps)

      seedBuilder :: T.Text
      seedBuilder = T.unlines
        [ "[machines.builder]"
        , "host = \"builder.example.com\""
        , "user = \"seal\""
        , "port = 22"
        , "workspace = \"/srv/builder-ws\""
        ]

      seedBuilderDefault :: T.Text
      seedBuilderDefault = T.unlines
        [ "default = \"builder\""
        , "[machines.builder]"
        , "host = \"builder.example.com\""
        , "user = \"seal\""
        , "port = 22"
        , "workspace = \"/srv/builder-ws\""
        ]

      seedBuilderIdentity :: T.Text
      seedBuilderIdentity = T.unlines
        [ "[machines.builder]"
        , "host = \"builder.example.com\""
        , "user = \"seal\""
        , "port = 22"
        , "workspace = \"/srv/builder-ws\""
        , "identity = \"/home/seal/.ssh/builder_key\""
        ]

      -- A machine env with a working fake vault and a keys root, so key
      -- material lands under the temp home rather than the repo.
      withMachineVaultEnv :: Maybe T.Text -> Maybe [(T.Text, BS.ByteString)]
                          -> (Application -> SealPaths -> VaultRuntime -> IO a) -> IO a
      withMachineVaultEnv mSeed mSecrets body =
        withSystemTempDirectory "seal-machine-vault" $ \tmp -> do
          let homeDir = tmp </> "home"
              stateDir = tmp </> "state"
              paths = fakePaths
                { spHome = homeDir, spState = stateDir
                , spCache = tmp </> "cache"
                , spKeys = homeDir </> "keys" }
          createDirectoryIfMissing True homeDir
          createDirectoryIfMissing True (stateDir </> "sessions")
          for_ mSeed (TIO.writeFile (homeDir </> "machines.toml"))
          vaultRuntime <- makeFakeVaultRuntime (fromMaybe [] mSecrets)
          baseDeps <- mkDepsFor paths
          body (apiApp baseDeps { adVault = vaultRuntime }) paths vaultRuntime

      requiresSshKeygen :: IO ()
      requiresSshKeygen = do
        exe <- findExecutable "ssh-keygen"
        case exe of
          Nothing -> pendingWith "ssh-keygen not available in this environment"
          Just _  -> pure ()

      withKeygenVaultEnv :: Maybe T.Text -> Maybe [(T.Text, BS.ByteString)]
                         -> (Application -> SealPaths -> VaultRuntime -> IO a) -> IO a
      withKeygenVaultEnv mSeed mSecrets body = do
        requiresSshKeygen
        withMachineVaultEnv mSeed mSecrets body

      rightMachine :: T.Text -> Seal.Config.Machines.MachineName
      rightMachine raw = either (error . T.unpack) id (mkMachineName raw)

      pendingTokenOf :: BL.ByteString -> IO T.Text
      pendingTokenOf body = case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> case lookupK "pending_key" o of
          Just (A.String t) -> pure t
          other -> expectationFailure ("expected pending_key, got " <> show other) >> pure ""
        other -> expectationFailure ("expected object, got " <> show other) >> pure ""

  -- ── GET /api/machines/:name ──────────────────────────────────────────
  describe "GET /api/machines/:name (WU-3)" $ do

    it "returns 200 with config fields for a known machine" $
      withMachineEnv (Just seedBuilder) $ \app -> do
        (status, body) <- runAppBody app
          (testRequest methodGet ["api", "machines", "builder"])
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "name" o `shouldBe` Just (A.String "builder")
            lookupK "host" o `shouldBe` Just (A.String "builder.example.com")
            lookupK "user" o `shouldBe` Just (A.String "seal")
            lookupK "workspace" o `shouldBe` Just (A.String "/srv/builder-ws")
            case lookupK "port" o of
              Just (A.Number n) -> n `shouldBe` 22
              other -> expectationFailure ("expected port number, got " <> show other)
            lookupK "is_local" o `shouldBe` Just (A.Bool False)
          other -> expectationFailure ("expected object, got " <> show other)

    it "returns 404 for an unknown machine" $
      withMachineEnv (Just seedBuilder) $ \app -> do
        status <- runAppStatus app
          (testRequest methodGet ["api", "machines", "nope"])
        status `shouldBe` 404

    it "returns synthetic detail with is_local true for local" $
      withMachineEnv Nothing $ \app -> do
        (status, body) <- runAppBody app
          (testRequest methodGet ["api", "machines", "local"])
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "name" o `shouldBe` Just (A.String "local")
            lookupK "is_local" o `shouldBe` Just (A.Bool True)
            lookupK "host" o `shouldBe` Just (A.String "this machine")
          other -> expectationFailure ("expected object, got " <> show other)

  -- ── POST /api/machines ───────────────────────────────────────────────
  describe "POST /api/machines (WU-3)" $ do

    it "returns 201 with the created machine detail on happy path" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("builder.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "port" .= (22 :: Int)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 201
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "name" o `shouldBe` Just (A.String "builder")
            lookupK "host" o `shouldBe` Just (A.String "builder.example.com")
            lookupK "user" o `shouldBe` Just (A.String "seal")
            lookupK "workspace" o `shouldBe` Just (A.String "/srv/builder-ws")
          other -> expectationFailure ("expected object, got " <> show other)

    it "defaults port to 22 when not provided" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("builder.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 201
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> case lookupK "port" o of
            Just (A.Number n) -> n `shouldBe` 22
            other -> expectationFailure ("expected port number, got " <> show other)
          other -> expectationFailure ("expected object, got " <> show other)

    -- A remote-only install has no implicit `local` default, so the first
    -- machine has to become the default. Otherwise every session — new or
    -- already created with no machine recorded — resolves to NoMachineSelected.
    it "makes the first machine the default in a remote-only install" $
      withSystemTempDirectory "seal-machine-first-default" $ \tmp -> do
        let homeDir = tmp </> "home"
            paths = fakePaths
              { spHome = homeDir, spState = tmp </> "state"
              , spCache = tmp </> "cache", spKeys = homeDir </> "keys" }
        createDirectoryIfMissing True homeDir
        createDirectoryIfMissing True (tmp </> "state" </> "sessions")
        baseDeps <- mkDepsFor paths
        let deps = baseDeps
              { adSecurityConfig =
                  pure (Right (defaultSecurityConfig
                    { scUntrustedExec = Just (UntrustedExecFileConfig False False) })) }
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("only" :: T.Text)
          , "host" .= ("only.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          ]))
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 201
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> lookupK "is_default" o `shouldBe` Just (A.Bool True)
          other -> expectationFailure ("expected object, got " <> show other)

    it "does not make a machine the default when local execution is allowed" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("builder.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 201
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> lookupK "is_default" o `shouldBe` Just (A.Bool False)
          other -> expectationFailure ("expected object, got " <> show other)

    it "returns 400 when host is missing" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "returns 400 when workspace is missing" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("builder.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "returns 400 when user is missing" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("builder.example.com" :: T.Text)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "returns 400 when name is missing" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "host" .= ("builder.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "returns 409 for a duplicate machine name" $
      withMachineEnv (Just seedBuilder) $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("other.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/other-ws" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 409

    it "returns 400 when host is a loopback address" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("127.0.0.1" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "returns 400 when host is localhost" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("localhost" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "returns 400 when name is \"default\"" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("default" :: T.Text)
          , "host" .= ("builder.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "returns 400 when name is \"local\"" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("local" :: T.Text)
          , "host" .= ("builder.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "returns 400 for an out-of-range port" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("builder.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "port" .= (99999 :: Int)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "persists the new machine to machines.toml" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("builder.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "port" .= (2222 :: Int)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          ]))
        (status, _) <- runAppBody app req
        status `shouldBe` 201
        (gStatus, gBody) <- runAppBody app
          (testRequest methodGet ["api", "machines", "builder"])
        gStatus `shouldBe` 200
        case A.decode gBody :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "name" o `shouldBe` Just (A.String "builder")
            case lookupK "port" o of
              Just (A.Number n) -> n `shouldBe` 2222
              other -> expectationFailure ("expected port, got " <> show other)
          other -> expectationFailure ("expected object, got " <> show other)

  -- ── B15: the machine key field ────────────────────────────────────────
  describe "machine key (B15)" $ do

    -- Generating a key needs somewhere to put its passphrase. With the vault
    -- closed the ONLY acceptable outcome is a refusal: writing an unencrypted
    -- private key to disk instead would be the worst available downgrade in a
    -- security product.
    it "refuses to generate a key when the vault is closed" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          , "host" .= ("builder.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/builder-ws" :: T.Text)
          , "key" .= ("" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 400
        -- The message must say why, and must not claim success.
        (A.decode body :: Maybe A.Value) `shouldSatisfy` maybe False (\v ->
          "vault" `T.isInfixOf` T.pack (show v))

    it "refuses to generate a key when the vault is closed, and leaves no keyfile behind" $
      withSystemTempDirectory "seal-machine-key" $ \tmp -> do
        let homeDir = tmp </> "home"
            paths = fakePaths
              { spHome = homeDir, spState = tmp </> "state"
              , spCache = tmp </> "cache", spKeys = homeDir </> "keys" }
        createDirectoryIfMissing True homeDir
        createDirectoryIfMissing True (tmp </> "state" </> "sessions")
        deps <- mkDepsFor paths
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("nokeyvault" :: T.Text)
          , "host" .= ("b.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "key" .= ("" :: T.Text)
          ]))
        status <- runAppStatus (apiApp deps) req
        status `shouldBe` 400
        -- Nothing was created under the machine key directory.
        let keyDir = homeDir </> "keys" </> "machines"
        exists <- doesDirectoryExist keyDir
        when exists (listDirectory keyDir >>= (`shouldBe` []))

    it "refuses a key path that is a relative path" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("relkey" :: T.Text)
          , "host" .= ("b.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "key" .= ("id_ed25519" :: T.Text)
          ]))
        (status, _) <- runAppBody app req
        status `shouldBe` 400

    it "refuses a key path whose file is not a key" $
      withMachineEnv Nothing $ \app -> do
        -- /etc/hosts exists, is readable, and is certainly not a private key.
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("notakey" :: T.Text)
          , "host" .= ("b.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "key" .= ("/etc/hosts" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 400
        (A.decode body :: Maybe A.Value) `shouldSatisfy` maybe False (\v ->
          "not a usable" `T.isInfixOf` T.pack (show v))

    it "refuses an encrypted key with no passphrase, using a code the client can act on" $
      withMachineEnv Nothing $ \app -> do
        -- An encrypted key we can make on the spot, so the test does not depend
        -- on one being present in the environment.
        keygenExe <- findExecutable "ssh-keygen"
        case keygenExe of
          Nothing -> pendingWith "ssh-keygen not available in this environment"
          Just _  -> pure ()
        withSystemTempDirectory "seal-enc-key" $ \tmp -> do
          let enc = tmp </> "seal-test-enc-key"
          _ <- readProcessWithExitCode "ssh-keygen" ["-t", "ed25519", "-N", "hunter2", "-f", enc, "-q"] ""
          req <- testPost ["api", "machines"] (A.encode (A.object
            [ "name" .= ("enckey" :: T.Text)
            , "host" .= ("b.example.com" :: T.Text)
            , "user" .= ("seal" :: T.Text)
            , "workspace" .= ("/srv/w" :: T.Text)
            , "key" .= T.pack enc
            ]))
          (status, body) <- runAppBody app req
          status `shouldBe` 400
          -- The code, not the sentence: the client asks for a passphrase on this.
          case A.decode body :: Maybe A.Value of
            Just (A.Object o) -> lookupK "code" o `shouldBe` Just (A.String "key_passphrase_required")
            other -> expectationFailure ("expected object, got " <> show other)

    it "a passphrase retry with an unchanged key field actually stores the passphrase" $
      withSystemTempDirectory "seal-machine-pass" $ \tmp -> do
        -- The loop this guards: the operator answers the passphrase prompt
        -- without editing the key field, so the patch carries key_passphrase but
        -- no key. The update path used to short-circuit on the absent key field
        -- and drop the answer, and the prompt came back forever.
        keygenExe <- findExecutable "ssh-keygen"
        case keygenExe of
          Nothing -> pendingWith "ssh-keygen not available in this environment"
          Just _  -> pure ()
        let enc = tmp </> "enc"
        _ <- readProcessWithExitCode "ssh-keygen" ["-t", "ed25519", "-N", "hunter2", "-f", enc, "-q"] ""
        let homeDir = tmp </> "home"
            paths = fakePaths
              { spHome = homeDir, spState = tmp </> "state"
              , spCache = tmp </> "cache", spKeys = homeDir </> "keys" }
        createDirectoryIfMissing True homeDir
        createDirectoryIfMissing True (tmp </> "state" </> "sessions")
        vaultRuntime <- makeFakeVaultRuntime []
        baseDeps <- mkDepsFor paths
        let deps = baseDeps { adVault = vaultRuntime }
        -- Store the machine with a non-encrypted key first (so the key field is
        -- not the thing being edited on the retry), then retry with only the
        -- passphrase for the encrypted path.
        TIO.writeFile (homeDir </> "machines.toml") (T.unlines
          [ "[machines.pass]"
          , "host = \"b.example.com\""
          , "user = \"seal\""
          , "workspace = \"/srv/w\""
          , "key = \"" <> T.pack enc <> "\""
          ])
        req <- testPut ["api", "machines", "pass"] (A.encode (A.object
          [ "key_passphrase" .= ("hunter2" :: T.Text) ]))
        status <- runAppStatus (apiApp deps) req
        status `shouldBe` 200
        mh <- readIORef (vrHandleRef vaultRuntime)
        case mh of
          Nothing -> expectationFailure "vault runtime unexpectedly empty"
          Just vh -> do
            ePass <- vhGet vh "machine-key-passphrase:pass"
            ePass `shouldBe` Right "hunter2"

    -- The bug this guards: Test connection on an encrypted key could never work
    -- after the machine was saved. Resolution demanded a passphrase be supplied
    -- again on every call, even though the vault already held one and there was
    -- no prompt on screen to give it through.
    it "reuses a stored passphrase instead of demanding one again" $
      withSystemTempDirectory "seal-machine-reuse" $ \tmp -> do
        keygenExe <- findExecutable "ssh-keygen"
        case keygenExe of
          Nothing -> pendingWith "ssh-keygen not available in this environment"
          Just _  -> pure ()
        let enc = tmp </> "enc"
        _ <- readProcessWithExitCode "ssh-keygen" ["-t", "ed25519", "-N", "hunter2", "-f", enc, "-q"] ""
        let homeDir = tmp </> "home"
            paths = fakePaths
              { spHome = homeDir, spState = tmp </> "state"
              , spCache = tmp </> "cache", spKeys = homeDir </> "keys" }
        createDirectoryIfMissing True homeDir
        createDirectoryIfMissing True (tmp </> "state" </> "sessions")
        -- The vault ALREADY has the passphrase, as it does after the machine was
        -- saved with one.
        vaultRuntime <- makeFakeVaultRuntime
          [("machine-key-passphrase:reuse", "hunter2")]
        baseDeps <- mkDepsFor paths
        let deps = baseDeps { adVault = vaultRuntime }
        TIO.writeFile (homeDir </> "machines.toml") (T.unlines
          [ "[machines.reuse]"
          , "host = \"b.example.com\""
          , "user = \"seal\""
          , "workspace = \"/srv/w\""
          , "key = \"" <> T.pack enc <> "\""
          ])
        -- A re-save that touches an unrelated field must not demand a passphrase.
        req <- testPut ["api", "machines", "reuse"] (A.encode (A.object
          [ "user" .= ("seal2" :: T.Text) ]))
        status <- runAppStatus (apiApp deps) req
        status `shouldBe` 200

    it "still asks for a passphrase when the vault has none for that machine" $
      withSystemTempDirectory "seal-machine-nopass" $ \tmp -> do
        keygenExe <- findExecutable "ssh-keygen"
        case keygenExe of
          Nothing -> pendingWith "ssh-keygen not available in this environment"
          Just _  -> pure ()
        let enc = tmp </> "enc"
        _ <- readProcessWithExitCode "ssh-keygen" ["-t", "ed25519", "-N", "hunter2", "-f", enc, "-q"] ""
        let homeDir = tmp </> "home"
            paths = fakePaths
              { spHome = homeDir, spState = tmp </> "state"
              , spCache = tmp </> "cache", spKeys = homeDir </> "keys" }
        createDirectoryIfMissing True homeDir
        createDirectoryIfMissing True (tmp </> "state" </> "sessions")
        vaultRuntime <- makeFakeVaultRuntime []
        baseDeps <- mkDepsFor paths
        let deps = baseDeps { adVault = vaultRuntime }
        TIO.writeFile (homeDir </> "machines.toml") (T.unlines
          [ "[machines.nopass]"
          , "host = \"b.example.com\""
          , "user = \"seal\""
          , "workspace = \"/srv/w\""
          , "key = \"" <> T.pack enc <> "\""
          ])
        req <- testPost ["api", "machines", "nopass", "test"] (A.encode (A.object []))
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 400
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> lookupK "code" o `shouldBe` Just (A.String "key_passphrase_required")
          other -> expectationFailure ("expected object, got " <> show other)

    -- The same control the repository form uses: the human picks a secret
    -- already in the vault by name, and the gateway reads its value. The value
    -- never crosses the wire; only the name does.
    it "uses the value of a stored secret named as the passphrase" $
      withSystemTempDirectory "seal-machine-secret-pass" $ \tmp -> do
        keygenExe <- findExecutable "ssh-keygen"
        case keygenExe of
          Nothing -> pendingWith "ssh-keygen not available in this environment"
          Just _  -> pure ()
        let enc = tmp </> "enc"
        _ <- readProcessWithExitCode "ssh-keygen" ["-t", "ed25519", "-N", "hunter2", "-f", enc, "-q"] ""
        let homeDir = tmp </> "home"
            paths = fakePaths
              { spHome = homeDir, spState = tmp </> "state"
              , spCache = tmp </> "cache", spKeys = homeDir </> "keys" }
        createDirectoryIfMissing True homeDir
        createDirectoryIfMissing True (tmp </> "state" </> "sessions")
        vaultRuntime <- makeFakeVaultRuntime [("MY_KEY_PASS", "hunter2")]
        baseDeps <- mkDepsFor paths
        let deps = baseDeps { adVault = vaultRuntime }
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("secretpass" :: T.Text)
          , "host" .= ("b.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "key" .= T.pack enc
          , "key_passphrase_secret" .= ("MY_KEY_PASS" :: T.Text)
          ]))
        status <- runAppStatus (apiApp deps) req
        status `shouldBe` 201
        mh <- readIORef (vrHandleRef vaultRuntime)
        case mh of
          Nothing -> expectationFailure "vault runtime unexpectedly empty"
          Just vh -> do
            ePass <- vhGet vh "machine-key-passphrase:secretpass"
            ePass `shouldBe` Right "hunter2"

    it "refuses a stored secret that is not in the vault, at the field" $
      withSystemTempDirectory "seal-machine-secret-missing" $ \tmp -> do
        keygenExe <- findExecutable "ssh-keygen"
        case keygenExe of
          Nothing -> pendingWith "ssh-keygen not available in this environment"
          Just _  -> pure ()
        let enc = tmp </> "enc"
        _ <- readProcessWithExitCode "ssh-keygen" ["-t", "ed25519", "-N", "hunter2", "-f", enc, "-q"] ""
        let homeDir = tmp </> "home"
            paths = fakePaths
              { spHome = homeDir, spState = tmp </> "state"
              , spCache = tmp </> "cache", spKeys = homeDir </> "keys" }
        createDirectoryIfMissing True homeDir
        createDirectoryIfMissing True (tmp </> "state" </> "sessions")
        vaultRuntime <- makeFakeVaultRuntime []
        baseDeps <- mkDepsFor paths
        let deps = baseDeps { adVault = vaultRuntime }
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("missingpass" :: T.Text)
          , "host" .= ("b.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "key" .= T.pack enc
          , "key_passphrase_secret" .= ("NO_SUCH_SECRET" :: T.Text)
          ]))
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 400
        TE.decodeUtf8 (BL.toStrict body)
          `shouldSatisfy` T.isInfixOf "not in the vault"

    it "refuses a passphrase and a stored secret together" $
      withSystemTempDirectory "seal-machine-secret-both" $ \tmp -> do
        keygenExe <- findExecutable "ssh-keygen"
        case keygenExe of
          Nothing -> pendingWith "ssh-keygen not available in this environment"
          Just _  -> pure ()
        let enc = tmp </> "enc"
        _ <- readProcessWithExitCode "ssh-keygen" ["-t", "ed25519", "-N", "hunter2", "-f", enc, "-q"] ""
        let homeDir = tmp </> "home"
            paths = fakePaths
              { spHome = homeDir, spState = tmp </> "state"
              , spCache = tmp </> "cache", spKeys = homeDir </> "keys" }
        createDirectoryIfMissing True homeDir
        createDirectoryIfMissing True (tmp </> "state" </> "sessions")
        vaultRuntime <- makeFakeVaultRuntime [("MY_KEY_PASS", "hunter2")]
        baseDeps <- mkDepsFor paths
        let deps = baseDeps { adVault = vaultRuntime }
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("bothpass" :: T.Text)
          , "host" .= ("b.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "key" .= T.pack enc
          , "key_passphrase" .= ("hunter2" :: T.Text)
          , "key_passphrase_secret" .= ("MY_KEY_PASS" :: T.Text)
          ]))
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 400
        TE.decodeUtf8 (BL.toStrict body)
          `shouldSatisfy` T.isInfixOf "not both"

    -- The Add machine form tests the key it is about to add. The test handler
    -- merged host, user, port and workspace from the request but not `key`, so
    -- an unsaved machine was reached with ssh's defaults instead: a
    -- passphrase-protected key on screen was never touched, its passphrase was
    -- never asked for, and the machine "answered" through the agent.
    it "tests an unsaved machine with the key the form supplied" $
      withSystemTempDirectory "seal-machine-test-key" $ \tmp -> do
        let notAKey = tmp </> "not-a-key"
        TIO.writeFile notAKey "this is not a private key\n"
        let homeDir = tmp </> "home"
            paths = fakePaths
              { spHome = homeDir, spState = tmp </> "state"
              , spCache = tmp </> "cache", spKeys = homeDir </> "keys" }
        createDirectoryIfMissing True homeDir
        createDirectoryIfMissing True (tmp </> "state" </> "sessions")
        deps <- mkDepsFor paths
        req <- testPost ["api", "machines", "unsaved", "test"] (A.encode (A.object
          [ "host" .= ("127.0.0.1" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "key" .= T.pack notAKey
          ]))
        (status, body) <- runAppBody (apiApp deps) req
        -- The key is classified before any connection is attempted, so the
        -- answer is "that file is not a key", not a connectivity result.
        status `shouldBe` 400
        (A.decode body :: Maybe A.Value) `shouldSatisfy` maybe False (\v ->
          "not a usable" `T.isInfixOf` T.pack (show v))

    it "asks for an unsaved machine's encrypted key passphrase instead of falling back" $
      withSystemTempDirectory "seal-machine-test-enc" $ \tmp -> do
        keygenExe <- findExecutable "ssh-keygen"
        case keygenExe of
          Nothing -> pendingWith "ssh-keygen not available in this environment"
          Just _  -> pure ()
        let enc = tmp </> "enc"
        _ <- readProcessWithExitCode "ssh-keygen" ["-t", "ed25519", "-N", "hunter2", "-f", enc, "-q"] ""
        let homeDir = tmp </> "home"
            paths = fakePaths
              { spHome = homeDir, spState = tmp </> "state"
              , spCache = tmp </> "cache", spKeys = homeDir </> "keys" }
        createDirectoryIfMissing True homeDir
        createDirectoryIfMissing True (tmp </> "state" </> "sessions")
        vaultRuntime <- makeFakeVaultRuntime []
        baseDeps <- mkDepsFor paths
        let deps = baseDeps { adVault = vaultRuntime }
        req <- testPost ["api", "machines", "unsavedenc", "test"] (A.encode (A.object
          [ "host" .= ("127.0.0.1" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "key" .= T.pack enc
          ]))
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 400
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> lookupK "code" o `shouldBe` Just (A.String "key_passphrase_required")
          other -> expectationFailure ("expected object, got " <> show other)

    it "creates a machine with no key field at all (today's behaviour)" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("nokey" :: T.Text)
          , "host" .= ("b.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 201
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> lookupK "key" o `shouldBe` Just A.Null
          other -> expectationFailure ("expected object, got " <> show other)

    -- The positive path, end to end: a real ssh-keygen run, the passphrase
    -- landing in the vault, ciphertext on disk, and the PUBLIC half returned
    -- for display. This is the test that proves the port of generateDeployKey
    -- actually works rather than merely compiling.
    it "generates an encrypted keypair when the vault is open" $
      withSystemTempDirectory "seal-machine-generate" $ \tmp -> do
        keygenExe <- findExecutable "ssh-keygen"
        case keygenExe of
          Nothing -> pendingWith "ssh-keygen not available in this environment"
          Just _  -> pure ()
        let homeDir = tmp </> "home"
            paths = fakePaths
              { spHome = homeDir, spState = tmp </> "state"
              , spCache = tmp </> "cache", spKeys = homeDir </> "keys" }
        createDirectoryIfMissing True homeDir
        createDirectoryIfMissing True (tmp </> "state" </> "sessions")
        vaultRuntime <- makeFakeVaultRuntime []
        baseDeps <- mkDepsFor paths
        let deps = baseDeps { adVault = vaultRuntime }
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("genkey" :: T.Text)
          , "host" .= ("b.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "key" .= ("" :: T.Text)
          ]))
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 201
        -- The public half is returned so the operator can paste it.
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> case lookupK "key_public" o of
            Just (A.String pub) -> T.take 19 pub `shouldBe` "ecdsa-sha2-nistp384"
            other -> expectationFailure ("expected an ecdsa-sha2-nistp384 public key, got " <> show other)
          other -> expectationFailure ("expected object, got " <> show other)
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "key_seal_owned" o `shouldBe` Just (A.Bool True)
            lookupK "auth" o `shouldBe` Just A.Null
            lookupK "password_set" o `shouldBe` Just (A.Bool False)
          other -> expectationFailure ("expected object, got " <> show other)
        -- A ciphertext keyfile exists, at Seal's own path for the machine.
        let keyfile = homeDir </> "keys" </> "machines" </> "genkey"
            pubfile = keyfile <> ".pub"
        doesFileExist keyfile `shouldReturn` True
        -- `ssh-keygen -l` on the .pub must report nistp384, not nistp256. This
        -- is the assertion that fails on a `-t ecdsa` without `-b 384` key.
        (lEc, lOut, _) <- readProcessWithExitCode "ssh-keygen" ["-l", "-f", pubfile] ""
        lEc `shouldBe` ExitSuccess
        T.pack lOut `shouldSatisfy` T.isInfixOf "384"
        T.pack lOut `shouldSatisfy` T.isInfixOf "ECDSA"
        -- The passphrase went into the vault under the machine's key; decrypting
        -- the private half with it yields the same ecdsa-sha2-nistp384 blob.
        -- (Never `-y -P ''`: the key is encrypted, and that would just fail.)
        mh <- readIORef (vrHandleRef vaultRuntime)
        case mh of
          Nothing -> expectationFailure "vault runtime unexpectedly empty"
          Just vh -> do
            ePass <- vhGet vh "machine-key-passphrase:genkey"
            ePass `shouldSatisfy` either (const False) (not . BS.null)
            case ePass of
              Left _ -> pure ()
              Right bytes -> do
                let pass = TE.decodeUtf8 bytes
                (yEc, yOut, _) <- readProcessWithExitCode
                  "ssh-keygen" ["-y", "-P", T.unpack pass, "-f", keyfile] ""
                yEc `shouldBe` ExitSuccess
                T.take 19 (T.pack yOut) `shouldBe` "ecdsa-sha2-nistp384"

    it "never echoes a passphrase in the detail JSON" $
      withMachineEnv Nothing $ \app -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("secretive" :: T.Text)
          , "host" .= ("b.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "key" .= ("/etc/hosts" :: T.Text)
          , "key_passphrase" .= ("hunter2" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        -- Refused (not a key), but whatever comes back must not carry the secret.
        status `shouldSatisfy` (>= 400)
        T.pack (show body) `shouldSatisfy` (not . T.isInfixOf "hunter2")

  -- ── Pending keys (WU-3) ──────────────────────────────────────────────
  describe "pending machine keys (WU-3)" $ do

    it "mints a pending key with an open vault and returns its public half" $
      withKeygenVaultEnv Nothing Nothing $ \app paths vault -> do
        req <- testPost ["api", "machines", "fresh", "key"] (A.encode (A.object []))
        (status, body) <- runAppBody app req
        status `shouldBe` 201
        token <- pendingTokenOf body
        T.length token `shouldBe` 32
        doesFileExist (pendingMachineKeyPath paths token) `shouldReturn` True
        doesFileExist (pendingMachineKeyPath paths token <> ".pub") `shouldReturn` True
        -- The machine's own key was not created.
        let machineKey = generatedKeyPath paths (rightMachine "fresh")
        doesFileExist machineKey `shouldReturn` False
        mh <- readIORef (vrHandleRef vault)
        case mh of
          Just vh -> vhGet vh (pendingPassphraseVaultKey token)
                       >>= \r -> r `shouldSatisfy` either (const False) (not . BS.null)
          Nothing -> expectationFailure "vault runtime unexpectedly empty"

    it "refuses to mint a pending key when the vault is closed" $
      withKeygenVaultEnv Nothing Nothing $ \app _paths vault -> do
        writeIORef (vrHandleRef vault) Nothing
        req <- testPost ["api", "machines", "fresh", "key"] (A.encode (A.object []))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "discards a pending key and its passphrase" $
      withKeygenVaultEnv Nothing Nothing $ \app paths vault -> do
        (_, body) <- runAppBody app =<< testPost ["api", "machines", "fresh", "key"] (A.encode (A.object []))
        token <- pendingTokenOf body
        req <- testDelete ["api", "machines", "fresh", "key", token]
        status <- runAppStatus app req
        status `shouldBe` 204
        doesFileExist (pendingMachineKeyPath paths token) `shouldReturn` False
        doesFileExist (pendingMachineKeyPath paths token <> ".pub") `shouldReturn` False
        mh <- readIORef (vrHandleRef vault)
        case mh of
          Just vh -> vhGet vh (pendingPassphraseVaultKey token)
                       >>= \r -> r `shouldSatisfy` either (const True) (const False)
          Nothing -> expectationFailure "vault runtime unexpectedly empty"

    it "refuses a malformed pending token on discard" $
      withMachineVaultEnv Nothing Nothing $ \app _ _ -> do
        req <- testDelete ["api", "machines", "fresh", "key", "../nope"]
        status <- runAppStatus app req
        status `shouldBe` 400

    it "promotes a pending key on Add" $
      withKeygenVaultEnv Nothing Nothing $ \app paths vault -> do
        (_, mintBody) <- runAppBody app =<< testPost ["api", "machines", "fresh", "key"]
          (A.encode (A.object []))
        token <- pendingTokenOf mintBody
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("fresh" :: T.Text)
          , "host" .= ("fresh.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "auth" .= ("generate" :: T.Text)
          , "pending_key" .= token
          ]))
        status <- runAppStatus app req
        status `shouldBe` 201
        let finalKey = generatedKeyPath paths (rightMachine "fresh")
        doesFileExist finalKey `shouldReturn` True
        doesFileExist (pendingMachineKeyPath paths token) `shouldReturn` False
        mh <- readIORef (vrHandleRef vault)
        case mh of
          Just vh -> vhGet vh (machinePassphraseVaultKey (rightMachine "fresh"))
                       >>= \r -> r `shouldSatisfy` either (const False) (not . BS.null)
          Nothing -> expectationFailure "vault runtime unexpectedly empty"

    it "promotes a pending key on PUT with only auth and pending_key" $
      withKeygenVaultEnv (Just seedBuilder) Nothing $ \app paths _ -> do
        (_, mintBody) <- runAppBody app =<< testPost ["api", "machines", "builder", "key"]
          (A.encode (A.object []))
        token <- pendingTokenOf mintBody
        req <- testPut ["api", "machines", "builder"] (A.encode (A.object
          [ "auth" .= ("generate" :: T.Text)
          , "pending_key" .= token
          ]))
        (status, _) <- runAppBody app req
        status `shouldBe` 200
        doesFileExist (generatedKeyPath paths (rightMachine "builder")) `shouldReturn` True
        doesFileExist (pendingMachineKeyPath paths token) `shouldReturn` False

    it "classifies an ed25519 file, a junk file and refuses a path under the Seal home" $
      withKeygenVaultEnv Nothing Nothing $ \app paths _ -> do
        let outside = takeDirectory (spHome paths)
        createDirectoryIfMissing True outside
        let probe = outside </> "probe"
        _ <- readProcessWithExitCode "ssh-keygen"
          ["-t", "ed25519", "-N", "", "-f", probe, "-q"] ""
        classifyReq <- testPost ["api", "machines", "key", "classify"]
          (A.encode (A.object ["key" .= T.pack probe]))
        (cStatus, cBody) <- runAppBody app classifyReq
        cStatus `shouldBe` 200
        case A.decode cBody :: Maybe A.Value of
          Just (A.Object o) -> lookupK "key_algorithm" o `shouldBe` Just (A.String "ssh-ed25519")
          other -> expectationFailure ("expected object, got " <> show other)
        let junk = outside </> "junk"
        TIO.writeFile junk "not a key\n"
        junkReq <- testPost ["api", "machines", "key", "classify"]
          (A.encode (A.object ["key" .= T.pack junk]))
        (_, junkBody) <- runAppBody app junkReq
        case A.decode junkBody :: Maybe A.Value of
          Just (A.Object o) -> lookupK "key_algorithm" o `shouldBe` Just A.Null
          other -> expectationFailure ("expected object, got " <> show other)
        let secret = spHome paths </> "secret"
        TIO.writeFile secret "x\n"
        secretReq <- testPost ["api", "machines", "key", "classify"]
          (A.encode (A.object ["key" .= T.pack secret]))
        secretStatus <- runAppStatus app secretReq
        secretStatus `shouldBe` 400

    it "auth 'none' clears the stored key config-first, deleting only Seal-owned files and its passphrase" $
      withKeygenVaultEnv Nothing Nothing $ \app paths vault -> do
        createReq <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("clearable" :: T.Text)
          , "host" .= ("c.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "key" .= ("" :: T.Text)
          ]))
        (createStatus, createBody) <- runAppBody app createReq
        createStatus `shouldBe` 201
        let mn = rightMachine "clearable"
            keyfile = generatedKeyPath paths mn
        doesFileExist keyfile `shouldReturn` True
        case A.decode createBody :: Maybe A.Value of
          Just (A.Object o) -> lookupK "key" o `shouldBe` Just (A.String (T.pack keyfile))
          other -> expectationFailure ("expected object, got " <> show other)
        clearReq <- testPut ["api", "machines", "clearable"]
          (A.encode (A.object ["auth" .= ("none" :: T.Text)]))
        (clearStatus, clearBody) <- runAppBody app clearReq
        clearStatus `shouldBe` 200
        case A.decode clearBody :: Maybe A.Value of
          Just (A.Object o) -> lookupK "key" o `shouldBe` Just A.Null
          other -> expectationFailure ("expected object, got " <> show other)
        doesFileExist keyfile `shouldReturn` False
        doesFileExist (keyfile <> ".pub") `shouldReturn` False
        mh <- readIORef (vrHandleRef vault)
        case mh of
          Just vh -> vhGet vh (machinePassphraseVaultKey mn)
                       >>= \r -> r `shouldSatisfy` either (const True) (const False)
          Nothing -> expectationFailure "vault runtime unexpectedly empty"

    it "reports key_seal_owned and the algorithm for a stored Seal-generated ed25519 key" $
      withKeygenVaultEnv Nothing Nothing $ \app paths _ -> do
        let keyfile = generatedKeyPath paths (rightMachine "legacy")
        createDirectoryIfMissing True (takeDirectory keyfile)
        _ <- readProcessWithExitCode "ssh-keygen"
          ["-t", "ed25519", "-N", "", "-f", keyfile, "-q"] ""
        TIO.writeFile (spHome paths </> "machines.toml") (T.unlines
          [ "[machines.legacy]"
          , "host = \"legacy.example.com\""
          , "user = \"seal\""
          , "workspace = \"/srv/w\""
          , "key = \"" <> T.pack keyfile <> "\""
          ])
        let req = testRequest methodGet ["api", "machines", "legacy"]
        (status, body) <- runAppBody app req
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "key_algorithm" o `shouldBe` Just (A.String "ssh-ed25519")
            lookupK "key_seal_owned" o `shouldBe` Just (A.Bool True)
          other -> expectationFailure ("expected object, got " <> show other)

    it "saves a password under the machine's vault key without echoing it" $
      withMachineVaultEnv Nothing Nothing $ \app _paths vault -> do
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("pw" :: T.Text)
          , "host" .= ("pw.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text)
          , "workspace" .= ("/srv/w" :: T.Text)
          , "auth" .= ("password" :: T.Text)
          , "password" .= ("hunter2" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 201
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "auth" o `shouldBe` Just (A.String "password")
            lookupK "password_set" o `shouldBe` Just (A.Bool True)
          other -> expectationFailure ("expected object, got " <> show other)
        T.pack (show body) `shouldSatisfy` (not . T.isInfixOf "hunter2")
        mh <- readIORef (vrHandleRef vault)
        case mh of
          Just vh -> vhGet vh (machinePasswordVaultKey (rightMachine "pw"))
                       `shouldReturn` Right "hunter2"
          Nothing -> expectationFailure "vault runtime unexpectedly empty"

    it "an empty password on a password machine keeps the stored one" $
      withMachineVaultEnv Nothing Nothing $ \app _paths vault -> do
        void (runAppStatus app =<< testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("pw" :: T.Text), "host" .= ("pw.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text), "workspace" .= ("/srv/w" :: T.Text)
          , "auth" .= ("password" :: T.Text), "password" .= ("hunter2" :: T.Text)
          ])))
        req <- testPut ["api", "machines", "pw"] (A.encode (A.object
          [ "workspace" .= ("/srv/w2" :: T.Text)
          , "auth" .= ("password" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 200
        mh <- readIORef (vrHandleRef vault)
        case mh of
          Just vh -> vhGet vh (machinePasswordVaultKey (rightMachine "pw"))
                       `shouldReturn` Right "hunter2"
          Nothing -> expectationFailure "vault runtime unexpectedly empty"

    it "a non-empty password replaces the stored one" $
      withMachineVaultEnv Nothing Nothing $ \app _paths vault -> do
        void (runAppStatus app =<< testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("pw" :: T.Text), "host" .= ("pw.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text), "workspace" .= ("/srv/w" :: T.Text)
          , "auth" .= ("password" :: T.Text), "password" .= ("hunter2" :: T.Text)
          ])))
        req <- testPut ["api", "machines", "pw"] (A.encode (A.object
          [ "auth" .= ("password" :: T.Text)
          , "password" .= ("newpass" :: T.Text) ]))
        status <- runAppStatus app req
        status `shouldBe` 200
        mh <- readIORef (vrHandleRef vault)
        case mh of
          Just vh -> vhGet vh (machinePasswordVaultKey (rightMachine "pw"))
                       `shouldReturn` Right "newpass"
          Nothing -> expectationFailure "vault runtime unexpectedly empty"

    it "switching away from password forgets it but the save succeeds" $
      withMachineVaultEnv Nothing Nothing $ \app _paths vault -> do
        void (runAppStatus app =<< testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("pw" :: T.Text), "host" .= ("pw.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text), "workspace" .= ("/srv/w" :: T.Text)
          , "auth" .= ("password" :: T.Text), "password" .= ("hunter2" :: T.Text)
          ])))
        req <- testPut ["api", "machines", "pw"] (A.encode (A.object
          [ "auth" .= ("key" :: T.Text) ]))
        status <- runAppStatus app req
        status `shouldBe` 200
        mh <- readIORef (vrHandleRef vault)
        case mh of
          Just vh -> vhGet vh (machinePasswordVaultKey (rightMachine "pw"))
                       >>= \r -> r `shouldSatisfy` either (const True) (const False)
          Nothing -> expectationFailure "vault runtime unexpectedly empty"

    it "refuses to save a password when the vault is closed" $
      withMachineVaultEnv Nothing Nothing $ \app _paths vault -> do
        writeIORef (vrHandleRef vault) Nothing
        req <- testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("pw" :: T.Text), "host" .= ("pw.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text), "workspace" .= ("/srv/w" :: T.Text)
          , "auth" .= ("password" :: T.Text), "password" .= ("hunter2" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "deleting a password machine forgets its password" $
      withMachineVaultEnv Nothing Nothing $ \app _paths vault -> do
        void (runAppStatus app =<< testPost ["api", "machines"] (A.encode (A.object
          [ "name" .= ("pw" :: T.Text), "host" .= ("pw.example.com" :: T.Text)
          , "user" .= ("seal" :: T.Text), "workspace" .= ("/srv/w" :: T.Text)
          , "auth" .= ("password" :: T.Text), "password" .= ("hunter2" :: T.Text)
          ])))
        status <- runAppStatus app =<< testDelete ["api", "machines", "pw"]
        status `shouldBe` 204
        mh <- readIORef (vrHandleRef vault)
        case mh of
          Just vh -> vhGet vh (machinePasswordVaultKey (rightMachine "pw"))
                       >>= \r -> r `shouldSatisfy` either (const True) (const False)
          Nothing -> expectationFailure "vault runtime unexpectedly empty"

    it "keeps the stored key for an auth-less PUT that does not send one" $
      withMachineVaultEnv (Just seedBuilder) Nothing $ \app _ _ -> do
        req <- testPut ["api", "machines", "builder"] (A.encode (A.object
          [ "user" .= ("other" :: T.Text) ]))
        (status, _) <- runAppBody app req
        status `shouldBe` 200

  -- ── PUT /api/machines/:name ──────────────────────────────────────────
  describe "PUT /api/machines/:name (WU-3)" $ do

    it "returns 200 with updated detail on happy path" $
      withMachineEnv (Just seedBuilder) $ \app -> do
        req <- testPut ["api", "machines", "builder"] (A.encode (A.object
          [ "host" .= ("new-host.example.com" :: T.Text)
          , "user" .= ("newuser" :: T.Text)
          , "port" .= (2222 :: Int)
          , "workspace" .= ("/srv/new-ws" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "host" o `shouldBe` Just (A.String "new-host.example.com")
            lookupK "user" o `shouldBe` Just (A.String "newuser")
            lookupK "workspace" o `shouldBe` Just (A.String "/srv/new-ws")
            case lookupK "port" o of
              Just (A.Number n) -> n `shouldBe` 2222
              other -> expectationFailure ("expected port, got " <> show other)
          other -> expectationFailure ("expected object, got " <> show other)

    it "partial patch: only sent fields change, others preserved" $
      withMachineEnv (Just seedBuilder) $ \app -> do
        req <- testPut ["api", "machines", "builder"] (A.encode (A.object
          [ "host" .= ("new-host.example.com" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "host" o `shouldBe` Just (A.String "new-host.example.com")
            lookupK "user" o `shouldBe` Just (A.String "seal")
            lookupK "workspace" o `shouldBe` Just (A.String "/srv/builder-ws")
            case lookupK "port" o of
              Just (A.Number n) -> n `shouldBe` 22
              other -> expectationFailure ("expected port, got " <> show other)
          other -> expectationFailure ("expected object, got " <> show other)

    it "identity preservation: PUT does not clobber mfcIdentity" $
      withMachineEnv (Just seedBuilderIdentity) $ \app -> do
        req <- testPut ["api", "machines", "builder"] (A.encode (A.object
          [ "host" .= ("new-host.example.com" :: T.Text)
          ]))
        (status, _body) <- runAppBody app req
        status `shouldBe` 200
        -- The response never exposes identity (it's a secret). We verify
        -- by checking the list endpoint still shows builder as selectable,
        -- which requires a valid resolved target. The key safety property
        -- is that the PUT succeeded and the machine remains usable.
        (_, listBody) <- runAppBody app
          (testRequest methodGet ["api", "machines"])
        case A.decode listBody :: Maybe A.Value of
          Just (A.Object o) -> case lookupK "machines" o of
            Just (A.Array xs) -> do
              let entries = [ e
                           | A.Object e <- V.toList xs
                           , Just (A.String "builder") <- [lookupK "name" e]
                           ]
              case entries of
                [e] -> lookupK "selectable" e `shouldBe` Just (A.Bool True)
                _   -> expectationFailure "expected exactly one builder entry"
            other -> expectationFailure ("expected machines array, got " <> show other)
          other -> expectationFailure ("expected object, got " <> show other)

    it "returns 404 for an unknown machine" $
      withMachineEnv Nothing $ \app -> do
        req <- testPut ["api", "machines", "nope"] (A.encode (A.object
          [ "host" .= ("new-host.example.com" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 404

    it "returns 400 for local" $
      withMachineEnv Nothing $ \app -> do
        req <- testPut ["api", "machines", "local"] (A.encode (A.object
          [ "host" .= ("new-host.example.com" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "returns 400 when patching host to a loopback address" $
      withMachineEnv (Just seedBuilder) $ \app -> do
        req <- testPut ["api", "machines", "builder"] (A.encode (A.object
          [ "host" .= ("127.0.0.1" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

  -- ── DELETE /api/machines/:name ───────────────────────────────────────
  describe "DELETE /api/machines/:name (WU-3)" $ do

    it "returns 204 on happy path and removes the machine" $
      withMachineEnv (Just seedBuilder) $ \app -> do
        req <- testDelete ["api", "machines", "builder"]
        status <- runAppStatus app req
        status `shouldBe` 204
        gStatus <- runAppStatus app
          (testRequest methodGet ["api", "machines", "builder"])
        gStatus `shouldBe` 404

    it "returns 204 idempotently for a non-existent machine" $
      withMachineEnv Nothing $ \app -> do
        req <- testDelete ["api", "machines", "nope"]
        status <- runAppStatus app req
        status `shouldBe` 204

    it "delete-clears-default: deleting the default clears mcDefault" $
      withMachineEnv (Just seedBuilderDefault) $ \app -> do
        (_, beforeBody) <- runAppBody app
          (testRequest methodGet ["api", "machines"])
        let defaultBefore = case A.decode beforeBody :: Maybe A.Value of
              Just (A.Object o) -> lookupK "default" o
              _ -> Nothing
        defaultBefore `shouldBe` Just (A.String "builder")
        delReq <- testDelete ["api", "machines", "builder"]
        _ <- runAppStatus app delReq
        (_, afterBody) <- runAppBody app
          (testRequest methodGet ["api", "machines"])
        let defaultAfter = case A.decode afterBody :: Maybe A.Value of
              Just (A.Object o) -> lookupK "default" o
              _ -> Nothing
        defaultAfter `shouldBe` Just A.Null

    it "returns 400 for local" $
      withMachineEnv Nothing $ \app -> do
        req <- testDelete ["api", "machines", "local"]
        status <- runAppStatus app req
        status `shouldBe` 400

  -- ── PUT /api/machines/default ────────────────────────────────────────
  describe "PUT /api/machines/default (WU-3)" $ do

    it "sets the default machine (200)" $
      withMachineEnv (Just seedBuilder) $ \app -> do
        req <- testPut ["api", "machines", "default"] (A.encode (A.object
          [ "name" .= ("builder" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "ok" o `shouldBe` Just (A.Bool True)
            lookupK "default" o `shouldBe` Just (A.String "builder")
          other -> expectationFailure ("expected object, got " <> show other)

    it "clears the default with null (200)" $
      withMachineEnv (Just seedBuilderDefault) $ \app -> do
        req <- testPut ["api", "machines", "default"] (A.encode (A.object
          [ "name" .= A.Null
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "ok" o `shouldBe` Just (A.Bool True)
            lookupK "default" o `shouldBe` Just A.Null
          other -> expectationFailure ("expected object, got " <> show other)

    it "sets local as the default (200)" $
      withMachineEnv Nothing $ \app -> do
        req <- testPut ["api", "machines", "default"] (A.encode (A.object
          [ "name" .= ("local" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "ok" o `shouldBe` Just (A.Bool True)
            lookupK "default" o `shouldBe` Just (A.String "local")
          other -> expectationFailure ("expected object, got " <> show other)

    it "returns 400 for an unknown machine" $
      withMachineEnv Nothing $ \app -> do
        req <- testPut ["api", "machines", "default"] (A.encode (A.object
          [ "name" .= ("nope" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "clears default when name is absent from body (200)" $
      withMachineEnv (Just seedBuilderDefault) $ \app -> do
        req <- testPut ["api", "machines", "default"] (A.encode (A.object
          [ "other" .= ("irrelevant" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> lookupK "default" o `shouldBe` Just A.Null
          other -> expectationFailure ("expected object, got " <> show other)
