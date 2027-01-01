{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE PatternSynonyms #-}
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
  , CompactionFileConfig (..)
  , vccCompactionConfig
  , vccCompactionEnabled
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
  , defaultRetrievalMaxScanBytes
  , defaultMaxTurns
  , defaultMaxModelRetries
  , defaultModelRetryBaseDelayMs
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
  , outputTransform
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
import Seal.Tools.OutputTransform
  ( TransformConfig (..), defaultTransform, transformConfigCodec
  , preprocessToolOutputToml, restoreToolOutputToml )

import Seal.Agent.StreamTimeout
  ( StreamTimeoutConfig (..), defaultStreamTimeoutConfig )
import Seal.Agent.VccCompaction (VccConfig (..), defaultVccConfig)

data RuntimeConfig = RuntimeConfig
  { rcDefaultProvider :: Maybe Text
  , rcDefaultModel :: Maybe Text
  , rcDefaultAgent :: Maybe Text
  , rcProviders :: Map Text ProviderConfig
  , rcRetrieval :: Maybe RetrievalConfig
  , rcSignal :: Maybe SignalConfig
  , rcTelegram :: Maybe TelegramConfig
  , rcDebugSessionTranscript :: Maybe Bool
  , rcDebugModelResponses :: Maybe Bool
  , rcMaxModelRetries :: Maybe Int
  , rcRetryBaseDelayMs :: Maybe Int
  , rcOnDemandSchemas :: Maybe Bool
  , rcDelegation :: Maybe DelegationFileConfig
  , rcWeb :: Maybe WebConfig
  , rcWorkdir :: Maybe WorkdirConfig
  , rcSkills :: Maybe SkillsConfig
  , rcAgent :: Maybe AgentConfig
  , rcMaxTurns :: Maybe Int
  , rcToolOutput :: Maybe TransformConfig
  , rcToolTimeout :: Maybe ToolTimeoutFileConfig
  , rcStreamTimeout :: Maybe StreamTimeoutFileConfig
  , rcEmbedding :: Maybe EmbeddingConfig
  , rcChannels :: Map ChannelId ChannelConfig
  , rcAttachments :: Maybe AttachmentsFileConfig
  , rcContext :: Maybe ContextFileConfig
  , rcCompaction :: Maybe CompactionFileConfig
  } deriving stock (Eq, Show)

data CompactionFileConfig = CompactionFileConfig
  { cpfVcc :: Maybe Bool
  , cpfKeepUserTurns :: Maybe Int
  , cpfSmartKeepTail :: Maybe Bool
  , cpfTrackCommands :: Maybe [Text]
  } deriving stock (Eq, Show)

data AttachmentsFileConfig = AttachmentsFileConfig
  { afcMaxUnsentMbPerSession :: Maybe Int
  , afcMaxFileMb :: Maybe Int
  , afcMaxFilesPerMessage :: Maybe Int
  } deriving stock (Eq, Show)

emptyAttachmentsFileConfig :: AttachmentsFileConfig
emptyAttachmentsFileConfig = AttachmentsFileConfig
  { afcMaxUnsentMbPerSession = Nothing
  , afcMaxFileMb = Nothing
  , afcMaxFilesPerMessage = Nothing
  }

data ContextFileConfig = ContextFileConfig
  { cfcWarnAtPercent :: Maybe Int
  , cfcMalformed :: Bool
  } deriving stock (Eq, Show)

defaultWarnAtPercent :: Int
defaultWarnAtPercent = 80

warnAtPercentBounds :: LimitBounds
warnAtPercentBounds = LimitBounds { _limitBounds_min = 1, _limitBounds_max = 100 }

data LimitBounds = LimitBounds
  { _limitBounds_min :: !Int
  , _limitBounds_max :: !Int
  } deriving stock (Eq, Show)

unsentMbBounds :: LimitBounds
unsentMbBounds = LimitBounds { _limitBounds_min = 1, _limitBounds_max = 2048 }

fileMbBounds :: LimitBounds
fileMbBounds = LimitBounds { _limitBounds_min = 1, _limitBounds_max = 200 }

filesPerMessageBounds :: LimitBounds
filesPerMessageBounds = LimitBounds { _limitBounds_min = 1, _limitBounds_max = 50 }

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

contextSectionMalformed :: Toml.TOML -> Bool
contextSectionMalformed toml
  | not present = False
  | otherwise   = not (all isWhole values) || subTable
  where
    isWhole (Toml.AnyValue v) = case v of
      Toml.Integer _ -> True
      _              -> False
    pieces key = map Toml.unPiece (NonEmpty.toList (Toml.unKey key))
    dotted   = [ pv | (key, pv) <- HashMap.toList (Toml.tomlPairs toml)
                    , pieces key == ["context", "warn_at_percent"] ]
    inTable  = [ pv | (piece, node) <- HashMap.toList (Toml.tomlTables toml)
                    , Toml.unPiece piece == "context"
                    , Toml.Leaf _ value <- [node]
                    , (key, pv) <- HashMap.toList (Toml.tomlPairs value)
                    , pieces key == ["warn_at_percent"] ]
    subTable = not (null [ () | (piece, Toml.Leaf prefix _) <- HashMap.toList (Toml.tomlTables toml)
                              , Toml.unPiece piece == "context"
                              , pieces prefix == ["context", "warn_at_percent"] ])
    values  = dotted <> inTable
    present = not (null values) || subTable

data ProviderConfig = ProviderConfig
  { pcDefaultModel :: Maybe Text
  , pcBaseUrl      :: Maybe Text
  , pcModels       :: Maybe [Text]
  , pcProviderType :: Maybe Text
  } deriving stock (Eq, Show)

newtype RetrievalConfig = RetrievalConfig
  { rcMaxScanBytes :: Maybe Int
  } deriving stock (Eq, Show)

data DelegationFileConfig = DelegationFileConfig
  { dfcMaxConcurrentChildren :: Maybe Int
  , dfcChildTimeoutSeconds  :: Maybe Double
  , dfcMaxSpawnDepth         :: Maybe Int
  , dfcOrchestratorEnabled   :: Maybe Bool
  , dfcProvider              :: Maybe Text
  , dfcModel                 :: Maybe Text
  , dfcBaseUrl               :: Maybe Text
  , dfcApiKey                :: Maybe Text
  , dfcApiMode               :: Maybe Text
  , dfcSubagentAutoApprove   :: Maybe Bool
  } deriving stock (Eq, Show)

data ToolTimeoutFileConfig = ToolTimeoutFileConfig
  { ttfcDefaultSeconds  :: Maybe Int
  , ttfcMaxSeconds      :: Maybe Int
  , ttfcRetryMax        :: Maybe Int
  , ttfcRetryBaseMicros :: Maybe Int
  , ttfcRetryFactor     :: Maybe Double
  , ttfcKillGraceMicros :: Maybe Int
  , ttfcMaxOutputBytes  :: Maybe Int
  , ttfcAbortPollMicros :: Maybe Int
  } deriving stock (Eq, Show)

data StreamTimeoutFileConfig = StreamTimeoutFileConfig
  { stfcIdleSeconds  :: Maybe Int
  , stfcTotalSeconds :: Maybe Int
  } deriving stock (Eq, Show)

data EmbeddingConfig = EmbeddingConfig
  { ecBackend    :: Maybe Text
  , ecBinaryPath :: Maybe Text
  , ecIndexPath  :: Maybe Text
  } deriving stock (Eq, Show)

emptyProviderConfig :: ProviderConfig
emptyProviderConfig = ProviderConfig Nothing Nothing Nothing Nothing

data WebConfig = WebConfig
  { wcSearchEndpoint  :: Maybe Text
  , wcSearchAllowList :: Maybe [Text]
  , wcFetchAllowList  :: Maybe [Text]
  , wcMaxFetchBytes   :: Maybe Int
  , wcSearchProvider :: Maybe Text
  , wcSearchMaxResults :: Maybe Int
  , wcSearXngUrl     :: Maybe Text
  , wcSearchAuthKey  :: Maybe Text
  } deriving stock (Eq, Show)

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
  , rcToolOutput       = Nothing
  , rcToolTimeout      = Nothing
  , rcStreamTimeout    = Nothing
  , rcEmbedding        = Nothing
  , rcChannels         = Map.empty
  , rcAttachments      = Nothing
  , rcContext          = Nothing
  , rcCompaction       = Nothing
  }

