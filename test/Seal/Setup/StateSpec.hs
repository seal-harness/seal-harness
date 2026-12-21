{-# LANGUAGE OverloadedStrings #-}
-- | WU2 tests (plan rev 3, tests 1–18): the setup state model.
--
-- The rows under test are design §5.1 (V0–V6) and §5.2 (P1–P4). Two
-- properties matter more than any individual row:
--
-- * @vsLocked@ is never a readiness signal on its own — a @per_access@ vault
--   reports locked forever and must still be Ready (test 6);
-- * a YubiKey vault never probes the vault for provider credentials, because
--   that would mean a physical touch just to render the wizard (test 14).
module Seal.Setup.StateSpec (spec) where

import Control.Monad (forM_)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, elements, forAll, ioProperty, oneof)

import Seal.Providers.OllamaReadiness (OllamaReadiness (..))
import Seal.Config.File
  ( ProviderConfig (..), RuntimeConfig (..), defaultRuntimeConfig )
import Seal.Config.Paths (SealPaths (..))
import Seal.Config.Security (SecurityConfig (..), defaultSecurityConfig)
import Seal.Providers.Registry (KnownProvider (..))
import Seal.Security.Vault (VaultHandle)
import Seal.Setup.State
  ( LocalExecution (..), ProviderCard (..), SetupInputs (..), SetupState (..)
  , SetupStep (..), StepStatus (..), deriveSetupState, emptySetupInputs )
import Seal.TestHelpers.FakeVault (makeFakeVault, makeLockedVault)

