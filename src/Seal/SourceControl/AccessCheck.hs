{-# LANGUAGE OverloadedStrings #-}
-- | Whether Seal can read a repository with the sign-in it has stored.
--
-- A token or bot-account repository is checked with one native HTTPS
-- request: @GET https:\/\/github.com\/\<owner\>\/\<name\>.git\/info\/refs?service=git-upload-pack@
-- with exactly the @Authorization@ header the clone sends
-- ('Seal.SourceControl.Clone.renderPatHeader'). That is the first request
-- @git clone@ makes, so a git upload-pack advertisement in answer means Git
-- will let this token read this repository. No subprocess, no argv.
--
-- A deploy-key repository is checked with the existing @git ls-remote@ path
-- ('Seal.SourceControl.Clone.lsRemoteRepo') under a timeout.
--
-- What leaves this module is a closed set: 'AccessOk' with how and how long,
-- or 'AccessFailed' with one 'AccessCause'. The host's answer text, git's
-- output and exception messages are never shown, logged or returned, and a
-- 'Request' or 'HttpException' is never 'show'n (its 'Show' prints headers).
module Seal.SourceControl.AccessCheck
  ( -- * Results
    AccessCause (..)
  , accessCauseWire
  , accessHeadline
  , AccessHow (..)
  , accessHowWire
  , AccessResult (..)
  , accessResultJson
  , accessLogLine
    -- * The probe
  , ProbeTarget
  , mkProbeTarget
  , probeUrl
  , probeRequest
  , probeTimeoutMicros
  , probeReadLimit
  , ProbeReply (..)
  , classifyProbe
  , classifyHttpException
    -- * Running a check
  , AccessCheckDeps (..)
  , checkRepoAccess
  , httpProbeSend
    -- * Listing branches
  , BranchesResult (..)
  , branchesResultJson
  , branchesLogLine
  , branchesReadLimit
  , listRepoBranches
    -- * One check per repository at a time
  , SingleFlight
  , newSingleFlight
  , singleFlight
  ) where

import Control.Concurrent.MVar (MVar, modifyMVar, modifyMVar_, newEmptyMVar, newMVar, putMVar, readMVar)
import Control.Exception
  ( Exception (..), SomeAsyncException, SomeException, mask, throwIO, try )
import Control.Monad (mfilter)
import Data.Aeson (Value, object, (.=))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Word (Word64)
import Network.HTTP.Client
  ( HttpException (..), HttpExceptionContent (..), Manager, Request, brReadSome
  , defaultRequest, responseBody, responseHeaders, responseStatus
  , responseTimeoutMicro, withResponse )
import Network.HTTP.Client qualified as HC
import Network.HTTP.Types (ResponseHeaders, hAuthorization, hContentType, hUserAgent, statusCode)
import System.Timeout (timeout)

import Seal.Security.Vault (VaultHandle (vhGet))
import Seal.Security.Vault.Age (VaultError (..))
import Seal.SourceControl.Clone
  ( ClonePlan (..), CloneError (..), patAuthorization, planClone )
import Seal.SourceControl.RefAdvert (RefAdvert (..), maxBranches, parseAdvertisement)
import Seal.SourceControl.Repo (RepoCredential (..), SourceRepo (..), hostAllowed, repoIdText)
import Seal.Tools.Args (branchNameText)

----------------------------------------------------------------------------
-- Results
----------------------------------------------------------------------------

-- | Why Seal could not read a repository. The wire names ('accessCauseWire')
-- are a stable API: the web app words each one itself.
data AccessCause
  = AccessTokenRejected
    -- ^ 401: the host does not accept the token.
  | AccessNotFound
    -- ^ 404: no such repository, or the token can't see it (GitHub does
    -- not say which).
  | AccessForbidden
    -- ^ 403 with no single-sign-on or rate-limit mark: the token sees the
    -- repository but may not read its files.
  | AccessSsoRequired
    -- ^ 403 with @X-GitHub-SSO@: the token is not authorized for the
    -- organization's single sign-on.
  | AccessRateLimited
    -- ^ 429, or 403 with @X-RateLimit-Remaining: 0@.
  | AccessMoved
    -- ^ 3xx. Redirects are not followed, so the token never goes elsewhere.
  | AccessHostError
    -- ^ 5xx.
  | AccessUnexpected
    -- ^ An answer that is not a git upload-pack advertisement (a proxy or a
    -- network login page), or another status.
  | AccessUnreachable
    -- ^ No connection: name lookup, connect, TLS or socket failure.
  | AccessTimedOut
    -- ^ No answer in time.
  | AccessSecretMissing
    -- ^ The vault has no entry under the repository's vault key.
  | AccessKeyNotAccepted
    -- ^ Deploy key: @git ls-remote@ failed.
  | AccessUnsupported
    -- ^ An address this check does not handle (not https, a host outside
    -- the allow-list, a plain git server, an owner or name it refuses).
  deriving stock (Eq, Ord, Show, Enum, Bounded)

