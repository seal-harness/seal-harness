{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiSetupSpec (specWith) where

import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Text qualified as T
import Network.HTTP.Types (methodGet)
import Test.Hspec
import Seal.Command.Spec (mkRegistry)
import Seal.Config.Paths (SealPaths (..))
import Seal.Gateway.API
import Seal.Gateway.Send (SendDeps (..))
import Seal.TestHelpers.ApiTestHarness (ApiTestEnv (..), defaultApiTestOptions, runApiTestLocal)
import Seal.Gateway.ApiFixtures

-- | Takes the state dir the aggregate created, so the suite keeps
-- exactly one shared temp dir (see @Seal.Gateway.ApiSpec@).
specWith :: FilePath -> Spec
specWith sharedStateDir = do
  let mkPaths = fakePaths { spState = sharedStateDir }
      mkApp = apiApp <$> mkDepsFor mkPaths

  -- ── WU-3: the POST /api/sessions/:id/setup-repo body parser (widened from
  -- the url-only 'parseRepoUrl') and the response mapper. Both are pure, so
  -- they are pinned directly rather than through the HTTP wiring.
  describe "parseSetupRepoBody" $ do
    let url = "https://github.com/o/r" :: T.Text
    it "returns the url with no branch when the branch is absent" $
      parseSetupRepoBody (A.encode (A.object ["url" .= url]))
        `shouldBe` Just (url, Nothing)

    it "returns the branch when it is a non-blank string" $
      parseSetupRepoBody (A.encode (A.object
        [ "url" .= url, "branch" .= ("dev" :: T.Text) ]))
        `shouldBe` Just (url, Just "dev")

    it "treats an empty branch as absent" $
      parseSetupRepoBody (A.encode (A.object
        [ "url" .= url, "branch" .= ("" :: T.Text) ]))
        `shouldBe` Just (url, Nothing)

    it "treats a whitespace-only branch as absent" $
      parseSetupRepoBody (A.encode (A.object
        [ "url" .= url, "branch" .= ("   " :: T.Text) ]))
        `shouldBe` Just (url, Nothing)

    it "treats a null branch as absent" $
      parseSetupRepoBody (A.encode (A.object
        [ "url" .= url, "branch" .= A.Null ]))
        `shouldBe` Just (url, Nothing)

    it "never reads a non-string branch as a branch" $
      parseSetupRepoBody (A.encode (A.object
        [ "url" .= url, "branch" .= (42 :: Int) ]))
        `shouldBe` Just (url, Nothing)

    it "rejects a body with no url" $
      parseSetupRepoBody (A.encode (A.object ["branch" .= ("dev" :: T.Text)]))
        `shouldBe` (Nothing :: Maybe (T.Text, Maybe T.Text))

    it "rejects a blank url" $
      parseSetupRepoBody (A.encode (A.object ["url" .= ("" :: T.Text)]))
        `shouldBe` (Nothing :: Maybe (T.Text, Maybe T.Text))

    it "rejects a body that is not a JSON object" $ do
      parseSetupRepoBody "not json"
        `shouldBe` (Nothing :: Maybe (T.Text, Maybe T.Text))
      parseSetupRepoBody "[1,2,3]"
        `shouldBe` (Nothing :: Maybe (T.Text, Maybe T.Text))

  -- The response mapper is pinned directly (rather than over HTTP): the route
  -- hands 'handleSetupRepo's 'Either' straight to it.
  describe "handleSetupRepoResponse" $ do
    it "maps a Left to 400 carrying the error text" $ do
      let (st, body) = respStatusBody
            (handleSetupRepoResponse (Left "SETUP_REPO: invalid branch: bad branch"))
      st `shouldBe` 400
      o <- decodedObject body
      lookupK "error" o
        `shouldBe` Just (A.String "SETUP_REPO: invalid branch: bad branch")

    it "maps a Right to 200 {ok:true, message}" $ do
      let (st, body) = respStatusBody
            (handleSetupRepoResponse (Right "cloned r (dev)"))
      st `shouldBe` 200
      o <- decodedObject body
      lookupK "ok" o `shouldBe` Just (A.Bool True)
      lookupK "message" o `shouldBe` Just (A.String "cloned r (dev)")

  -- ── WU-6: GET /api/commands — the slash-command menu the chat channels
  -- render (/help on Signal/Telegram). Canonical names only, no aliases.
  describe "GET /api/commands (WU-6)" $ do
    it "returns [] when the send plumbing is unwired" $ do
      app <- mkApp
      (status, body) <- runAppBody app (testRequest methodGet ["api", "commands"])
      status `shouldBe` 200
      A.decode body `shouldBe` Just ([] :: [A.Value])

    runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
      let registry = mkRegistry
            [ menuSpec "alpha" "Alpha synopsis"
            , menuSpec "beta" "Beta synopsis"
            ]
          baseDeps = ateDeps env
          deps = baseDeps
            { adSend = fmap (\sd -> sd { sdRegistry = registry }) (adSend baseDeps) }
      (status, body) <- runAppBody (apiApp deps) (testRequest methodGet ["api", "commands"])
      status `shouldBe` 200
      A.decode body `shouldBe` Just
        [ A.object
            [ "name" .= ("alpha" :: T.Text)
            , "synopsis" .= ("Alpha synopsis" :: T.Text) ]
        , A.object
            [ "name" .= ("beta" :: T.Text)
            , "synopsis" .= ("Beta synopsis" :: T.Text) ]
        ]
