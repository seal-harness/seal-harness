{-# LANGUAGE OverloadedStrings #-}
module Seal.Config.FileSpec (spec) where

import Data.Map.Strict qualified as Map
import Data.Either (isRight)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Toml qualified
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)

import Test.Hspec

import Seal.Config.File
  ( RuntimeConfig (..), ProviderConfig (..), RetrievalConfig (..), WorkdirConfig (..)
  , providerModels
  , SkillsConfig (..)
  , AgentConfig (..)
  , defaultRuntimeConfig
  , defaultRetrievalMaxScanBytes, loadRuntimeConfig, onDemandSchemas, providerBaseUrl
  , providerDefaultModel, retrievalMaxScanBytes, saveRuntimeConfig
  , updateRuntimeConfig, upsertProvider, migrateLegacyChannels, upsertChannel, deleteChannel
  , defaultAutoloadSkill, resolvedAutoloadSkill, resolvedAvailableSkills
  , maxTurnsConfig
  , defaultMaxTurns, defaultMaxModelRetries, defaultModelRetryBaseDelayMs
  , AttachmentsFileConfig (..), emptyAttachmentsFileConfig, resolveAttachmentLimits
  , ContextFileConfig (..), defaultWarnAtPercent, resolveContextThreshold
  , contextSectionMalformed
  , CompactionFileConfig (..), vccCompactionConfig, vccCompactionEnabled
  , streamTimeoutConfig )