accessCauseWire :: AccessCause -> Text
accessCauseWire = \case
  AccessTokenRejected -> "token-rejected"
  AccessNotFound -> "not-found"
  AccessForbidden -> "forbidden"
  AccessSsoRequired -> "sso-required"
  AccessRateLimited -> "rate-limited"
  AccessMoved -> "moved"
  AccessHostError -> "host-error"
  AccessUnexpected -> "unexpected-answer"
  AccessUnreachable -> "unreachable"
  AccessTimedOut -> "timed-out"
  AccessSecretMissing -> "secret-missing"
  AccessKeyNotAccepted -> "key-not-accepted"
  AccessUnsupported -> "unsupported"

-- | A fixed English headline per cause, for clients that don't word the
-- cause themselves. Never carries anything the host said.
accessHeadline :: AccessCause -> Text
accessHeadline = \case
  AccessTokenRejected -> "GitHub rejected the token"
  AccessNotFound -> "GitHub shows no such repository to this token"
  AccessForbidden -> "the token may not read this repository's files"
  AccessSsoRequired -> "the token is not authorized for the organization's single sign-on"
  AccessRateLimited -> "GitHub is limiting requests for this token"
  AccessMoved -> "GitHub says this repository has moved"
  AccessHostError -> "GitHub had a problem answering"
  AccessUnexpected -> "the answer was not a Git repository"
  AccessUnreachable -> "Seal could not reach the host"
  AccessTimedOut -> "the host did not answer in time"
  AccessSecretMissing -> "the stored secret is not in the vault"
  AccessKeyNotAccepted -> "the deploy key was not accepted"
  AccessUnsupported -> "Seal can't check this address"

-- | How the check reached the repository.
data AccessHow = AccessOverHttps | AccessOverSsh
  deriving stock (Eq, Show)

accessHowWire :: AccessHow -> Text
accessHowWire = \case
  AccessOverHttps -> "https"
  AccessOverSsh -> "ssh"

-- | The outcome of a check that really asked the host (or found nothing to
-- ask with). A check that could not start (vault locked) is a 'VaultError'
-- instead, so it can never read as a result.
data AccessResult
  = AccessOk !AccessHow !Word64
    -- ^ Seal can read the repository; the latency in milliseconds.
  | AccessFailed !AccessCause
  deriving stock (Eq, Show)

-- | @{ok:true, how, latencyMs}@ or @{ok:false, cause, error}@.
accessResultJson :: AccessResult -> Value
accessResultJson = \case
  AccessOk how ms -> object
    [ "ok" .= True, "how" .= accessHowWire how, "latencyMs" .= ms ]
  AccessFailed cause -> object
    [ "ok" .= False, "cause" .= accessCauseWire cause, "error" .= accessHeadline cause ]

-- | One structured log line: the repository id, the cause code and the time.
-- No address, header or answer text.
accessLogLine :: SourceRepo -> AccessResult -> Text
accessLogLine r = \case
  AccessOk how ms -> "repo-check id=" <> repoIdText (srId r) <> " ok how=" <> accessHowWire how <> " ms=" <> T.pack (show ms)
  AccessFailed cause -> "repo-check id=" <> repoIdText (srId r) <> " cause=" <> accessCauseWire cause

