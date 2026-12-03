{-# LANGUAGE OverloadedStrings #-}
-- | The assembled Warp application: the REST API routes + static file
-- serving with SPA fallback + the non-loopback bind warning. The WS
-- stream server is MOUNTED in the same application (via
-- 'Seal.Gateway.Stream.streamMiddleware'), so the gateway serves HTTP and
-- WebSocket traffic on a single port.
module Seal.Gateway.Server
  ( gatewayApp
  , gatewayAppWithStream
  , announceAccessChanges
  , isAccessChange
  , requestTimingMiddleware
  , requestTimingMiddlewareWith
  , runGateway
  , isExposedBind
  , warpSettingsFor
  ) where

import Data.ByteString.Char8 qualified as BC
import Control.Monad (when)
import Data.ByteString.Lazy qualified as LBS
import Data.Char (toLower)
import Data.List (isPrefixOf)
import Data.Map.Strict qualified as Map
import Data.String (fromString)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (diffUTCTime, getCurrentTime)
import Katip (Severity (..), ls)
import Network.HTTP.Types (Method, methodDelete, methodPost, methodPut, status200, status404, statusIsSuccessful)
import Network.HTTP.Types qualified as HT (statusCode)
import Network.HTTP.Types.Header (ResponseHeaders)
import Network.Wai
  ( Application, pathInfo, requestMethod, responseFile
  , responseLBS, responseStatus, Response )
import Network.Wai.Handler.Warp
  ( defaultSettings, runSettings, setHost, setPort, setTimeout, Settings )
import Network.Wai.Handler.WarpTLS (runTLS, tlsSettings)
import System.Directory (doesFileExist)
import System.FilePath ((</>), takeExtension)

import Seal.Gateway.AccessControl
  ( AccessControlHandle, accessControlMiddleware )
import Seal.Gateway.API (apiApp, ApiDeps (..))
import Seal.Gateway.Broadcast (broadcastChanged)
import Seal.Gateway.Config (GatewayConfig (..), tlsEnabled)
import Seal.Gateway.Embedded (embeddedAssets)
import Seal.Gateway.Stream (StreamGuard, streamMiddleware)
import Seal.Gateway.StreamBroker (StreamBroker)
import Seal.Gateway.Types.Stream (ChangedArea (..))
import Seal.Logging.Logger (SealLogger, logIO)
import Seal.Security.Path
  ( PathError (..)
  , WorkspaceRoot (..)
  , getSafePath
  , mkSafePath
  )

-- | The assembled WAI application: the REST API routes, then static file
-- serving. When a @static_dir@ is configured, serves from disk (dev path);
-- otherwise falls back to the compile-time-embedded asset map (release
-- default). Each request is wrapped with 'requestTimingMiddleware' so the
-- method, path, status, and duration are logged via Katip for observability.
--
-- The optional 'AccessControlHandle' gates the @\/api\/*@ branch only: the
-- static bundle must always load, because the setup screen is part of it
-- (design §7 "Where the middleware sits").
gatewayApp :: SealLogger -> Maybe AccessControlHandle -> ApiDeps -> Maybe FilePath -> Application
gatewayApp logger mAccess deps mStaticDir =
  requestTimingMiddleware logger $ \req respond ->
    case pathInfo req of
      ("api" : _) -> gatedApi req respond
      _ -> case mStaticDir of
        Just staticDir -> serveStatic staticDir req respond
        Nothing        -> serveEmbedded req respond
  where
    gatedApi = case mAccess of
      Nothing     -> apiApp deps
      Just access -> announceAccessChanges (adBroker deps) (accessControlMiddleware access (apiApp deps))

-- | Tell open pages that the passkeys changed after a request that changes
-- them succeeds. The auth routes live in the access-control middleware,
-- which has no broker, so the change is read off the response here: only a
-- 2xx announces, so a refused or unauthenticated request sends nothing.
announceAccessChanges :: Maybe StreamBroker -> Application -> Application
announceAccessChanges mBroker inner req respond
  | isAccessChange (requestMethod req) (pathInfo req) =
      inner req $ \resp -> do
        when (statusIsSuccessful (responseStatus resp)) $
          broadcastChanged mBroker ChangedAccess
        respond resp
  | otherwise = inner req respond

-- | The auth requests that change the passkeys or their use: renaming or
-- removing one, adding one, and confirming with one (which records its use
-- and can make a link to add another).
isAccessChange :: Method -> [Text] -> Bool
isAccessChange m = \case
  ["api", "auth", "credentials", "verify"] -> m == methodPost
  ["api", "auth", "credentials", "options"] -> False
  ["api", "auth", "credentials", _]        -> m == methodPut || m == methodDelete
  ["api", "auth", "enroll", "verify"]      -> m == methodPost
  _                                        -> False

-- | The assembled application WITH the WebSocket stream endpoint mounted
-- on the same port.
--
-- The WS upgrade is handled by 'streamMiddleware'; every non-WebSocket
-- request falls through to the ordinary gateway app. This is what makes
-- the gateway single-port: one listener, one bind, no second port to
-- collide with.
gatewayAppWithStream
  :: SealLogger
  -> Maybe AccessControlHandle
  -> ApiDeps
  -> Maybe FilePath
  -> StreamGuard
  -> StreamBroker
  -> Application
gatewayAppWithStream logger mAccess deps mStaticDir guard broker =
  streamMiddleware guard broker (gatewayApp logger mAccess deps mStaticDir)

-- | WAI middleware that logs each request's HTTP method, path, response
-- status, and total duration (in milliseconds) via the Katip 'SealLogger'.
requestTimingMiddleware :: SealLogger -> Application -> Application
requestTimingMiddleware logger = requestTimingMiddlewareWith (logIO logger InfoS . ls)

-- | Like 'requestTimingMiddleware' but with an injectable logger (for
-- tests).
requestTimingMiddlewareWith :: (String -> IO ()) -> Application -> Application
requestTimingMiddlewareWith logger innerApp req respond = do
  startTime <- getCurrentTime
  innerApp req $ \resp -> do
    endTime <- getCurrentTime
    let durationMs = floor (diffUTCTime endTime startTime * 1000) :: Int
        method = BC.unpack (requestMethod req)
        path = "/" <> T.unpack (T.intercalate "/" (pathInfo req))
        status = HT.statusCode (responseStatus resp)
    logger ("HTTP " <> method <> " " <> path <> " -> " <> show status <> " (" <> show durationMs <> "ms)")
    respond resp

-- | Serve from the compile-time-embedded asset map. Traversal is
-- structurally impossible (pure Map lookup, no filesystem involved).
-- SPA routes fall back to the embedded @index.html@; misses on
-- asset-like extensions 404 (so a bad asset URL never returns HTML).
-- When the map is empty (fresh checkout / pure nix build), returns a
-- helpful HTML page explaining the situation.
serveEmbedded :: Application
serveEmbedded req respond =
  let segs = pathInfo req
      key  = T.intercalate "/" segs
  in case Map.lookup (T.unpack key) embeddedAssets of
       Just bytes -> respond (embeddedResponse (T.unpack key) bytes)
       Nothing
         | isAssetPath segs -> respond notFoundResponse
         | Just idx <- Map.lookup "index.html" embeddedAssets ->
             respond (indexResponse idx)
         | otherwise -> respond emptyEmbedResponse

-- | Serve a static file from disk with SPA fallback. Routes through
-- 'mkSafePath' for traversal containment (lexical collapse +
-- canonicalizePath + symlink containment + blocked-name filtering).
-- The root path (@pathInfo = []@) is special-cased to serve @index.html@
-- directly, bypassing @mkSafePath@ (which would return the directory
-- itself). Asset-extension misses 404 instead of returning HTML.
serveStatic :: FilePath -> Application
serveStatic staticDir req respond = do
  let segs = pathInfo req
  case segs of
    [] -> respond (responseFile status200
                     (contentTypeHeader ".html" <> cacheHeadersFor "index.html" <> nosniffHeader)
                     (staticDir </> "index.html") Nothing)
    _  -> do
      let key = T.unpack (T.intercalate "/" segs)
      eSafe <- mkSafePath (WorkspaceRoot staticDir) key
      case eSafe of
        Left (PathEscapesWorkspace _) -> respond notFoundResponse
        Left (PathIsBlocked _)        -> respond notFoundResponse
        Left (PathInsecureMode _)     -> respond notFoundResponse
        Left (PathDoesNotExist _)
          | isAssetPath segs -> respond notFoundResponse
          | otherwise        -> respond (responseFile status200
                                          (contentTypeHeader ".html" <> cacheHeadersFor "index.html" <> nosniffHeader)
                                          (staticDir </> "index.html") Nothing)
        Right safePath -> do
          let fp = getSafePath safePath
          exists <- doesFileExist fp
          if exists
            then respond (responseFile status200
                           (contentTypeHeader (takeExtension fp) <> cacheHeadersFor key <> nosniffHeader)
                           fp Nothing)
            else respond notFoundResponse

-- | Build a 200 response for an embedded asset with MIME + cache + nosniff.
embeddedResponse :: FilePath -> BC.ByteString -> Network.Wai.Response
embeddedResponse key bytes =
  responseLBS status200
    (contentTypeHeader (takeExtension key) <> cacheHeadersFor key <> nosniffHeader)
    (LBS.fromStrict bytes)

-- | Build a 200 response for SPA fallback (index.html) with no-cache.
indexResponse :: BC.ByteString -> Network.Wai.Response
indexResponse bytes =
  responseLBS status200
    [("Content-Type", "text/html; charset=utf-8")
    ,("Cache-Control", "no-cache")
    ,("X-Content-Type-Options", "nosniff")]
    (LBS.fromStrict bytes)

-- | 404 for missing asset-like paths (prevents content-type confusion).
notFoundResponse :: Network.Wai.Response
notFoundResponse =
  responseLBS status404
    [("Content-Type", "text/plain")
    ,("Cache-Control", "no-cache")
    ,("X-Content-Type-Options", "nosniff")]
    "not found"

-- | Helpful HTML page when no assets are embedded (fresh checkout / nix).
emptyEmbedResponse :: Network.Wai.Response
emptyEmbedResponse =
  responseLBS status404
    [("Content-Type", "text/html; charset=utf-8")
    ,("Cache-Control", "no-cache")
    ,("X-Content-Type-Options", "nosniff")]
    "<html><body><h1>No UI embedded in this build</h1>\
    \<p>Run <code>make build</code> with the frontend built, or set\
    \[gateway] static_dir in ~/.seal/security.toml.</p></body></html>"

-- | Content-Type header from a file extension (case-insensitive).
contentTypeHeader :: String -> ResponseHeaders
contentTypeHeader ext =
  [("Content-Type", contentTypeFor (map toLower ext))]

-- | Cache-Control headers per §4.4 policy: @assets\/@ prefix → immutable,
-- everything else (index.html, SPA fallback) → no-cache.
cacheHeadersFor :: FilePath -> ResponseHeaders
cacheHeadersFor key
  | "assets/" `isPrefixOf` key = [("Cache-Control", "public, max-age=31536000, immutable")]
  | otherwise                  = [("Cache-Control", "no-cache")]

-- | @X-Content-Type-Options: nosniff@ — prevents MIME-sniffing. Present
-- on ALL static responses in M1.
nosniffHeader :: ResponseHeaders
nosniffHeader = [("X-Content-Type-Options", "nosniff")]

-- | Whether the path looks like a static asset (has a known extension in
-- the final segment). EXCLUDES @.html@ so extensionless SPA routes
-- always fall back to @index.html@. Case-insensitive via 'T.toLower'.
isAssetPath :: [T.Text] -> Bool
isAssetPath segs = case segs of
  [] -> False
  _  -> let ext = T.toLower (T.pack (takeExtension (T.unpack (last segs))))
        in ext `elem` assetExtensions

-- | Pinned asset extension set (20 extensions, excludes @.html@).
assetExtensions :: [T.Text]
assetExtensions =
  [ ".js", ".mjs", ".css", ".map", ".json", ".txt", ".webmanifest"
  , ".png", ".jpg", ".jpeg", ".gif", ".webp", ".avif", ".svg", ".ico"
  , ".woff", ".woff2", ".ttf", ".otf", ".wasm"
  ]

-- | The content-type for a file extension (case-insensitive — caller
-- should lowercase the input via 'contentTypeHeader' or pre-normalize).
contentTypeFor :: String -> BC.ByteString
contentTypeFor ext = case ext of
  ".html"        -> "text/html; charset=utf-8"
  ".js"          -> "application/javascript"
  ".mjs"         -> "application/javascript"
  ".css"         -> "text/css"
  ".json"        -> "application/json"
  ".txt"         -> "text/plain"
  ".webmanifest" -> "application/manifest+json"
  ".svg"         -> "image/svg+xml"
  ".png"         -> "image/png"
  ".jpg"         -> "image/jpeg"
  ".jpeg"        -> "image/jpeg"
  ".gif"         -> "image/gif"
  ".webp"        -> "image/webp"
  ".avif"        -> "image/avif"
  ".ico"         -> "image/x-icon"
  ".woff"        -> "font/woff"
  ".woff2"       -> "font/woff2"
  ".ttf"         -> "font/ttf"
  ".otf"         -> "font/otf"
  ".wasm"        -> "application/wasm"
  _              -> "application/octet-stream"

-- | Run the gateway. Logs a startup banner with the bind address via the
-- Katip 'SealLogger'.
--
-- A non-loopback host is allowed in **every** configuration, including
-- @untrusted_execution.mode = "remote"@, and warned about. There is
-- deliberately no refusal path.
--
-- It used to refuse in remote mode, as a compensating control for an
-- unauthenticated config write that could flip @remote@ to @local@
-- (design 2026-07-22, V6). That control was retired when the write path's
-- type was narrowed to 'Seal.Config.File.RuntimeConfig', which cannot name
-- the @untrusted_execution@ section at all — the attack became
-- unrepresentable rather than merely refused.
--
-- Keeping the refusal would now be actively harmful. Remote mode is the
-- configuration where the agent cannot reach the harness binary or its
-- environment, so refusing to bind it on a network address pushes operators
-- toward @mode = "local"@, which is strictly weaker. Exposing the port is the
-- operator's decision — behind a VPN, a loopback TLS proxy, or passkey access
-- control it is the normal one — so 'isExposedBind' warns and the gateway
-- serves.
--
-- The WebSocket stream endpoint is served by the SAME listener (mounted
-- via 'gatewayAppWithStream'), so there is exactly one port and one bind.
-- A bind failure now aborts the whole server with a clear message, rather
-- than leaving a half-running gateway whose live transcript was dead.
runGateway
  :: SealLogger
  -> Maybe AccessControlHandle
  -> GatewayConfig
  -> ApiDeps
  -> StreamGuard
  -> StreamBroker
  -> IO ()
runGateway logger mAccess cfg deps guard broker = do
  let host = gcHost cfg
      port = gcPort cfg
      mStaticDir = fmap T.unpack (gcStaticDir cfg)
      scheme = if tlsEnabled cfg then "https" else "http" :: T.Text
      streamScheme = if tlsEnabled cfg then "wss" else "ws" :: T.Text
  logIO logger InfoS "Seal Harness gateway"
  logIO logger InfoS ("  URL:      " <> ls scheme <> "://" <> ls host <> ":" <> ls (show port))
  logIO logger InfoS ("  Stream:   " <> ls streamScheme <> "://" <> ls host <> ":"
                       <> ls (show port) <> "/ (same port)")
  when (isExposedBind host) $
    logIO logger WarningS ("binding to " <> ls host
      <> " — the full slash-command surface is reachable by anything that can reach this address")
  let app = gatewayAppWithStream logger mAccess deps mStaticDir guard broker
      warpSettings = warpSettingsFor cfg
  -- TLS in-process when both PEM paths are configured, so passkeys work with
  -- no reverse proxy in front. 'tlsConfigError' has already refused the
  -- half-configured case at boot.
  case (gcTlsCert cfg, gcTlsKey cfg) of
    (Just cert, Just key) ->
      runTLS (tlsSettings (T.unpack cert) (T.unpack key)) warpSettings app
    _ -> runSettings warpSettings app

-- | The Warp settings for a gateway config: the port to listen on and the
-- host to bind.
--
-- The host has to be passed to Warp explicitly. Warp's default host preference
-- is the IPv4 wildcard, so a gateway configured for @localhost@ would otherwise
-- listen on every interface — the printed URL, the WebAuthn origin and the
-- exposed-bind warning would all describe a loopback listener that does not
-- exist.
warpSettingsFor :: GatewayConfig -> Settings
warpSettingsFor cfg =
  setHost (fromString (T.unpack (gcHost cfg))) (setPort (gcPort cfg) settings)

-- | Does this bind expose the gateway beyond the local machine?
--
-- Only ever chooses a log line. There is intentionally no "refuse" outcome:
-- see the note on 'runGateway'.
isExposedBind :: T.Text -> Bool
isExposedBind host = host `notElem` ["127.0.0.1", "::1", "localhost"]

-- | Warp settings for the gateway.
--
-- Warp's default request timeout is 30s, which would tear down an idle
-- WebSocket connection (the stream is idle between transcript events).
-- The WS server sends keep-alives every 30s — a protocol PING (see
-- 'withPingThread') plus an application-level heartbeat frame — so the
-- timeout is raised well above that: a connection silent for two minutes
-- is genuinely dead. HTTP requests are unaffected in practice (the
-- gateway answers in milliseconds).
settings :: Settings
settings = setTimeout 120_000 defaultSettings
