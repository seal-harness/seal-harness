{-# LANGUAGE OverloadedStrings #-}
-- | Pure classification of Ollama's observed readiness.
--
-- The module exists because @configured@ answers "did the operator express
-- intent?" and nothing else. On a machine with no daemon, no binary and no
-- models, @configured@ is still @True@ for a keyless local Ollama — so the
-- provider dropdowns, the CRUD list, the setup wizard and @\/provider list@
-- all asserted usability they had never observed. This module is the second,
-- observed axis.
--
-- Everything here is pure and total. The I/O — the HTTP probe, the cache, the
-- single-flight gate, @findExecutable@, the RAM reader — lives in
-- "Seal.Providers.OllamaReadinessProbe".
--
-- == Why "refused" is decided on errno, never on the message
--
-- Measured on GHC 9.12 \/ http-client against a real closed port:
--
-- > refusal:      type=NoSuchThing  msg="does not exist"  errno=Just 61
-- > DNS failure:  type=NoSuchThing  msg="does not exist"  errno=Nothing
--
-- The two are byte-identical in exception type and message. A substring match
-- on @\"refused\"@ never fires, which would make 'RdNotRunning' unreachable
-- and re-create the very bug this module exists to fix. 'classifyProbeFailure'
-- therefore discriminates on 'ioe_errno' alone, and everything it cannot
-- positively identify is 'OpeOther' — "do not claim to know".
module Seal.Providers.OllamaReadiness
  ( OllamaReadiness (..)
  , OllamaProbeError (..)
  , OllamaHostKind (..)
  , OllamaTag (..)
  , OllamaProbe (..)
  , classifyOllamaReadiness
  , isCloudModel
  , parseMemTotal
  , readinessText
  , readinessWire
  , classifyProbeFailure
  , probeTargetFor
  , hostKindFor
  , singleFlightKey
  , probeTimeoutMicro
  ) where

import Control.Exception (IOException, fromException)
import Data.Char (isDigit)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word64)
import Foreign.C.Error (Errno (..), eCONNREFUSED)
import GHC.IO.Exception (ioe_errno)
import Network.HTTP.Client
  ( HttpException (..), HttpExceptionContent (..), Request (..), parseRequest
  , responseTimeoutMicro )
import Network.HTTP.Types.Header (hContentType)

import Seal.Providers.Ollama (defaultOllamaBaseUrl)
import Seal.Web.UrlSafety (isAlwaysBlockedUrl)

-- | The second, observed axis. 'RdPending' means /this process has not
-- finished a probe yet/ — it is the only state that renders as nothing,
-- because "we have not looked" must never be shown as a verdict.
data OllamaReadiness
  = RdPending
  | RdUnknown
  | RdNotInstalled
  | RdNotRunning
  | RdNoModels
  | RdNoFittingModel
  | RdReady !Int
  | RdCloud
  deriving stock (Eq, Show)

data OllamaProbeError
  = OpeRefused
  | OpeBlocked
  | OpeTimeout
  | OpeBadResponse
  | OpeHttp !Int
  | OpeOther
  deriving stock (Eq, Show)

data OllamaHostKind
  = OhCloud
  | OhDefaultLoopback
  | OhLoopback
  | OhOtherHost
  deriving stock (Eq, Show)

-- | One installed model, as @\/api\/tags@ reports it.
--
-- The two optional fields are what make the fit judgement hedgeable rather
-- than assertive: an absent size or an absent RAM figure is /no evidence/, and
-- no evidence must never become a claim (design D5.3).
data OllamaTag = OllamaTag
  { otName       :: !Text
  , otSizeBytes  :: !(Maybe Word64)
  , otRemoteHost :: !(Maybe Text)
  } deriving stock (Eq, Show)

data OllamaProbe = OllamaProbe
  { opHostKind      :: !OllamaHostKind
  , opTags          :: !(Either OllamaProbeError [OllamaTag])
  , opBinaryPresent :: !Bool
  , opTotalRam      :: !(Maybe Word64)
  } deriving stock (Eq, Show)

classifyOllamaReadiness :: OllamaProbe -> OllamaReadiness
classifyOllamaReadiness p = case opHostKind p of
  OhCloud -> RdCloud
  _ -> case opTags p of
    Right [] -> RdNoModels
    Right tags -> classifyTags (ramFor (opHostKind p) (opTotalRam p)) tags
    Left OpeRefused
      | opHostKind p == OhDefaultLoopback || opHostKind p == OhLoopback ->
          if opBinaryPresent p then RdNotRunning else RdNotInstalled
      | otherwise -> RdUnknown
    -- Everything else — blocked, timed out, malformed, an HTTP status, a
    -- reset, TLS, DNS — is "we do not know", never "not running".
    Left _ -> RdUnknown

ramFor :: OllamaHostKind -> Maybe Word64 -> Maybe Word64
ramFor OhOtherHost _ = Nothing
ramFor _           r = r

classifyTags :: Maybe Word64 -> [OllamaTag] -> OllamaReadiness
classifyTags mRam tags =
  case mRam of
    Nothing -> RdReady (length tags)
    Just ram ->
      let usable = length (filter (isUsable ram) tags)
      in if usable > 0
           then RdReady usable
           else RdNoFittingModel

isUsable :: Word64 -> OllamaTag -> Bool
isUsable ram t
  | isCloudModel t = True
  | otherwise = case otSizeBytes t of
      Nothing   -> True
      Just size -> (toInteger size * 5) < (toInteger ram * 4)