spec :: Spec
spec = describe "Seal.Setup.State" $ do

  describe "vault step" $ do

    it "an empty install reports both steps pending" $ do
      state <- deriveSetupState (emptySetupInputs fakePaths)
      ssRequiredComplete state `shouldBe` False
      -- Vault, provider, and the optional repository step (design R2). The
      -- name of this case stays: only the two REQUIRED steps can be pending
      -- in a way that matters, and the third is deliberate.
      stepStatuses state `shouldBe` [StepPending, StepPending, StepPending, StepPending]
      actionsOf "vault" state `shouldBe` ["create"]

    it "a working vault is ready" $ do
      handle <- makeFakeVault []
      state <- deriveSetupState (workingVault handle)
      stStatus (vaultStep state) `shouldBe` StepReady
      -- V6's detail names the key type, not a secret count.
      stDetail (vaultStep state) `shouldBe` Just "Key type: `x25519`."
      ssRequiredComplete state `shouldBe` False  -- the provider step is not done

    it "an orphan vault file blocks" $ do
      let inputs = (emptySetupInputs fakePaths) { siVaultFileExists = True }
      state <- deriveSetupState inputs
      stStatus (vaultStep state) `shouldBe` StepBlocked
      -- Never only "recheck": that cannot change an orphan's outcome.
      stActions (vaultStep state) `shouldBe` ["use-key", "start-over", "recheck"]
      let detail = fromMaybe "" (stDetail (vaultStep state))
      detail `shouldSatisfy` T.isInfixOf "~/.seal/config/vault/vault.age"
      -- Path-free: the absolute home never appears in a detail.
      detail `shouldSatisfy` (not . T.isInfixOf "/home/alice")
      -- ...and it must not tell the operator to delete anything.
      detail `shouldSatisfy` (not . T.isInfixOf "rm ")

    it "an unreadable identity blocks even when a handle exists" $ do
      handle <- makeFakeVault []
      let inputs = (workingVault handle) { siIdentityReadable = Just False }
      state <- deriveSetupState inputs
      stStatus (vaultStep state) `shouldBe` StepBlocked
      stActions (vaultStep state) `shouldBe` ["use-key", "start-over", "recheck"]
      fromMaybe "" (stDetail (vaultStep state))
        `shouldSatisfy` T.isInfixOf "default.identity"

    -- #431: three passing proxies used to be enough. A readable key that does
    -- not decrypt the file must block, with a way out.
    it "a readable key that does not open the vault file is blocked, never ready" $ do
      handle <- makeFakeVault []
      let inputs = (workingVault handle) { siKeyOpensVault = Just False }
      state <- deriveSetupState inputs
      stStatus (vaultStep state) `shouldBe` StepBlocked
      stCode (vaultStep state) `shouldBe` "key_no_match"
      stActions (vaultStep state) `shouldBe` ["use-key", "start-over"]
      fromMaybe "" (stDetail (vaultStep state))
        `shouldSatisfy` T.isInfixOf "does not open"

    it "a key that opens the vault file is ready" $ do
      handle <- makeFakeVault []
      state <- deriveSetupState (workingVault handle) { siKeyOpensVault = Just True }
      stStatus (vaultStep state) `shouldBe` StepReady

    it "no blocked vault state offers only Check again" $ do
      handle <- makeFakeVault []
      let variants =
            [ (emptySetupInputs fakePaths) { siVaultFileExists = True }
            , (workingVault handle) { siIdentityReadable = Just False }
            , (workingVault handle) { siKeyOpensVault = Just False }
            , configuredOnDisk { siHandle = Nothing }
            ]
      forM_ variants $ \inputs -> do
        state <- deriveSetupState inputs
        stStatus (vaultStep state) `shouldBe` StepBlocked
        stActions (vaultStep state) `shouldSatisfy` (/= ["recheck"])

    it "startup-mode locked is blocked" $ do
      handle <- makeLockedVault
      state <- deriveSetupState (withUnlock "startup" (workingVault handle))
      stStatus (vaultStep state) `shouldBe` StepBlocked
      stActions (vaultStep state) `shouldBe` ["reopen", "recheck"]

    it "on_demand and per_access are ready" $ do
      unlocked <- makeFakeVault []
      lockedLooking <- makeLockedVault
      onDemand <- deriveSetupState (withUnlock "on_demand" (workingVault unlocked))
      stStatus (vaultStep onDemand) `shouldBe` StepReady
      -- per_access never populates the cache, so vsLocked is True forever.
      -- Readiness must come from the mode, not from that flag.
      perAccess <- deriveSetupState (withUnlock "per_access" (workingVault lockedLooking))
      stStatus (vaultStep perAccess) `shouldBe` StepReady

    it "configured-but-not-open offers reopen" $ do
      let inputs = configuredOnDisk { siHandle = Nothing }
      state <- deriveSetupState inputs
      stStatus (vaultStep state) `shouldBe` StepBlocked
      stActions (vaultStep state) `shouldBe` ["reopen"]

    it "a recorded key with no vault file offers resume" $ do
      let inputs = configuredOnDisk
            { siHandle = Nothing, siVaultFileExists = False }
      state <- deriveSetupState inputs
      stStatus (vaultStep state) `shouldBe` StepPending
      stActions (vaultStep state) `shouldBe` ["resume"]

    it "an undecodable security.toml degrades instead of throwing" $ do
      state <- deriveSetupState (emptySetupInputs fakePaths)
        { siSecurityProblem = Just "line 3: expected a value" }
      stStatus (vaultStep state) `shouldBe` StepBlocked
      stActions (vaultStep state) `shouldBe` ["recheck"]
      let detail = fromMaybe "" (stDetail (vaultStep state))
      detail `shouldSatisfy` T.isInfixOf "could not be parsed"
      detail `shouldSatisfy` T.isInfixOf "line 3: expected a value"
      detail `shouldSatisfy` (not . T.isInfixOf "/home/alice")

    it "missing config files degrade" $ do
      -- The caller passes defaults for absent files; nothing may throw and the
      -- provider cards must still be emitted.
      state <- deriveSetupState (emptySetupInputs fakePaths)
      map pcId (ssProviders state)
        `shouldBe` [ "anthropic", "ollama", "ollama-cloud"
                   , "openrouter", "openai", "openai-compatible" ]
      map pcConfigured (ssProviders state)
        `shouldBe` [False, False, False, False, False, False]
      -- Branding is a display name, not a mechanical capitalise.
      map pcLabel (ssProviders state)
        `shouldBe` [ "Anthropic", "Ollama", "Ollama Cloud"
                   , "OpenRouter", "OpenAI", "OpenAI-compatible" ]
      -- Only the generic endpoint needs a URL from the operator: OpenAI and
      -- Ollama Cloud have built-in endpoints, and Ollama's is optional.
      map pcRequiresBaseUrl (ssProviders state)
        `shouldBe` [False, False, False, False, False, True]
      -- ...and only it needs an operator-chosen unique name.
      map pcRequiresName (ssProviders state)
        `shouldBe` [False, False, False, False, False, True]

    it "names each vault state by one code" $ do
      working <- makeFakeVault []
      locked <- makeLockedVault
      let codeOf inputs = stCode . vaultStep <$> deriveSetupState inputs
      codeOf (emptySetupInputs fakePaths) `shouldReturn` "no_vault"
      codeOf (workingVault working) `shouldReturn` "vault_open"
      codeOf (emptySetupInputs fakePaths) { siVaultFileExists = True }
        `shouldReturn` "vault_file_without_key"
      codeOf (workingVault working) { siIdentityReadable = Just False }
        `shouldReturn` "key_file_unreadable"
      codeOf (withUnlock "startup" (workingVault locked)) `shouldReturn` "vault_locked"
      codeOf configuredOnDisk { siHandle = Nothing } `shouldReturn` "vault_not_open"
      codeOf configuredOnDisk { siHandle = Nothing, siVaultFileExists = False }
        `shouldReturn` "vault_unfinished"
      codeOf (emptySetupInputs fakePaths) { siSecurityProblem = Just "line 3" }
        `shouldReturn` "settings_unreadable"

  describe "provider step" $ do

    it "provider: default + credential is ready" $ do
      state <- deriveSetupState
        (emptySetupInputs fakePaths)
          { siRuntime = defaultRuntimeConfig { rcDefaultProvider = Just "anthropic" }
          , siConfiguredProviders = pure [AnthropicProvider] }
      stStatus (providerStep state) `shouldBe` StepReady
      stDetail (providerStep state) `shouldBe` Just "anthropic · claude-opus-4-8"

    it "provider: keyless ollama is ready" $ do
      state <- deriveSetupState
        (emptySetupInputs fakePaths)
          { siRuntime = defaultRuntimeConfig { rcDefaultProvider = Just "ollama" }
          , siConfiguredProviders = pure [OllamaProvider] }
      stStatus (providerStep state) `shouldBe` StepReady
      fromMaybe "" (stDetail (providerStep state)) `shouldSatisfy` T.isInfixOf "llama3.2"

    -- DoD 13 / design test 33 + D8. The "not ready yet" sentence is appended
    -- to the existing detail for exactly three states, and for NO other.
    it "33: appends the not-ready sentence only for {not-installed, not-running, no-models}" $ do
      let detailFor readiness = do
            state <- deriveSetupState
              (emptySetupInputs fakePaths)
                { siRuntime = defaultRuntimeConfig { rcDefaultProvider = Just "ollama" }
                , siConfiguredProviders = pure [OllamaProvider]
                , siOllamaReadiness = readiness }
            pure (fromMaybe "" (stDetail (providerStep state)))
      forM_ [RdNotInstalled, RdNotRunning, RdNoModels] $ \r -> do
        d <- detailFor r
        d `shouldSatisfy` T.isInfixOf "Ollama is not ready yet"
        -- It is APPENDED, not substituted: the existing detail survives.
        d `shouldSatisfy` T.isInfixOf "ollama · "
      forM_ [RdPending, RdUnknown, RdCloud, RdNoFittingModel, RdReady 1] $ \r -> do
        d <- detailFor r
        d `shouldSatisfy` (not . T.isInfixOf "Ollama is not ready yet")
        d `shouldSatisfy` T.isInfixOf "ollama · "

    it "33b: the not-ready sentence is Ollama-only (never on anthropic)" $ do
      state <- deriveSetupState
        (emptySetupInputs fakePaths)
          { siRuntime = defaultRuntimeConfig { rcDefaultProvider = Just "anthropic" }
          , siConfiguredProviders = pure [AnthropicProvider]
          , siOllamaReadiness = RdNotRunning }
      fromMaybe "" (stDetail (providerStep state))
        `shouldSatisfy` (not . T.isInfixOf "Ollama is not ready yet")

    it "providerCards carries readiness for Ollama and nothing for other providers" $ do
      state <- deriveSetupState
        (emptySetupInputs fakePaths)
          { siConfiguredProviders = pure []
          , siOllamaReadiness = RdNotRunning }
      let byId = Map.fromList [(pcId c, c) | c <- ssProviders state]
      (pcReadiness =<< Map.lookup "ollama" byId) `shouldBe` Just RdNotRunning
      (pcReadiness =<< Map.lookup "anthropic" byId) `shouldBe` Nothing

    it "providerCards name the model a new session would use and the configured address" $ do
      -- Positional: the card and the config share field names. Default model,
      -- address, frequent models.
      let ollamaCfg = ProviderConfig Nothing (Just "http://gpu-box:11434") Nothing Nothing
          anthropicCfg = ProviderConfig (Just "claude-haiku-4-5") Nothing Nothing Nothing
      state <- deriveSetupState
        (emptySetupInputs fakePaths)
          { siRuntime = defaultRuntimeConfig
              { rcProviders = Map.fromList [("ollama", ollamaCfg), ("anthropic", anthropicCfg)] }
          , siConfiguredProviders = pure [] }
      let byId = Map.fromList [(pcId c, c) | c <- ssProviders state]
      (pcModel <$> Map.lookup "anthropic" byId) `shouldBe` Just "claude-haiku-4-5"
      (pcModel <$> Map.lookup "ollama" byId) `shouldBe` Just "llama3.2"
      (pcAddress =<< Map.lookup "ollama" byId) `shouldBe` Just "http://gpu-box:11434"
      (pcAddress =<< Map.lookup "anthropic" byId) `shouldBe` Nothing

    it "provider: default without credential is pending, naming the provider" $ do
      state <- deriveSetupState
        (emptySetupInputs fakePaths)
          { siRuntime = defaultRuntimeConfig { rcDefaultProvider = Just "anthropic" }
          , siConfiguredProviders = pure [] }
      stStatus (providerStep state) `shouldBe` StepPending
      fromMaybe "" (stDetail (providerStep state))
        `shouldSatisfy` T.isInfixOf "anthropic"

    it "names each provider state by one code" $ do
      let codeOf inputs = stCode . providerStep <$> deriveSetupState inputs
      codeOf (emptySetupInputs fakePaths) `shouldReturn` "no_provider"
      codeOf (emptySetupInputs fakePaths) { siConfiguredProviders = pure [OpenRouterProvider] }
        `shouldReturn` "provider_not_chosen"
      codeOf (emptySetupInputs fakePaths)
          { siRuntime = defaultRuntimeConfig { rcDefaultProvider = Just "anthropic" }
          , siConfiguredProviders = pure [] }
        `shouldReturn` "provider_needs_key"
      codeOf (emptySetupInputs fakePaths)
          { siRuntime = defaultRuntimeConfig { rcDefaultProvider = Just "anthropic" }
          , siConfiguredProviders = pure [AnthropicProvider] }
        `shouldReturn` "provider_ready"

    it "provider: a configured provider with no default is pending" $ do
      state <- deriveSetupState
        (emptySetupInputs fakePaths)
          { siConfiguredProviders = pure [OpenRouterProvider] }
      stStatus (providerStep state) `shouldBe` StepPending
      fromMaybe "" (stDetail (providerStep state))
        `shouldSatisfy` T.isInfixOf "Choose which provider"

    it "provider: nothing configured is pending" $ do
      state <- deriveSetupState (emptySetupInputs fakePaths)
      stStatus (providerStep state) `shouldBe` StepPending
      fromMaybe "" (stDetail (providerStep state))
        `shouldSatisfy` T.isInfixOf "Add an LLM provider"

    -- Design 3.2: the P4 detail must name the new options. Asserted on the
    -- WORDS, not a prefix: the old text listed four providers and would still
    -- satisfy "Add an LLM provider", so a prefix check cannot see this.
    it "item 22/24: the P4 copy names OpenAI and Ollama Cloud" $ do
      state <- deriveSetupState (emptySetupInputs fakePaths)
      let detail = fromMaybe "" (stDetail (providerStep state))
      detail `shouldSatisfy` T.isInfixOf "OpenAI"
      detail `shouldSatisfy` T.isInfixOf "Ollama Cloud"
      -- It must stay readable rather than becoming a raw six-id inventory. The
      -- ids are hyphenated-lowercase; display names are capitalised. Assert on
      -- the IDS (case-sensitive, so "OpenAI-compatible" as a display name is
      -- allowed), because the earlier lowercased comparison both passed
      -- vacuously AND wrongly fired on the legitimate capitalised form.
      forM_ ["ollama-cloud", "openai-compatible", "anthropic", "openrouter"] $ \i ->
        detail `shouldSatisfy` (not . T.isInfixOf i)

    -- Items 22/23, asserted per card rather than as a whole-list vector: the
    -- vector is already pinned above, but these two are the ones whose failure
    -- would ship a broken form.
    it "item 23: both new cards hide Base URL and Unique name" $ do
      state <- deriveSetupState (emptySetupInputs fakePaths)
      let card n = [ c | c <- ssProviders state, pcId c == n ]
      forM_ ["openai", "ollama-cloud"] $ \n -> do
        case card n of
          [c] -> do
            pcRequiresBaseUrl c `shouldBe` False
            pcRequiresName c `shouldBe` False
          other -> expectationFailure
            ("expected exactly one card for " <> T.unpack n <> ", got "
               <> show (length other))
      -- ...and the generic type is the only one that requires both.
      let requiring = [ pcId c | c <- ssProviders state, pcRequiresBaseUrl c ]
      requiring `shouldBe` ["openai-compatible"]

    it "a yubikey vault never probes the vault for providers" $ do
      let yubiSecurity = defaultSecurityConfig
            { scVaultRecipient = Just testRecipient
            , scVaultIdentity  = Just "/home/alice/.seal/keys/default.yubikey.txt"
            , scVaultKeyType   = Just "yubikey"
            }
          inputs = (emptySetupInputs fakePaths)
            { siSecurity = yubiSecurity
            , siVaultFileExists = True
            , siIdentityReadable = Just True
            , siRuntime = defaultRuntimeConfig
                { rcDefaultProvider = Just "anthropic"
                , rcProviders = Map.fromList [("anthropic", ProviderConfig Nothing Nothing Nothing Nothing)]
                }
            -- Reaching this would decrypt, i.e. ask for a touch.
            , siConfiguredProviders =
                error "provider probe must not run for a yubikey vault"
            }
      state <- deriveSetupState inputs
      stStatus (providerStep state) `shouldBe` StepReady
      -- The card list is derived from config.toml alone.
      [ pcId c | c <- ssProviders state, pcConfigured c ] `shouldBe` ["anthropic"]

    it "the emitted state has four steps, two of them required" $ do
      state <- deriveSetupState (emptySetupInputs fakePaths)
      map stRequired (ssSteps state) `shouldBe` [True, True, False, False]
      map stId (ssSteps state) `shouldBe` ["vault", "provider", "machines", "repository"]
      -- Only the required two can hold the wizard; the optional two report themselves.
      stStatus (stepById "repository" state) `shouldBe` StepPending
      stCode (stepById "repository" state) `shouldBe` "no_repository"
      stStatus (stepById "machines" state) `shouldBe` StepPending
      stCode (stepById "machines" state) `shouldBe` "no_machines"

  describe "machines step (optional)" $ do

    it "M2: an empty install reports it pending, not required, with the configure action" $ do
      state <- deriveSetupState (emptySetupInputs fakePaths)
      let step = stepById "machines" state
      stRequired step `shouldBe` False
      stStatus step `shouldBe` StepPending
      stCode step `shouldBe` "no_machines"
      stActions step `shouldBe` ["configure"]
      fromMaybe "" (stDetail step) `shouldSatisfy` T.isInfixOf "Optional"

    it "M1: one registered machine is ready" $ do
      state <- deriveSetupState (emptySetupInputs fakePaths) { siMachineCount = 1 }
      stStatus (stepById "machines" state) `shouldBe` StepReady
      stCode (stepById "machines" state) `shouldBe` "machines_set_up"
      stDetail (stepById "machines" state) `shouldBe` Just "Set up."
      stActions (stepById "machines" state) `shouldBe` []

    it "M0: an unreadable machine list is blocked and its advice names no absolute path" $ do
      state <- deriveSetupState (emptySetupInputs fakePaths) { siMachinesUnreadable = True }
      let step = stepById "machines" state
      stStatus step `shouldBe` StepBlocked
      stCode step `shouldBe` "machines_unreadable"
      stActions step `shouldBe` ["recheck"]
      fromMaybe "" (stDetail step) `shouldSatisfy` (not . T.isInfixOf "/home/alice")

    it "the optional machine step never affects required_complete" $ do
      let ready = configuredOnDisk
            { siRuntime = defaultRuntimeConfig { rcDefaultProvider = Just "anthropic" } }
      state <- deriveSetupState ready { siMachineCount = 0, siMachinesUnreadable = False }
      -- The vault is the only required step left; the machine step cannot hold it.
      ssRequiredComplete state `shouldBe`
        (stStatus (vaultStep state) == StepReady)

    it "reports the local-execution record and the harden flag as inputs" $ do
      state <- deriveSetupState (emptySetupInputs fakePaths)
        { siLocalExecutionRecorded = True, siAllowLocalhost = False
        , siReachedMachines = 2, siHardenedBuild = True }
      leRecorded (ssLocalExecution state) `shouldBe` True
      leAllow (ssLocalExecution state) `shouldBe` False
      ssReachedMachines state `shouldBe` 2
      ssHardenedBuild state `shouldBe` True

  describe "repository step (optional)" $ do

    it "S1: an empty install reports it pending and not required" $ do
      state <- deriveSetupState (emptySetupInputs fakePaths)
      let step = stepById "repository" state
      stRequired step `shouldBe` False
      stStatus step `shouldBe` StepPending
      stCode step `shouldBe` "no_repository"
      stActions step `shouldBe` ["configure"]
      -- R2's detail says it is optional, so the page reads correctly even for
      -- someone who does not know the wizard's order.
      fromMaybe "" (stDetail step) `shouldSatisfy` T.isInfixOf "Optional"

    it "S2: one registered repository is ready" $ do
      state <- deriveSetupState
        (emptySetupInputs fakePaths) { siRepoCount = 1 }
      let step = stepById "repository" state
      stStatus step `shouldBe` StepReady
      stCode step `shouldBe` "repository_set_up"
      -- The requirements' own word (design §2.6).
      stDetail step `shouldBe` Just "Set up."
      stActions step `shouldBe` []

    it "S3: an unreadable registry is blocked, and the detail carries no absolute path" $ do
      state <- deriveSetupState
        (emptySetupInputs fakePaths) { siRepoProblem = True }
      let step = stepById "repository" state
      stStatus step `shouldBe` StepBlocked
      stCode step `shouldBe` "repositories_unreadable"
      stActions step `shouldBe` ["recheck"]
      -- Tilde form at most: the module's rule (State.hs:18-21), not "path-free".
      fromMaybe "" (stDetail step) `shouldSatisfy` (not . T.isInfixOf "/home/alice")

    it "S4: the optional step never affects required_complete, in any of its states" $ do
      let base = configuredOnDisk
            { siHandle = Nothing
            , siVaultFileExists = False
            , siRuntime = defaultRuntimeConfig { rcDefaultProvider = Just "anthropic" }
            , siConfiguredProviders = pure []
            }
          repoStates = [("none" :: Text, 0 :: Int, False), ("one", 1, False), ("unreadable", 0, True)]
      forM_ repoStates $ \(_label, count, problem) -> do
        state <- deriveSetupState base { siRepoCount = count, siRepoProblem = problem }
        -- The vault is pending (no file) and the provider is pending (no
        -- credential), so setup is incomplete whatever the repository says.
        ssRequiredComplete state `shouldBe` False
        -- ...and the repository row is the only thing that changed.
        stStatus (stepById "repository" state)
          `shouldBe` (if problem then StepBlocked else if count > 0 then StepReady else StepPending)

    prop "required_complete == all-required-ready" $
      forAll genScenario $ \scenario -> ioProperty $ do
        inputs <- inputsFor scenario
        state <- deriveSetupState inputs
        pure (ssRequiredComplete state
                == all (\s -> not (stRequired s) || stStatus s == StepReady)
                       (ssSteps state))

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------