----------------------------------------------------------------------------
-- The probe target
----------------------------------------------------------------------------

-- | Where the probe goes. Opaque: built only by 'mkProbeTarget', so it is
-- always an https address on an allowed host with a validated owner and
-- name, and it never holds a credential.
data ProbeTarget = ProbeTarget
  { _probeTarget_host :: !Text
  , _probeTarget_owner :: !Text
  , _probeTarget_name :: !Text
  }
  deriving stock (Eq)

instance Show ProbeTarget where
  show = T.unpack . probeUrl

-- | The probe target of a token or bot-account repository. Uses the clone's
-- own plan ('planClone'), so the check and the clone agree on what is
-- allowed and an SSH-form address is rewritten the same way. Then requires
-- @https:\/\/@ (a Basic header never crosses plain HTTP), an allowed host
-- with no user part or port, and exactly @\<owner\>\/\<name\>[.git]@ with
-- each part made of letters, digits, @.@, @_@ and @-@, not starting with
-- @.@ or @-@.
mkProbeTarget :: SourceRepo -> Either AccessCause ProbeTarget
mkProbeTarget repo = case planClone repo of
  Right (ClonePlanExtraHeader url _) -> parseTarget url
  _ -> Left AccessUnsupported
  where
    parseTarget url = do
      rest <- maybe (Left AccessUnsupported) Right (T.stripPrefix "https://" url)
      let (h, p) = T.breakOn "/" rest
      ok (hostAllowed h)
      let p1 = T.dropWhileEnd (== '/') (T.drop 1 p)
          p2 = fromMaybe p1 (T.stripSuffix ".git" p1)
      case T.splitOn "/" p2 of
        [o, n] | validPart o && validPart n ->
          Right ProbeTarget { _probeTarget_host = h, _probeTarget_owner = o, _probeTarget_name = n }
        _ -> Left AccessUnsupported
    ok b = if b then Right () else Left AccessUnsupported
    validPart t =
      not (T.null t)
        && T.length t <= 100
        && not (T.isPrefixOf "." t)
        && not (T.isPrefixOf "-" t)
        && T.all partChar t
    partChar c = isAsciiLower c || isAsciiUpper c || isDigit c || c `elem` ("._-" :: String)

-- | The probe address. Token-free by construction.
probeUrl :: ProbeTarget -> Text
probeUrl t = "https://" <> _probeTarget_host t <> probePath t <> "?service=git-upload-pack"

probePath :: ProbeTarget -> Text
probePath t = "/" <> _probeTarget_owner t <> "/" <> _probeTarget_name t <> ".git/info/refs"

-- | How long the host may take to answer: 10 seconds.
probeTimeoutMicros :: Int
probeTimeoutMicros = 10000000

-- | How much of the answer is read: the first pkt-line and the content type
-- decide, so 4 KiB is plenty.
probeReadLimit :: Int
probeReadLimit = 4096

-- | The one request the check sends: an HTTPS GET of the info/refs address
-- with the given @Authorization@ value, following no redirect (a redirect
-- must never carry the header to another host), with a response timeout.
probeRequest :: ProbeTarget -> ByteString -> Request
probeRequest t authorization = defaultRequest
  { HC.method = "GET"
  , HC.secure = True
  , HC.host = TE.encodeUtf8 (_probeTarget_host t)
  , HC.port = 443
  , HC.path = TE.encodeUtf8 (probePath t)
  , HC.queryString = "?service=git-upload-pack"
  , HC.requestHeaders =
      [ (hAuthorization, authorization)
      , (hUserAgent, "seal-harness")
      ]
  , HC.redirectCount = 0
  , HC.responseTimeout = responseTimeoutMicro probeTimeoutMicros
  }

----------------------------------------------------------------------------
-- Classifying the answer
----------------------------------------------------------------------------

