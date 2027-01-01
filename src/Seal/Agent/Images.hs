module Seal.Agent.Images
  ( ImageLoader (..)
  , newImageCache
  , ImageCache
  , loadImages
  , hasImages
  ) where

import Data.ByteString (ByteString)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text.Encoding qualified as TE

import Seal.Attachment (AttachmentKind (..), AttachmentRef (..), UploadName, maxImageBytes)
import Seal.Providers.Class
import Seal.Security.Crypto (sha256Hash)
import Seal.Transcript.TurnFailure (FailureCause (..))

data ImageLoader = ImageLoader
  { _imageLoader_supported :: IO Bool
  , _imageLoader_read :: UploadName -> Int -> IO (Either Text ByteString)
  }

data ImageCache = ImageCache
  { _imageCache_supported :: IORef (Maybe Bool)
  , _imageCache_bytes :: IORef (Map Text (Maybe ByteString))
  }

newImageCache :: IO ImageCache
newImageCache = ImageCache <$> newIORef Nothing <*> newIORef Map.empty

hasImages :: [Message] -> Bool
hasImages msgs =
  not (null [ () | m <- msgs, CbAttachment ref _ <- msgContent m, _attachmentRef_kind ref == KindImage ])

loadImages :: ImageLoader -> ImageCache -> CompletionRequest -> IO (Either FailureCause CompletionRequest)
loadImages loader cache req
  | not (hasImages (crMessages req)) = pure (Right req)
  | otherwise = do
      supported <- cachedSupport
      if not supported
        then pure (Left CauseImagesNotSupported)
        else do
          msgs <- mapM loadMessage (crMessages req)
          pure (Right req { crMessages = msgs })
  where
    cachedSupport = readIORef (_imageCache_supported cache) >>= \case
      Just s -> pure s
      Nothing -> do
        s <- _imageLoader_supported loader
        writeIORef (_imageCache_supported cache) (Just s)
        pure s
    loadMessage m = do
      blocks <- mapM loadBlock (msgContent m)
      pure m { msgContent = blocks }
    loadBlock = \case
      CbAttachment ref _ | _attachmentRef_kind ref == KindImage ->
        CbAttachment ref . ImageData <$> cachedBytes ref
      other -> pure other
    cachedBytes ref = do
      known <- readIORef (_imageCache_bytes cache)
      case Map.lookup (_attachmentRef_sha256 ref) known of
        Just r -> pure r
        Nothing -> do
          r <- _imageLoader_read loader (_attachmentRef_file ref) maxImageBytes
          let checked = case r of
                Right bs | TE.decodeLatin1 (sha256Hash bs) == _attachmentRef_sha256 ref -> Just bs
                _ -> Nothing
          modifyIORef' (_imageCache_bytes cache) (Map.insert (_attachmentRef_sha256 ref) checked)
          pure checked
