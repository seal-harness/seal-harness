{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiCronSpec (spec) where

import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Text qualified as T
import Network.HTTP.Types (methodGet)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Seal.Config.Paths (SealPaths (..))
import Seal.Gateway.API
import Seal.Cron.Store (memoryCronStore)
import Seal.Gateway.ApiFixtures

spec :: Spec
spec = do

  describe "/api/cron provider + model" $ do
    -- Each test gets its own in-memory cron store bound into ApiDeps, so the
    -- CRUD assertions are isolated from every other test's jobs. The store is
    -- a plain record field on ApiDeps, so a record update is enough.
    let withCronStore body = withSystemTempDirectory "seal-cron-provider" $ \tmp -> do
          let paths = fakePaths { spState = tmp </> "state", spConfig = tmp </> "config" }
          createDirectoryIfMissing True (spState paths </> "sessions")
          createDirectoryIfMissing True (spConfig paths)
          base <- mkDepsFor paths
          store <- memoryCronStore
          body (base { adCronStore = store }) store

    it "POST /api/cron stores and echoes provider + model" $ do
      withCronStore $ \deps _ -> do
        let app = apiApp deps
        req <- testPost ["api", "cron"] (A.encode (A.object
          [ "name" .= ("Daily" :: T.Text)
          , "schedule" .= ("0 9 * * *" :: T.Text)
          , "prompt" .= ("summarize" :: T.Text)
          , "provider" .= ("anthropic" :: T.Text)
          , "model" .= ("claude-opus-4-8" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 201
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "provider" o `shouldBe` Just (A.String "anthropic")
            lookupK "model" o `shouldBe` Just (A.String "claude-opus-4-8")
          _ -> expectationFailure "expected a cron job object"

    it "POST /api/cron with neither field returns nulls" $ do
      withCronStore $ \deps _ -> do
        let app = apiApp deps
        req <- testPost ["api", "cron"] (A.encode (A.object
          [ "name" .= ("Daily" :: T.Text)
          , "schedule" .= ("0 9 * * *" :: T.Text)
          , "prompt" .= ("summarize" :: T.Text)
          ]))
        (status, body) <- runAppBody app req
        status `shouldBe` 201
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "provider" o `shouldBe` Just A.Null
            lookupK "model" o `shouldBe` Just A.Null
          _ -> expectationFailure "expected a cron job object"

    it "GET /api/cron lists provider + model per job" $ do
      withCronStore $ \deps _ -> do
        let app = apiApp deps
        createReq <- testPost ["api", "cron"] (A.encode (A.object
          [ "name" .= ("Daily" :: T.Text)
          , "schedule" .= ("0 9 * * *" :: T.Text)
          , "prompt" .= ("summarize" :: T.Text)
          , "provider" .= ("ollama" :: T.Text)
          , "model" .= ("llama3.2" :: T.Text)
          ]))
        _ <- runAppBody app createReq
        (status, body) <- runAppBody app (testRequest methodGet ["api", "cron"])
        status `shouldBe` 200
        case A.decode body :: Maybe [A.Value] of
          Just [A.Object o] -> do
            lookupK "provider" o `shouldBe` Just (A.String "ollama")
            lookupK "model" o `shouldBe` Just (A.String "llama3.2")
          _ -> expectationFailure "expected a one-element cron job array"

    it "PUT with an empty provider clears it and leaves model untouched" $ do
      withCronStore $ \deps _ -> do
        let app = apiApp deps
        createReq <- testPost ["api", "cron"] (A.encode (A.object
          [ "name" .= ("Daily" :: T.Text)
          , "schedule" .= ("0 9 * * *" :: T.Text)
          , "prompt" .= ("summarize" :: T.Text)
          , "provider" .= ("anthropic" :: T.Text)
          , "model" .= ("claude-opus-4-8" :: T.Text)
          ]))
        (_, created) <- runAppBody app createReq
        jid <- case A.decode created :: Maybe A.Value of
          Just (A.Object o) -> case lookupK "id" o of
            Just (A.String i) -> pure i
            _ -> expectationFailure "expected id" >> pure ""
          _ -> expectationFailure "expected job object" >> pure ""
        putReq <- testPut ["api", "cron", jid] (A.encode (A.object
          [ "provider" .= ("" :: T.Text) ]))
        (status, body) <- runAppBody app putReq
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            -- "" clears the provider...
            lookupK "provider" o `shouldBe` Just A.Null
            -- ...and the model, never supplied, survives untouched.
            lookupK "model" o `shouldBe` Just (A.String "claude-opus-4-8")
          _ -> expectationFailure "expected a cron job object"

    it "PUT omitting both fields leaves them unchanged" $ do
      withCronStore $ \deps _ -> do
        let app = apiApp deps
        createReq <- testPost ["api", "cron"] (A.encode (A.object
          [ "name" .= ("Daily" :: T.Text)
          , "schedule" .= ("0 9 * * *" :: T.Text)
          , "prompt" .= ("summarize" :: T.Text)
          , "provider" .= ("anthropic" :: T.Text)
          , "model" .= ("claude-opus-4-8" :: T.Text)
          ]))
        (_, created) <- runAppBody app createReq
        jid <- case A.decode created :: Maybe A.Value of
          Just (A.Object o) -> case lookupK "id" o of
            Just (A.String i) -> pure i
            _ -> expectationFailure "expected id" >> pure ""
          _ -> expectationFailure "expected job object" >> pure ""
        putReq <- testPut ["api", "cron", jid] (A.encode (A.object
          [ "name" .= ("Renamed" :: T.Text) ]))
        (status, body) <- runAppBody app putReq
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> do
            lookupK "name" o `shouldBe` Just (A.String "Renamed")
            lookupK "provider" o `shouldBe` Just (A.String "anthropic")
            lookupK "model" o `shouldBe` Just (A.String "claude-opus-4-8")
          _ -> expectationFailure "expected a cron job object"

    it "POST with an injection-shaped provider is rejected with 400" $ do
      withCronStore $ \deps _ -> do
        let app = apiApp deps
        req <- testPost ["api", "cron"] (A.encode (A.object
          [ "name" .= ("Daily" :: T.Text)
          , "schedule" .= ("0 9 * * *" :: T.Text)
          , "prompt" .= ("summarize" :: T.Text)
          , "provider" .= ("Not A Provider" :: T.Text)
          ]))
        status <- runAppStatus app req
        status `shouldBe` 400

    it "PUT with an injection-shaped provider is rejected with 400" $ do
      withCronStore $ \deps _ -> do
        let app = apiApp deps
        createReq <- testPost ["api", "cron"] (A.encode (A.object
          [ "name" .= ("Daily" :: T.Text)
          , "schedule" .= ("0 9 * * *" :: T.Text)
          , "prompt" .= ("summarize" :: T.Text)
          ]))
        (_, created) <- runAppBody app createReq
        jid <- case A.decode created :: Maybe A.Value of
          Just (A.Object o) -> case lookupK "id" o of
            Just (A.String i) -> pure i
            _ -> expectationFailure "expected id" >> pure ""
          _ -> expectationFailure "expected job object" >> pure ""
        putReq <- testPut ["api", "cron", jid] (A.encode (A.object
          [ "provider" .= ("../seal" :: T.Text) ]))
        status <- runAppStatus app putReq
        status `shouldBe` 400
