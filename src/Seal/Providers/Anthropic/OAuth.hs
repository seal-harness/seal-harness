{-# LANGUAGE OverloadedStrings #-}
-- | Anthropic OAuth (PKCE, S256) for the Claude subscription flow. Pure PKCE
-- math + authorize-URL construction + pasted-code parsing here; the HTTP code
-- exchange, refresh, and the vault-blob codec are added alongside. This module
-- is imported by 'Seal.Providers.Anthropic'; it must not depend on it.
module Seal.Providers.Anthropic.OAuth
  ( Pkce (..)
  , OAuthTokens (..)
  , oauthClientId
  , oauthAuthorizeUrl
  , oauthTokenUrl
  , oauthRedirectUri
  , oauthScope
  , anthropicVersion
  , anthropicBeta
  , codeChallenge
  , buildAuthorizeUrl
  , parsePastedCode
  , newPkce
  , parseTokenResponse
  , serializeTokens
  , deserializeTokens
  , authorizationCodeBody
  , refreshTokenBody
  , exchangeCode
  , refreshTokens
  ) where

import Control.Exception (SomeException, try)
import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson (Value, eitherDecodeStrict', object, withObject, (.:), (.=))
import Data.Aeson qualified as A
import Data.Aeson.Types (parseEither)
import Data.ByteArray.Encoding (Base (Base16, Base64URLUnpadded), convertFromBase, convertToBase)
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error qualified as TEE
import Data.Time.Clock (UTCTime, addUTCTime, getCurrentTime)
import Data.Time.Clock.POSIX (posixSecondsToUTCTime, utcTimeToPOSIXSeconds)
import Network.HTTP.Client
  ( Manager, RequestBody (RequestBodyLBS), Response, httpLbs, parseRequest
  , requestBody, requestHeaders, responseBody, responseStatus )
import Network.HTTP.Types (statusCode)
import Network.HTTP.Types.URI (renderSimpleQuery)

import Seal.Security.Crypto (getRandomBytes)
import Seal.Security.Secrets
  (BearerToken, RefreshToken, mkBearerToken, mkRefreshToken, withBearerToken, withRefreshToken)

data Pkce = Pkce
  { pkceVerifier :: Text
  , pkceChallenge :: Text
  } deriving stock (Eq, Show)

data OAuthTokens = OAuthTokens
  { otAccess :: BearerToken
  , otRefresh :: RefreshToken
  , otExpiresAt :: UTCTime
  }

oauthClientId :: Text
oauthClientId = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"

oauthAuthorizeUrl :: Text
oauthAuthorizeUrl = "https://claude.ai/oauth/authorize"

oauthTokenUrl :: Text
oauthTokenUrl = "https://console.anthropic.com/v1/oauth/token"

oauthRedirectUri :: Text
oauthRedirectUri = "https://console.anthropic.com/oauth/code/callback"

oauthScope :: Text
oauthScope = "org:create_api_key user:profile user:inference"

anthropicVersion :: Text
anthropicVersion = "2023-06-01"

anthropicBeta :: Text
anthropicBeta = "oauth-2025-04-20"

codeChallenge :: ByteString -> Text
codeChallenge bs =
  TE.decodeUtf8 (convertToBase Base64URLUnpadded (sha256Raw bs))
  where
    sha256Raw :: ByteString -> ByteString
    sha256Raw b =
      let hexBs = TE.encodeUtf8 $ T.pack $ show (hash b :: Digest SHA256)
      in case convertFromBase Base16 hexBs :: Either String ByteString of
           Right raw -> raw
           Left e -> error ("sha256Raw: impossible hex decode: " <> e)

buildAuthorizeUrl :: Pkce -> Text
buildAuthorizeUrl pkce =
  oauthAuthorizeUrl <> TE.decodeUtf8 (renderSimpleQuery True params)
  where
    params =
      [ ("response_type",        "code")
      , ("client_id",            TE.encodeUtf8 oauthClientId)
      , ("redirect_uri",         TE.encodeUtf8 oauthRedirectUri)
      , ("scope",                TE.encodeUtf8 oauthScope)
      , ("state",                TE.encodeUtf8 (pkceVerifier pkce))
      , ("code_challenge",       TE.encodeUtf8 (pkceChallenge pkce))
      , ("code_challenge_method","S256")
      ]

parsePastedCode :: Text -> (Text, Text)
parsePastedCode t =
  let (code, rest) = T.breakOn "#" t
  in (code, T.drop 1 rest)

newPkce :: IO Pkce
newPkce = do
  raw <- getRandomBytes 32
  let verifier = TE.decodeUtf8 (convertToBase Base64URLUnpadded raw)
  pure (Pkce verifier (codeChallenge (TE.encodeUtf8 verifier)))

parseTokenResponse :: UTCTime -> Value -> Either Text OAuthTokens
parseTokenResponse now = mapLeft T.pack . parseEither parse
  where
    mapLeft f = either (Left . f) Right
    parse = withObject "token response" $ \o -> do
      acc     <- o .: "access_token"
      ref     <- o .: "refresh_token"
      expires <- o .: "expires_in"
      pure OAuthTokens
        { otAccess    = mkBearerToken (TE.encodeUtf8 acc)
        , otRefresh   = mkRefreshToken (TE.encodeUtf8 ref)
        , otExpiresAt = addUTCTime (fromIntegral (expires :: Int)) now
        }

serializeTokens :: OAuthTokens -> ByteString
serializeTokens ts =
  withBearerToken (otAccess ts) $ \acc ->
    withRefreshToken (otRefresh ts) $ \ref ->
      BL.toStrict $ A.encode $ object
        [ "access_token"  .= TE.decodeUtf8 acc
        , "refresh_token" .= TE.decodeUtf8 ref
        , "expires_at"    .= (round (utcTimeToPOSIXSeconds (otExpiresAt ts)) :: Int)
        ]

deserializeTokens :: ByteString -> Either Text OAuthTokens
deserializeTokens bs =
  case eitherDecodeStrict' bs of
    Left e  -> Left (T.pack e)
    Right v -> mapLeft T.pack (parseEither parse v)
  where
    mapLeft f = either (Left . f) Right
    parse = withObject "oauth tokens blob" $ \o -> do
      acc  <- o .: "access_token"
      ref  <- o .: "refresh_token"
      exp' <- o .: "expires_at"
      pure OAuthTokens
        { otAccess    = mkBearerToken (TE.encodeUtf8 acc)
        , otRefresh   = mkRefreshToken (TE.encodeUtf8 ref)
        , otExpiresAt = posixSecondsToUTCTime (fromIntegral (exp' :: Int))
        }

authorizationCodeBody :: Pkce -> Text -> Text -> Value
authorizationCodeBody pkce code state = object
  [ "grant_type"    .= ("authorization_code" :: Text)
  , "client_id"     .= oauthClientId
  , "code"          .= code
  , "state"         .= state
  , "redirect_uri"  .= oauthRedirectUri
  , "code_verifier" .= pkceVerifier pkce
  ]

refreshTokenBody :: OAuthTokens -> Value
refreshTokenBody ts =
  withRefreshToken (otRefresh ts) $ \ref -> object
    [ "grant_type"    .= ("refresh_token" :: Text)
    , "client_id"     .= oauthClientId
    , "refresh_token" .= TE.decodeUtf8 ref
    ]

postToken :: Manager -> UTCTime -> Value -> IO (Either Text OAuthTokens)
postToken mgr now body = do
  initReq <- parseRequest ("POST " <> T.unpack oauthTokenUrl)
  let req = initReq
        { requestBody    = RequestBodyLBS (A.encode body)
        , requestHeaders =
            [ ("content-type",      "application/json")
            , ("anthropic-version", TE.encodeUtf8 anthropicVersion)
            , ("anthropic-beta",    TE.encodeUtf8 anthropicBeta)
            ]
        }
  result <- try (httpLbs req mgr) :: IO (Either SomeException (Response BL.ByteString))
  pure $ case result of
    Left _     -> Left "OAuth token request failed (connection or transport error)"
    Right resp ->
      let code = statusCode (responseStatus resp)
      in if code >= 200 && code <= 299
         then case A.eitherDecode (responseBody resp) of
                Left e  -> Left (T.pack e)
                Right v -> parseTokenResponse now v
         else Left $ "OAuth token endpoint returned HTTP " <> T.pack (show code)
                <> ": " <> lazyBodyText resp
  where
    lazyBodyText =
      TE.decodeUtf8With TEE.lenientDecode . BL.toStrict . responseBody

exchangeCode :: Manager -> Pkce -> Text -> Text -> IO (Either Text OAuthTokens)
exchangeCode mgr pkce code state = do
  now <- getCurrentTime
  postToken mgr now (authorizationCodeBody pkce code state)

refreshTokens :: Manager -> OAuthTokens -> IO (Either Text OAuthTokens)
refreshTokens mgr ts = do
  now <- getCurrentTime
  postToken mgr now (refreshTokenBody ts)