newtype WorkdirConfig = WorkdirConfig
  { wdcCleanupOnExit :: Maybe Bool
  } deriving stock (Eq, Show)

data SkillsConfig = SkillsConfig
  { scAutoload :: Maybe Text
  , scAvailableSkills :: Maybe Bool
  } deriving stock (Eq, Show)

newtype AgentConfig = AgentConfig
  { acAvailableAgents :: Maybe Bool
  } deriving stock (Eq, Show)

defaultRetrievalMaxScanBytes :: Int
defaultRetrievalMaxScanBytes = 131072

defaultMaxModelRetries :: Int
defaultMaxModelRetries = 3

defaultModelRetryBaseDelayMs :: Int
defaultModelRetryBaseDelayMs = 1000

defaultMaxTurns :: Int
defaultMaxTurns = 200

maxTurnsConfig :: RuntimeConfig -> Int
maxTurnsConfig cfg = case rcMaxTurns cfg of
  Nothing      -> defaultMaxTurns
  Just n | n < 1 -> 1
  Just n       -> n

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

outputTransform :: RuntimeConfig -> TransformConfig
outputTransform cfg = fromMaybe defaultTransform (rcToolOutput cfg)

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
  <*> Toml.dioptional (Toml.table transformConfigCodec "tool_output") .= rcToolOutput
  <*> Toml.dioptional (Toml.table toolTimeoutConfigCodec "tool_timeout") .= rcToolTimeout
  <*> Toml.dioptional (Toml.table streamTimeoutConfigCodec "stream_timeout") .= rcStreamTimeout
  <*> Toml.dioptional (Toml.table embeddingConfigCodec "embedding")       .= rcEmbedding
  <*> Toml.tableMap keyChannelIdBiMap (Toml.table channelConfigCodec) "channels" .= rcChannels
  <*> Toml.dioptional (Toml.table attachmentsConfigCodec "attachments") .= rcAttachments
  <*> Toml.dioptional (Toml.table contextConfigCodec "context") .= rcContext
  <*> Toml.dioptional (Toml.table compactionConfigCodec "compaction") .= rcCompaction