isCloudModel :: OllamaTag -> Bool
isCloudModel t = case otRemoteHost t of
  Just _  -> True
  Nothing -> ":cloud" `T.isSuffixOf` otName t

parseMemTotal :: Text -> Maybe Word64
parseMemTotal line = do
  rest <- T.stripPrefix "MemTotal:" line
  case T.words rest of
    [valueT, unitT]
      | unitT == "kB" -> (* 1024) <$> readDecimal valueT
    _ -> Nothing
  where
    readDecimal t = case reads (T.unpack t) of
      [(n, "")] -> Just n
      _         -> Nothing

readinessText :: OllamaReadiness -> Text
readinessText = \case
  RdPending        -> ""
  RdUnknown        -> "Status Unknown"
  RdNotInstalled   -> "Ollama Not Found"
  RdNotRunning     -> "Not Running"
  RdNoModels       -> "No Models Pulled"
  RdNoFittingModel -> "May Not Fit in RAM"
  RdReady 1        -> "Ready · 1 Model"
  RdReady n        -> "Ready · " <> T.pack (show n) <> " Models"
  RdCloud          -> "Cloud"

readinessWire :: OllamaReadiness -> Text
readinessWire = \case
  RdPending        -> "pending"
  RdUnknown        -> "unknown"
  RdNotInstalled   -> "not-installed"
  RdNotRunning     -> "not-running"
  RdNoModels       -> "no-models"
  RdNoFittingModel -> "no-fitting-model"
  RdReady _        -> "ready"
  RdCloud          -> "cloud"

-- | Turn an 'HttpException' into the probe's own error type. The /only/ way
-- to get 'OpeRefused' is a @ConnectionFailure@ whose payload unwraps to an
-- 'IOException' with @ioe_errno == Just n@ and @Errno n == eCONNREFUSED@.
--
-- Note the unwrap: @ConnectionFailure@ carries a 'SomeException', not an
-- 'IOException', so matching on an 'IOException' pattern directly does not
-- typecheck. The trailing catch-all is an intentional fail-safe, not an
-- oversight — it absorbs any future 'HttpException' shape as "do not claim to
-- know" rather than inventing a state.
classifyProbeFailure :: HttpException -> OllamaProbeError
classifyProbeFailure (HttpExceptionRequest _ (ConnectionFailure se)) =
  case fromException se :: Maybe IOException of
    Just ioe -> case ioe_errno ioe of
      Just n | Errno n == eCONNREFUSED -> OpeRefused
      _                                -> OpeOther
    Nothing -> OpeOther
classifyProbeFailure (HttpExceptionRequest _ ResponseTimeout) = OpeTimeout
classifyProbeFailure _ = OpeOther

probeTimeoutMicro :: Int
probeTimeoutMicro = 2_000_000

probeTargetFor :: Text -> Either OllamaProbeError Request
probeTargetFor baseUrl
  | not (isHttpScheme baseUrl) = Left OpeBlocked
  | carriesUserinfo baseUrl = Left OpeBlocked
  | isAlwaysBlockedUrl baseUrl = Left OpeBlocked
  | otherwise = case parseRequest (T.unpack ("GET " <> baseUrl <> "/api/tags")) of
      Left _ -> Left OpeBadResponse
      Right req -> Right req
          { requestHeaders  = [ (hContentType, "application/json") ]
          , redirectCount   = 0
          , responseTimeout = responseTimeoutMicro probeTimeoutMicro
          }

afterSchemeOf :: Text -> Text
afterSchemeOf url = T.drop 3 (snd (T.breakOn "://" url))

isHttpScheme :: Text -> Bool
isHttpScheme url =
  "http://" `T.isPrefixOf` lowered || "https://" `T.isPrefixOf` lowered
  where lowered = T.toLower url

carriesUserinfo :: Text -> Bool
carriesUserinfo url =
  let afterScheme = afterSchemeOf url
      authority = T.takeWhile (\c -> c /= '/' && c /= '?' && c /= '#') afterScheme
  in T.any (== '@') authority

hostKindFor :: Text -> OllamaHostKind
hostKindFor baseUrl
  | host == "ollama.com" = OhCloud
  | stripTrailingSlash baseUrl == defaultOllamaBaseUrl = OhDefaultLoopback
  | isLoopbackHost host = OhLoopback
  | otherwise = OhOtherHost
  where
    host = hostOf baseUrl

hostOf :: Text -> Text
hostOf url =
  let afterScheme = afterSchemeOf url
      authority = T.takeWhile (\c -> c /= '/' && c /= '?' && c /= '#') afterScheme
      afterUserinfo = snd (T.breakOnEnd "@" authority)
  in T.toLower $ case T.uncons afterUserinfo of
       Just ('[', rest) -> T.takeWhile (/= ']') rest
       _                -> T.takeWhile (/= ':') afterUserinfo

isLoopbackHost :: Text -> Bool
isLoopbackHost host =
  host == "localhost"
  || host == "::1"
  || case T.stripPrefix "127." host of
       Just rest -> not (T.null rest) && T.all isDigitable rest
       Nothing   -> False
  where
    isDigitable c = isDigit c || c == '.'

singleFlightKey :: Text -> Text
singleFlightKey = stripTrailingSlash

stripTrailingSlash :: Text -> Text
stripTrailingSlash t = fromMaybe t (T.stripSuffix "/" t)
