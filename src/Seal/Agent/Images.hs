-- | Loading attached images into a provider request.
--
-- The transcript keeps only an 'AttachmentRef' per attachment. Just before a
-- request is sent, 'loadImages' reads each image's bytes from the working
-- copy (through the untrusted-side capability, so local and remote mode
-- behave the same) and checks them against the recorded SHA-256. A file that
-- is gone or no longer matches is not sent: the model reads a note saying so
-- instead. A provider that takes no images fails the turn with
-- 'CauseImagesNotSupported'; the image is never silently dropped.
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

-- | Where 'loadImages' gets its answers.
data ImageLoader = ImageLoader
  { _imageLoader_supported :: IO Bool
    -- ^ does the provider's model take images?
  , _imageLoader_read :: UploadName -> Int -> IO (Either Text ByteString)
    -- ^ read a stored upload, at most the given number of bytes
  }

-- | Per-turn memory: the support answer and the bytes already read, keyed
-- by SHA-256, so a turn with several model calls reads each image once.
data ImageCache = ImageCache
  { _imageCache_supported :: IORef (Maybe Bool)
  , _imageCache_bytes :: IORef (Map Text (Maybe ByteString))
  }

newImageCache :: IO ImageCache
newImageCache = ImageCache <$> newIORef Nothing <*> newIORef Map.empty

-- | Whether any message carries an image attachment.
hasImages :: [Message] -> Bool
hasImages msgs =
  not (null [ () | m <- msgs, CbAttachment ref _ <- msgContent m, _attachmentRef_kind ref == KindImage ])

-- | Fill in the bytes of every image attachment in the request, or fail
-- with 'CauseImagesNotSupported' when the request has images and the
-- provider takes none.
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