contextConfigCodec :: Toml.TomlCodec ContextFileConfig
contextConfigCodec = ContextFileConfig
  <$> Toml.dioptional (Toml.int "warn_at_percent") .= cfcWarnAtPercent
  <*> pure False

vccCompactionEnabled :: RuntimeConfig -> Bool
vccCompactionEnabled cfg = fromMaybe False (rcCompaction cfg >>= cpfVcc)

vccCompactionConfig :: RuntimeConfig -> VccConfig
vccCompactionConfig cfg =
  let sec = fromMaybe (CompactionFileConfig Nothing Nothing Nothing Nothing) (rcCompaction cfg)
      keep = max 0 (fromMaybe (_vccConfig_keepUserTurns defaultVccConfig) (cpfKeepUserTurns sec))
  in VccConfig
       { _vccConfig_keepUserTurns = keep
       , _vccConfig_smartKeepTail = fromMaybe (_vccConfig_smartKeepTail defaultVccConfig) (cpfSmartKeepTail sec)
       , _vccConfig_trackCommands = dedupText (filter (not . T.null) (maybe [] (map T.strip) (cpfTrackCommands sec)))
       }
  where
    dedupText = foldl' (\acc t -> if t `elem` acc then acc else acc <> [t]) []

compactionConfigCodec :: Toml.TomlCodec CompactionFileConfig
compactionConfigCodec = CompactionFileConfig
  <$> Toml.dioptional (Toml.bool "vcc") .= cpfVcc
  <*> Toml.dioptional (Toml.int "keep_user_turns") .= cpfKeepUserTurns
  <*> Toml.dioptional (Toml.bool "smart_keep_tail") .= cpfSmartKeepTail
  <*> Toml.dioptional (arrayOfText "track_commands") .= cpfTrackCommands