testRecipient :: Text
testRecipient = "age1qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqysq0"

fakePaths :: SealPaths
fakePaths = SealPaths
  { spHome   = "/home/alice/.seal"
  , spConfig = "/home/alice/.seal/config"
  , spState  = "/home/alice/.seal/state"
  , spKeys   = "/home/alice/.seal/keys"
  , spCache  = "/home/alice/.seal/cache"
  }

-- | A vault configured on disk: key recorded, file present, identity readable.
configuredOnDisk :: SetupInputs
configuredOnDisk = (emptySetupInputs fakePaths)
  { siSecurity = defaultSecurityConfig
      { scVaultRecipient = Just testRecipient
      , scVaultIdentity  = Just "/home/alice/.seal/keys/default.identity"
      , scVaultKeyType   = Just "x25519"
      }
  , siVaultFileExists = True
  , siIdentityReadable = Just True
  }

workingVault :: VaultHandle -> SetupInputs
workingVault handle = configuredOnDisk { siHandle = Just handle }

withUnlock :: Text -> SetupInputs -> SetupInputs
withUnlock mode inputs =
  inputs { siSecurity = (siSecurity inputs) { scVaultUnlock = Just mode } }

vaultStep :: SetupState -> SetupStep
vaultStep = stepById "vault"

providerStep :: SetupState -> SetupStep
providerStep = stepById "provider"

