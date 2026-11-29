{-# LANGUAGE OverloadedStrings #-}
-- | The Ollama Cloud catalogue, fetched live from the public API.
--
-- == Why this module exists
--
-- The web wizard used to offer Ollama Cloud as a blank text box, backed by
-- @staticModelsFor OllamaCloudProvider = []@ ('Seal.Gateway.API'). A first-run
-- operator was therefore asked to type an exact model id from memory, and
-- discovered a mistake only on the first chat turn.
--
-- == Why the fetch needs no credential
--
-- Listing is public; only inference is authenticated. Measured 2026-11-29:
--
-- > GET https://ollama.com/api/tags     (no header) -> 200, 25 models
-- > POST https://ollama.com/api/chat    (no header) -> 401 Unauthorized
--
-- So the picker can be populated /before/ the operator saves a key, which is
-- the whole point: they must choose a model in order to complete setup, and
-- asking them to save blind first is the bug being fixed. The request here is
-- therefore deliberately keyless and has no way to read the vault — the same
-- discipline 'Seal.Providers.OllamaReadinessProbe' enforces, for the same
-- reason: a module that cannot reach a secret cannot leak one to a URL.
--
-- == Why the API, and not the library page
--
-- @https:\/\/ollama.com\/library@ lists every downloadable model but is
-- server-rendered HTML with no JSON representation (@Accept: application\/json@
-- still returns @text\/html@), and the published OpenAPI document defines no
-- enumeration endpoint. Cloud, by contrast, /is/ enumerable: @\/api\/tags@
-- returns all 25 cloud models with capabilities and sizes. Cloud models are
-- never downloaded (they run remotely), so the installed-vs-available
-- distinction that forces HTML scraping for local models does not arise here.
--
-- == The filter that matters
--
-- @\/v1\/models@ carries a second @models@ array with per-model metadata; one
-- entry (@clef:27b@) has @supported_in_api: false@ while still appearing in
-- @data@. Offering it would hand the operator a model every chat request
-- rejects. 'catalogueFromTags' removes exactly those, and only when the
-- metadata is present.
module Seal.Providers.OllamaCloudCatalogue
  ( CloudModel (..)
  , CloudCatalogue (..)
  , cloudCatalogueUrl
  , cloudCatalogueTimeoutMicro
  , fetchCloudCatalogue
  , fetchCloudCatalogueFrom
  , parseCloudCatalogue
  , catalogueFromTags
  , cloudContextWindowDefault
  ) where

import Control.Exception (SomeException, try)
import Data.Aeson (Value (..), eitherDecodeStrict', withObject, (.:), (.:?), (.!=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString.Lazy (ByteString)
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (fromMaybe, maybeToList)
import Data.Text (Text)
import Data.Text qualified as T
import Network.HTTP.Client
  ( Manager, Request (..), Response, httpLbs, parseRequest, responseBody
  , responseStatus, responseTimeoutMicro )
import Network.HTTP.Types.Status (statusCode)

-- | One model the cloud API will accept.
--
-- 'cmSize' is the model's weight in bytes /as the API reports it/, and is
-- @Nothing@ when the API omits it. For a cloud model this carries no fit
-- meaning — it runs remotely and is never sized against local RAM — so it is
-- a hint for the UI, never a judgement.
data CloudModel = CloudModel
  { cmName         :: !Text
  , cmSize         :: !(Maybe Integer)
  , cmCapabilities :: ![Text]
  } deriving stock (Eq, Show)

-- | A catalogue plus the one fact the UI must not guess: whether the list is
-- a positive observation or an absence of evidence.
--
-- An unreachable API is /not/ an empty catalogue. 'ccReachable' = 'False'
-- means "we could not ask", and callers must render a failure — never an
-- empty success, which would read as "Ollama Cloud has no models".
data CloudCatalogue = CloudCatalogue
  { ccModels    :: ![CloudModel]
  , ccReachable :: !Bool
  , ccError     :: !(Maybe Text)
  } deriving stock (Eq, Show)

-- | The listing endpoint. A constant so tests and the module docs cannot
-- disagree about the URL.
cloudCatalogueUrl :: Text
cloudCatalogueUrl = "https://ollama.com/api/tags"

-- | The request timeout. Deliberately short: this runs inside a wizard step
-- the operator is waiting on, and a catalogue listing is not worth a stall.
-- The provider's own five-minute completion timeout is orders of magnitude
-- wrong for a listing.
cloudCatalogueTimeoutMicro :: Int
cloudCatalogueTimeoutMicro = 8_000_000

-- | Fetch and parse the catalogue. Never throws: a parse failure, a transport
-- failure, a non-2xx status and a malformed body all become
-- @CloudCatalogue [] False (Just reason)@, so every caller has one shape to
-- handle and no failure escapes as an exception into a request handler.
fetchCloudCatalogue :: Manager -> IO CloudCatalogue
fetchCloudCatalogue = fetchCloudCatalogueFrom cloudCatalogueUrl

-- | 'fetchCloudCatalogue' against an arbitrary base, for the test that has to
-- observe the transport failure paths (a 5xx, a malformed body, a closed port)
-- without depending on the real ollama.com. Production always passes
-- 'cloudCatalogueUrl'.
fetchCloudCatalogueFrom :: Text -> Manager -> IO CloudCatalogue
fetchCloudCatalogueFrom url mgr = do
  case parseRequest (T.unpack ("GET " <> url)) of
    Left err -> pure (unreachable ("could not build the catalogue request: " <> T.pack (show err)))
    Right req -> do
      result <- try (httpLbs req { responseTimeout = responseTimeoutMicro cloudCatalogueTimeoutMicro } mgr)
        :: IO (Either SomeException (Response ByteString))
      pure $ case result of
        Left _ -> unreachable "could not reach Ollama Cloud (network or transport failure)"
        Right resp ->
          let code = statusCode (responseStatus resp)
          in if code < 200 || code > 299
               then unreachable ("Ollama Cloud returned HTTP " <> T.pack (show code))
               else case parseCloudCatalogue (responseBody resp) of
                 Left err     -> unreachable ("Ollama Cloud sent an unexpected response: " <> err)
                 Right models -> CloudCatalogue models True Nothing
  where
    unreachable msg = CloudCatalogue [] False (Just msg)

-- | Decode @{"models":[{"name":…,"size":…,"capabilities":[…]}]}@.
--
-- Pure, so the wire shape is testable without a listener. Two deliberate
-- choices:
--
-- * an absent @models@ key is an /empty/ list, because a reachable endpoint
--   that lists nothing is a real (if odd) answer, distinct from unreachable;
-- * an entry without a @name@ makes the whole body malformed. A catalogue we
--   cannot fully trust is worse than an error, because the picker would offer
--   a model the operator cannot select.
parseCloudCatalogue :: ByteString -> Either Text [CloudModel]
parseCloudCatalogue raw = do
  value <- either (Left . T.pack) Right (eitherDecodeStrict' (BL.toStrict raw))
  either (Left . T.pack) Right (parseEither parseTags value)
  where
    parseTags :: Value -> Parser [CloudModel]
    parseTags = withObject "cloud catalogue" $ \o -> do
      models <- o .:? "models" .!= []
      traverse parseOne models

    parseOne :: Value -> Parser CloudModel
    parseOne = withObject "cloud model" $ \m ->
      CloudModel
        <$> m .:  "name"
        <*> m .:? "size"
        <*> (fromMaybe [] <$> m .:? "capabilities")

-- | Drop models the API flags as not callable.
--
-- The @\/v1\/models@ payload carries a second array beside @data@ whose entries
-- have @supported_in_api@. That array is the authority for "will a chat request
-- accept this?"; the @\/api\/tags@ payload used by 'fetchCloudCatalogue' does
-- not carry the flag at all, so this function returns its input unchanged when
-- the metadata is absent — "no metadata" must never become "nothing is
-- supported".
--
-- Exported so the rule is testable in isolation, without a socket.
catalogueFromTags :: [CloudModel] -> Value -> [CloudModel]
catalogueFromTags models v = case unsupportedSlugs v of
  Nothing      -> models
  Just blocked -> filter (\m -> cmName m `notElem` blocked) models

-- | The slugs the API says it will not serve, or 'Nothing' when the payload
-- carries no such metadata (so the caller does not filter at all).
unsupportedSlugs :: Value -> Maybe [Text]
unsupportedSlugs (Object o) = case KeyMap.lookup (Key.fromString "models") o of
  Just (Array arr) -> Just (concatMap blockedSlug (foldr (:) [] arr))
  _ -> Nothing
  where
    blockedSlug (Object m)
      | notSupported m = maybeToList (asText (KeyMap.lookup (Key.fromString "slug") m))
    blockedSlug _ = []
    asText (Just (String s)) = Just s
    asText _                 = Nothing
    notSupported m = case KeyMap.lookup (Key.fromString "supported_in_api") m of
      Just (Bool False) -> True
      _                 -> False
unsupportedSlugs _ = Nothing

-- | The context window for a cloud model when the source does not report one.
--
-- @\/api\/tags@ reports no context window. Rather than invent a per-model
-- number — which 'Seal.Gateway.API' already refuses to do, for the same reason
-- — callers that need a denominator use 0, meaning "unknown", and the UI
-- renders no percentage rather than a wrong one.
cloudContextWindowDefault :: Int
cloudContextWindowDefault = 0
