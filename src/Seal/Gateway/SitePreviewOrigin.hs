{-# LANGUAGE OverloadedStrings #-}
-- | RED STUB — the preview origin (to be written).
module Seal.Gateway.SitePreviewOrigin
  ( PreviewOriginHandle
  , newPreviewOrigin
  , mintPreviewSite
  , resolvePreviewSite
  , previewOriginUrl
  , previewOriginApp
  ) where

import Data.Text (Text)
import Network.Wai (Application, responseLBS)
import Network.HTTP.Types (status404)
import Seal.Gateway.API (ApiDeps)

data PreviewOriginHandle = PreviewOriginHandle

newPreviewOrigin :: IO PreviewOriginHandle
newPreviewOrigin = pure PreviewOriginHandle

mintPreviewSite :: PreviewOriginHandle -> FilePath -> IO Text
mintPreviewSite _ _ = pure ""

resolvePreviewSite :: PreviewOriginHandle -> Text -> IO (Maybe FilePath)
resolvePreviewSite _ _ = pure Nothing

previewOriginUrl :: Text -> [Text] -> Text
previewOriginUrl _ _ = ""

previewOriginApp :: ApiDeps -> PreviewOriginHandle -> Application
previewOriginApp _ _ _ respond = respond (responseLBS status404 [] "")
