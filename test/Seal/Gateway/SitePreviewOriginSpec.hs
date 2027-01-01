{-# LANGUAGE OverloadedStrings #-}
-- | Tests for the preview origin: the second listener that serves a site
-- from its own origin, addressed by a minted token rather than by the
-- folder's path.
--
-- The token IS the confinement. On the gateway origin the root is a URL
-- segment, which is safe only while nothing runs; once the previewed page
-- can run script, a URL-addressed root would let it @fetch@ any folder on
-- its own origin. Here the root is pinned server-side at mint time and the
-- URL carries only the token.
module Seal.Gateway.SitePreviewOriginSpec (spec) where

import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Data.ByteString.Char8 qualified as BC
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Builder (toLazyByteString)
import Data.CaseInsensitive qualified as CI
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding (decodeUtf8)
import Data.Text.IO qualified as TIO
import Data.Time (UTCTime (..), fromGregorian)
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (withAsync)
import Network.HTTP.Client qualified as HC
import Seal.TestHelpers.RawHttpServer qualified as Raw
import Network.Socket
  ( Socket, close, SocketType (Stream), addrAddress
  , addrSocketType, bind, defaultHints, getAddrInfo, listen
  , openSocket, setSocketOption, SocketOption (ReuseAddr) )
import System.IO.Unsafe (unsafePerformIO)
import Network.HTTP.Client (defaultManagerSettings, newManager, parseRequest)

import Network.HTTP.Types (status200, status301, status403, status404)
import Network.HTTP.Types qualified as HT
import Network.Wai
  ( Application, Request, defaultRequest, pathInfo, queryString
  , requestHeaders, requestMethod, responseHeaders, responseStatus
  , responseToStream, setRequestBodyChunks )
import Network.Wai.Internal (Response (..), ResponseReceived (..))
import System.Directory (createDirectoryIfMissing, createFileLink)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Katip (Scribe (..), Severity (..), Verbosity (V2), permitItem, jsonFormat)
import Seal.Logging.Logger (SealLogger, closeSealLogger, newSealLoggerWithScribe)

import Seal.Config.Paths (SealPaths (..))
import Seal.Config.Security (defaultSecurityConfig)
import Seal.Core.Types (mkSessionId)
import Seal.Cron.Store (CronStore (..))
import Seal.Gateway.API (ApiDeps (..), apiApp)
import Seal.Gateway.Setup (stubSetupDeps)

import Seal.Gateway.Config (GatewayConfig (..), defaultGatewayConfig)
import Seal.Gateway.SitePreviewOrigin
  ( PreviewOriginHandle, mintPreviewSite, newPreviewOrigin
  , previewOriginApp, previewOriginUrl, resolvePreviewSite
  , previewOriginBaseUrl, setPreviewOriginBase, runPreviewOrigin
  , previewOriginAt, previewPortPlan, BindFailClass (..), PreviewBindError (..)
  , PreviewBind (..), bindFailureLine, bindPreviewSocket, previewOriginPlan )
import Seal.Gateway.Stream (StreamHealth (..))
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (SessionRuntime (..))
import Seal.Tools.Exec.Abort (newSessionAbortRegistry)
import Seal.Tools.Exec.FileExplorer
  ( FileExplorerHandle, mkLocalFileExplorer )
import Seal.TestHelpers.ApiTestHarness (noOllamaReadiness)

-- | The CSP the preview origin serves with: the scripted one, spelled out
-- here rather than imported so a change to the literal is seen here too.
originCsp :: Text
originCsp = T.intercalate "; "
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

spec :: Spec
spec = describe "Seal.Gateway.SitePreviewOrigin" $ do

  describe "minting a preview token" $ do
    it "binds a token to the folder it was minted for" $
      withSite $ \site _ -> do
        h <- newPreviewOrigin
        tok <- mintPreviewSite h site
        resolved <- resolvePreviewSite h tok
        resolved `shouldBe` Just site

    it "mints a different token for the same folder twice" $
      withSite $ \site _ -> do
        h <- newPreviewOrigin
        a <- mintPreviewSite h site
        b <- mintPreviewSite h site
        a `shouldNotBe` b

    it "mints a token that does not contain the folder path" $
      withSite $ \site _ -> do
        h <- newPreviewOrigin
        tok <- mintPreviewSite h site
        tok `shouldNotSatisfy` T.isInfixOf (T.pack site)

    it "mints a token long enough to be unguessable (>= 32 hex chars)" $
      withSite $ \site _ -> do
        h <- newPreviewOrigin
        tok <- mintPreviewSite h site
        T.length tok `shouldSatisfy` (>= 32)

    it "refuses to resolve a token it never minted" $ do
      h <- newPreviewOrigin
      resolved <- resolvePreviewSite h "not-a-token"
      resolved `shouldBe` Nothing

  describe "serving a minted site" $ do
    it "serves index.html with the scripted CSP and the rest of the header set" $
      withSite $ \site deps -> do
        h <- newPreviewOrigin
        tok <- mintPreviewSite h site
        resp <- getPreview deps h tok ["index.html"]
        responseStatus resp `shouldBe` status200
        let hdrs = responseHeaders resp
        lookup "Content-Type" hdrs `shouldBe` Just "text/html; charset=utf-8"
        lookup "X-Content-Type-Options" hdrs `shouldBe` Just "nosniff"
        lookup "Cache-Control" hdrs `shouldBe` Just "no-store"
        lookup "Referrer-Policy" hdrs `shouldBe` Just "no-referrer"
        lookup "Content-Security-Policy" hdrs `shouldBe` Just (TE.encodeUtf8 originCsp)
        lookup "Content-Disposition" hdrs `shouldBe` Nothing

    it "serves index.html for the directory URL" $
      withSite $ \site deps -> do
        h <- newPreviewOrigin
        tok <- mintPreviewSite h site
        resp <- getPreview deps h tok ["about", ""]
        responseStatus resp `shouldBe` status200
        body <- responseBodyText resp
        body `shouldBe` "<h1>About</h1>"

    it "301s the bare token URL to the same URL plus a slash" $
      withSite $ \site deps -> do
        h <- newPreviewOrigin
        tok <- mintPreviewSite h site
        resp <- getPreview deps h tok []
        responseStatus resp `shouldBe` status301
        lookup "Location" (responseHeaders resp) `shouldBe` Just (TE.encodeUtf8 ("/s/" <> tok <> "/"))

    it "301s a directory to the same URL plus a slash" $
      withSite $ \site deps -> do
        h <- newPreviewOrigin
        tok <- mintPreviewSite h site
        resp <- getPreview deps h tok ["about"]
        responseStatus resp `shouldBe` status301
        lookup "Location" (responseHeaders resp) `shouldBe` Just (TE.encodeUtf8 ("/s/" <> tok <> "/about/"))

    it "serves the site's stylesheet and image as themselves" $
      withSite $ \site deps -> do
        h <- newPreviewOrigin
        tok <- mintPreviewSite h site
        css <- getPreview deps h tok ["style.css"]
        lookup "Content-Type" (responseHeaders css) `shouldBe` Just "text/css"
        lookup "Content-Security-Policy" (responseHeaders css) `shouldBe` Just (TE.encodeUtf8 originCsp)

  describe "the site's own script and fonts are served as their types" $ do
    it "serves app.js as JavaScript, not octet-stream" $
      withSiteJavascript $ \site deps -> do
        h <- newPreviewOrigin
        tok <- mintPreviewSite h site
        resp <- getPreview deps h tok ["app.js"]
        responseStatus resp `shouldBe` status200
        lookup "Content-Type" (responseHeaders resp) `shouldBe` Just "text/javascript"

    it "serves a web font as a font" $
      withSiteJavascript $ \site deps -> do
        h <- newPreviewOrigin
        tok <- mintPreviewSite h site
        resp <- getPreview deps h tok ["font.woff2"]
        lookup "Content-Type" (responseHeaders resp) `shouldBe` Just "font/woff2"

    it "still serves an unknown extension as octet-stream" $
      withSiteJavascript $ \site deps -> do
        h <- newPreviewOrigin
        tok <- mintPreviewSite h site
        resp <- getPreview deps h tok ["mystery.zzz"]
        lookup "Content-Type" (responseHeaders resp)
          `shouldBe` Just "application/octet-stream"

  describe "the token is the whole confinement" $ do
    it "does not serve a folder named in the URL when the token is unknown" $
      withSite $ \site deps -> do
        -- The gateway origin's shape: a root segment. On the preview origin
        -- the first segment is a TOKEN, so a folder path there is a token
        -- that was never minted.
        h <- newPreviewOrigin
        resp <- runAppResp (previewOriginApp deps h)
          (mkGetReq ["s", T.pack site, "index.html"])
        responseStatus resp `shouldBe` status404

    it "serves the MINTED folder even when the URL names another one" $
      withSite $ \site deps -> do
        -- A second folder exists on the machine; a token minted for the
        -- first one never reaches it.
        h <- newPreviewOrigin
        tok <- mintPreviewSite h site
        resp <- runAppResp (previewOriginApp deps h)
          (mkGetReq ["s", tok, "..", "outside", "secret.html"])
        responseStatus resp `shouldBe` status404
        body <- responseBodyText resp
        body `shouldSatisfy` T.isInfixOf "isn&#39;t part of"
        body `shouldNotSatisfy` T.isInfixOf "outside the site"

    it "refuses a path that climbs out of the pinned folder" $
      withSite $ \site deps -> do
        h <- newPreviewOrigin
        tok <- mintPreviewSite h site
        resp <- getPreview deps h tok ["..", "outside", "secret.html"]
        responseStatus resp `shouldBe` status404
        body <- responseBodyText resp
        body `shouldSatisfy` T.isInfixOf "isn&#39;t part of"

    it "refuses a blocked name inside the pinned folder" $
      withSite $ \site deps -> do
        h <- newPreviewOrigin
        tok <- mintPreviewSite h site
        resp <- getPreview deps h tok [".env"]
        responseStatus resp `shouldBe` status404
        body <- responseBodyText resp
        body `shouldSatisfy` T.isInfixOf "isn&#39;t part of"

    it "refuses a symlink inside the pinned folder" $
      withSystemTempDirectory "seal-preview-origin-link" $ \tmp -> do
        let site = tmp </> "www"
        createDirectoryIfMissing True site
        TIO.writeFile (tmp </> "secret.html") "the secret"
        createFileLink (tmp </> "secret.html") (site </> "link.html")
        TIO.writeFile (site </> "index.html") "<h1>ok</h1>"
        deps <- mkDeps (mkLocalFileExplorer 131072 131072) True tmp
        h <- newPreviewOrigin
        tok <- mintPreviewSite h site
        resp <- getPreview deps h tok ["link.html"]
        responseStatus resp `shouldBe` status404
        body <- responseBodyText resp
        body `shouldNotSatisfy` T.isInfixOf "the secret"

    it "answers 403 when the file explorer is switched off" $
      withSite $ \site _ -> do
        deps <- mkDeps (mkLocalFileExplorer 131072 131072) False site
        h <- newPreviewOrigin
        tok <- mintPreviewSite h site
        resp <- getPreview deps h tok ["index.html"]
        responseStatus resp `shouldBe` status403

  describe "nothing but the site route is served" $ do
    it "404s the gateway's own routes on the preview origin" $
      withSite $ \site deps -> do
        h <- newPreviewOrigin
        _ <- mintPreviewSite h site
        resp <- runAppResp (previewOriginApp deps h) (mkGetReq ["api", "health"])
        responseStatus resp `shouldBe` status404

    it "404s a non-GET" $
      withSite $ \site deps -> do
        h <- newPreviewOrigin
        tok <- mintPreviewSite h site
        let req = (mkGetReq ["s", tok, "index.html"]) { requestMethod = "POST" }
        resp <- runAppResp (previewOriginApp deps h) req
        responseStatus resp `shouldBe` status404

    it "404s the app root" $
      withSite $ \site deps -> do
        h <- newPreviewOrigin
        _ <- mintPreviewSite h site
        resp <- runAppResp (previewOriginApp deps h) (mkGetReq [])
        responseStatus resp `shouldBe` status404

  describe "the origin's base URL" $ do
    it "is Nothing until the listener has bound" $ do
      h <- newPreviewOrigin
      base <- previewOriginBaseUrl h
      base `shouldBe` Nothing

    it "reports the base once it is set" $ do
      h <- newPreviewOrigin
      setPreviewOriginBase h "http://localhost:18081"
      base <- previewOriginBaseUrl h
      base `shouldBe` Just "http://localhost:18081"

    it "keeps the minted tokens when the base is set" $
      withSite $ \site _ -> do
        h <- newPreviewOrigin
        tok <- mintPreviewSite h site
        setPreviewOriginBase h "http://localhost:18081"
        resolved <- resolvePreviewSite h tok
        resolved `shouldBe` Just site

  describe "the listener" $ do
    it "binds an ephemeral port and records its own origin" $
      withSite $ \_ deps -> do
        h <- newPreviewOrigin
        withPreviewOrigin "127.0.0.1" deps h $ \_port -> do
          base <- previewOriginBaseUrl h
          base `shouldSatisfy` maybe False (T.isPrefixOf "http://127.0.0.1:")

    it "serves a minted site over real HTTP, with the scripted CSP" $
      withSite $ \site deps -> do
        h <- newPreviewOrigin
        tok <- mintPreviewSite h site
        withPreviewOrigin "127.0.0.1" deps h $ \port -> do
          resp <- httpGet port ("/s/" <> T.unpack tok <> "/index.html")
          fetchStatus resp `shouldBe` 200
          lookup "content-security-policy" (fetchHeaders resp)
            `shouldBe` Just (T.unpack originCsp)
          fetchBody resp `shouldSatisfy` T.isInfixOf "My Portfolio"

    it "answers 404 for a token it never minted, over real HTTP" $
      withSite $ \_ deps -> do
        h <- newPreviewOrigin
        withPreviewOrigin "127.0.0.1" deps h $ \port -> do
          resp <- httpGet port "/s/never-minted/index.html"
          fetchStatus resp `shouldBe` 404

    it "serves nothing but the site route, over real HTTP" $
      withSite $ \_ deps -> do
        h <- newPreviewOrigin
        withPreviewOrigin "127.0.0.1" deps h $ \port -> do
          resp <- httpGet port "/api/health"
          fetchStatus resp `shouldBe` 404

  describe "previewPortPlan — which ports the preview listener may bind" $ do
    it "is [p] when preview_port is set (pinned, no fallback)" $
      previewPortPlan (defaultGatewayConfig { gcPreviewPort = Just 9444 })
        `shouldBe` [9444]
    it "is [port + 1, 0] when preview_port is unset" $
      previewPortPlan (defaultGatewayConfig { gcPort = 8443 })
        `shouldBe` [8444, 0]
    it "is [0] when the gateway is on 65535 (there is no port + 1)" $
      previewPortPlan (defaultGatewayConfig { gcPort = 65535 })
        `shouldBe` [0]

  describe "previewOriginPlan with an injected BindAttempt" $ do
    it "a defaulted plan falls through to the 0 entry after a permission-denied failure" $ do
      let attempt p
            | p == 8444 = pure (Left BindPermissionDenied)
            | p == 0 = Right <$> freeSocketBinding 0
            | otherwise = pure (Left BindOtherFailure)
      r <- previewOriginPlan attempt [8444, 0] 8443
      case r of
        Left e -> expectationFailure ("expected a bind, got " <> show e)
        Right pb -> do
          pbPort pb `shouldSatisfy` (/= 8444)
          close (pbSocket pb)
    it "a pinned plan stops at its first failure with no retry" $ do
      let attempt _ = pure (Left BindPermissionDenied)
      r <- previewOriginPlan attempt [9444] 8443
      case r of
        Left (PreviewBindFailed BindPermissionDenied 9444) -> pure ()
        Left e -> expectationFailure ("unexpected error: " <> show e)
        Right pb -> close (pbSocket pb) >> expectationFailure "expected a failure"
    it "gives up with PreviewAvoided after 3 attempts when the OS keeps choosing the gateway port" $ do
      calls <- newIORef (0 :: Int)
      let attemptAvoid p
            | p == 8444 = pure (Left BindOtherFailure)   -- port + 1 taken
            | otherwise = do
                modifyIORef' calls (+ 1)
                Right <$> freeSocketBinding 8443          -- always the gateway's port
      r <- previewOriginPlan attemptAvoid [8444, 0] 8443
      n <- readIORef calls
      n `shouldBe` 3
      case r of
        Left (PreviewAvoided 8443) -> pure ()
        Left e -> expectationFailure ("unexpected error: " <> show e)
        Right pb -> close (pbSocket pb) >> expectationFailure "expected PreviewAvoided"
    it "the failure line for a failed 0 entry says 'an OS-chosen port', not 'port 0'" $ do
      let line = bindFailureLine defaultGatewayConfig (PreviewBindFailed BindOtherFailure 0)
      line `shouldSatisfy` T.isInfixOf "an OS-chosen port"
      line `shouldSatisfy` (not . T.isInfixOf "port 0")
      line `shouldSatisfy` (not . T.isInfixOf " (")
    it "a pinned port on the gateway port is PreviewBindFailed, never PreviewAvoided" $ do
      let attempt _ = Right <$> freeSocketBinding 8443
      r <- previewOriginPlan attempt [8443] 8443
      case r of
        Left (PreviewBindFailed BindOtherFailure 8443) -> pure ()
        Left (PreviewAvoided _) -> expectationFailure "pinned must not be PreviewAvoided"
        other -> expectationFailure ("unexpected: " <> show (either show (const "bound") other))
    it "retries the 0 entry when the OS hands out the gateway port, then answers the free port" $ do
      -- the 0 entry yields the gateway's own port (8432) on the first try and a
      -- free one on the retry: the plan must close the first and answer the second
      first <- bindHold 8432
      counter <- newIORef (0 :: Int)
      let attempt p
            | p == 8432 = pure (Left BindOtherFailure)
            | otherwise = do
                n <- readIORef counter
                modifyIORef' counter (+ 1)
                if n == (0 :: Int) then pure (Right first)
                else Right <$> freeSocketBinding 0
      r <- previewOriginPlan attempt [8432, 0] 8432
      case r of
        Right pb -> do
          pbPort pb `shouldSatisfy` (/= 8432)
          close (pbSocket pb)
          close first
        Left e -> releaseHold first >> expectationFailure ("expected a bind, got " <> show e)

    it "a defaulted plan reports its last failure when nothing binds" $ do
      let attempt p = pure (Left (if p == 8444 then BindPermissionDenied else BindOtherFailure))
      r <- previewOriginPlan attempt [8444, 0] 8443
      case r of
        Left (PreviewBindFailed BindOtherFailure 0) -> pure ()
        Left e -> expectationFailure ("unexpected error: " <> show e)
        Right pb -> close (pbSocket pb) >> expectationFailure "expected a failure"

  describe "preview_port binding over real sockets" $ do
    it "pinned honoured: preview_port = Just p binds exactly p" $ do
      p <- Raw.freePort
      withSite $ \_ deps -> do
        h <- newPreviewOrigin
        let cfg = defaultGatewayConfig { gcHost = "127.0.0.1", gcPreviewPort = Just p }
        withAsync (runPreviewOrigin testLogger cfg deps h) $ \_ -> do
          base <- waitForBase h
          base `shouldSatisfy` T.isSuffixOf (":" <> T.pack (show p))
          resp <- httpGet p "/s/never-minted/index.html"
          fetchStatus resp `shouldBe` 404

    it "pinned taken: returns with no base URL, and the log names the port and preview_port" $ do
      p <- Raw.freePort
      hold <- bindHold p
      withSite $ \_ deps -> do
        h <- newPreviewOrigin
        let cfg = defaultGatewayConfig { gcHost = "127.0.0.1", gcPreviewPort = Just p }
        (_, logged) <- withCaptureLogger $ \logger ->
          withAsync (runPreviewOrigin logger cfg deps h) $ \_ -> threadDelay 300_000
        previewOriginBaseUrl h `shouldReturn` Nothing
        let text = T.concat logged
        text `shouldSatisfy` T.isInfixOf (T.pack (show p))
        text `shouldSatisfy` T.isInfixOf "preview_port"
        text `shouldSatisfy` T.isInfixOf "already in use"
      releaseHold hold

    it "pinned other failure: non-local host logs 'could not be bound', not 'already in use'" $ do
      withSite $ \_ deps -> do
        h <- newPreviewOrigin
        let cfg = defaultGatewayConfig { gcHost = "192.0.2.1", gcPreviewPort = Just 9444 }
        (_, logged) <- withCaptureLogger $ \logger ->
          withAsync (runPreviewOrigin logger cfg deps h) $ \_ -> threadDelay 500_000
        previewOriginBaseUrl h `shouldReturn` Nothing
        let text = T.concat logged
        text `shouldSatisfy` T.isInfixOf "could not be bound"
        text `shouldSatisfy` T.isInfixOf "preview_port"
        text `shouldSatisfy` (not . T.isInfixOf "already in use")
        text `shouldSatisfy` (not . T.isInfixOf "IOException")
        text `shouldSatisfy` (not . T.isInfixOf "user error")

    it "default taken -> fallback: binds an OS port, names it in the base URL and logs the sentence" $ do
      q <- Raw.freePort
      hold <- bindHold q
      withSite $ \_ deps -> do
        h <- newPreviewOrigin
        let cfg = defaultGatewayConfig { gcHost = "127.0.0.1", gcPort = q - 1 }
        (_, logged) <- withCaptureLogger $ \logger ->
          withAsync (runPreviewOrigin logger cfg deps h) $ \_ -> do
            base <- waitForBase h
            let portText = T.takeWhileEnd (/= ':') base
                bound = read (T.unpack portText) :: Int
            bound `shouldSatisfy` (\p -> p /= q && p /= q - 1)
            base `shouldBe` "http://127.0.0.1:" <> T.pack (show bound)
            threadDelay 100_000
            pure ()
        let text = T.concat logged
        text `shouldSatisfy` T.isInfixOf (T.pack (show q))
        text `shouldSatisfy` T.isInfixOf "already in use"
        text `shouldSatisfy` T.isInfixOf "instead"
        text `shouldSatisfy` T.isInfixOf "preview_port"
      releaseHold hold

    it "default free: binds exactly gateway port + 1" $ do
      q <- Raw.freePort
      withSite $ \_ deps -> do
        h <- newPreviewOrigin
        let cfg = defaultGatewayConfig { gcHost = "127.0.0.1", gcPort = q - 1 }
        withAsync (runPreviewOrigin testLogger cfg deps h) $ \_ -> do
          base <- waitForBase h
          base `shouldSatisfy` T.isSuffixOf (":" <> T.pack (show q))

    it "the mint and /api/health carry the bound port on a chosen preview_port (WU-2 DoD 1/2)" $ do
      p <- Raw.freePort
      withSite $ \site deps -> do
        h <- newPreviewOrigin
        let cfg = defaultGatewayConfig { gcHost = "127.0.0.1", gcPreviewPort = Just p }
        withAsync (runPreviewOrigin testLogger cfg deps h) $ \_ -> do
          base <- waitForBase h
          base `shouldBe` "http://127.0.0.1:" <> T.pack (show p)
          let deps' = deps { adPreviewOrigin = Just h }
          mintReq <- mkPostMintReq (T.pack site)
          mresp <- runAppResp (apiApp deps') mintReq
          responseStatus mresp `shouldBe` status200
          mbody <- responseBodyText mresp
          mbody `shouldSatisfy` T.isInfixOf ("\"url\":\"http://127.0.0.1:" <> T.pack (show p) <> "/s/")
          mbody `shouldSatisfy` T.isInfixOf ("\"origin\":\"http://127.0.0.1:" <> T.pack (show p) <> "\"")
          hresp <- runAppResp (apiApp deps') (mkGetReq ["api", "health"])
          hbody <- responseBodyText hresp
          hbody `shouldSatisfy` T.isInfixOf ("\"previewOrigin\":\"http://127.0.0.1:" <> T.pack (show p) <> "\"")

    it "the mint names the OS-chosen fallback port when port + 1 is taken (WU-2 DoD 1)" $ do
      q <- Raw.freePort
      hold <- bindHold q
      withSite $ \site deps -> do
        h <- newPreviewOrigin
        let cfg = defaultGatewayConfig { gcHost = "127.0.0.1", gcPort = q - 1 }
            expectedPort = q :: Int
        withAsync (runPreviewOrigin testLogger cfg deps h) $ \_ -> do
          base <- waitForBase h
          base `shouldSatisfy` (not . T.isSuffixOf (":" <> T.pack (show expectedPort)))
          let deps' = deps { adPreviewOrigin = Just h }
          mintReq <- mkPostMintReq (T.pack site)
          mresp <- runAppResp (apiApp deps') mintReq
          responseStatus mresp `shouldBe` status200
          mbody <- responseBodyText mresp
          mbody `shouldSatisfy` T.isInfixOf ("\"url\":\"" <> base <> "/s/")
      releaseHold hold

    it "port = 65535: binds an OS port and never says 'already in use'" $ do
      withSite $ \_ deps -> do
        h <- newPreviewOrigin
        let cfg = defaultGatewayConfig { gcHost = "127.0.0.1", gcPort = 65535 }
        (_, logged) <- withCaptureLogger $ \logger ->
          withAsync (runPreviewOrigin logger cfg deps h) $ \_ -> do
            _ <- waitForBase h
            threadDelay 200_000
        let text = T.concat logged
        text `shouldSatisfy` (not . T.isInfixOf "already in use")
        base <- previewOriginBaseUrl h
        base `shouldSatisfy` maybe False (T.isPrefixOf "http://127.0.0.1:")

    it "bindPreviewSocket is total on the avoid invariant: pbPort /= gcPort" $ do
      let cfg = defaultGatewayConfig { gcHost = "127.0.0.1", gcPort = 65535 }
      r <- bindPreviewSocket "127.0.0.1" cfg
      case r of
        Right pb -> do
          pbPort pb `shouldSatisfy` (/= gcPort cfg)
          close (pbSocket pb)
        Left e -> expectationFailure ("a free OS port should bind, got " <> show e)

  describe "previewOriginAt — the origin the listener serves at" $ do
    it "is http on a gateway without TLS" $
      previewOriginAt defaultGatewayConfig "localhost" 18081
        `shouldBe` "http://localhost:18081"

    it "is https when the gateway serves TLS" $
      -- The same certificate covers it (SANs name the host; ports are not in
      -- a certificate). An http preview origin under an https page would be
      -- mixed content, refused by the browser.
      previewOriginAt (defaultGatewayConfig { gcTls = True }) "localhost" 18081
        `shouldBe` "https://localhost:18081"

    it "uses the host the gateway binds" $
      previewOriginAt defaultGatewayConfig "10.0.0.5" 18081
        `shouldBe` "http://10.0.0.5:18081"

  describe "previewOriginUrl" $ do
    it "is the token path, with each relative segment encoded on its own" $ do
      previewOriginUrl "tok" [] `shouldBe` "/s/tok/"
      previewOriginUrl "tok" ["about", "index.html"] `shouldBe` "/s/tok/about/index.html"
      previewOriginUrl "tok" ["a b", "c.html"] `shouldBe` "/s/tok/a%20b/c.html"

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

-- | A site with a script file, a font and an unknown type in it.
withSiteJavascript :: (FilePath -> ApiDeps -> IO a) -> IO a
withSiteJavascript act = withSystemTempDirectory "seal-preview-origin-js" $ \tmp -> do
  let site = tmp </> "www"
  createDirectoryIfMissing True site
  TIO.writeFile (site </> "index.html") "<h1>js site</h1>"
  TIO.writeFile (site </> "app.js") "document.title = 'ran'"
  BC.writeFile (site </> "font.woff2") (BC.pack "wOF2")
  BC.writeFile (site </> "mystery.zzz") (BC.pack "???")
  deps <- mkDeps (mkLocalFileExplorer 131072 131072) True tmp
  act site deps

withSite :: (FilePath -> ApiDeps -> IO a) -> IO a
withSite act = withSystemTempDirectory "seal-preview-origin" $ \tmp -> do
  let site = tmp </> "www"
  createDirectoryIfMissing True (site </> "about")
  createDirectoryIfMissing True (tmp </> "outside")
  TIO.writeFile (site </> "index.html") "<!DOCTYPE html><html><body><h1>My Portfolio</h1></body></html>"
  TIO.writeFile (site </> "style.css") "body{color:#123456}"
  TIO.writeFile (site </> "about" </> "index.html") "<h1>About</h1>"
  TIO.writeFile (site </> ".env") "SECRET=1"
  TIO.writeFile (tmp </> "outside" </> "secret.html") "outside the site"
  deps <- mkDeps (mkLocalFileExplorer 131072 131072) True tmp
  act site deps

mkDeps :: FileExplorerHandle -> Bool -> FilePath -> IO ApiDeps
mkDeps fe enabled cacheRoot = do
  abortReg <- newSessionAbortRegistry
  let paths = SealPaths
        { spHome = "/tmp", spState = "/tmp", spConfig = "/tmp"
        , spKeys = "/tmp", spCache = cacheRoot
        }
      meta0 = SessionMeta
        (case mkSessionId "test" of Right s -> s; Left _ -> error "sid")
        "ollama" "llama3.2" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
        Nothing
        (UTCTime (fromGregorian 2026 1 1) 0) (UTCTime (fromGregorian 2026 1 1) 0) False False
  activeRef <- newIORef meta0
  let sr = SessionRuntime
        { srPaths = paths, srConfigPath = "/tmp/config.toml"
        , srActive = activeRef }
  pure ApiDeps
    { adSessionRuntime = sr
    , adTabsHandle = undefined
    , adHarnessRegistry = undefined
    , adAdoptConsent = Nothing
    , adAgentDefs = undefined
    , adSkills = undefined
    , adProviders = pure []
    , adOllamaReadiness = noOllamaReadiness
    , adUiState = undefined
    , adSend = Nothing
    , adDefaultAgent = pure Nothing
    , adBroker = Nothing
    , adTabCloseNotifier = const (pure ())
    , adRepoRegistry = undefined
    , adAgentRegistry = undefined
    , adConfigRepo = undefined
    , adVault = undefined
    , adPaths = paths
    , adCanonicalOrigin = Nothing
    , adSetup = stubSetupDeps
    , adWsHealth = pure (StreamHealth "up" 8081)
    , adSecurityConfig = pure (Right defaultSecurityConfig)
    , adMkSessionExec = Nothing
    , adAbortReg = abortReg
    , adCronStore = stubCronStore
    , adFileExplorer = fe
    , adFileExplorerEnabled = enabled
    , adPreviewOrigin = Nothing
    , adDownloadPromptBytes = 268435456
    , adDownloadChunkBytes = 4194304
    , adMediaPreviewBytes = 33554432
    , adDownloadAllowBlocked = False
    , adHttpManager = Nothing
    , adIconCache = Nothing
    , adHealth = Nothing
    , adPartCache = Nothing
    }

stubCronStore :: CronStore
stubCronStore = CronStore
  { csCreate = \_ -> error "cron store stub: csCreate"
  , csRead = \_ -> error "cron store stub: csRead"
  , csList = error "cron store stub: csList"
  , csSave = \_ -> error "cron store stub: csSave"
  , csDelete = \_ -> error "cron store stub: csDelete"
  , csRecordRun = \_ _ -> error "cron store stub: csRecordRun"
  , csListRuns = \_ _ -> error "cron store stub: csListRuns"
  , csUpdateRun = \_ _ -> error "cron store stub: csUpdateRun"
  , csModify = \_ _ -> error "cron store stub: csModify"
  , csLock = error "cron store stub: csLock"
  }

getPreview :: ApiDeps -> PreviewOriginHandle -> Text -> [Text] -> IO Response
getPreview deps h tok rel =
  runAppResp (previewOriginApp deps h) (mkGetReq (["s", tok] <> rel))

mkPostMintReq :: Text -> IO Request
mkPostMintReq root = do
  -- One-shot body: the first read returns the JSON, the next signals EOF (a
  -- reader that never returns an empty chunk makes collectBody loop).
  used <- newIORef False
  let readChunk = do
        already <- readIORef used
        if already then pure BS.empty
          else writeIORef used True
                 >> pure (BL.toStrict (A.encode (A.object ["root" .= root])))
  pure (setRequestBodyChunks readChunk defaultRequest
    { requestMethod = "POST"
    , pathInfo = ["api", "files", "site-preview"]
    , queryString = []
    , requestHeaders = [("Content-Type", "application/json")]
    })

mkGetReq :: [Text] -> Request
mkGetReq segments = defaultRequest
  { requestMethod = "GET"
  , pathInfo = segments
  , queryString = []
  , requestHeaders = []
  }

runAppResp :: Application -> Request -> IO Response
runAppResp app req = do
  mv <- newEmptyMVar
  _rr <- app req (\resp -> putMVar mv resp >> pure ResponseReceived)
  takeMVar mv

-- | A capture scribe, copied from ShutdownSpec (module-local there).
mkCaptureScribe :: IO (Scribe, IORef [Text])
mkCaptureScribe = do
  ref <- newIORef []
  let scribe = Scribe
        { liPush = \item ->
            let rendered = jsonFormat False V2 item
            in modifyIORef' ref (T.pack (show rendered) :)
        , scribePermitItem = permitItem DebugS
        , scribeFinalizer = pure ()
        }
  pure (scribe, ref)

withCaptureLogger :: (SealLogger -> IO a) -> IO (a, [Text])
withCaptureLogger action = do
  (scribe, ref) <- mkCaptureScribe
  logger <- newSealLoggerWithScribe scribe DebugS
  result <- action logger
  closeSealLogger logger
  lines_ <- readIORef ref
  pure (result, lines_)

-- | The logger for the existing listener tests (assertions only on the bind).
testLogger :: SealLogger
testLogger = unsafePerformIO $ do
  (scribe, _) <- mkCaptureScribe
  newSealLoggerWithScribe scribe WarningS
{-# NOINLINE testLogger #-}

-- | Run a body against the real preview-origin listener, on an ephemeral
-- port bound by 'runPreviewOrigin' itself — so the test exercises the same
-- bind the gateway does. The async is cancelled when the body ends, so no
-- listener leaks into a later test.
withPreviewOrigin
  :: Text -> ApiDeps -> PreviewOriginHandle -> (Int -> IO a) -> IO a
withPreviewOrigin host deps h act =
  let cfg = defaultGatewayConfig { gcHost = host }
  in withAsync (runPreviewOrigin testLogger cfg deps h) $ \_ ->
    -- wait for the listener to record its origin, then read the port back
    waitForBase h >>= \base -> do
      let portText = T.takeWhileEnd (/= ':') base
      threadDelay 100_000
      act (read (T.unpack portText))

-- | Poll until the listener has recorded the origin it bound.
waitForBase :: PreviewOriginHandle -> IO Text
waitForBase h = go (200 :: Int)
  where
    go 0 = fail "preview origin did not record a base URL"
    go n = do
      b <- previewOriginBaseUrl h
      case b of
        Just base -> pure base
        Nothing -> threadDelay 50_000 >> go (n - 1)

data Fetch = Fetch
  { fetchStatus  :: Int
  , fetchHeaders :: [(String, String)]
  , fetchBody    :: Text
  }

httpGet :: Int -> String -> IO Fetch
httpGet port path = do
  mgr <- newManager defaultManagerSettings
  req <- parseRequest ("http://127.0.0.1:" <> show port <> path)
  resp <- HC.httpLbs req mgr
  pure Fetch
    { fetchStatus  = HT.statusCode (HC.responseStatus resp)
    , fetchHeaders = [ (T.unpack (T.toLower (decodeUtf8 (CI.original k))), T.unpack (decodeUtf8 v))
                     | (k, v) <- HC.responseHeaders resp ]
    , fetchBody    = decodeUtf8 (BL.toStrict (HC.responseBody resp))
    }

-- | The whole body of a response — a builder or a stream alike, since a
-- served file is streamed.
responseBodyText :: Response -> IO Text
responseBodyText (ResponseBuilder _ _ builderBody) =
  pure (decodeUtf8 (BL.toStrict (toLazyByteString builderBody)))
responseBodyText (ResponseRaw _ _) = pure ""
responseBodyText ResponseFile {} = pure ""
responseBodyText resp@ResponseStream {} = do
  let (_, _, withBody) = responseToStream resp
  withBody $ \body -> do
    chunks <- newIORef []
    body
      (\b -> modifyIORef' chunks (BL.toStrict (toLazyByteString b) :))
      (pure ())
    decodeUtf8 . BC.concat . reverse <$> readIORef chunks

-- | A listening socket on 127.0.0.1 at the given port (0 = OS picks).
freeSocketBinding :: Int -> IO Socket
freeSocketBinding port = do
  addr : _ <- getAddrInfo (Just defaultHints { addrSocketType = Stream })
                 (Just "127.0.0.1") (Just (show port))
  sock <- openSocket addr
  setSocketOption sock ReuseAddr 1
  bind sock (addrAddress addr)
  listen sock 8
  pure sock

-- | Hold a port so a later bind fails "already in use"; returns the socket.
bindHold :: Int -> IO Socket
bindHold = freeSocketBinding

releaseHold :: Socket -> IO ()
releaseHold = close