stepById :: Text -> SetupState -> SetupStep
stepById stepId state = case filter ((== stepId) . stId) (ssSteps state) of
  (s:_) -> s
  [] -> error ("no step " <> T.unpack stepId)

stepStatuses :: SetupState -> [StepStatus]
stepStatuses = map stStatus . ssSteps

actionsOf :: Text -> SetupState -> [Text]
actionsOf stepId state =
  concat [stActions s | s <- ssSteps state, stId s == stepId]

-- ---------------------------------------------------------------------------
-- Property fixtures
-- ---------------------------------------------------------------------------

data Scenario = Scenario
  { scRecipient   :: Bool
  , scVaultFile   :: Bool
  , scHandle      :: Maybe Bool   -- ^ 'Nothing' = no handle; @Just locked?@
  , scIdentity    :: Maybe Bool
  , scDefaultProv :: Maybe Bool   -- ^ @Just True@ = default set and configured
  , scReadiness   :: OllamaReadiness
    -- ^ The observed Ollama readiness. Defaults to 'RdPending' so the generated
    -- cases stay offline and unchanged (design test 34).
  } deriving stock (Show)

genScenario :: Gen Scenario
genScenario = Scenario
  <$> elements [True, False]
  <*> elements [True, False]
  <*> oneof [pure Nothing, Just <$> elements [True, False]]
  <*> elements [Nothing, Just True, Just False]
  <*> elements [Nothing, Just True, Just False]
  <*> pure RdPending

