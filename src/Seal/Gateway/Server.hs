{-# LANGUAGE OverloadedStrings #-}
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

announceAccessChanges :: Maybe StreamBroker -> Application -> Application
announceAccessChanges mBroker inner req respond
  | isAccessChange (requestMethod req) (pathInfo req) =
      inner req $ \resp -> do
        when (statusIsSuccessful (responseStatus resp)) $
          broadcastChanged mBroker ChangedAccess
        respond resp
  | otherwise = inner req respond

isAccessChange :: Method -> [Text] -> Bool
isAccessChange m = \case
  ["api", "auth", "credentials", "verify"] -> m == methodPost
  ["api", "auth", "credentials", "options"] -> False
  ["api", "auth", "credentials", _]        -> m == methodPut || m == methodDelete
  ["api", "auth", "enroll", "verify"]      -> m == methodPost
  _                                        -> False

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

requestTimingMiddleware :: SealLogger -> Application -> Application
requestTimingMiddleware logger = requestTimingMiddlewareWith (logIO logger InfoS . ls)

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

embeddedResponse :: FilePath -> BC.ByteString -> Network.Wai.Response
embeddedResponse key bytes =
  responseLBS status200
    (contentTypeHeader (takeExtension key) <> cacheHeadersFor key <> nosniffHeader)
    (LBS.fromStrict bytes)

indexResponse :: BC.ByteString -> Network.Wai.Response
indexResponse bytes =
  responseLBS status200
    [("Content-Type", "text/html; charset=utf-8")
    ,("Cache-Control", "no-cache")
    ,("X-Content-Type-Options", "nosniff")]
    (LBS.fromStrict bytes)

notFoundResponse :: Network.Wai.Response
notFoundResponse =
  responseLBS status404
    [("Content-Type", "text/plain")
    ,("Cache-Control", "no-cache")
    ,("X-Content-Type-Options", "nosniff")]
    "not found"

emptyEmbedResponse :: Network.Wai.Response
emptyEmbedResponse =
  responseLBS status404
    [("Content-Type", "text/html; charset=utf-8")
    ,("Cache-Control", "no-cache")
    ,("X-Content-Type-Options", "nosniff")]
    "<html><body><h1>No UI embedded in this build</h1>\
    \<p>Run <code>make build</code> with the frontend built, or set\
    \[gateway] static_dir in ~/.seal/security.toml.</p></body></html>"

contentTypeHeader :: String -> ResponseHeaders
contentTypeHeader ext =
  [("Content-Type", contentTypeFor (map toLower ext))]

cacheHeadersFor :: FilePath -> ResponseHeaders
cacheHeadersFor key
  | "assets/" `isPrefixOf` key = [("Cache-Control", "public, max-age=31536000, immutable")]
  | otherwise                  = [("Cache-Control", "no-cache")]

nosniffHeader :: ResponseHeaders
nosniffHeader = [("X-Content-Type-Options", "nosniff")]

isAssetPath :: [T.Text] -> Bool
isAssetPath segs = case segs of
  [] -> False
  _  -> let ext = T.toLower (T.pack (takeExtension (T.unpack (last segs))))
        in ext `elem` assetExtensions

assetExtensions :: [T.Text]
assetExtensions =
  [ ".js", ".mjs", ".css", ".map", ".json", ".txt", ".webmanifest"
  , ".png", ".jpg", ".jpeg", ".gif", ".webp", ".avif", ".svg", ".ico"
  , ".woff", ".woff2", ".ttf", ".otf", ".wasm"
  ]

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
  case (gcTlsCert cfg, gcTlsKey cfg) of
    (Just cert, Just key) ->
      runTLS (tlsSettings (T.unpack cert) (T.unpack key)) warpSettings app
    _ -> runSettings warpSettings app

warpSettingsFor :: GatewayConfig -> Settings
warpSettingsFor cfg =
  setHost (fromString (T.unpack (gcHost cfg))) (setPort (gcPort cfg) settings)

isExposedBind :: T.Text -> Bool
isExposedBind host = host `notElem` ["127.0.0.1", "::1", "localhost"]

settings :: Settings
settings = setTimeout 120_000 defaultSettings
