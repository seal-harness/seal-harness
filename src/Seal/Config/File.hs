{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE PatternSynonyms #-}
-- | Load and save @config\/config.toml@ — the agent/operator-tunable runtime
-- configuration ('RuntimeConfig'). Absent file decodes as
-- 'defaultRuntimeConfig'. Writes are atomic (write @.tmp@, rename).
--
-- The security-critical, boot-only fields (vault settings + @untrusted_execution@)
-- have moved to 'Seal.Config.Security.SecurityConfig' (loaded from
-- @~\/.seal\/security.toml@). This split means a future @CONFIG_UPDATE@ opcode
-- (which operates on 'RuntimeConfig') and the HTTP Gateway's
-- @updateRuntimeConfig@ caller physically cannot express a change to the
-- security-critical fields — it is a compile error (design §4 Approach E).
module Seal.Config.File
  ( RuntimeConfig (..)
  , ProviderConfig (..)
  , RetrievalConfig (..)
  , DelegationFileConfig (..)
  , WebConfig (..)
  , EmbeddingConfig (..)
  , WorkdirConfig (..)
  , SkillsConfig (..)
  , AgentConfig (..)
  , StreamTimeoutFileConfig (..)
  , ToolTimeoutFileConfig (..)
  , AttachmentsFileConfig (..)
  , emptyAttachmentsFileConfig
  , ContextFileConfig (..)
  , defaultWarnAtPercent
  , warnAtPercentBounds
  , resolveContextThreshold
  , contextSectionMalformed
  , LimitBounds (..)
  , unsentMbBounds
  , fileMbBounds
  , filesPerMessageBounds
  , resolveAttachmentLimits
  , defaultRuntimeConfig
  , defaultRetrievalConfig
  , defaultRetrievalMaxScanBytes
  , defaultMaxTurns
  , defaultMaxModelRetries
  , defaultModelRetryBaseDelayMs
  , defaultDelegationConfig
  , defaultWebConfig
  , emptyProviderConfig
  , runtimeConfigCodec
  , loadRuntimeConfig
  , providerBaseUrl
  , providerDefaultModel
  , providerModels
  , retrievalMaxScanBytes
  , maxTurnsConfig
  , onDemandSchemas
  , defaultAutoloadSkill
  , resolvedAutoloadSkill
  , resolvedAvailableSkills
  , resolvedParallelToolGuidance
  , resolvedToolUseEnforcement
  , resolvedTaskCompletionGuidance
  , resolvedCredentialToolGuidance
  , resolvedAvailableAgents
  , saveRuntimeConfig
  , updateRuntimeConfig
  , upsertProvider
  , deleteProvider
  , migrateLegacyChannels
  , upsertChannel
  , deleteChannel
  , toolTimeoutConfig
  , toolTimeoutConfigCodec
  , streamTimeoutConfig
  , streamTimeoutConfigCodec
  ) where

import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Data.List.NonEmpty qualified as NonEmpty
import Data.Maybe (fromMaybe)
import Data.HashMap.Strict qualified as HashMap
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import System.Directory (doesFileExist, renameFile)
import System.IO.Unsafe (unsafePerformIO)
import Validation (Validation (..))

import Toml ((.=))
import Toml qualified
import Toml.Type.Key (pattern (:||))

import Seal.Attachment
  ( AttachmentLimits (..), maxAttachmentBytes, maxAttachmentsPerMessage, maxUnsentBytesPerSession )
import Seal.Signal.Config (SignalConfig (..), signalConfigCodec)
import Seal.Telegram.Config (TelegramConfig (..), telegramConfigCodec)
import Seal.Channels.Config (ChannelId (..), ChannelConfig (..), channelConfigCodec, keyChannelIdBiMap, fromSignalConfig, fromTelegramConfig)
import Seal.Core.AllowList (AllowList (..))
import Seal.Core.ChannelKind (ChannelKind (..))
import Seal.Gateway.Config (loadLegacyGatewayTable)
import Seal.Tools.Timeout
  ( ToolTimeoutConfig (..), defaultToolTimeoutConfig )

import Seal.Agent.StreamTimeout
  ( StreamTimeoutConfig (..), defaultStreamTimeoutConfig )

-- | The agent/operator-tunable runtime configuration persisted in
-- @config\/config.toml@. Every field is optional; a missing key decodes as
-- 'Nothing'. Security-critical boot-only fields (vault, untrusted_execution)
-- live in 'Seal.Config.Security.SecurityConfig' (loaded from
-- @security.toml@) and are NOT present here.
data RuntimeConfig = RuntimeConfig
  { rcDefaultProvider :: Maybe Text
    -- ^ Provider id used for new sessions (e.g. @\"anthropic\"@).
  , rcDefaultModel :: Maybe Text
    -- ^ Model id used for new sessions (e.g. @\"claude-opus-4-8\"@).
  , rcDefaultAgent :: Maybe Text
    -- ^ Agent def id used by default for agent-driven flows (set via
    -- @\/agent default@). 'Nothing' means no default agent is selected.
  , rcProviders :: Map Text ProviderConfig
    -- ^ Per-provider config sections (@[providers.<label>]@).
  , rcRetrieval :: Maybe RetrievalConfig
    -- ^ Optional @[retrieval]@ section (Dynamic Retrieval tuning). Absent
    -- means 'defaultRetrievalConfig' applies at resolution time.
  , rcSignal :: Maybe SignalConfig
    -- ^ Optional @[signal]@ section (Signal channel config). Absent means
    -- the Signal channel is not configured.
  , rcTelegram :: Maybe TelegramConfig
    -- ^ Optional @[telegram]@ section (Telegram channel config). Absent
    -- means the Telegram channel is not configured.
  , rcDebugSessionTranscript :: Maybe Bool
    -- ^ Optional @debug_session_transcript@ flag. When @true@, every
    -- 'CompletionRequest' sent to the LLM is also appended (redundantly,
    -- in full) to a @requests.jsonl@ file alongside the session's
    -- @conversation.jsonl@ / @entries.jsonl@. The contract: each line is
    -- the complete JSON-encoded 'CompletionRequest' exactly as passed to
    -- the provider, including the full @crMessages@ history. Used to
    -- debug whether the indexed transcript storage format is correctly feeding the
    -- session history to the LLM. Absent (the default) means the file is
    -- not written.
  , rcDebugModelResponses :: Maybe Bool
  , rcMaxModelRetries :: Maybe Int
  , rcRetryBaseDelayMs :: Maybe Int
    -- ^ Optional @debug_model_responses@ flag. When @true@, the exact
    -- raw 'StreamEvent' values received from the model at every turn
    -- are written to a @responses.jsonl@ file alongside the session's
    -- other debug files. Independent from @debug_session_transcript@
    -- (which controls @requests.jsonl@). Absent (the default) means
    -- the file is not written.
  , rcOnDemandSchemas :: Maybe Bool
    -- ^ Optional @on_demand_schemas@ flag. When @true@, the full
    -- @input_schema@ JSON for every opcode is replaced with a minimal
    -- stub (@{\"type\":\"object\"}@) in the @tools@ field of each
    -- 'CompletionRequest' (saving tokens on every turn), and a
    -- read-only @OPCODE_DESCRIBE@ / @OPCODE_LIST@ pair is registered so
    -- the model can retrieve an opcode's full input/output schema
    -- on-demand before calling it. Absent (the default) preserves the
    -- existing behavior: full schemas are sent inline and the describe
    -- opcodes are not registered.
  , rcDelegation :: Maybe DelegationFileConfig
    -- ^ Optional @[delegation]@ section (subagent spawning tunables).
    -- Absent means 'defaultDelegationConfig' applies at resolution time.
  , rcWeb :: Maybe WebConfig
    -- ^ Optional @[web]@ section (web tool config: search endpoint +
    -- fetch/search allow-lists + max fetch bytes). Absent means the web
    -- tools are fail-closed (no endpoint configured).
  , rcWorkdir :: Maybe WorkdirConfig
    -- ^ Optional @[workdir]@ section (per-session workdir lifecycle).
    -- Absent means defaults apply (persist, no chroot — chroot is
    -- deferred). Per-session workdirs are always on regardless of this
    -- section; this config only controls cleanup-on-exit.
  , rcSkills :: Maybe SkillsConfig
    -- ^ Optional @[skills]@ section (skill auto-injection at session
    -- start). Absent means the built-in default applies: the
    -- @seal-usage@ skill is auto-injected into the system prompt. Set
    -- @[skills] autoload = ""@ to disable auto-injection explicitly.
  , rcAgent :: Maybe AgentConfig
    -- ^ Optional @[agent]@ section (static behavioral guidance blocks
    -- injected into the system prompt). Absent means all three blocks
    -- are injected (the defaults); individual flags disable each block.
  , rcMaxTurns :: Maybe Int
    -- ^ Optional top-level @max_turns@ key: the maximum number of
    -- tool-use iterations per turn before the loop stops. Absent →
    -- 'defaultMaxTurns' (200). Values < 1 are clamped to 1 at resolution
    -- time. Mirrors Hermes' default.
  , rcToolTimeout :: Maybe ToolTimeoutFileConfig
    -- ^ Optional @[tool_timeout]@ section (per-call timeout/abort/retry
    -- behavior for opcode dispatch). Absent means
    -- 'Seal.Tools.Timeout.defaultToolTimeoutConfig' applies at resolution
    -- time. Each field inside is optional too; the resolver fills defaults.
  , rcStreamTimeout :: Maybe StreamTimeoutFileConfig
    -- ^ Optional @[stream_timeout]@ section (the agent loop's
    -- provider-stream watchdog: idle stall detection + total-cap
    -- backstop). Absent means 'defaultStreamTimeoutConfig' applies at
    -- resolution time ('streamTimeoutConfig'). Each field inside is
    -- optional too; the resolver fills defaults.
  , rcEmbedding :: Maybe EmbeddingConfig
    -- ^ Optional @[embedding]@ section (semantic search backend for
    -- memory). Absent means the null backend is used (substring search
    -- only). Set @backend = "engram"@ to enable engram subprocess search.
  , rcChannels :: Map ChannelId ChannelConfig
    -- ^ Per-channel config sections (@[channels.\<id\>]@). Multi-instance
    -- chat channel management (design §3.1). Legacy @[signal]@\/@[telegram]@
    -- sections are migrated into this map at load time ('migrateLegacyChannels').
  , rcAttachments :: Maybe AttachmentsFileConfig
    -- ^ Optional @[attachments]@ section: limits on files people attach
    -- to messages. Absent means the built-in limits apply. Changed only by
    -- a person (the settings route or the file), never by an opcode.
  , rcContext :: Maybe ContextFileConfig
    -- ^ Optional @[context]@ section: when to warn that a session's context
    -- is nearly full. Absent means the built-in threshold applies. Changed
    -- only by a person (the settings route or the file), never by an opcode.
  } deriving stock (Eq, Show)

-- | The @[attachments]@ section. Every key is optional; an absent or
-- out-of-range value means the built-in default ('resolveAttachmentLimits').
data AttachmentsFileConfig = AttachmentsFileConfig
  { afcMaxUnsentMbPerSession :: Maybe Int
    -- ^ The most MB of uploaded-but-unsent files one session may hold.
  , afcMaxFileMb :: Maybe Int
    -- ^ The largest file, in MB.
  , afcMaxFilesPerMessage :: Maybe Int
    -- ^ The most files one message may carry.
  } deriving stock (Eq, Show)

emptyAttachmentsFileConfig :: AttachmentsFileConfig
emptyAttachmentsFileConfig = AttachmentsFileConfig
  { afcMaxUnsentMbPerSession = Nothing
  , afcMaxFileMb = Nothing
  , afcMaxFilesPerMessage = Nothing
  }

-- | The @[context]@ section: when to warn that a session's context is nearly
-- full. Every key is optional; an absent or out-of-range value means the
-- built-in default ('resolveContextThreshold'). Changed only by a person (the
-- settings route or the file), never by an opcode.
data ContextFileConfig = ContextFileConfig
  { cfcWarnAtPercent :: Maybe Int
    -- ^ The percentage of the model's context window at or above which the
    -- person is warned, once per session.
  , cfcMalformed :: Bool
    -- ^ The file held a @warn_at_percent@ that is not a whole number.
    -- 'Toml.dioptional' demotes such a value to \"absent\", so
    -- 'contextSectionMalformed' detects it and this records it, letting the
    -- resolver warn without refusing the whole file.
  } deriving stock (Eq, Show)

-- | The built-in threshold: 80 percent of the context window.
defaultWarnAtPercent :: Int
defaultWarnAtPercent = 80

-- | @warn_at_percent@: 1 to 100 percent.
warnAtPercentBounds :: LimitBounds
warnAtPercentBounds = LimitBounds { _limitBounds_min = 1, _limitBounds_max = 100 }

-- | The allowed range of one setting, both ends included.
data LimitBounds = LimitBounds
  { _limitBounds_min :: !Int
  , _limitBounds_max :: !Int
  } deriving stock (Eq, Show)

-- | @max_unsent_mb_per_session@: 1 to 2048 MB.
unsentMbBounds :: LimitBounds
unsentMbBounds = LimitBounds { _limitBounds_min = 1, _limitBounds_max = 2048 }

-- | @max_file_mb@: 1 to 200 MB (the storage ceiling).
fileMbBounds :: LimitBounds
fileMbBounds = LimitBounds { _limitBounds_min = 1, _limitBounds_max = 200 }

-- | @max_files_per_message@: 1 to 50.
filesPerMessageBounds :: LimitBounds
filesPerMessageBounds = LimitBounds { _limitBounds_min = 1, _limitBounds_max = 50 }

-- | The attachment limits in effect, and a warning for each configured
-- value that is out of range (that value falls back to its default).
resolveAttachmentLimits :: RuntimeConfig -> (AttachmentLimits, [Text])
resolveAttachmentLimits cfg =
  ( AttachmentLimits
      { _attachmentLimits_maxFileBytes = mb fileMb
      , _attachmentLimits_maxFilesPerMessage = files
      , _attachmentLimits_maxUnsentBytesPerSession = mb unsentMb
      }
  , concat [fileWarn, filesWarn, unsentWarn] )
  where
    sec = fromMaybe emptyAttachmentsFileConfig (rcAttachments cfg)
    mb n = n * 1024 * 1024
    pick key bounds dflt = \case
      Nothing -> (dflt, [])
      Just n
        | n >= _limitBounds_min bounds && n <= _limitBounds_max bounds -> (n, [])
        | otherwise ->
            ( dflt
            , [ "[attachments] " <> key <> " = " <> T.pack (show n) <> " is outside "
                <> T.pack (show (_limitBounds_min bounds)) <> ".." <> T.pack (show (_limitBounds_max bounds))
                <> "; using the default " <> T.pack (show dflt) ] )
    (fileMb, fileWarn) = pick "max_file_mb" fileMbBounds (maxAttachmentBytes `div` (1024 * 1024)) (afcMaxFileMb sec)
    (files, filesWarn) = pick "max_files_per_message" filesPerMessageBounds maxAttachmentsPerMessage (afcMaxFilesPerMessage sec)
    (unsentMb, unsentWarn) = pick "max_unsent_mb_per_session" unsentMbBounds (maxUnsentBytesPerSession `div` (1024 * 1024)) (afcMaxUnsentMbPerSession sec)

-- | The context-window warning threshold in effect, and a warning for a
-- configured value that is out of range (that value falls back to the
-- default). The same contract as 'resolveAttachmentLimits'.
resolveContextThreshold :: RuntimeConfig -> (Int, [Text])
resolveContextThreshold cfg =
  case cfcWarnAtPercent sec of
    _ | cfcMalformed sec ->
          ( defaultWarnAtPercent
          , [ "[context] warn_at_percent is not a whole number; using the default "
              <> T.pack (show defaultWarnAtPercent) ] )
    Nothing -> (defaultWarnAtPercent, [])
    Just n
      | n >= _limitBounds_min warnAtPercentBounds
      , n <= _limitBounds_max warnAtPercentBounds -> (n, [])
      | otherwise ->
          ( defaultWarnAtPercent
          , [ "[context] warn_at_percent = " <> T.pack (show n) <> " is outside "
              <> T.pack (show (_limitBounds_min warnAtPercentBounds)) <> ".."
              <> T.pack (show (_limitBounds_max warnAtPercentBounds))
              <> "; using the default " <> T.pack (show defaultWarnAtPercent) ] )
  where
    sec = fromMaybe (ContextFileConfig Nothing False) (rcContext cfg)

-- | 'True' when @[context]@ is present in the document but does not decode —
-- a @warn_at_percent@ that is not a whole number.
--
-- 'Toml.dioptional' demotes exactly this case to \"absent\" (see
-- 'Seal.Config.Migrate'), so presence has to be asked at the AST level, the
-- same way that module does. An absent table, or one without the key, is NOT
-- malformed: both are legitimate ways to say \"use the default\".
contextSectionMalformed :: Toml.TOML -> Bool
contextSectionMalformed toml
  | not present = False   -- absent, or no warn_at_percent: use the default
  | otherwise   = not (all isWhole values) || subTable
  where
    isWhole (Toml.AnyValue v) = case v of
      Toml.Integer _ -> True
      _              -> False
    -- Every spelling tomland accepts for this key must be a whole number:
    --
    --   [context] warn_at_percent = 60   -> a pair inside the "context" table
    --   context.warn_at_percent = 60     -> a two-piece key in 'tomlPairs'
    --   [context.warn_at_percent] ...    -> the key became a sub-table
    --
    -- 'Seal.Config.Security' has the same multi-spelling problem for its own
    -- sections, and asks it at the AST level for the same reason:
    -- 'Toml.dioptional' would demote all of these to "absent".
    pieces key = map Toml.unPiece (NonEmpty.toList (Toml.unKey key))
    dotted   = [ pv | (key, pv) <- HashMap.toList (Toml.tomlPairs toml)
                    , pieces key == ["context", "warn_at_percent"] ]
    inTable  = [ pv | (piece, node) <- HashMap.toList (Toml.tomlTables toml)
                    , Toml.unPiece piece == "context"
                    , Toml.Leaf _ value <- [node]
                    , (key, pv) <- HashMap.toList (Toml.tomlPairs value)
                    , pieces key == ["warn_at_percent"] ]
    -- @[context.warn_at_percent]@ makes the key a table where a number belongs.
    -- In 'tomlTables' the map key is a 'Toml.Piece' and the node carries the
    -- whole 'Toml.Key' as its prefix.
    subTable = not (null [ () | (piece, Toml.Leaf prefix _) <- HashMap.toList (Toml.tomlTables toml)
                              , Toml.unPiece piece == "context"
                              , pieces prefix == ["context", "warn_at_percent"] ])
    values  = dotted <> inTable
    present = not (null values) || subTable

-- | One @[providers.<label>]@ section: per-provider overrides.
data ProviderConfig = ProviderConfig
  { pcDefaultModel :: Maybe Text
  , pcBaseUrl      :: Maybe Text
  , pcModels       :: Maybe [Text]
    -- ^ Models the operator frequently uses with this provider. Surfaced as
    -- suggestions in the "new tab" model combobox; a free-form model id is
    -- still accepted. Absent means no suggestions.
  } deriving stock (Eq, Show)

-- | The @[retrieval]@ section: Dynamic Retrieval tuning. Every field is
-- optional; a missing key decodes as 'Nothing' and the resolved default
-- applies at the call site.
newtype RetrievalConfig = RetrievalConfig
  { rcMaxScanBytes :: Maybe Int
    -- ^ Operator-configured upper bound on bytes scanned per 'FILE_READ'
    -- (and future retrieval opcodes). Absent → 'defaultRetrievalMaxScanBytes'.
  } deriving stock (Eq, Show)

-- | The @[delegation]@ section (subagent spawning tunables). Every field is
-- optional; a missing key decodes as 'Nothing' and the resolver falls back to
-- the compiled-in default. Mirrors Hermes' @delegation.*@ config knobs.
data DelegationFileConfig = DelegationFileConfig
  { dfcMaxConcurrentChildren :: Maybe Int
    -- ^ Cap on parallel children per AGENT_START batch. Default 3, floor 1.
  , dfcChildTimeoutSeconds  :: Maybe Double
    -- ^ Hard per-child timeout in seconds. Default 600, floor 30.
  , dfcMaxSpawnDepth         :: Maybe Int
    -- ^ Max delegation tree depth. Default 3, clamped to [1,3].
  , dfcOrchestratorEnabled   :: Maybe Bool
    -- ^ Kill switch for the orchestrator role. Default True.
  , dfcProvider              :: Maybe Text
    -- ^ Per-child provider override (route subagents to a different provider).
  , dfcModel                 :: Maybe Text
    -- ^ Per-child model override.
  , dfcBaseUrl               :: Maybe Text
    -- ^ Per-child base URL override (OpenAI-compatible direct endpoint).
  , dfcApiKey                :: Maybe Text
    -- ^ Per-child API key override (used when @dfcBaseUrl@ is set).
  , dfcApiMode               :: Maybe Text
    -- ^ Per-child API mode override (@chat_completions@ /
    -- @anthropic_messages@).
  , dfcSubagentAutoApprove   :: Maybe Bool
    -- ^ Whether subagent dangerous-command approvals auto-approve. Default
    -- False (auto-deny). Not yet wired; reserved for future use.
  } deriving stock (Eq, Show)

-- | The @[tool_timeout]@ section: per-call timeout/abort/retry behavior for
-- opcode dispatch. Every field is optional at the TOML layer; a missing key
-- decodes as 'Nothing' and the resolver ('toolTimeoutConfig') fills the
-- compiled-in default at resolution time. Mirrors the @delegation.*@ pattern
-- ('DelegationFileConfig').
data ToolTimeoutFileConfig = ToolTimeoutFileConfig
  { ttfcDefaultSeconds  :: Maybe Int
    -- ^ Default per-call timeout in seconds (default 120).
  , ttfcMaxSeconds      :: Maybe Int
    -- ^ Hard cap in seconds (default 600).
  , ttfcRetryMax        :: Maybe Int
    -- ^ Max retry attempts (default 3).
  , ttfcRetryBaseMicros :: Maybe Int
    -- ^ Base delay between retries in microseconds (default 2_000_000).
  , ttfcRetryFactor     :: Maybe Double
    -- ^ Backoff multiplier (default 2.0).
  , ttfcKillGraceMicros :: Maybe Int
    -- ^ SIGTERM→SIGKILL grace period in microseconds (default 5_000_000).
  , ttfcMaxOutputBytes  :: Maybe Int
    -- ^ Bounded output cap in bytes (default 50_000).
  , ttfcAbortPollMicros :: Maybe Int
    -- ^ Abort-poll interval in microseconds (default 100_000).
  } deriving stock (Eq, Show)

-- | The @[stream_timeout]@ section: the agent loop's provider-stream
-- watchdog windows. Every field is optional at the TOML layer; a missing
-- key decodes as 'Nothing' and the resolver ('streamTimeoutConfig') fills
-- the compiled-in default at resolution time. Mirrors the @[tool_timeout]@
-- pattern. Seconds are plain integers here (the way an operator writes
-- them); the resolver converts to the runtime 'Double' form.
data StreamTimeoutFileConfig = StreamTimeoutFileConfig
  { stfcIdleSeconds  :: Maybe Int
    -- ^ Kill a stream that has received no chunk for this long
    -- (default 300 — unchanged stall detection).
  , stfcTotalSeconds :: Maybe Int
    -- ^ Backstop: kill a stream that has run this long, however actively
    -- it is receiving. Default 1800 — raised from the old flat 5-minute
    -- total cap, which killed every legitimately-long generation
    -- (#369).
  } deriving stock (Eq, Show)

-- | The @[embedding]@ section: semantic search backend for the memory
-- system. Every field is optional; a missing key decodes as 'Nothing' and
-- the null backend is used (substring search only). Set @backend = "engram"@
-- to enable engram subprocess search; @binary_path@ defaults to
-- @~\/.local\/bin\/engram@ and @index_path@ defaults to
-- @~\/.seal\/memory\/engram.db@.
data EmbeddingConfig = EmbeddingConfig
  { ecBackend    :: Maybe Text
    -- ^ Backend name: @engram@ or @null@. Absent → @null@.
  , ecBinaryPath :: Maybe Text
    -- ^ Absolute path to the engram binary. Absent → @~\/.local\/bin\/engram@.
  , ecIndexPath  :: Maybe Text
    -- ^ Path to the engram index file. Absent → @~\/.seal\/memory\/engram.db@.
  } deriving stock (Eq, Show)

emptyProviderConfig :: ProviderConfig
emptyProviderConfig = ProviderConfig Nothing Nothing Nothing

-- | The @[web]@ section: web tool configuration. Every field is optional;
-- a missing key decodes as 'Nothing' and the resolved default applies at
-- the call site.
data WebConfig = WebConfig
  { wcSearchEndpoint  :: Maybe Text
    -- ^ The search API endpoint URL (e.g.
    -- @https://api.tavily.com/search@). Absent → WEB_SEARCH is
    -- fail-closed (returns \"no search endpoint configured\").
  , wcSearchAllowList :: Maybe [Text]
    -- ^ Allowed domains for WEB_SEARCH results (empty = all allowed).
    -- Currently advisory (the search endpoint is operator-trusted); future
    -- filtering of result URLs would use this.
  , wcFetchAllowList  :: Maybe [Text]
    -- ^ Allowed domains for WEB_FETCH (empty = all allowed, subject to
    -- SSRF protection). Absent → all domains allowed.
  , wcMaxFetchBytes   :: Maybe Int
    -- ^ Operator-configured byte ceiling for WEB_FETCH. Absent →
    -- 'defaultRetrievalMaxScanBytes' (128 KiB).
  , wcSearchProvider :: Maybe Text
    -- ^ Which search backend to use: @parallel@ (default), @searxng@,
    -- @exa@, @firecrawl@, or @custom@. Absent → auto-select ('parallel').
  , wcSearchMaxResults :: Maybe Int
    -- ^ Max results per search (default: 10).
  , wcSearXngUrl     :: Maybe Text
    -- ^ SearXNG instance URL (default: @http://localhost:8888@).
  , wcSearchAuthKey  :: Maybe Text
    -- ^ Vault key name for the search provider's API key.
  } deriving stock (Eq, Show)

-- | Starting state: all fields absent, before @\/vault setup@ is run.
defaultRuntimeConfig :: RuntimeConfig
defaultRuntimeConfig = RuntimeConfig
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
  , rcToolTimeout      = Nothing
  , rcStreamTimeout    = Nothing
  , rcEmbedding        = Nothing
  , rcChannels         = Map.empty
  , rcAttachments      = Nothing
  , rcContext          = Nothing
  }

-- | 'WebConfig' with all fields absent (operator did not set them).
defaultWebConfig :: WebConfig
defaultWebConfig = WebConfig
  { wcSearchEndpoint  = Nothing
  , wcSearchAllowList = Nothing
  , wcFetchAllowList  = Nothing
  , wcMaxFetchBytes   = Nothing
  , wcSearchProvider = Nothing
  , wcSearchMaxResults = Nothing
  , wcSearXngUrl = Nothing
  , wcSearchAuthKey = Nothing
  }

-- | The @[workdir]@ section: per-session workdir lifecycle. Every field
-- is optional; a missing key decodes as 'Nothing' and the default applies.
newtype WorkdirConfig = WorkdirConfig
  { wdcCleanupOnExit :: Maybe Bool
    -- ^ Remove the workdir when the session ends. Absent = false
    -- (persist for inspection).
  } deriving stock (Eq, Show)

-- | The @[skills]@ section: skill auto-injection + catalog at session start.
-- Every field is optional; a missing key decodes as 'Nothing' and the
-- resolved default applies at the call site.
data SkillsConfig = SkillsConfig
  { scAutoload :: Maybe Text
    -- ^ The skill id to auto-inject into the system prompt at session
    -- start. Absent (the default) means @\"seal-usage\"@ is injected. An
    -- empty string (@\"\"@) explicitly disables auto-injection. Any other
    -- value overrides the injected skill id.
  , scAvailableSkills :: Maybe Bool
    -- ^ Whether to inject the @\<available_skills\>@ catalog (a grouped
    -- listing of all skill ids + descriptions) into the system prompt so
    -- the model discovers and uses skills. Absent (the default) means
    -- @true@ (the catalog is injected when at least one skill exists).
    -- Set @available_skills = false@ to disable.
  } deriving stock (Eq, Show)

-- | The @[agent]@ section: static behavioral guidance blocks injected
-- into the system prompt. Every field is optional; a missing key decodes
-- as 'Nothing' and the resolved default (the block is injected) applies.
-- Each block is a few sentences of operational guidance; setting a flag
-- to @false@ disables that block.
data AgentConfig = AgentConfig
  { acParallelToolGuidance :: Maybe Bool
    -- ^ Whether to inject the parallel tool-call guidance ("batch
    -- independent tool calls into one turn"). Absent (the default) →
    -- @true@ (injected).
  , acToolUseEnforcement :: Maybe Bool
    -- ^ Whether to inject the tool-use enforcement guidance ("call the
    -- tool; don't describe calling it"). Absent → @true@.
  , acTaskCompletionGuidance :: Maybe Bool
    -- ^ Whether to inject the task-completion / anti-fabrication guidance
    -- ("don't stop after a stub; don't fabricate output when blocked").
    -- Absent → @true@.
  , acCredentialToolGuidance :: Maybe Bool
    -- ^ Whether to inject the credential-bearing-tool guidance ("use
    -- BIN_EXEC for git/gh — credentials are injected only via BIN_EXEC").
    -- Absent → @true@.
  , acAvailableAgents :: Maybe Bool
    -- ^ Whether to inject the @\<available_agents\>@ catalog (a grouped
    -- listing of all agent-def ids + roles + descriptions) into the
    -- system prompt so the model discovers and delegates to agents.
    -- Absent (the default) → @true@. Set @available_agents = false@ to
    -- disable (issue #154 §3.4).
  } deriving stock (Eq, Show)

-- | 'RetrievalConfig' with all fields absent (operator did not set them).
defaultRetrievalConfig :: RetrievalConfig
defaultRetrievalConfig = RetrievalConfig { rcMaxScanBytes = Nothing }

-- | 'DelegationFileConfig' with all fields absent (operator did not set them).
-- The resolver ('Seal.Agent.Runtime.Delegation.resolveDelegationConfig')
-- fills in the compiled-in defaults.
defaultDelegationConfig :: DelegationFileConfig
defaultDelegationConfig = DelegationFileConfig
  { dfcMaxConcurrentChildren = Nothing
  , dfcChildTimeoutSeconds   = Nothing
  , dfcMaxSpawnDepth          = Nothing
  , dfcOrchestratorEnabled    = Nothing
  , dfcProvider               = Nothing
  , dfcModel                  = Nothing
  , dfcBaseUrl                 = Nothing
  , dfcApiKey                  = Nothing
  , dfcApiMode                 = Nothing
  , dfcSubagentAutoApprove    = Nothing
  }

-- | The compiled-in default for the operator ceiling on bytes scanned per
-- retrieval (≥ the prior 'FILE_READ' 65536 bound). Used when the
-- @[retrieval]@ section is absent or its @max_scan_bytes@ key is missing.
defaultRetrievalMaxScanBytes :: Int
defaultRetrievalMaxScanBytes = 131072   -- 128 KiB

-- | The compiled-in default for @max_model_retries@: how many times a failed
-- model call is retried before the turn gives up. Used by
-- 'Seal.Core.TurnEngine.modelRetriesFromConfig' and written out by the
-- first-run @config.toml@ template, so a change lands in both.
defaultMaxModelRetries :: Int
defaultMaxModelRetries = 3

-- | The compiled-in default for @model_retry_base_delay_ms@: the delay before
-- the first retry. Same two consumers as 'defaultMaxModelRetries'.
defaultModelRetryBaseDelayMs :: Int
defaultModelRetryBaseDelayMs = 1000

-- | The compiled-in default for the maximum tool-use iterations per turn.
-- Used when the @max_turns@ key is absent (or the whole config is absent).
-- Raised from 90: long tool-driven tasks routinely hit the old ceiling.
defaultMaxTurns :: Int
defaultMaxTurns = 200

-- | Resolve the per-turn max-iterations bound from the loaded config. Absent
-- or non-positive values fall back to 'defaultMaxTurns'; values below 1 are
-- clamped to 1 (one tool call before the stop).
maxTurnsConfig :: RuntimeConfig -> Int
maxTurnsConfig cfg = case rcMaxTurns cfg of
  Nothing      -> defaultMaxTurns
  Just n | n < 1 -> 1
  Just n       -> n

-- | Resolve the effective 'ToolTimeoutConfig': the config-file section if
-- present (with defaults filling absent fields), else
-- 'defaultToolTimeoutConfig'.
toolTimeoutConfig :: RuntimeConfig -> ToolTimeoutConfig
toolTimeoutConfig cfg = case rcToolTimeout cfg of
  Nothing    -> defaultToolTimeoutConfig
  Just ttfc  -> ToolTimeoutConfig
    { ttcDefaultSeconds  = fromMaybe (ttcDefaultSeconds  defaultToolTimeoutConfig) (ttfcDefaultSeconds  ttfc)
    , ttcMaxSeconds      = fromMaybe (ttcMaxSeconds      defaultToolTimeoutConfig) (ttfcMaxSeconds      ttfc)
    , ttcRetryMax        = fromMaybe (ttcRetryMax        defaultToolTimeoutConfig) (ttfcRetryMax        ttfc)
    , ttcRetryBaseMicros = fromMaybe (ttcRetryBaseMicros defaultToolTimeoutConfig) (ttfcRetryBaseMicros ttfc)
    , ttcRetryFactor     = fromMaybe (ttcRetryFactor     defaultToolTimeoutConfig) (ttfcRetryFactor     ttfc)
    , ttcKillGraceMicros = fromMaybe (ttcKillGraceMicros defaultToolTimeoutConfig) (ttfcKillGraceMicros ttfc)
    , ttcMaxOutputBytes  = fromMaybe (ttcMaxOutputBytes  defaultToolTimeoutConfig) (ttfcMaxOutputBytes  ttfc)
    , ttcAbortPollMicros = fromMaybe (ttcAbortPollMicros defaultToolTimeoutConfig) (ttfcAbortPollMicros ttfc)
    }

-- | Resolve the effective 'StreamTimeoutConfig': the config-file section
-- if present (with defaults filling absent fields), else
-- 'defaultStreamTimeoutConfig'. Values below 1 clamp to 1 — a
-- non-positive window would kill every stream instantly, which is never
-- what an operator meant to configure.
streamTimeoutConfig :: RuntimeConfig -> StreamTimeoutConfig
streamTimeoutConfig cfg = case rcStreamTimeout cfg of
  Nothing   -> defaultStreamTimeoutConfig
  Just stfc -> StreamTimeoutConfig
    { stcIdleSeconds  = fromIntegral (clampMin (fromMaybe idleDefault  (stfcIdleSeconds  stfc)))
    , stcTotalSeconds = fromIntegral (clampMin (fromMaybe totalDefault (stfcTotalSeconds stfc)))
    }
  where
    idleDefault = truncate (stcIdleSeconds  defaultStreamTimeoutConfig) :: Int
    totalDefault = truncate (stcTotalSeconds defaultStreamTimeoutConfig) :: Int
    clampMin n = max n 1

-- ---------------------------------------------------------------------------
-- Codec
-- ---------------------------------------------------------------------------

-- | Bidirectional tomland codec for 'RuntimeConfig'.
-- 'Toml.dioptional' wraps each key: absent → 'Nothing' on decode,
-- 'Nothing' → key omitted on encode.
runtimeConfigCodec :: Toml.TomlCodec RuntimeConfig
runtimeConfigCodec = RuntimeConfig
  <$> Toml.dioptional (Toml.text "default_provider") .= rcDefaultProvider
  <*> Toml.dioptional (Toml.text "default_model")    .= rcDefaultModel
  <*> Toml.dioptional (Toml.text "default_agent")    .= rcDefaultAgent
  <*> Toml.tableMap Toml._KeyText (Toml.table providerConfigCodec) "providers" .= rcProviders
  <*> Toml.dioptional (Toml.table retrievalConfigCodec "retrieval") .= rcRetrieval
  <*> Toml.dioptional (Toml.table signalConfigCodec "signal")       .= rcSignal
  <*> Toml.dioptional (Toml.table telegramConfigCodec "telegram")   .= rcTelegram
  <*> Toml.dioptional (Toml.bool "debug_session_transcript") .= rcDebugSessionTranscript
  <*> Toml.dioptional (Toml.bool "debug_model_responses") .= rcDebugModelResponses
  <*> Toml.dioptional (Toml.int "max_model_retries") .= rcMaxModelRetries
  <*> Toml.dioptional (Toml.int "model_retry_base_delay_ms") .= rcRetryBaseDelayMs
  <*> Toml.dioptional (Toml.bool "on_demand_schemas") .= rcOnDemandSchemas
  <*> Toml.dioptional (Toml.table delegationConfigCodec "delegation") .= rcDelegation
  <*> Toml.dioptional (Toml.table webConfigCodec "web") .= rcWeb
  <*> Toml.dioptional (Toml.table workdirConfigCodec "workdir") .= rcWorkdir
  <*> Toml.dioptional (Toml.table skillsConfigCodec "skills")   .= rcSkills
  <*> Toml.dioptional (Toml.table agentConfigCodec "agent")     .= rcAgent
  <*> Toml.dioptional (Toml.int "max_turns")                    .= rcMaxTurns
  <*> Toml.dioptional (Toml.table toolTimeoutConfigCodec "tool_timeout") .= rcToolTimeout
  <*> Toml.dioptional (Toml.table streamTimeoutConfigCodec "stream_timeout") .= rcStreamTimeout
  <*> Toml.dioptional (Toml.table embeddingConfigCodec "embedding")       .= rcEmbedding
  <*> Toml.tableMap keyChannelIdBiMap (Toml.table channelConfigCodec) "channels" .= rcChannels
  <*> Toml.dioptional (Toml.table attachmentsConfigCodec "attachments") .= rcAttachments
  <*> Toml.dioptional (Toml.table contextConfigCodec "context") .= rcContext

-- | Bidirectional tomland codec for the @[context]@ section.
contextConfigCodec :: Toml.TomlCodec ContextFileConfig
contextConfigCodec = ContextFileConfig
  <$> Toml.dioptional (Toml.int "warn_at_percent") .= cfcWarnAtPercent
  -- Not a key in the file: it records a value the codec could not read, and
  -- 'noteMalformedContext' sets it. Always False from the file itself.
  <*> pure False

-- | Bidirectional tomland codec for the @[attachments]@ section.
attachmentsConfigCodec :: Toml.TomlCodec AttachmentsFileConfig
attachmentsConfigCodec = AttachmentsFileConfig
  <$> Toml.dioptional (Toml.int "max_unsent_mb_per_session") .= afcMaxUnsentMbPerSession
  <*> Toml.dioptional (Toml.int "max_file_mb") .= afcMaxFileMb
  <*> Toml.dioptional (Toml.int "max_files_per_message") .= afcMaxFilesPerMessage

-- | Bidirectional tomland codec for one @[providers.<label>]@ section.
providerConfigCodec :: Toml.TomlCodec ProviderConfig
providerConfigCodec = ProviderConfig
  <$> Toml.dioptional (Toml.text "default_model") .= pcDefaultModel
  <*> Toml.dioptional (Toml.text "base_url")      .= pcBaseUrl
  <*> Toml.dioptional (arrayOfText "models")      .= pcModels

-- | Bidirectional tomland codec for the @[tool_timeout]@ section. Every
-- field is optional at the TOML layer; a missing key decodes as 'Nothing'
-- and the resolver ('toolTimeoutConfig') fills the default at resolution
-- time. This means an operator can set only the knobs they care about
-- (e.g. @[tool_timeout] default_seconds = 300@) and inherit the rest.
toolTimeoutConfigCodec :: Toml.TomlCodec ToolTimeoutFileConfig
toolTimeoutConfigCodec = ToolTimeoutFileConfig
  <$> Toml.dioptional (Toml.int    "default_seconds")   .= ttfcDefaultSeconds
  <*> Toml.dioptional (Toml.int    "max_seconds")       .= ttfcMaxSeconds
  <*> Toml.dioptional (Toml.int    "retry_max")         .= ttfcRetryMax
  <*> Toml.dioptional (Toml.int    "retry_base_micros") .= ttfcRetryBaseMicros
  <*> Toml.dioptional (Toml.double "retry_factor")      .= ttfcRetryFactor
  <*> Toml.dioptional (Toml.int    "kill_grace_micros") .= ttfcKillGraceMicros
  <*> Toml.dioptional (Toml.int    "max_output_bytes")  .= ttfcMaxOutputBytes
  <*> Toml.dioptional (Toml.int    "abort_poll_micros") .= ttfcAbortPollMicros

-- | Bidirectional tomland codec for the @[stream_timeout]@ section. Every
-- field is optional at the TOML layer; a missing key decodes as 'Nothing'
-- and the resolver ('streamTimeoutConfig') fills the default at
-- resolution time. This means an operator can set only the knob they care
-- about (e.g. @[stream_timeout] total_seconds = 3600@) and inherit the rest.
streamTimeoutConfigCodec :: Toml.TomlCodec StreamTimeoutFileConfig
streamTimeoutConfigCodec = StreamTimeoutFileConfig
  <$> Toml.dioptional (Toml.int "idle_seconds")  .= stfcIdleSeconds
  <*> Toml.dioptional (Toml.int "total_seconds") .= stfcTotalSeconds

-- | Bidirectional tomland codec for the @[retrieval]@ section.
retrievalConfigCodec :: Toml.TomlCodec RetrievalConfig
retrievalConfigCodec = RetrievalConfig
  <$> Toml.dioptional (Toml.int "max_scan_bytes") .= rcMaxScanBytes

-- | Bidirectional tomland codec for the @[embedding]@ section.
embeddingConfigCodec :: Toml.TomlCodec EmbeddingConfig
embeddingConfigCodec = EmbeddingConfig
  <$> Toml.dioptional (Toml.text "backend")     .= ecBackend
  <*> Toml.dioptional (Toml.text "binary_path") .= ecBinaryPath
  <*> Toml.dioptional (Toml.text "index_path")  .= ecIndexPath

-- | Bidirectional tomland codec for the @[delegation]@ section. Every field
-- is optional at the TOML layer. 'dfcChildTimeoutSeconds' uses 'Toml.double'
-- so fractional seconds (e.g. @30.5@) round-trip cleanly.
delegationConfigCodec :: Toml.TomlCodec DelegationFileConfig
delegationConfigCodec = DelegationFileConfig
  <$> Toml.dioptional (Toml.int    "max_concurrent_children") .= dfcMaxConcurrentChildren
  <*> Toml.dioptional (Toml.double "child_timeout_seconds")    .= dfcChildTimeoutSeconds
  <*> Toml.dioptional (Toml.int    "max_spawn_depth")          .= dfcMaxSpawnDepth
  <*> Toml.dioptional (Toml.bool   "orchestrator_enabled")    .= dfcOrchestratorEnabled
  <*> Toml.dioptional (Toml.text   "provider")                .= dfcProvider
  <*> Toml.dioptional (Toml.text   "model")                   .= dfcModel
  <*> Toml.dioptional (Toml.text   "base_url")                 .= dfcBaseUrl
  <*> Toml.dioptional (Toml.text   "api_key")                  .= dfcApiKey
  <*> Toml.dioptional (Toml.text   "api_mode")                 .= dfcApiMode
  <*> Toml.dioptional (Toml.bool   "subagent_auto_approve")    .= dfcSubagentAutoApprove

-- | Bidirectional tomland codec for the @[web]@ section. Every field is
-- optional. The allow-lists use an array-of-strings TOML key.
webConfigCodec :: Toml.TomlCodec WebConfig
webConfigCodec = WebConfig
  <$> Toml.dioptional (Toml.text  "search_endpoint")   .= wcSearchEndpoint
  <*> Toml.dioptional (arrayOfText "search_allow_list") .= wcSearchAllowList
  <*> Toml.dioptional (arrayOfText "fetch_allow_list")  .= wcFetchAllowList
  <*> Toml.dioptional (Toml.int    "max_fetch_bytes")   .= wcMaxFetchBytes
  <*> Toml.dioptional (Toml.text "search_provider") .= wcSearchProvider
  <*> Toml.dioptional (Toml.int  "search_max_results") .= wcSearchMaxResults
  <*> Toml.dioptional (Toml.text "searxng_url") .= wcSearXngUrl
  <*> Toml.dioptional (Toml.text "search_auth_key") .= wcSearchAuthKey

-- | TOML codec for an array-of-text. tomland doesn't export a direct
-- @[_Text]@ codec, so we use 'Toml.arrayOf' with 'Toml._Text'.
arrayOfText :: Toml.Key -> Toml.TomlCodec [Text]
arrayOfText = Toml.arrayOf Toml._Text

-- | Bidirectional tomland codec for the @[workdir]@ section.
workdirConfigCodec :: Toml.TomlCodec WorkdirConfig
workdirConfigCodec = WorkdirConfig
  <$> Toml.dioptional (Toml.bool "cleanup_on_exit") .= wdcCleanupOnExit

-- | Bidirectional tomland codec for the @[skills]@ section.
skillsConfigCodec :: Toml.TomlCodec SkillsConfig
skillsConfigCodec = SkillsConfig
  <$> Toml.dioptional (Toml.text "autoload") .= scAutoload
  <*> Toml.dioptional (Toml.bool "available_skills") .= scAvailableSkills

-- | Bidirectional tomland codec for the @[agent]@ section.
agentConfigCodec :: Toml.TomlCodec AgentConfig
agentConfigCodec = AgentConfig
  <$> Toml.dioptional (Toml.bool "parallel_tool_guidance") .= acParallelToolGuidance
  <*> Toml.dioptional (Toml.bool "tool_use_enforcement") .= acToolUseEnforcement
  <*> Toml.dioptional (Toml.bool "task_completion_guidance") .= acTaskCompletionGuidance
  <*> Toml.dioptional (Toml.bool "credential_tool_guidance") .= acCredentialToolGuidance
  <*> Toml.dioptional (Toml.bool "available_agents") .= acAvailableAgents

-- ---------------------------------------------------------------------------
-- @providers@ table normalization
-- ---------------------------------------------------------------------------

-- | tomland's 'Toml.tableMap' \/ 'Toml.table' combinators look up the
-- @providers@ node by requiring it to carry an explicit value in the parsed
-- AST. A TOML file that declares only @[providers.\<label\>]@ sub-tables
-- (the idiomatic style, and the one every hand-written config uses) never
-- writes a bare @[providers]@ header, so that node is /implicit/ in
-- tomland's prefix tree and the lookup silently returns an empty map
-- instead of the sub-tables' contents.
--
-- This walks the parsed AST once before decoding and makes that node
-- explicit — without disturbing anything else — so both styles decode
-- correctly. Round-tripped files (written by 'saveRuntimeConfig') already have
-- an explicit node and pass through unchanged.
normalizeProvidersTable :: Toml.TOML -> Toml.TOML
normalizeProvidersTable t =
  t { Toml.tomlTables = HashMap.adjust explicitNode "providers" (Toml.tomlTables t) }
  where
    -- 'Toml.tableMap' only ever looks at the 'Just' value of a matching
    -- node, never its 'Toml.Branch' children — so an implicit @providers@
    -- 'Toml.Branch' must be collapsed into a single 'Toml.Leaf' whose value
    -- embeds those children as its own 'Toml.tomlTables', mirroring exactly
    -- what a bare @[providers]@ header would have produced.
    explicitNode :: Toml.PrefixTree Toml.TOML -> Toml.PrefixTree Toml.TOML
    explicitNode tree = case tree of
      Toml.Branch pref Nothing children ->
        Toml.Leaf pref (mempty { Toml.tomlTables = children })
      Toml.Branch _ (Just _) _ -> tree
      Toml.Leaf (_ :|| [])  _  -> tree
      Toml.Leaf (_ :|| (p : ps)) v ->
        Toml.Leaf ("providers" :|| []) (mempty { Toml.tomlTables = Toml.single (p :|| ps) v })

-- ---------------------------------------------------------------------------
-- @channels@ table normalization
-- ---------------------------------------------------------------------------

-- | Parallel to 'normalizeProvidersTable' for the @[channels.\<id\>]@
-- table. tomland's 'Toml.tableMap' silently returns an empty map when a
-- config declares only @[channels.\<id\>]@ sub-tables and no bare
-- @[channels]@ header (the idiomatic hand-written style). This walks the
-- parsed AST once before decoding and makes that node explicit so both
-- styles decode correctly. Round-tripped files (written by
-- 'saveRuntimeConfig') already have an explicit node and pass through
-- unchanged.
normalizeChannelsTable :: Toml.TOML -> Toml.TOML
normalizeChannelsTable t =
  t { Toml.tomlTables = HashMap.adjust explicitNode "channels" (Toml.tomlTables t) }
  where
    explicitNode :: Toml.PrefixTree Toml.TOML -> Toml.PrefixTree Toml.TOML
    explicitNode tree = case tree of
      Toml.Branch pref Nothing children ->
        Toml.Leaf pref (mempty { Toml.tomlTables = children })
      Toml.Branch _ (Just _) _ -> tree
      Toml.Leaf (_ :|| [])  _  -> tree
      Toml.Leaf (_ :|| (p : ps)) v ->
        Toml.Leaf ("channels" :|| []) (mempty { Toml.tomlTables = Toml.single (p :|| ps) v })

-- ---------------------------------------------------------------------------
-- Legacy channel migration (design §3.3)
-- ---------------------------------------------------------------------------

-- | Migrate legacy @[signal]@\/@[telegram]@ sections into 'rcChannels' on
-- load. Per-id synthesis (not whole-map-empty): a legacy section is
-- synthesized only when its default id (@\"signal\"@\/@\"telegram\"@) is
-- /not/ already present in 'rcChannels', so an explicit
-- @[channels.signal]@ wins over a legacy @[signal]@. A legacy section is
-- migrated even when 'rcChannels' is non-empty (coexistence during the
-- upgrade transition). 'fromTelegramConfig' preserves 'tcToken' in
-- 'ccToken' so token-in-config setups survive migration. This is read-only
-- migration — the legacy sections are NOT removed from the file.
migrateLegacyChannels :: RuntimeConfig -> RuntimeConfig
migrateLegacyChannels cfg =
  let chans0 = rcChannels cfg
      chans1 = case (Map.notMember (ChannelId "signal") chans0, rcSignal cfg) of
        (True, Just sig) -> Map.insert (ChannelId "signal") (fromSignalConfig sig) chans0
        _                -> chans0
      chans2 = case (Map.notMember (ChannelId "telegram") chans1, rcTelegram cfg) of
        (True, Just tg) -> Map.insert (ChannelId "telegram") (fromTelegramConfig tg) chans1
        _               -> chans1
  in cfg { rcChannels = chans2 }

-- ---------------------------------------------------------------------------
-- Public API
-- ---------------------------------------------------------------------------

-- | Load the config file at @path@.
--
-- * File absent  → @Right 'defaultRuntimeConfig'@
-- * Parse error  → @Left@ with the rendered tomland diagnostics
loadRuntimeConfig :: FilePath -> IO (Either Text RuntimeConfig)
loadRuntimeConfig path = do
  exists <- doesFileExist path
  if not exists
    then pure (Right defaultRuntimeConfig)
    else do
      contents <- TIO.readFile path
      pure $ case Toml.parse contents of
        Left err   -> Left (Toml.unTomlParseError err)
        Right toml
          | otherwise ->
              case Toml.runTomlCodec runtimeConfigCodec (normalizeChannelsTable (normalizeProvidersTable toml)) of
                Success cfg  -> Right (migrateLegacyChannels (noteMalformedContext toml cfg))
                Failure errs -> Left (Toml.prettyTomlDecodeErrors errs)

-- | Record in the resolved config that @[context]@ held a value that is not a
-- whole number, so the resolver can warn about it.
--
-- Deliberately NOT a refusal: 'Toml.dioptional' demotes a mistyped value to
-- \"absent\", which would make it look like no threshold was set at all — but
-- rejecting the file would discard every other setting too. The
-- @[attachments]@ precedent is to keep loading and warn, and this matches it.
noteMalformedContext :: Toml.TOML -> RuntimeConfig -> RuntimeConfig
noteMalformedContext toml cfg
  | contextSectionMalformed toml = cfg { rcContext = Just (ContextFileConfig Nothing True) }
  | otherwise = cfg

-- | Save @cfg@ to @path@ atomically: write @path.tmp@, rename over @path@.
-- The file is not chmod-restricted (config.toml is not secret material;
-- unlike vault.age / security.toml which are handled with 0600).
saveRuntimeConfig :: FilePath -> RuntimeConfig -> IO ()
saveRuntimeConfig path cfg = do
  let encoded = Toml.encode runtimeConfigCodec cfg
      tmp     = path <> ".tmp"
  TIO.writeFile tmp encoded
  renameFile tmp path

-- | Process-wide lock serializing config writes to prevent lost-update
-- races (design V7). Multiple concurrent 'updateRuntimeConfig' callers
-- (e.g. Gateway PUT + a future CONFIG_UPDATE, or two sessions) can silently
-- clobber each other without this lock. The MVar is initialized once via
-- 'unsafePerformIO' — idiomatic for a process-wide lock (mirrors
-- 'Seal.Security.Vault.stWriteLock').
{-# NOINLINE configWriteLock #-}
configWriteLock :: MVar ()
configWriteLock = unsafePerformIO (newMVar ())

-- | Load the config at @path@, apply @f@, save. Propagates any load
-- error as @Left Text@ without writing. The update function operates on
-- 'RuntimeConfig' only — it physically cannot touch security-critical
-- fields (vault, untrusted_execution) because they live in
-- 'Seal.Config.Security.SecurityConfig', a different type (design §4 E).
-- The load-modify-save is serialized behind 'configWriteLock' to prevent
-- lost-update races (design V7).
updateRuntimeConfig :: FilePath -> (RuntimeConfig -> RuntimeConfig) -> IO (Either Text ())
updateRuntimeConfig path f = withMVar configWriteLock $ \_ -> do
  stillLegacy <- loadLegacyGatewayTable path
  case stillLegacy of
    Just _    -> pure (Left gatewayTableRefusal)
    Nothing   -> do
      result <- loadRuntimeConfig path
      case result of
        Left err  -> pure (Left err)
        Right cfg -> saveRuntimeConfig path (f cfg) >> pure (Right ())

-- | Why a @config.toml@ write stops while the file still carries @[gateway]@.
--
-- The gateway table lives in @security.toml@. A re-encode through
-- 'runtimeConfigCodec' cannot carry a section the codec no longer knows, so
-- writing here would delete the operator's bind address, and the migration
-- could never recover it. Refusing is the only outcome that cannot lose the
-- setting: the next @seal serve@ or @seal tui@ boot moves the table into
-- @security.toml@ and the refusal clears.
gatewayTableRefusal :: Text
gatewayTableRefusal =
  "config.toml still carries a [gateway] table, which this build cannot write "
    <> "back. Start `seal serve` or `seal tui` once to move it into "
    <> "~/.seal/security.toml, then retry."

-- | The configured default model for provider @lbl@, if any.
providerDefaultModel :: RuntimeConfig -> Text -> Maybe Text
providerDefaultModel cfg lbl = pcDefaultModel =<< Map.lookup lbl (rcProviders cfg)

-- | The configured base URL for provider @lbl@, if any.
providerBaseUrl :: RuntimeConfig -> Text -> Maybe Text
providerBaseUrl cfg lbl = pcBaseUrl =<< Map.lookup lbl (rcProviders cfg)

-- | The operator's frequently-used models for provider @lbl@. Absent means
-- no suggestions (an empty list).
providerModels :: RuntimeConfig -> Text -> [Text]
providerModels cfg lbl =
  fromMaybe [] (pcModels =<< Map.lookup lbl (rcProviders cfg))

-- | The resolved operator ceiling on bytes scanned per retrieval. Falls back
-- to 'defaultRetrievalMaxScanBytes' (128 KiB) when the @[retrieval]@ section
-- or its @max_scan_bytes@ key is absent. This is the hard upper bound the
-- model's per-call @max_scan_bytes@ request is clamped down to.
retrievalMaxScanBytes :: RuntimeConfig -> Int
retrievalMaxScanBytes cfg =
  fromMaybe defaultRetrievalMaxScanBytes (rcRetrieval cfg >>= rcMaxScanBytes)

-- | The resolved on-demand-schemas flag. 'True' means the registry should
-- emit stub @input_schema@s and register the @OPCODE_DESCRIBE@ /
-- @OPCODE_LIST@ opcodes so the model can fetch full schemas on demand.
-- Absent (the default) is 'False' — full schemas are sent inline, matching
-- the pre-flag behavior.
onDemandSchemas :: RuntimeConfig -> Bool
onDemandSchemas cfg = fromMaybe False (rcOnDemandSchemas cfg)

-- | The compiled-in default skill id auto-injected at session start when
-- neither the @[skills]@ section nor its @autoload@ key is present. An
-- operator sets @[skills] autoload = ""@ to explicitly disable
-- auto-injection.
defaultAutoloadSkill :: Text
defaultAutoloadSkill = "seal-usage"

-- | Resolve the skill id to auto-inject at session start. Returns 'Nothing'
-- to disable auto-injection. Absent @[skills]@ section or @autoload@ key
-- resolves to the built-in default (@"seal-usage"@); an explicit empty
-- string disables.
resolvedAutoloadSkill :: RuntimeConfig -> Maybe Text
resolvedAutoloadSkill cfg =
  case rcSkills cfg >>= scAutoload of
    Nothing -> Just defaultAutoloadSkill
    Just t  -> if T.null t then Nothing else Just t

-- | Resolve whether the @\<available_skills\>@ catalog is injected into
-- the system prompt. Absent @[skills]@ section or @available_skills@ key
-- resolves to @True@ (the catalog is injected when at least one skill
-- exists); an explicit @false@ disables.
resolvedAvailableSkills :: RuntimeConfig -> Bool
resolvedAvailableSkills cfg =
  fromMaybe True (rcSkills cfg >>= scAvailableSkills)

-- | Resolve whether the parallel tool-call guidance block is injected.
-- Absent @[agent]@ section or @parallel_tool_guidance@ key → @True@
-- (injected); an explicit @false@ disables.
resolvedParallelToolGuidance :: RuntimeConfig -> Bool
resolvedParallelToolGuidance cfg =
  fromMaybe True (rcAgent cfg >>= acParallelToolGuidance)

-- | Resolve whether the tool-use enforcement guidance block is injected.
-- Absent @[agent]@ section or @tool_use_enforcement@ key → @True@
-- (injected); an explicit @false@ disables.
resolvedToolUseEnforcement :: RuntimeConfig -> Bool
resolvedToolUseEnforcement cfg =
  fromMaybe True (rcAgent cfg >>= acToolUseEnforcement)

-- | Resolve whether the task-completion / anti-fabrication guidance block
-- is injected. Absent @[agent]@ section or @task_completion_guidance@ key
-- → @True@ (injected); an explicit @false@ disables.
resolvedTaskCompletionGuidance :: RuntimeConfig -> Bool
resolvedTaskCompletionGuidance cfg =
  fromMaybe True (rcAgent cfg >>= acTaskCompletionGuidance)

-- | Resolve whether the credential-bearing-tool guidance block is
-- injected. Absent @[agent]@ section or @credential_tool_guidance@ key
-- → @True@ (injected); an explicit @false@ disables.
resolvedCredentialToolGuidance :: RuntimeConfig -> Bool
resolvedCredentialToolGuidance cfg =
  fromMaybe True (rcAgent cfg >>= acCredentialToolGuidance)

-- | Resolve whether the @\<available_agents\>@ catalog is injected (issue
-- #154 §3.4). Absent @[agent]@ section or @available_agents@ key →
-- @True@ (injected); an explicit @false@ disables.
resolvedAvailableAgents :: RuntimeConfig -> Bool
resolvedAvailableAgents cfg =
  fromMaybe True (rcAgent cfg >>= acAvailableAgents)

-- | Insert or update one provider section by applying @f@ to its current
-- config (or to an empty one if absent).
upsertProvider :: Text -> (ProviderConfig -> ProviderConfig) -> RuntimeConfig -> RuntimeConfig
upsertProvider lbl f cfg =
  cfg { rcProviders = Map.insertWith (\_ old -> f old) lbl (f emptyProviderConfig) (rcProviders cfg) }

-- | Remove one provider section by name (used when deleting a custom
-- OpenAI-compatible instance; built-ins keep their section).
deleteProvider :: Text -> RuntimeConfig -> RuntimeConfig
deleteProvider lbl cfg =
  cfg { rcProviders = Map.delete lbl (rcProviders cfg) }

-- | A 'ChannelConfig' with all optional fields absent and 'ccKind' defaulting
-- to 'Signal'. Used by 'upsertChannel' as the seed when the id is absent.
emptyChannelConfig :: ChannelConfig
emptyChannelConfig = ChannelConfig
  { ccKind           = Signal
  , ccLabel          = Nothing
  , ccAccount        = Nothing
  , ccToken          = Nothing
  , ccTextChunkLimit = Nothing
  , ccAllowFrom      = AllowAll
  }

-- | Insert or update one channel by applying @f@ to its current config (or
-- to 'emptyChannelConfig' if absent). Mirrors 'upsertProvider'.
upsertChannel :: ChannelId -> (ChannelConfig -> ChannelConfig) -> RuntimeConfig -> RuntimeConfig
upsertChannel cid f cfg =
  cfg { rcChannels = Map.insertWith (\_ old -> f old) cid (f emptyChannelConfig) (rcChannels cfg) }

-- | Remove a channel from 'rcChannels'. Idempotent — a no-op when the id is
-- absent. (Nullifying the corresponding legacy @[signal]@\/@[telegram]@
-- field to prevent re-synthesis on the next load is the caller's
-- responsibility — see design §3.3 deletion-respawn prevention.)
deleteChannel :: ChannelId -> RuntimeConfig -> RuntimeConfig
deleteChannel cid cfg =
  cfg { rcChannels = Map.delete cid (rcChannels cfg) }
