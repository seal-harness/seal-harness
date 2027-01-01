{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Providers.Registry
  ( KnownProvider (..)
  , knownProviders
  , configuredProviders
  , providerLabel
  , anthropicOAuthKey
  , providerId
  , parseProvider
  , validateProviderName
  , isProviderName
  , instanceKind
  , instanceKindError
  , resolvedKind
  , kindLabel
  , vaultKeyName
  , vaultKeyNameForName
  , defaultModelFor
  , resolveDefaultModel
  , resolveDefaultModelForName
  , resolveProvider
  , resolveProviderByName
  , providerBaseUrlFor
  , providerBaseUrlForName
  , providerRequiresBaseUrl
  , providerRequiresName
  , customProviderNames
  , configuredCustomProviderNames
  , configuredProviderNames
  , completeSome
  , listSome
  , vaultErrText
  ) where

import Control.Monad (void, filterM)
import Data.Char (isAsciiLower, isDigit, toUpper)
import Data.IORef (IORef, newIORef)
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Network.HTTP.Client (Manager)

import Seal.Config.File (RuntimeConfig (..), ProviderConfig (..), providerBaseUrl, providerDefaultModel)
import Seal.Core.Types (ModelId (..), ProviderId (..))
import Seal.Providers.Anthropic
  ( OAuthSession (..), ensureFresh, mkAnthropic, mkAnthropicOAuth )
import Seal.Providers.Anthropic.OAuth
  ( deserializeTokens, refreshTokens, serializeTokens )
import Seal.Providers.Class
  ( CompletionRequest, CompletionResponse, Provider (..), SomeProvider (..) )
import Seal.Providers.Ollama (defaultOllamaBaseUrl, mkOllama, ollamaNeedsKey)
import Seal.Providers.OllamaReadiness (OllamaHostKind (..), hostKindFor)
import Seal.Providers.OpenRouter
  ( OpenRouter, defaultOpenRouterBaseUrl, mkOpenAICompatible, mkOpenRouter
  , ollamaCloudKeyCheck, openRouterKeyCheck, withKeyCheck )
import Seal.Security.Secrets (mkApiKey)
import Seal.Security.Vault (VaultHandle (..))
import Seal.Security.Vault.Age (VaultError (..))

anthropicOAuthKey :: Text
anthropicOAuthKey = "ANTHROPIC_OAUTH_TOKENS"

data KnownProvider
  = AnthropicProvider
  | OllamaProvider
  | OllamaCloudProvider
  | OpenRouterProvider
  | OpenAIProvider
  | OpenAICompatibleProvider
  deriving stock (Eq, Show, Enum, Bounded)

knownProviders :: [KnownProvider]
knownProviders = [minBound .. maxBound]

providerLabel :: KnownProvider -> Text
providerLabel AnthropicProvider = "anthropic"
providerLabel OllamaProvider = "ollama"
providerLabel OllamaCloudProvider = "ollama-cloud"
providerLabel OpenRouterProvider = "openrouter"
providerLabel OpenAIProvider = "openai"
providerLabel OpenAICompatibleProvider = "openai-compatible"

providerId :: KnownProvider -> ProviderId
providerId = ProviderId . providerLabel

parseProvider :: Text -> Maybe KnownProvider
parseProvider t =
  let needle = T.toCaseFold (T.strip t)
  in lookup needle [(T.toCaseFold (providerLabel p), p) | p <- knownProviders]

validateProviderName :: Text -> Either Text ()
validateProviderName name
  | T.null name = Left "provider name must not be empty"
  | T.length name > 32 =
      Left "provider name must be at most 32 characters"
  | name `elem` ["all", "default"] =
      Left "\"all\" and \"default\" are reserved provider names"
  | T.any badChar name =
      Left "provider names may contain only a-z, 0-9 and \"-\""
  | "-" `T.isPrefixOf` name || "-" `T.isSuffixOf` name =
      Left "provider name must not start or end with \"-\""
  | "--" `T.isInfixOf` name =
      Left "provider name must not contain \"--\""
  | name `elem` map providerLabel knownProviders =
      Left (name <> " is a built-in provider type; choose another name"
              <> " (for example \"my-openai-endpoint\")")
  | otherwise = Right ()
  where
    badChar c =
      not (isAsciiLower c || isDigit c || c == '-')

isProviderName :: Text -> Bool
isProviderName name =
  isJust (parseProvider name)
    || either (const False) (const True) (validateProviderName name)

-- | The implementation a provider name resolves to, or why it cannot be
-- resolved.
--
-- A built-in name fixes its own kind, whatever its section says. A named
-- (custom) instance reads @provider_type@ from its own section; absent means
-- @openai-compatible@, which is the pre-existing meaning of a custom name.
--
-- A section key that fails 'validateProviderName' is refused rather than
-- resolved: the grammar is what makes 'vaultKeyNameForName' injective
-- (@my-endpoint@ and @my_endpoint@ would collide), so a hand-written
-- @[providers.my_endpoint]@ must not reach it.
instanceKind :: RuntimeConfig -> Text -> Either Text KnownProvider
instanceKind cfg name = case parseProvider name of
  Just kp -> Right kp
  Nothing -> case validateProviderName name of
    Left e -> Left e
    Right () -> case T.strip <$> (pcProviderType =<< Map.lookup name (rcProviders cfg)) of
      Nothing                     -> Right OpenAICompatibleProvider
      Just t | t == "ollama"            -> Right OllamaProvider
             | t == "openai-compatible" -> Right OpenAICompatibleProvider
             | otherwise -> Left (instanceKindError name t)

instanceKindError :: Text -> Text -> Text
instanceKindError name t =
  "unknown provider_type \"" <> t <> "\" for provider \"" <> name
    <> "\" — expected \"ollama\" or \"openai-compatible\""

resolvedKind :: RuntimeConfig -> Text -> Maybe KnownProvider
resolvedKind cfg name = either (const Nothing) Just (instanceKind cfg name)

kindLabel :: RuntimeConfig -> Text -> Text
kindLabel cfg name = either (const "unknown") providerLabel (instanceKind cfg name)

vaultKeyName :: KnownProvider -> Text
vaultKeyName AnthropicProvider = "ANTHROPIC_API_KEY"
vaultKeyName OllamaProvider = "OLLAMA_API_KEY"
vaultKeyName OllamaCloudProvider = "OLLAMA_CLOUD_API_KEY"
vaultKeyName OpenRouterProvider = "OPENROUTER_API_KEY"
vaultKeyName OpenAIProvider = "OPENAI_API_KEY"
vaultKeyName OpenAICompatibleProvider = "OPENAI_COMPATIBLE_API_KEY"

vaultKeyNameForName :: Text -> Text
vaultKeyNameForName name = case parseProvider name of
  Just kp -> vaultKeyName kp
  Nothing -> "PROVIDER_APIKEY_" <> shoutySnake name
  where
    shoutySnake = T.map (\c -> if c == '-' then '_' else toUpper c)

defaultModelFor :: KnownProvider -> ModelId
defaultModelFor AnthropicProvider = ModelId "claude-opus-4-8"
defaultModelFor OllamaProvider = ModelId "llama3.2"
defaultModelFor OllamaCloudProvider = ModelId "gemma4:31b"
defaultModelFor OpenRouterProvider = ModelId "deepseek/deepseek-v4.1-flash-1017"
defaultModelFor OpenAIProvider = ModelId "gpt-4o-mini"
defaultModelFor OpenAICompatibleProvider = ModelId "gpt-4o-mini"

resolveDefaultModel :: Maybe Text -> Text -> ModelId
resolveDefaultModel (Just m) _   = ModelId m
resolveDefaultModel Nothing  lbl =
  maybe (defaultModelFor AnthropicProvider) defaultModelFor (parseProvider lbl)

resolveDefaultModelForName :: RuntimeConfig -> Text -> ModelId
resolveDefaultModelForName cfg name =
  case providerDefaultModel cfg name of
    Just m  -> ModelId m
    Nothing -> case instanceKind cfg name of
      Right kp -> defaultModelFor kp
      Left _   -> defaultModelFor OpenAICompatibleProvider

resolveProvider
  :: Maybe VaultHandle -> Manager -> RuntimeConfig -> KnownProvider -> ModelId
  -> IORef Int -> IO (Either Text SomeProvider)
resolveProvider Nothing _ _ AnthropicProvider _ _ =
  pure (Left "vault not configured \x2014 run /vault setup")
resolveProvider (Just vh) mgr _cfg AnthropicProvider model _ = do
  eOAuth <- vhGet vh "ANTHROPIC_OAUTH_TOKENS"
  case eOAuth of
    Right blob -> case deserializeTokens blob of
      Left e     -> pure (Left ("stored Anthropic OAuth tokens are unreadable ("
                                  <> e <> ") — run /provider login anthropic"))
      Right toks -> do
        ref <- newIORef toks
        let sess = OAuthSession
              { osTokens  = ref
              , osRefresh = refreshTokens mgr
              , osPersist = void . vhPut vh "ANTHROPIC_OAUTH_TOKENS" . serializeTokens
              }
        _ <- ensureFresh sess
        pure (Right (SomeProvider (mkAnthropicOAuth mgr sess model)))
    Left _ -> do
      eKey <- vhGet vh (vaultKeyName AnthropicProvider)
      pure $ case eKey of
        Left e         -> Left (credErr AnthropicProvider e)
        Right keyBytes -> Right (SomeProvider (mkAnthropic mgr (mkApiKey keyBytes) model))
resolveProvider mvh mgr cfg OllamaProvider model callCounter
  | not (ollamaNeedsKey baseUrl) =
      Right . SomeProvider <$> mkOllama mgr baseUrl Nothing model callCounter
  | otherwise = case mvh of
      Nothing ->
        pure (Left "Ollama Cloud needs an API key \x2014 run /vault setup then /provider add ollama")
      Just vh -> do
        eKey <- vhGet vh (vaultKeyName OllamaProvider)
        case eKey of
          Right kb -> Right . SomeProvider <$> mkOllama mgr baseUrl (Just (mkApiKey kb)) model callCounter
          Left e   -> pure (Left (vaultErrText e))
  where
    baseUrl = providerBaseUrlFor cfg OllamaProvider
resolveProvider mvh mgr cfg OpenRouterProvider model _ =
  case mvh of
    Nothing ->
      pure (Left "OpenRouter needs an API key \x2014 run /vault setup then /provider add openrouter")
    Just vh -> do
      eKey <- vhGet vh (vaultKeyName OpenRouterProvider)
      case eKey of
        Left e -> pure (Left (credErr OpenRouterProvider e))
        Right kb ->
          pure (Right (SomeProvider (withKeyCheck (openRouterKeyCheck baseUrl)
            (mkOpenRouter mgr (Just (mkApiKey kb)) baseUrl model))))
  where
    baseUrl = providerBaseUrlFor cfg OpenRouterProvider

resolveProvider mvh mgr cfg OllamaCloudProvider model _ =
  fmap (SomeProvider . withKeyCheck (ollamaCloudKeyCheck baseUrl))
    <$> resolveOpenAICompatibleClient mvh mgr
      (providerLabel OllamaCloudProvider) baseUrl
      (vaultKeyName OllamaCloudProvider) model
  where
    baseUrl = providerBaseUrlFor cfg OllamaCloudProvider

resolveProvider mvh mgr cfg OpenAIProvider model _ =
  resolveOpenAICompatible mvh mgr
    (providerLabel OpenAIProvider)
    (providerBaseUrlFor cfg OpenAIProvider)
    (vaultKeyName OpenAIProvider) model

resolveProvider mvh mgr cfg OpenAICompatibleProvider model _ =
  resolveOpenAICompatible mvh mgr
    (providerLabel OpenAICompatibleProvider)
    (providerBaseUrlFor cfg OpenAICompatibleProvider)
    (vaultKeyName OpenAICompatibleProvider) model

resolveProviderByName
  :: Maybe VaultHandle -> Manager -> RuntimeConfig -> Text -> ModelId
  -> IORef Int -> IO (Either Text SomeProvider)
resolveProviderByName mvh mgr cfg name model counter =
  case parseProvider name of
    Just kp -> resolveProvider mvh mgr cfg kp model counter
    Nothing -> case instanceKind cfg name of
      Left e                -> pure (Left e)
      Right OllamaProvider  -> resolveOllamaInstance mvh mgr cfg name model counter
      Right _               -> resolveOpenAICompatible mvh mgr name
        (fromMaybe "" (providerBaseUrl cfg name))
        (vaultKeyNameForName name) model

resolveOllamaInstance
  :: Maybe VaultHandle -> Manager -> RuntimeConfig -> Text -> ModelId
  -> IORef Int -> IO (Either Text SomeProvider)
resolveOllamaInstance mvh mgr cfg name model counter =
  case providerBaseUrl cfg name of
    Nothing -> pure (Left ("the Ollama provider \"" <> name
                   <> "\" needs an address — set [providers." <> name
                   <> "] base_url"))
    Just baseUrl -> do
      eKey <- case mvh of
        Nothing -> pure (Left (VaultKeyNotFound (vaultKeyNameForName name)))
        Just vh -> vhGet vh (vaultKeyNameForName name)
      case (hostKindFor baseUrl == OhCloud, eKey) of
        (True, Left _) ->
          pure (Left ("Ollama Cloud needs an API key — run /vault setup then "
                      <> "/provider add " <> name))
        (_, Right kb) ->
          Right . SomeProvider <$> mkOllama mgr baseUrl (Just (mkApiKey kb)) model counter
        (False, Left _) ->
          Right . SomeProvider <$> mkOllama mgr baseUrl Nothing model counter

resolveOpenAICompatible
  :: Maybe VaultHandle -> Manager -> Text -> Text -> Text -> ModelId
  -> IO (Either Text SomeProvider)
resolveOpenAICompatible mvh mgr name baseUrl keyName model =
  fmap SomeProvider <$> resolveOpenAICompatibleClient mvh mgr name baseUrl keyName model

resolveOpenAICompatibleClient
  :: Maybe VaultHandle -> Manager -> Text -> Text -> Text -> ModelId
  -> IO (Either Text OpenRouter)
resolveOpenAICompatibleClient mvh mgr name baseUrl keyName model
  | T.null baseUrl =
      pure (Left ("the OpenAI-compatible provider \"" <> name
        <> "\" needs a base URL — set [providers." <> name
        <> "] base_url (the setup wizard asks for it)"))
  | otherwise = case mvh of
      Nothing ->
        pure (Left ("the OpenAI-compatible provider \"" <> name
          <> "\" needs an API key — run /vault setup then /provider add "
          <> name))
      Just vh -> do
        eKey <- vhGet vh keyName
        case eKey of
          Left e -> pure (Left (credErrForName name e))
          Right kb ->
            pure (Right (mkOpenAICompatible mgr (Just (mkApiKey kb)) baseUrl model))

providerBaseUrlFor :: RuntimeConfig -> KnownProvider -> Text
providerBaseUrlFor cfg kp =
  fromMaybe (builtInBaseUrl kp) (providerBaseUrl cfg (providerLabel kp))
  where
    builtInBaseUrl OllamaProvider = defaultOllamaBaseUrl
    builtInBaseUrl OllamaCloudProvider = "https://ollama.com/v1"
    builtInBaseUrl OpenRouterProvider = defaultOpenRouterBaseUrl
    builtInBaseUrl AnthropicProvider = "https://api.anthropic.com"
    builtInBaseUrl OpenAIProvider = "https://api.openai.com/v1"
    builtInBaseUrl OpenAICompatibleProvider = ""

providerRequiresBaseUrl :: KnownProvider -> Bool
providerRequiresBaseUrl OpenAICompatibleProvider = True
providerRequiresBaseUrl _ = False

providerRequiresName :: KnownProvider -> Bool
providerRequiresName OpenAICompatibleProvider = True
providerRequiresName _ = False

providerBaseUrlForName :: RuntimeConfig -> Text -> Text
providerBaseUrlForName cfg name
  | Just kp <- parseProvider name = providerBaseUrlFor cfg kp
  | otherwise = fromMaybe "" (providerBaseUrl cfg name)

completeSome :: SomeProvider -> CompletionRequest -> IO (Either Text CompletionResponse)
completeSome (SomeProvider p) = complete p

listSome :: SomeProvider -> IO (Either Text [ModelId])
listSome (SomeProvider p) = listModels p

credErr :: KnownProvider -> VaultError -> Text
credErr kp = \case
  VaultKeyNotFound _ ->
    "no credential for " <> providerLabel kp
      <> " — run /provider add " <> providerLabel kp
  e -> vaultErrText e

credErrForName :: Text -> VaultError -> Text
credErrForName name = \case
  VaultKeyNotFound _ ->
    "no credential for " <> name <> " — run /provider add " <> name
  e -> vaultErrText e

vaultErrText :: VaultError -> Text
vaultErrText = \case
  VaultLocked         -> "vault is locked — run /vault unlock"
  VaultNotFound       -> "vault not found — run /vault setup"
  VaultAlreadyExists  -> "vault already exists"
  VaultKeyNotFound k  -> "no such secret: " <> k
  VaultBackendError t -> "backend error: " <> t

configuredProviders :: Maybe VaultHandle -> RuntimeConfig -> IO [KnownProvider]
configuredProviders mvh cfg = filterM isConfigured knownProviders
  where
    isConfigured kp = case kp of
      OllamaProvider -> do
        let baseUrl = fromMaybe defaultOllamaBaseUrl (providerBaseUrl cfg "ollama")
        if not (ollamaNeedsKey baseUrl)
          then pure True
          else hasVaultKey mvh (vaultKeyName OllamaProvider)
      AnthropicProvider ->
        hasVaultKey mvh (vaultKeyName AnthropicProvider)
          ||^ hasVaultKey mvh anthropicOAuthKey
      OpenRouterProvider ->
        hasVaultKey mvh (vaultKeyName OpenRouterProvider)
      -- Each new type reads its OWN vault key (D3 injectivity): the local
      -- OLLAMA_API_KEY must never make Ollama Cloud look configured.
      OllamaCloudProvider ->
        hasVaultKey mvh (vaultKeyName OllamaCloudProvider)
      OpenAIProvider ->
        hasVaultKey mvh (vaultKeyName OpenAIProvider)
      OpenAICompatibleProvider -> do
        keyed <- hasVaultKey mvh (vaultKeyName OpenAICompatibleProvider)
        pure (keyed && not (T.null
          (fromMaybe "" (providerBaseUrl cfg (providerLabel OpenAICompatibleProvider)))))

customProviderNames :: RuntimeConfig -> [Text]
customProviderNames cfg =
  sort
    [ name
    | name <- Map.keys (rcProviders cfg)
    , isNothing (parseProvider name)
    , either (const False) (const True) (validateProviderName name)
    ]

configuredCustomProviderNames :: Maybe VaultHandle -> RuntimeConfig -> IO [Text]
configuredCustomProviderNames mvh cfg =
  filterM isConfigured (customProviderNames cfg)
  where
    isConfigured name = case instanceKind cfg name of
      Left _ -> pure False
      Right OllamaProvider ->
        pure (not (T.null (fromMaybe "" (providerBaseUrl cfg name))))
      Right _ -> do
        keyed <- hasVaultKey mvh (vaultKeyNameForName name)
        pure (keyed && not (T.null
          (fromMaybe "" (providerBaseUrl cfg name))))

configuredProviderNames :: Maybe VaultHandle -> RuntimeConfig -> IO [Text]
configuredProviderNames mvh cfg = do
  builtins <- map providerLabel <$> configuredProviders mvh cfg
  customs <- configuredCustomProviderNames mvh cfg
  pure (builtins <> customs)

hasVaultKey :: Maybe VaultHandle -> Text -> IO Bool
hasVaultKey Nothing _ = pure False
hasVaultKey (Just vh) k = do
  r <- vhGet vh k
  pure $ case r of
    Right _ -> True
    Left _  -> False

infixr 2 ||^
(||^) :: IO Bool -> IO Bool -> IO Bool
a ||^ b = do
  x <- a
  if x then pure True else b