-- | What came back: the status, the headers and at most 'probeReadLimit'
-- bytes of the body.
data ProbeReply = ProbeReply
  { _probeReply_status :: !Int
  , _probeReply_headers :: !ResponseHeaders
  , _probeReply_body :: !ByteString
  }

-- | Pure: can the token read the repository, judged by the answer alone?
-- Only a 200 whose content type is the git upload-pack advertisement and
-- whose body starts with the service pkt-line can read.
classifyProbe :: ProbeReply -> Either AccessCause ()
classifyProbe r
  | s == 200 = if gitAdvertisement then Right () else Left AccessUnexpected
  | s >= 300 && s < 400 = Left AccessMoved
  | s == 401 = Left AccessTokenRejected
  | s == 403 && has "X-GitHub-SSO" = Left AccessSsoRequired
  | s == 403 && header "X-RateLimit-Remaining" == Just "0" = Left AccessRateLimited
  | s == 403 = Left AccessForbidden
  | s == 404 = Left AccessNotFound
  | s == 429 = Left AccessRateLimited
  | s >= 500 && s < 600 = Left AccessHostError
  | otherwise = Left AccessUnexpected
  where
    s = _probeReply_status r
    header n = lookup n (_probeReply_headers r)
    has n = isJust (header n)
    gitAdvertisement =
      maybe False ("application/x-git-upload-pack-advertisement" `BS.isPrefixOf`) (header hContentType)
        && "001e# service=git-upload-pack\n" `BS.isPrefixOf` _probeReply_body r

-- | Classify a failed request by its constructor only. The exception (and
-- the 'Request' it carries) is never shown.
classifyHttpException :: HttpException -> AccessCause
classifyHttpException = \case
  InvalidUrlException _ _ -> AccessUnsupported
  HttpExceptionRequest _ content -> case content of
    ResponseTimeout -> AccessTimedOut
    ConnectionTimeout -> AccessTimedOut
    ConnectionFailure _ -> AccessUnreachable
    InternalException _ -> AccessUnreachable
    ProxyConnectException {} -> AccessUnreachable
    NoResponseDataReceived -> AccessUnreachable
    ConnectionClosed -> AccessUnreachable
    TlsNotSupported -> AccessUnreachable
    _ -> AccessUnexpected

----------------------------------------------------------------------------
-- Running a check
----------------------------------------------------------------------------

-- | The check's outside world, injected so tests never touch the network.
data AccessCheckDeps = AccessCheckDeps
  { _accessCheck_send :: Int -> Request -> IO (Either HttpException ProbeReply)
    -- ^ Send the probe, reading at most the given number of body bytes.
    -- Production: 'httpProbeSend' on the provider TLS manager, never the
    -- gateway's manager (it adds Seal's service token).
  , _accessCheck_vault :: IO (Maybe VaultHandle)
    -- ^ The open vault, or 'Nothing' when it is locked.
  , _accessCheck_lsRemote :: SourceRepo -> IO (Either CloneError Text)
    -- ^ Deploy keys: the existing @git ls-remote@ path.
  , _accessCheck_clockMs :: IO Word64
    -- ^ A monotonic clock in milliseconds.
  , _accessCheck_timeoutMicros :: Int
    -- ^ The most a whole probe (or ls-remote) may take.
  }

-- | Check whether Seal can read the repository with its stored sign-in.
-- 'Left' when nothing could be checked (the vault is not open).
checkRepoAccess :: AccessCheckDeps -> SourceRepo -> IO (Either VaultError AccessResult)
checkRepoAccess deps repo = case srCredential repo of
  CredDeployKey _ -> checkDeployKey deps repo
  _ -> checkToken deps repo

checkToken :: AccessCheckDeps -> SourceRepo -> IO (Either VaultError AccessResult)
checkToken deps repo =
  fmap (either AccessFailed (\(ms, ()) -> AccessOk AccessOverHttps ms))
    <$> probeWithToken deps probeReadLimit repo (\_ r -> classifyProbe r)

