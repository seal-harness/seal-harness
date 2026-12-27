{-# LANGUAGE OverloadedStrings #-}
-- | The preview origin: a second listener that serves a static site from its
-- own origin, addressed by a token minted for one folder.
--
-- = Why a token, not a path
--
-- On the gateway origin the previewed folder is a URL segment
-- ('handleSiteFile': @\/api\/files\/site\/\<root\>\/\<rel\>@). That is safe
-- only while nothing can run: a documih without script cannot choose a
-- different root. The moment script is allowed — which is the whole point of
-- a second origin — a URL-addressed root becomes a hole: the page could
-- @fetch@ @\/api\/files\/site\/\<any other folder\>\/@ on its own origin and
-- read the response, because it is same-origin with itself.
--
-- So the folder is pinned server-side at mint time: 'mintPreviewSite' takes a
-- folder and returns a token; the URL carries only the token. A token that
-- was never minted resolves to nothing, and a minted token reaches exactly
-- the folder it was minted for — the confinement ('siteRelPath', the
-- canonical-equality symlink check, 'checkBlockedPath') is then the same
-- check the explorer applies, relative to that one folder.
--
-- = Why the origin is separate
--
-- Script runs on the preview origin, so the origin must not be the gateway's.
-- A different port is a different origin, and 'Seal.Gateway.OriginGuard'
-- refuses another loopback port as the operator's origin, so a scripted page
-- cannot mutate the gateway (403) and cannot read a gateway response (no CORS
-- header is ever sent). The CSP 'sitePreviewOriginCsp' is the matching policy
-- on the response side.
module Seal.Gateway.SitePreviewOrigin
  ( PreviewOriginHandle
  , newPreviewOrigin
  , mintPreviewSite
  , resolvePreviewSite
  , previewOriginUrl
  , previewOriginBaseUrl
  , setPreviewOriginBase
  , previewOriginApp
  , runPreviewOrigin
  ) where

import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding (decodeUtf8)
import Network.HTTP.Types.URI (urlEncode)
import Data.String (fromString)
import Data.IORef
  ( IORef, atomicModifyIORef', newIORef, readIORef, writeIORef )
import Network.HTTP.Types (methodGet, status404)
import Network.Socket
  ( SockAddr (SockAddrInet), Socket, SocketOption (ReuseAddr)
  , SocketType (Stream), addrAddress, addrSocketType, bind, defaultHints
  , getAddrInfo, getSocketName, listen, openSocket, setSocketOption )
import Network.Wai (Application, pathInfo, requestMethod, responseLBS)
import Network.Wai.Handler.Warp (defaultSettings, runSettingsSocket, setHost)
import Data.ByteString.Base64.URL qualified as B64Url

import Seal.Gateway.API
  ( ApiDeps (..), SiteServing (..), serveSiteTree, siteDisabledResponse )
import Seal.Gateway.SitePreview (sitePreviewOriginCsp)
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
-- 24 random bytes, base64url — 32 characters with no padding, so the token
-- is safe as a single URL segment and has no character a path could split
-- on. Every mint is a fresh token: a second press of Preview site does not
-- resurrect the first URL.
mintPreviewSite :: PreviewOriginHandle -> FilePath -> IO Text
mintPreviewSite (PreviewOriginHandle ref _) root = do
  raw <- getRandomBytes 24
  let tok = decodeUtf8 (B64Url.encodeUnpadded raw)
  atomicModifyIORef' ref $ \m -> (Map.insert tok root m, ())
  pure tok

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
  "/s/" <> tok <> (if null rel then "" else "/" <> T.intercalate "/" (map encodeSeg rel))
  where
    encodeSeg = TE.decodeUtf8 . urlEncode True . TE.encodeUtf8

-- | The preview origin's whole application: the site route, and nothing
-- else.
--
-- There is no API here, no WebSocket, no static bundle, no health endpoint:
-- a document running script on this origin can reach nothing but the folder
-- its token pins. Every other path, and every non-GET, answers 404.
previewOriginApp :: ApiDeps -> PreviewOriginHandle -> Application
previewOriginApp deps h req respond =
  case (requestMethod req, pathInfo req) of
    (m, "s" : tok : rest) | m == methodGet -> respond =<< serve req tok rest
    _ -> respond (responseLBS status404 [] "")
  where
    serve _req tok rest = do
      mRoot <- resolvePreviewSite h tok
      case mRoot of
        Nothing -> pure (responseLBS status404 [] "")
        Just root ->
          if not (adFileExplorerEnabled deps)
            then pure siteDisabledResponse
            else serveSiteTree deps (SiteServing
              { srvRoot    = root
              , srvRootSeg = T.pack root
              -- a relative path resolves inside THIS token's site
              , srvUrl     = previewOriginBase tok
              , srvCsp     = sitePreviewOriginCsp
              }) rest

-- | Bind the preview origin's listener and serve it.
--
-- The port is EPHEMERAL (port 0, the OS picks): a fixed port would collide
-- with whatever else is on the machine, and the frontend asks the gateway
-- for the origin instead of being configured with it. The origin actually
-- bound is recorded on the handle before the first request can arrive, so
-- a mint is never answered with a URL that does not answer.
--
-- Binds @host@ — the same host the gateway binds. On a loopback host that
-- is loopback only; a list on a wildcard is the operator's own choice, as
-- it is for the gateway.
runPreviewOrigin :: Text -> ApiDeps -> PreviewOriginHandle -> IO ()
runPreviewOrigin host deps h = do
  sock <- bindPreviewSocket (T.unpack host)
  port <- socketPort sock
  setPreviewOriginBase h ("http://" <> host <> ":" <> T.pack (show port))
  runSettingsSocket (setHost (fromString (T.unpack host)) defaultSettings) sock
    (previewOriginApp deps h)

-- | A listening socket on @host@, port 0 (the OS picks a free port).
bindPreviewSocket :: String -> IO Socket
bindPreviewSocket host = do
  addr : _ <- getAddrInfo (Just defaultHints { addrSocketType = Stream })
                          (Just host) (Just "0")
  sock <- openSocket addr
  setSocketOption sock ReuseAddr 1
  bind sock (addrAddress addr)
  listen sock 8
  pure sock

-- | The port a listening socket actually bound.
socketPort :: Socket -> IO Int
socketPort sock = do
  SockAddrInet p _ <- getSocketName sock
  pure (fromIntegral p)
