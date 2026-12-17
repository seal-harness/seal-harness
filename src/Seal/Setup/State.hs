{-# LANGUAGE OverloadedStrings #-}
-- | The first-run setup state: what the wizard must show, computed from files
-- on disk plus the live vault handle.
--
-- == Two rules this module exists to enforce
--
-- 1. /Never/ treat @vsLocked@ as a readiness signal on its own. A
--    @per_access@ vault never populates the in-memory cache (every read goes
--    to disk), so a perfectly working vault reports @vsLocked = True@
--    forever. Only @startup@ mode can be genuinely locked in-process, and
--    @reopen@ (which calls @vhUnlock@) is the in-product fix.
-- 2. /Never/ decrypt while merely rendering the wizard. For a YubiKey vault,
--    probing credentials means a physical touch, so the provider step is
--    config-only there (§5.2); the explicit Test button is where a touch is
--    allowed to happen.
--
-- Every 'SetupStep' detail is path-free: tilde form at most, no absolute path,
-- no secret, no credential value. This module imports no vault read function
-- beyond 'VaultStatus' — it cannot leak vault contents because it cannot read
-- them.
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

-- | The three states a wizard row can be in. There is deliberately no
-- @StepSkipped@: the gate is blocking (operator decision), so "done" and
-- "not done" are the only outcomes a required step can have.
data StepStatus = StepReady | StepPending | StepBlocked
  deriving stock (Eq, Show)

data SetupStep = SetupStep
  { stId       :: Text
  , stRequired :: Bool
  , stStatus   :: StepStatus
  , stCode     :: Text
    -- ^ One fixed word per state of the step, so a page can word it itself.
  , stDetail   :: Maybe Text
    -- ^ Path-free: tilde form at most. Never a secret or a credential value.
  , stActions  :: [Text]
    -- ^ @create@ | @resume@ | @reopen@ | @recheck@ | @configure@ |
    -- @use-key@ | @start-over@. @configure@ renders no action-bar button (the
    -- provider step has its own inline form); the rest map to buttons.
  } deriving stock (Eq, Show)

-- | One row of the provider step's list. Carried on 'SetupState' so the
-- provider step renders without a second call to @GET \/api\/providers\/all@
-- (which decrypts once per provider name).
data ProviderCard = ProviderCard
  { pcId           :: Text
  , pcLabel        :: Text
  , pcConfigured   :: Bool
  , pcIsDefault    :: Bool
  , pcDefaultModel :: Maybe Text
  , pcModels      :: [Text]
    -- ^ The operator's frequently-used models for this provider. Offered as
    -- suggestions by the new-tab model combobox.
  , pcRequiresBaseUrl :: Bool
    -- ^ True for providers with no built-in endpoint (the generic
    -- OpenAI-compatible option): the wizard must collect the URL, and the
    -- backend refuses to use the provider without one. Server-driven so the
    -- wizard never has to know which provider is which.
  , pcRequiresName :: Bool
    -- ^ True for the generic OpenAI-compatible option: each instance needs its
    -- own unique name, which becomes the config key and the vault-key stem.
  , pcReadiness :: Maybe OllamaReadiness
    -- ^ The observed readiness of Ollama, or 'Nothing' for every other
    -- provider. Ollama-only by design: the remote HTTPS providers' config plus
    -- credential genuinely is their whole story (design D1).
  , pcModel :: Text
    -- ^ The model a new session would use with this provider: its configured
    -- default model, else the provider's built-in one.
  , pcAddress :: Maybe Text
    -- ^ The address configured for this provider, when one is.
  } deriving stock (Eq, Show)

-- | The one-time local-execution record, as the wizard shows it.
data LocalExecution = LocalExecution
  { leRecorded :: Bool
    -- ^ The marker @local_execution_recorded@ is on disk: the choice was made
    -- once and the route refuses to change it again.
  , leAllow    :: Bool
    -- ^ @allow_localhost@ in force now (True when the section is absent).
  } deriving stock (Eq, Show)

data SetupState = SetupState
  { ssRequiredComplete :: Bool
  , ssSteps            :: [SetupStep]
  , ssProviders        :: [ProviderCard]
  , ssMachineCount     :: Int
    -- ^ Machines registered in @machines.toml@ (never counting @local@).
  , ssReachedMachines  :: Int
    -- ^ Machines a Test connection actually reached ('reachedMachines').
  , ssMachinesUnreadable :: Bool
  , ssLocalExecution   :: LocalExecution
  , ssHardenedBuild    :: Bool
  } deriving stock (Eq, Show)

-- | Everything 'deriveSetupState' needs, as values.
--
-- The two @stat@ results ('siVaultFileExists', 'siIdentityReadable') are
-- inputs rather than seams, so classification is testable without a
-- filesystem; the caller does the two @stat@ calls against 'siPaths'.
data SetupInputs = SetupInputs
  { siPaths              :: SealPaths
  , siRuntime            :: RuntimeConfig
  , siSecurity           :: SecurityConfig
  , siSecurityProblem    :: Maybe Text
    -- ^ 'Just' a summary when @security.toml@ exists but does not parse.
    -- 'Nothing' when it parsed (or was absent, in which case 'siSecurity' is
    -- 'defaultSecurityConfig').
  , siHandle             :: Maybe VaultHandle
  , siVaultFileExists    :: Bool
  , siIdentityReadable   :: Maybe Bool
    -- ^ 'Nothing' = no identity recorded; @Just False@ = recorded but not a
    -- readable regular file.
  , siKeyOpensVault      :: Maybe Bool
    -- ^ Does the recorded identity decrypt the vault file? 'Nothing' = not
    -- determined (no key, no vault file, or a YubiKey whose probe would need a
    -- touch); @Just False@ = readable key that does not open this file. This is
    -- the fact #431 was missing: the other three vault inputs are proxies.
  , siHome               :: FilePath
    -- ^ The user's home directory, the base for the tilde form a detail may
    -- show. 'emptySetupInputs' guesses it as the seal home's parent, which is
    -- exactly right for the default @~/.seal@ layout; the handler can override
    -- it with the real home directory.
  , siConfiguredProviders :: IO [KnownProvider]
    -- ^ The @adProviders@ seam. Never invoked for a YubiKey vault.
  , siOllamaReadiness :: OllamaReadiness
    -- ^ The observed readiness, read once per 'deriveSetupState' so
    -- 'classifyProvider' and 'providerCards' see the same value. A value, not
    -- an action: 'deriveSetupState' is already in 'IO', and threading a value
    -- keeps 'providerCards' pure. The stub default is 'RdPending', so no
    -- existing test touches the network.
  , siRepoCount :: Int
    -- ^ How many repositories @repos.toml@ holds. Read by the handler from the
    -- existing 'RepoRegistryHandle'; 0 in 'emptySetupInputs'. A count, not the
    -- list: this module stays pure and cannot leak a repository's URL.
  , siRepoProblem :: Bool
    -- ^ True when the registry could not be read at all — unparseable, or an
    -- IO failure — so the step says "cannot be read" rather than falsely
    -- saying "none yet". A flag, not a summary: a toml parse error can embed a
    -- source line, and the advice is the same either way.
  , siMachineCount :: Int
    -- ^ Machines registered in @machines.toml@ (never counting the implicit
    -- @local@). The step's Ready/Pending and the completion row count this.
  , siReachedMachines :: Int
    -- ^ Machines a Test connection reached ('reachedMachines'). The only fact
    -- that lets the local-execution choice be turned off.
  , siMachinesUnreadable :: Bool
    -- ^ @machines.toml@ could not be decoded.
  , siLocalExecutionRecorded :: Bool
    -- ^ The marker in @security.toml@: the choice was recorded once.
  , siAllowLocalhost :: Bool
    -- ^ @allow_localhost@ in force now.
  , siHardenedBuild :: Bool
    -- ^ @-f remote-only-untrusted@: no local executor exists.
  }

-- | An "empty install": no config files on disk, no handle, no vault, no
-- provider probing. The base a handler overrides field by field.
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

-- | The whole state. 'ssSteps' order is the wizard's order: vault first.
deriveSetupState :: SetupInputs -> IO SetupState
deriveSetupState inputs = do
  vault <- classifyVault inputs
  configured <- configuredProviderIds inputs
  let readiness = siOllamaReadiness inputs
      provider = classifyProvider inputs configured readiness
      repository = classifyRepository inputs
      machines = classifyMachines inputs
      -- The wizard's order: the machine step is the fourth page, the
      -- repository the fifth (both optional, so neither gates completion).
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

-- ---------------------------------------------------------------------------
-- Vault step (design §5.1, ordered by terminality)
-- ---------------------------------------------------------------------------

classifyVault :: SetupInputs -> IO SetupStep
classifyVault inputs
  -- V0: the file exists but does not decode. Never attempt a write; the
  -- runtime case is "boot refused, then a later edit broke it".
  | Just summary <- siSecurityProblem inputs =
      pure (blockedVault "settings_unreadable"
        ("security.toml could not be parsed (" <> summary
          <> "). Fix or restore it, then Re-check.")
        ["recheck"])
  -- V1: an orphan vault file. Precedes the identity check on purpose: when
  -- both are wrong the operator must attach a key first, and the reverse order
  -- would give advice that cannot fix the blocker.
  | siVaultFileExists inputs, isNothing recipient =
      pure (blockedVault "vault_file_without_key" (orphanDetail inputs)
        ["use-key", "start-over", "recheck"])
  -- V2a: the recorded identity cannot be read. The old card offered only
  -- "Check again", which cannot change anything; every blocked vault state now
  -- offers at least one action that can.
  | isJust recipient, Just False <- siIdentityReadable inputs =
      pure (blockedVault "key_file_unreadable" (identityDetail inputs)
        (["use-key"] <> ["start-over" | siVaultFileExists inputs] <> ["recheck"]))
  -- V2b: the identity is readable but does not open the vault file. Reporting
  -- this as "ready" was #431: every proxy passed while the one fact that
  -- matters failed.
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
      -- V3: startup mode, handle present, genuinely locked.
      | hasHandle, startupMode, locked =
          blockedVault "vault_locked"
            "The vault is locked (mode: `startup`). Reopen it here, or run \
            \`/vault unlock` in `seal tui`."
            ["reopen", "recheck"]
      -- V4: configured on disk but no handle in this process.
      | isJust recipient, vaultExists, not hasHandle =
          blockedVault "vault_not_open"
            "The vault is configured but not open in this process." ["reopen"]
      -- V5: key recorded, no vault file — one click from done.
      | isJust recipient, not vaultExists =
          pendingVault "vault_unfinished"
            "Finish creating the vault (a key is already recorded)." ["resume"]
      -- V6: open, on disk, identity readable, and not genuinely locked.
      | hasHandle, vaultExists, not (startupMode && locked) =
          readyVault "vault_open" ("Key type: `" <> fromMaybe "unknown" (scVaultKeyType security) <> "`.")
      -- Nothing recorded, no vault file: the clean first run.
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

-- ---------------------------------------------------------------------------
-- Provider step (design §5.2)
-- ---------------------------------------------------------------------------

-- | Which provider ids count as configured. For a YubiKey vault this is
-- config-only (@[providers.*]@ sections), because asking the vault would
-- decrypt — and a decrypt on a YubiKey identity means a physical touch.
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
      -- P1
      | isYubiKeyVault inputs || Set.member label configured ->
          readyProvider "provider_ready" (withReadinessNote label (providerDetailText inputs label))
      -- P2
      | otherwise ->
          pendingProvider "provider_needs_key" ("Add credentials for " <> label <> ".") ["configure"]
    Nothing
      -- P3
      | not (Set.null configured) ->
          pendingProvider "provider_not_chosen" "Choose which provider new sessions should use." ["configure"]
      -- P4
      | otherwise ->
          pendingProvider "no_provider"
            "Add an LLM provider: Anthropic, OpenAI, Ollama (local), \
            \Ollama Cloud, OpenRouter, or a self-hosted OpenAI-compatible endpoint."
            ["configure"]
  where
    -- Design D8: the "not ready yet" sentence is appended to the existing
    -- detail, never replacing it, and only for the three states that genuinely
    -- mean "Ollama is present in config but not usable yet".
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

-- | The model a session would actually use: the global default, else the
-- provider's configured default, else the provider's hardcoded default. A
-- custom OpenAI-compatible instance falls back to that implementation's
-- default.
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

-- | The card's display name. Branding is explicit rather than derived: a
-- mechanical capitalise turns @openrouter@ into "Openrouter".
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

-- ---------------------------------------------------------------------------
-- Repository step (optional — design §1.1)
-- ---------------------------------------------------------------------------

-- | The optional repository step. It is never 'stRequired', so
-- 'ssRequiredComplete' short-circuits on @not . stRequired@ and a 'StepBlocked'
-- row here can never trap a first-run operator in the wizard: a corrupt
-- @repos.toml@ is a Settings problem, and the page offers the fix without
-- demanding it.
--
-- Order matters: an unreadable registry is reported before the count, because
-- a count taken from a file that did not parse is not a fact.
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

-- ---------------------------------------------------------------------------
-- Machines step (optional — design §2.1)
-- ---------------------------------------------------------------------------

-- | The optional machine step. Never 'stRequired': it can never gate the
-- wizard. M1/M2 count REGISTERED machines, matching the repository row; the
-- "reached" count is a separate fact the page uses for the local-execution
-- choice and the completion row reports both.
--
-- Order matters: an unreadable file is reported before the count.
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

-- ---------------------------------------------------------------------------
-- Constructors
-- ---------------------------------------------------------------------------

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