-- | Send the probe with the repository's token, reading at most @limit@
-- bytes of the answer, and judge the answer with @judge@ while the token is
-- still in scope (it gets the token's forms, to keep them out of what it
-- returns). The token never leaves this function. 'Left' when nothing
-- could be sent (the vault is not open).
probeWithToken
  :: AccessCheckDeps -> Int -> SourceRepo
  -> ([ByteString] -> ProbeReply -> Either AccessCause a)
  -> IO (Either VaultError (Either AccessCause (Word64, a)))
probeWithToken deps limit repo judge = case mkProbeTarget repo of
  Left cause -> pure (Right (Left cause))
  Right target -> _accessCheck_vault deps >>= \case
    Nothing -> pure (Left VaultLocked)
    Just vault -> vhGet vault (cVaultKey (srCredential repo)) >>= \case
      Left (VaultKeyNotFound _) -> pure (Right (Left AccessSecretMissing))
      Left VaultNotFound -> pure (Left VaultLocked)
      Left e -> pure (Left e)
      Right token -> do
        let authorization = patAuthorization repo token
            secrets = filter (not . BS.null)
              [token, fromMaybe authorization (BS.stripPrefix "Basic " authorization)]
            req = probeRequest target authorization
        started <- _accessCheck_clockMs deps
        outcome <- timeout (_accessCheck_timeoutMicros deps) $
          trySync (_accessCheck_send deps limit req) >>= \case
            Left _ -> pure (Left AccessUnreachable)
            Right (Left e) -> pure (Left (classifyHttpException e))
            Right (Right r) -> pure (judge secrets r)
        ended <- _accessCheck_clockMs deps
        pure $ Right $ case outcome of
          Nothing -> Left AccessTimedOut
          Just (Left cause) -> Left cause
          Just (Right a) -> Right (ended - started, a)

checkDeployKey :: AccessCheckDeps -> SourceRepo -> IO (Either VaultError AccessResult)
checkDeployKey deps repo = do
  -- A locked vault must come back as such, not as a failed check, so the
  -- ls-remote result is looked at before timing it into a result.
  started <- _accessCheck_clockMs deps
  outcome <- timeout (_accessCheck_timeoutMicros deps) (trySync (_accessCheck_lsRemote deps repo))
  ended <- _accessCheck_clockMs deps
  let failed = pure . Right . AccessFailed
  case outcome of
    Nothing -> failed AccessTimedOut
    Just (Left _) -> failed AccessKeyNotAccepted
    Just (Right (Right _)) -> pure (Right (AccessOk AccessOverSsh (ended - started)))
    Just (Right (Left ce)) -> case ce of
      CloneVaultError VaultLocked -> pure (Left VaultLocked)
      CloneVaultError VaultNotFound -> pure (Left VaultLocked)
      CloneVaultError (VaultKeyNotFound _) -> failed AccessSecretMissing
      CloneVaultError e -> pure (Left e)
      CloneNoCredentialForUrl _ -> failed AccessUnsupported
      CloneUnsupportedVcs _ -> failed AccessUnsupported
      CloneHostNotSupported _ -> failed AccessUnsupported
      CloneTimedOut -> failed AccessTimedOut
      CloneAgentError _ -> failed AccessKeyNotAccepted
      CloneGitFailed _ -> failed AccessKeyNotAccepted

-- | Catch synchronous exceptions only, so the timeout's own exception still
-- reaches 'timeout'. The caught exception is dropped unseen.
trySync :: IO a -> IO (Either SomeException a)
trySync act = try act >>= \case
  Left e | Just (_ :: SomeAsyncException) <- fromException e -> throwIO e
  other -> pure other

-- | Send the probe on the given manager, reading at most @limit@ bytes of
-- the body. Pass the provider TLS manager.
httpProbeSend :: Manager -> Int -> Request -> IO (Either HttpException ProbeReply)
httpProbeSend mgr limit req = try $ withResponse req mgr $ \resp -> do
  body <- brReadSome (responseBody resp) limit
  pure ProbeReply
    { _probeReply_status = statusCode (responseStatus resp)
    , _probeReply_headers = responseHeaders resp
    , _probeReply_body = BL.toStrict body
    }

