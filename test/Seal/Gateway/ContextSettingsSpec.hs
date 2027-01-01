{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TupleSections #-}
module Seal.Gateway.ContextSettingsSpec (spec) where

import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Monad (void)
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as BS
import Data.ByteString.Builder qualified as BSB
import Data.ByteString.Lazy qualified as BL
import Data.IORef
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Network.HTTP.Types (methodPut, statusCode)
import Network.Wai (Request (..), defaultRequest, setRequestBodyChunks)
import Network.Wai.Internal (Response (..), ResponseReceived (..))
import Test.Hspec

import Seal.Config.File
import Seal.Config.Paths (configFilePath)
import Seal.Core.Types (mkSessionId)
import Seal.Gateway.API (ApiDeps (..))
import Seal.Gateway.ContextSettings
import Seal.Gateway.StreamBroker (subscribe)
import Seal.Gateway.Types.Stream (BrokerEvent (..), ChangedArea (..))
import Seal.TestHelpers.ApiTestHarness

field :: Text -> Maybe A.Value -> Maybe A.Value
field k (Just (A.Object o)) = KeyMap.lookup (Key.fromText k) o
field _ _ = Nothing

put :: ApiTestEnv -> A.Value -> IO (Int, Maybe A.Value)
put env body = do
  used <- newIORef False
  let next = do
        done <- atomicModifyIORef' used (True,)
        pure (if done then BS.empty else BL.toStrict (A.encode body))
      req = setRequestBodyChunks next defaultRequest
        { requestMethod = methodPut, pathInfo = ["api", "settings", "context"] }
  mv <- newEmptyMVar
  void $ ateApp env req $ \resp -> do
    case resp of
      ResponseBuilder s _ b -> putMVar mv (statusCode s, A.decode (BSB.toLazyByteString b))
      _ -> putMVar mv (0, Nothing)
    pure ResponseReceived
  takeMVar mv

getSettings :: ApiTestEnv -> IO (Int, Maybe A.Value)
getSettings env = getApiJson env ["api", "settings", "context"]

spec :: Spec
spec = describe "Seal.Gateway.ContextSettings" $ do
  describe "contextSettingsJson" $ do
    it "shows the default when nothing is set" $ do
      let v = Just (contextSettingsJson defaultRuntimeConfig)
      field "warnAtPercent" v `shouldBe` Just (A.Number 80)
      field "defaults" v `shouldSatisfy` (/= Nothing)
      field "bounds" v `shouldSatisfy` (/= Nothing)

    it "shows the configured threshold" $ do
      let cfg = defaultRuntimeConfig { rcContext = Just (ContextFileConfig (Just 60) False) }
      field "warnAtPercent" (Just (contextSettingsJson cfg)) `shouldBe` Just (A.Number 60)

    it "shows the value IN EFFECT, not the file's raw value" $ do
      let cfg = defaultRuntimeConfig { rcContext = Just (ContextFileConfig (Just 0) False) }
      field "warnAtPercent" (Just (contextSettingsJson cfg)) `shouldBe` Just (A.Number 80)

    it "reports the bounds as 1 to 100" $ do
      let v = Just (contextSettingsJson defaultRuntimeConfig)
      field "bounds" v
        `shouldBe` Just (A.object [ "warnAtPercent" A..= A.object
                   [ "min" A..= (1 :: Int), "max" A..= (100 :: Int) ] ])

  describe "applyContextSettings" $ do
    let cfgWith n = defaultRuntimeConfig { rcContext = Just (ContextFileConfig (Just n) False) }
    it "sets a whole number in range" $
      rcContext <$> applyContextSettings (A.object ["warnAtPercent" A..= (60 :: Int)]) defaultRuntimeConfig
        `shouldBe` Right (Just (ContextFileConfig (Just 60) False))
    it "null clears the key back to the default" $
      rcContext <$> applyContextSettings (A.object ["warnAtPercent" A..= A.Null]) (cfgWith 60)
        `shouldBe` Right Nothing
    it "refuses 0, 101, a float, a string and an unknown key" $ do
      applyContextSettings (A.object ["warnAtPercent" A..= (0 :: Int)]) defaultRuntimeConfig
        `shouldSatisfy` isLeftWith "1 to 100"
      applyContextSettings (A.object ["warnAtPercent" A..= (101 :: Int)]) defaultRuntimeConfig
        `shouldSatisfy` isLeftWith "1 to 100"
      applyContextSettings (A.object ["warnAtPercent" A..= (60.5 :: Double)]) defaultRuntimeConfig
        `shouldSatisfy` isLeftWith "whole number"
      applyContextSettings (A.object ["warnAtPercent" A..= ("60" :: Text)]) defaultRuntimeConfig
        `shouldSatisfy` isLeftWith "whole number"
      applyContextSettings (A.object ["nope" A..= (60 :: Int)]) defaultRuntimeConfig
        `shouldSatisfy` isLeftWith "unknown setting"
    it "refuses a body that is not an object" $
      applyContextSettings (A.Array mempty) defaultRuntimeConfig
        `shouldSatisfy` isLeftWith "JSON object"

  describe "GET and PUT /api/settings/context" $ runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
    (code, body) <- getSettings env
    code `shouldBe` 200
    field "warnAtPercent" body `shouldBe` Just (A.Number 80)
    field "defaults" body `shouldBe` Just (A.object ["warnAtPercent" A..= (80 :: Int)])

    (okCode, okBody) <- put env (A.object ["warnAtPercent" A..= (60 :: Int)])
    okCode `shouldBe` 200
    field "warnAtPercent" okBody `shouldBe` Just (A.Number 60)
    field "defaults" okBody `shouldBe` Just (A.object ["warnAtPercent" A..= (80 :: Int)])
    field "bounds" okBody
      `shouldBe` Just (A.object [ "warnAtPercent" A..= A.object
                   [ "min" A..= (1 :: Int), "max" A..= (100 :: Int) ] ])
    Right cfg <- loadRuntimeConfig (configFilePath (atePaths env))
    resolveContextThreshold cfg `shouldBe` (60, [])

    mapM_ (\bad -> do
      (badCode, _) <- put env bad
      badCode `shouldBe` 400
      Right unchanged <- loadRuntimeConfig (configFilePath (atePaths env))
      resolveContextThreshold unchanged `shouldBe` (60, []))
      [ A.object ["warnAtPercent" A..= (0 :: Int)]
      , A.object ["warnAtPercent" A..= (101 :: Int)]
      , A.object ["warnAtPercent" A..= (60.5 :: Double)]
      , A.object ["warnAtPercent" A..= ("60" :: Text)]
      , A.object ["nope" A..= (60 :: Int)]
      ]

    (clearCode, clearBody) <- put env (A.object ["warnAtPercent" A..= A.Null])
    clearCode `shouldBe` 200
    field "warnAtPercent" clearBody `shouldBe` Just (A.Number 80)
    Right cleared <- loadRuntimeConfig (configFilePath (atePaths env))
    rcContext cleared `shouldBe` Nothing
    resolveContextThreshold cleared `shouldBe` (80, [])
    fileText <- TIO.readFile (configFilePath (atePaths env))
    fileText `shouldSatisfy` not . T.isInfixOf "warn_at_percent"

    seen <- newIORef ([] :: [ChangedArea])
    let sid = either (error . show) id (mkSessionId "changes")
    case adBroker (ateDeps env) of
      Just broker -> void (subscribe broker sid (\case
        BeChanged a -> modifyIORef' seen (++ [a])
        _           -> pure ()) (pure ()))
      Nothing -> expectationFailure "the test gateway has no broker"
    (savedCode, _) <- put env (A.object ["warnAtPercent" A..= (50 :: Int)])
    savedCode `shouldBe` 200
    readIORef seen `shouldReturn` [ChangedContext]
    (refusedCode, _) <- put env (A.object ["warnAtPercent" A..= (999 :: Int)])
    refusedCode `shouldBe` 400
    readIORef seen `shouldReturn` [ChangedContext]

    -- A mistyped threshold must NOT take the rest of the file with it: the
    -- route still answers, showing the default in effect. (Refusing the file
    -- would discard the operator's providers and channels over one typo.)
    TIO.writeFile (configFilePath (atePaths env)) "[context]\nwarn_at_percent = 60.5\n"
    (mistypedCode, mistypedBody) <- getSettings env
    mistypedCode `shouldBe` 200
    field "warnAtPercent" mistypedBody `shouldBe` Just (A.Number 80)

    TIO.writeFile (configFilePath (atePaths env)) "this is not toml [[[\n"
    (unreadableCode, unreadableBody) <- getSettings env
    unreadableCode `shouldBe` 503
    field "code" unreadableBody `shouldBe` Just (A.String "settings_unreadable")

isLeftWith :: Text -> Either Text a -> Bool
isLeftWith needle = \case
  Left e  -> needle `T.isInfixOf` e
  Right _ -> False
