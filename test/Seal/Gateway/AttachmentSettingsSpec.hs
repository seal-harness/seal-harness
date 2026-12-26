{-# LANGUAGE TupleSections #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
-- | The attachment-limit settings: the pure JSON shape and change check, and
-- the @GET@ / @PUT /api/settings/attachments@ routes end to end.
module Seal.Gateway.AttachmentSettingsSpec (spec) where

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
import Data.Text.IO qualified as TIO
import Network.HTTP.Types (methodPut, statusCode)
import Network.Wai (Request (..), defaultRequest, setRequestBodyChunks)
import Network.Wai.Internal (Response (..), ResponseReceived (..))
import Test.Hspec

import Seal.Config.File
import Seal.Config.Paths (configFilePath)
import Seal.Gateway.API (ApiDeps (..), apiApp)
import Seal.Core.Types (mkSessionId)
import Seal.Gateway.AttachmentSettings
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
        { requestMethod = methodPut, pathInfo = ["api", "settings", "attachments"] }
  mv <- newEmptyMVar
  void $ ateApp env req $ \resp -> do
    case resp of
      ResponseBuilder s _ b -> putMVar mv (statusCode s, A.decode (BSB.toLazyByteString b))
      _ -> putMVar mv (0, Nothing)
    pure ResponseReceived
  takeMVar mv

getSettings :: ApiTestEnv -> IO (Int, Maybe A.Value)
getSettings env = getApiJson env ["api", "settings", "attachments"]

spec :: Spec
spec = describe "Seal.Gateway.AttachmentSettings" $ do
  describe "attachmentSettingsJson" $ do
    it "shows the defaults when nothing is set" $ do
      let v = Just (attachmentSettingsJson defaultRuntimeConfig)
      field "maxUnsentMbPerSession" v `shouldBe` Just (A.Number 200)
      field "maxFileMb" v `shouldBe` Just (A.Number 20)
      field "maxFilesPerMessage" v `shouldBe` Just (A.Number 10)
      (field "defaults" v >>= field "maxUnsentMbPerSession" . Just) `shouldBe` Just (A.Number 200)
      (field "bounds" v >>= field "maxUnsentMbPerSession" . Just)
        `shouldBe` Just (A.object ["min" A..= (1 :: Int), "max" A..= (2048 :: Int)])

  describe "applyAttachmentSettings" $ do
    it "sets a value in range and keeps the others" $ do
      fmap rcAttachments (applyAttachmentSettings (A.object ["maxFileMb" A..= (50 :: Int)]) defaultRuntimeConfig)
        `shouldBe` Right (Just emptyAttachmentsFileConfig { afcMaxFileMb = Just 50 })
    it "null goes back to the default" $ do
      let start = defaultRuntimeConfig { rcAttachments = Just emptyAttachmentsFileConfig { afcMaxFileMb = Just 50 } }
      fmap rcAttachments (applyAttachmentSettings (A.object ["maxFileMb" A..= A.Null]) start)
        `shouldBe` Right Nothing
    it "refuses out-of-range, fractional, non-number and unknown values" $ do
      let refused b = applyAttachmentSettings b defaultRuntimeConfig `shouldSatisfy` either (const True) (const False)
      refused (A.object ["maxUnsentMbPerSession" A..= (0 :: Int)])
      refused (A.object ["maxUnsentMbPerSession" A..= (2049 :: Int)])
      refused (A.object ["maxFileMb" A..= (201 :: Int)])
      refused (A.object ["maxFilesPerMessage" A..= (51 :: Int)])
      refused (A.object ["maxFileMb" A..= (1.5 :: Double)])
      refused (A.object ["maxFileMb" A..= ("20" :: Text)])
      refused (A.object ["somethingElse" A..= (1 :: Int)])
      refused (A.toJSON [1 :: Int])

  describe "GET and PUT /api/settings/attachments" $ runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
    (st0, v0) <- getSettings env
    st0 `shouldBe` 200
    field "maxUnsentMbPerSession" v0 `shouldBe` Just (A.Number 200)
    (st1, v1) <- put env (A.object ["maxUnsentMbPerSession" A..= (300 :: Int), "maxFilesPerMessage" A..= (20 :: Int)])
    st1 `shouldBe` 200
    field "maxUnsentMbPerSession" v1 `shouldBe` Just (A.Number 300)
    field "maxFilesPerMessage" v1 `shouldBe` Just (A.Number 20)
    -- Written to the settings file.
    Right cfg <- loadRuntimeConfig (configFilePath (atePaths env))
    rcAttachments cfg `shouldBe` Just emptyAttachmentsFileConfig
      { afcMaxUnsentMbPerSession = Just 300, afcMaxFilesPerMessage = Just 20 }
    -- Out of range: refused, nothing written.
    (st2, v2) <- put env (A.object ["maxUnsentMbPerSession" A..= (5000 :: Int)])
    st2 `shouldBe` 400
    field "code" v2 `shouldBe` Just "bad_request"
    fmap (field "maxUnsentMbPerSession" . snd) (getSettings env) `shouldReturn` Just (A.Number 300)

  describe "a saved change is announced to open pages; a refused one is not" $ runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
    seen <- newIORef []
    let sid = either (error . show) id (mkSessionId "changes")
    case adBroker (ateDeps env) of
      Just broker -> void (subscribe broker sid (\case BeChanged a -> modifyIORef' seen (a :); _ -> pure ()) (pure ()))
      Nothing -> expectationFailure "the test gateway has no broker"
    (st1, _) <- put env (A.object ["maxUnsentMbPerSession" A..= (5000 :: Int)])
    st1 `shouldBe` 400
    readIORef seen `shouldReturn` []
    (st2, _) <- put env (A.object ["maxFileMb" A..= (5 :: Int)])
    st2 `shouldBe` 200
    readIORef seen `shouldReturn` [ChangedAttachments]

  describe "PUT from another site is refused" $ runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
    used <- newIORef False
    let next = do
          done <- atomicModifyIORef' used (True,)
          pure (if done then BS.empty else "{\"maxFileMb\":5}")
        req = setRequestBodyChunks next defaultRequest
          { requestMethod = methodPut, pathInfo = ["api", "settings", "attachments"]
          , requestHeaders = [("Origin", "https://evil.example")] }
        guarded = apiApp (ateDeps env) { adCanonicalOrigin = Just "https://seal.example" }
    mv <- newEmptyMVar
    void $ guarded req $ \resp -> do
      putMVar mv $ case resp of
        ResponseBuilder s _ _ -> statusCode s
        _ -> 0
      pure ResponseReceived
    takeMVar mv `shouldReturn` 403

  describe "an unreadable settings file" $ runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
    TIO.writeFile (configFilePath (atePaths env)) "this is = = not toml ["
    (st, v) <- getSettings env
    st `shouldBe` 503
    field "code" v `shouldBe` Just "settings_unreadable"
    (st2, v2) <- put env (A.object ["maxFileMb" A..= (5 :: Int)])
    st2 `shouldBe` 503
    field "code" v2 `shouldBe` Just "settings_unreadable"
