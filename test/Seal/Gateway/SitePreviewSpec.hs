{-# LANGUAGE OverloadedStrings #-}
-- | Tests for the static-site preview's pure rules
-- ('Seal.Gateway.SitePreview').
--
-- Everything here is the security boundary of the preview: what a URL's
-- segments may say, what a file may be typed as, and the one CSP literal
-- that makes a served page scriptless. Every dangerous case gets an
-- explicit negative test.
module Seal.Gateway.SitePreviewSpec (spec) where

import Data.Either (isLeft)
import Data.Text qualified as T
import qualified Network.HTTP.Types.URI as U
import Test.Hspec

import Seal.Gateway.SitePreview
  ( SitePathErr (..)
  , escapeHtml
  , siteMediaTypeFor
  , sitePreviewOriginMediaTypeFor
  , siteMessageCsp
  , siteMessagePage
  , sitePreviewCsp
  , sitePreviewOriginCsp
  , siteRelPath
  )

spec :: Spec
spec = describe "Seal.Gateway.SitePreview" $ do
  describe "siteRelPath — accepted paths" $ do
    it "accepts an ordinary relative path" $
      siteRelPath ["a", "b"] `shouldBe` Right ["a", "b"]

    it "accepts a single file name" $
      siteRelPath ["index.html"] `shouldBe` Right ["index.html"]

    it "accepts no segments at all (the bare root)" $
      siteRelPath [] `shouldBe` Right []

    it "drops \".\" segments" $
      siteRelPath [".", "a", ".", "b"] `shouldBe` Right ["a", "b"]

    it "drops empty segments" $
      siteRelPath ["a", "", "b"] `shouldBe` Right ["a", "b"]

    it "drops a trailing empty segment too — the caller consumes that one first" $
      -- wai hands `about/` as [..., "about", ""]. The CALLER consumes the
      -- trailing "" as the directory marker (that is U2's handler, not this
      -- module), so by the time siteRelPath sees a list, any "" left in it
      -- — trailing included — is dropped like the rest.
      siteRelPath ["about", ""] `shouldBe` Right ["about"]

  describe "siteRelPath — refused paths" $ do
    it "refuses a segment containing a slash (wai decodes %2F into one segment)" $
      siteRelPath ["sub/.env"] `shouldSatisfy` isLeft

    it "refuses a segment containing a backslash" $
      siteRelPath ["sub\\.env"] `shouldSatisfy` isLeft

    it "refuses a bare .. segment" $
      siteRelPath [".."] `shouldSatisfy` isLeft

    it "refuses a .. segment anywhere in the path" $
      siteRelPath ["a", "..", "b"] `shouldSatisfy` isLeft

    it "refuses a segment with a control character" $
      siteRelPath ["a\nb"] `shouldSatisfy` isLeft

    it "refuses a NUL" $
      siteRelPath ["a\NULb"] `shouldSatisfy` isLeft

    it "refuses every blocked name" $ do
      siteRelPath [".env"] `shouldSatisfy` isLeft
      siteRelPath [".ssh"] `shouldSatisfy` isLeft
      siteRelPath [".gnupg"] `shouldSatisfy` isLeft
      siteRelPath [".netrc"] `shouldSatisfy` isLeft
      siteRelPath [".seal"] `shouldSatisfy` isLeft

    it "refuses a blocked name nested inside the site" $
      siteRelPath ["sub", ".env"] `shouldSatisfy` isLeft

    it "names the offending segment in the error" $
      siteRelPath ["a", "..", "b"] `shouldBe` Left (SitePathRefused "..")

  describe "siteMediaTypeFor — the closed extension table" $ do
    it "types HTML as text/html; charset=utf-8" $ do
      siteMediaTypeFor "index.html" `shouldBe` Just "text/html; charset=utf-8"
      siteMediaTypeFor "about.htm" `shouldBe` Just "text/html; charset=utf-8"

    it "types CSS as text/css" $
      siteMediaTypeFor "style.css" `shouldBe` Just "text/css"

    it "types plain text as text/plain; charset=utf-8" $
      siteMediaTypeFor "README.txt" `shouldBe` Just "text/plain; charset=utf-8"

    it "matches the extension case-insensitively" $ do
      siteMediaTypeFor "a.CSS" `shouldBe` Just "text/css"
      siteMediaTypeFor "A.HtMl" `shouldBe` Just "text/html; charset=utf-8"

    it "types every raster image type" $ do
      siteMediaTypeFor "a.png" `shouldBe` Just "image/png"
      siteMediaTypeFor "a.jpg" `shouldBe` Just "image/jpeg"
      siteMediaTypeFor "a.jpeg" `shouldBe` Just "image/jpeg"
      siteMediaTypeFor "a.gif" `shouldBe` Just "image/gif"
      siteMediaTypeFor "a.webp" `shouldBe` Just "image/webp"
      siteMediaTypeFor "a.avif" `shouldBe` Just "image/avif"
      siteMediaTypeFor "a.bmp" `shouldBe` Just "image/bmp"
      siteMediaTypeFor "a.ico" `shouldBe` Just "image/x-icon"

    it "types SVG as the image type (the preview CSP is what makes it safe as a document)" $
      siteMediaTypeFor "logo.svg" `shouldBe` Just "image/svg+xml"

    it "refuses script (A1: nothing runs)" $ do
      siteMediaTypeFor "app.js" `shouldBe` Nothing
      siteMediaTypeFor "app.mjs" `shouldBe` Nothing
      siteMediaTypeFor "app.cjs" `shouldBe` Nothing

    it "refuses web fonts (A1: no font is served)" $ do
      siteMediaTypeFor "a.woff" `shouldBe` Nothing
      siteMediaTypeFor "a.woff2" `shouldBe` Nothing
      siteMediaTypeFor "a.ttf" `shouldBe` Nothing
      siteMediaTypeFor "a.otf" `shouldBe` Nothing
      siteMediaTypeFor "a.eot" `shouldBe` Nothing

    it "refuses an unknown extension" $
      siteMediaTypeFor "x.unknown" `shouldBe` Nothing

    it "refuses a file with no extension" $
      siteMediaTypeFor "LICENSE" `shouldBe` Nothing

    it "refuses a dotfile whose whole name is the suffix" $
      siteMediaTypeFor ".css" `shouldBe` Nothing

    it "matches on the final suffix only" $ do
      siteMediaTypeFor "archive.tar.png" `shouldBe` Just "image/png"
      siteMediaTypeFor "photo.png.exe" `shouldBe` Nothing

  describe "sitePreviewOriginMediaTypeFor — the preview origin's table" $ do
    -- The preview origin serves the site where script and web fonts ARE
    -- allowed (sitePreviewOriginCsp), so its table is the scriptless one
    -- plus those types. Serving app.js as octet-stream + nosniff would make
    -- the browser refuse to execute the site's own script.

    it "serves the site's own script as JavaScript" $ do
      sitePreviewOriginMediaTypeFor "app.js" `shouldBe` Just "text/javascript"
      sitePreviewOriginMediaTypeFor "app.mjs" `shouldBe` Just "text/javascript"
      sitePreviewOriginMediaTypeFor "app.cjs" `shouldBe` Just "text/javascript"

    it "types JavaScript case-insensitively" $
      sitePreviewOriginMediaTypeFor "APP.JS" `shouldBe` Just "text/javascript"

    it "serves web fonts" $ do
      sitePreviewOriginMediaTypeFor "a.woff" `shouldBe` Just "font/woff"
      sitePreviewOriginMediaTypeFor "a.woff2" `shouldBe` Just "font/woff2"
      sitePreviewOriginMediaTypeFor "a.ttf" `shouldBe` Just "font/ttf"
      sitePreviewOriginMediaTypeFor "a.otf" `shouldBe` Just "font/otf"

    it "types the site's JSON data so a fetch() of it returns JSON" $
      sitePreviewOriginMediaTypeFor "data.json" `shouldBe` Just "application/json"

    it "keeps every type the scriptless table has" $ do
      sitePreviewOriginMediaTypeFor "index.html" `shouldBe` Just "text/html; charset=utf-8"
      sitePreviewOriginMediaTypeFor "style.css" `shouldBe` Just "text/css"
      sitePreviewOriginMediaTypeFor "logo.svg" `shouldBe` Just "image/svg+xml"
      sitePreviewOriginMediaTypeFor "a.png" `shouldBe` Just "image/png"

    it "still refuses an unknown extension" $
      sitePreviewOriginMediaTypeFor "x.unknown" `shouldBe` Nothing

    it "still refuses a dotfile whose whole name is the suffix" $ do
      sitePreviewOriginMediaTypeFor ".js" `shouldBe` Nothing
      sitePreviewOriginMediaTypeFor ".css" `shouldBe` Nothing

    it "does NOT widen the scriptless gateway-origin table" $ do
      -- The gateway origin is still A1's: no script, no fonts.
      siteMediaTypeFor "app.js" `shouldBe` Nothing
      siteMediaTypeFor "a.woff2" `shouldBe` Nothing

  describe "sitePreviewCsp — the one literal every served response carries" $ do
    let csp = sitePreviewCsp
        directives = T.splitOn "; " csp

    it "is the pinned token list, in order" $
      directives `shouldBe`
        [ "sandbox allow-same-origin"
        , "default-src 'none'"
        , "style-src 'self' 'unsafe-inline'"
        , "img-src 'self'"
        , "form-action 'none'"
        , "base-uri 'none'"
        ]

    it "never allows script (no allow-scripts token)" $
      csp `shouldNotSatisfy` T.isInfixOf "allow-scripts"

    it "keeps the page same-origin so its own stylesheet and images load" $
      directives `shouldSatisfy` elem "sandbox allow-same-origin"

    it "denies script execution by default" $
      directives `shouldSatisfy` elem "default-src 'none'"

    it "permits inline styles so a site's own style block applies" $
      directives `shouldSatisfy` elem "style-src 'self' 'unsafe-inline'"

    it "permits only the site's own images" $
      directives `shouldSatisfy` elem "img-src 'self'"

    it "denies form submission and base-uri rewriting" $ do
      directives `shouldSatisfy` elem "form-action 'none'"
      directives `shouldSatisfy` elem "base-uri 'none'"

    it "is a single header value (no newline)" $
      csp `shouldNotSatisfy` T.isInfixOf "\n"

  describe "siteMessageCsp — the message page's CSP" $ do
    let csp = siteMessageCsp
        directives = T.splitOn "; " csp

    it "is the pinned token list, in order" $
      directives `shouldBe`
        [ "sandbox"
        , "default-src 'none'"
        , "style-src 'unsafe-inline'"
        ]

    it "never allows script" $
      csp `shouldNotSatisfy` T.isInfixOf "allow-scripts"

  describe "sitePreviewOriginCsp — the preview origin's CSP" $ do
    -- The second listener serves the site from its OWN origin (a different
    -- port), so script may run there: it is not the gateway's origin.
    let csp = sitePreviewOriginCsp
        directives = T.splitOn "; " csp

    it "is the pinned token list, in order" $
      directives `shouldBe`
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

    it "lets the site run its own script and the script it loads" $
      directives `shouldSatisfy` elem "script-src 'self' https:"

    it "still refuses inline script (no unsafe-inline in script-src)" $ do
      csp `shouldNotSatisfy` T.isInfixOf "script-src 'unsafe-inline'"
      csp `shouldNotSatisfy` T.isInfixOf "script-src 'self' 'unsafe-inline'"

    it "still refuses object, frame and worker sources" $ do
      csp `shouldNotSatisfy` T.isInfixOf "object-src"
      csp `shouldNotSatisfy` T.isInfixOf "frame-src"
      csp `shouldNotSatisfy` T.isInfixOf "worker-src"
      directives `shouldSatisfy` elem "default-src 'none'"

    it "is a single header value (no newline)" $
      csp `shouldNotSatisfy` T.isInfixOf "\n"

    it "is a different literal from the gateway-origin one" $
      csp `shouldNotBe` sitePreviewCsp

  describe "escapeHtml" $ do
    it "replaces & FIRST, so an escape's own & is not escaped again" $
      escapeHtml "a & <b>" `shouldBe` "a &amp; &lt;b&gt;"

    it "escapes the five characters that matter in element text" $
      escapeHtml "<script>\"x\" & 'y'</script>"
        `shouldBe` "&lt;script&gt;&quot;x&quot; &amp; &#39;y&#39;&lt;/script&gt;"

    it "leaves ordinary text alone" $
      escapeHtml "Hello, world." `shouldBe` "Hello, world."

  describe "siteMessagePage — the one refusal page" $ do
    let page = T.unpack (siteMessagePage "/srv/www" "about/missing.html")

    it "names the root and the path as element text" $ do
      T.pack page `shouldSatisfy` T.isInfixOf "This page isn&#39;t part of"
      T.pack page `shouldSatisfy` T.isInfixOf "/srv/www"
      T.pack page `shouldSatisfy` T.isInfixOf "about/missing.html"

    it "keeps the root and path out of attributes" $ do
      -- The path is the untrusted half: it must never become an attribute
      -- value or a URL, only text.
      T.pack page `shouldSatisfy` (not . T.isInfixOf "<a ")
      T.pack page `shouldSatisfy` (not . T.isInfixOf "href")

    it "escapes a script-y path, as the server decodes it from the URL" $ do
      -- The URL `%3Cscript%3E` arrives DECODED (wai decodes path segments
      -- before the dispatcher sees them), so the page is handed the real
      -- angle brackets and must escape them itself.
      let decoded = T.intercalate "/" (drop 4 (U.decodePathSegments "/api/files/site/%2Fsrv%2Fwww/%3Cscript%3E"))
          sneaky = siteMessagePage "/srv/www" decoded
      decoded `shouldBe` "<script>"
      sneaky `shouldNotSatisfy` T.isInfixOf "<script>"
      sneaky `shouldSatisfy` T.isInfixOf "&lt;script&gt;"

    it "escapes a script-y root" $ do
      let sneaky = T.unpack (siteMessagePage "/srv/<script>" "index.html")
      T.pack sneaky `shouldNotSatisfy` T.isInfixOf "<script>"

    it "declares UTF-8 and pins the type with a nosniff meta" $ do
      T.pack page `shouldSatisfy` T.isInfixOf "<meta charset=\"utf-8\">"
      -- The VALUE, not just the attribute name: a meta saying
      -- content="text/html" would satisfy a name-only check, and is
      -- exactly the sniffing risk the tag exists to prevent.
      T.pack page `shouldSatisfy` T.isInfixOf
        "<meta http-equiv=\"x-content-type-options\" content=\"nosniff\">"

    it "is a complete document with no script" $ do
      T.pack page `shouldSatisfy` T.isInfixOf "<!DOCTYPE html>"
      T.pack page `shouldSatisfy` (not . T.isInfixOf "<script")

    it "wears the app's three tokens (--text, --surface, --muted) with fallbacks" $ do
      -- The pane is Seal's own; its message matches the pane it sits in.
      T.pack page `shouldSatisfy` T.isInfixOf "var(--text,"
      T.pack page `shouldSatisfy` T.isInfixOf "var(--surface,"
      T.pack page `shouldSatisfy` T.isInfixOf "var(--muted,"

    it "has an inline style block with a prefers-color-scheme fallback" $ do
      -- Stated limitation (design §5.11): the message page follows the OS
      -- colour scheme, not the stored theme choice. It cannot read the
      -- theme — the page is served, not scripted.
      T.pack page `shouldSatisfy` T.isInfixOf "<style>"
      T.pack page `shouldSatisfy` T.isInfixOf "prefers-color-scheme: dark"

    it "is self-contained: no external reference of any kind" $ do
      T.pack page `shouldSatisfy` (not . T.isInfixOf "src=")
      T.pack page `shouldSatisfy` (not . T.isInfixOf "href")
      T.pack page `shouldSatisfy` (not . T.isInfixOf "http://")
      T.pack page `shouldSatisfy` (not . T.isInfixOf "https://")

    it "names one path in the message, never a list of candidates" $ do
      -- Exactly one root and one path: a second occurrence would mean the
      -- untrusted text leaked into another context.
      T.count "/srv/www" (T.pack page) `shouldBe` 1
      T.count "about/missing.html" (T.pack page) `shouldBe` 1
