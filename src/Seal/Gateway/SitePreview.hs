{-# LANGUAGE OverloadedStrings #-}
-- TEMPORARY RED STUB — every function returns a wrong value on purpose, so
-- the new spec's assertions are seen to fail before the implementation exists.
module Seal.Gateway.SitePreview
  ( SitePathErr (..)
  , siteRelPath
  , siteMediaTypeFor
  , sitePreviewCsp
  , siteMessageCsp
  , escapeHtml
  , siteMessagePage
  ) where

import Data.Text (Text)

newtype SitePathErr = SitePathRefused Text
  deriving stock (Eq, Show)

siteRelPath :: [Text] -> Either SitePathErr [Text]
siteRelPath _ = Right []

siteMediaTypeFor :: FilePath -> Maybe Text
siteMediaTypeFor _ = Nothing

sitePreviewCsp :: Text
sitePreviewCsp = ""

siteMessageCsp :: Text
siteMessageCsp = ""

escapeHtml :: Text -> Text
escapeHtml = id

siteMessagePage :: Text -> Text -> Text
siteMessagePage _ _ = ""
