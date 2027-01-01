{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.SitePreview
  ( SitePathErr (..)
  , siteRelPath
  , siteMediaTypeFor
  , sitePreviewOriginMediaTypeFor
  , sitePreviewCsp
  , sitePreviewOriginCsp
  , siteMessageCsp
  , escapeHtml
  , siteMessagePage
  ) where

import Control.Applicative ((<|>))
import Data.Char (isControl)
import Data.Text (Text)
import Data.Text qualified as T
import System.FilePath (takeExtension, takeFileName)

import Seal.Security.Path (blockedNames)

newtype SitePathErr
  = SitePathRefused Text
  deriving stock (Eq, Show)

siteRelPath :: [Text] -> Either SitePathErr [Text]
siteRelPath = fmap concat . traverse seg
  where
    seg s
      | s == "." || T.null s = Right []
      | T.any isControl s || T.any (\c -> c == '/' || c == '\\') s =
          Left (SitePathRefused s)
      | s == ".." = Left (SitePathRefused s)
      | T.unpack s `elem` blockedNames = Left (SitePathRefused s)
      | otherwise = Right [s]

siteMediaTypeFor :: FilePath -> Maybe Text
siteMediaTypeFor path
  | T.null stem = Nothing
  | otherwise = lookup (T.toLower ext) siteMediaTypes
  where
    name = T.pack (takeFileName path)
    ext  = T.pack (takeExtension path)
    stem = T.take (T.length name - T.length ext) name

sitePreviewOriginMediaTypeFor :: FilePath -> Maybe Text
sitePreviewOriginMediaTypeFor path = siteMediaTypeFor path <|> originExtra
  where
    name = T.pack (takeFileName path)
    ext  = T.pack (takeExtension path)
    stem = T.take (T.length name - T.length ext) name
    originExtra
      | T.null stem = Nothing
      | otherwise   = lookup (T.toLower ext) originMediaTypes

-- | The types only the preview origin serves. JavaScript, web fonts, and
-- JSON — each one a type the scriptless table must NOT carry.
originMediaTypes :: [(Text, Text)]
originMediaTypes =
  [ (".js",   "text/javascript")
  , (".mjs",  "text/javascript")
  , (".cjs",  "text/javascript")
  , (".json", "application/json")
  , (".woff",  "font/woff")
  , (".woff2", "font/woff2")
  , (".ttf",   "font/ttf")
  , (".otf",   "font/otf")
  ]

siteMediaTypes :: [(Text, Text)]
siteMediaTypes =
  [ (".html", "text/html; charset=utf-8")
  , (".htm", "text/html; charset=utf-8")
  , (".css", "text/css")
  , (".txt", "text/plain; charset=utf-8")
  , (".png", "image/png")
  , (".jpg", "image/jpeg")
  , (".jpeg", "image/jpeg")
  , (".gif", "image/gif")
  , (".webp", "image/webp")
  , (".avif", "image/avif")
  , (".bmp", "image/bmp")
  , (".ico", "image/x-icon")
  , (".svg", "image/svg+xml")
  ]

sitePreviewCsp :: Text
sitePreviewCsp = T.intercalate "; "
  [ "sandbox allow-same-origin"
  , "default-src 'none'"
  , "style-src 'self' 'unsafe-inline'"
  , "img-src 'self'"
  , "form-action 'none'"
  , "base-uri 'none'"
  ]

sitePreviewOriginCsp :: Text
sitePreviewOriginCsp = T.intercalate "; "
  [ "sandbox allow-scripts allow-same-origin"
  , "default-src 'none'"
  , "script-src 'self' https:"
  , "style-src 'self' 'unsafe-inline' https:"
  , "img-src 'self' data: https:"
  , "font-src 'self' https:"
  , "connect-src 'self' https:"
  , "form-action 'none'"
  , "base-uri 'none'"
  ]

siteMessageCsp :: Text
siteMessageCsp = T.intercalate "; "
  [ "sandbox"
  , "default-src 'none'"
  , "style-src 'unsafe-inline'"
  ]

escapeHtml :: Text -> Text
escapeHtml t =
  T.replace "\"" "&quot;"
    (T.replace "'" "&#39;"
      (T.replace ">" "&gt;"
        (T.replace "<" "&lt;"
          (T.replace "&" "&amp;" t))))

siteMessagePage :: Text -> Text -> Text
siteMessagePage root path =
  T.concat
    [ "<!DOCTYPE html><html><head><meta charset=\"utf-8\">"
    , "<meta http-equiv=\"x-content-type-options\" content=\"nosniff\">"
    , "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
    , "<title>Not part of this site</title>"
    , "<style>"
    , ":root{color-scheme:light dark}"
    , "body{margin:0;padding:24px;font-family:system-ui,sans-serif;line-height:1.5;"
    , "color:var(--text,#0F1A2E);background:var(--surface,#FFFFFF)}"
    , ".muted{color:var(--muted,#46546E)}"
    , "@media (prefers-color-scheme: dark){body{color:var(--text,#E6EDF7);"
    , "background:var(--surface,#111A2B)}.muted{color:var(--muted,#A0AEC6)}}"
    , "p{margin:0;max-width:60ch;overflow-wrap:anywhere}"
    , "</style></head><body><p>"
    , "<span class=\"muted\">This page isn&#39;t part of</span> "
    , escapeHtml root
    , ":"
    , " "
    , escapeHtml path
    , "</p></body></html>"
    ]
