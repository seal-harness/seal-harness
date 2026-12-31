{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiHarnessSpec (specWith) where

import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Text qualified as T
import Network.HTTP.Types (methodGet)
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

  it "GET /api/harnesses returns 200" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "harnesses"])
    status `shouldBe` 200

  it "GET /api/harnesses/discover returns 200" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "harnesses", "discover"])
    status `shouldBe` 200

  it "POST /api/adopt without consent_confirmed returns 400" $ do
    app <- mkApp
    req <- testPost ["api", "adopt"]
      (A.encode (A.object [ "session" .= ("s" :: T.Text), "window" .= ("w" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 400

  it "POST /api/adopt with consent_confirmed=true returns 200" $ do
    app <- mkApp
    req <- testPost ["api", "adopt"]
      (A.encode (A.object [ "session" .= ("s" :: T.Text), "window" .= ("w" :: T.Text), "consent_confirmed" .= True ]))
    status <- runAppStatus app req
    status `shouldBe` 200