attachmentsConfigCodec :: Toml.TomlCodec AttachmentsFileConfig
attachmentsConfigCodec = AttachmentsFileConfig
  <$> Toml.dioptional (Toml.int "max_unsent_mb_per_session") .= afcMaxUnsentMbPerSession
  <*> Toml.dioptional (Toml.int "max_file_mb") .= afcMaxFileMb
  <*> Toml.dioptional (Toml.int "max_files_per_message") .= afcMaxFilesPerMessage

providerConfigCodec :: Toml.TomlCodec ProviderConfig
providerConfigCodec = ProviderConfig
  <$> Toml.dioptional (Toml.text "default_model") .= pcDefaultModel
  <*> Toml.dioptional (Toml.text "base_url")      .= pcBaseUrl
  <*> Toml.dioptional (arrayOfText "models")      .= pcModels
  <*> Toml.dioptional (Toml.text "provider_type") .= pcProviderType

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

streamTimeoutConfigCodec :: Toml.TomlCodec StreamTimeoutFileConfig
streamTimeoutConfigCodec = StreamTimeoutFileConfig
  <$> Toml.dioptional (Toml.int "idle_seconds")  .= stfcIdleSeconds
  <*> Toml.dioptional (Toml.int "total_seconds") .= stfcTotalSeconds

retrievalConfigCodec :: Toml.TomlCodec RetrievalConfig
retrievalConfigCodec = RetrievalConfig
  <$> Toml.dioptional (Toml.int "max_scan_bytes") .= rcMaxScanBytes

embeddingConfigCodec :: Toml.TomlCodec EmbeddingConfig
embeddingConfigCodec = EmbeddingConfig
  <$> Toml.dioptional (Toml.text "backend")     .= ecBackend
  <*> Toml.dioptional (Toml.text "binary_path") .= ecBinaryPath
  <*> Toml.dioptional (Toml.text "index_path")  .= ecIndexPath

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

arrayOfText :: Toml.Key -> Toml.TomlCodec [Text]
arrayOfText = Toml.arrayOf Toml._Text

workdirConfigCodec :: Toml.TomlCodec WorkdirConfig
workdirConfigCodec = WorkdirConfig
  <$> Toml.dioptional (Toml.bool "cleanup_on_exit") .= wdcCleanupOnExit

skillsConfigCodec :: Toml.TomlCodec SkillsConfig
skillsConfigCodec = SkillsConfig
  <$> Toml.dioptional (Toml.text "autoload") .= scAutoload
  <*> Toml.dioptional (Toml.bool "available_skills") .= scAvailableSkills

agentConfigCodec :: Toml.TomlCodec AgentConfig
agentConfigCodec = AgentConfig
  <$> Toml.dioptional (Toml.bool "available_agents") .= acAvailableAgents

normalizeProvidersTable :: Toml.TOML -> Toml.TOML
normalizeProvidersTable t =
  t { Toml.tomlTables = HashMap.adjust explicitNode "providers" (Toml.tomlTables t) }
  where
    explicitNode :: Toml.PrefixTree Toml.TOML -> Toml.PrefixTree Toml.TOML
    explicitNode tree = case tree of
      Toml.Branch pref Nothing children ->
        Toml.Leaf pref (mempty { Toml.tomlTables = children })
      Toml.Branch _ (Just _) _ -> tree
      Toml.Leaf (_ :|| [])  _  -> tree
      Toml.Leaf (_ :|| (p : ps)) v ->
        Toml.Leaf ("providers" :|| []) (mempty { Toml.tomlTables = Toml.single (p :|| ps) v })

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

loadRuntimeConfig :: FilePath -> IO (Either Text RuntimeConfig)
loadRuntimeConfig path = do
  exists <- doesFileExist path
  if not exists
    then pure (Right defaultRuntimeConfig)
    else do
      contents <- TIO.readFile path
      pure $ case Toml.parse (preprocessToolOutputToml contents) of
        Left err   -> Left (Toml.unTomlParseError err)
        Right toml
          | otherwise ->
              case Toml.runTomlCodec runtimeConfigCodec (normalizeChannelsTable (normalizeProvidersTable toml)) of
                Success cfg  -> Right (migrateLegacyChannels (noteMalformedContext toml cfg))
                Failure errs -> Left (Toml.prettyTomlDecodeErrors errs)