import Seal.Attachment (AttachmentLimits (..), defaultAttachmentLimits)
import Seal.Core.TurnEngine (LoopLimits (..), loopLimits)
import Seal.Agent.VccCompaction (VccConfig (..))
import Seal.Channels.Config (ChannelId (..), ChannelConfig (..))
import Seal.Agent.StreamTimeout (StreamTimeoutConfig (..), defaultStreamTimeoutConfig)
import Seal.Core.AllowList (AllowList (..))
import Seal.Core.ChannelKind (ChannelKind (..))
import Seal.Signal.Config (SignalConfig (..), defaultSignalConfig)
import Seal.Telegram.Config (TelegramConfig (..), defaultTelegramConfig)
import Data.Set qualified as Set
spec :: Spec
spec = describe "Seal.Config.File" $ do

  describe "defaultRuntimeConfig" $ do
    it "has all Nothing fields" $
      defaultRuntimeConfig `shouldBe` RuntimeConfig
        { rcDefaultProvider = Nothing
        , rcDefaultModel    = Nothing
        , rcDefaultAgent    = Nothing
        , rcProviders       = Map.empty
        , rcRetrieval       = Nothing
        , rcSignal          = Nothing
        , rcTelegram        = Nothing
        , rcDebugSessionTranscript = Nothing
        , rcDebugModelResponses = Nothing
        , rcMaxModelRetries = Nothing
        , rcRetryBaseDelayMs = Nothing
        , rcOnDemandSchemas = Nothing
        , rcDelegation      = Nothing
        , rcWeb             = Nothing
        , rcWorkdir          = Nothing
        , rcSkills           = Nothing
        , rcAgent            = Nothing
        , rcMaxTurns         = Nothing
        , rcToolOutput       = Nothing
        , rcToolTimeout      = Nothing
        , rcStreamTimeout    = Nothing
        , rcEmbedding        = Nothing
        , rcChannels         = Map.empty
        , rcAttachments      = Nothing
        , rcContext          = Nothing
        , rcCompaction       = Nothing
        }

  describe "loadRuntimeConfig" $ do
    it "returns defaultRuntimeConfig when the file is absent" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        result <- loadRuntimeConfig path
        result `shouldBe` Right defaultRuntimeConfig

    it "parses a valid TOML file with a subset of fields" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path $ T.unlines
          [ "default_provider = \"anthropic\""
          , "default_model = \"claude-opus-4-8\""
          ]
        result <- loadRuntimeConfig path
        case result of
          Left err -> expectationFailure ("parse failed: " <> T.unpack err)
          Right cfg -> do
            rcDefaultProvider cfg `shouldBe` Just "anthropic"
            rcDefaultModel    cfg `shouldBe` Just "claude-opus-4-8"

    it "returns Left on malformed TOML" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path "default_provider = [not valid toml"
        result <- loadRuntimeConfig path
        case result of
          Left _  -> pure ()
          Right _ -> expectationFailure "expected Left for malformed TOML but got Right"

  describe "streamTimeoutConfig" $ do
    it "resolves the defaults when the section is absent" $
      streamTimeoutConfig defaultRuntimeConfig `shouldBe` defaultStreamTimeoutConfig

    it "parses and resolves the [stream_timeout] section" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path $ T.unlines
          [ "[stream_timeout]"
          , "idle_seconds = 30"
          , "total_seconds = 3600"
          ]
        result <- loadRuntimeConfig path
        case result of
          Left err  -> expectationFailure ("parse failed: " <> T.unpack err)
          Right cfg -> streamTimeoutConfig cfg `shouldBe`
            StreamTimeoutConfig { stcIdleSeconds = 30, stcTotalSeconds = 3600 }

    it "fills absent fields with defaults and clamps non-positive values to 1" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path $ T.unlines
          [ "[stream_timeout]"
          , "idle_seconds = 0"
          ]
        result <- loadRuntimeConfig path
        case result of
          Left err  -> expectationFailure ("parse failed: " <> T.unpack err)
          Right cfg -> streamTimeoutConfig cfg `shouldBe`
            StreamTimeoutConfig { stcIdleSeconds = 1, stcTotalSeconds = 1800 }

  describe "saveRuntimeConfig / loadRuntimeConfig round-trip" $ do
    it "round-trips a fully-populated RuntimeConfig" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        let cfg = RuntimeConfig
              { rcDefaultProvider = Just "anthropic"
              , rcDefaultModel    = Just "claude-opus-4-8"
              , rcDefaultAgent    = Nothing
              , rcProviders       = Map.empty
              , rcRetrieval       = Nothing
              , rcSignal          = Nothing
              , rcTelegram        = Nothing
              , rcDebugSessionTranscript = Nothing
              , rcDebugModelResponses = Nothing
              , rcMaxModelRetries = Nothing
              , rcRetryBaseDelayMs = Nothing
              , rcOnDemandSchemas = Nothing
              , rcDelegation      = Nothing
              , rcWeb             = Nothing
              , rcWorkdir         = Nothing
              , rcSkills          = Nothing
              , rcAgent           = Nothing
              , rcMaxTurns        = Nothing
              , rcToolOutput      = Nothing
              , rcToolTimeout     = Nothing
              , rcStreamTimeout    = Nothing
             , rcEmbedding       = Nothing
              , rcChannels       = Map.fromList
                  [ (ChannelId "test-signal", ChannelConfig
                      { ccKind = Signal
                      , ccLabel = Just "Test Signal"
                      , ccAccount = Just "+15555550100"
                      , ccToken = Nothing
                      , ccTextChunkLimit = Just 1998
                      , ccAllowFrom = AllowAll
                      } ) ]
              , rcAttachments = Just (AttachmentsFileConfig (Just 300) Nothing (Just 5))
              , rcContext     = Nothing
              , rcCompaction  = Nothing
              }
        saveRuntimeConfig path cfg
        result <- loadRuntimeConfig path
        result `shouldBe` Right cfg

    it "round-trips a [workdir] section" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        let cfg = defaultRuntimeConfig
              { rcWorkdir = Just WorkdirConfig
                  { wdcCleanupOnExit = Just True
                  }
              }
        saveRuntimeConfig path cfg
        result <- loadRuntimeConfig path
        result `shouldBe` Right cfg

    it "round-trips a [skills] section" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        let cfg = defaultRuntimeConfig
              { rcSkills = Just SkillsConfig
                  { scAutoload = Just "custom-skill"
                  , scAvailableSkills = Nothing
                  }
              }
        saveRuntimeConfig path cfg
        result <- loadRuntimeConfig path
        result `shouldBe` Right cfg

    it "round-trips [skills] autoload = \"\" (disabled)" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        let cfg = defaultRuntimeConfig
              { rcSkills = Just SkillsConfig
                  { scAutoload = Just ""
                  , scAvailableSkills = Nothing
                  }
              }
        saveRuntimeConfig path cfg
        result <- loadRuntimeConfig path
        result `shouldBe` Right cfg

    it "round-trips max_turns" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        let cfg = defaultRuntimeConfig { rcMaxTurns = Just 120 }
        saveRuntimeConfig path cfg
        result <- loadRuntimeConfig path
        result `shouldBe` Right cfg

  describe "loopLimits (the one resolution both turn and delegation use, #160)" $ do
    -- The bug this guards: the top-level turn resolved max_turns /
    -- max_model_retries / model_retry_base_delay_ms from config.toml, while
    -- the delegation worker hard-coded 90 / 3 / 1000. One function now feeds
    -- both, so these assert the resolution those two share.

    it "reads all three keys from a real config.toml" $
      withSystemTempDirectory "seal-limits" $ \dir -> do
        let path = dir </> "config.toml"
        saveRuntimeConfig path defaultRuntimeConfig
          { rcMaxTurns = Just 5
          , rcMaxModelRetries = Just 1
          , rcRetryBaseDelayMs = Just 25
          }
        eCfg <- loadRuntimeConfig path
        loopLimits eCfg `shouldBe` LoopLimits 5 1 25

    it "falls back to the compiled-in defaults when the keys are absent" $
      withSystemTempDirectory "seal-limits-absent" $ \dir -> do
        let path = dir </> "config.toml"
        saveRuntimeConfig path defaultRuntimeConfig
        eCfg <- loadRuntimeConfig path
        loopLimits eCfg `shouldBe`
          LoopLimits defaultMaxTurns defaultMaxModelRetries defaultModelRetryBaseDelayMs

    it "falls back to the compiled-in defaults when the file does not load" $ do
      -- A parse error is a Left; the limits must still be usable, exactly as
      -- the turn engine treats an unreadable config.
      let eCfg = Left ("parse error" :: T.Text)
      loopLimits eCfg `shouldBe`
        LoopLimits defaultMaxTurns defaultMaxModelRetries defaultModelRetryBaseDelayMs

    it "clamps a max_turns below 1 the way the turn does" $ do
      -- maxTurnsConfig clamps to 1; loopLimits must not sidestep that.
      loopLimits (Right defaultRuntimeConfig { rcMaxTurns = Just 0 })
        `shouldBe` LoopLimits 1 defaultMaxModelRetries defaultModelRetryBaseDelayMs

  describe "maxTurnsConfig" $ do
    it "defaults to 200 when max_turns is absent" $
      maxTurnsConfig defaultRuntimeConfig `shouldBe` 200

    it "returns the configured value when set" $
      maxTurnsConfig (defaultRuntimeConfig { rcMaxTurns = Just 30 }) `shouldBe` 30

    it "clamps values below 1 to 1" $
      maxTurnsConfig (defaultRuntimeConfig { rcMaxTurns = Just 0 }) `shouldBe` 1

    it "clamps negative values to 1" $
      maxTurnsConfig (defaultRuntimeConfig { rcMaxTurns = Just (-5) }) `shouldBe` 1

    describe "resolvedAutoloadSkill" $ do
      it "defaults to seal-usage when [skills] is absent" $
        resolvedAutoloadSkill defaultRuntimeConfig `shouldBe` Just defaultAutoloadSkill

      it "defaults to seal-usage when autoload key is absent" $
        resolvedAutoloadSkill (defaultRuntimeConfig { rcSkills = Just SkillsConfig { scAutoload = Nothing, scAvailableSkills = Nothing } })
          `shouldBe` Just defaultAutoloadSkill

      it "returns the custom id when autoload is set" $
        resolvedAutoloadSkill (defaultRuntimeConfig { rcSkills = Just SkillsConfig { scAutoload = Just "custom", scAvailableSkills = Nothing } })
          `shouldBe` Just "custom"

      it "returns Nothing when autoload is explicitly empty (disabled)" $
        resolvedAutoloadSkill (defaultRuntimeConfig { rcSkills = Just SkillsConfig { scAutoload = Just "", scAvailableSkills = Nothing } })
          `shouldBe` (Nothing :: Maybe T.Text)

    describe "resolvedAvailableSkills" $ do
      it "defaults to True when [skills] is absent" $
        resolvedAvailableSkills defaultRuntimeConfig `shouldBe` True

      it "defaults to True when available_skills key is absent" $
        resolvedAvailableSkills (defaultRuntimeConfig { rcSkills = Just SkillsConfig { scAutoload = Nothing, scAvailableSkills = Nothing } })
          `shouldBe` True

      it "returns False when available_skills = False" $
        resolvedAvailableSkills (defaultRuntimeConfig { rcSkills = Just SkillsConfig { scAutoload = Nothing, scAvailableSkills = Just False } })
          `shouldBe` False

      it "returns True when available_skills = True" $
        resolvedAvailableSkills (defaultRuntimeConfig { rcSkills = Just SkillsConfig { scAutoload = Nothing, scAvailableSkills = Just True } })
          `shouldBe` True

    describe "[agent] keys that are no longer read" $ do
      -- The guidance blocks moved into the seal-usage skill, so these keys
      -- are inert. A config still carrying them must keep booting.
      it "tolerates parallel_tool_guidance and friends in a saved config" $
        withSystemTempDirectory "seal-config-test" $ \dir -> do
          let path = dir </> "config.toml"
          TIO.writeFile path $ T.unlines
            [ "[agent]"
            , "parallel_tool_guidance = false"
            , "tool_use_enforcement = false"
            , "task_completion_guidance = false"
            , "credential_tool_guidance = false"
            , "available_agents = true"
            ]
          result <- loadRuntimeConfig path
          (rcAgent <$> result) `shouldBe` Right (Just AgentConfig { acAvailableAgents = Just True })

    it "round-trips defaultRuntimeConfig (all Nothing)" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        saveRuntimeConfig path defaultRuntimeConfig
        result <- loadRuntimeConfig path
        result `shouldBe` Right defaultRuntimeConfig

    it "leaves no leftover .tmp file after save" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        saveRuntimeConfig path defaultRuntimeConfig
        leftover <- doesFileExist (path <> ".tmp")
        leftover `shouldBe` False

  describe "updateRuntimeConfig" $ do
    it "patches one field and preserves all others" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        let initial = defaultRuntimeConfig
              { rcDefaultProvider = Just "ollama"
              , rcDefaultModel    = Just "glm-5.2:cloud"
              }
        saveRuntimeConfig path initial
        result <- updateRuntimeConfig path (\c -> c { rcDefaultAgent = Just "worker" })
        result `shouldBe` Right ()
        loaded <- loadRuntimeConfig path
        case loaded of
          Left err -> expectationFailure ("reload failed: " <> T.unpack err)
          Right cfg -> do
            rcDefaultProvider cfg `shouldBe` Just "ollama"
            rcDefaultModel    cfg `shouldBe` Just "glm-5.2:cloud"
            rcDefaultAgent    cfg `shouldBe` Just "worker"

    it "returns Left when the config file is malformed" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path "not = [valid"
        result <- updateRuntimeConfig path id
        case result of
          Left _  -> pure ()
          Right _ -> expectationFailure "expected Left for malformed config"

    -- Re-encoding through runtimeConfigCodec cannot carry a section the codec
    -- no longer knows, so an un-migrated file must be refused, not rewritten:
    -- the write would delete the operator's gateway bind address and the
    -- migration could never recover it.
    it "refuses while the file still carries a [gateway] table, and changes nothing" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
            initial = "default_provider = \"ollama\"\n\n[gateway]\nhost = \"0.0.0.0\"\nport = 8443\n"
        TIO.writeFile path initial
        result <- updateRuntimeConfig path (\c -> c { rcDefaultAgent = Just "worker" })
        case result of
          Left err -> err `shouldSatisfy` T.isInfixOf "seal serve"
          Right _  -> expectationFailure "expected the legacy [gateway] write to be refused"
        TIO.readFile path `shouldReturn` initial

  describe "provider defaults" $ do
    it "round-trips default_provider and default_model through TOML" $
      withSystemTempDirectory "seal-cfg" $ \dir -> do
        let path = dir </> "config.toml"
            cfg  = defaultRuntimeConfig
              { rcDefaultProvider = Just "anthropic"
              , rcDefaultModel    = Just "claude-opus-4-8"
              }
        saveRuntimeConfig path cfg
        Right loaded <- loadRuntimeConfig path
        rcDefaultProvider loaded `shouldBe` Just "anthropic"
        rcDefaultModel    loaded `shouldBe` Just "claude-opus-4-8"

    it "defaults to Nothing when the keys are absent" $ do
      rcDefaultProvider defaultRuntimeConfig `shouldBe` Nothing
      rcDefaultModel    defaultRuntimeConfig `shouldBe` Nothing

  describe "provider sections" $ do
    it "parses [providers.<label>] sections" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path $ T.unlines
          [ "[providers.ollama]"
          , "base_url = \"http://localhost:11434\""
          , "default_model = \"glm-5.2:cloud\""
          , "models = [\"glm-5.2:cloud\", \"llama3.2\"]"
          , "[providers.anthropic]"
          , "default_model = \"claude-opus-4-8\""
          ]
        Right cfg <- loadRuntimeConfig path
        providerBaseUrl      cfg "ollama"    `shouldBe` Just "http://localhost:11434"
        providerDefaultModel cfg "ollama"    `shouldBe` Just "glm-5.2:cloud"
        providerModels       cfg "ollama"    `shouldBe` ["glm-5.2:cloud", "llama3.2"]
        providerDefaultModel cfg "anthropic" `shouldBe` Just "claude-opus-4-8"
        providerModels       cfg "anthropic" `shouldBe` []
        providerBaseUrl      cfg "anthropic" `shouldBe` Nothing

    it "has an empty provider map when [providers] is absent" $
      providerDefaultModel defaultRuntimeConfig "ollama" `shouldBe` Nothing

    it "upsertProvider updates one field without clobbering the other" $ do
      let c1 = upsertProvider "ollama" (\p -> p { pcBaseUrl = Just "http://h:1" }) defaultRuntimeConfig
          c2 = upsertProvider "ollama" (\p -> p { pcDefaultModel = Just "m" }) c1
      providerBaseUrl      c2 "ollama" `shouldBe` Just "http://h:1"
      providerDefaultModel c2 "ollama" `shouldBe` Just "m"

    it "round-trips provider sections through save/load" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
            cfg  = upsertProvider "ollama" (const (ProviderConfig (Just "glm-5.2:cloud") (Just "http://localhost:11434") Nothing Nothing)) defaultRuntimeConfig
        saveRuntimeConfig path cfg
        Right back <- loadRuntimeConfig path
        rcProviders back `shouldBe` rcProviders cfg

    -- Design test 20 (WU0). A hand-written section names its kind for a named
    -- instance; the field must survive the round trip.
    it "round-trips provider_type through save/load (design 20)" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
            cfg  = upsertProvider "arrakis-ollama"
                     (\p -> p { pcProviderType = Just "ollama"
                              , pcBaseUrl = Just "http://arrakis.local:11434" })
                     defaultRuntimeConfig
        saveRuntimeConfig path cfg
        Right back <- loadRuntimeConfig path
        (pcProviderType =<< Map.lookup "arrakis-ollama" (rcProviders back))
          `shouldBe` Just "ollama"

    -- Design test 20, the WRITE side: Constraint 7 (no config migration) and
    -- rollback. A section that has no kind must not gain a provider_type line.
    it "writes no provider_type line for a section that has none (design 20)" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
            cfg  = upsertProvider "local-vllm"
                     (\p -> p { pcBaseUrl = Just "http://localhost:8000/v1" })
                     defaultRuntimeConfig
        saveRuntimeConfig path cfg
        out <- TIO.readFile path
        out `shouldNotSatisfy` ("provider_type" `T.isInfixOf`)

  describe "retrieval section" $ do
    it "parses a [retrieval] table with max_scan_bytes" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path $ T.unlines
          [ "[retrieval]"
          , "max_scan_bytes = 262144"
          ]
        Right cfg <- loadRuntimeConfig path
        rcRetrieval cfg `shouldBe` Just (RetrievalConfig { rcMaxScanBytes = Just 262144 })

    it "round-trips a [retrieval] section through save/load" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
            cfg  = defaultRuntimeConfig { rcRetrieval = Just (RetrievalConfig { rcMaxScanBytes = Just 65536 }) }
        saveRuntimeConfig path cfg
        Right back <- loadRuntimeConfig path
        rcRetrieval back `shouldBe` rcRetrieval cfg

    it "absent [retrieval] section decodes to Nothing" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path "default_provider = \"ollama\"\n"
        Right cfg <- loadRuntimeConfig path
        rcRetrieval cfg `shouldBe` Nothing

    it "retrievalMaxScanBytes falls back to the default when [retrieval] is absent" $ do
      retrievalMaxScanBytes defaultRuntimeConfig `shouldBe` defaultRetrievalMaxScanBytes

    it "retrievalMaxScanBytes falls back to the default when max_scan_bytes is absent" $ do
      let cfg = defaultRuntimeConfig { rcRetrieval = Just (RetrievalConfig Nothing) }
      retrievalMaxScanBytes cfg `shouldBe` defaultRetrievalMaxScanBytes

    it "retrievalMaxScanBytes returns the configured value when present" $ do
      let cfg = defaultRuntimeConfig { rcRetrieval = Just (RetrievalConfig (Just 65536)) }
      retrievalMaxScanBytes cfg `shouldBe` 65536

  describe "[attachments] section" $ do
    it "parses the three limits" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path $ T.unlines
          [ "[attachments]"
          , "max_unsent_mb_per_session = 300"
          , "max_file_mb = 50"
          , "max_files_per_message = 20"
          ]
        Right cfg <- loadRuntimeConfig path
        rcAttachments cfg `shouldBe` Just AttachmentsFileConfig
          { afcMaxUnsentMbPerSession = Just 300, afcMaxFileMb = Just 50, afcMaxFilesPerMessage = Just 20 }
        fst (resolveAttachmentLimits cfg) `shouldBe` AttachmentLimits
          { _attachmentLimits_maxFileBytes = 50 * 1024 * 1024
          , _attachmentLimits_maxFilesPerMessage = 20
          , _attachmentLimits_maxUnsentBytesPerSession = 300 * 1024 * 1024 }

    it "uses the built-in limits when the section is absent" $
      resolveAttachmentLimits defaultRuntimeConfig `shouldBe` (defaultAttachmentLimits, [])

    it "falls back to the default for each out-of-range value, with a warning" $ do
      let cfg = defaultRuntimeConfig { rcAttachments = Just emptyAttachmentsFileConfig
                  { afcMaxUnsentMbPerSession = Just 4096, afcMaxFileMb = Just 0, afcMaxFilesPerMessage = Just 5 } }
          (limits, warnings) = resolveAttachmentLimits cfg
      limits `shouldBe` defaultAttachmentLimits { _attachmentLimits_maxFilesPerMessage = 5 }
      length warnings `shouldBe` 2

  describe "[context] warn_at_percent" $ do
    it "reads the configured threshold" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path "[context]\nwarn_at_percent = 60\n"
        Right cfg <- loadRuntimeConfig path
        resolveContextThreshold cfg `shouldBe` (60, [])

    it "uses the built-in threshold when the section is absent" $
      resolveContextThreshold defaultRuntimeConfig `shouldBe` (defaultWarnAtPercent, [])

    it "uses the built-in threshold for an empty section" $
      resolveContextThreshold (defaultRuntimeConfig { rcContext = Just (ContextFileConfig Nothing False) })
        `shouldBe` (defaultWarnAtPercent, [])

    it "falls back to the default, warning for a value outside 1..100" $ do
      let (zeroValue, zeroWarn) = resolveContextThreshold (defaultRuntimeConfig { rcContext = Just (ContextFileConfig (Just 0) False) })
          (_, highWarn) = resolveContextThreshold (defaultRuntimeConfig { rcContext = Just (ContextFileConfig (Just 101) False) })
          msg = T.concat zeroWarn
      zeroValue `shouldBe` defaultWarnAtPercent
      length zeroWarn `shouldBe` 1
      length highWarn `shouldBe` 1
      msg `shouldSatisfy` T.isInfixOf "warn_at_percent"
      msg `shouldSatisfy` T.isInfixOf "1..100"

    it "round-trips through the codec, with and without the section" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        saveRuntimeConfig path (defaultRuntimeConfig { rcContext = Just (ContextFileConfig (Just 60) False) })
        Right back <- loadRuntimeConfig path
        rcContext back `shouldBe` Just (ContextFileConfig (Just 60) False)
        saveRuntimeConfig path defaultRuntimeConfig
        Right none <- loadRuntimeConfig path
        rcContext none `shouldBe` Nothing

    it "does not discard the whole file for a value that is not a whole number" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        -- The rest of the file must survive: refusing the file would take the
        -- operator's providers and channels with it.
        TIO.writeFile path "[context]\nwarn_at_percent = 60.5\nmax_turns = 7\n"
        Right cfg <- loadRuntimeConfig path
        -- The mistyped value does NOT silently look like "no threshold set".
        rcContext cfg `shouldSatisfy` maybe False cfcMalformed
        -- And it is reported, naming the key.
        let (threshold, warns) = resolveContextThreshold cfg
        threshold `shouldBe` defaultWarnAtPercent
        T.concat warns `shouldSatisfy` T.isInfixOf "not a whole number"
        TIO.writeFile path "[context]\nwarn_at_percent = \"60\"\n"
        Right cfg2 <- loadRuntimeConfig path
        rcContext cfg2 `shouldSatisfy` maybe False cfcMalformed

    it "does not reject a good file or an absent section" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path "[context]\nwarn_at_percent = 40\n"
        Right cfg <- loadRuntimeConfig path
        rcContext cfg `shouldBe` Just (ContextFileConfig (Just 40) False)
        TIO.writeFile path "log-level = \"Info\"\n"
        Right cfg2 <- loadRuntimeConfig path
        rcContext cfg2 `shouldBe` Nothing

    it "leaves a malformed other section alone" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path "[attachments]\nmax_file_mb = 1.5\n"
        -- The pre-existing dioptional hole: still loads, still Right, and the
        -- bad value is silently dropped (the section decodes as an empty one).
        Right cfg <- loadRuntimeConfig path
        rcAttachments cfg `shouldBe` Just emptyAttachmentsFileConfig

  describe "contextSectionMalformed" $ do
    let parseOk s = case Toml.parse (T.pack s) of
          Right t -> t
          Left e  -> error (T.unpack (Toml.unTomlParseError e))
    it "is False for an absent section" $
      contextSectionMalformed (parseOk "log-level = \"Info\"\n") `shouldBe` False
    it "is False for a valid integer" $
      contextSectionMalformed (parseOk "[context]\nwarn_at_percent = 60\n") `shouldBe` False
    it "is False for an empty table (use the default)" $
      contextSectionMalformed (parseOk "[context]\n") `shouldBe` False
    it "is True for a float, in table and dotted spelling" $ do
      contextSectionMalformed (parseOk "[context]\nwarn_at_percent = 60.5\n") `shouldBe` True
      contextSectionMalformed (parseOk "context.warn_at_percent = 60.5\n") `shouldBe` True
    it "is True for a string" $
      contextSectionMalformed (parseOk "[context]\nwarn_at_percent = \"60\"\n") `shouldBe` True
    it "is False for a valid dotted key" $
      contextSectionMalformed (parseOk "context.warn_at_percent = 60\n") `shouldBe` False
    it "is True when the key became a sub-table" $
      contextSectionMalformed (parseOk "[context.warn_at_percent]\nfoo = 1\n") `shouldBe` True
    it "is False when [context] holds only other keys" $
      contextSectionMalformed (parseOk "[context]\nfoo = 1\n") `shouldBe` False
    it "is False for a malformed other section" $
      contextSectionMalformed (parseOk "[attachments]\nmax_file_mb = 1.5\n") `shouldBe` False
    -- The key the probe actually looks at, in a table it must NOT look at.
    -- Without the table-name check in the inTable branch this would be True
    -- and would refuse the whole config over an unrelated section.
    it "is False for warn_at_percent in another table" $
      contextSectionMalformed (parseOk "[attachments]\nwarn_at_percent = 60.5\n") `shouldBe` False
    it "does not refuse a whole config over warn_at_percent in another table" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path "[attachments]\nwarn_at_percent = 60.5\n"
        res <- loadRuntimeConfig path
        res `shouldSatisfy` isRight

  describe "[compaction] section" $ do
    it "defaults to VCC off with pi-vcc defaults" $ do
      let vcc = vccCompactionConfig defaultRuntimeConfig
      vcc `shouldBe` VccConfig 1 True []
      vccCompactionEnabled defaultRuntimeConfig `shouldBe` False
    it "parses and round-trips the section" $ withSystemTempDirectory "seal-config-test" $ \dir -> do
      let path = dir </> "config.toml"
          sec = CompactionFileConfig (Just True) (Just 2) (Just False) (Just ["gh pr", "docker", "gh pr"])
          cfg = defaultRuntimeConfig { rcCompaction = Just sec }
      saveRuntimeConfig path cfg
      Right back <- loadRuntimeConfig path
      rcCompaction back `shouldSatisfy` maybe False (\s -> cpfVcc s == Just True && cpfKeepUserTurns s == Just 2)
      let vcc = vccCompactionConfig back
      vcc `shouldBe` VccConfig 2 False ["gh pr", "docker"]
      vccCompactionEnabled back `shouldBe` True
    it "keeps VCC off unless vcc = true is written" $ withSystemTempDirectory "seal-config-test" $ \dir -> do
      let path = dir </> "config.toml"
      TIO.writeFile path "[compaction]\ntrack_commands = [\"gh\"]\n"
      Right cfg <- loadRuntimeConfig path
      _vccConfig_keepUserTurns (vccCompactionConfig cfg) `shouldBe` 1
      _vccConfig_trackCommands (vccCompactionConfig cfg) `shouldBe` ["gh"]

  describe "debug_session_transcript flag" $ do
    it "absent key decodes to Nothing" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path "default_provider = \"ollama\"\n"
        Right cfg <- loadRuntimeConfig path
        rcDebugSessionTranscript cfg `shouldBe` Nothing

    it "parses debug_session_transcript = true" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path "debug_session_transcript = true\n"
        Right cfg <- loadRuntimeConfig path
        rcDebugSessionTranscript cfg `shouldBe` Just True

    it "parses debug_session_transcript = false" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path "debug_session_transcript = false\n"
        Right cfg <- loadRuntimeConfig path
        rcDebugSessionTranscript cfg `shouldBe` Just False

    it "round-trips through save/load" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
            cfg  = defaultRuntimeConfig { rcDebugSessionTranscript = Just True }
        saveRuntimeConfig path cfg
        Right back <- loadRuntimeConfig path
        rcDebugSessionTranscript back `shouldBe` Just True

  describe "on_demand_schemas flag" $ do
    it "absent key decodes to Nothing" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path "default_provider = \"ollama\"\n"
        Right cfg <- loadRuntimeConfig path
        rcOnDemandSchemas cfg `shouldBe` Nothing

    it "parses on_demand_schemas = true" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path "on_demand_schemas = true\n"
        Right cfg <- loadRuntimeConfig path
        rcOnDemandSchemas cfg `shouldBe` Just True

    it "parses on_demand_schemas = false" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path "on_demand_schemas = false\n"
        Right cfg <- loadRuntimeConfig path
        rcOnDemandSchemas cfg `shouldBe` Just False

    it "round-trips through save/load" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
            cfg  = defaultRuntimeConfig { rcOnDemandSchemas = Just True }
        saveRuntimeConfig path cfg
        Right back <- loadRuntimeConfig path
        rcOnDemandSchemas back `shouldBe` Just True

    it "onDemandSchemas defaults to False when the key is absent" $
      onDemandSchemas defaultRuntimeConfig `shouldBe` False

    it "onDemandSchemas returns True when the key is set" $
      onDemandSchemas (defaultRuntimeConfig { rcOnDemandSchemas = Just True }) `shouldBe` True

  describe "rcChannels" $ do
    it "defaultRuntimeConfig has empty rcChannels" $
      rcChannels defaultRuntimeConfig `shouldBe` Map.empty

  describe "migrateLegacyChannels" $ do
    let sigCfg = defaultSignalConfig { scAccount = Just "+15555550123"
                                     , scTextChunkLimit = Just 1998
                                     , scAllowFrom = AllowOnly (Set.fromList ["+15555550123"])
                                     }
        tgCfg = defaultTelegramConfig { tcToken = Just "123:ABCdef"
                                      , tcTextChunkLimit = Just 3900
                                      , tcAllowFrom = AllowOnly (Set.fromList ["111"])
                                      }

    it "migrates legacy [signal] to channel id 'signal'" $ do
      let cfg = defaultRuntimeConfig { rcSignal = Just sigCfg }
          migrated = migrateLegacyChannels cfg
      Map.lookup (ChannelId "signal") (rcChannels migrated)
        `shouldBe` Just (ChannelConfig { ccKind = Signal
                                       , ccLabel = Nothing
                                       , ccAccount = Just "+15555550123"
                                       , ccToken = Nothing
                                       , ccTextChunkLimit = Just 1998
                                       , ccAllowFrom = AllowOnly (Set.fromList ["+15555550123"])
                                       })

    it "migrates legacy [telegram] to channel id 'telegram'" $ do
      let cfg = defaultRuntimeConfig { rcTelegram = Just tgCfg }
          migrated = migrateLegacyChannels cfg
      Map.lookup (ChannelId "telegram") (rcChannels migrated)
        `shouldBe` Just (ChannelConfig { ccKind = Telegram
                                       , ccLabel = Nothing
                                       , ccAccount = Nothing
                                       , ccToken = Just "123:ABCdef"
                                       , ccTextChunkLimit = Just 3900
                                       , ccAllowFrom = AllowOnly (Set.fromList ["111"])
                                       })

    it "migrates both signal + telegram legacy sections" $ do
      let cfg = defaultRuntimeConfig { rcSignal = Just sigCfg, rcTelegram = Just tgCfg }
          migrated = migrateLegacyChannels cfg
      Map.member (ChannelId "signal") (rcChannels migrated) `shouldBe` True
      Map.member (ChannelId "telegram") (rcChannels migrated) `shouldBe` True

    it "preserves tcToken in ccToken on telegram migration" $ do
      let cfg = defaultRuntimeConfig { rcTelegram = Just tgCfg }
          migrated = migrateLegacyChannels cfg
      (ccToken =<< Map.lookup (ChannelId "telegram") (rcChannels migrated))
        `shouldBe` Just "123:ABCdef"

    it "does NOT overwrite when the channel id already exists" $ do
      let existing = ChannelConfig { ccKind = Signal
                                   , ccLabel = Just "Existing"
                                   , ccAccount = Just "+19999990000"
                                   , ccToken = Nothing
                                   , ccTextChunkLimit = Just 1000
                                   , ccAllowFrom = AllowAll
                                   }
          cfg = defaultRuntimeConfig { rcSignal = Just sigCfg
                                     , rcChannels = Map.fromList [(ChannelId "signal", existing)]
                                     }
          migrated = migrateLegacyChannels cfg
      Map.lookup (ChannelId "signal") (rcChannels migrated) `shouldBe` Just existing

    it "migrates a legacy section even when rcChannels is non-empty (coexistence)" $ do
      let prodTg = ChannelConfig { ccKind = Telegram
                                 , ccLabel = Just "Prod Telegram"
                                 , ccAccount = Nothing
                                 , ccToken = Nothing
                                 , ccTextChunkLimit = Nothing
                                 , ccAllowFrom = AllowAll
                                 }
          cfg = defaultRuntimeConfig { rcSignal = Just sigCfg
                                     , rcChannels = Map.fromList [(ChannelId "prod-telegram", prodTg)]
                                     }
          migrated = migrateLegacyChannels cfg
      Map.member (ChannelId "prod-telegram") (rcChannels migrated) `shouldBe` True
      Map.member (ChannelId "signal") (rcChannels migrated) `shouldBe` True

    it "does not migrate when the legacy section is absent" $ do
      let migrated = migrateLegacyChannels defaultRuntimeConfig
      rcChannels migrated `shouldBe` Map.empty

  describe "channel config TOML round-trip" $ do
    it "parses [channels.work-signal] with kind=signal" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path $ T.unlines
          [ "[channels.work-signal]"
          , "kind = \"signal\""
          , "label = \"Work Signal\""
          , "account = \"+15555550123\""
          , "text_chunk_limit = 1998"
          , "allow_from = [\"+15555550123\"]"
          ]
        Right cfg <- loadRuntimeConfig path
        Map.lookup (ChannelId "work-signal") (rcChannels cfg)
          `shouldBe` Just (ChannelConfig { ccKind = Signal
                                         , ccLabel = Just "Work Signal"
                                         , ccAccount = Just "+15555550123"
                                         , ccToken = Nothing
                                         , ccTextChunkLimit = Just 1998
                                         , ccAllowFrom = AllowOnly (Set.fromList ["+15555550123"])
                                         })

    it "parses [channels.dev-telegram] with kind=telegram and token" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path $ T.unlines
          [ "[channels.dev-telegram]"
          , "kind = \"telegram\""
          , "label = \"Dev Bot\""
          , "token = \"123:ABCdef\""
          , "text_chunk_limit = 3900"
          , "allow_from = [\"123456789\"]"
          ]
        Right cfg <- loadRuntimeConfig path
        Map.lookup (ChannelId "dev-telegram") (rcChannels cfg)
          `shouldBe` Just (ChannelConfig { ccKind = Telegram
                                         , ccLabel = Just "Dev Bot"
                                         , ccAccount = Nothing
                                         , ccToken = Just "123:ABCdef"
                                         , ccTextChunkLimit = Just 3900
                                         , ccAllowFrom = AllowOnly (Set.fromList ["123456789"])
                                         })

    it "round-trips save -> load for a populated channels map" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
            cfg = defaultRuntimeConfig
              { rcChannels = Map.fromList
                  [ (ChannelId "work-signal", ChannelConfig
                      { ccKind = Signal
                      , ccLabel = Just "Work Signal"
                      , ccAccount = Just "+15555550123"
                      , ccToken = Nothing
                      , ccTextChunkLimit = Just 1998
                      , ccAllowFrom = AllowOnly (Set.fromList ["+15555550123"])
                      } )
                  ]
              }
        saveRuntimeConfig path cfg
        result <- loadRuntimeConfig path
        result `shouldBe` Right cfg

    it "normalizes hand-written [channels.<id>] without a bare [channels] header" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path $ T.unlines
          [ "[channels.a-signal]"
          , "kind = \"signal\""
          , "account = \"+15555550100\""
          , "[channels.b-telegram]"
          , "kind = \"telegram\""
          ]
        Right cfg <- loadRuntimeConfig path
        Map.member (ChannelId "a-signal") (rcChannels cfg) `shouldBe` True
        Map.member (ChannelId "b-telegram") (rcChannels cfg) `shouldBe` True

    it "migrates a legacy [telegram] section into rcChannels on load" $
      withSystemTempDirectory "seal-config-test" $ \dir -> do
        let path = dir </> "config.toml"
        TIO.writeFile path $ T.unlines
          [ "[telegram]"
          , "token = \"999:legacy\""
          ]
        Right cfg <- loadRuntimeConfig path
        Map.lookup (ChannelId "telegram") (rcChannels cfg)
          `shouldBe` Just (ChannelConfig { ccKind = Telegram
                                         , ccLabel = Nothing
                                         , ccAccount = Nothing
                                         , ccToken = Just "999:legacy"
                                         , ccTextChunkLimit = Nothing
                                         , ccAllowFrom = AllowAll
                                         })

  describe "upsertChannel" $ do
    it "inserts a new channel" $ do
      let cfg = upsertChannel (ChannelId "new-signal")
                  (\c -> c { ccKind = Signal, ccAccount = Just "+15555550100" })
                  defaultRuntimeConfig
      Map.member (ChannelId "new-signal") (rcChannels cfg) `shouldBe` True

    it "updates an existing channel without clobbering other fields" $ do
      let existing = ChannelConfig { ccKind = Telegram
                                   , ccLabel = Just "Old"
                                   , ccAccount = Nothing
                                   , ccToken = Just "tok"
                                   , ccTextChunkLimit = Just 3900
                                   , ccAllowFrom = AllowAll
                                   }
          cfg0 = defaultRuntimeConfig
                   { rcChannels = Map.fromList [(ChannelId "tg", existing)] }
          cfg1 = upsertChannel (ChannelId "tg")
                   (\c -> c { ccLabel = Just "New" }) cfg0
      (ccLabel =<< Map.lookup (ChannelId "tg") (rcChannels cfg1)) `shouldBe` Just "New"
      (ccToken =<< Map.lookup (ChannelId "tg") (rcChannels cfg1)) `shouldBe` Just "tok"

  describe "deleteChannel" $ do
    it "removes a channel" $ do
      let chan = ChannelConfig { ccKind = Signal
                               , ccLabel = Nothing
                               , ccAccount = Just "+1"
                               , ccToken = Nothing
                               , ccTextChunkLimit = Nothing
                               , ccAllowFrom = AllowAll
                               }
          cfg0 = defaultRuntimeConfig
                   { rcChannels = Map.fromList [(ChannelId "sig", chan)] }
          cfg1 = deleteChannel (ChannelId "sig") cfg0
      Map.member (ChannelId "sig") (rcChannels cfg1) `shouldBe` False

    it "is a no-op when the channel is absent" $ do
      deleteChannel (ChannelId "missing") defaultRuntimeConfig
        `shouldBe` defaultRuntimeConfig