----------------------------------------------------------------------------
-- Listing branches
----------------------------------------------------------------------------

-- | How much of the advertisement is read when listing branches: 128 KiB.
-- A branch line is about 60 bytes plus the name, and git sorts
-- @refs\/heads\/*@ before @refs\/pull\/*@ and @refs\/tags\/*@, so this
-- holds 'maxBranches' branches with names averaging well over 100
-- characters. A repository with many pull requests or tags advertises
-- megabytes after its branches; those are never read.
branchesReadLimit :: Int
branchesReadLimit = 131072

-- | The branches of a repository, or why Seal could not list them.
data BranchesResult
  = BranchesOk !RefAdvert
  | BranchesFailed !AccessCause
  deriving stock (Eq, Show)

-- | @{ok:true, branches, default, truncated}@ or @{ok:false, cause, error}@
-- with the access check's cause codes.
branchesResultJson :: BranchesResult -> Value
branchesResultJson = \case
  BranchesOk a -> object
    [ "ok" .= True
    , "branches" .= map branchNameText (_refAdvert_branches a)
    , "default" .= fmap branchNameText (_refAdvert_default a)
    , "truncated" .= _refAdvert_truncated a
    ]
  BranchesFailed cause -> accessResultJson (AccessFailed cause)

-- | One structured log line: the repository id and the count or the cause.
-- No address, header, answer text or branch name.
branchesLogLine :: SourceRepo -> BranchesResult -> Text
branchesLogLine r = \case
  BranchesOk a -> "repo-branches id=" <> repoIdText (srId r) <> " count=" <> T.pack (show (length (_refAdvert_branches a)))
  BranchesFailed cause -> "repo-branches id=" <> repoIdText (srId r) <> " cause=" <> accessCauseWire cause

-- | The branches of a token or bot-account repository, from the same probe
-- the access check sends, reading up to 'branchesReadLimit'. A deploy-key
-- repository has no list ('AccessUnsupported'): its only way in is
-- @git ls-remote@ over SSH, which Seal does not widen to this. A branch
-- whose name holds the token is left out. 'Left' when nothing could be
-- sent (the vault is not open).
listRepoBranches :: AccessCheckDeps -> SourceRepo -> IO (Either VaultError BranchesResult)
listRepoBranches deps repo = case srCredential repo of
  CredDeployKey _ -> pure (Right (BranchesFailed AccessUnsupported))
  _ -> fmap (either BranchesFailed (BranchesOk . snd))
         <$> probeWithToken deps branchesReadLimit repo judge
  where
    judge secrets r = do
      classifyProbe r
      a <- maybe (Left AccessUnexpected) Right (parseAdvertisement maxBranches (_probeReply_body r))
      let clean b = not (any (`BS.isInfixOf` TE.encodeUtf8 (branchNameText b)) secrets)
      pure a
        { _refAdvert_branches = filter clean (_refAdvert_branches a)
        , _refAdvert_default = mfilter clean (_refAdvert_default a)
        }

----------------------------------------------------------------------------
-- Single flight
----------------------------------------------------------------------------

-- | At most one check per key at a time: a call made while one runs waits
-- for that one and gets its result, so a double click sends one request.
newtype SingleFlight k v = SingleFlight (MVar (Map k (MVar (Either SomeException v))))

newSingleFlight :: IO (SingleFlight k v)
newSingleFlight = SingleFlight <$> newMVar Map.empty

singleFlight :: Ord k => SingleFlight k v -> k -> IO v -> IO v
singleFlight (SingleFlight running) k act = mask $ \restore -> do
  (mine, slot) <- modifyMVar running $ \m -> case Map.lookup k m of
    Just slot -> pure (m, (False, slot))
    Nothing -> do
      slot <- newEmptyMVar
      pure (Map.insert k slot m, (True, slot))
  result <- if mine
    then do
      r <- try (restore act)
      modifyMVar_ running (pure . Map.delete k)
      putMVar slot r
      pure r
    else restore (readMVar slot)
  either throwIO pure result
