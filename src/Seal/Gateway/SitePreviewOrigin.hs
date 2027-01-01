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
  , previewPortPlan
  , BindFailClass (..)
  , PreviewBindError (..)
  , PreviewBind (..)
  , BindAttempt
  , bindAttempt
  , previewOriginPlan
  , bindPreviewSocket
  , phraseSlot
  , bindFailureLine
  , PreviewOriginHandle
  , newPreviewOrigin
  , mintPreviewSite
  , resolvePreviewSite
  , previewOriginUrl
  , previewOriginBaseUrl
  , setPreviewOriginBase
  ) where

import Control.Exception (IOException, try)
import GHC.IO.Exception (IOErrorType (..))
import Control.Monad (forM_)
import Data.Text (Text)
import Data.Text qualified as T
import Data.String (fromString)
import Katip (Severity (..), ls)
import System.IO.Error (ioeGetErrorType, isAlreadyInUseError, isPermissionError)
import Network.HTTP.Types (methodGet, status404)
import Network.Socket
  ( AddrInfo, SockAddr (SockAddrInet), Socket, SocketOption (ReuseAddr)
  , SocketType (Stream), addrAddress, addrSocketType, bind, close, defaultHints
  , getAddrInfo, getSocketName, listen, openSocket, setSocketOption )
import Network.Wai (Application, pathInfo, requestMethod, responseLBS)
import Network.Wai.Handler.Warp (defaultSettings, runSettingsSocket, setHost)
import Network.Wai.Handler.WarpTLS (runTLSSocket, tlsSettings)

import Seal.Gateway.API
  ( ApiDeps (..), SiteServing (..), serveSiteTree, siteDisabledResponse )
import Seal.Gateway.Config (GatewayConfig (..), tlsEnabled)
import Seal.Logging.Logger (SealLogger, logIO)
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

-- | The ports the preview listener may bind, in order.
--
--   * pinned (@Just p@): @[p]@ — that port and no other, no fallback.
--   * unset: @[port + 1, 0]@ — the default, then an OS-chosen port; or just
--     @[0]@ when the gateway itself is on 65535 (there is no port + 1).
previewPortPlan :: GatewayConfig -> [Int]
previewPortPlan cfg = case gcPreviewPort cfg of
  Just p -> [p]
  Nothing
    | gcPort cfg == 65535 -> [0]
    | otherwise -> [gcPort cfg + 1, 0]

-- | A closed classification of a bind failure. Deliberately not the
-- 'IOException' itself: nothing an operator reads is the exception's @show@.
data BindFailClass
  = BindAlreadyInUse          -- ^ the port was taken ('isAlreadyInUseError')
  | BindPermissionDenied      -- ^ a privileged port ('isPermissionError')
  | BindAddressNotAvailable   -- ^ @unsupported operation@ / no address
  | BindOtherFailure          -- ^ anything else
  deriving stock (Eq, Show)

-- | Why the preview origin did not bind.
data PreviewBindError
  = PreviewPortInUse Int
    -- ^ a real port, pinned or default, was already taken
  | PreviewBindFailed BindFailClass Int
    -- ^ another bind error, and the port it was on (0 = the OS-chosen entry)
  | PreviewAvoided Int
    -- ^ the OS kept choosing the gateway's own port; giving up rather than
    --   shadowing it (the preview fork runs before the gateway binds)
  deriving stock (Eq, Show)

-- | A bound listener and the port it actually took.
data PreviewBind = PreviewBind
  { pbSocket :: Socket
  , pbPort   :: Int
  }

-- | One bind attempt: the socket, or the failure class.
type BindAttempt = Int -> IO (Either BindFailClass Socket)

