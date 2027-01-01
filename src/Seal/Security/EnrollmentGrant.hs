{-# LANGUAGE OverloadedStrings #-}
module Seal.Security.EnrollmentGrant
  ( GrantSource (..)
  , grantSourceText
  , parseGrantSource
  , GrantPhase (..)
  , GrantId (..)
  , ChallengeId (..)
  , Grant (..)
  , EnrollmentAuthority
  , GrantDenied (..)
  , GrantContext (..)
  , enrollmentAuthority
  , findAuthority
  , grantToJson
  , grantFromJson
  , grantBody
  , MintedGrant (..)
  , enrollGrant
  , cancelGrant
  , parseTtl
  , defaultTtlFor
  , GrantClaim (..)
  , claimExclusively
  , claimLiveAt
  , effectiveDeadline
  , grantRedeems
  , loadClaimFile
  , releaseClaim
  , bindClaimSuperseding
  , grantLiveAt
  , loadGrantFile
  , saveGrantFile
  , deleteGrantFile
  , tokenDigest
  ) where

import Data.Aeson (Value, eitherDecode, encode, object, withObject, (.:), (.:?), (.=))
import Data.Aeson.Types (Parser, parseMaybe)
import Data.ByteString (ByteString)
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Char (isDigit)
import Data.Time (NominalDiffTime, UTCTime, addUTCTime, diffUTCTime, getCurrentTime)
import Data.Time.Format (defaultTimeLocale, formatTime, parseTimeM)
import Control.Exception (IOException, try)
import Control.Monad (forM_, when)
import System.Directory
  ( createDirectoryIfMissing, doesDirectoryExist, doesFileExist, listDirectory
  , removeFile, renameFile )
import System.FilePath ((</>), takeBaseName, takeDirectory)
import System.IO (hClose, openBinaryTempFile)
import System.Posix.Files (setFileMode)
import System.Posix.IO
  ( OpenFileFlags (creat, exclusive), OpenMode (WriteOnly), defaultFileFlags
  , fdToHandle, openFd )

import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as LBS
import Data.ByteString.Base64.URL qualified as B64Url

import Seal.Security.Crypto (constantTimeEq, generateToken, sha256Hash)
import Seal.Config.Paths
  ( SealPaths (..), enrollmentGrantPath, enrollmentTokenPath )
import Seal.Security.AccessControl (CredentialAvailability (..))
import Seal.Security.WebAuthn.Types (AccessMode (..))

data GrantSource
  = CliToken
  | CliWindow
  | Assertion
  | UiToken
  deriving stock (Eq, Show)

grantSourceText :: GrantSource -> Text
grantSourceText source = case source of
  CliToken  -> "cli_token"
  CliWindow -> "cli_window"
  Assertion -> "assertion"
  UiToken   -> "ui_token"

parseGrantSource :: Text -> Maybe GrantSource
parseGrantSource raw = case raw of
  "cli_token"  -> Just CliToken
  "cli_window" -> Just CliWindow
  "assertion"  -> Just Assertion
  "ui_token"   -> Just UiToken
  _            -> Nothing

data GrantPhase
  = GrantMinted
  | GrantBound !ChallengeId
  deriving stock (Eq, Show)

newtype GrantId = GrantId Text
  deriving stock (Eq, Show)

newtype ChallengeId = ChallengeId Text
  deriving stock (Eq, Show)

data Grant = Grant
  { grId        :: !GrantId
  , grExpiresAt :: !UTCTime
  , grSource    :: !GrantSource
  , grPhase     :: !GrantPhase
  , grTokenSha  :: !(Maybe ByteString)
  } deriving stock (Eq, Show)

data GrantClaim = GrantClaim
  { clGrantId     :: !GrantId
  , clChallengeId :: !ChallengeId
  , clDeadline    :: !UTCTime
  } deriving stock (Eq, Show)

type EnrollmentAuthority = GrantSource

data GrantDenied
  = GrantRequired
  | StepUpRequired
  | GrantInvalid
  deriving stock (Eq, Show)

findAuthority
  :: Maybe Text
  -> Maybe Grant
  -> Maybe Grant
  -> Bool
  -> Either GrantDenied Grant
findAuthority presented fileGrant sessionGrant sessionMatches =
  case presented of
    Just raw ->
      case matchesToken raw fileGrant of
        Just grant -> Right grant
        -- The same token is tried against the session grant, and only when the
        -- requesting session is the one it was minted for. A token that matches
        -- neither is GrantInvalid: it must not inherit the session grant, which
        -- would make a wrong token as good as an absent one.
        Nothing -> case matchesToken raw (if sessionMatches then sessionGrant else Nothing) of
          Just grant -> Right grant
          Nothing    -> Left GrantInvalid
    Nothing -> case fileGrant of
      Just grant@Grant { grSource = CliWindow } -> Right grant
      _ -> Left (if sessionMatches && isJust sessionGrant
                   then StepUpRequired
                   else GrantRequired)
  where
    matchesToken raw mGrant = mGrant >>= \grant ->
      case grTokenSha grant of
        Just digest | not (BS.null digest)
                    , constantTimeEq digest (tokenDigest raw) -> Just grant
        _ -> Nothing

tokenDigest :: Text -> ByteString
tokenDigest = sha256Hash . TE.encodeUtf8

grantToJson :: Grant -> Value
grantToJson grant = object
  [ "grant_id" .= grantIdText (grId grant)
  , "minted_via" .= grantSourceText (grSource grant)
  , "expires_at" .= isoTime (grExpiresAt grant)
  , "bound_challenge" .= boundChallenge
  , "token_sha256" .= fmap base64Text (grTokenSha grant)
  ]
  where
    boundChallenge = case grPhase grant of
      GrantBound cid -> Just (challengeIdText cid)
      GrantMinted    -> Nothing

grantFromJson :: Value -> Maybe Grant
grantFromJson = parseMaybe parseGrant

parseGrant :: Value -> Parser Grant
parseGrant = withObject "Grant" $ \o -> do
  ident@(GrantId rawId) <- GrantId <$> o .: "grant_id"
  when (any (`elem` ("/\\" :: String)) (T.unpack rawId)
          || ".." `T.isInfixOf` rawId)
    (fail "grant_id must not contain a path separator")
  source <- o .: "minted_via" >>= requireSource
  expires <- o .: "expires_at" >>= requireTime
  phase <- maybe GrantMinted (GrantBound . ChallengeId) <$> o .:? "bound_challenge"
  digest <- (o .:? "token_sha256") >>= traverse requireDigest
  case (source, digest) of
    (CliWindow, _)     -> pure (Grant ident expires source phase Nothing)
    (_, Just d)        -> pure (Grant ident expires source phase (Just d))
    (_, Nothing)       -> fail "a token-backed grant must carry token_sha256"
  where
    requireSource raw = case parseGrantSource raw of
      Just source -> pure source
      Nothing     -> fail ("unknown minted_via: " <> T.unpack raw)
    requireTime raw = case parseIsoTimeMaybe raw of
      Just t  -> pure t
      Nothing -> fail ("unparseable expires_at: " <> T.unpack raw)
    requireDigest raw = case B64Url.decodeUnpadded (TE.encodeUtf8 raw) of
      Left e   -> fail ("token_sha256 is not base64url: " <> e)
      Right bs -> pure bs

grantBody :: Grant -> LBS.ByteString
grantBody = encode . grantToJson

grantIdText :: GrantId -> Text
grantIdText (GrantId raw) = raw

challengeIdText :: ChallengeId -> Text
challengeIdText (ChallengeId raw) = raw

base64Text :: ByteString -> Text
base64Text = TE.decodeUtf8 . B64Url.encodeUnpadded

isoTime :: UTCTime -> Text
isoTime = T.pack . formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%SZ"

parseIsoTimeMaybe :: Text -> Maybe UTCTime
parseIsoTimeMaybe raw =
  parseTimeM True defaultTimeLocale "%Y-%m-%dT%H:%M:%SZ" (T.unpack raw)

data GrantContext = GrantContext
  { gcMode         :: !AccessMode
  , gcAvailability :: !CredentialAvailability
  , gcAuthorized   :: !(Maybe EnrollmentAuthority)
  , gcHasSession   :: !Bool
  } deriving stock (Eq, Show)

enrollmentAuthority :: GrantContext -> Either GrantDenied EnrollmentAuthority
enrollmentAuthority ctx
  | gcAvailability ctx == NoCredentials = case gcAuthorized ctx of
      Just CliToken  -> Right CliToken
      Just CliWindow -> Right CliWindow
      _              -> Left GrantRequired
  | otherwise = case (gcMode ctx, gcAuthorized ctx) of
      (AccessOpen, Just CliToken) -> Right CliToken
      (AccessOpen, Just UiToken)  -> Right UiToken
      (AccessOpen, _)             -> Left GrantRequired
      (AccessPasskey, Just CliToken) -> Right CliToken
      (AccessPasskey, Just UiToken) -> Right UiToken
      (AccessPasskey, _) | gcAvailability ctx == UnusableOnly -> Left GrantRequired
      (AccessPasskey, Just Assertion) -> Right Assertion
      (AccessPasskey, Nothing)
        | gcHasSession ctx -> Left StepUpRequired
        | otherwise        -> Left GrantRequired
      (AccessPasskey, Just _) -> Left GrantRequired
      (AccessUnconfigured, Just CliToken) -> Right CliToken
      (AccessUnconfigured, _)             -> Left GrantRequired

grantLiveAt :: UTCTime -> Grant -> Bool
grantLiveAt now grant = now < grExpiresAt grant

-- | Read the outstanding grant.
--
-- Three states collapse to @Nothing@, deliberately:
--
-- * absent — the normal state;
-- * unparseable — treated as absent /and deleted/, because a file the gateway
--   cannot read must never be more permissive than no file (design §7.3);
-- * expired — treated as absent, but left on disk for the reaper. Reaping on a
--   polled read would turn @GET \/status@ into a writer.
--
-- Never cached: the CLI mints grants while the daemon runs, so a cached copy
-- would be invisible until restart.
loadGrantFile :: FilePath -> IO (Maybe Grant)
loadGrantFile path = do
  exists <- doesFileExist path
  if not exists
    then pure Nothing
    else do
      raw <- LBS.readFile path
      case eitherDecode raw of
        Right value -> case grantFromJson value of
          Just grant -> pure (Just grant)
          Nothing    -> reap path
        Left _ -> reap path
  where
    reap p = removeFile p >> pure Nothing

saveGrantFile :: FilePath -> Grant -> IO (Either Text ())
saveGrantFile path grant = do
  let dir = takeDirectory path
  (tmp, h) <- openBinaryTempFile dir (takeBaseName path <> ".tmp")
  LBS.hPut h (grantBody grant)
  hClose h
  setFileMode tmp 0o600
  renameFile tmp path
  pure (Right ())

deleteGrantFile :: FilePath -> IO ()
deleteGrantFile path = do
  exists <- doesFileExist path
  when exists (removeFile path)

effectiveDeadline :: Grant -> UTCTime -> NominalDiffTime -> UTCTime
effectiveDeadline grant now challengeTtl =
  min (grExpiresAt grant) (addUTCTime challengeTtl now)

claimLiveAt :: UTCTime -> GrantClaim -> Bool
claimLiveAt now claim = now < clDeadline claim

grantRedeems :: ChallengeId -> Grant -> Bool
grantRedeems challenge grant = grPhase grant == GrantBound challenge

claimExclusively :: FilePath -> GrantClaim -> IO Bool
claimExclusively path claim = do
  opened <- try (openFd path WriteOnly defaultFileFlags
                   { creat = Just 0o600, exclusive = True })
  case opened of
    Left (_ :: IOException) -> pure False
    Right fd -> do
      h <- fdToHandle fd
      LBS.hPut h (claimBody claim)
      hClose h
      setFileMode path 0o600
      pure True

-- | Give the claim back, but only if it is still /this/ ceremony's claim.
--
-- Compare-and-delete: a failed verify must not delete a claim that a newer
-- @options@ has already replaced, or the retry would find the grant claimed by
-- nobody and the loser of that race would win the next one.
releaseClaim :: FilePath -> ChallengeId -> IO ()
releaseClaim path challenge = do
  held <- loadClaimFile path
  case held of
    Just claim | clChallengeId claim == challenge -> deleteGrantFile path
    _ -> pure ()

bindClaimSuperseding :: FilePath -> GrantClaim -> IO Bool
bindClaimSuperseding path claim = do
  won <- claimExclusively path claim
  if won
    then pure True
    else do
      deleteGrantFile path
      claimExclusively path claim

loadClaimFile :: FilePath -> IO (Maybe GrantClaim)
loadClaimFile path = do
  exists <- doesFileExist path
  if not exists
    then pure Nothing
    else do
      raw <- LBS.readFile path
      pure (either (const Nothing) claimFromJson (eitherDecode raw))

claimBody :: GrantClaim -> LBS.ByteString
claimBody claim = encode (object
  [ "grant_id" .= grantIdText (clGrantId claim)
  , "challenge_id" .= challengeIdText (clChallengeId claim)
  , "deadline" .= isoTime (clDeadline claim)
  ])

claimFromJson :: Value -> Maybe GrantClaim
claimFromJson = parseMaybe $ withObject "GrantClaim" $ \o -> do
  ident     <- GrantId <$> o .: "grant_id"
  challenge <- ChallengeId <$> o .: "challenge_id"
  deadline  <- o .: "deadline" >>= requireTime
  pure (GrantClaim ident challenge deadline)
  where
    requireTime raw = case parseIsoTimeMaybe raw of
      Just t  -> pure t
      Nothing -> fail ("unparseable deadline: " <> T.unpack raw)

data MintedGrant = MintedGrant
  { mgGrant :: !Grant
  , mgToken :: !(Maybe Text)
  } deriving stock (Eq, Show)

defaultGrantTtl :: GrantSource -> NominalDiffTime
defaultGrantTtl CliWindow = 5 * 60
defaultGrantTtl UiToken   = 5 * 60
defaultGrantTtl _         = 10 * 60

enrollGrant
  :: SealPaths
  -> GrantSource
  -> NominalDiffTime
  -> Bool
  -> IO (Either Text MintedGrant)
enrollGrant paths source ttl force = do
  now <- getCurrentTime
  createDirectoryIfMissing True (spState paths)
  existing <- loadGrantFile (enrollmentGrantPath paths)
  case existing of
    Just grant | grantLiveAt now grant, not force ->
      pure (Left (outstandingRefusal now grant))
    _ -> do
      token <- case source of
        CliWindow -> pure Nothing
        _         -> Just <$> generateToken 32
      ident <- GrantId <$> generateToken 16
      let grant = Grant
            { grId        = ident
            , grExpiresAt = addUTCTime ttl now
            , grSource    = source
            , grPhase     = GrantMinted
            , grTokenSha  = tokenDigest <$> token
            }
      reapClaims paths
      reapTokenFile paths
      saved <- saveGrantFile (enrollmentGrantPath paths) grant
      pure $ case saved of
        Left err  -> Left err
        Right ()  -> Right (MintedGrant grant token)

cancelGrant :: SealPaths -> IO ()
cancelGrant paths = do
  deleteGrantFile (enrollmentGrantPath paths)
  reapClaims paths
  reapTokenFile paths

reapClaims :: SealPaths -> IO ()
reapClaims paths = do
  present <- doesDirectoryExist (spState paths)
  when present $ do
    entries <- listDirectory (spState paths)
    forM_ entries $ \entry -> when (claimPrefix `T.isPrefixOf` T.pack entry) $
      removeFile (spState paths </> entry)
  where
    claimPrefix = "enrollment-grant.claimed-"

reapTokenFile :: SealPaths -> IO ()
reapTokenFile paths = do
  let path = enrollmentTokenPath paths
  exists <- doesFileExist path
  when exists (removeFile path)

grantRemaining :: UTCTime -> Grant -> NominalDiffTime
grantRemaining now grant = diffUTCTime (grExpiresAt grant) now

outstandingRefusal :: UTCTime -> Grant -> Text
outstandingRefusal now grant =
  "an enrollment grant is already outstanding (minted via "
    <> grantSourceText (grSource grant) <> ", "
    <> tshowSeconds (grantRemaining now grant) <> " left).\n"
    <> "  Use the token you were given, or re-run with --force to replace it,\n"
    <> "  or run `seal access-control enroll --cancel` to drop it."

tshowSeconds :: NominalDiffTime -> Text
tshowSeconds delta =
  T.pack (show (max 0 (ceiling (realToFrac delta :: Double) :: Int))) <> "s"

parseTtl :: Text -> Either Text NominalDiffTime
parseTtl raw =
  case T.unsnoc (T.strip raw) of
    Just (digits, unit) | not (T.null digits), T.all isAsciiDigit digits ->
      let multiplier = case unit of
            's' -> 1
            'm' -> 60
            'h' -> 3600
            _   -> 0
      in if multiplier == 0
           then Left (badTtl raw)
           else Right (fromIntegral (max 30 (min 86400 (digitsToSeconds digits * multiplier))))
    _ -> Left (badTtl raw)
  where
    badTtl value =
      "--ttl \"" <> value <> "\" is not a duration.\n"
        <> "  Use a number followed by s, m or h — for example 90s, 10m or 1h."

isAsciiDigit :: Char -> Bool
isAsciiDigit = isDigit

digitsToSeconds :: Text -> Integer
digitsToSeconds = T.foldl' (\acc c -> acc * 10 + toInteger (fromEnum c - fromEnum '0')) 0

defaultTtlFor :: GrantSource -> NominalDiffTime
defaultTtlFor = defaultGrantTtl
