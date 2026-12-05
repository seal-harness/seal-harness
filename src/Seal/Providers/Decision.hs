{-# LANGUAGE OverloadedStrings #-}
-- | A \_System One\_ (decision model) client: ask typed multiple-choice
-- questions about a state, and read back one answer per question.
--
-- Deliberately **not** a 'Seal.Providers.Class.Provider' instance. 'Provider' is
-- keyed to @Message@ \/ @CompletionRequest@ \/ @CompletionResponse@, and
-- 'Seal.Providers.Class.SomeProvider' is the existential dispatch behind
-- 'Seal.Providers.Class.completeSome' \/ @listSome@, so a decision model would
-- put a type into that dispatch which structurally cannot complete.
--
-- Three properties this module is built around:
--
--   1. __The key never lives in a record.__ 'DecisionClient' has no credential
--      field, and 'askDecision' takes the key as an @argument@, using it inside
--      the one 'withApiKey' continuation that builds the header — the same
--      discipline as "Seal.Providers.Ollama" (@withApiKey key (k .
--      ollamaHeaders . Just)@). A local endpoint sends no @Authorization@ at
--      all, which is the default case and costs nothing.
--
--   2. __Nothing from the remote response is ever 'show'n.__ 'DecisionError' is
--      a closed enum of four constants, precisely so an Aeson
--      'Data.Aeson.Types.ParseError' (which embeds a snippet of the body), a
--      field name, or the body itself cannot escape into an error value, a log
--      line or a UI string. Do not add a 'Show' instance to anything holding a
--      'Data.Aeson.Types.ParseError'.
--
--   3. __The destination rule governs the connection, not just the URL.__
--      'decisionUrlProblem' allows @https:\/\/@ to any host and @http:\/\/@ only
--      to a loopback literal, and 'askDecision' sets @redirectCount = 0@ so a
--      302 cannot walk an @https@ base URL to @http:\/\/evil@. A URL check alone
--      would not be the mitigation either: 'Network.HTTP.Client.defaultManagerSettings'
--      inherits @proxyFromEnv@, so an inherited @HTTP_PROXY@ re-routes
--      @http:\/\/localhost@ off this machine. This module therefore never creates
--      a manager; the caller supplies one built with
--      'Network.HTTP.Client.managerSetProxy' 'Network.HTTP.Client.noProxy' (see
--      'DecisionRuntime').
--
-- Request and reply shapes (shared by Jev, Ollama @\/v1\/systemone@, vLLM and
-- llama.cpp):
--
-- > {"model": "…", "state": {…},
-- >  "questions": {"repo": {"type": "choice", "instructions": "…",
-- >                          "criteria": {"r0": "acme/widgets", "r1": "…"}}}}
-- >
-- > {"answers": {"repo": {"type": "choice", "choice": "r0",
-- >                        "probabilities": {"r0": 0.82, "r1": 0.11},
-- >                        "confidence": 0.71}}}
module Seal.Providers.Decision
  ( QuestionKey
  , questionKeyText
  , mkQuestionKey
  , OptionKey
  , optionKeyText
  , mkOptionKey
  , Question (..)
  , Answer (..)
  , DecisionError (..)
  , DecisionClient (..)
  , DecisionRuntime (..)
  , runtimeToClient
  , mkDecisionRequest
  , decisionUrl
  , decisionUrlProblem
  , askDecision
  ) where

import Control.Exception (try)
import Data.Aeson
  ( Result (..), Value (..), eitherDecode, encode, fromJSON, object, (.=) )
import Data.Aeson.Key (Key)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap (KeyMap)
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as BL
import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Network.HTTP.Client
  ( HttpException, Manager, RequestBody (..), checkResponse, httpLbs, parseRequest
  , redirectCount, requestBody, requestHeaders, responseBody, responseStatus
  , responseTimeout, responseTimeoutMicro )
import Network.HTTP.Types (statusCode)
import Network.HTTP.Types.Header (RequestHeaders)

import Seal.Security.Secrets (ApiKey, withApiKey)

-- ---------------------------------------------------------------------------
-- Keys
-- ---------------------------------------------------------------------------

-- | A question's name (@repo@, @agent@, @model@, @machine@). Minted by us, not
-- by the endpoint, and charset-constrained so it can never coincide with
-- display text — which is what makes "match the answer by its description"
-- impossible for an implementation to do by accident.
newtype QuestionKey = QuestionKey Text
  deriving stock (Eq, Ord, Show)

-- | An option's name within one question (@r0@, @r1@, …). Same reasoning as
-- 'QuestionKey': the endpoint selects a key we minted, and the wire value comes
-- from the candidate record that key stands for, never from the reply.
newtype OptionKey = OptionKey Text
  deriving stock (Eq, Ord, Show)

-- | The longest key we mint or accept.
maxKeyLength :: Int
maxKeyLength = 16

-- | @[a-z0-9_-]{1,16}@. Rejecting everything else is the anti-injection
-- boundary: a key cannot be a description, a URL or a sentence.
keyProblem :: Text -> Maybe Text
keyProblem t
  | T.null t = Just "a key must not be empty"
  | T.length t > maxKeyLength =
      Just ("a key must be at most " <> T.pack (show maxKeyLength) <> " characters")
  | not (T.all allowed t) =
      Just "a key may contain only a-z, 0-9, _ and -"
  | otherwise = Nothing
  where
    allowed c =
      isAsciiLower c || isDigit c || c == '_' || c == '-'

mkQuestionKey :: Text -> Either Text QuestionKey
mkQuestionKey t = QuestionKey t <$ maybe (Right ()) Left (keyProblem t)

mkOptionKey :: Text -> Either Text OptionKey
mkOptionKey t = OptionKey t <$ maybe (Right ()) Left (keyProblem t)

questionKeyText :: QuestionKey -> Text
questionKeyText (QuestionKey t) = t

optionKeyText :: OptionKey -> Text
optionKeyText (OptionKey t) = t

-- ---------------------------------------------------------------------------
-- Questions and answers
-- ---------------------------------------------------------------------------

-- | One question. 'ChoiceQ' is the only shape in v1: a prompt plus the options
-- the answer must pick from.
data Question = ChoiceQ !QuestionKey !Text ![(OptionKey, Text)]
  deriving stock (Eq, Show)

-- | The reply to one question: the chosen key, the per-option probabilities the
-- endpoint volunteered (empty when it sent none), and its optional
-- @confidence@. @confidence@ is /not/ P(correct) in the decision-model
-- literature; a caller gates on the per-option probability.
data Answer = ChosenOption !OptionKey !(Map OptionKey Double) !(Maybe Double)
  deriving stock (Eq, Show)

-- | Why a decision call produced no answer. A closed enum of four constants:
-- remote text must never reach an error value, a log line or a UI string, so
-- there is deliberately nothing here that could carry it.
data DecisionError
  = DecisionNotConfigured
    -- ^ No usable client: the caller has no @[decision]@ configuration, or the
    -- configured base URL fails 'decisionUrlProblem'.
  | DecisionUnreachable
    -- ^ Transport failure, timeout, or a redirect we refused to follow.
  | DecisionRefused
    -- ^ The endpoint answered a non-2xx status. The status and body do not ride
    -- on this value: they would be remote text reaching an error. They go to
    -- 'dcOnRefusal' instead, which is a log sink, not a wire shape.
  | DecisionUnreadable
    -- ^ The body was not the strict shape documented above.
  deriving stock (Eq, Show)

-- ---------------------------------------------------------------------------
-- The client
-- ---------------------------------------------------------------------------

-- | What 'askDecision' needs. No credential field (see the module header) and
-- deliberately no 'Show' instance.
data DecisionClient = DecisionClient
  { dcBaseUrl :: !Text
    -- ^ e.g. @http:\/\/localhost:11434\/v1@. Never inherited from a provider
    -- record: a provider's base URL is web-writable, so a fallback would let
    -- the browser choose where the user's message text is sent.
  , dcModel :: !Text
  , dcManager :: !Manager
    -- ^ Supplied by the caller. In production it is built once with
    -- 'Network.HTTP.Client.managerSetProxy' 'Network.HTTP.Client.noProxy'; this
    -- module never creates one, so it cannot orphan a connection pool.
  , dcDeadlineMicro :: !Int
    -- ^ Per-request 'responseTimeoutMicro'. @5_000_000@ in production; small in
    -- tests, so the "slow endpoint" case does not wait 5 s. Per-request rather
    -- than a manager setting, because the shared manager is chat-tuned.
  , dcOnRefusal :: !(Int -> ByteString -> IO ())
    -- ^ Called with the status and body when the endpoint refuses. This exists
    -- because 'DecisionRefused' deliberately carries no remote text, which left
    -- a misconfigured endpoint indistinguishable from a model that would not
    -- answer: every non-2xx read as the same word. A refusal is a configuration
    -- problem, so it is reported where an operator can see it -- and never to
    -- the browser.
  }

-- | The wiring record: what a caller holds for the process lifetime. A plain
-- value, so a stub can fail closed without allocating anything.
data DecisionRuntime = DecisionRuntime
  { drBaseUrl :: !Text
  , drModel :: !Text
  , drManager :: !Manager
  }

-- | Convert the long-lived wiring record into a per-call client with a deadline.
--
-- The refusal sink is a parameter because it is the caller's business where a
-- log goes: this module holds no logger, and a test can pass one that records.
runtimeToClient :: (Int -> ByteString -> IO ()) -> DecisionRuntime -> Int -> DecisionClient
runtimeToClient onRefusal runtime deadline = DecisionClient
  { dcBaseUrl = drBaseUrl runtime
  , dcModel = drModel runtime
  , dcManager = drManager runtime
  , dcDeadlineMicro = deadline
  , dcOnRefusal = onRefusal
  }

-- ---------------------------------------------------------------------------
-- Pure request mapping
-- ---------------------------------------------------------------------------

-- | The request body: the model, the state, and one @criteria@ map per
-- question. Pure and exported so the wire shape is unit-testable with no socket
-- (the same reason @encodeRequest@ is exported from "Seal.Providers.Ollama").
mkDecisionRequest :: Text -> Value -> [Question] -> Value
mkDecisionRequest model state questions = object
  [ "model" .= model
  , "state" .= state
  , "questions" .= object
      [ Key.fromText (questionKeyText k) .= questionJson question
      | question@(ChoiceQ k _ _) <- questions
      ]
  ]

questionJson :: Question -> Value
questionJson (ChoiceQ _ instructions options) = object
  [ "type" .= ("choice" :: Text)
  , "instructions" .= instructions
  , "criteria" .= object
      [ Key.fromText (optionKeyText k) .= label | (k, label) <- options ]
  ]

-- ---------------------------------------------------------------------------
-- The destination rule
-- ---------------------------------------------------------------------------

-- | @<base>\/v1\/systemone@, with any trailing slash collapsed so @…\/v1@ and
-- @…\/v1\/@ reach the same path, and with @\/v1@ not doubled when the base
-- already names it. Mirrors @stripTrailingSlash@ in "Seal.Providers.Ollama".
decisionUrl :: Text -> Text
decisionUrl base
  | "/v1" `T.isSuffixOf` trimmed = trimmed <> "/systemone"
  | otherwise                    = trimmed <> "/v1/systemone"
  where
    trimmed = T.dropWhileEnd (== '/') (T.strip base)

-- | The outbound destination rule. On the right it hands back the base URL with
-- trailing slashes removed, so a caller can build on it.
--
--   * @https:\/\/@ to any host: allowed.
--   * @http:\/\/@ only to a loopback literal — @localhost@, the whole
--     @127.0.0.0\/8@ block (including the shorthand @127.1@), and @::1@ \/
--     @[::1]@. This is a new predicate rather than
--     'Seal.Gateway.OriginGuard.isLoopbackHost', which also accepts @0.0.0.0@
--     and @::@ — right for refusing an /inbound/ machine target, wrong for
--     validating an /outbound/ one.
--   * Every other scheme (@file:@, @git:@, @ssh:@, @unix:@) is rejected.
--   * A URL carrying userinfo is rejected: http-client would turn it into a
--     Basic @Authorization@ header.
--   * A query or fragment is rejected — a base URL is a path prefix, so
--     appending one to a URL that already carries a query produces nonsense.
--
-- This rule alone is not the mitigation for SSRF: the connection must be
-- governed too, hence @redirectCount = 0@ and the proxy-free manager.
decisionUrlProblem :: Text -> Either Text Text
decisionUrlProblem url
  | T.null stripped = Left "no decision base URL is configured"
  | T.null afterScheme = Left "the decision base URL has no scheme"
  | T.null scheme = Left "the decision base URL has an empty scheme"
  | not (T.all isSchemeChar scheme) =
      Left "the decision base URL has a malformed scheme"
  | scheme /= "https" && scheme /= "http" =
      Left ("the decision base URL must be https, or http to a loopback host \
            \(not " <> scheme <> "://)")
  | "?" `T.isInfixOf` afterScheme || "#" `T.isInfixOf` afterScheme =
      Left "the decision base URL must not carry a query or a fragment"
  | otherwise = do
      (host, _) <- splitAuthority authority
      if scheme == "http" && not (loopbackLiteral host)
        then Left "the decision base URL uses http to a host that is not loopback; \
                  \use https, or a loopback address"
        else Right (T.dropWhileEnd (== '/') stripped)
  where
    stripped = T.strip url
    (rawScheme, rest) = T.breakOn "://" stripped
    scheme = T.toLower rawScheme
    afterScheme = T.drop 3 rest
    authority = T.takeWhile (`notElem` ("/?#" :: String)) afterScheme

isSchemeChar :: Char -> Bool
isSchemeChar c =
  isAsciiLower c || isAsciiUpper c || isDigit c || c == '+' || c == '-' || c == '.'

-- | Split an authority into its host and its optional port, rejecting userinfo,
-- an empty host, and a malformed port.
splitAuthority :: Text -> Either Text (Text, Maybe Text)
splitAuthority authority
  | T.null authority = Left "the decision base URL has no host"
  | "@" `T.isInfixOf` authority =
      Left "the decision base URL must not carry userinfo"
  | "[" `T.isPrefixOf` authority = case T.breakOn "]" authority of
      (_, close) | T.null close ->
        Left "the decision base URL has an unterminated IPv6 literal"
      (host, close) -> do
        port <- portSuffix (T.drop 1 close)
        Right (T.toLower host <> "]", port)
  | otherwise = case T.breakOn ":" authority of
      (host, rest)
        | T.null host -> Left "the decision base URL has an empty host"
        | T.null rest -> Right (T.toLower host, Nothing)
        | otherwise -> (,) (T.toLower host) <$> portSuffix rest

portSuffix :: Text -> Either Text (Maybe Text)
portSuffix t
  | T.null t = Right Nothing
  | otherwise = case T.uncons t of
      Just (':', digits)
        | not (T.null digits) && T.length digits <= 5 && T.all isDigit digits ->
            Right (Just digits)
      _ -> Left "the decision base URL has a malformed port"

-- | @localhost@, any @127.0.0.0\/8@ address including the shorthand forms
-- (@127.1@, @127.0.1@), and IPv6 @::1@ with or without brackets. Notably
-- /not/ @0.0.0.0@ or @::@ — a wildcard bind address is not a loopback
-- destination.
loopbackLiteral :: Text -> Bool
loopbackLiteral host
  | h == "localhost" = True
  | h == "[::1]" || h == "::1" = True
  | (first : rest) <- T.splitOn "." h =
      first == "127" && not (null rest) && length rest <= 3 && all numeric rest
  | otherwise = False
  where
    h = T.toLower host
    numeric part = not (T.null part) && T.all isDigit part

-- ---------------------------------------------------------------------------
-- The round trip
-- ---------------------------------------------------------------------------

-- | POST the questions and read the answers. Total: every failure is one of the
-- four 'DecisionError' constants, and nothing is thrown.
askDecision
  :: DecisionClient -> Maybe ApiKey -> Value -> [Question]
  -> IO (Either DecisionError (Map QuestionKey Answer))
askDecision dc mKey state questions = case decisionUrlProblem (dcBaseUrl dc) of
  -- A base URL that fails the destination rule is not a client at all, so this
  -- is the same verdict as having no configuration: the caller's reason code is
  -- "not configured", not "the endpoint refused".
  Left _ -> pure (Left DecisionNotConfigured)
  Right _ -> do
    attempt <- try (send (decisionUrl (dcBaseUrl dc)))
    case attempt of
      Left (_ :: HttpException) -> pure (Left DecisionUnreachable)
      Right response -> classify response
  where
    send target = do
      initial <- parseRequest (T.unpack ("POST " <> target))
      let bare headers = initial
            { requestBody     = RequestBodyLBS (encode (mkDecisionRequest (dcModel dc) state questions))
            , requestHeaders  = headers
            , responseTimeout = responseTimeoutMicro (dcDeadlineMicro dc)
            , redirectCount   = 0
              -- Never throw on a status: we classify it ourselves, so a 3xx
              -- becomes DecisionUnreachable rather than an exception, and a
              -- non-2xx is DecisionRefused.
            , checkResponse   = \_ _ -> pure ()
            }
      -- The key bytes live only inside this one continuation.
      case mKey of
        Nothing  -> httpLbs (bare (decisionHeaders Nothing)) (dcManager dc)
        Just key -> withApiKey key (\kb -> httpLbs (bare (decisionHeaders (Just kb))) (dcManager dc))

    classify response
      | code >= 200 && code <= 299 =
          pure $ case eitherDecode (responseBody response) of
            Left _  -> Left DecisionUnreadable
            Right v -> decodeAnswers questions v
      | code >= 300 && code <= 399 = pure (Left DecisionUnreachable)   -- a redirect we refused
      | otherwise = do
          -- Report where an operator can see it; the error value stays text-free.
          dcOnRefusal dc code (BL.toStrict (responseBody response))
          pure (Left DecisionRefused)
      where
        code = statusCode (responseStatus response)

decisionHeaders :: Maybe ByteString -> RequestHeaders
decisionHeaders mKey =
  ("content-type", "application/json")
    : [("authorization", "Bearer " <> kb) | Just kb <- [mKey]]

-- ---------------------------------------------------------------------------
-- Strict decoding
-- ---------------------------------------------------------------------------

-- | Read the @answers@ object. Closed and strict — this is the anti-injection
-- boundary: an unknown question, an unknown option, an unknown answer @type@, a
-- missing @choice@, a non-numeric or out-of-range probability is
-- 'DecisionUnreadable'. An @answers@ object that is present but empty is /not/
-- an error, because "the endpoint declined every question" is a legitimate
-- answer.
decodeAnswers :: [Question] -> Value -> Either DecisionError (Map QuestionKey Answer)
decodeAnswers questions value = do
  top <- asObject value
  raw <- maybe (Left DecisionUnreadable) Right (KeyMap.lookup "answers" top)
  entries <- asObject raw
  answers <- traverse (uncurry (decodeEntry offered)) (KeyMap.toList entries)
  Right (Map.fromList answers)
  where
    offered =
      [ (k, [o | (o, _) <- options]) | ChoiceQ k _ options <- questions ]

decodeEntry
  :: [(QuestionKey, [OptionKey])] -> Key -> Value
  -> Either DecisionError (QuestionKey, Answer)
decodeEntry offered rawKey rawValue = do
  questionKey <- keyFromText mkQuestionKey (Key.toText rawKey)
  options <- maybe (Left DecisionUnreadable) Right (lookup questionKey offered)
  entry <- asObject rawValue
  answerType <- textField entry "type"
  if answerType /= ("choice" :: Text)
    then Left DecisionUnreadable
    else do
      chosen <- chosenOption entry options
      probabilities <- probabilityMap entry options
      confidence <- confidenceField entry
      Right (questionKey, ChosenOption chosen probabilities confidence)

chosenOption :: KeyMap Value -> [OptionKey] -> Either DecisionError OptionKey
chosenOption entry options = do
  choiceText <- textField entry "choice"
  case mkOptionKey choiceText of
    Right chosen | chosen `elem` options -> Right chosen
    _ -> Left DecisionUnreadable

probabilityMap
  :: KeyMap Value -> [OptionKey] -> Either DecisionError (Map OptionKey Double)
probabilityMap entry options = case KeyMap.lookup "probabilities" entry of
  Nothing -> Right Map.empty
  Just raw -> do
    object' <- asObject raw
    Map.fromList <$> traverse (uncurry (probabilityEntry options)) (KeyMap.toList object')

probabilityEntry
  :: [OptionKey] -> Key -> Value -> Either DecisionError (OptionKey, Double)
probabilityEntry offered rawKey rawValue = do
  optionKey <- keyFromText mkOptionKey (Key.toText rawKey)
  if optionKey `notElem` offered
    then Left DecisionUnreadable
    else do
      probability <- maybe (Left DecisionUnreadable) Right (asProbability rawValue)
      Right (optionKey, probability)

confidenceField :: KeyMap Value -> Either DecisionError (Maybe Double)
confidenceField entry = case KeyMap.lookup "confidence" entry of
  Nothing -> Right Nothing
  Just raw -> maybe (Left DecisionUnreadable) (Right . Just) (asProbability raw)

-- | A probability, in @[0,1]@. @0.0@ and @1.0@ are legal; NaN fails the lower
-- bound and the infinities fail the upper one, so neither can slip through.
asProbability :: Value -> Maybe Double
asProbability value = case fromJSON value :: Result Double of
  Success d | d >= 0 && d <= 1 -> Just d
  _ -> Nothing

keyFromText :: (Text -> Either Text key) -> Text -> Either DecisionError key
keyFromText mint t = case mint t of
  Right key -> Right key
  Left _ -> Left DecisionUnreadable

textField :: KeyMap Value -> Key -> Either DecisionError Text
textField entry name = case KeyMap.lookup name entry of
  Just (String t) -> Right t
  _ -> Left DecisionUnreadable

asObject :: Value -> Either DecisionError (KeyMap Value)
asObject (Object o) = Right o
asObject _ = Left DecisionUnreadable
