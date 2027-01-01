{-# LANGUAGE OverloadedStrings #-}
-- | The preview origin's tokens: the store, and the URL a minted site is
-- served at.
--
-- This module holds no WAI app and imports nothing from "Seal.Gateway.API" —
-- the gateway's own route table mints a token (@POST /api/files/site-preview@)
-- while the preview origin ("Seal.Gateway.SitePreviewOrigin") serves the
-- site, so the shared types live here and neither has to import the other.
--
-- = Why a token, not a path
--
-- The gateway-origin preview addresses its folder in the URL
-- (@\/api\/files\/site\/\<root>\/\<rel…>@, 'Seal.Gateway.API.handleSiteFile').
-- That is safe only while nothing can run: a document without script cannot
-- choose a different root. The moment script is allowed — which is the whole
-- point of the second origin — a URL-addressed root becomes a hole: the page
-- could @fetch@ @\/api\/files\/site\/\<any other folder>\/@ on its own origin
-- and read the answer, because it is same-origin with itself.
--
-- So the folder is pinned server-side when the token is minted, and the URL
-- carries only the token.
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

-- | The minted tokens and the folder each one is pinned to, plus the origin
-- the listener actually bound to.
--
-- The tokens are in memory only: a token dies with the process, and
-- re-minting after a restart is a single POST. Persisting them would make a
-- leaked URL a permanent capability.
--
-- The base URL starts out unknown and is filled in once the listener has
-- bound — the port is ephemeral, so nothing can know it before then. A mint
-- before the listener binds is answered as "no preview origin", never as a
-- URL that does not answer.
data PreviewOriginHandle = PreviewOriginHandle
  (IORef (Map.Map Text FilePath))
  (IORef (Maybe Text))

-- | An empty token store, with no origin bound yet.
newPreviewOrigin :: IO PreviewOriginHandle
newPreviewOrigin = PreviewOriginHandle <$> newIORef Map.empty <*> newIORef Nothing

-- | Mint a token for one folder, and return it.
--
-- 24 random bytes, base64url — 32 characters, so the token is one URL
-- segment and has no character a path could split on. Every mint is a fresh
-- token: a second press of Preview site does not resurrect the first URL.
mintPreviewSite :: PreviewOriginHandle -> FilePath -> IO Text
mintPreviewSite (PreviewOriginHandle ref _) root = do
  raw <- getRandomBytes 24
  let tok = tokenText raw
  atomicModifyIORef' ref $ \m -> (Map.insert tok root m, ())
  pure tok

-- | A token's text: random bytes as unpadded base64url.
tokenText :: ByteString -> Text
tokenText = decodeUtf8 . B64Url.encodeUnpadded

-- | The folder a token was minted for, or 'Nothing' for a token that was
-- never minted.
resolvePreviewSite :: PreviewOriginHandle -> Text -> IO (Maybe FilePath)
resolvePreviewSite (PreviewOriginHandle ref _) tok = Map.lookup tok <$> readIORef ref

-- | The origin the preview listener bound to, e.g. @http:\/\/localhost:18081@,
-- or 'Nothing' before it has bound.
previewOriginBaseUrl :: PreviewOriginHandle -> IO (Maybe Text)
previewOriginBaseUrl (PreviewOriginHandle _ baseRef) = readIORef baseRef

-- | Record the origin the preview listener bound to. Called once, by the
-- listener, after the socket is listening.
setPreviewOriginBase :: PreviewOriginHandle -> Text -> IO ()
setPreviewOriginBase (PreviewOriginHandle _ baseRef) base = writeIORef baseRef (Just base)

-- | The URL of one path inside a minted site: @\/s\/\<token>\/\<rel…>@, each
-- relative segment percent-encoded on its own so a @\/@ inside a segment
-- does not split it. An empty @rel@ is the site root, with the trailing
-- slash a directory URL needs.
previewOriginUrl :: Text -> [Text] -> Text
previewOriginUrl tok rel =
  previewOriginBase tok rel <> (if null rel then "/" else "")

-- | The same URL without any trailing slash: the base a redirect appends
-- @\/@ to.
previewOriginBase :: Text -> [Text] -> Text
previewOriginBase tok rel =
  "/s/" <> tok
    <> (if null rel then "" else "/" <> T.intercalate "/" (map encodeSeg rel))

-- | Percent-encode one path segment. 'urlEncode' escapes everything that
-- could separate or split a segment, including @\/@.
encodeSeg :: Text -> Text
encodeSeg = decodeUtf8 . urlEncode True . encodeUtf8
