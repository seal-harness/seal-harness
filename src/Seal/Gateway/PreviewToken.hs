{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.PreviewToken
  ( PreviewOriginHandle
  , newPreviewOrigin
  , mintPreviewSite
  , resolvePreviewSite
  , previewOriginBaseUrl
  , setPreviewOriginBase
  , previewOriginUrl
  , previewOriginBase
  ) where

import Data.ByteString (ByteString)
import Data.ByteString.Base64.URL qualified as B64Url
import Data.Map.Strict qualified as Map
import Data.IORef
  ( IORef, atomicModifyIORef', newIORef, readIORef, writeIORef )
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8, encodeUtf8)
import Network.HTTP.Types.URI (urlEncode)

import Seal.Security.Crypto (getRandomBytes)

data PreviewOriginHandle = PreviewOriginHandle
  (IORef (Map.Map Text FilePath))
  (IORef (Maybe Text))

newPreviewOrigin :: IO PreviewOriginHandle
newPreviewOrigin = PreviewOriginHandle <$> newIORef Map.empty <*> newIORef Nothing

mintPreviewSite :: PreviewOriginHandle -> FilePath -> IO Text
mintPreviewSite (PreviewOriginHandle ref _) root = do
  raw <- getRandomBytes 24
  let tok = tokenText raw
  atomicModifyIORef' ref $ \m -> (Map.insert tok root m, ())
  pure tok

tokenText :: ByteString -> Text
tokenText = decodeUtf8 . B64Url.encodeUnpadded

resolvePreviewSite :: PreviewOriginHandle -> Text -> IO (Maybe FilePath)
resolvePreviewSite (PreviewOriginHandle ref _) tok = Map.lookup tok <$> readIORef ref

previewOriginBaseUrl :: PreviewOriginHandle -> IO (Maybe Text)
previewOriginBaseUrl (PreviewOriginHandle _ baseRef) = readIORef baseRef

setPreviewOriginBase :: PreviewOriginHandle -> Text -> IO ()
setPreviewOriginBase (PreviewOriginHandle _ baseRef) base = writeIORef baseRef (Just base)

previewOriginUrl :: Text -> [Text] -> Text
previewOriginUrl tok rel =
  previewOriginBase tok rel <> (if null rel then "/" else "")

previewOriginBase :: Text -> [Text] -> Text
previewOriginBase tok rel =
  "/s/" <> tok
    <> (if null rel then "" else "/" <> T.intercalate "/" (map encodeSeg rel))

encodeSeg :: Text -> Text
encodeSeg = decodeUtf8 . urlEncode True . encodeUtf8
