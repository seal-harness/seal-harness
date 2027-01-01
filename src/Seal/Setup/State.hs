{-# LANGUAGE OverloadedStrings #-}
module Seal.Setup.State
  ( StepStatus (..)
  , SetupStep (..)
  , ProviderCard (..)
  , LocalExecution (..)
  , SetupState (..)
  , SetupInputs (..)
  , emptySetupInputs
  , deriveSetupState
  ) where

import Data.List (stripPrefix)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import System.FilePath (takeDirectory, takeFileName)

import Seal.Config.File
  ( RuntimeConfig (..), defaultRuntimeConfig, providerBaseUrl, providerDefaultModel, providerModels )
import Seal.Config.Paths (SealPaths (..), vaultFilePath)
import Seal.Config.Security (SecurityConfig (..), defaultSecurityConfig)
import Seal.Core.Types (ModelId (..))
import Seal.Providers.OllamaReadiness (OllamaReadiness (..))
import Seal.Providers.Registry
  ( KnownProvider (..), knownProviders, providerLabel
  , providerRequiresBaseUrl, providerRequiresName
  , configuredCustomProviderNames, resolveDefaultModelForName )
import Seal.Security.Vault (VaultHandle (vhStatus), VaultStatus (..))

data StepStatus = StepReady | StepPending | StepBlocked
  deriving stock (Eq, Show)

data SetupStep = SetupStep
  { stId       :: Text
  , stRequired :: Bool
  , stStatus   :: StepStatus
  , stCode     :: Text
  , stDetail   :: Maybe Text
  , stActions  :: [Text]
  } deriving stock (Eq, Show)

data ProviderCard = ProviderCard
  { pcId           :: Text
  , pcLabel        :: Text
  , pcConfigured   :: Bool
  , pcIsDefault    :: Bool
  , pcDefaultModel :: Maybe Text
  , pcModels      :: [Text]
  , pcRequiresBaseUrl :: Bool
  , pcRequiresName :: Bool
  , pcReadiness :: Maybe OllamaReadiness
  , pcModel :: Text
  , pcAddress :: Maybe Text
  } deriving stock (Eq, Show)

data LocalExecution = LocalExecution
  { leRecorded :: Bool
  , leAllow    :: Bool
  } deriving stock (Eq, Show)

data SetupState = SetupState
  { ssRequiredComplete :: Bool
  , ssSteps            :: [SetupStep]
  , ssProviders        :: [ProviderCard]
  , ssMachineCount     :: Int
  , ssReachedMachines  :: Int
  , ssMachinesUnreadable :: Bool
  , ssLocalExecution   :: LocalExecution
  , ssHardenedBuild    :: Bool
  } deriving stock (Eq, Show)

data SetupInputs = SetupInputs
  { siPaths              :: SealPaths
  , siRuntime            :: RuntimeConfig
  , siSecurity           :: SecurityConfig
  , siSecurityProblem    :: Maybe Text
  , siHandle             :: Maybe VaultHandle
  , siVaultFileExists    :: Bool
  , siIdentityReadable   :: Maybe Bool
  , siKeyOpensVault      :: Maybe Bool
  , siHome               :: FilePath
  , siConfiguredProviders :: IO [KnownProvider]
  , siOllamaReadiness :: OllamaReadiness
  , siRepoCount :: Int
  , siRepoProblem :: Bool
  , siMachineCount :: Int
  , siReachedMachines :: Int
  , siMachinesUnreadable :: Bool
  , siLocalExecutionRecorded :: Bool
  , siAllowLocalhost :: Bool
  , siHardenedBuild :: Bool
  }

emptySetupInputs :: SealPaths -> SetupInputs
emptySetupInputs paths = SetupInputs
  { siPaths = paths
  , siRuntime = defaultRuntimeConfig
  , siSecurity = defaultSecurityConfig
  , siSecurityProblem = Nothing
  , siHandle = Nothing
  , siVaultFileExists = False
  , siIdentityReadable = Nothing
  , siKeyOpensVault = Nothing
  , siRepoCount = 0
  , siRepoProblem = False
  , siMachineCount = 0
  , siReachedMachines = 0
  , siMachinesUnreadable = False
  , siLocalExecutionRecorded = False
  , siAllowLocalhost = True
  , siHardenedBuild = False
  , siConfiguredProviders = pure []
  , siOllamaReadiness = RdPending
  , siHome = takeDirectory (spHome paths)
  }

deriveSetupState :: SetupInputs -> IO SetupState
deriveSetupState inputs = do
  vault <- classifyVault inputs
  configured <- configuredProviderIds inputs
  let readiness = siOllamaReadiness inputs
      provider = classifyProvider inputs configured readiness
      repository = classifyRepository inputs
      machines = classifyMachines inputs
      steps = [vault, provider, machines, repository]
  pure SetupState
    { ssRequiredComplete = all isSatisfied steps
    , ssSteps = steps
    , ssProviders = providerCards inputs configured readiness
    , ssMachineCount = siMachineCount inputs
    , ssReachedMachines = siReachedMachines inputs
    , ssMachinesUnreadable = siMachinesUnreadable inputs
    , ssLocalExecution = LocalExecution
        { leRecorded = siLocalExecutionRecorded inputs
        , leAllow = siAllowLocalhost inputs }
    , ssHardenedBuild = siHardenedBuild inputs
    }
  where
    -- A future non-required step (chat channels) must not be able to block the
    -- gate by accident: only required steps constrain completion.
    isSatisfied step = not (stRequired step) || stStatus step == StepReady

classifyVault :: SetupInputs -> IO SetupStep
classifyVault inputs
  | Just summary <- siSecurityProblem inputs =
      pure (blockedVault "settings_unreadable"
        ("security.toml could not be parsed (" <> summary
          <> "). Fix or restore it, then Re-check.")
        ["recheck"])
  | siVaultFileExists inputs, isNothing recipient =
      pure (blockedVault "vault_file_without_key" (orphanDetail inputs)
        ["use-key", "start-over", "recheck"])
  | isJust recipient, Just False <- siIdentityReadable inputs =
      pure (blockedVault "key_file_unreadable" (identityDetail inputs)
        (["use-key"] <> ["start-over" | siVaultFileExists inputs] <> ["recheck"]))
  | isJust recipient, Just False <- siKeyOpensVault inputs =
      pure (blockedVault "key_no_match" (keyMismatchDetail inputs)
        ["use-key", "start-over"])
  | otherwise = do
      locked <- handleLocked (siHandle inputs)
      pure (classifyWith locked)
  where
    security = siSecurity inputs
    recipient = scVaultRecipient security
    startupMode = scVaultUnlock security == Just "startup"
    hasHandle = isJust (siHandle inputs)
    vaultExists = siVaultFileExists inputs

    classifyWith locked
      | hasHandle, startupMode, locked =
          blockedVault "vault_locked"
            "The vault is locked (mode: `startup`). Reopen it here, or run \
            \`/vault unlock` in `seal tui`."
            ["reopen", "recheck"]
      | isJust recipient, vaultExists, not hasHandle =
          blockedVault "vault_not_open"
            "The vault is configured but not open in this process." ["reopen"]
      | isJust recipient, not vaultExists =
          pendingVault "vault_unfinished"
            "Finish creating the vault (a key is already recorded)." ["resume"]
      | hasHandle, vaultExists, not (startupMode && locked) =
          readyVault "vault_open" ("Key type: `" <> fromMaybe "unknown" (scVaultKeyType security) <> "`.")
      | otherwise =
          pendingVault "no_vault" "Create an encrypted vault for API keys and tokens." ["create"]

handleLocked :: Maybe VaultHandle -> IO Bool
handleLocked Nothing = pure False
handleLocked (Just handle) = vsLocked <$> vhStatus handle

orphanDetail :: SetupInputs -> Text
orphanDetail inputs =
  "A vault file exists at " <> displayPath inputs (configuredVaultPath inputs)
    <> " but no key is recorded. Run `seal tui`, then `/vault setup` to attach \
       \a key, then Re-check."

identityDetail :: SetupInputs -> Text
identityDetail inputs =
  "security.toml names `" <> identityBasename inputs <> "`, which cannot be \
  \read. Fix ~/.seal/security.toml or re-run `/vault setup` in `seal tui`, \
  \then Re-check."

keyMismatchDetail :: SetupInputs -> Text
keyMismatchDetail _inputs =
  "The key recorded in ~/.seal/security.toml is readable, but it does not open \
  \the vault file on this machine. Use the key this vault was made with, or \
  \start this vault over."

identityBasename :: SetupInputs -> Text
identityBasename inputs = case scVaultIdentity (siSecurity inputs) of
  Nothing -> "the identity file"
  Just raw -> T.pack (takeFileName (T.unpack raw))

configuredVaultPath :: SetupInputs -> FilePath
configuredVaultPath inputs =
  maybe (vaultFilePath (siPaths inputs)) T.unpack (scVaultPath (siSecurity inputs))

-- | Render a path for a detail. Tilde form when it is under the user's home
-- (@~/.seal/config/vault/vault.age@); otherwise the file name alone. A detail
-- must never carry an absolute path (design §5.1), so an unusual @SEAL_HOME@
-- loses the location rather than disclosing it.
displayPath :: SetupInputs -> FilePath -> Text
displayPath inputs path = case stripPrefix (siHome inputs <> "/") path of
  Just rest -> "~/" <> T.pack rest
  Nothing   -> T.pack (takeFileName path)

configuredProviderIds :: SetupInputs -> IO (Set Text)
configuredProviderIds inputs
  | isYubiKeyVault inputs =
      pure (Set.fromList (Map.keys (rcProviders (siRuntime inputs))))
  | otherwise = do
      builtins <- map providerLabel <$> siConfiguredProviders inputs
      customs <- configuredCustomProviderNames (siHandle inputs) (siRuntime inputs)
      pure (Set.fromList (builtins <> customs))

classifyProvider :: SetupInputs -> Set Text -> OllamaReadiness -> SetupStep
classifyProvider inputs configured readiness =
  case rcDefaultProvider (siRuntime inputs) of
    Just label
      | isYubiKeyVault inputs || Set.member label configured ->
          readyProvider "provider_ready" (withReadinessNote label (providerDetailText inputs label))
      | otherwise ->
          pendingProvider "provider_needs_key" ("Add credentials for " <> label <> ".") ["configure"]
    Nothing
      | not (Set.null configured) ->
          pendingProvider "provider_not_chosen" "Choose which provider new sessions should use." ["configure"]
      | otherwise ->
          pendingProvider "no_provider"
            "Add an LLM provider: Anthropic, OpenAI, Ollama (local), \
            \Ollama Cloud, OpenRouter, or a self-hosted OpenAI-compatible endpoint."
            ["configure"]
  where
    withReadinessNote label detail
      | label == "ollama" && notReady readiness = detail <> " " <> notReadySentence
      | otherwise = detail

providerDetailText :: SetupInputs -> Text -> Text
providerDetailText inputs label = label <> " · " <> modelFor inputs label

notReadySentence :: Text
notReadySentence =
  "Ollama is not ready yet; you can continue and start it later."

-- | The narrow set from design D8. The exclusions are deliberate:
--
-- * 'RdPending' — first paint has no probe result, so claiming "not ready"
--   would be wrong in the common cold-start path (the stub default).
-- * 'RdCloud' — an @ollama.com@ endpoint is not probed, so it is not "not ready".
-- * 'RdNoFittingModel' — advisory by D5.4; turning it into a verdict is exactly
--   the error the design forbids.
-- * 'RdUnknown' — we do not know, so we make no claim.
-- * 'RdReady' — ready.
notReady :: OllamaReadiness -> Bool
notReady st = st `elem` [RdNotInstalled, RdNotRunning, RdNoModels]

modelFor :: SetupInputs -> Text -> Text
modelFor inputs label =
  case rcDefaultModel (siRuntime inputs) of
    Just m -> m
    Nothing ->
      let ModelId m = resolveDefaultModelForName (siRuntime inputs) label
      in m

providerCards :: SetupInputs -> Set Text -> OllamaReadiness -> [ProviderCard]
providerCards inputs configured readiness =
  [ ProviderCard
      { pcId = providerLabel known
      , pcLabel = providerDisplayName known
      , pcConfigured = Set.member (providerLabel known) configured
      , pcIsDefault = rcDefaultProvider (siRuntime inputs) == Just (providerLabel known)
      , pcDefaultModel = providerDefaultModel (siRuntime inputs) (providerLabel known)
      , pcModels = providerModels (siRuntime inputs) (providerLabel known)
      , pcRequiresBaseUrl = providerRequiresBaseUrl known
      , pcRequiresName = providerRequiresName known
      , pcReadiness = case known of
          OllamaProvider -> Just readiness
          _ -> Nothing
      , pcModel = let ModelId m = resolveDefaultModelForName (siRuntime inputs) (providerLabel known) in m
      , pcAddress = providerBaseUrl (siRuntime inputs) (providerLabel known)
      }
  | known <- knownProviders
  ]

providerDisplayName :: KnownProvider -> Text
providerDisplayName known = case known of
  AnthropicProvider  -> "Anthropic"
  OllamaProvider     -> "Ollama"
  OllamaCloudProvider -> "Ollama Cloud"
  OpenRouterProvider -> "OpenRouter"
  OpenAIProvider     -> "OpenAI"
  OpenAICompatibleProvider -> "OpenAI-compatible"

isYubiKeyVault :: SetupInputs -> Bool
isYubiKeyVault inputs = scVaultKeyType (siSecurity inputs) == Just "yubikey"

classifyRepository :: SetupInputs -> SetupStep
classifyRepository inputs
  | siRepoProblem inputs =
      repoStep StepBlocked "repositories_unreadable"
        "Seal could not read its list of repositories. This is fixed in a \
        \terminal: run `seal repo list` to see the problem. Optional: press \
        \Not now to finish setup."
        ["recheck"]
  | siRepoCount inputs > 0 =
      repoStep StepReady "repository_set_up" "Set up." []
  | otherwise =
      repoStep StepPending "no_repository"
        "Optional: add a GitHub repository so sessions can clone it. You can \
        \do this later in Settings."
        ["configure"]
  where
    repoStep status code detail =
      SetupStep repositoryStepId False status code (Just detail)

classifyMachines :: SetupInputs -> SetupStep
classifyMachines inputs
  | siMachinesUnreadable inputs =
      machineStep StepBlocked "machines_unreadable"
        "Seal could not read its list of machines. Fix it in a terminal: edit \
        \~/.seal/machines.toml. Optional: press Not now to finish setup."
        ["recheck"]
  | siMachineCount inputs > 0 =
      machineStep StepReady "machines_set_up" "Set up." []
  | otherwise =
      machineStep StepPending "no_machines"
        "Optional: add a remote machine for sessions to run on. You can do \
        \this later in Settings."
        ["configure"]
  where
    machineStep status code detail actions = SetupStep
      { stId       = machineStepId
      , stRequired = False
      , stStatus   = status
      , stCode     = code
      , stDetail   = Just detail
      , stActions  = actions
      }

vaultStepId, providerStepId, repositoryStepId, machineStepId :: Text
vaultStepId = "vault"
providerStepId = "provider"
repositoryStepId = "repository"
machineStepId = "machines"

readyVault :: Text -> Text -> SetupStep
readyVault code detail = SetupStep vaultStepId True StepReady code (Just detail) []

pendingVault :: Text -> Text -> [Text] -> SetupStep
pendingVault code detail = SetupStep vaultStepId True StepPending code (Just detail)

blockedVault :: Text -> Text -> [Text] -> SetupStep
blockedVault code detail = SetupStep vaultStepId True StepBlocked code (Just detail)

readyProvider :: Text -> Text -> SetupStep
readyProvider code detail = SetupStep providerStepId True StepReady code (Just detail) []

pendingProvider :: Text -> Text -> [Text] -> SetupStep
pendingProvider code detail = SetupStep providerStepId True StepPending code (Just detail)