noteMalformedContext :: Toml.TOML -> RuntimeConfig -> RuntimeConfig
noteMalformedContext toml cfg
  | contextSectionMalformed toml = cfg { rcContext = Just (ContextFileConfig Nothing True) }
  | otherwise = cfg

saveRuntimeConfig :: FilePath -> RuntimeConfig -> IO ()
saveRuntimeConfig path cfg = do
  let encoded = restoreToolOutputToml (Toml.encode runtimeConfigCodec cfg)
      tmp     = path <> ".tmp"
  TIO.writeFile tmp encoded
  renameFile tmp path

{-# NOINLINE configWriteLock #-}
configWriteLock :: MVar ()
configWriteLock = unsafePerformIO (newMVar ())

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

gatewayTableRefusal :: Text
gatewayTableRefusal =
  "config.toml still carries a [gateway] table, which this build cannot write "
    <> "back. Start `seal serve` or `seal tui` once to move it into "
    <> "~/.seal/security.toml, then retry."

providerDefaultModel :: RuntimeConfig -> Text -> Maybe Text
providerDefaultModel cfg lbl = pcDefaultModel =<< Map.lookup lbl (rcProviders cfg)

providerBaseUrl :: RuntimeConfig -> Text -> Maybe Text
providerBaseUrl cfg lbl = pcBaseUrl =<< Map.lookup lbl (rcProviders cfg)

providerModels :: RuntimeConfig -> Text -> [Text]
providerModels cfg lbl =
  fromMaybe [] (pcModels =<< Map.lookup lbl (rcProviders cfg))

retrievalMaxScanBytes :: RuntimeConfig -> Int
retrievalMaxScanBytes cfg =
  fromMaybe defaultRetrievalMaxScanBytes (rcRetrieval cfg >>= rcMaxScanBytes)

onDemandSchemas :: RuntimeConfig -> Bool
onDemandSchemas cfg = fromMaybe False (rcOnDemandSchemas cfg)

defaultAutoloadSkill :: Text
defaultAutoloadSkill = "seal-usage"

resolvedAutoloadSkill :: RuntimeConfig -> Maybe Text
resolvedAutoloadSkill cfg =
  case rcSkills cfg >>= scAutoload of
    Nothing -> Just defaultAutoloadSkill
    Just t  -> if T.null t then Nothing else Just t

resolvedAvailableSkills :: RuntimeConfig -> Bool
resolvedAvailableSkills cfg =
  fromMaybe True (rcSkills cfg >>= scAvailableSkills)

resolvedAvailableAgents :: RuntimeConfig -> Bool
resolvedAvailableAgents cfg =
  fromMaybe True (rcAgent cfg >>= acAvailableAgents)

upsertProvider :: Text -> (ProviderConfig -> ProviderConfig) -> RuntimeConfig -> RuntimeConfig
upsertProvider lbl f cfg =
  cfg { rcProviders = Map.insertWith (\_ old -> f old) lbl (f emptyProviderConfig) (rcProviders cfg) }

deleteProvider :: Text -> RuntimeConfig -> RuntimeConfig
deleteProvider lbl cfg =
  cfg { rcProviders = Map.delete lbl (rcProviders cfg) }

emptyChannelConfig :: ChannelConfig
emptyChannelConfig = ChannelConfig
  { ccKind           = Signal
  , ccLabel          = Nothing
  , ccAccount        = Nothing
  , ccToken          = Nothing
  , ccTextChunkLimit = Nothing
  , ccAllowFrom      = AllowAll
  }

upsertChannel :: ChannelId -> (ChannelConfig -> ChannelConfig) -> RuntimeConfig -> RuntimeConfig
upsertChannel cid f cfg =
  cfg { rcChannels = Map.insertWith (\_ old -> f old) cid (f emptyChannelConfig) (rcChannels cfg) }

deleteChannel :: ChannelId -> RuntimeConfig -> RuntimeConfig
deleteChannel cid cfg =
  cfg { rcChannels = Map.delete cid (rcChannels cfg) }
