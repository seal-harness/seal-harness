{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiHealthSpec (specWith) where

import Data.Aeson qualified as A
import Data.Text qualified as T
import Network.HTTP.Types (methodGet)
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Seal.Config.Paths (SealPaths (..))
import Seal.Gateway.API
import Seal.Version (sealCommit, sealSystem, sealVersion)
import Seal.Gateway.Stream (StreamHealth (..))
import Seal.Gateway.PreviewToken (PreviewOriginHandle, newPreviewOrigin, setPreviewOriginBase)
import Seal.Gateway.Config (GatewayConfig (..), defaultGatewayConfig)
import Seal.Gateway.SitePreviewOrigin (previewOriginBaseUrl, runPreviewOrigin)
import Seal.TestHelpers.RawHttpServer qualified as Raw
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (withAsync)
import Seal.Logging.Logger (testSealLogger)

import Seal.Gateway.ApiFixtures

-- | Takes the state dir the aggregate created, so the suite keeps
-- exactly one shared temp dir (see @Seal.Gateway.ApiSpec@).
specWith :: FilePath -> Spec
specWith sharedStateDir = do
  let mkPaths = fakePaths { spState = sharedStateDir }
      mkApp = apiApp <$> mkDepsFor mkPaths
      mkAppWithHealth health = apiApp <$> mkDepsWithHealth mkPaths health

  it "GET /api/health returns 200" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "health"])
    status `shouldBe` 200

  it "GET /api/health reports the WS status as up when the WS is healthy" $ do
    app <- mkApp
    (status, body) <- runAppBody app (testRequest methodGet ["api", "health"])
    status `shouldBe` 200
    healthField "wsStatus" (A.decode body) `shouldBe` Just (A.String "up")

  it "GET /api/health reports the WS status as failed when the WS could not bind" $ do
    -- The regression: the health endpoint used to report the CONFIGURED
    -- ws_port unconditionally, so a WS that failed to bind (port already
    -- in use) still advertised the dead port and the frontend connected
    -- to a non-WebSocket port.
    app <- mkAppWithHealth (StreamHealth "failed" 9092)
    (status, body) <- runAppBody app (testRequest methodGet ["api", "health"])
    status `shouldBe` 200
    let decoded = A.decode body
    healthField "wsStatus" decoded `shouldBe` Just (A.String "failed")
    healthField "wsPort" decoded `shouldBe` Just (A.Number 9092)
    case healthField "wsMessage" decoded of
      Just (A.String msg) -> msg `shouldSatisfy` T.isInfixOf "9092"
      other -> expectationFailure ("expected a wsMessage string, got " <> show other)

  it "GET /api/health reports the preview origin as null when its listener is not running" $ do
    app <- mkApp
    (_, body) <- runAppBody app (testRequest methodGet ["api", "health"])
    healthField "previewOrigin" (A.decode body) `shouldBe` Just A.Null

  it "GET /api/health reports the preview origin's bound port (Done-when #1)" $ do
    -- a preview origin bound on a chosen port: the health payload carries it
    p <- Raw.freePort
    h <- newPreviewOrigin
    deps0 <- mkDepsFor mkPaths
    let cfg = defaultGatewayConfig { gcHost = "127.0.0.1", gcPreviewPort = Just p }
    logger <- testSealLogger
    withAsync (runPreviewOrigin logger cfg deps0 h) $ \_ -> do
      base <- waitForBase h
      base `shouldBe` "http://127.0.0.1:" <> T.pack (show p)
      (_, body) <- runAppBody (apiApp deps0 { adPreviewOrigin = Just h })
        (testRequest methodGet ["api", "health"])
      healthField "previewOrigin" (A.decode body)
        `shouldBe` Just (A.String ("http://127.0.0.1:" <> T.pack (show p)))

  it "GET /api/health reports the preview origin when its listener is running" $ do
    deps <- mkDepsFor mkPaths
    h <- newPreviewOrigin
    setPreviewOriginBase h "http://localhost:18081"
    (_, body) <- runAppBody (apiApp deps { adPreviewOrigin = Just h })
      (testRequest methodGet ["api", "health"])
    healthField "previewOrigin" (A.decode body)
      `shouldBe` Just (A.String "http://localhost:18081")

  it "GET /api/tabs returns 200" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "tabs"])
    status `shouldBe` 200

  it "GET /api/sessions returns 200" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "sessions"])
    status `shouldBe` 200

  it "GET /api/nonexistent returns 404" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "nonexistent"])
    status `shouldBe` 404

  it "GET /api/version reports this build's version, commit and system" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      deps <- mkDepsFor fakePaths { spState = stateDir }
      (status, body) <- runAppBody (apiApp deps) (testRequest methodGet ["api", "version"])
      status `shouldBe` 200
      A.decode body `shouldBe` Just (A.object
        [ "version" A..= sealVersion, "commit" A..= sealCommit, "system" A..= sealSystem ])

-- | Poll until the preview origin has recorded the base URL it bound.
waitForBase :: PreviewOriginHandle -> IO T.Text
waitForBase h = go (200 :: Int)
  where
    go 0 = fail "preview origin did not record a base URL"
    go n = do
      b <- previewOriginBaseUrl h
      case b of
        Just base -> pure base
        Nothing -> threadDelay 50_000 >> go (n - 1)