-- | The real attempt: @getAddrInfo@ for the host and port, @openSocket@,
-- @ReuseAddr 1@, @bind@, @listen 8@. The socket is closed when a later step
-- fails; an empty @getAddrInfo@ answer is 'BindOtherFailure' (never a partial
-- bind).
bindAttempt :: String -> BindAttempt
bindAttempt host p = do
  resolved <- try (getAddrInfo (Just defaultHints { addrSocketType = Stream })
                      (Just host) (Just (show p))) :: IO (Either IOException [AddrInfo])
  case resolved of
    Left e     -> pure (Left (classifyIOError e))
    Right []   -> pure (Left BindOtherFailure)
    Right (addr : _) -> do
      sock <- openSocket addr
      r <- try (do setSocketOption sock ReuseAddr 1
                   bind sock (addrAddress addr)
                   listen sock 8
                   pure sock) :: IO (Either IOException Socket)
      case r of
        Left e  -> close sock >> pure (Left (classifyIOError e))
        Right s -> pure (Right s)

-- | Classify a bind / resolve failure. @IOErrorType@ has no @NoAddress@
-- constructor: a non-local host surfaces as @unsupported operation@.
classifyIOError :: IOException -> BindFailClass
classifyIOError e
  | isAlreadyInUseError e = BindAlreadyInUse
  | isPermissionError e   = BindPermissionDenied
  | otherwise = case ioeGetErrorType e of
      UnsupportedOperation -> BindAddressNotAvailable
      _ -> BindOtherFailure

-- | Try the plan in order and answer the first port that binds.
--
--   * A real port that fails is skipped; a pinned plan (one entry) stops at its
--     first failure with no retry, and a defaulted plan continues to its next
--     entry, reporting the last failure if none binds.
--   * A bound port equal to @avoid@ is never returned: the preview fork runs
--     before the gateway binds, so letting the preview take the gateway's port
--     would kill the gateway at boot. The @0@ entry (the OS picks) retries up
--     to 3 times on @avoid@, then gives up with 'PreviewAvoided'.
previewOriginPlan
  :: BindAttempt -> [Int] -> Int
  -> IO (Either PreviewBindError PreviewBind)
previewOriginPlan attempt plan avoid = go plan (2 :: Int)  -- 3 attempts in total on the 0 entry
  where
    pinned = length plan == 1
    go [] _ = pure (Left (PreviewBindFailed BindOtherFailure 0))
    go (p : ps) retries = do
      r <- attempt p
      case r of
        Left cls -> do
          let failed
                | cls == BindAlreadyInUse = PreviewPortInUse p
                | otherwise = PreviewBindFailed cls p
          if pinned || null ps then pure (Left failed) else go ps retries
        Right sock -> do
          bound <- socketPort sock
          if bound == avoid
            then do
              close sock
              if p == 0 && retries > 0
                then go (0 : ps) (retries - 1)
                else pure (Left (if p == 0 then PreviewAvoided avoid
                                else PreviewBindFailed BindOtherFailure p))
            else pure (Right (PreviewBind sock bound))

-- | Bind the preview origin for the configured host, total on the invariant
-- that the preview listener never takes the gateway's port.
bindPreviewSocket
  :: String -> GatewayConfig -> IO (Either PreviewBindError PreviewBind)
bindPreviewSocket host cfg =
  previewOriginPlan (bindAttempt host) (previewPortPlan cfg) (gcPort cfg)

-- | Bind the preview origin's listener and serve it.
--
-- The port comes from 'previewPortPlan': @preview_port@ when set, else the
-- gateway's port + 1 with an OS-chosen fallback, else an OS-chosen port when
-- the gateway is on 65535. The port actually bound is recorded on the handle
-- before the first request can arrive, so a mint is never answered with a URL
-- that does not answer.
--
-- Binds @host@ — the same host the gateway binds.
--
-- Under TLS the listener serves HTTPS with the gateway's own certificate:
-- an @http@ preview under an @https@ gateway is mixed content.
runPreviewOrigin
  :: SealLogger -> GatewayConfig -> ApiDeps -> PreviewOriginHandle -> IO ()
