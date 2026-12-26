{-# LANGUAGE OverloadedStrings #-}
-- | Loading attached images into a provider request ('Seal.Agent.Images').
module Seal.Agent.ImagesSpec (spec) where

import Data.ByteString (ByteString)
import Data.IORef
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Test.Hspec

import Seal.Agent.Images
import Seal.Attachment
import Seal.Core.Types (ModelId (..))
import Seal.Providers.Class
import Seal.Security.Crypto (sha256Hash)
import Seal.Transcript.TurnFailure (FailureCause (..))

imageBytes :: ByteString
imageBytes = "PNGBYTES"

ref :: AttachmentKind -> ByteString -> AttachmentRef
ref kind bytes = AttachmentRef "att_1" "cat.png"
  (either (error . T.unpack) id (mkUploadName "abc-cat.png")) kind "image/png" 8
  (TE.decodeLatin1 (sha256Hash bytes)) Nothing

request :: AttachmentRef -> CompletionRequest
request r = CompletionRequest (ModelId "m") Nothing
  [Message User [CbAttachment r noImageData, CbText "look"]] [] ToolAuto 16

-- | A loader that counts reads and serves 'imageBytes'.
loader :: Bool -> IORef Int -> ImageLoader
loader supported readCount = ImageLoader
  { _imageLoader_supported = pure supported
  , _imageLoader_read = \_ _ -> modifyIORef' readCount (+ 1) >> pure (Right imageBytes)
  }

firstBlock :: CompletionRequest -> Maybe ContentBlock
firstBlock req = case crMessages req of
  (m : _) -> case msgContent m of
    (b : _) -> Just b
    [] -> Nothing
  [] -> Nothing

spec :: Spec
spec = describe "Seal.Agent.Images" $ do
  it "fills in the bytes of an image whose hash matches" $ do
    readCount <- newIORef 0
    cache <- newImageCache
    r <- loadImages (loader True readCount) cache (request (ref KindImage imageBytes))
    fmap firstBlock r `shouldBe` Right (Just (CbAttachment (ref KindImage imageBytes) (ImageData (Just imageBytes))))

  it "reads each image once per turn" $ do
    readCount <- newIORef 0
    cache <- newImageCache
    _ <- loadImages (loader True readCount) cache (request (ref KindImage imageBytes))
    _ <- loadImages (loader True readCount) cache (request (ref KindImage imageBytes))
    readIORef readCount `shouldReturn` 1

  it "leaves out the bytes of a stored file that was changed" $ do
    readCount <- newIORef 0
    cache <- newImageCache
    r <- loadImages (loader True readCount) cache (request (ref KindImage "OTHER"))
    fmap firstBlock r `shouldBe` Right (Just (CbAttachment (ref KindImage "OTHER") noImageData))

  it "fails with a fixed cause when the provider takes no images" $ do
    readCount <- newIORef 0
    cache <- newImageCache
    r <- loadImages (loader False readCount) cache (request (ref KindImage imageBytes))
    fmap firstBlock r `shouldBe` Left CauseImagesNotSupported
    readIORef readCount `shouldReturn` 0

  it "sends files to any provider without reading them" $ do
    readCount <- newIORef 0
    cache <- newImageCache
    r <- loadImages (loader False readCount) cache (request (ref KindFile imageBytes))
    fmap firstBlock r `shouldBe` Right (Just (CbAttachment (ref KindFile imageBytes) noImageData))
    readIORef readCount `shouldReturn` 0
