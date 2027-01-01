{-# LANGUAGE OverloadedStrings #-}
module Seal.SourceControl.AccessCheck
  (
    AccessCause (..)
  , accessCauseWire
  , accessHeadline
  , AccessHow (..)
  , accessHowWire
  , AccessResult (..)
  , accessResultJson
  , accessLogLine
  , ProbeTarget
  , mkProbeTarget
  , probeUrl
  , probeRequest
  , probeTimeoutMicros
  , probeReadLimit
  , ProbeReply (..)
  , classifyProbe
  , classifyHttpException
  , AccessCheckDeps (..)
  , checkRepoAccess
  , httpProbeSend
  , BranchesResult (..)
  , branchesResultJson
  , branchesLogLine
  , branchesReadLimit
  , listRepoBranches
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

data AccessCause
  = AccessTokenRejected
  | AccessNotFound
  | AccessForbidden
  | AccessSsoRequired
  | AccessRateLimited
  | AccessMoved
  | AccessHostError
  | AccessUnexpected
  | AccessUnreachable
  | AccessTimedOut
  | AccessSecretMissing
  | AccessKeyNotAccepted
  | AccessUnsupported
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

data AccessHow = AccessOverHttps | AccessOverSsh
  deriving stock (Eq, Show)

accessHowWire :: AccessHow -> Text
accessHowWire = \case
  AccessOverHttps -> "https"
  AccessOverSsh -> "ssh"

data AccessResult
  = AccessOk !AccessHow !Word64
  | AccessFailed !AccessCause
  deriving stock (Eq, Show)

accessResultJson :: AccessResult -> Value
accessResultJson = \case
  AccessOk how ms -> object
    [ "ok" .= True, "how" .= accessHowWire how, "latencyMs" .= ms ]
  AccessFailed cause -> object
    [ "ok" .= False, "cause" .= accessCauseWire cause, "error" .= accessHeadline cause ]

accessLogLine :: SourceRepo -> AccessResult -> Text
accessLogLine r = \case
  AccessOk how ms -> "repo-check id=" <> repoIdText (srId r) <> " ok how=" <> accessHowWire how <> " ms=" <> T.pack (show ms)
  AccessFailed cause -> "repo-check id=" <> repoIdText (srId r) <> " cause=" <> accessCauseWire cause

data ProbeTarget = ProbeTarget
  { _probeTarget_host :: !Text
  , _probeTarget_owner :: !Text
  , _probeTarget_name :: !Text
  }
  deriving stock (Eq)

instance Show ProbeTarget where
  show = T.unpack . probeUrl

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

probeUrl :: ProbeTarget -> Text
probeUrl t = "https://" <> _probeTarget_host t <> probePath t <> "?service=git-upload-pack"

probePath :: ProbeTarget -> Text
probePath t = "/" <> _probeTarget_owner t <> "/" <> _probeTarget_name t <> ".git/info/refs"

probeTimeoutMicros :: Int
probeTimeoutMicros = 10000000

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

data ProbeReply = ProbeReply
  { _probeReply_status :: !Int
  , _probeReply_headers :: !ResponseHeaders
  , _probeReply_body :: !ByteString
  }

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

data AccessCheckDeps = AccessCheckDeps
  { _accessCheck_send :: Int -> Request -> IO (Either HttpException ProbeReply)
  , _accessCheck_vault :: IO (Maybe VaultHandle)
  , _accessCheck_lsRemote :: SourceRepo -> IO (Either CloneError Text)
  , _accessCheck_clockMs :: IO Word64
  , _accessCheck_timeoutMicros :: Int
  }

checkRepoAccess :: AccessCheckDeps -> SourceRepo -> IO (Either VaultError AccessResult)
checkRepoAccess deps repo = case srCredential repo of
  CredDeployKey _ -> checkDeployKey deps repo
  _ -> checkToken deps repo

checkToken :: AccessCheckDeps -> SourceRepo -> IO (Either VaultError AccessResult)
checkToken deps repo =
  fmap (either AccessFailed (\(ms, ()) -> AccessOk AccessOverHttps ms))
    <$> probeWithToken deps probeReadLimit repo (\_ r -> classifyProbe r)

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

trySync :: IO a -> IO (Either SomeException a)
trySync act = try act >>= \case
  Left e | Just (_ :: SomeAsyncException) <- fromException e -> throwIO e
  other -> pure other

httpProbeSend :: Manager -> Int -> Request -> IO (Either HttpException ProbeReply)
httpProbeSend mgr limit req = try $ withResponse req mgr $ \resp -> do
  body <- brReadSome (responseBody resp) limit
  pure ProbeReply
    { _probeReply_status = statusCode (responseStatus resp)
    , _probeReply_headers = responseHeaders resp
    , _probeReply_body = BL.toStrict body
    }

branchesReadLimit :: Int
branchesReadLimit = 131072

data BranchesResult
  = BranchesOk !RefAdvert
  | BranchesFailed !AccessCause
  deriving stock (Eq, Show)

branchesResultJson :: BranchesResult -> Value
branchesResultJson = \case
  BranchesOk a -> object
    [ "ok" .= True
    , "branches" .= map branchNameText (_refAdvert_branches a)
    , "default" .= fmap branchNameText (_refAdvert_default a)
    , "truncated" .= _refAdvert_truncated a
    ]
  BranchesFailed cause -> accessResultJson (AccessFailed cause)

branchesLogLine :: SourceRepo -> BranchesResult -> Text
branchesLogLine r = \case
  BranchesOk a -> "repo-branches id=" <> repoIdText (srId r) <> " count=" <> T.pack (show (length (_refAdvert_branches a)))
  BranchesFailed cause -> "repo-branches id=" <> repoIdText (srId r) <> " cause=" <> accessCauseWire cause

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
