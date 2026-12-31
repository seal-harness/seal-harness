{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE LambdaCase #-}
module Seal.Gateway.ApiUiStateSpec (specWith) where

import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Text qualified as T
import Data.Vector qualified as V
import Network.HTTP.Types (methodGet)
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

  -- ── UI state (persisted "new tab" recall) ─────────────────────────────
  -- GET /api/ui/state returns the empty state by default (no file). PUT
  -- /api/ui/state persists the last-chosen options; a follow-up GET
  -- round-trips them. POST /api/ui/custom-models appends to the history;
  -- a follow-up GET lists it.
  it "GET /api/ui/state returns 200 with empty state by default" $ do
    app <- mkApp
    (status, body) <- runAppBody app (testRequest methodGet ["api", "ui", "state"])
    status `shouldBe` 200
    let obj = case A.decode body :: Maybe A.Value of
          Just o -> o
          Nothing -> error ("could not decode ui state: " ++ show body)
        lo = case obj of { A.Object o -> lookupK "last_options" o; _ -> Nothing }
        cms = case obj of { A.Object o -> lookupK "custom_models" o; _ -> Nothing }
    -- last_options is null (Nothing encoded as JSON null); custom_models
    -- is an empty array.
    lo `shouldBe` Just A.Null
    cms `shouldBe` Just (A.Array V.empty)

  it "PUT /api/ui/state persists last_options and round-trips via GET" $
    withSystemTempDirectory "seal-ui-state" $ \tmp -> do
      let paths = fakePaths { spState = tmp }
      deps <- mkDepsFor paths
      let app = apiApp deps
      let opts = A.object
            [ "kind"           .= ("provider" :: T.Text)
            , "provider"       .= ("ollama" :: T.Text)
            , "model"          .= ("llama3.2" :: T.Text)
            , "useCustomModel" .= False
            , "agent"          .= ("" :: T.Text)
            , "flavour"        .= ("claude-code" :: T.Text)
            , "customBinary"   .= ("" :: T.Text)
            , "attachSession"  .= ("" :: T.Text)
            , "attachWindow"   .= ("" :: T.Text)
            , "attachManual"   .= False
            ]
      putReq <- testPut ["api", "ui", "state"] (A.encode opts)
      putStatus <- runAppStatus app putReq
      putStatus `shouldBe` 200
      -- Reload the handle from disk to prove the write persisted.
      deps2 <- mkDepsFor paths
      let app2 = apiApp deps2
      (getStatus, getBody) <- runAppBody app2 (testRequest methodGet ["api", "ui", "state"])
      getStatus `shouldBe` 200
      let lo = case A.decode getBody :: Maybe A.Value of
            Just (A.Object o) -> lookupK "last_options" o
            _                 -> error ("could not decode GET body: " ++ show getBody)
      lo `shouldSatisfy` \case
        Just (A.Object o) -> case lookupK "model" o of
          Just (A.String m) -> m == "llama3.2"
          _                 -> False
        _ -> False

  it "POST /api/ui/custom-models appends and lists via GET" $
    withSystemTempDirectory "seal-ui-models" $ \tmp -> do
      let paths = fakePaths { spState = tmp }
      deps <- mkDepsFor paths
      let app = apiApp deps
      addReq <- testPost ["api", "ui", "custom-models"]
        (A.encode (A.object [ "model" .= ("claude-3-opus" :: T.Text) ]))
      addStatus <- runAppStatus app addReq
      addStatus `shouldBe` 200
      -- Adding a second model keeps both, most-recent first.
      addReq2 <- testPost ["api", "ui", "custom-models"]
        (A.encode (A.object [ "model" .= ("gpt-4o" :: T.Text) ]))
      _ <- runAppStatus app addReq2
      -- Adding a duplicate dedupes (moves to front).
      addReq3 <- testPost ["api", "ui", "custom-models"]
        (A.encode (A.object [ "model" .= ("claude-3-opus" :: T.Text) ]))
      _ <- runAppStatus app addReq3
      -- Reload from disk to prove persistence.
      deps2 <- mkDepsFor paths
      let app2 = apiApp deps2
      (_, getBody) <- runAppBody app2 (testRequest methodGet ["api", "ui", "state"])
      let cms = case A.decode getBody :: Maybe A.Value of
            Just (A.Object o) -> case lookupK "custom_models" o of
              Just (A.Array a) -> V.toList a
              _               -> error "no custom_models array"
            _ -> error "could not decode GET body"
      let toText v = case v of { A.String t -> t; _ -> "" }
      map toText cms `shouldBe` ["claude-3-opus", "gpt-4o"]

  it "POST /api/ui/repos appends and lists via GET" $
    withSystemTempDirectory "seal-ui-repos" $ \tmp -> do
      let paths = fakePaths { spState = tmp }
      deps <- mkDepsFor paths
      let app = apiApp deps
      addReq <- testPost ["api", "ui", "repos"]
        (A.encode (A.object [ "url" .= ("https://github.com/foo/bar" :: T.Text) ]))
      addStatus <- runAppStatus app addReq
      addStatus `shouldBe` 200
      -- A second URL keeps both, most-recent first.
      addReq2 <- testPost ["api", "ui", "repos"]
        (A.encode (A.object [ "url" .= ("git@github.com:x/y" :: T.Text) ]))
      _ <- runAppStatus app addReq2
      -- A duplicate dedupes (moves to front).
      addReq3 <- testPost ["api", "ui", "repos"]
        (A.encode (A.object [ "url" .= ("https://github.com/foo/bar" :: T.Text) ]))
      _ <- runAppStatus app addReq3
      -- Reload from disk to prove persistence.
      deps2 <- mkDepsFor paths
      let app2 = apiApp deps2
      (_, getBody) <- runAppBody app2 (testRequest methodGet ["api", "ui", "state"])
      let rh = case A.decode getBody :: Maybe A.Value of
            Just (A.Object o) -> case lookupK "repo_history" o of
              Just (A.Array a) -> V.toList a
              _               -> error "no repo_history array"
            _ -> error "could not decode GET body"
          toText v = case v of { A.String t -> t; _ -> "" }
      map toText rh `shouldBe` ["https://github.com/foo/bar", "git@github.com:x/y"]

  it "GET /api/ui/state includes repo_history as an empty array by default" $ do
    app <- mkApp
    (_, body) <- runAppBody app (testRequest methodGet ["api", "ui", "state"])
    let rh = case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> lookupK "repo_history" o
          _ -> Nothing
    rh `shouldBe` Just (A.Array V.empty)
