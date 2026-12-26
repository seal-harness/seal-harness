{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
-- | The @/provider@ command group: configure, list, test, and remove model
-- providers. Credentials live in the vault; this module never holds key bytes
-- beyond handing them to the vault or to 'mkApiKey'.
module Seal.Command.Provider
  ( pingRequest
  , formatTestResult
  , ProviderRuntime (..)
  , providerCommandSpec
  , resolveSessionProvider
  , resolveDefProvider
  ) where

import Control.Exception (SomeException, try)
import Data.Either (fromRight)
import Data.IORef (IORef, readIORef)
import Data.Maybe (isJust, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Network.HTTP.Client (Manager)
import Options.Applicative
import System.Info (os)
import System.Process (callProcess)

import Seal.Channel.Caps (AskPrompt (..), ChannelCaps (..))
import Seal.Handles.AskReply (AskKind (..))
import Seal.Providers.Anthropic.OAuth
  ( buildAuthorizeUrl, exchangeCode, newPkce, parsePastedCode, serializeTokens )
import Seal.Command.Spec
  ( Availability (..), CommandAction (..), CommandGroup (..), commandAction
  , CommandName (..), CommandSpec (..) )
import Seal.Config.File
  ( RuntimeConfig (..), ProviderConfig (..), defaultRuntimeConfig, loadRuntimeConfig
  , providerDefaultModel, updateRuntimeConfig, upsertProvider )
import Seal.Core.Types (ModelId (..))
import Seal.Providers.Class (CompletionRequest (..), CompletionResponse (..), Role (..), SomeProvider, ToolChoice (..), Usage (..), textMsg)
import Seal.Providers.Ollama (defaultOllamaBaseUrl)
import Seal.Providers.OllamaReadiness (OllamaReadiness, readinessText)
import Seal.Providers.Registry
  ( KnownProvider, completeSome, configuredProviders, customProviderNames
  , defaultModelFor, knownProviders, parseProvider, providerLabel
  , resolveDefaultModel, resolveProvider, resolveProviderByName, vaultErrText
  , vaultKeyName )
import Seal.Security.Vault (VaultHandle, vhDelete, vhGet, vhPut)
import Seal.Security.Vault.Age (VaultError (..))
import Seal.Session.Meta (SessionMeta (..))
import Seal.Vault.Commands (VaultRuntime (..))

-- | The vault key under which Anthropic OAuth tokens are stored.
-- Kept local so this module needs no registry dep beyond the label vocabulary
-- it already imports.
anthropicOAuthKey :: Text
anthropicOAuthKey = "ANTHROPIC_OAUTH_TOKENS"

-- | A minimal completion used to prove a provider responds.
pingRequest :: ModelId -> CompletionRequest
pingRequest m = CompletionRequest
  { crModel      = m
  , crSystem     = Nothing
  , crMessages   = [textMsg User "ping"]
  , crTools      = []
  , crToolChoice = ToolNone
  , crMaxTokens  = 16
  }

-- | Render the outcome of @/provider test@ for a provider labelled @label@.
formatTestResult :: Text -> Either Text CompletionResponse -> Text
formatTestResult label = \case
  Left e  -> label <> " test FAILED: " <> e
  Right r ->
    label <> " OK — model responded ("
      <> T.pack (show (uOutput (rsUsage r))) <> " output tokens, stop="
      <> T.pack (show (rsStop r)) <> ")"

-- | Everything the @/provider@ handlers need: where config lives, the vault
-- (for credentials), and an HTTP manager (for the live @test@ round-trip).
-- The @prCallCounter@ is a process-lifetime monotonic counter shared across
-- every Ollama provider instance built by 'Seal.Providers.Registry.resolveProvider'.
-- Ollama tool-call responses carry no id, so Seal synthesizes @call_<i>@;
-- the counter must outlive any single 'Ollama' value (which is rebuilt each
-- turn) so ids stay unique across a whole session.
data ProviderRuntime = ProviderRuntime
  { prConfigPath  :: FilePath
  , prVault       :: VaultRuntime
  , prManager     :: Manager
  , prCallCounter :: IORef Int
  , prOllamaReadiness :: Text -> IO OllamaReadiness
    -- ^ The observed Ollama readiness for @\/provider list@, BY NAME. The TUI
    -- runs in a separate process and cannot share the gateway's cache, so the
    -- TUI builds its own inline probes here (design D6.3); tests substitute
    -- @\_ -> pure RdPending@ so no spec touches the network or the real PATH.
  }

providerCommandSpec :: ProviderRuntime -> CommandSpec
providerCommandSpec pr = CommandSpec
  { csName         = CommandName "provider"
  , csAliases      = []
  , csGroup        = GroupProvider
  , csSynopsis     = "Configure and test model providers"
  , csParserInfo   = providerParserInfo pr
  , csAvailability = InteractiveOnly
  }

providerParserInfo :: ProviderRuntime -> ParserInfo CommandAction
providerParserInfo pr =
  info (providerParser pr <**> helper)
    (  progDesc "Manage model providers (API keys stored in the vault)"
    <> header   "provider — configure and test model providers"
    )

providerParser :: ProviderRuntime -> Parser CommandAction
providerParser pr = hsubparser
  (  command "add"
       (info (addCmd pr <$> provArg)
             (progDesc "Store a provider API key (hidden prompt) in the vault"))
  <> command "login"
       (info (loginCmd pr <$> provArg)
             (progDesc "Log in via OAuth (Claude subscription) and store tokens"))
  <> command "list"
       (info (pure (listCmd pr))
             (progDesc "List known providers and their credential status"))
  <> command "test"
       (info (testCmd pr <$> provArg)
             (progDesc "Run a live round-trip to verify a provider works"))
  <> command "default"
       (info (defaultCmd pr <$> provArg)
             (progDesc "Set the default provider for new sessions"))
  <> command "remove"
       (info (removeCmd pr <$> provArg)
             (progDesc "Remove a provider's stored credential"))
  <> metavar "COMMAND"
  )

provArg :: Parser Text
provArg = T.pack <$> strArgument
  ( metavar "PROVIDER"
  <> help ("Provider id (one of: " <> T.unpack (T.intercalate ", " (map providerLabel knownProviders)) <> ")")
  )

-- Shared guards -------------------------------------------------------------

withVaultHandle :: ProviderRuntime -> ChannelCaps -> (VaultHandle -> IO ()) -> IO ()
withVaultHandle pr caps k = do
  mh <- readIORef (vrHandleRef (prVault pr))
  maybe (ccSend caps "vault not configured — run /vault setup") k mh

withProvider :: ChannelCaps -> Text -> (KnownProvider -> IO ()) -> IO ()
withProvider caps lbl k =
  maybe (ccSend caps (unknownProviderMsg lbl)) k (parseProvider lbl)

unknownProviderMsg :: Text -> Text
unknownProviderMsg lbl =
  "unknown provider: " <> lbl <> " (known: "
    <> T.intercalate ", " (map providerLabel knownProviders) <> ")"

-- Subcommand handlers -------------------------------------------------------

-- | Seed the default provider (if unset) and, only if that provider's
-- section has no default model yet, seed its @[providers.<label>]@
-- @default_model@. Never touches the global @default_model@ key, so a
-- later @/model default@ isn't shadowed by a stale global value.
seedProviderDefaults :: KnownProvider -> RuntimeConfig -> RuntimeConfig
seedProviderDefaults kp fc0 =
  let fc1 = fc0 { rcDefaultProvider = rcDefaultProvider fc0 <|> Just (providerLabel kp) }
      lbl = providerLabel kp
  in if isJust (providerDefaultModel fc1 lbl)
       then fc1
       else upsertProvider lbl (\p -> p { pcDefaultModel = Just (modelText (defaultModelFor kp)) }) fc1

addCmd :: ProviderRuntime -> Text -> CommandAction
addCmd pr lbl = commandAction $ \caps ->
  withProvider caps lbl $ \kp ->
    withVaultHandle pr caps $ \vh ->
      if providerLabel kp == "ollama"
        then addOllama pr caps vh kp
        else do
          val <- ccPromptSecret caps ("API key for " <> providerLabel kp <> ": ")
          res <- vhPut vh (vaultKeyName kp) (TE.encodeUtf8 val)
          case res of
            Left e   -> ccSend caps (vaultErrText e)
            Right () -> do
              saved <- updateRuntimeConfig (prConfigPath pr) (seedProviderDefaults kp)
              case saved of
                Left e   -> ccSend caps ("Stored the API key, but could not update config.toml: " <> e)
                Right () -> ccSend caps ("Stored API key for " <> providerLabel kp <> ".")

-- | Ollama onboarding: prompt for the base URL (blank keeps the default),
-- persist it to config, then prompt for an optional API key (blank => local,
-- nothing stored). Seeds provider/model defaults like the generic path.
addOllama :: ProviderRuntime -> ChannelCaps -> VaultHandle -> KnownProvider -> IO ()
addOllama pr caps vh kp = do
  urlIn <- ccPrompt caps
             (AskPrompt ("Ollama base URL [" <> defaultOllamaBaseUrl <> "] (blank = default): ") [] AkAskHuman)
  let mUrl = if T.null (T.strip urlIn) then Nothing else Just (T.strip urlIn)
  keyIn <- ccPromptSecret caps "Ollama API key (blank for local): "
  keyRes <-
    if T.null keyIn
      then pure (Right ())
      else vhPut vh (vaultKeyName kp) (TE.encodeUtf8 keyIn)
  case keyRes of
    Left e   -> ccSend caps (vaultErrText e)
    Right () -> do
      saved <- updateRuntimeConfig (prConfigPath pr) (seedAll mUrl)
      case saved of
        Left e   -> ccSend caps ("Could not update config.toml: " <> e)
        Right () -> ccSend caps "Configured ollama."
  where
    seedAll mUrl fc =
      let fc' = seedProviderDefaults kp fc
      in case mUrl of
           Nothing -> fc'
           Just u  -> upsertProvider (providerLabel kp) (\p -> p { pcBaseUrl = Just u }) fc'

-- | Set the default provider for new sessions (writes @default_provider@).
-- Only a valid provider label is accepted; no credential or vault is required,
-- so a keyless local provider can be made the default before any key exists.
-- Unlike the @<|>@ seeding on @/provider add@, this reassigns an existing
-- default. The confirmation echoes the provider's resolved default model so it
-- is clear what new sessions will start with.
defaultCmd :: ProviderRuntime -> Text -> CommandAction
defaultCmd pr lbl = commandAction $ \caps ->
  withProvider caps lbl $ \kp -> do
    let plabel = providerLabel kp
    res <- updateRuntimeConfig (prConfigPath pr)
             (\fc -> fc { rcDefaultProvider = Just plabel })
    case res of
      Left e   -> ccSend caps e
      Right () -> do
        eCfg <- loadRuntimeConfig (prConfigPath pr)
        let ModelId m = resolveDefaultModel
                          (either (const Nothing) (`providerDefaultModel` plabel) eCfg)
                          plabel
        ccSend caps
          ("default provider set to " <> plabel <> " (model: " <> m <> ")")

listCmd :: ProviderRuntime -> CommandAction
listCmd pr = commandAction $ \caps ->
  withVaultHandle pr caps $ \vh -> do
    eCfg <- loadRuntimeConfig (prConfigPath pr)
    let cfg = fromRight defaultRuntimeConfig eCfg
        def = rcDefaultProvider cfg
    configured <- configuredProviders (Just vh) cfg
    if null configured
      then ccSend caps "no providers configured — run /provider add <provider>"
      else mapM_ (reportOne caps vh def) configured
  where
    reportOne caps vh def kp = do
      eKey <- vhGet vh (vaultKeyName kp)
      auth <- authLabel vh kp eKey
      readiness <- providerReadinessSegment pr kp
      let mark = if Just (providerLabel kp) == def then " (default)" else ""
      ccSend caps (providerLabel kp <> mark <> " — " <> auth <> readiness)

    authLabel vh kp eKey
      | providerLabel kp == "ollama" =
          pure $ case eKey of
            Right _          -> "auth: api-key"
            Left VaultLocked -> "auth: (vault locked)"
            _                -> "auth: none (local)"
      | otherwise = do
          eOAuth <- vhGet vh anthropicOAuthKey
          pure $ case (eOAuth, eKey) of
            (Right _, _)          -> "auth: oauth"
            (_, Right _)          -> "auth: api-key"
            (Left VaultLocked, _) -> "auth: (vault locked)"
            _                     -> "auth: none"

-- | The readiness segment for @\/provider list@: nothing for a non-Ollama
-- provider, and nothing when the text is empty (design D4: the segment is
-- omitted rather than printed as a stray separator).
--
-- The TUI runs in a /separate process/ and cannot share the gateway's cache, so
-- this reads the inline probe the TUI built for itself (design D6.3). That is
-- why the seam is a value on 'ProviderRuntime' rather than a gateway lookup —
-- and why the tests substitute 'RdPending' there, keeping the suite offline.
providerReadinessSegment :: ProviderRuntime -> KnownProvider -> IO Text
providerReadinessSegment pr kp
  | providerLabel kp /= "ollama" = pure ""
  | otherwise = do
      st <- prOllamaReadiness pr (providerLabel kp)
      let txt = readinessText st
      pure (if T.null txt then "" else " — " <> txt)

-- | OAuth login flow. Anthropic-only for this milestone. Prints the authorize
-- URL, best-effort opens the browser, reads the pasted CODE#STATE, exchanges
-- it for tokens, and stores them in the vault. Tokens are never echoed.
loginCmd :: ProviderRuntime -> Text -> CommandAction
loginCmd pr lbl = commandAction $ \caps ->
  withProvider caps lbl $ \kp ->
    if providerLabel kp /= "anthropic"
      then ccSend caps
             ("OAuth login is only supported for anthropic (got: " <> providerLabel kp <> ")")
      else withVaultHandle pr caps $ \vh -> do
        pkce <- newPkce
        let url = buildAuthorizeUrl pkce
        ccSend caps "Open this URL, approve access, then paste the code shown:"
        ccSend caps url
        openBrowser url
        pasted <- ccPrompt caps (AskPrompt "code: " [] AkAskHuman)
        let (code, state) = parsePastedCode pasted
        eTokens <- exchangeCode (prManager pr) pkce code state
        case eTokens of
          Left e       -> ccSend caps ("login failed: " <> e)
          Right tokens -> do
            res <- vhPut vh anthropicOAuthKey (serializeTokens tokens)
            case res of
              Left e   -> ccSend caps (vaultErrText e)
              Right () -> do
                saved <- updateRuntimeConfig (prConfigPath pr) (seedProviderDefaults kp)
                case saved of
                  Left e   -> ccSend caps ("Logged in, but could not update config.toml: " <> e)
                  Right () -> ccSend caps ("Logged in to " <> providerLabel kp <> " via OAuth.")

-- | Best-effort browser open; failure is silently ignored (headless-friendly).
openBrowser :: Text -> IO ()
openBrowser url = do
  let opener = if os == "darwin" then "open" else "xdg-open"
  _ <- try @SomeException (callProcess opener [T.unpack url])
  pure ()

testCmd :: ProviderRuntime -> Text -> CommandAction
testCmd pr lbl = commandAction $ \caps ->
  withProvider caps lbl $ \kp ->
    withVaultHandle pr caps $ \vh -> do
      eCfg <- loadRuntimeConfig (prConfigPath pr)
      let cfg     = fromRight defaultRuntimeConfig eCfg
          canonLbl = providerLabel kp
          model = case eCfg of
            Right c -> resolveDefaultModel (providerDefaultModel c canonLbl) canonLbl
            Left _  -> defaultModelFor kp
      eProv <- resolveProvider (Just vh) (prManager pr) cfg kp model (prCallCounter pr)
      case eProv of
        Left e   -> ccSend caps (formatTestResult (providerLabel kp) (Left e))
        Right sp -> do
          r <- completeSome sp (pingRequest model) :: IO (Either Text CompletionResponse)
          ccSend caps (formatTestResult (providerLabel kp) r)

removeCmd :: ProviderRuntime -> Text -> CommandAction
removeCmd pr lbl = commandAction $ \caps ->
  withProvider caps lbl $ \kp ->
    withVaultHandle pr caps $ \vh -> do
      r1 <- deleteIfPresent vh (vaultKeyName kp)
      r2 <- deleteIfPresent vh anthropicOAuthKey
      case (r1, r2) of
        (Left e, _) -> ccSend caps (vaultErrText e)
        (_, Left e) -> ccSend caps (vaultErrText e)
        _           -> do
          saved <- updateRuntimeConfig (prConfigPath pr) (clearDefault kp)
          case saved of
            Left e   -> ccSend caps ("Removed the credentials, but could not update config.toml: " <> e)
            Right () -> ccSend caps ("Removed credentials for " <> providerLabel kp <> ".")
  where
    -- | Delete a key; a missing key is not an error.
    deleteIfPresent vh k = do
      res <- vhDelete vh k
      pure $ case res of
        Left (VaultKeyNotFound _) -> Right ()
        other                     -> other
    clearDefault kp fc
      | rcDefaultProvider fc == Just (providerLabel kp) =
          fc { rcDefaultProvider = Nothing, rcDefaultModel = Nothing }
      | otherwise = fc

modelText :: ModelId -> Text
modelText (ModelId t) = t

-- | Resolve the active session's provider from the vault, or explain why
-- not. Key bytes never surface: 'resolveProvider' returns an opaque
-- 'SomeProvider'. Reads the session's 'smProvider'/'smModel'; the base URL is
-- resolved per-provider inside 'resolveProvider' from the runtime config (each
-- provider reads its OWN @[providers.&lt;label&gt;]@ section).
resolveSessionProvider
  :: ProviderRuntime -> SessionMeta -> IO (Either Text (SomeProvider, ModelId))
resolveSessionProvider pr meta = do
  eCfg <- loadRuntimeConfig (prConfigPath pr)
  let cfg   = fromRight defaultRuntimeConfig eCfg
      name  = smProvider meta
      model = ModelId (smModel meta)
  if isNothing (parseProvider name) && name `notElem` customProviderNames cfg
    then pure (Left ("unknown provider in session: " <> name))
    else do
      mh <- readIORef (vrHandleRef (prVault pr))
      fmap (fmap (, model)) (resolveProviderByName mh (prManager pr) cfg name model (prCallCounter pr))

-- | Resolve a provider+model from explicit labels (for AGENT_START, which
-- builds a fresh AgentEnv from a def rather than the active session).
resolveDefProvider
  :: ProviderRuntime -> Text -> ModelId -> IO (Either Text (SomeProvider, ModelId))
resolveDefProvider pr name model = do
  eCfg <- loadRuntimeConfig (prConfigPath pr)
  let cfg = fromRight defaultRuntimeConfig eCfg
  if isNothing (parseProvider name) && name `notElem` customProviderNames cfg
    then pure (Left ("unknown provider in agent def: " <> name))
    else do
      mh <- readIORef (vrHandleRef (prVault pr))
      fmap (fmap (, model)) (resolveProviderByName mh (prManager pr) cfg name model (prCallCounter pr))
