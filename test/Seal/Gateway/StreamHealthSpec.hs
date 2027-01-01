{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.StreamHealthSpec (spec) where

import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as BL
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Network.HTTP.Client (defaultManagerSettings, newManager, parseRequest)
import Network.HTTP.Client qualified as HTTP
import Network.HTTP.Types (status404)
import Network.Wai (Application, responseLBS)
import Network.Wai.Handler.Warp (testWithApplication)
import Network.WebSockets (receiveData, runClient)
import System.Timeout (timeout)
import Test.Hspec

import Seal.Config.Paths (SealPaths (..))
import Seal.Gateway.Stream
  ( StreamGuard (..), StreamHealth (..), streamHealthMessage
  , streamHealthStatus, streamMiddleware )
import Seal.Gateway.StreamBroker (StreamBroker, newStreamBroker)
import Seal.Tabs (newTabsHandle)

fakePaths :: SealPaths
fakePaths = SealPaths { spHome = "", spState = "", spConfig = "", spKeys = "", spCache = "" }

mkGuard :: IO StreamGuard
mkGuard = do
  tabsH <- newTabsHandle
  pure StreamGuard
    { sgAllowedOrigins = ["http://localhost:8080"]
    , sgGlobalCap = 10
    , sgTabsHandle = tabsH
    , sgPaths = fakePaths
    , sgHeartbeatSeconds = 3600
    , sgAccessControl = Nothing
    }

streamAppWithFallback :: StreamGuard -> StreamBroker -> Application
streamAppWithFallback guard broker =
  streamMiddleware guard broker (\_req respond -> respond (responseLBS status404 [] "not found"))

withServer
  :: StreamGuard
  -> StreamBroker
  -> (Int -> IO a)
  -> IO (Maybe a)
withServer guard broker action =
  testWithApplication (pure (streamAppWithFallback guard broker)) $ \port ->
    timeout 5_000_000 (action port)

spec :: Spec
spec = describe "Seal.Gateway.Stream health" $ do
  it "serves the WebSocket stream on the SAME port as the HTTP app" $ do
    broker <- newStreamBroker 10
    guard <- mkGuard
    ok <- withServer guard broker $ \port ->
        runClient "127.0.0.1" port "/" $ \conn -> do
          hello <- receiveData conn :: IO BL.ByteString
          case A.decode hello :: Maybe A.Value of
            Just v -> case KeyMap.lookup (Key.fromText "type") (objOf v) of
              Just (A.String "hello") -> pure ()
              other -> expectationFailure ("expected a hello frame, got " <> show other)
            Nothing -> expectationFailure "expected hello JSON"
    ok `shouldBe` Just ()

  it "falls through to the HTTP app for non-WebSocket requests" $ do
    -- The WS middleware must not swallow ordinary HTTP traffic.
    broker <- newStreamBroker 10
    guard <- mkGuard
    body <- withServer guard broker httpGet
    body `shouldBe` Just "not found"


  it "renders the health status verbatim" $ do
    streamHealthStatus (StreamHealth "up" 8080) `shouldBe` "up"
    streamHealthStatus (StreamHealth "down" 8080) `shouldBe` "down"
    streamHealthStatus (StreamHealth "failed" 8080) `shouldBe` "failed"
    streamHealthStatus (StreamHealth "starting" 8080) `shouldBe` "starting"

  it "renders a failed health state with an actionable message" $ do
    let msg = streamHealthMessage (StreamHealth "failed" 9092)
    msg `shouldSatisfy` T.isInfixOf "9092"
    msg `shouldSatisfy` T.isInfixOf "FAILED"

  it "renders a healthy health state naming the port" $ do
    let msg = streamHealthMessage (StreamHealth "up" 9092)
    msg `shouldSatisfy` T.isInfixOf "9092"
    msg `shouldSatisfy` T.isInfixOf "listening"

objOf :: A.Value -> KeyMap.KeyMap A.Value
objOf (A.Object o) = o
objOf _            = KeyMap.empty

httpGet :: Int -> IO T.Text
httpGet port = do
  mgr <- newManager defaultManagerSettings
  req <- parseRequest ("http://127.0.0.1:" <> show port <> "/")
  res <- HTTP.httpLbs req mgr
  pure (TE.decodeUtf8 (BL.toStrict (HTTP.responseBody res)))
