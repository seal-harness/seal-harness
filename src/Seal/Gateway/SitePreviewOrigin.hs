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
  ( previewOriginApp
  , runPreviewOrigin
  , previewOriginAt
  , PreviewOriginHandle
  , newPreviewOrigin
  , mintPreviewSite
  , resolvePreviewSite
  , previewOriginUrl
  , previewOriginBaseUrl
  , setPreviewOriginBase
  ) where

import Data.Text (Text)
import Data.Text qualified as T
import Data.String (fromString)
import Network.HTTP.Types (methodGet, status404)
import Network.Socket
  ( SockAddr (SockAddrInet), Socket, SocketOption (ReuseAddr)
  , SocketType (Stream), addrAddress, addrSocketType, bind, defaultHints
  , getAddrInfo, getSocketName, listen, openSocket, setSocketOption )
import Network.Wai (Application, pathInfo, requestMethod, responseLBS)
import Network.Wai.Handler.Warp (defaultSettings, runSettingsSocket, setHost)
import Network.Wai.Handler.WarpTLS (runTLSSocket, tlsSettings)

import Seal.Gateway.API
  ( ApiDeps (..), SiteServing (..), serveSiteTree, siteDisabledResponse )
import Seal.Gateway.Config (GatewayConfig (..), tlsEnabled)
import Seal.Gateway.PreviewToken
  ( PreviewOriginHandle, mintPreviewSite, newPreviewOrigin, previewOriginBase
  , previewOriginBaseUrl, previewOriginUrl, resolvePreviewSite
  , setPreviewOriginBase )
import Seal.Gateway.SitePreview
  ( sitePreviewOriginCsp, sitePreviewOriginMediaTypeFor )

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
              , srvMediaType = sitePreviewOriginMediaTypeFor
              }) rest

-- | The origin a preview listener on @host@ and @port@ serves at.
--
-- The scheme follows the gateway's: an @https@ gateway serves its preview
-- over @https@ too, because an @http@ frame under an @https@ page is mixed
-- content and the browser refuses it. The same certificate covers it — the
-- generated cert's SANs name the host, and ports are not in a certificate.
previewOriginAt :: GatewayConfig -> Text -> Int -> Text
previewOriginAt cfg host port =
  (if tlsEnabled cfg then "https://" else "http://")
    <> host <> ":" <> T.pack (show port)

-- | Bind the preview origin's listener and serve it.
--
-- The port is EPHEMERAL (port 0, the OS picks): a fixed port would collide
-- with whatever else is on the machine, and the frontend asks the gateway
-- for the origin instead of being configured with it. The origin actually
-- bound is recorded on the handle before the first request can arrive, so
-- a mint is never answered with a URL that does not answer.
--
-- Binds @host@ — the same host the gateway binds. On a loopback host that
-- is loopback only; a bind on a wildcard is the operator's own choice, as
-- it is for the gateway.
--
-- Under TLS the listener serves HTTPS with the gateway's own certificate:
-- an @http@ preview under an @https@ gateway is mixed content.
runPreviewOrigin :: GatewayConfig -> ApiDeps -> PreviewOriginHandle -> IO ()
runPreviewOrigin cfg deps h = do
  let host = gcHost cfg
  sock <- bindPreviewSocket (T.unpack host)
  port <- socketPort sock
  setPreviewOriginBase h (previewOriginAt cfg host port)
  let settings = setHost (fromString (T.unpack host)) defaultSettings
      app = previewOriginApp deps h
  case (gcTlsCert cfg, gcTlsKey cfg) of
    (Just cert, Just key) ->
      runTLSSocket (tlsSettings (T.unpack cert) (T.unpack key)) settings sock app
    _ -> runSettingsSocket settings sock app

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
