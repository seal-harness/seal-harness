{-# LANGUAGE OverloadedStrings #-}
-- | Integration tests for the static-site preview route
-- (@GET /api/files/site/<root>/<rel…>@).
--
-- The route serves a folder as a website from the gateway's origin, so the
-- tests here are as much about the refusals as the serving: every refusal
-- is Seal's own message page (never a raw error body), the confinement is
-- the explorer's, and every response carries the scriptless CSP.
module Seal.Gateway.ApiFilesSiteSpec (spec) where

import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Builder (Builder, toLazyByteString)
import Data.IORef (newIORef, modifyIORef', readIORef, writeIORef)
import Data.ByteString qualified as BS
import Data.Maybe (fromMaybe)
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8, encodeUtf8)
import Data.Text.Encoding qualified as TE
import Data.Text.IO qualified as TIO
import Data.Time (UTCTime (..), fromGregorian)
import Network.HTTP.Types
  ( status200, status301, status400, status403, status404, status503 )
import Network.Wai
  ( Application, Request, defaultRequest, pathInfo, queryString
  , requestMethod, requestHeaders, responseHeaders, responseStatus
  , responseToStream, setRequestBodyChunks )
import Network.Wai.Internal (Response (..), ResponseReceived (..))
import System.Directory (createDirectoryIfMissing, createDirectoryLink, createFileLink)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Config.Paths (SealPaths (..))
import Seal.Config.Security (defaultSecurityConfig)
import Seal.Core.Types (mkSessionId)
import Seal.Cron.Store (CronStore (..))
import Seal.Gateway.API (ApiDeps (..), apiApp)
import Seal.Gateway.PreviewToken
  ( PreviewOriginHandle, newPreviewOrigin, previewOriginBaseUrl, resolvePreviewSite
  , setPreviewOriginBase )
import Seal.Gateway.Config (GatewayConfig (..), defaultGatewayConfig)
import Seal.Gateway.SitePreviewOrigin (runPreviewOrigin)
import Seal.TestHelpers.RawHttpServer qualified as Raw
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (withAsync)
import Seal.Logging.Logger (SealLogger, newSealLoggerWithScribe)
import System.IO.Unsafe (unsafePerformIO)
import Network.Socket
  ( Socket, SocketType (Stream), addrAddress, addrSocketType, bind, close
  , defaultHints, getAddrInfo, listen, openSocket, setSocketOption
  , SocketOption (ReuseAddr) )
import Katip (Scribe (..), Severity (..), permitItem)
import Seal.Gateway.Setup (stubSetupDeps)
import Seal.Gateway.Stream (StreamHealth (..))
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (SessionRuntime (..))
import Seal.Tools.Exec.Abort (newSessionAbortRegistry)
import Seal.Tools.Exec.FileExplorer
  ( FileExplorerHandle (..), mkFailClosedFileExplorer
  , mkLocalFileExplorer )
import Seal.TestHelpers.ApiTestHarness (noOllamaReadiness)

-- | The served CSP, spelled out here rather than imported: the point of
-- these tests is to pin what the gateway actually sends, so a change to the
-- literal must be seen in this file too.
previewCsp :: Text
previewCsp = T.intercalate "; "
  [ "sandbox allow-same-origin"
  , "default-src 'none'"
  , "style-src 'self' 'unsafe-inline'"
  , "img-src 'self'"
  , "form-action 'none'"
  , "base-uri 'none'"
  ]

-- | The message page's CSP.
messageCsp :: Text
messageCsp = T.intercalate "; "
  [ "sandbox", "default-src 'none'", "style-src 'unsafe-inline'" ]

-- | The URL segments for a site request: the root is ONE percent-encoded
-- segment, exactly as the pane builds it.
siteSegs :: FilePath -> [Text] -> [Text]
siteSegs root rel =
  ["api", "files", "site", T.pack root] <> rel

spec :: Spec
spec = describe "Seal.Gateway.ApiFilesSiteSpec" $ do

  describe "serving a site" $ do
    it "serves index.html with a real Content-Type, the CSP and no Content-Disposition" $
      withSite $ \tmp deps -> do
        resp <- getSite deps tmp ["index.html"]
        responseStatus resp `shouldBe` status200
        let hdrs = responseHeaders resp
        lookup "Content-Type" hdrs `shouldBe` Just "text/html; charset=utf-8"
        lookup "X-Content-Type-Options" hdrs `shouldBe` Just "nosniff"
        lookup "Cache-Control" hdrs `shouldBe` Just "no-store"
        lookup "Referrer-Policy" hdrs `shouldBe` Just "no-referrer"
        lookup "Content-Security-Policy" hdrs `shouldBe` Just (TE.encodeUtf8 previewCsp)
        lookup "Content-Length" hdrs `shouldBe` Just (BC.pack (show (BC.length indexBytes)))
        -- A page, not a download: no attachment disposition.
        lookup "Content-Disposition" hdrs `shouldBe` Nothing
        body <- responseBodyStrict resp
        body `shouldBe` indexBytes

    it "serves a stylesheet and an image with their own types" $
      withSite $ \tmp deps -> do
        css <- getSite deps tmp ["style.css"]
        responseStatus css `shouldBe` status200
        lookup "Content-Type" (responseHeaders css) `shouldBe` Just "text/css"
        png <- getSite deps tmp ["logo.png"]
        responseStatus png `shouldBe` status200
        lookup "Content-Type" (responseHeaders png) `shouldBe` Just "image/png"

    it "carries the CSP on an SVG too (a document that could run script)" $
      withSite $ \tmp deps -> do
        resp <- getSite deps tmp ["logo.svg"]
        responseStatus resp `shouldBe` status200
        lookup "Content-Type" (responseHeaders resp) `shouldBe` Just "image/svg+xml"
        lookup "Content-Security-Policy" (responseHeaders resp)
          `shouldBe` Just (TE.encodeUtf8 previewCsp)

    it "serves a 0-byte file as an empty 200, not an error" $
      withSite $ \tmp deps -> do
        resp <- getSite deps tmp ["empty.css"]
        responseStatus resp `shouldBe` status200
        lookup "Content-Length" (responseHeaders resp) `shouldBe` Just "0"
        body <- responseBodyStrict resp
        body `shouldBe` ""

    it "serves an unknown extension as octet-stream with nosniff" $
      withSite $ \tmp deps -> do
        resp <- getSite deps tmp ["mystery.zzz"]
        responseStatus resp `shouldBe` status200
        let hdrs = responseHeaders resp
        lookup "Content-Type" hdrs `shouldBe` Just "application/octet-stream"
        lookup "X-Content-Type-Options" hdrs `shouldBe` Just "nosniff"
        -- The CSP is on EVERY response this handler serves.
        lookup "Content-Security-Policy" hdrs `shouldBe` Just (TE.encodeUtf8 previewCsp)

  describe "the directory rule" $ do
    it "answers a directory without a trailing slash with a 301 to the slash" $
      withSite $ \tmp deps -> do
        resp <- getSite deps tmp ["about"]
        responseStatus resp `shouldBe` status301
        let loc = maybe "" decodeUtf8 (lookup "Location" (responseHeaders resp))
        -- the WHOLE Location, not just a suffix: the root is one
        -- percent-encoded segment and the path follows it
        loc `shouldBe` "/api/files/site/" <> encSegment tmp <> "/about/"

    it "the 301 Location for a directory decodes back to the same site path" $
      withSite $ \tmp deps -> do
        resp <- getSite deps tmp ["about"]
        responseStatus resp `shouldBe` status301
        let loc = maybe "" decodeUtf8 (lookup "Location" (responseHeaders resp))
        loc `shouldSatisfy` T.isInfixOf (encSegment tmp)
        -- decoded, the root segment is the folder itself again
        T.isInfixOf (T.pack tmp) (T.replace "%2F" "/" loc) `shouldBe` True

    it "serves about/ as about/index.html" $
      withSite $ \tmp deps -> do
        resp <- getSite deps tmp ["about", ""]
        responseStatus resp `shouldBe` status200
        -- the body is streamed (responseStream), not a builder
        body <- decodeUtf8 <$> responseBodyStrict resp
        body `shouldSatisfy` T.isInfixOf "About"

    it "answers the bare root with a 301 to <root>/, never a 200" $
      withSite $ \tmp deps -> do
        resp <- getSite deps tmp []
        responseStatus resp `shouldBe` status301
        let loc = maybe "" decodeUtf8 (lookup "Location" (responseHeaders resp))
        -- the whole URL: the base-URL fix means the root is ONE
        -- percent-encoded segment and the Location ends with the slash
        loc `shouldBe` "/api/files/site/" <> encSegment tmp <> "/"

  describe "refusals are Seal's own message page, never a raw error body" $ do
    it "refuses a missing file with the escaped message page" $
      withSite $ \tmp deps -> assertMessagePage (getSite deps tmp ["nope.html"]) tmp "nope.html"

    it "refuses a blocked name with the message page" $
      withSite $ \tmp deps -> assertMessagePage (getSite deps tmp [".env"]) tmp ".env"

    it "refuses a .. segment with the message page" $
      withSite $ \tmp deps -> do
        resp <- getSite deps tmp ["..", "secrets.txt"]
        responseStatus resp `shouldBe` status404
        body <- responseBodyText resp
        body `shouldSatisfy` T.isInfixOf "isn&#39;t part of"

    it "refuses an in-root symlink with the message page" $
      withSite $ \tmp deps -> do
        let link = tmp </> "inroot.html"
        createFileLink (tmp </> "index.html") link
        assertMessagePage (getSite deps tmp ["inroot.html"]) tmp "inroot.html"

    it "refuses an escaping symlink with the message page" $
      withSite $ \tmp deps -> do
        let link = tmp </> "escape.html"
        createFileLink (tmp </> "outside" </> "secret.html") link
        assertMessagePage (getSite deps tmp ["escape.html"]) tmp "escape.html"

    it "refuses a symlink to a directory with the message page, not a 301" $
      withSite $ \tmp deps -> do
        -- The confinement check runs BEFORE the directory rule for this
        -- reason: a link to a folder canonicalises elsewhere, so it is a
        -- refusal like any other link, not a redirect into itself.
        createDirectoryLink (tmp </> "about") (tmp </> "linkdir")
        resp <- getSite deps tmp ["linkdir"]
        responseStatus resp `shouldBe` status404
        body <- responseBodyText resp
        body `shouldSatisfy` T.isInfixOf "isn&#39;t part of"
        lookup "Location" (responseHeaders resp) `shouldBe` Nothing

    it "escapes a script-y path on the message page" $
      withSite $ \tmp deps -> do
        resp <- getSite deps tmp ["<script>.html"]
        responseStatus resp `shouldBe` status404
        body <- responseBodyText resp
        body `shouldSatisfy` T.isInfixOf "&lt;script&gt;"
        body `shouldSatisfy` (not . T.isInfixOf "<script>")

    it "the message page carries the message CSP, no-store and nosniff" $
      withSite $ \tmp deps -> do
        resp <- getSite deps tmp ["nope.html"]
        let hdrs = responseHeaders resp
        lookup "Content-Type" hdrs `shouldBe` Just "text/html; charset=utf-8"
        lookup "Content-Security-Policy" hdrs `shouldBe` Just (TE.encodeUtf8 messageCsp)
        lookup "X-Content-Type-Options" hdrs `shouldBe` Just "nosniff"
        lookup "Cache-Control" hdrs `shouldBe` Just "no-store"

  describe "POST /api/files/site-preview — minting a preview-origin token" $ do
    it "returns the preview origin's URL for a folder and pins that folder" $
      withSite $ \tmp deps0 -> do
        h <- newPreviewOrigin
        deps <- withPreviewOriginOn deps0 h
        resp <- postMint deps (A.object ["root" .= tmp])
        responseStatus resp `shouldBe` status200
        body <- responseBodyText resp
        -- The URL is the preview origin's, at /s/<token>/index.html …
        body `shouldSatisfy` T.isInfixOf "\"url\":\"http://localhost:18081/s/"
        body `shouldSatisfy` T.isInfixOf "/index.html"
        -- … and it does NOT carry the folder: the token is the confinement.
        body `shouldSatisfy` (not . T.isInfixOf (T.pack tmp))
        -- The token it hands back is the one the origin resolves to that folder.
        let tok = fieldOf (fromMaybe (A.Object mempty) (decodeObject body)) "token"
        pinned <- resolvePreviewSite h tok
        pinned `shouldBe` Just tmp

    it "names the port the preview origin actually bound, over a fallback origin" $ do
      -- Done-when #1/#2: occupy gcPort + 1 so the preview origin falls back to
      -- an OS-chosen port, then the mint's url and origin carry THAT port.
      q <- Raw.freePort
      hold <- bindHoldSocket q
      withSite $ \tmp deps0 -> do
        h <- newPreviewOrigin
        let cfg = defaultGatewayConfig { gcHost = "127.0.0.1", gcPort = q - 1 }
        withAsync (runPreviewOrigin loggerForTests cfg deps0 h) $ \_ -> do
          base <- waitForBase h
          let bound = T.takeWhileEnd (/= ':') base
              boundN = read (T.unpack bound) :: Int
          boundN `shouldSatisfy` (\n -> n /= q && n /= q - 1)
          resp <- postMint (deps0 { adPreviewOrigin = Just h }) (A.object ["root" .= tmp])
          responseStatus resp `shouldBe` status200
          body <- responseBodyText resp
          body `shouldSatisfy` T.isInfixOf ("\"url\":\"http://127.0.0.1:" <> bound <> "/s/")
          body `shouldSatisfy` T.isInfixOf ("\"origin\":\"http://127.0.0.1:" <> bound <> "\"")
          -- and /api/health reports the same bound origin
          hresp <- runAppResp (apiApp (deps0 { adPreviewOrigin = Just h }))
            (mkGetReq ["api", "health"] [])
          hbody <- responseBodyText hresp
          hbody `shouldSatisfy` T.isInfixOf ("\"previewOrigin\":\"http://127.0.0.1:" <> bound <> "\"")
      close hold

    it "mints a fresh token on every press" $
      withSite $ \tmp deps0 -> do
        h <- newPreviewOrigin
        deps <- withPreviewOriginOn deps0 h
        a <- responseBodyText =<< postMint deps (A.object ["root" .= tmp])
        b <- responseBodyText =<< postMint deps (A.object ["root" .= tmp])
        a `shouldNotBe` b

    it "answers 403 JSON when the file explorer is switched off" $ do
      deps <- mkDeps mkFailClosedFileExplorer False "/tmp"
      resp <- postMint deps (A.object ["root" .= ("/srv/www" :: Text)])
      responseStatus resp `shouldBe` status403

    it "answers 503 when the preview listener is not running" $
      withSite $ \tmp deps0 -> do
        resp <- postMint deps0 (A.object ["root" .= tmp])
        responseStatus resp `shouldBe` status503

    it "opens the named file, not index.html, when the body names one" $
      withSite $ \tmp deps0 -> do
        h <- newPreviewOrigin
        deps <- withPreviewOriginOn deps0 h
        resp <- postMint deps (A.object ["root" .= tmp, "file" .= ("about/index.html" :: Text)])
        responseStatus resp `shouldBe` status200
        body <- responseBodyText resp
        -- the URL ends at the named page, inside the same minted token
        body `shouldSatisfy` T.isInfixOf "/s/"
        body `shouldSatisfy` T.isInfixOf "/about/index.html"
        -- still no folder in the URL: the token is the confinement
        body `shouldSatisfy` (not . T.isInfixOf (T.pack tmp))
        let tok = fieldOf (fromMaybe (A.Object mempty) (decodeObject body)) "token"
        pinned <- resolvePreviewSite h tok
        pinned `shouldBe` Just tmp

    it "a file that would climb out of the folder opens the site root instead" $
      withSite $ \tmp deps0 -> do
        h <- newPreviewOrigin
        deps <- withPreviewOriginOn deps0 h
        resp <- postMint deps (A.object ["root" .= tmp, "file" .= ("../../etc/passwd" :: Text)])
        responseStatus resp `shouldBe` status200
        body <- responseBodyText resp
        -- siteRelPath refuses ".."; the answer is the site's index.html
        body `shouldSatisfy` T.isInfixOf "/index.html"
        body `shouldSatisfy` (not . T.isInfixOf "passwd")
        body `shouldSatisfy` (not . T.isInfixOf "..")

    it "a blocked name in the file opens the site root, never the blocked file" $
      withSite $ \tmp deps0 -> do
        h <- newPreviewOrigin
        deps <- withPreviewOriginOn deps0 h
        resp <- postMint deps (A.object ["root" .= tmp, "file" .= (".env" :: Text)])
        responseStatus resp `shouldBe` status200
        body <- responseBodyText resp
        body `shouldSatisfy` T.isInfixOf "/index.html"
        body `shouldSatisfy` (not . T.isInfixOf ".env")

    it "a page in a subfolder and the site root are different URLs of one minted site" $
      withSite $ \tmp deps0 -> do
        h <- newPreviewOrigin
        deps <- withPreviewOriginOn deps0 h
        a <- responseBodyText =<< postMint deps (A.object ["root" .= tmp, "file" .= ("about/index.html" :: Text)])
        b <- responseBodyText =<< postMint deps (A.object ["root" .= tmp, "file" .= ("index.html" :: Text)])
        let urlOf t = fieldOf (fromMaybe (A.Object mempty) (decodeObject t)) "url"
        urlOf a `shouldSatisfy` T.isInfixOf "/about/index.html"
        urlOf b `shouldSatisfy` T.isInfixOf "/index.html"
        urlOf a `shouldNotBe` urlOf b

    it "answers 400 when the body names no folder" $
      withSite $ \_ deps0 -> do
        h <- newPreviewOrigin
        deps <- withPreviewOriginOn deps0 h
        resp <- postMint deps (A.object [])
        responseStatus resp `shouldBe` status400

  describe "the explorer's gate is the preview's gate" $ do
    it "answers 403 JSON when the file explorer is disabled" $ do
      deps <- mkDeps mkFailClosedFileExplorer False "/tmp"
      resp <- getSite deps "/srv/www" ["index.html"]
      responseStatus resp `shouldBe` status403
      let hdrs = responseHeaders resp
      lookup "Content-Type" hdrs `shouldBe` Just "application/json"

  describe "the workdirs exemption (checkBlockedPath, not a raw name test)" $ do
    it "serves a file in a site rooted under <cache>/workdirs" $
      withSystemTempDirectory "seal-site-workdirs" $ \tmp -> do
        let cacheRoot = tmp </> ".seal" </> "cache"
            site = cacheRoot </> "workdirs" </> "s1" </> "site"
        createDirectoryIfMissing True site
        TIO.writeFile (site </> "index.html") indexHtml
        deps <- mkDeps (mkLocalFileExplorer 131072 131072) True cacheRoot
        -- A FILE, not the bare root: the bare root is a 301 that reads
        -- nothing, so it never reaches checkBlockedPath at all.
        resp <- getSite deps site ["index.html"]
        responseStatus resp `shouldBe` status200
        body <- responseBodyStrict resp
        body `shouldBe` indexBytes

    it "still refuses a file in a blocked location outside the workdirs cache" $
      withSystemTempDirectory "seal-site-blocked" $ \tmp -> do
        -- No blocked NAME in the URL (so siteRelPath cannot catch it) —
        -- the refusal must come from checkBlockedPath on the canonical
        -- path. The site root itself carries .ssh, so the canonical
        -- candidate does too, and the path is refused.
        let cacheRoot = tmp </> ".seal" </> "cache"
            site = tmp </> ".ssh" </> "site"
        createDirectoryIfMissing True site
        TIO.writeFile (site </> "index.html") indexHtml
        deps <- mkDeps (mkLocalFileExplorer 131072 131072) True cacheRoot
        resp <- getSite deps site ["index.html"]
        responseStatus resp `shouldBe` status404
        let hdrs = responseHeaders resp
        lookup "Content-Security-Policy" hdrs `shouldBe` Just (TE.encodeUtf8 messageCsp)
        body <- responseBodyText resp
        body `shouldSatisfy` T.isInfixOf "isn&#39;t part of"

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

indexHtml :: Text
indexHtml = "<!DOCTYPE html><html><head><link rel=stylesheet href=style.css></head><body><h1>My Portfolio</h1></body></html>"

-- | The index page as bytes.
indexBytes :: BC.ByteString
indexBytes = encodeUtf8 indexHtml

-- | The fixtures every site test starts from: a page, a stylesheet, an
-- image, an SVG, an empty file, an unknown type, a subfolder with its own
-- page, and a file OUTSIDE the site that an escaping link aims at.
withSite :: (FilePath -> ApiDeps -> IO a) -> IO a
withSite act = withSystemTempDirectory "seal-site" $ \tmp -> do
  let site = tmp </> "www"
  createDirectoryIfMissing True (site </> "about")
  createDirectoryIfMissing True (tmp </> "outside")
  TIO.writeFile (site </> "index.html") indexHtml
  TIO.writeFile (site </> "style.css") "body{color:#123456}"
  BC.writeFile (site </> "logo.png") (BC.pack "\137PNG\r\n\026\nnot-really")
  TIO.writeFile (site </> "logo.svg") "<svg xmlns=\"http://www.w3.org/2000/svg\"><rect/></svg>"
  BC.writeFile (site </> "empty.css") ""
  BC.writeFile (site </> "mystery.zzz") "???"
  TIO.writeFile (site </> ".env") "SECRET=1"
  TIO.writeFile (site </> "about" </> "index.html") "<h1>About</h1>"
  TIO.writeFile (tmp </> "outside" </> "secret.html") "outside the site"
  deps <- mkDeps (mkLocalFileExplorer 131072 131072) True tmp
  act site deps

-- | Build minimal ApiDeps for the site route. Mirrors ApiFilesSpec's own
-- builder (the file explorer routes never read the other fields).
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
  { csCreate    = \_ -> error "cron store stub: csCreate"
  , csRead      = \_ -> error "cron store stub: csRead"
  , csList      = error "cron store stub: csList"
  , csSave      = \_ -> error "cron store stub: csSave"
  , csDelete    = \_ -> error "cron store stub: csDelete"
  , csRecordRun = \_ _ -> error "cron store stub: csRecordRun"
  , csListRuns  = \_ _ -> error "cron store stub: csListRuns"
  , csUpdateRun = \_ _ -> error "cron store stub: csUpdateRun"
  , csModify = \_ _ -> error "cron store stub: csModify"
  , csLock = error "cron store stub: csLock"
  }

-- | A folder percent-encoded as ONE segment, the way the pane builds it:
-- every "/" becomes %2F and nothing is split.
encSegment :: FilePath -> Text
encSegment = T.replace "/" "%2F" . T.pack

-- | The message page's own assertion: 404, escaped copy, escaped under the
-- app tokens, and no bridge.
assertMessagePage :: IO Response -> FilePath -> Text -> Expectation
assertMessagePage act root path = do
  resp <- act
  responseStatus resp `shouldBe` status404
  let hdrs = responseHeaders resp
  lookup "Content-Type" hdrs `shouldBe` Just "text/html; charset=utf-8"
  lookup "Content-Security-Policy" hdrs `shouldBe` Just (TE.encodeUtf8 messageCsp)
  body <- responseBodyText resp
  body `shouldSatisfy` T.isInfixOf "isn&#39;t part of"
  body `shouldSatisfy` T.isInfixOf (T.pack root)
  body `shouldSatisfy` T.isInfixOf path
  body `shouldSatisfy` (not . T.isInfixOf "<script")
  body `shouldSatisfy` (not . T.isInfixOf "<iframe")

-- | The JSON object a response body carries, if it is one.
decodeObject :: Text -> Maybe A.Value
decodeObject t = A.decode (BL.fromStrict (encodeUtf8 t))

-- | One string field of a JSON object.
fieldOf :: A.Value -> Text -> Text
fieldOf (A.Object o) k = case KeyMap.lookup (Key.fromText k) o of
  Just (A.String t) -> t
  _ -> ""
fieldOf _ _ = ""

-- | A POST of a JSON body to the site-preview mint route.
postMint :: ApiDeps -> A.Value -> IO Response
postMint deps body = do
  -- One-shot body: the first read returns the bytes, the next signals EOF.
  usedRef <- newIORef False
  let readChunk = do
        already <- readIORef usedRef
        if already then pure BS.empty
          else writeIORef usedRef True >> pure (BL.toStrict (A.encode body))
  let req = setRequestBodyChunks readChunk defaultRequest
        { requestMethod = "POST"
        , pathInfo = ["api", "files", "site-preview"]
        , queryString = []
        , requestHeaders = [("Content-Type", "application/json")]
        }
  runAppResp (apiApp deps) req

-- | A deps record with the preview origin running, at a fixed origin.
withPreviewOriginOn :: ApiDeps -> PreviewOriginHandle -> IO ApiDeps
withPreviewOriginOn deps h = do
  setPreviewOriginBase h "http://localhost:18081"
  pure deps { adPreviewOrigin = Just h }

-- | A GET on the site route for @root@ and the given relative segments.
getSite :: ApiDeps -> FilePath -> [Text] -> IO Response
getSite deps root rel =
  runAppResp (apiApp deps) (mkGetReq (siteSegs root rel) [])

mkGetReq :: [Text] -> [(Text, Maybe Text)] -> Request
mkGetReq segments params = defaultRequest
  { requestMethod = "GET"
  , pathInfo = segments
  , queryString = map (\(k, v) -> (BC.pack (T.unpack k), fmap (BC.pack . T.unpack) v)) params
  , requestHeaders = []
  }

runAppResp :: Application -> Request -> IO Response
runAppResp app req = do
  mv <- newEmptyMVar
  _rr <- app req (\resp -> putMVar mv resp >> pure ResponseReceived)
  takeMVar mv

responseBodyText :: Response -> IO Text
responseBodyText (ResponseBuilder _ _ builderBody) =
  decodeUtf8 . BL.toStrict <$> runBuilder builderBody
responseBodyText (ResponseRaw _ _) = pure ""
responseBodyText ResponseFile {} = pure ""
responseBodyText ResponseStream {} = pure ""

responseBodyStrict :: Response -> IO BC.ByteString
responseBodyStrict resp = do
  let (_, _, withBody) = responseToStream resp
  withBody $ \body -> do
    chunks <- newIORef []
    body
      (\b -> modifyIORef' chunks (BL.toStrict (toLazyByteString b) :))
      (pure ())
    BC.concat . reverse <$> readIORef chunks

runBuilder :: Builder -> IO BL.ByteString
runBuilder b = pure (toLazyByteString b)

-- | A silent logger for the preview origin runs in this spec.
loggerForTests :: SealLogger
loggerForTests = unsafePerformIO $ do
  let scribe = Scribe
        { liPush = \_ -> pure ()
        , scribePermitItem = permitItem DebugS
        , scribeFinalizer = pure ()
        }
  newSealLoggerWithScribe scribe DebugS
{-# NOINLINE loggerForTests #-}

-- | Hold a port so the preview origin's default (gcPort + 1) falls back.
bindHoldSocket :: Int -> IO Socket
bindHoldSocket port = do
  addr : _ <- getAddrInfo (Just defaultHints { addrSocketType = Stream })
                 (Just "127.0.0.1") (Just (show port))
  sock <- openSocket addr
  setSocketOption sock ReuseAddr 1
  bind sock (addrAddress addr)
  listen sock 8
  pure sock

-- | Poll until the preview origin records the base URL it bound.
waitForBase :: PreviewOriginHandle -> IO T.Text
waitForBase h = go (200 :: Int)
  where
    go 0 = fail "preview origin did not record a base URL"
    go n = do
      b <- previewOriginBaseUrl h
      case b of
        Just base -> pure base
        Nothing -> threadDelay 50_000 >> go (n - 1)
