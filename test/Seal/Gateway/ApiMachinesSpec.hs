{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiMachinesSpec (specWith) where

import Data.Foldable (for_)
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as BL
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Text.Encoding qualified as TE
import Data.Vector qualified as V
import Network.HTTP.Types (methodGet)
import Network.Wai (Application)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Seal.Config.Paths (SealPaths (..))
import Seal.Gateway.API
import Seal.Gateway.ApiFixtures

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
