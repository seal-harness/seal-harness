{-# LANGUAGE OverloadedStrings #-}
-- | The static-site preview's pure rules: what a URL's segments may say,
-- what a file may be typed as, and the one CSP literal that makes a served
-- page scriptless.
--
-- Every function here is pure. The IO half — reading the bytes through the
-- file explorer — lives in "Seal.Gateway.API" ('handleSiteFile'), which is
-- the caller that turns these answers into responses.
--
-- = Why the CSP is the security boundary
--
-- The preview serves a site's own files from the gateway's origin, so the
-- browser would otherwise run the site's script with the operator's session.
-- Nothing does: the served document carries 'sitePreviewCsp' (a @sandbox@
-- with @allow-same-origin@ and no @allow-scripts@), and the @<iframe>@ in
-- the pane carries the matching @sandbox="allow-same-origin"@ attribute. Both
-- are needed — the header binds the document it is delivered with, the
-- attribute binds the browsing context across navigations — and the absence
-- of @allow-scripts@ is the whole isolation argument. No script is served as
-- a type either: 'siteMediaTypeFor' has no @js@ and no @mjs@.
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

-- | Why a path under the site root was refused. Names the offending
-- segment, so the refusal page can say which part of the path it is.
newtype SitePathErr
  = SitePathRefused Text
  -- ^ the segment the path was refused on
  deriving stock (Eq, Show)

-- | The segments of a URL path under the site root, validated.
--
-- Refuses (@Left@) a segment that could lead out of the site or into a
-- blocked location:
--
--   * any control character;
--   * any segment containing @/@ or @\\@ — @wai@ decodes @%2F@ into a single
--     segment, so @sub%2F.env@ arrives as one segment @\"sub\/.env\"@ and
--     would otherwise slip past a name test;
--   * any @..@ segment (never collapsed: a climbing link is refused, not
--     resolved);
--   * any 'blockedNames' segment (@"\.env"@, @"\.ssh"@, …).
--
-- @.@ and @\"\"@ are dropped, except that the caller consumes a trailing
-- @\"\"@ first as the directory marker (a @dir\/@ URL arrives as
-- @[…, \"dir\", \"\"\@]).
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

-- | The @Content-Type@ to serve a site file with, or 'Nothing' when the
-- extension is not in the closed table (the caller then serves
-- @application\/octet-stream@ with @nosniff@, so the browser never guesses).
--
-- Deliberately closed, and small: HTML, CSS, plain text and the raster image
-- types plus SVG. There is **no** @js@, @mjs@ or @cjs@ (A1: nothing runs) and
-- **no** font type (A1: no web font is served). SVG is here because the
-- preview CSP — a @sandbox@ with no @allow-scripts@ — is what makes it safe
-- as a document, so no separate hardening CSP is needed for it.
--
-- Matching is case-insensitive and on the final suffix only, so
-- @archive.tar.png@ is a PNG and @photo.png.exe@ is not. A name that is
-- nothing but the suffix (@.css@) is a dotfile, not a stylesheet.
siteMediaTypeFor :: FilePath -> Maybe Text
siteMediaTypeFor path
  | T.null stem = Nothing
  | otherwise = lookup (T.toLower ext) siteMediaTypes
  where
    name = T.pack (takeFileName path)
    ext  = T.pack (takeExtension path)
    stem = T.take (T.length name - T.length ext) name

-- | The @Content-Type@ table for the PREVIEW ORIGIN — the same closed table
-- as 'siteMediaTypeFor' plus the types that origin's CSP allows through.
--
-- The scriptless table refuses script and fonts because the gateway origin
-- cannot run them safely (A1). The preview origin is a different origin and
-- its CSP ('sitePreviewOriginCsp') names @script-src@ and @font-src@, so the
-- types must be here or the browser would refuse the site's own files: a
-- @app.js@ served as @application/octet-stream@ with @nosniff@ is not
-- executed at all. @*.json@ is here for the same reason — a @fetch()@ of a
-- JSON file must come back as JSON.
--
-- Everything else is still refused, so an unknown extension is still
-- @application/octet-stream@ with @nosniff@.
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

-- | The whole table: extension (matched lower-cased) to @Content-Type@.
-- Rendered as a list rather than a @case@ so the table reads as one closed
-- set. Both HTML spellings map to the same type.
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

-- | The @Content-Security-Policy@ every response this handler serves
-- carries — HTML, images and SVG alike.
--
-- Every token is load-bearing, and the combination was chosen by
-- measurement, not by copying a snippet:
--
-- * @sandbox allow-same-origin@ — a sandboxed document with no
--   @allow-scripts@ cannot run script, submit a form, open a popup or
--   navigate the top window. @allow-same-origin@ is what lets the page load
--   its own stylesheet and images (a fully opaque origin sends those
--   subresource requests with no cookie, and the gateway answers 401 —
--   measured 2026-12-23). @allow-same-origin@ without @allow-scripts@
--   cannot remove its own sandbox: removing a flag needs script.
-- * @default-src 'none'@ — refuse every unlisted fetch, including a link's
--   @ping@ (a fetch), which is what stops a credentialed POST.
-- * @style-src 'self' 'unsafe-inline'@ — a site's own stylesheet **and** its
--   @<style>@ block and @style=@ attributes must apply. Inline *styles* are
--   not a script vector.
-- * @img-src 'self'@ — the site's own images only; nothing from the internet.
-- * @form-action@ \/ @base-uri 'none'@ — close the document behaviours left.
--
-- This header binds the document it is delivered with. The @<iframe>@ in the
-- pane carries @sandbox=\"allow-same-origin\"@ for the other half: the
-- attribute binds the browsing context and survives navigation. Both are
-- required; neither alone is enough.
sitePreviewCsp :: Text
sitePreviewCsp = T.intercalate "; "
  [ "sandbox allow-same-origin"
  , "default-src 'none'"
  , "style-src 'self' 'unsafe-inline'"
  , "img-src 'self'"
  , "form-action 'none'"
  , "base-uri 'none'"
  ]

-- | The @Content-Security-Policy@ for a preview served from the preview
-- ORIGIN — the second listener, on its own port.
--
-- This is where script is allowed, and the reason it is allowed is that the
-- origin is not the gateway's: a different port is a different origin, so a
-- script running here cannot read a gateway response (no CORS header is ever
-- sent) and cannot mutate the gateway (the mutation guard refuses another
-- loopback port as the operator's origin — 'Seal.Gateway.OriginGuard').
-- 'sitePreviewCsp' stays scriptless for the in-pane preview, which is served
-- from the gateway's own origin.
--
-- Every token:
--
-- * @sandbox allow-scripts allow-same-origin@ — script may run, and the
--   document keeps its own origin so its stylesheet, images and ES modules
--   load with the session cookie (an opaque origin sends those with no
--   cookie — measured 2026-12-23). @allow-same-origin@ with @allow-scripts@
--   lets the document remove its own sandbox, which is harmless here: the
--   sandbox is this document's, and the origin it would keep is the preview
--   origin, not the gateway's.
-- * @default-src 'none'@ — everything unlisted is refused, so no @object@,
--   @frame@ or @worker@ source and no link @ping@.
-- * @script-src 'self' https:@ — the site's own script files and script it
--   loads from the internet. No @'unsafe-inline'@: inline script is not
--   required by a static site and is the one form a CSP cannot audit.
-- * @style-src 'self' 'unsafe-inline' https:@ — the site's stylesheet, its
--   @<style>@ block and @style=@ attributes, and stylesheets it links to.
-- * @img-src 'self' data: https:@ — its own images, inline data URIs, and
--   images from the internet.
-- * @font-src 'self' https:@ — web fonts, but only over https.
-- * @connect-src 'self' https:@ — a page's own @fetch@ of a JSON or text
--   file, and a request to an https endpoint it names.
-- * @form-action@ \/ @base-uri 'none'@ — close the document behaviours left.
--
-- One thing this literal does NOT do: stop a previewed page linking to a
-- gateway page. The @sandbox@ in a response binds only the document it was
-- delivered with, so a link from here navigates the tab to a document with
-- the gateway's own (or no) CSP. That is why the preview is opened in its own
-- origin and why the gateway's mutation guard, not this header, is what stops
-- a scripted page acting as the operator.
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

-- | The refusal page's @Content-Security-Policy@: the same sandbox, no
-- fetches at all, and inline styles so Seal's own message is styled.
siteMessageCsp :: Text
siteMessageCsp = T.intercalate "; "
  [ "sandbox"
  , "default-src 'none'"
  , "style-src 'unsafe-inline'"
  ]

-- | Escape text for HTML element content.
--
-- @&@ is replaced first, so the ampersands the later replacements introduce
-- are not escaped a second time.
escapeHtml :: Text -> Text
escapeHtml t =
  T.replace "\"" "&quot;"
    (T.replace "'" "&#39;"
      (T.replace ">" "&gt;"
        (T.replace "<" "&lt;"
          (T.replace "&" "&amp;" t))))

-- | The one refusal page: @This page isn't part of \<root\>: \<path\>@.
--
-- Both halves are untrusted text (the path more so), so both are escaped and
-- appear as element text only — never in an attribute, never in a URL. The
-- page is self-contained and scriptless, and its inline style reads the
-- app's tokens with a @prefers-color-scheme@ fallback, so Seal's own message
-- matches the pane it sits in.
--
-- @nosniff@ is carried as a @<meta http-equiv>@ here as well as the real
-- response header, because this document is also reachable by direct
-- navigation.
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