inputsFor :: Scenario -> IO SetupInputs
inputsFor scenario = do
  mhandle <- case scHandle scenario of
    Nothing   -> pure Nothing
    Just True -> Just <$> makeLockedVault
    Just False -> Just <$> makeFakeVault []
  let security = defaultSecurityConfig
        { scVaultRecipient =
            if scRecipient scenario then Just testRecipient else Nothing
        , scVaultIdentity = if scRecipient scenario
            then Just "/home/alice/.seal/keys/default.identity"
            else Nothing
        , scVaultKeyType =
            if scRecipient scenario then Just "x25519" else Nothing
        }
      runtime = defaultRuntimeConfig
        { rcDefaultProvider = case scDefaultProv scenario of
            Just True  -> Just "anthropic"
            Just False -> Just "openrouter"
            Nothing    -> Nothing
        }
      configured = case scDefaultProv scenario of
        Just True  -> pure [AnthropicProvider]
        Just False -> pure []
        Nothing    -> pure [OllamaProvider]
  pure SetupInputs
    { siPaths = fakePaths
    , siRuntime = runtime
    , siSecurity = security
    , siSecurityProblem = Nothing
    , siHandle = mhandle
    , siVaultFileExists = scVaultFile scenario
    , siIdentityReadable = scIdentity scenario
    , siKeyOpensVault = Nothing
    , siConfiguredProviders = configured
    , siOllamaReadiness = scReadiness scenario
    -- The optional repository step: 0 with no repositories, and a reachable
    -- state per the property's own scope (it only asserts required rows).
    , siRepoCount = 0
    , siRepoProblem = False
    , siMachineCount = 0
    , siReachedMachines = 0
    , siMachinesUnreadable = False
    , siLocalExecutionRecorded = False
    , siAllowLocalhost = True
    , siHardenedBuild = False
    , siHome = "/home/alice"
    }