runPreviewOrigin logger cfg deps h =
  bindPreviewSocket (T.unpack (gcHost cfg)) cfg >>= \case
    Left err -> logIO logger WarningS (ls (bindFailureLine cfg err))
    Right pb -> do
      setPreviewOriginBase h (previewOriginAt cfg (gcHost cfg) (pbPort pb))
      forM_ (bindOutcomeLine cfg pb) (\(sev, msg) -> logIO logger sev (ls msg))
      let settings = setHost (fromString (T.unpack (gcHost cfg))) defaultSettings
          app = previewOriginApp deps h
      case (gcTlsCert cfg, gcTlsKey cfg) of
        (Just cert, Just key) ->
          runTLSSocket (tlsSettings (T.unpack cert) (T.unpack key)) settings (pbSocket pb) app
        _ -> runSettingsSocket settings (pbSocket pb) app

-- | The slot a phrase occupies in a message: @" (permission denied)"@ for a
-- known phrase, @""@ for 'BindOtherFailure' (no parenthetical, no stray
-- comma).
phraseSlot :: Maybe Text -> Text
phraseSlot = maybe "" (\ph -> " (" <> ph <> ")")

-- | The phrase and fix for a failure class. 'BindOtherFailure' has no phrase.
classPhrase :: BindFailClass -> Maybe Text
classPhrase cls = case cls of
  BindAlreadyInUse        -> Just "already in use"
  BindPermissionDenied    -> Just "permission denied"
  BindAddressNotAvailable -> Just "address not available"
  BindOtherFailure        -> Nothing

classFix :: BindFailClass -> Text
classFix cls = case cls of
  BindAlreadyInUse        -> "Set [gateway] preview_port to a free port, or remove it."
  BindPermissionDenied    -> "Set [gateway] preview_port to a port above 1024, or remove it."
  BindAddressNotAvailable ->
    "Check [gateway] host: this port cannot be bound on that address. Or remove [gateway] preview_port."
  BindOtherFailure ->
    "Check [gateway] host and [gateway] preview_port in ~/.seal/security.toml, or remove preview_port."

-- | The one warning line for a bind that did not happen.
bindFailureLine :: GatewayConfig -> PreviewBindError -> Text
bindFailureLine _ err = case err of
  PreviewPortInUse p ->
    "site preview origin did not start: port " <> T.pack (show p)
      <> " is already in use, so Open in new tab is unavailable. "
      <> classFix BindAlreadyInUse
  PreviewBindFailed cls p ->
    "site preview origin did not start: port " <> shownPort p
      <> " could not be bound" <> phraseSlot (classPhrase cls)
      <> ", so Open in new tab is unavailable. " <> classFix cls
  PreviewAvoided avoid ->
    "site preview origin did not start: the OS kept choosing the gateway port ("
      <> T.pack (show avoid)
      <> "), so Open in new tab is unavailable. Set [gateway] preview_port in "
      <> "~/.seal/security.toml to pin the port."
  where
    shownPort 0 = "an OS-chosen port"
    shownPort p = T.pack (show p)

-- | The line (if any) for a successful bind: a fallback is always reported.
bindOutcomeLine :: GatewayConfig -> PreviewBind -> Maybe (Severity, Text)
bindOutcomeLine cfg pb = case gcPreviewPort cfg of
  Just _ -> Just (InfoS, "site preview origin: listening on "
                   <> T.pack (show (pbPort pb)) <> ".")
  Nothing
    | gcPort cfg == 65535 ->
        Just (WarningS, "site preview origin: the gateway port is 65535, so "
          <> "there is no port + 1; listening on " <> T.pack (show (pbPort pb))
          <> ". Set [gateway] preview_port in ~/.seal/security.toml to pin the port.")
    | pbPort pb == gcPort cfg + 1 ->
        Just (InfoS, "site preview origin: listening on " <> T.pack (show (pbPort pb)) <> ".")
    | otherwise ->
        Just (WarningS, "site preview origin: port " <> T.pack (show (gcPort cfg + 1))
          <> " is already in use; listening on " <> T.pack (show (pbPort pb))
          <> " instead. Set [gateway] preview_port in ~/.seal/security.toml to pin the port.")

-- | The port a listening socket actually bound.
socketPort :: Socket -> IO Int
socketPort sock = do
  SockAddrInet p _ <- getSocketName sock
  pure (fromIntegral p)
