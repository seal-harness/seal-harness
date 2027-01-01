{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.API
  ( apiApp
  , ApiDeps (..)
  , SiteServing (..)
  , serveSiteTree
  , siteDisabledResponse
  , fileListingJson
  , fileContentJson
  , fileExplorerErrResponse
  , rebindNewResponse
  , parseSetupRepoBody
  , handleSetupRepoResponse
  , validateMachineInput
  , validateNewMachine
  , KeygenPlan (..)
  , machineKeygenPlan
  , deployKeygenPlan
  , keygenArgv
  , generateMachineKey
  , keyFileAlgorithmFromFile
  , unreadableSecurityConfig
  ) where

import Data.Aeson (Value (..), object, (.:), (.=), (.:?), withObject)
import Data.Aeson.Types (Pair, parseMaybe)
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString.Builder qualified as BB
import Data.ByteString.Char8 qualified as BC
import Data.ByteString qualified as BS
import Data.ByteString.Base64 qualified as B64
import Data.Char (isControl)
import Data.ByteString.Lazy qualified as BL
import Control.Exception (IOException, SomeException, try)
import Control.Monad (filterM, void, unless, when, forM_)
import Control.Applicative ((<|>))
import Control.Concurrent (MVar, withMVar, newMVar)
import System.IO.Unsafe (unsafePerformIO)
import Data.CaseInsensitive qualified as CI
import Data.Either (fromRight, isRight)
import Data.IORef (readIORef)
import Data.List (find, isPrefixOf)
import Data.Foldable (for_)
import Data.Maybe (fromMaybe, isJust, isNothing, listToMaybe)
import Data.Set qualified as Set
import Data.Map.Strict qualified as Map
import Data.Time (UTCTime, diffUTCTime, getCurrentTime)
import Data.Vector qualified as V

import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Read (decimal)
import Text.Read (readMaybe)
import Network.HTTP.Client (Manager)
import Network.HTTP.Types.URI (urlEncode)
import Network.HTTP.Types
  ( Header, HeaderName, Status, methodDelete, methodGet, methodOptions
  , methodPost, methodPut, statusIsSuccessful
  , status200, status201, status204, status301, status400, status403, status404, status409, status413, status416, status410, status500, status501, status502, status503 )
import Network.Socket (SockAddr (..), hostAddressToTuple)
import Network.Wai
  ( Application, Request, Response, StreamingBody, getRequestBodyChunk, pathInfo
  , queryString, requestMethod, responseLBS, responseStream, remoteHost
  , requestHeaders, requestBodyLength, RequestBodyLength (..), responseStatus )
import System.Directory (canonicalizePath, createDirectoryIfMissing, doesFileExist, getFileSize, removeDirectoryRecursive, removeFile)
import System.IO (hClose)
import System.Posix.Files (getFdStatus, isRegularFile, setFileMode)
import System.Posix.IO
  ( OpenFileFlags (..), OpenMode (ReadOnly), closeFd, defaultFileFlags
  , fdToHandle, openFd )
import System.Exit (ExitCode (..))
import System.FilePath (joinPath, splitDirectories, takeDirectory, takeFileName, (</>))
import System.Process (proc, readCreateProcessWithExitCode)

import Seal.Agent.Def.Backend
  ( AgentDefBackend (..), workdirAgentDefBackend, unionAgentDefBackend
  , staticAgentDefBackend
  )
import Seal.Agent.Def.Types
  ( AgentDef (..), AgentDefId (..), agentDefIdText, mkAgentDefId
  , sanitizeAgentDefFields )
import Seal.Core.AllowList (AllowList (..))
import Seal.Command.Spec (CommandName (..), CommandSpec (..), Registry (..))
import Seal.Channels.Config (ChannelId (..), ChannelConfig (..), mkChannelId, channelIdText, telegramVaultKeyFor, restrictChannelKind)
import Seal.Core.ChannelKind (ChannelKind (..), channelKindToText)
import Seal.Core.GroupName (groupFieldProblem)
import Seal.Core.Types (ModelId (..), OpName (..), SessionId, mkSessionId, mkSystemSessionId, sessionIdText)
import Seal.Core.TurnEngine (sessionToolNames)
import Seal.Core.MessageSource (MessageSource (..), mkUserId)
import Seal.Providers.Class (ContentBlock (..), Message (..))
import Seal.Skills.Backend (SkillBackend (..))
import Seal.Skills.Types (Skill (..), SkillId (..), bareSkillIdText, mkSkillId, skillIdText)
-- SealLogger/logIO removed: audit logging deferred (design §4.4 is SHOULD not MUST)
import Seal.Config.File (RuntimeConfig (..), ProviderConfig (..), defaultRuntimeConfig, loadRuntimeConfig, providerBaseUrl, providerDefaultModel, providerModels, updateRuntimeConfig, upsertProvider, deleteProvider, deleteChannel)
import Katip (Severity (DebugS, InfoS, WarningS), ls)
import Seal.Logging.Global (globalLogIO)
import Seal.Config.Paths
  ( SealPaths (..), execKnownHostsPath, machineKeysDir, repoKeysDir, securityFilePath, sessionConversationPath, sessionDir, sessionMetaPath
  , sessionWorkdir, vaultFilePath, workdirsRoot
  , sessionReadDir, SessionTranscriptFiles (..), sessionTranscriptDir
  , SessionLocation (Located), locateSession )
import Seal.Config.Security
  ( SecurityConfig (..), UntrustedExecFileConfig (..), allowLocalhostFromSecurity
  , defaultSecurityConfig )
import Seal.Session.AgentMetaCache
  ( MetaCacheEnv (..), agentMetaCacheDir, rsyncTransferIO )

import Seal.Config.Machines
  ( MachineName, MachineRegistry (..), MachineTarget (..), localMachineName
  , machineNameText, mkMachineName, resolveRegistryForSecurity
  , MachinesConfig(..), MachineFileConfig(..), loadMachinesConfig, saveMachinesConfig
  , isLoopbackHost, RejectReason(..)
  , generatedKeyPath, isBlankKey, machinePassphraseVaultKey, machinePasswordVaultKey, normalizeKeyPath
  , pendingMachineKeyDir, pendingMachineKeyPath, pendingPassphraseVaultKey
  , isValidPendingToken )
import Seal.Session.ExecCache (cachedSessionExec, cachedWorkdirScan)
import Seal.Session.Workdir
  ( mkSessionExecFor, remoteSessionWorkdirPath, withDirectSecret
  , withMachineKeyRunner, SessionExec (..) )
import Seal.Tools.Exec.UIO.Internal (UIOEnv (..))
import Seal.Tools.Exec.UntrustedIO (UntrustedIO (..))
import Seal.SourceControl.Clone (CloneDeps (..))
import qualified Seal.SourceControl.Clone as Clone
import Seal.Security.Path (lexicalCollapse, blockedSegment)
import Seal.Tools.Exec.FileExplorer
import Seal.SourceControl.AgentRegistry (AgentRegistryHandle)
import Seal.SourceControl.GithubKeys (pinnedGithubKnownHosts)
import Seal.Tools.Exec.Abort (SessionAbortRegistry, setSessionAbort)
import Seal.Tools.Exec.Machine (resolveRegistryTarget)
import Seal.Tools.Exec.Types
  ( MachineKey (..), SshConfig (..), getSshHost, getSshUser, getRemotePath
  , mkRemotePath, mkSshHost, mkSshUser )
import Seal.Tools.Exec.HostKeyAdoption
  ( HostKeyInfo (..), PinLookup (..), appendKeyToKnownHosts, defaultHostKeyPaths
  , chooseHostKey, isSelfHostKey, probeHostKeys, queryPinnedHost )
import Seal.Tools.Exec.MachineProbe
  ( MachineOs, ctFailure, ctOk, ctOs, osText, probeMachineConnection )
import Seal.Tools.Exec.Remote (mkRealRemoteRunner)
import Seal.Tools.Ssh.Agent (keyFileAlgorithm, mkRealSshAgentHandle)
import Seal.Session.Lock (sessionTurnInFlight)
import Seal.Git.Repo (ConfigRepo, gitCommitAll)
import Seal.Cron.Store (CronStore, csList, csRead)
import qualified Seal.Cron.Operations as CronOps
import Seal.Cron.Types (CronJob (..), mkCronJobId, cronJobIdText, computeNextFire)
import Seal.Handles.AskReply
  ( askIdText, pendingForSession, PendingQuestionInfo (..) )
import Seal.Core.Backends (Backends (bRunRecords, bRuntime))
import Seal.Agent.Runtime.Registry (AgentInstance (..), AgentStatus (..), listAgents, stopAgent)
import Seal.Agent.Runtime.RunRecord (cancelRunsForParent)
import Seal.Gateway.Send
  ( SendDeps (..), sendSubagentAgain, handleSendTurnWithAttachments, parseSendAttachments, mkWebMessageSource, newTurnId, parseSendBody, parseSendMode
  , handleAnswerDelivery, handleAnswerTextDelivery, parseAnswerBody
  , handleAskCancel, handleSetupRepo, sendOutcomeJsonForTurn, cancelSessionQuestions )
import Seal.Gateway.Broadcast (broadcastListsSnapshot, broadcastAgentDefsChanged, broadcastSkillsChanged, broadcastReposChanged, broadcastChanged, broadcastTurnsStopping, broadcastMachinesChanged)
import Seal.Gateway.Types.Stream (ChangedArea (..))
import Seal.Gateway.ApiError (ApiErrorCode (..), apiErrorJson, apiErrorJsonWith, codeForStatus)
import Seal.Gateway.ProviderIcon
  ( IconCache, IconResult (..), resolveProviderIconBytes, newIconCache )
import Seal.Gateway.ListsSnapshot (buildListsSnapshot)
import Seal.Gateway.MediaType (InlineMediaType (..), inlineMediaTypeFor, svgHardeningCsp)
import Seal.Gateway.SitePreview (siteMediaTypeFor, siteMessageCsp, siteMessagePage, sitePreviewCsp, siteRelPath)
import Seal.Gateway.SessionJson
  ( resolveFallbackMachine, sessionInfoJsonWithSnippet, tabToJson )
import Seal.Gateway.PreviewToken
  ( PreviewOriginHandle, mintPreviewSite, previewOriginBaseUrl, previewOriginUrl )
import Seal.Gateway.Stream (StreamHealth (..), gatewayFeatures, streamHealthMessage, streamHealthStatus)
import Seal.Gateway.OriginGuard (GuardVerdict (..), guardHeadersFrom, sameOriginVerdict)
import Seal.Attachment
  ( AttachmentKind (..), AttachmentRef (..), attachmentBytesCeiling, maxImageBytes, uploadNameText )
import Seal.Gateway.AttachmentSettings (applyAttachmentSettings, attachmentSettingsJson)
import Seal.Gateway.ContextSettings (applyContextSettings, contextSettingsJson)
import Seal.Gateway.Attachments
  ( UploadRequest (..), attachmentErrorJson, attachmentErrorStatus, attachmentJson, handleUpload
  , loadAttachmentLimits
  , lookupAttachment )
import Seal.Gateway.Setup
  ( SetupDeps (..), SetupEnv (..), collectBodyLimited, handleProviderTest, handleSetupState
  , handleSetupLocalExecution
  , handleVaultCreate, handleVaultReopen, handleVaultStartOver, handleVaultUseKey )
import Seal.Providers.ListedModels (Listed (..), ListedModels (..))
import Seal.Gateway.StreamBroker
  ( StreamBroker (..), LiveReply (..), LiveTurn (..), TurnPhase (..), liveTurns, readLiveReply
  , failedSessions, needsYouSessions, thinkingSessions, turnPhaseText, withSessionSendLock, workingSessions )
import Seal.Gateway.OpenApi (encodeOpenApi)
import Seal.Gateway.MachineKeys
  ( commitMachineAuth, machineKeysLock, recoverPendingMachineKeyPromotions
  , sweepPendingMachineKeys )
import Seal.Gateway.Health (HealthDeps (..), ProviderOutcome (..), healthJson, providerOutcomeOf, runHealthChecks)
import Seal.Transcript.TurnFailure (FailureCause)
import Seal.Version (sealCommit, sealSystem, sealVersion)
import Seal.Agent.Runtime.AgentRecord
  ( Activity (..), AgentRecord (..), AgentState (..), readAgentRecord )
import Seal.Gateway.Subagents
  ( SubagentList (..), SubagentRow (..), subagentListing )
import Seal.Gateway.ToolResultPreview (PartCache, PartKey (..), Slice (..), cachedPart, clampPreviewBytes, maxSliceBytes, previewEntry, slicePart, toolResultText)
import Seal.Tools.OutputLog (isLogFileName)
import Seal.Gateway.Transcript
  (ReadLimit (..), readTranscriptEntriesTimed, renderServerTiming, setEncodeMs, showIso, ttEntryCount, limitFromMaybe)
import Seal.Handles.Tab (TabIndex, TabKind (..), mkTabIndex, tabIndexToInt)
import Seal.Harness.Id (newHarnessId)
import Seal.Harness.Registry (HarnessRegistry, snapshot)
import Seal.Providers.ContextWindow (modelContextWindow, modelMaxOutputTokens)
import Seal.Providers.Registry
  ( KnownProvider (..), anthropicOAuthKey, defaultModelFor, knownProviders
  , parseProvider, providerLabel, vaultKeyName
  , customProviderNames, configuredCustomProviderNames, validateProviderName
  , providerRequiresBaseUrl, providerRequiresName
  , kindLabel, resolvedKind, instanceKind
  , vaultKeyNameForName )
import Seal.Providers.Ollama (defaultOllamaBaseUrl, ollamaNeedsKey)
import Seal.Providers.OllamaReadiness
  ( OllamaHostKind (..), OllamaReadiness (..), hostKindFor, readinessWire )
import Seal.Security.Adoption
  (AdoptError (..), ConsentChannel, authorizeAdoption)
import Seal.Session.Machine (machineForSession, renderMachineConfigError)
import Seal.Session.Meta (SessionMeta (..), readSessionMeta)
import Seal.SourceControl.Repo
  ( RepoCredential (..), RepoId, SourceRepo (..), hostAllowed, mkRepoId
  , parseCredentialKind, parseRepoHost, parseVcsKind, repoCredentialKindText
  , repoIdText, urlShapeValid )
import Seal.SourceControl.Registry
  ( RepoRegistryHandle (..), removeRepo, upsertRepo )
import Seal.Security.Vault (VaultHandle (vhDelete, vhGet, vhList, vhPut))
import Seal.Security.Vault.Age (VaultError (VaultKeyNotFound, VaultLocked, VaultNotFound))
import Seal.SourceControl.AccessCheck (accessResultJson, branchesResultJson)
import Seal.Security.Crypto (generateToken, getRandomBytes, sha256Hash)
import Seal.Vault.Commands (VaultRuntime (vrHandleRef))
import Seal.Session.Branch (forkSession)
import Seal.Session.Store
  ( SessionRuntime (..), defaultSessionSelection
  , listSessions, newSession, newSessionMeta, resolveDefaultAgent
  , saveSessionMeta, updateSessionAgent
  , updateSessionSystemOverride
  , updateSessionMark
  , updateSessionDescription
  , updateSessionSealFrontMatter )
import Seal.Session.Mark (SessionMark, markAllowsTab, parseMark)
import Seal.Command.Tab (TabCloseNotifier)
import Seal.Tabs (TabsHandle, closeTabForSession, insertTabH, removeTabH, rebindTabH, renameTabH, snapshotTabs)
import Seal.Tabs.Types (Tab (..), TabRef (..), tlTabs, lookupTab)
import Seal.Web.UiState
  ( LastOptions (..), UiState (..), UiStateHandle
  , addCustomModel, addRepoHistory, getUiState, setLastOptions )
import Seal.Util.StrictIO (decodeFileStrict)

data ApiDeps = ApiDeps
  { adSessionRuntime  :: SessionRuntime
  , adTabsHandle      :: TabsHandle
  , adHarnessRegistry :: HarnessRegistry
  , adAdoptConsent    :: Maybe ConsentChannel
  , adAgentDefs       :: AgentDefBackend
  , adSkills          :: SkillBackend
  , adProviders       :: IO [KnownProvider]
  , adOllamaReadiness :: Text -> IO OllamaReadiness
  , adUiState         :: UiStateHandle
  , adSend            :: Maybe SendDeps
  , adDefaultAgent    :: IO (Maybe Text)
  , adBroker          :: Maybe StreamBroker
  , adTabCloseNotifier :: TabCloseNotifier
  , adRepoRegistry     :: RepoRegistryHandle
  , adAgentRegistry    :: AgentRegistryHandle
  , adConfigRepo       :: ConfigRepo
  , adVault            :: VaultRuntime
  , adPaths            :: SealPaths
  , adWsHealth         :: IO StreamHealth
  , adSecurityConfig   :: IO (Either Text SecurityConfig)
  , adMkSessionExec    :: Maybe (SessionId -> IO SessionExec)
  , adCanonicalOrigin  :: Maybe Text
  , adSetup            :: SetupDeps
  , adAbortReg         :: SessionAbortRegistry
  , adCronStore        :: CronStore
  , adFileExplorer     :: FileExplorerHandle
  , adFileExplorerEnabled :: Bool
  , adPreviewOrigin :: Maybe PreviewOriginHandle
  , adDownloadPromptBytes :: Int
  , adDownloadChunkBytes  :: Int
  , adMediaPreviewBytes   :: Int
  , adDownloadAllowBlocked :: Bool
  , adHttpManager :: Maybe Manager
  , adIconCache :: Maybe IconCache
  , adHealth :: Maybe HealthDeps
  , adPartCache :: Maybe PartCache
  }

apiApp :: ApiDeps -> Application
apiApp deps req respond
  | guardApplies req
  , Rejected why <- sameOriginVerdict (adCanonicalOrigin deps) (guardHeadersFrom req) =
      respond (errJson status403 ("cross-origin request rejected: " <> why))
  | otherwise = dispatchApi deps req respond

guardApplies :: Request -> Bool
guardApplies req =
  requestMethod req `elem` [methodPost, methodPut, methodDelete]
    || pathInfo req == ["api", "setup"]

readSecurityConfigOr :: ApiDeps -> IO SecurityConfig
readSecurityConfigOr deps = fromRight unreadableSecurityConfig <$> adSecurityConfig deps

unreadableSecurityConfig :: SecurityConfig
unreadableSecurityConfig =
  defaultSecurityConfig { scUntrustedExec = Just (UntrustedExecFileConfig False False) }

allowsLocalhost :: ApiDeps -> IO Bool
allowsLocalhost deps = either (const False) allowLocalhostFromSecurity <$> adSecurityConfig deps

setupEnv :: ApiDeps -> SetupEnv
setupEnv deps = SetupEnv
  { sePaths        = adPaths deps
  , seHandleRef    = vrHandleRef (adVault deps)
  , seConfigPath   = srConfigPath (adSessionRuntime deps)
  , seSecurityPath = securityFilePath (adPaths deps)
  , seProviders    = adProviders deps
  , seOllamaReadiness = adOllamaReadiness deps
  , seDeps         = adSetup deps
  , seRepoRegistry = adRepoRegistry deps
  }

dispatchApi :: ApiDeps -> Application
dispatchApi deps req respond =
  case (requestMethod req, pathInfo req) of
    (m', ["api", "health"]) | m' == methodGet ->
      do
        wsHealth <- adWsHealth deps
        previewOrigin <- maybe (pure Nothing) previewOriginBaseUrl (adPreviewOrigin deps)
        respond (jsonOk (object
          [ "status" .= ("ok" :: Text)
          , "wsPort" .= shPort wsHealth
          , "wsStatus" .= streamHealthStatus wsHealth
          , "wsMessage" .= streamHealthMessage wsHealth
          , "previewOrigin" .= previewOrigin
          , "bootId" .= fmap sbBootId (adBroker deps)
          , "features" .= gatewayFeatures
          ]))
    (m', ["api", "setup"]) | m' == methodGet ->
      respond =<< handleSetupState (setupEnv deps)
    (m', ["api", "setup", "vault"]) | m' == methodPost -> do
      r <- handleVaultCreate (setupEnv deps) req
      for_ (adHealth deps) _healthDeps_changed
      respond r
    (m', ["api", "setup", "vault", "reopen"]) | m' == methodPost -> do
      r <- handleVaultReopen (setupEnv deps)
      for_ (adHealth deps) _healthDeps_changed
      respond r
    (m', ["api", "setup", "vault", "use-key"]) | m' == methodPost -> do
      r <- handleVaultUseKey (setupEnv deps) req
      for_ (adHealth deps) _healthDeps_changed
      respond r
    (m', ["api", "setup", "vault", "start-over"]) | m' == methodPost -> do
      r <- handleVaultStartOver (setupEnv deps) req
      for_ (adHealth deps) _healthDeps_changed
      respond r
    (m', ["api", "setup", "local-execution"]) | m' == methodPost -> do
      r <- handleSetupLocalExecution (setupEnv deps) req
      broadcastMachinesChanged (adBroker deps)
      respond r
    (m', ["api", "providers", name, "test"]) | m' == methodPost ->
      respond =<< handleProviderTest (setupEnv deps) (providerTested deps) name req
    (m', ["api", "commands"]) | m' == methodGet ->
      respond =<< handleCommands deps
    (m', ["api", "machines"]) | m' == methodGet ->
      respond =<< handleMachines deps
    (m', ["api", "machines", "key", "classify"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< handleMachineKeyClassify deps body
    (m', ["api", "machines", name, "key"]) | m' == methodPost ->
      respond =<< handleMachineKeyCreate deps name
    (m', ["api", "machines", name, "key", token]) | m' == methodDelete ->
      respond =<< handleMachineKeyDiscard deps name token
    (m', ["api", "machines", name]) | m' == methodGet ->
      respond =<< handleMachineGet deps name
    (m', ["api", "machines"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< handleMachineCreate deps body
    (m', ["api", "machines", "default"]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< handleMachineDefault deps body
    (m', ["api", "machines", name]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< handleMachineUpdate deps name body
    (m', ["api", "machines", name]) | m' == methodDelete ->
      respond =<< handleMachineDelete deps name
    (m', ["api", "machines", name, "test"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< handleMachineTest deps name body
    (m', ["api", "tabs"]) | m' == methodGet -> do
      tl <- snapshotTabs (adTabsHandle deps)
      let tabsJson = map tabToJson (tlTabs tl)
      respond (jsonLBS status200 (A.encode tabsJson))
    (m', ["api", "version"]) | m' == methodGet ->
      respond (jsonOk (object
        [ "version" .= sealVersion
        , "commit" .= sealCommit
        , "system" .= sealSystem
        ]))
    (m', ["api", "health", "checks"]) | m' == methodGet -> case adHealth deps of
      Nothing -> respond (errJson status503 "health checks are not available")
      Just hd -> respond . jsonOk . healthJson =<< runHealthChecks (_healthDeps_sources hd)
    (m', ["api", "client-log"]) | m' == methodPost ->
      respond =<< handleClientLog req
    (m', ["api", "lists"]) | m' == methodGet -> do
      thinkingSids <- case adBroker deps of
        Just broker -> thinkingSessions broker
        Nothing    -> pure Set.empty
      workingSids <- maybe (pure Set.empty) workingSessions (adBroker deps)
      needsYouSids <- maybe (pure Set.empty) needsYouSessions (adBroker deps)
      failedSids <- maybe (pure Set.empty) failedSessions (adBroker deps)
      snap <- buildListsSnapshot (adTabsHandle deps) (srPaths (adSessionRuntime deps)) thinkingSids workingSids needsYouSids failedSids
      respond (jsonLBS status200 (A.encode snap))
    (m', ["api", "sessions"]) | m' == methodGet -> do
      let paths = srPaths (adSessionRuntime deps)
      metas <- listSessions paths
      machineFallback <- resolveFallbackMachine paths
      infos <- mapM (sessionInfoJsonWithSnippet machineFallback paths) metas
      respond (jsonLBS status200 (A.encode infos))
    (m', ["api", "sessions", sid, "transcript"]) | m' == methodGet ->
      respond =<< handleTranscript deps sid req
    (m', ["api", "sessions", sid, "transcript", "tool-result"]) | m' == methodGet ->
      respond =<< handleToolResultSlice deps sid req
    (m', ["api", "sessions", sid, "tool-output"]) | m' == methodGet ->
      respond =<< handleToolOutputSlice deps sid req
    (m', ["api", "sessions", sid, "send"]) | m' == methodPost -> do
      body <- collectBody req
      case adSend deps of
        Nothing -> respond (jsonOk (object ["kind" .= ("assistant" :: Text)]))
        Just sendDeps -> do
          let (msg, mSrc0) = parseSendBody body
          case mkSessionId sid of
            Left e   -> respond (errJson status400 ("invalid session id: " <> e))
            Right sId -> do
              let bodyVal = A.decode body :: Maybe A.Value
                  passkeyFromBody = case bodyVal of
                    Just (A.Object o) -> case KeyMap.lookup (Key.fromText "passkeyId") o of
                      Just (A.String t) -> Just t
                      _                 -> Nothing
                    _ -> Nothing
                  passkey = passkeyFromBody `maybeAlt` (TE.decodeUtf8 <$> lookup "X-Passkey-Id" (requestHeaders req))
                  ip = clientIpFromRequest req
                  mSrc = case mSrc0 of
                    Just src -> Just (augmentMessageSource src passkey ip)
                    Nothing  -> mkWebMessageSource sId passkey ip
              case parseSendAttachments body of
                Left e -> respond (errJson status400 e)
                Right attachmentIds -> do
                  tid <- newTurnId
                  outcome <- handleSendTurnWithAttachments sendDeps tid (parseSendMode body) sId mSrc msg attachmentIds
                  let (code, val) = sendOutcomeJsonForTurn tid outcome
                  respond (jsonLBS (statusFromInt code) (A.encode val))
    (m', ["api", "sessions", sid, "stop"]) | m' == methodPost -> do
       case mkSessionId sid of
         Left e   -> respond (errJson status400 ("invalid session id: " <> e))
         Right sId -> do
           setSessionAbort (adAbortReg deps) sId
           broadcastTurnsStopping (adBroker deps) sId
           forM_ (adSend deps) $ \sendDeps -> cancelSessionQuestions sendDeps sId
           now <- getCurrentTime
           forM_ (adSend deps) $ \sendDeps ->
             cancelRunsForParent (bRunRecords (sdBackends sendDeps)) sId now "killed"
           pending <- case adSend deps of
             Just sendDeps -> sessionTurnInFlight (sdLocks sendDeps) sId
             Nothing       -> pure True
           current <- case adBroker deps of
             Just broker -> listToMaybe <$> liveTurns broker sId
             Nothing     -> pure Nothing
           respond (jsonOk (object
             [ "aborted" .= True
             , "pending" .= pending
             , "turn" .= fmap (\t -> object
                 [ "turnId" .= _liveTurn_id t
                 , "state" .= turnPhaseText (_liveTurn_phase t) ]) current
             ]))
    (m', ["api", "sessions", sid, "setup-repo"]) | m' == methodPost -> do
      body <- collectBody req
      case parseSetupRepoBody body of
        Nothing -> respond (errJson status400 "missing or invalid 'url' field")
        Just (url, mBranch) -> case adSend deps of
          Nothing -> respond (jsonOk (object ["ok" .= True, "target" .= ("" :: Text), "status" .= ("stubbed" :: Text)]))
          Just sendDeps -> case mkSessionId sid of
            Left e -> respond (errJson status400 ("invalid session id: " <> e))
            Right sId -> do
              eRes <- handleSetupRepo sendDeps sId url mBranch
              when (isRight eRes) $
                broadcastAgentDefsChanged (adBroker deps)
              respond (handleSetupRepoResponse eRes)
    (m', ["api", "sessions", sid, "agents"]) | m' == methodGet -> do
      case mkSessionId sid of
        Left e -> respond (errJson status400 ("invalid session id: " <> e))
        Right sId -> respond =<< handleSessionAgents deps sId
    (m', ["api", "sessions", sid, "subagents"]) | m' == methodGet ->
      case mkSessionId sid of
        Left e -> respond (errJson status400 ("invalid session id: " <> e))
        Right sId -> respond =<< handleSessionSubagents deps sId
    (m', ["api", "sessions", sid, "subagents", child, "again"]) | m' == methodPost ->
      case (mkSessionId sid, mkSessionId child) of
        (Left e, _) -> respond (errJson status400 ("invalid session id: " <> e))
        (_, Left e) -> respond (errJson status400 ("invalid child session id: " <> e))
        (Right sId, Right cId) -> respond =<< handleSubagentAgain deps sId cId
    (m', ["api", "sessions", sid, "subagents", child, "stop"]) | m' == methodPost ->
      case (mkSessionId sid, mkSessionId child) of
        (Left e, _) -> respond (errJson status400 ("invalid session id: " <> e))
        (_, Left e) -> respond (errJson status400 ("invalid child session id: " <> e))
        (Right sId, Right cId) -> respond =<< handleSubagentStop deps sId cId
    (m', ["api", "sessions", sid, "attachments"]) | m' == methodPost ->
      respond =<< handleAttachmentUpload deps sid req
    (m', ["api", "sessions", sid, "attachments", aid]) | m' == methodGet ->
      respond =<< handleAttachmentGet deps sid aid req
    (m', ["api", "sessions", sid, "workdir"]) | m' == methodGet ->
      case mkSessionId sid of
        Left e -> respond (errJson status400 ("invalid session id: " <> e))
        Right sId -> respond =<< handleSessionWorkdir deps sId
    (m', ["api", "sessions", sid, "description"]) | m' == methodPut -> do
      body <- collectBody req
      case mkSessionId sid of
        Left e  -> respond (errJson status400 ("invalid session id: " <> e))
        Right sId -> respond =<< handleSessionDescription deps sId body
    (m', ["api", "sessions", sid, "mark"]) | m' == methodPut -> do
      body <- collectBody req
      case mkSessionId sid of
        Left _   -> respond (errJson status400 "invalid session id")
        Right sId -> case parseMarkField body of
          Nothing    -> respond (errJson status400 "missing or invalid 'mark' field")
          Just mark  -> respond =<< handleSessionMark deps sId mark
    (m', ["api", "sessions", sid, "prompt"]) | m' == methodPut -> do
      body <- collectBody req
      case mkSessionId sid of
        Left e  -> respond (errJson status400 ("invalid session id: " <> e))
        Right sId -> respond =<< handleSessionPrompt deps sId body
    (m', ["api", "sessions", sid, "agent"]) | m' == methodPut -> do
      body <- collectBody req
      case mkSessionId sid of
        Left e  -> respond (errJson status400 ("invalid session id: " <> e))
        Right sId -> respond =<< handleSessionAgent deps sId body
    (m', ["api", "sessions", sid, "seal-front-matter"]) | m' == methodPut -> do
      body <- collectBody req
      case mkSessionId sid of
        Left e  -> respond (errJson status400 ("invalid session id: " <> e))
        Right sId -> respond =<< handleSessionSealFrontMatter deps sId body
    (m', ["api", "sessions", sid, "state"]) | m' == methodGet ->
      case mkSessionId sid of
        Left e -> respond (errJson status400 ("invalid session id: " <> e))
        Right sId -> respond =<< handleSessionState deps sId
    (m', ["api", "sessions", sid, "questions"]) | m' == methodGet ->
      case adSend deps of
        Nothing -> respond (jsonLBS status200 (A.encode ([] :: [Value])))
        Just _sendDeps -> respond =<< handleListQuestions deps sid
    (m', ["api", "sessions", sid, "questions", qid, "answer"]) | m' == methodPost -> do
      body <- collectBody req
      case adSend deps of
        Nothing -> respond (errJson status501 "ask/reply not wired")
        Just sendDeps -> case mkSessionId sid of
          Left e -> respond (errJson status400 ("invalid session id: " <> e))
          Right sId -> case parseAnswerBody body of
            Left e -> respond (errJson status400 e)
            Right (Left scope) -> do
              eRes <- handleAnswerDelivery sendDeps sId qid scope
              case eRes of
                Left e     -> respond (errJson status400 e)
                Right acc -> respond (jsonOk (object ["ok" .= True, "accepted" .= acc]))
            Right (Right answerText) -> do
              eRes <- handleAnswerTextDelivery sendDeps sId qid answerText
              case eRes of
                Left e     -> respond (errJson status400 e)
                Right acc -> respond (jsonOk (object ["ok" .= True, "accepted" .= acc]))
    (m', ["api", "sessions", sid, "questions", qid, "cancel"]) | m' == methodPost ->
      case adSend deps of
        Nothing -> respond (errJson status501 "ask/reply not wired")
        Just sendDeps -> case mkSessionId sid of
          Left e -> respond (errJson status400 ("invalid session id: " <> e))
          Right sId -> do
            eRes <- handleAskCancel sendDeps sId qid
            case eRes of
              Left e -> respond (errJson status400 e)
              Right cnl -> respond (jsonOk (object ["ok" .= True, "cancelled" .= cnl]))
    (m', ["api", "harnesses"]) | m' == methodGet -> do
      entries <- snapshot (adHarnessRegistry deps)
      respond (jsonLBS status200 (A.encode entries))
    (m', ["api", "harnesses", "discover"]) | m' == methodGet ->
      respond (jsonLBS status200 (A.encode ([] :: [Value])))
    (m', ["api", "agents"]) | m' == methodGet -> do
      defs <- adbList (adAgentDefs deps)
      mDef <- adDefaultAgent deps
      respond (jsonLBS status200 (A.encode (map (agentInfoJson mDef) defs)))
    (m', ["api", "agents", "default"]) | m' == methodGet ->
      respond =<< handleAgentGetDefault deps
    (m', ["api", "agents", "default"]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< handleAgentSetDefault deps body
    (m', ["api", "agents", aid]) | m' == methodGet ->
      respond =<< handleAgentGet deps aid
    (m', ["api", "agents"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< handleAgentCreate deps body
    (m', ["api", "agents", aid]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< handleAgentUpdate deps aid body
    (m', ["api", "agents", aid]) | m' == methodDelete ->
      respond =<< handleAgentDelete deps aid
    (m', ["api", "tools"]) | m' == methodGet ->
      respond (jsonOk (A.toJSON [ A.object [ "name" .= n ] | OpName n <- sessionToolNames ]))
    (m', ["api", "skills"]) | m' == methodGet -> do
      skills <- sbList (adSkills deps)
      respond (jsonLBS status200 (A.encode (map skillInfoJson skills)))
    (m', ["api", "skills", sid]) | m' == methodGet ->
      respond =<< handleSkillGet deps sid
    (m', ["api", "skills"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< handleSkillCreate deps body
    (m', ["api", "skills", sid]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< handleSkillUpdate deps sid body
    (m', ["api", "skills", sid]) | m' == methodDelete ->
      respond =<< handleSkillDelete deps sid
    (m', ["api", "repos"]) | m' == methodGet -> do
      eRepos <- rrhList (adRepoRegistry deps)
      case eRepos of
        Left err -> respond (errJson status500 err)
        Right rs -> respond (jsonLBS status200 (A.encode (map repoInfoJson rs)))
    (m', ["api", "repos"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< handleRepoCreate deps body
    (m', ["api", "repos", rid]) | m' == methodGet ->
      respond =<< handleRepoGet deps rid
    (m', ["api", "repos", rid]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< handleRepoUpdate deps rid body
    (m', ["api", "repos", rid]) | m' == methodDelete ->
      respond =<< handleRepoDelete deps rid
    (m', ["api", "repos", rid, "deploy-key"]) | m' == methodGet ->
      respond =<< handleRepoDeployKey deps rid
    (m', ["api", "repos", rid, "deploy-key", "generate"]) | m' == methodPost ->
      respond =<< handleRepoDeployKeyGenerate deps rid
    (m', ["api", "repos", rid, "check"]) | m' == methodPost ->
      respond =<< handleRepoCheck deps rid
    (m', ["api", "repos", rid, "branches"]) | m' == methodGet ->
      respond =<< handleRepoBranches deps rid
    -- GET /api/secrets -> all vault key names (values are NEVER returned).
    -- 500 when the vault is unconfigured/locked. Trust boundary:
    -- loopback-only, matching /api/repos.
    (m', ["api", "secrets"]) | m' == methodGet ->
      respond =<< handleSecretList deps
    (m', ["api", "secrets"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedSecrets =<< handleSecretPut deps body
    (m', ["api", "secrets", sname]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedSecrets =<< handleSecretUpdate deps sname body
    (m', ["api", "secrets", sname]) | m' == methodDelete ->
      respond =<< announceSaved deps ChangedSecrets =<< handleSecretDelete deps sname
    (m', ["api", "providers"]) | m' == methodGet -> do
      configured <- adProviders deps
      let cfgPath = srConfigPath (adSessionRuntime deps)
      respond =<< withReadableConfig cfgPath (\cfg -> do
        mh <- readIORef (vrHandleRef (adVault deps))
        customs <- configuredCustomProviderNames mh cfg
        let cfgSet = Set.fromList (map providerLabel configured <> customs)
        customInfos <- mapM (\name -> do
          r <- adOllamaReadiness deps name
          pure (object (
            [ "name" .= name
            , "type" .= kindLabel cfg name
            , "configured" .= True
            , "models" .= providerModels cfg name
            ] <> readinessFields (Just r) (resolvedKind cfg name == Just OllamaProvider) SnakeCaseKeys)))
          customs
        readiness <- adOllamaReadiness deps "ollama"
        pure (jsonLBS status200 (A.encode
          (map (providerInfoJson cfg cfgSet (Just readiness)) knownProviders
            <> customInfos))))
    (m', ["api", "providers", "all"]) | m' == methodGet ->
      respond =<< handleProvidersAll deps
    (m', ["api", "providers"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedProviders =<< handleProviderCreate deps body
    (m', ["api", "providers", "default"]) | m' == methodGet ->
      respond =<< handleProviderDefaultGet deps
    (m', ["api", "providers", "default"]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedProviders =<< handleProviderDefaultPut deps body
    (m', ["api", "providers", p]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedProviders =<< handleProviderUpdate deps p body
    (m', ["api", "providers", p]) | m' == methodDelete -> do
     resp <- handleProviderDelete deps p
     when (statusIsSuccessful (responseStatus resp)) $
       lmForget (sdListedModels (adSetup deps)) p
     respond =<< announceSaved deps ChangedProviders resp
    (m', ["api", "providers", p, "icon"]) | m' == methodGet ->
      respond =<< handleProviderIcon deps p
    (m', ["api", "providers", p, "models"]) | m' == methodGet ->
      respond (jsonLBS status200 (A.encode (providerModelsJson p)))
    (m', ["api", "providers", _p, "models", m, "context"]) | m' == methodGet ->
      respond (jsonOk (object
        [ "contextWindow" .= modelContextWindow m
        , "maxOutputTokens" .= modelMaxOutputTokens m
        ]))
    (m', ["api", "channels"]) | m' == methodGet ->
      respond =<< handleChannelsList deps
    (m', ["api", "channels"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedChannels =<< handleChannelCreate deps body
    (m', ["api", "channels", cid]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedChannels =<< handleChannelUpdate deps cid body
    (m', ["api", "channels", cid]) | m' == methodDelete ->
      respond =<< announceSaved deps ChangedChannels =<< handleChannelDelete deps cid
    (m', ["api", "settings", "attachments"]) | m' == methodGet ->
      respond =<< handleAttachmentSettingsGet deps
    (m', ["api", "settings", "attachments"]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedAttachments =<< handleAttachmentSettingsPut deps body
    (m', ["api", "settings", "context"]) | m' == methodGet ->
      respond =<< handleContextSettingsGet deps
    (m', ["api", "settings", "context"]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedContext =<< handleContextSettingsPut deps body
    (m', ["api", "ui", "state"]) | m' == methodGet -> do
      st <- getUiState (adUiState deps)
      respond (jsonLBS status200 (A.encode (uiStateJson st)))
    (m', ["api", "ui", "state"]) | m' == methodPut -> do
      body <- collectBody req
      case A.decode body :: Maybe A.Value of
        Just v  -> respond =<< handleUiStatePut deps v
        Nothing -> respond (errJson status400 "invalid JSON body")
    (m', ["api", "ui", "custom-models"]) | m' == methodPost -> do
      body <- collectBody req
      case A.decode body :: Maybe A.Value of
        Just v  -> respond =<< handleUiCustomModelAdd deps v
        Nothing -> respond (errJson status400 "invalid JSON body")
    (m', ["api", "ui", "repos"]) | m' == methodPost -> do
      body <- collectBody req
      case A.decode body :: Maybe A.Value of
        Just v  -> respond =<< handleUiRepoAdd deps v
        Nothing -> respond (errJson status400 "invalid JSON body")
    (m', ["api", "tabs", "new"]) | m' == methodPost -> do
      body <- collectBody req
      case A.decode body :: Maybe A.Value of
        Just v  -> respond =<< handleTabNew deps v
        Nothing -> respond (errJson status400 "invalid JSON body")
    (m', ["api", "sessions", "new"]) | m' == methodPost -> do
      body <- collectBody req
      case A.decode body :: Maybe A.Value of
        Just v  -> respond =<< handleSessionNew deps v
        Nothing -> respond =<< handleSessionNew deps (A.object [])
    (m', ["api", "sessions", sid, "new"]) | m' == methodPost -> do
      body <- collectBody req
      case A.decode body :: Maybe A.Value of
        Just v  -> respond =<< handleSessionRebindNew deps sid v
        Nothing -> respond =<< handleSessionRebindNew deps sid (A.object [])
    (m', ["api", "tabs", idx, "close"]) | m' == methodPost ->
      respond =<< handleTabRemove deps idx
    (m', ["api", "tabs", idx, "rename"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< handleTabRename deps idx body
    (m', ["api", "tabs", idx, "dismiss"]) | m' == methodPost ->
      respond =<< handleTabRemove deps idx
    (m', ["api", "tabs", idx, "acknowledge"]) | m' == methodPost ->
      respond =<< handleTabAck deps idx
    (m', ["api", "tabs", idx, "release"]) | m' == methodPost ->
      respond =<< handleTabAck deps idx
    (m', ["api", "tabs", idx, "destroy"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< handleTabDestroy deps idx body
    (m', ["api", "adopt"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< handleAdopt deps body
    (m', ["api", "files"]) | m' == methodGet ->
      respond =<< handleFilesList deps req
    (m', ["api", "files", "content"]) | m' == methodGet ->
      respond =<< handleFileContent deps req
    (m', ["api", "files", "download"]) | m' == methodGet ->
      respond =<< handleFileDownload deps req
    (m', ["api", "files", "stat"]) | m' == methodGet ->
      respond =<< handleFileStat deps req
    (m', ["api", "files", "download", "manifest"]) | m' == methodGet ->
      respond =<< handleFileManifest deps req
    (m', ["api", "files", "download", "chunk"]) | m' == methodGet ->
      respond =<< handleFileChunk deps req
    (m', "api" : "files" : "site" : root : rest) | m' == methodGet ->
      respond =<< handleSiteFile deps root rest
    (m', ["api", "files", "site-preview"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< handleMintSitePreview deps body
    (m', ["api", "openapi.json"]) | m' == methodGet ->
      respond (jsonLBS status200 encodeOpenApi)
    (m', ["api", "openapi"]) | m' == methodGet ->
      respond (responseLBS status200 [("Content-Type", "text/html")] swaggerUiHtml)
    (m', ["api", "cron"]) | m' == methodGet ->
      respond =<< handleCronList deps
    (m', ["api", "cron"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedSchedules =<< handleCronCreate deps body
    (m', ["api", "cron", jid]) | m' == methodGet ->
      respond =<< handleCronGet deps jid
    (m', ["api", "cron", jid]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedSchedules =<< handleCronUpdate deps jid body
    (m', ["api", "cron", jid]) | m' == methodDelete ->
      respond =<< announceSaved deps ChangedSchedules =<< handleCronDelete deps jid
    (_m', _) | requestMethod req == methodOptions ->
      respond (responseLBS status204 [] "")
    _ -> respond (responseLBS status404 [("Content-Type", "application/json")] "{\"error\":\"not found\"}")

announceSaved :: ApiDeps -> ChangedArea -> Response -> IO Response
announceSaved deps area resp = do
  when (statusIsSuccessful (responseStatus resp)) $
    broadcastChanged (adBroker deps) area
  pure resp

swaggerUiHtml :: BL.ByteString
swaggerUiHtml = BL.fromChunks
  [ "<!DOCTYPE html><html><head><meta charset=\"utf-8\">"
  , "<title>Seal Harness API Docs</title>"
  , "<link rel=\"stylesheet\" href=\"https://unpkg.com/swagger-ui-dist@5.18.2/swagger-ui.css\">"
  , "</head><body><div id=\"swagger-ui\"></div>"
  , "<script src=\"https://unpkg.com/swagger-ui-dist@5.18.2/swagger-ui-bundle.js\"></script>"
  , "<script src=\"https://unpkg.com/swagger-ui-dist@5.18.2/swagger-ui-standalone-preset.js\"></script>"
  , "<script>window.onload=function(){SwaggerUIBundle({url:'/api/openapi.json',dom_id:'#swagger-ui',deepLinking:true,presets:[SwaggerUIBundle.presets.apis,SwaggerUIStandalonePreset],layout:'StandaloneLayout'});};</script>"
  , "</body></html>"
  ]

handleCronList :: ApiDeps -> IO Response
handleCronList deps = do
  jobs <- csList (adCronStore deps) False
  pure (jsonLBS status200 (A.encode (map cronJobSummaryJson jobs)))

handleCronCreate :: ApiDeps -> BL.ByteString -> IO Response
handleCronCreate deps body =
  case A.decode body :: Maybe A.Value of
    Nothing -> pure (errJson status400 "invalid JSON body")
    Just v -> case parseCronCreateInput v of
      Left e -> pure (errJson status400 e)
      Right input -> do
        eJob <- CronOps.createJob
          (adCronStore deps)
          (ciName input)
          (ciSchedule input)
          (ciTimezone input)
          (ciPrompt input)
          (ciAgentDefId input)
          (ciProvider input)
          (ciModel input)
          (ciEnabled input)
          (ciOneShot input)
        case eJob of
          Left e -> pure (errJson status400 e)
          Right job -> do
            now <- getCurrentTime
            mNextFire <- computeNextFire (cjSchedule job) (cjTimezone job) now
            pure (jsonCreated (cronJobDetailJson job mNextFire))

handleCronGet :: ApiDeps -> Text -> IO Response
handleCronGet deps jidText =
  case mkCronJobId jidText of
    Left e -> pure (errJson status400 ("invalid cron job id: " <> e))
    Right jid -> do
      mJob <- csRead (adCronStore deps) jid
      case mJob of
        Nothing -> pure (errJson status404 ("cron job not found: " <> cronJobIdText jid))
        Just job -> do
          now <- getCurrentTime
          mNextFire <- computeNextFire (cjSchedule job) (cjTimezone job) now
          pure (jsonLBS status200 (A.encode (cronJobDetailJson job mNextFire)))

handleCronUpdate :: ApiDeps -> Text -> BL.ByteString -> IO Response
handleCronUpdate deps jidText body =
  case mkCronJobId jidText of
    Left e -> pure (errJson status400 ("invalid cron job id: " <> e))
    Right jid -> case A.decode body :: Maybe A.Value of
      Nothing -> pure (errJson status400 "invalid JSON body")
      Just v -> case parseCronUpdateInput v of
        Left e -> pure (errJson status400 e)
        Right upd -> do
          eJob <- CronOps.updateJobWhen (adCronStore deps) jid (not . (`staleFor` v) . cronEditableJson) upd
          now <- getCurrentTime
          case eJob of
            Left e -> pure (errJson status400 e)
            Right (Left current) -> do
              mNextFire <- computeNextFire (cjSchedule current) (cjTimezone current) now
              pure (staleVersionJson (cronJobDetailJson current mNextFire))
            Right (Right job) -> do
              mNextFire <- computeNextFire (cjSchedule job) (cjTimezone job) now
              pure (jsonLBS status200 (A.encode (cronJobDetailJson job mNextFire)))

handleCronDelete :: ApiDeps -> Text -> IO Response
handleCronDelete deps jidText =
  case mkCronJobId jidText of
    Left e -> pure (errJson status400 ("invalid cron job id: " <> e))
    Right jid -> do
      _ <- CronOps.deleteJob (adCronStore deps) jid
      pure noContent

cronEditableJson :: CronJob -> A.Value
cronEditableJson j = A.object
  [ "name" .= cjName j
  , "schedule" .= cjSchedule j
  , "timezone" .= cjTimezone j
  , "prompt" .= cjPrompt j
  , "agent_def_id" .= cjAgentDefId j
  , "provider" .= cjProvider j
  , "model" .= cjModel j
  , "enabled" .= cjEnabled j
  , "one_shot" .= cjOneShot j
  ]

cronJobSummaryJson :: CronJob -> A.Value
cronJobSummaryJson j = A.object
  [ "id" .= cjId j
  , "version" .= itemVersion (cronEditableJson j)
  , "name" .= cjName j
  , "schedule" .= cjSchedule j
  , "timezone" .= cjTimezone j
  , "prompt" .= cjPrompt j
  , "agent_def_id" .= cjAgentDefId j
  , "provider" .= cjProvider j
  , "model" .= cjModel j
  , "enabled" .= cjEnabled j
  , "one_shot" .= cjOneShot j
  , "created_at" .= cjCreatedAt j
  , "updated_at" .= cjUpdatedAt j
  , "last_fire" .= cjLastFire j
  , "run_count" .= cjRunCount j
  , "consecutive_failures" .= cjConsecutiveFailures j
  ]

cronJobDetailJson :: CronJob -> Maybe UTCTime -> A.Value
cronJobDetailJson j mNextFire = A.object
  [ "id" .= cjId j
  , "version" .= itemVersion (cronEditableJson j)
  , "name" .= cjName j
  , "schedule" .= cjSchedule j
  , "timezone" .= cjTimezone j
  , "prompt" .= cjPrompt j
  , "agent_def_id" .= cjAgentDefId j
  , "provider" .= cjProvider j
  , "model" .= cjModel j
  , "enabled" .= cjEnabled j
  , "one_shot" .= cjOneShot j
  , "created_at" .= cjCreatedAt j
  , "updated_at" .= cjUpdatedAt j
  , "last_fire" .= cjLastFire j
  , "run_count" .= cjRunCount j
  , "consecutive_failures" .= cjConsecutiveFailures j
  , "next_fire" .= mNextFire
  ]

data CronCreateInput = CronCreateInput
  { ciName       :: !Text
  , ciSchedule   :: !Text
  , ciTimezone   :: !(Maybe Text)
  , ciPrompt     :: !Text
  , ciAgentDefId :: !(Maybe Text)
  , ciProvider   :: !(Maybe Text)
  , ciModel      :: !(Maybe Text)
  , ciEnabled    :: !Bool
  , ciOneShot    :: !Bool
  }

parseCronCreateInput :: A.Value -> Either Text CronCreateInput
parseCronCreateInput v = case parseMaybe parser v of
  Nothing -> Left "invalid cron create body: expected name, schedule, prompt"
  Just r  -> Right r
  where
    parser = withObject "cron create" $ \o -> do
      name <- o .: "name"
      sched <- o .: "schedule"
      mTz <- o .:? "timezone"
      prompt <- o .: "prompt"
      mAid <- o .:? "agent_def_id"
      mProv <- o .:? "provider"
      mModel <- o .:? "model"
      enabled <- fromMaybe False <$> o .:? "enabled"
      oneShot <- fromMaybe False <$> o .:? "one_shot"
      pure CronCreateInput
        { ciName = name, ciSchedule = sched, ciTimezone = mTz
        , ciPrompt = prompt, ciAgentDefId = mAid
        , ciProvider = mProv, ciModel = mModel
        , ciEnabled = enabled, ciOneShot = oneShot }

parseCronUpdateInput :: A.Value -> Either Text CronOps.CronUpdate
parseCronUpdateInput v = case parseMaybe parser v of
  Nothing -> Left "invalid cron update body"
  Just r  -> Right r
  where
    parser = withObject "cron update" $ \o -> do
      mName <- o .:? "name"
      mSched <- o .:? "schedule"
      mTz <- o .:? "timezone"
      mPrompt <- o .:? "prompt"
      mAid <- o .:? "agent_def_id"
      mProv <- o .:? "provider"
      mModel <- o .:? "model"
      mEnabled <- o .:? "enabled"
      mOneShot <- o .:? "one_shot"
      pure CronOps.CronUpdate
        { CronOps.cuName = mName, CronOps.cuSchedule = mSched, CronOps.cuTimezone = mTz
        , CronOps.cuPrompt = mPrompt, CronOps.cuAgentDefId = mAid
        , CronOps.cuProvider = mProv, CronOps.cuModel = mModel
        , CronOps.cuEnabled = mEnabled, CronOps.cuOneShot = mOneShot }


maxClientLogBytes :: Int
maxClientLogBytes = 8192

handleClientLog :: Request -> IO Response
handleClientLog req = do
  ebody <- collectBodyLimited maxClientLogBytes req
  case ebody of
    Left () -> pure (errJson status413 "client log body too large")
    Right raw -> case A.eitherDecodeStrict' raw :: Either String Value of
      Right (Object o) -> do
        let field k = case KeyMap.lookup (Key.fromText k) o of
              Just (String t) -> Just t
              _               -> Nothing
            level = fromMaybe "info" (field "level")
            severity = case level of
              "warn"  -> WarningS
              "debug" -> DebugS
              _       -> InfoS
            clean = T.filter (not . isControl) (T.take 2000 (fromMaybe "" (field "msg")))
        globalLogIO severity (ls ("[web] " <> clean))
        pure (responseLBS status204 [] "")
      _ -> pure (errJson status400 "invalid client log")

collectBody :: Request -> IO BL.ByteString
collectBody req = go []
  where
    go acc = do
      chunk <- getRequestBodyChunk req
      if BC.null chunk
        then pure (BL.fromChunks (reverse acc))
        else go (chunk : acc)

flattenMaybe :: Maybe (Maybe a) -> Maybe a
flattenMaybe Nothing = Nothing
flattenMaybe (Just x) = x

augmentMessageSource :: MessageSource -> Maybe Text -> Maybe Text -> MessageSource
augmentMessageSource src mPasskey mIp =
  src
    { msUserId = case msUserId src of
        Just _  -> msUserId src
        Nothing -> case mPasskey of
          Nothing -> Nothing
          Just p  -> case mkUserId p of
            Right u -> Just u
            Left _  -> Nothing
    , msOpen = case mIp of
        Nothing -> msOpen src
        Just ip -> Map.insert "clientIp" ip (msOpen src)
    }

clientIpFromRequest :: Request -> Maybe Text
clientIpFromRequest req =
  case forwardedFor req of
    Just ip -> Just (T.strip ip)
    Nothing -> sockAddrToText (remoteHost req)
  where
    forwardedFor r = do
      v <- lookup "X-Forwarded-For" (requestHeaders r)
           `maybeAlt` lookup "X-Real-Ip" (requestHeaders r)
      let first = T.takeWhile (/= ',') (TE.decodeUtf8 v)
      if T.null (T.strip first) then Nothing else Just first
    sockAddrToText (SockAddrInet _ ha) =
      let (a,b,c,d) = hostAddressToTuple ha
      in Just (T.intercalate "." (map (T.pack . show) [a,b,c,d]))
    sockAddrToText (SockAddrInet6 {}) = Nothing
    sockAddrToText _ = Nothing

maybeAlt :: Maybe a -> Maybe a -> Maybe a
maybeAlt (Just x) _ = Just x
maybeAlt Nothing  y = y

triggerBroadcast :: ApiDeps -> IO ()
triggerBroadcast deps =
  case adBroker deps of
    Nothing      -> pure ()
    Just broker  -> broadcastListsSnapshot broker (adTabsHandle deps) (srPaths (adSessionRuntime deps))

parseSetupRepoBody :: BL.ByteString -> Maybe (Text, Maybe Text)
parseSetupRepoBody body =
  case A.decode body :: Maybe A.Value of
    Just (A.Object o) -> case KeyMap.lookup (Key.fromText "url") o of
      Just (A.String t) | not (T.null (T.strip t)) ->
        Just (t, branchOf o)
      _ -> Nothing
    _ -> Nothing
  where
    branchOf o = case KeyMap.lookup (Key.fromText "branch") o of
      Just (A.String b) | not (T.null (T.strip b)) -> Just b
      _ -> Nothing

metaCacheEnvForApi :: ApiDeps -> IO (Maybe MetaCacheEnv)
metaCacheEnvForApi deps = case adSend deps of
  Just sendDeps | sdIsRemote sendDeps -> do
    eReg <- adSecurityConfig deps >>= \case
      Left err -> pure (Left err)
      Right sec -> resolveRegistryForSecurity paths sec
    pure $ case eReg of
      Left _ -> Nothing
      Right reg -> case resolveRegistryTarget reg Nothing of
        Right (_, MtSsh sshCfg) -> Just MetaCacheEnv
          { mceRunner      = fromMaybe mkRealRemoteRunner (sdRemoteRunner sendDeps)
          , mceSshCfg      = sshCfg
          , mceCacheRoot   = agentMetaCacheDir paths
          , mceRunTransfer = rsyncTransferIO sshCfg
          }
        _ -> Nothing
  _ -> pure Nothing
  where
    paths = adPaths deps

handleSetupRepoResponse :: Either Text Text -> Response
handleSetupRepoResponse eRes =
  case eRes of
    Left err -> errJson status400 err
    Right msg -> jsonOk (object [ "ok" .= True, "message" .= msg ])

statusFromInt :: Int -> Status
statusFromInt 200 = status200
statusFromInt 400 = status400
statusFromInt 404 = status404
statusFromInt 409 = status409
statusFromInt 413 = status413
statusFromInt 502 = status502
statusFromInt 500 = status500
statusFromInt _   = status500

parseKind :: A.Value -> Maybe Text
parseKind (A.Object o) = case KeyMap.lookup (Key.fromText "kind") o of
  Just (A.String k) -> Just k
  _                 -> Nothing
parseKind _ = Nothing

parseProviderModel :: A.Value -> (Text, Text)
parseProviderModel v = case v of
  A.Object o ->
    let lookupT k = case KeyMap.lookup (Key.fromText k) o of
          Just (A.String t) | not (T.null t) -> Just t
          _                                   -> Nothing
    in ( fromMaybe "ollama" (lookupT "provider")
       , fromMaybe "llama3.2" (lookupT "model") )
  _ -> ("ollama", "llama3.2")

parseAgentField :: A.Value -> Maybe AgentDefId
parseAgentField (A.Object o) =
  case KeyMap.lookup (Key.fromText "agent") o of
    Just (A.String t) | not (T.null t) -> eitherToMaybe (mkAgentDefId t)
    _                                  -> Nothing
  where eitherToMaybe (Right x) = Just x
        eitherToMaybe (Left _)   = Nothing
parseAgentField _ = Nothing

handleTabNew :: ApiDeps -> A.Value -> IO Response
handleTabNew deps v =
  case parseKind v of
    Nothing       -> pure (errJson status400 "missing or invalid 'kind' field")
    Just "shell"  -> pure (errJson status501 "shell/ssh tabs require Phase 4 untrusted execution")
    Just "ssh"    -> pure (errJson status501 "shell/ssh tabs require Phase 4 untrusted execution")
    Just "attach" -> pure (errJson status501 "attach flow goes through /api/adopt")
    Just "provider" -> do
      let paths = srPaths (adSessionRuntime deps)
          (provider, model) = parseProviderModel v
          mAgent = parseAgentField v
          mBranchFrom = parseBranchFrom v
          mBranchLen  = parseBranchConvLen v
          mMachine    = parseMachineField v
      case (mBranchFrom, mBranchLen) of
        (Just _, Nothing) ->
          pure (errJson status400
                 "branch_from requires branch_conv_len (the conversation \
                 \length to inherit from the parent session)")
        (Nothing, _) -> plainProviderSession deps paths provider model mAgent mMachine
        (Just parentSid, Just n) -> do
          parentExists <- doesFileExist (sessionMetaPath paths parentSid)
          if not parentExists
            then pure (errJson status404 "session not found")
            else do
              meta <- newSessionMeta paths provider model "web" mAgent mMachine
              let sid = smId meta
              eFork <- forkSession paths parentSid n meta
              case eFork of
                Left err -> pure (errJson status400 err)
                Right _ -> do
                  res <- insertTabH (adTabsHandle deps) (BoundSession sid) KindProvider Nothing
                  case res of
                    Left e -> do
                      void (try @SomeException (removeDirectoryRecursive (sessionDir paths sid)))
                      pure (errJson status400 e)
                    Right _ -> do
                      triggerBroadcast deps
                      pure (tabInsertResponse res (Just sid) "session:provider")
    Just "harness" -> do
      hid <- newHarnessId
      let label = parseHarnessLabel v
      res <- insertTabH (adTabsHandle deps) (BoundHarness hid) KindHarness label
      triggerBroadcast deps
      pure (tabInsertResponse res Nothing "harness")
    Just "resume" -> case parseResumeSessionId v of
      Nothing -> pure (errJson status400 "missing or invalid 'session_id' field")
      Just sid -> do
        let paths = srPaths (adSessionRuntime deps)
        exists <- doesFileExist (sessionMetaPath paths sid)
        if not exists
          then pure (errJson status404 "session not found")
          else do
            res <- insertTabH (adTabsHandle deps) (BoundSession sid) KindProvider Nothing
            case res of
              Left e -> pure (errJson status400 e)
              Right _ -> do
                triggerBroadcast deps
                pure (tabInsertResponse res (Just sid) "session:provider")

    Just _ -> pure (errJson status400 "unknown 'kind' field")

plainProviderSession
  :: ApiDeps -> SealPaths -> Text -> Text -> Maybe AgentDefId
  -> Maybe MachineName -> IO Response
plainProviderSession deps paths provider model mAgent mMachine = do
  meta <- newSessionMeta paths provider model "web" mAgent mMachine
  let sid = smId meta
  res <- insertTabH (adTabsHandle deps) (BoundSession sid) KindProvider Nothing
  case res of
    Left e   -> pure (errJson status400 e)
    Right _  -> do
      saveSessionMeta paths meta
      triggerBroadcast deps
      pure (tabInsertResponse res (Just sid) "session:provider")

parseBranchFrom :: A.Value -> Maybe SessionId
parseBranchFrom v = case v of
  A.Object o -> case KeyMap.lookup (Key.fromText "branch_from") o of
    Just (A.String t) -> either (const Nothing) Just (mkSessionId (T.strip t))
    _                 -> Nothing
  _ -> Nothing

parseMachineField :: Value -> Maybe MachineName
parseMachineField v =
  case parseMaybe (withObject "body" (.:? "machine")) v
         :: Maybe (Maybe Text) of
    Just (Just raw) | not (T.null (T.strip raw)) -> toName (T.strip raw)
    _                                           -> Nothing
  where
    toName t
      | t == "local" = Just localMachineName
      | otherwise = case mkMachineName t of
          Right nm -> Just nm
          Left _   -> Nothing

resolveMachineFromBody :: ApiDeps -> A.Value -> IO (Either Text (Maybe MachineName))
resolveMachineFromBody deps v = case lookupMachineText v of
  Nothing -> do
    let paths = srPaths (adSessionRuntime deps)
    eReg <- adSecurityConfig deps >>= \case
      Left err -> pure (Left err)
      Right sec -> resolveRegistryForSecurity paths sec
    pure $ Right $ case eReg of
      Right reg | Right (nm, _) <- resolveRegistryTarget reg Nothing -> Just nm
      _ -> Nothing
  Just raw -> do
    let paths = srPaths (adSessionRuntime deps)
    eReg <- adSecurityConfig deps >>= \case
      Left err -> pure (Left err)
      Right sec -> resolveRegistryForSecurity paths sec
    pure $ case eReg of
      Left err -> Left ("could not read machines.toml: " <> err)
      Right reg
        | raw == "local" ->
            if Map.member localMachineName (regMachines reg)
              then Right (Just localMachineName)
              else Left (unknownMachineMsg raw reg)
        | otherwise -> case mkMachineName raw of
            Right nm
              | Map.member nm (regMachines reg) -> Right (Just nm)
            _ -> Left (unknownMachineMsg raw reg)
  where
    unknownMachineMsg raw reg =
      "unknown execution machine \"" <> raw <> "\". Selectable machines: "
        <> T.intercalate ", "
             [ machineNameText nm | nm <- Map.keys (regMachines reg) ]
        <> "."

lookupMachineText :: A.Value -> Maybe Text
lookupMachineText v = case v of
  A.Object o -> case KeyMap.lookup (Key.fromText "machine") o of
    Just (A.String t) | not (T.null (T.strip t)) -> Just (T.strip t)
    _ -> Nothing
  _ -> Nothing

parseBranchConvLen :: A.Value -> Maybe Int
parseBranchConvLen v = case v of
  A.Object o -> case KeyMap.lookup (Key.fromText "branch_conv_len") o of
    Just (A.Number n) ->
      let i = round n :: Int
      in if i >= 0 then Just i else Nothing
    _ -> Nothing
  _ -> Nothing

parseResumeSessionId :: A.Value -> Maybe SessionId
parseResumeSessionId v = case v of
  A.Object o -> case KeyMap.lookup (Key.fromText "session_id") o of
    Just (A.String t) -> either (const Nothing) Just (mkSessionId t)
    _                 -> Nothing
  _ -> Nothing

handleTabRename :: ApiDeps -> Text -> BL.ByteString -> IO Response
handleTabRename deps idxTxt body =
  case parseIndex idxTxt of
    Nothing   -> pure (errJson status400 "invalid tab index")
    Just idx  -> case parseLabelBody body of
      Nothing  -> pure (errJson status400 "missing or invalid 'label' field")
      Just lbl -> do
        r <- renameTabH (adTabsHandle deps) idx lbl
        case r of
          Left _   -> pure (errJson status404 "tab index out of range")
          Right () -> do
            triggerBroadcast deps
            pure (jsonOk (object
              [ "ok" .= True
              , "tab_index" .= tabIndexToInt idx
              , "label" .= lbl
              ]))

parseLabelBody :: BL.ByteString -> Maybe Text
parseLabelBody body =
  case A.decode body :: Maybe A.Value of
    Just (A.Object o) -> case KeyMap.lookup (Key.fromText "label") o of
      Just (A.String t) | not (T.null (T.strip t)) -> Just (T.strip t)
      _ -> Nothing
    _ -> Nothing

handleSessionNew :: ApiDeps -> A.Value -> IO Response
handleSessionNew deps v = case (parseBranchFrom v, parseBranchConvLen v) of
  (Just _, Nothing) ->
    pure (errJson status400
           "branch_from requires branch_conv_len (the conversation \
           \length to inherit from the parent session)")
  (Just parentSid, Just n) -> handleSessionFork deps parentSid n
  (Nothing, _) -> handleBareSessionNew deps v

handleSessionFork :: ApiDeps -> SessionId -> Int -> IO Response
handleSessionFork deps parentSid n = do
  let paths = srPaths (adSessionRuntime deps)
  mParent <- readSessionMeta paths parentSid
  case mParent of
    Nothing -> pure (errJson status404 "session not found")
    Just parent -> do
      fresh <- newSessionMeta paths (smProvider parent) (smModel parent) "web" (smAgent parent) (smMachine parent)
      let child = fresh
            { smAgentName = smAgentName parent
            , smSystemOverride = smSystemOverride parent
            , smSealFrontMatter = smSealFrontMatter parent
            , smAgentChosen = smAgentChosen parent
            , smModelChosen = smModelChosen parent
            }
      r <- forkSession paths parentSid n child
      case r of
        Left err -> pure (errJson status500 err)
        Right forked -> do
          triggerBroadcast deps
          pure (jsonOk (object [ "session_id" .= sessionIdText (smId forked) ]))

handleBareSessionNew :: ApiDeps -> A.Value -> IO Response
handleBareSessionNew deps v = do
  eMachine <- resolveMachineFromBody deps v
  case eMachine of
    Left err -> pure (errJson status400 err)
    Right mMachine -> do
      let paths = srPaths (adSessionRuntime deps)
          cfgPath = srConfigPath (adSessionRuntime deps)
      eCfg <- loadRuntimeConfig cfgPath
      let cfg = fromRight defaultRuntimeConfig eCfg
      (mDefAgent, mDefProv, mDefModel) <- resolveDefaultAgent (adAgentDefs deps) cfg
      let (cfgProv, cfgModel) = defaultSessionSelection cfg
          provider = fromMaybe (fromMaybe cfgProv mDefProv) (lookupBodyStr "provider")
          model    = fromMaybe (fromMaybe cfgModel mDefModel) (lookupBodyStr "model")
          mAgent = case lookupBodyStr "agent" of
            Just t  -> eitherToMaybe (mkAgentDefId t)
            Nothing -> mDefAgent
          channel = if lookupBodyBool "headless" then "bg" else fromMaybe "web" (lookupBodyStr "channel")
      fresh <- newSessionMeta paths provider model channel mAgent mMachine
      let meta = fresh
            { smAgentChosen = isJust (lookupBodyStr "agent")
            , smModelChosen = isJust (lookupBodyStr "provider") || isJust (lookupBodyStr "model")
            }
      saveSessionMeta paths meta
      triggerBroadcast deps
      pure (jsonOk (object [ "session_id" .= sessionIdText (smId meta) ]))
  where
    objOf (A.Object o) = Just o
    objOf _            = Nothing
    lookupBodyStr k = case objOf v >>= KeyMap.lookup (Key.fromText k) of
      Just (A.String t) | not (T.null t) -> Just t
      _                                 -> Nothing
    lookupBodyBool k = case objOf v >>= KeyMap.lookup (Key.fromText k) of
      Just (A.Bool b) -> b
      _               -> False
    eitherToMaybe (Right x) = Just x
    eitherToMaybe (Left _)  = Nothing

handleSessionRebindNew :: ApiDeps -> Text -> A.Value -> IO Response
handleSessionRebindNew deps sidTxt body =
  case mkSessionId sidTxt of
    Left e  -> pure (errJson status400 ("invalid session id: " <> e))
    Right oldSid -> do
      eMachine <- resolveMachineFromBody deps body
      case eMachine of
        Left err -> pure (errJson status400 err)
        Right mMachine -> do
          let paths = srPaths (adSessionRuntime deps)
              mp = sessionMetaPath paths oldSid
          exists <- doesFileExist mp
          if not exists
            then pure (errJson status404 "session not found")
            else do
              mOldMeta <- decodeFileStrict mp :: IO (Maybe SessionMeta)
              case mOldMeta of
                Nothing -> pure (errJson status404 "session not found")
                Just oldMeta -> do
                  eCfg <- loadRuntimeConfig (srConfigPath (adSessionRuntime deps))
                  let cfg = fromRight defaultRuntimeConfig eCfg
                  (mDefAgent, _, _) <- resolveDefaultAgent (adAgentDefs deps) cfg
                  let provider = fromMaybe (smProvider oldMeta) (bodyStr "provider" body)
                      model    = fromMaybe (smModel oldMeta) (bodyStr "model" body)
                      channel  = fromMaybe "web" (bodyStr "channel" body)
                  meta <- newSession paths provider model channel mDefAgent mMachine
                  let newSid = smId meta
                      newSidTxt = sessionIdText newSid
                  snap <- snapshotTabs (adTabsHandle deps)
                  case [ t | t <- tlTabs snap, tRef t == BoundSession oldSid ] of
                    []       -> do
                      triggerBroadcast deps
                      pure (jsonOk (rebindNewResponse
                        newSidTxt Nothing False Nothing provider model))
                    (tab : _) -> do
                      let idx = tabIndexToInt (tIndex tab)
                      r <- rebindTabH (adTabsHandle deps) (tIndex tab) (BoundSession newSid)
                      triggerBroadcast deps
                      pure (jsonOk $ case r of
                        Left e   -> rebindNewResponse newSidTxt (Just idx) False (Just e) provider model
                        Right () -> rebindNewResponse newSidTxt (Just idx) True Nothing provider model)

rebindNewResponse :: Text -> Maybe Int -> Bool -> Maybe Text -> Text -> Text -> A.Value
rebindNewResponse newSid mTabIndex rebound mRebindError provider model = object
  [ "session_id"   .= newSid
  , "tab_index"    .= mTabIndex
  , "rebound"      .= rebound
  , "rebind_error" .= mRebindError
  , "provider"     .= provider
  , "model"        .= model
  ]

bodyStr :: Text -> A.Value -> Maybe Text
bodyStr k (A.Object o) = case KeyMap.lookup (Key.fromText k) o of
  Just (A.String t) | not (T.null t) -> Just t
  _                                 -> Nothing
bodyStr _ _ = Nothing

handleCommands :: ApiDeps -> IO Response
handleCommands deps = case adSend deps of
  Nothing -> pure (jsonLBS status200 (A.encode ([] :: [A.Value])))
  Just sd -> pure (jsonLBS status200 (A.encode (map commandJson (registrySpecs (sdRegistry sd)))))
  where
    commandJson spec = case csName spec of
      CommandName n -> object
        [ "name" .= n
        , "synopsis" .= csSynopsis spec
        ]

{-# NOINLINE machinesWriteLock #-}
machinesWriteLock :: MVar ()
machinesWriteLock = unsafePerformIO (newMVar ())

handleMachines :: ApiDeps -> IO Response
handleMachines deps = do
  eReg <- adSecurityConfig deps >>= \case
    Left err -> pure (Left err)
    Right sec -> resolveRegistryForSecurity (srPaths (adSessionRuntime deps)) sec
  case eReg of
    Left _ -> pure (jsonNoStore status200 (A.encode emptyPayload))
    Right reg -> pure (jsonNoStore status200 (A.encode (payload reg)))
  where
    emptyPayload = object
      [ "machines" .= ([] :: [Value])
      , "default"  .= (Nothing :: Maybe Text) ]

    payload reg =
      let selectableEntries = map (machineEntryJson reg) (Map.toList (regMachines reg))
          rejectedEntries = map (machineRejectedEntryJson reg) (Map.toList (regRejected reg))
          entries = selectableEntries <> rejectedEntries
      in object
        [ "machines" .= entries
        , "default"  .= fmap machineNameText (regDefault reg) ]

machineEntryJson :: MachineRegistry -> (MachineName, MachineTarget) -> Value
machineEntryJson reg (nm, tgt) =
  case tgt of
    MtLocal -> object
      [ "name" .= machineNameText nm
      , "host" .= (Nothing :: Maybe Text)
      , "user" .= (Nothing :: Maybe Text)
      , "port" .= (Nothing :: Maybe Int)
      , "workspace" .= (Nothing :: Maybe Text)
      , "is_default" .= (regDefault reg == Just nm)
      , "is_local" .= True
      , "selectable" .= True
      , "reason" .= (Nothing :: Maybe Text)
      , "summary" .= ("this machine" :: Text)
      ]
    MtSsh sc -> object
      [ "name" .= machineNameText nm
      , "host" .= sshHostText sc
      , "user" .= sshUserText sc
      , "port" .= scPort sc
      , "workspace" .= sshWorkspaceText sc
      , "is_default" .= (regDefault reg == Just nm)
      , "is_local" .= False
      , "selectable" .= True
      , "reason" .= (Nothing :: Maybe Text)
      , "summary" .= (sshHostText sc <> " \183 " <> sshUserText sc)
      ]

machineRejectedEntryJson :: MachineRegistry -> (MachineName, RejectReason) -> Value
machineRejectedEntryJson reg (nm, reason) =
  object
    [ "name" .= machineNameText nm
    , "host" .= (Nothing :: Maybe Text)
    , "user" .= (Nothing :: Maybe Text)
    , "port" .= (Nothing :: Maybe Int)
    , "workspace" .= (Nothing :: Maybe Text)
    , "is_default" .= (regDefault reg == Just nm)
    , "is_local" .= (nm == localMachineName)
    , "selectable" .= False
    , "reason" .= strippedReason nm reason
    , "summary" .= (Nothing :: Maybe Text)
    ]

strippedReason :: MachineName -> RejectReason -> Text
strippedReason nm r =
  let full = renderMachineConfigError nm r
      marker = "is unusable: "
  in case T.breakOn marker full of
       (_, rest) | not (T.null rest) -> T.strip (T.drop (T.length marker) rest)
       _                             -> full

sshHostText :: SshConfig -> Text
sshHostText sc = getSshHost (scHost sc)

sshUserText :: SshConfig -> Text
sshUserText sc = getSshUser (scUser sc)

sshWorkspaceText :: SshConfig -> Text
sshWorkspaceText sc = getRemotePath (scWorkspace sc)

data MachineAuthIntent
  = AuthAbsent
  | AuthKey
  | AuthNone
  | AuthGenerate (Maybe Text)
  | AuthPassword
  | AuthUnknown !Text
  deriving stock (Eq, Show)

parseMachineAuthIntent :: A.Value -> MachineAuthIntent
parseMachineAuthIntent v =
  case parseMaybe (withObject "machine" (.:? "auth")) v of
    Just (Just raw) -> case raw of
      "key"      -> AuthKey
      "none"     -> AuthNone
      "generate" -> AuthGenerate (pending >>= nonEmpty)
      "password" -> AuthPassword
      other      -> AuthUnknown other
    _ -> AuthAbsent
  where
    pending :: Maybe Text
    pending = flattenMaybe (parseMaybe (withObject "machine" (.:? "pending_key")) v)
    nonEmpty t
      | T.null (T.strip t) = Nothing
      | otherwise          = Just (T.strip t)

intentAuth :: MachineAuthIntent -> Maybe Text
intentAuth = \case
  AuthPassword -> Just "password"
  _            -> Nothing

vaultClosedText :: Text
vaultClosedText =
  "the vault is not open, so Seal cannot store a passphrase. Unlock the "
    <> "vault and try again."

vaultHandleUsable :: VaultHandle -> IO Bool
vaultHandleUsable vh = do
  result <- try (vhList vh) :: IO (Either SomeException (Either VaultError [Text]))
  pure $ case result of
    Right (Right _) -> True
    _               -> False

handleMachineKeyCreate :: ApiDeps -> Text -> IO Response
handleMachineKeyCreate deps name =
  case mkMachineName name of
    Left why -> pure (errJson status400 why)
    Right mn -> withMVar machineKeysLock $ \_ -> do
      let paths = srPaths (adSessionRuntime deps)
      mh <- readIORef (vrHandleRef (adVault deps))
      case mh of
        Nothing -> pure (errJson status400 vaultClosedText)
        Just vh -> do
          usable <- vaultHandleUsable vh
          if not usable
            then pure (errJson status400 vaultClosedText)
            else do
              recoverPendingMachineKeyPromotions paths (Just vh)
              sweepPendingMachineKeys paths (Just vh)
              token <- generateToken 16
              let pendingKey = pendingMachineKeyPath paths token
              createDirectoryIfMissing True (pendingMachineKeyDir paths)
              eGen <- generateMachineKey vh (pendingPassphraseVaultKey token) pendingKey
                        (machineNameText mn)
              case eGen of
                Left why -> pure (errJson status500 ("could not generate a key: " <> why))
                Right pub -> pure (jsonCreated (object
                  [ "pending_key" .= token
                  , "public_key" .= T.strip pub
                  ]))

handleMachineKeyDiscard :: ApiDeps -> Text -> Text -> IO Response
handleMachineKeyDiscard deps name token =
  case mkMachineName name of
    Left why -> pure (errJson status400 why)
    Right _ | not (isValidPendingToken token) ->
      pure (errJson status400 "that pending key token is not valid")
    Right _ -> withMVar machineKeysLock $ \_ -> do
      let paths = srPaths (adSessionRuntime deps)
          pendingKey = pendingMachineKeyPath paths token
      mh <- readIORef (vrHandleRef (adVault deps))
      case mh of
        Nothing -> pure (errJson status400 vaultClosedText)
        Just vh -> do
          usable <- vaultHandleUsable vh
          if not usable
            then pure (errJson status400 vaultClosedText)
            else do
              ignoringDoesNotExist (removeFile pendingKey)
              ignoringDoesNotExist (removeFile (pendingKey <> ".pub"))
              _ <- vhDelete vh (pendingPassphraseVaultKey token)
              pure noContent

handleMachineKeyClassify :: ApiDeps -> BL.ByteString -> IO Response
handleMachineKeyClassify deps body =
  case A.decode body :: Maybe A.Value of
    Nothing -> pure (errJson status400 "invalid JSON body")
    Just v ->
      case parseMaybe (withObject "classify" (.:? "key")) v :: Maybe (Maybe Text) of
        Just (Just raw) | not (T.null (T.strip raw)) -> do
          let paths = srPaths (adSessionRuntime deps)
              path = T.unpack (T.strip raw)
          allowed <- classifyPathAllowed paths path
          if not allowed
            then pure (errJson status400
              "the key path must not be inside the Seal home directory")
            else do
              alg <- keyFileAlgorithmFromFile path
              pure (jsonOk (object ["key_algorithm" .= alg]))
        _ -> pure (errJson status400 "key is required")

classifyPathAllowed :: SealPaths -> FilePath -> IO Bool
classifyPathAllowed paths path = do
  eCanon <- try (canonicalizePath path) :: IO (Either IOException FilePath)
  eHome <- try (canonicalizePath (spHome paths)) :: IO (Either IOException FilePath)
  pure $ case (eCanon, eHome) of
    (Right canon, Right home) -> not (isUnder home canon)
    _                         -> True


handleMachineGet :: ApiDeps -> Text -> IO Response
handleMachineGet deps name
  | name == "local" = do
      let paths = srPaths (adSessionRuntime deps)
      eReg <- adSecurityConfig deps >>= \case
        Left err -> pure (Left err)
        Right sec -> resolveRegistryForSecurity paths sec
      let isDef = case eReg of
            Right reg -> regDefault reg == Just localMachineName
            Left _ -> False
      pure (jsonOk (localDetailJson isDef))
  | otherwise = do
      let paths = srPaths (adSessionRuntime deps)
      eCfg <- loadMachinesConfig paths
      case eCfg of
        Left _ -> pure (errJson status404 "machine not found")
        Right cfg ->
          case Map.lookup name (mcMachines cfg) of
            Nothing -> pure (errJson status404 "machine not found")
            Just mfc -> do
              eReg <- adSecurityConfig deps >>= \case
                Left err -> pure (Left err)
                Right sec -> resolveRegistryForSecurity paths sec
              let isDef = case eReg of
                    Right reg -> case mkMachineName name of
                      Right mn -> regDefault reg == Just mn
                      Left _ -> False
                    Left _ -> False
              pub <- machineKeyPublic (mfcKey mfc)
              alg <- machineKeyAlgorithm (mfcKey mfc)
              let sealOwned = maybe False (isUnder (machineKeysDir paths)) (mfcKey mfc)
              pure (jsonOk (machineDetailJson name mfc isDef False pub alg sealOwned))

localDetailJson :: Bool -> Value
localDetailJson isDef = object
  [ "name" .= ("local" :: Text)
  , "host" .= ("this machine" :: Text)
  , "user" .= ("" :: Text)
  , "port" .= (0 :: Int)
  , "workspace" .= ("" :: Text)
  , "is_default" .= isDef
  , "is_local" .= True
  , "key_algorithm" .= (Nothing :: Maybe Text)
  , "auth" .= (Nothing :: Maybe Text)
  , "password_set" .= False
  , "key_seal_owned" .= False
  ]

machineDetailJson :: Text -> MachineFileConfig -> Bool -> Bool -> Maybe Text -> Maybe Text -> Bool -> Value
machineDetailJson name mfc isDef isLocal mPub mKeyAlg sealOwned = object
  [ "name" .= name
  , "host" .= fromMaybe "" (mfcHost mfc)
  , "user" .= fromMaybe "" (mfcUser mfc)
  , "port" .= fromMaybe 22 (mfcPort mfc)
  , "workspace" .= fromMaybe "" (mfcWorkspace mfc)
  , "is_default" .= isDef
  , "is_local" .= isLocal
  , "key" .= mfcKey mfc
  , "key_public" .= mPub
  , "key_algorithm" .= mKeyAlg
  , "auth" .= mfcAuth mfc
  , "password_set" .= (mfcAuth mfc == Just "password")
  , "key_seal_owned" .= sealOwned
  , "os" .= mfcOs mfc
  ]

validateMachineInput
  :: Text
  -> Text
  -> Text
  -> Maybe Int
  -> Text
  -> Maybe FilePath
  -> Either Text MachineFileConfig
validateMachineInput name host user mPort workspace mKey = do
  _ <- case mkMachineName name of
    Left e -> Left e
    Right mn -> Right mn
  if name == "default"
    then Left "machine name \"default\" is reserved"
    else do
      let trimmedHost = T.strip host
      if T.null trimmedHost
        then Left "host is required"
        else if isLoopbackHost trimmedHost
          then Left ("host \"" <> trimmedHost <> "\" is this machine")
          else do
            let trimmedUser = T.strip user
            if T.null trimmedUser
              then Left "user is required"
              else do
                let trimmedWs = T.strip workspace
                if T.null trimmedWs
                  then Left "workspace is required"
                  else do
                    let port = fromMaybe 22 mPort
                    if port < 1 || port > 65535
                      then Left "port must be between 1 and 65535"
                      else Right MachineFileConfig
                        { mfcHost = Just trimmedHost
                        , mfcUser = Just trimmedUser
                        , mfcPort = Just port
                        , mfcIdentity = Nothing
                        , mfcKey = mKey
                        , mfcAuth = Nothing
                        , mfcOs = Nothing
                        , mfcWorkspace = Just trimmedWs
                        }

validateNewMachine
  :: MachinesConfig
  -> Text
  -> Text
  -> Text
  -> Maybe Int
  -> Text
  -> Maybe FilePath
  -> Either (Status, Text) MachineFileConfig
validateNewMachine cfg name host user mPort workspace mKey =
  case validateMachineInput name host user mPort workspace mKey of
    Left e -> Left (status400, e)
    Right mfc ->
      if Map.member name (mcMachines cfg)
        then Left (status409, "machine already exists: " <> name)
        else Right mfc

handleMachineCreate :: ApiDeps -> BL.ByteString -> IO Response
handleMachineCreate deps body =
  case A.decode body :: Maybe A.Value of
    Nothing -> pure (errJson status400 "invalid JSON body")
    Just v -> do
      let mName = parseMaybe (withObject "machine" (.: "name")) v
          mHost = parseMaybe (withObject "machine" (.: "host")) v
          mUser = parseMaybe (withObject "machine" (.: "user")) v
          mPort = flattenMaybe $ parseMaybe (withObject "machine" (.:? "port")) v
          mWorkspace = parseMaybe (withObject "machine" (.: "workspace")) v
          mKey = flattenMaybe $ parseMaybe (withObject "machine" (.:? "key")) v
          mKeyPassphrase = flattenMaybe $ parseMaybe (withObject "machine" (.:? "key_passphrase")) v
          mKeyPassphraseSecret = flattenMaybe $ parseMaybe (withObject "machine" (.:? "key_passphrase_secret")) v
          mPassword = flattenMaybe $ parseMaybe (withObject "machine" (.:? "password")) v
          mAuth = parseMachineAuthIntent v
          mKeyForValidation = case mAuth of
            AuthNone        -> Nothing
            AuthGenerate _  -> Nothing
            AuthPassword    -> Nothing
            AuthUnknown _   -> Nothing
            AuthKey         -> case mKey of
              Just raw | isBlankKey raw -> Nothing
              _                         -> mKey
            AuthAbsent      -> mKey
      case (mName, mHost, mUser, mWorkspace) of
        (Nothing, _, _, _) -> pure (errJson status400 "name is required")
        (_, Nothing, _, _) -> pure (errJson status400 "host is required")
        (_, _, Nothing, _) -> pure (errJson status400 "user is required")
        (_, _, _, Nothing) -> pure (errJson status400 "workspace is required")
        (Just name, Just host, Just user, Just workspace) ->
          withMVar machinesWriteLock $ \_ -> withMVar machineKeysLock $ \_ -> do
            let paths = srPaths (adSessionRuntime deps)
            eCfg0 <- loadMachinesConfig paths
            case eCfg0 of
              Left e -> pure (errJson status500 e)
              Right cfg0 -> case validateNewMachine cfg0 name host user mPort workspace mKeyForValidation of
                Left (st, msg) -> pure (errJson st msg)
                Right mfc0 -> case mkMachineName name of
                  Left why -> pure (errJson status400 why)
                  Right mn -> do
                    mh <- readIORef (vrHandleRef (adVault deps))
                    recoverPendingMachineKeyPromotions paths mh
                    sweepPendingMachineKeys paths mh
                    let mPendingToken = case mAuth of
                          AuthGenerate t -> t
                          _              -> Nothing
                    eKey <- case mAuth of
                      AuthUnknown raw -> pure (Left (KeyRefused
                        ("unknown authentication method: " <> raw)))
                      AuthNone -> pure (Right Nothing)
                      AuthGenerate (Just token)
                        | not (isValidPendingToken token) ->
                            pure (Left (KeyRefused
                              "that pending key token is not valid; press Create key again"))
                        | otherwise -> pure (Right (Just (generatedKeyPath paths mn)))
                      AuthGenerate Nothing ->
                        resolveMachineKeyOnSave deps paths mn (Just "") mKeyPassphrase mKeyPassphraseSecret
                      AuthPassword -> pure (Right Nothing)
                      AuthKey -> case mKey of
                        Nothing -> pure (Right Nothing)
                        Just raw
                          | isBlankKey raw -> pure (Right Nothing)
                          | otherwise -> resolveMachineKeyOnSave deps paths mn (Just raw) mKeyPassphrase mKeyPassphraseSecret
                      AuthAbsent ->
                        resolveMachineKeyOnSave deps paths mn mKey mKeyPassphrase mKeyPassphraseSecret
                    case eKey of
                      Left kr -> keyRefusalResponse kr
                      Right mKeyStored -> do
                        ePass <- case mAuth of
                          AuthPassword -> case mPassword of
                            Just pass | not (T.null pass) -> storePassword deps mn pass
                            _ -> pure (Left (KeyRefused "Enter a password."))
                          _ -> pure (Right ())
                        case ePass of
                          Left kr -> keyRefusalResponse kr
                          Right () -> do
                            localAllowed <- allowsLocalhost deps
                            let makeFirstDefault =
                                  not localAllowed
                                    && isNothing (mcDefault cfg0)
                                    && Map.null (mcMachines cfg0)
                                mfc = mfc0 { mfcKey = mKeyStored
                                           , mfcAuth = intentAuth mAuth }
                                cfg1 = cfg0
                                  { mcMachines = Map.insert name mfc (mcMachines cfg0)
                                  , mcDefault = if makeFirstDefault
                                                  then Just name
                                                  else mcDefault cfg0
                                  }
                            eRes <- commitMachineConfig deps paths mn mPendingToken cfg1
                            case eRes of
                              Left e -> pure (errJson status400 e)
                              Right () -> do
                                eReg <- adSecurityConfig deps >>= \case
                                  Left err -> pure (Left err)
                                  Right sec -> resolveRegistryForSecurity paths sec
                                let isDef = case eReg of
                                      Right reg -> regDefault reg == Just mn
                                      Left _ -> False
                                pub <- machineKeyPublic mKeyStored
                                alg <- machineKeyAlgorithm mKeyStored
                                let sealOwned = maybe False (isUnder (machineKeysDir paths)) mKeyStored
                                broadcastMachinesChanged (adBroker deps)
                                pure (jsonCreated (machineDetailJson name mfc isDef False pub alg sealOwned))

handleMachineUpdate :: ApiDeps -> Text -> BL.ByteString -> IO Response
handleMachineUpdate deps name body
  | name == "local" = pure (errJson status400 "the \"local\" machine is implicit and cannot be modified")
  | otherwise = case mkMachineName name of
      Left why -> pure (errJson status400 why)
      Right mn ->
        withMVar machinesWriteLock $ \_ -> withMVar machineKeysLock $ \_ -> do
          let paths = srPaths (adSessionRuntime deps)
          eCfg0 <- loadMachinesConfig paths
          case eCfg0 of
            Left e -> pure (errJson status500 e)
            Right cfg0 ->
              case Map.lookup name (mcMachines cfg0) of
                Nothing -> pure (errJson status404 "machine not found")
                Just existing -> case A.decode body :: Maybe A.Value of
                  Nothing -> pure (errJson status400 "invalid JSON body")
                  Just v -> do
                    let mHost = flattenMaybe $ parseMaybe (withObject "machine" (.:? "host")) v
                        mUser = flattenMaybe $ parseMaybe (withObject "machine" (.:? "user")) v
                        mPort = flattenMaybe $ parseMaybe (withObject "machine" (.:? "port")) v
                        mWorkspace = flattenMaybe $ parseMaybe (withObject "machine" (.:? "workspace")) v
                        mKey = flattenMaybe $ parseMaybe (withObject "machine" (.:? "key")) v
                        mKeyPassphrase = flattenMaybe $ parseMaybe (withObject "machine" (.:? "key_passphrase")) v
                        mKeyPassphraseSecret = flattenMaybe $ parseMaybe (withObject "machine" (.:? "key_passphrase_secret")) v
                        mPassword = flattenMaybe $ parseMaybe (withObject "machine" (.:? "password")) v
                        mAuth = parseMachineAuthIntent v
                        mPendingToken = case mAuth of
                          AuthGenerate t -> t
                          _              -> Nothing
                        reResolveStored = case mfcKey existing of
                          Nothing -> pure (Right Nothing)
                          Just k -> resolveMachineKeyOnSave deps paths mn (Just k) mKeyPassphrase mKeyPassphraseSecret
                        reResolveAbsent = case (mKey, mKeyPassphrase, mKeyPassphraseSecret) of
                          (Nothing, Nothing, Nothing) -> pure (Right (mfcKey existing))
                          (Nothing, _, _)  -> reResolveStored
                          (Just k, _, _)   -> resolveMachineKeyOnSave deps paths mn (Just k) mKeyPassphrase mKeyPassphraseSecret
                    case validatePatch mHost mUser mPort mWorkspace of
                      Left e -> pure (errJson status400 e)
                      Right () -> do
                        mh <- readIORef (vrHandleRef (adVault deps))
                        recoverPendingMachineKeyPromotions paths mh
                        sweepPendingMachineKeys paths mh
                        eKey <- case mAuth of
                          AuthUnknown raw -> pure (Left (KeyRefused
                            ("unknown authentication method: " <> raw)))
                          AuthNone -> pure (Right Nothing)
                          AuthPassword -> pure (Right (mfcKey existing))
                          AuthGenerate (Just token)
                            | not (isValidPendingToken token) ->
                                pure (Left (KeyRefused
                                  "that pending key token is not valid; press Create key again"))
                            | otherwise -> pure (Right (Just (generatedKeyPath paths mn)))
                          AuthGenerate Nothing -> pure (Left (KeyRefused
                            "there is no pending key to save; press Create key first"))
                          AuthKey -> case mKey of
                            Just raw | not (isBlankKey raw) ->
                              resolveMachineKeyOnSave deps paths mn (Just raw) mKeyPassphrase mKeyPassphraseSecret
                            Just raw
                              | isNothing mKeyPassphrase && isNothing mKeyPassphraseSecret ->
                                  pure (Right (mfcKey existing))
                              | otherwise -> resolveMachineKeyOnSave deps paths mn (Just raw) mKeyPassphrase mKeyPassphraseSecret
                            Nothing -> reResolveStored
                          AuthAbsent -> reResolveAbsent
                        case eKey of
                          Left kr -> keyRefusalResponse kr
                          Right mKeyStored -> do
                            ePass <- case mAuth of
                              AuthPassword -> case mPassword of
                                Just pass | not (T.null pass) -> storePassword deps mn pass
                                _ | mfcAuth existing == Just "password" -> pure (Right ())
                                  | otherwise -> pure (Left (KeyRefused "Enter a password."))
                              _ -> pure (Right ())
                            case ePass of
                              Left kr -> keyRefusalResponse kr
                              Right () -> do
                                let merged = MachineFileConfig
                                      { mfcHost = mHost <|> mfcHost existing
                                      , mfcUser = mUser <|> mfcUser existing
                                      , mfcPort = mPort <|> mfcPort existing
                                      , mfcIdentity = mfcIdentity existing
                                      , mfcKey = mKeyStored
                                      , mfcAuth = intentAuth mAuth
                                      -- The OS is an observation, not a setting:
                                      -- an ordinary edit must never clear it.
                                      , mfcOs = mfcOs existing
                                      , mfcWorkspace = mWorkspace <|> mfcWorkspace existing
                                      }
                                    cfg1 = cfg0 { mcMachines = Map.insert name merged (mcMachines cfg0) }
                                eRes <- commitMachineConfig deps paths mn mPendingToken cfg1
                                case eRes of
                                  Left e -> pure (errJson status400 e)
                                  Right () -> do
                                    when (mAuth == AuthNone) (clearMachineSecrets deps paths mn existing)
                                    when (mfcAuth existing == Just "password" && mAuth /= AuthPassword)
                                      (deleteMachinePassword deps mn)
                                    eReg <- adSecurityConfig deps >>= \case
                                      Left err -> pure (Left err)
                                      Right sec -> resolveRegistryForSecurity paths sec
                                    let isDef = case eReg of
                                          Right reg -> regDefault reg == Just mn
                                          Left _ -> False
                                    pub <- machineKeyPublic mKeyStored
                                    alg <- machineKeyAlgorithm mKeyStored
                                    let sealOwned = maybe False (isUnder (machineKeysDir paths)) mKeyStored
                                    broadcastMachinesChanged (adBroker deps)
                                    pure (jsonOk (machineDetailJson name merged isDef False pub alg sealOwned))

commitMachineConfig
  :: ApiDeps -> SealPaths -> MachineName -> Maybe Text -> MachinesConfig
  -> IO (Either Text ())
commitMachineConfig deps paths mn mPendingToken cfg = case mPendingToken of
  Nothing -> saveMachinesConfig paths cfg
  Just token -> do
    mh <- readIORef (vrHandleRef (adVault deps))
    case mh of
      Nothing -> pure (Left vaultClosedText)
      Just vh -> commitMachineAuth paths vh mn token cfg

storePassword :: ApiDeps -> MachineName -> Text -> IO (Either KeyRefusal ())
storePassword deps mn pass = do
  mh <- readIORef (vrHandleRef (adVault deps))
  case mh of
    Nothing -> pure (Left (KeyRefused vaultClosedText))
    Just vh -> do
      ePut <- vhPut vh (machinePasswordVaultKey mn) (TE.encodeUtf8 pass)
      pure $ case ePut of
        Left _   -> Left (KeyRefused vaultClosedText)
        Right () -> Right ()

-- | Forget a machine's password. Best effort: a failure must not fail the save.
deleteMachinePassword :: ApiDeps -> MachineName -> IO ()
deleteMachinePassword deps mn = do
  mh <- readIORef (vrHandleRef (adVault deps))
  forM_ mh $ \vh -> do
    _ <- vhDelete vh (machinePasswordVaultKey mn)
    pure ()

clearMachineSecrets :: ApiDeps -> SealPaths -> MachineName -> MachineFileConfig -> IO ()
clearMachineSecrets deps paths mn existing = do
  case mfcKey existing of
    Just keyfile | isUnder (machineKeysDir paths) keyfile -> do
      ignoringDoesNotExist (removeFile keyfile)
      ignoringDoesNotExist (removeFile (keyfile <> ".pub"))
    _ -> pure ()
  mh <- readIORef (vrHandleRef (adVault deps))
  forM_ mh $ \vh -> do
    _ <- vhDelete vh (machinePassphraseVaultKey mn)
    _ <- vhDelete vh (machinePasswordVaultKey mn)
    pure ()

validatePatch :: Maybe Text -> Maybe Text -> Maybe Int -> Maybe Text -> Either Text ()
validatePatch mHost mUser mPort mWorkspace =
  case mHost of
    Just h | T.null (T.strip h) -> Left "host must not be empty"
    Just h | isLoopbackHost h -> Left ("host \"" <> h <> "\" is this machine")
    _ -> case mUser of
      Just u | T.null (T.strip u) -> Left "user must not be empty"
      _ -> case mWorkspace of
        Just w | T.null (T.strip w) -> Left "workspace must not be empty"
        _ -> case mPort of
          Just p | p < 1 || p > 65535 -> Left "port must be between 1 and 65535"
          _ -> Right ()

handleMachineDelete :: ApiDeps -> Text -> IO Response
handleMachineDelete deps name
  | name == "local" = pure (errJson status400 "the \"local\" machine is implicit and cannot be modified")
  | otherwise =
      withMVar machinesWriteLock $ \_ -> withMVar machineKeysLock $ \_ -> do
        let paths = srPaths (adSessionRuntime deps)
        eCfg0 <- loadMachinesConfig paths
        case eCfg0 of
          Left e -> pure (errJson status500 e)
          Right cfg0 -> do
            let cfg1 = cfg0 { mcMachines = Map.delete name (mcMachines cfg0) }
                cfg2 = if mcDefault cfg0 == Just name
                         then cfg1 { mcDefault = Nothing }
                         else cfg1
            case Map.lookup name (mcMachines cfg0) >>= mfcKey of
              Just keyfile
                | isUnder (machineKeysDir paths) keyfile -> do
                    ignoringDoesNotExist (removeFile keyfile)
                    ignoringDoesNotExist (removeFile (keyfile <> ".pub"))
              _ -> pure ()
            eRes <- saveMachinesConfig paths cfg2
            case eRes of
              Left e -> pure (errJson status500 e)
              Right () -> do
                mh <- readIORef (vrHandleRef (adVault deps))
                forM_ mh $ \vh -> case mkMachineName name of
                  Left _ -> pure ()
                  Right mn -> do
                    _ <- vhDelete vh (machinePassphraseVaultKey mn)
                    _ <- vhDelete vh (machinePasswordVaultKey mn)
                    pure ()
                broadcastMachinesChanged (adBroker deps)
                pure noContent

handleMachineTest :: ApiDeps -> Text -> BL.ByteString -> IO Response
handleMachineTest deps name body
  | name == "local" =
      pure (errJson status400 "the \"local\" machine is implicit; it runs here, so there is nothing to test")
  | otherwise =
      case A.decode body :: Maybe A.Value of
        Nothing -> pure (errJson status400 "invalid JSON body")
        Just v -> do
          let paths = srPaths (adSessionRuntime deps)
              mKeyPass = flattenMaybe (parseMaybe (withObject "test" (.:? "key_passphrase")) v)
              mKeyPassSecret = flattenMaybe (parseMaybe (withObject "test" (.:? "key_passphrase_secret")) v)
              mHost = flattenMaybe (parseMaybe (withObject "test" (.:? "host")) v)
              mUser = flattenMaybe (parseMaybe (withObject "test" (.:? "user")) v)
              mPort = flattenMaybe (parseMaybe (withObject "test" (.:? "port")) v)
              mWs   = flattenMaybe (parseMaybe (withObject "test" (.:? "workspace")) v)
              mKey  = flattenMaybe (parseMaybe (withObject "test" (.:? "key")) v)
              mPassword = flattenMaybe (parseMaybe (withObject "test" (.:? "password")) v)
              mConfirmHostKey = flattenMaybe (parseMaybe (withObject "test" (.:? "confirm_host_key")) v)
              mAuth = parseMachineAuthIntent v
          eCfg <- loadMachinesConfig paths
          case eCfg of
            Left e -> pure (errJson status500 e)
            Right cfg -> case mkMachineName name of
              Left why -> pure (errJson status400 why)
              Right mn -> do
                let mStored = Map.lookup name (mcMachines cfg)
                case (mHost, mStored) of
                  (Nothing, Nothing) -> pure (errJson status404 "machine not found")
                  _ -> do
                    let base = fromMaybe emptyMachineFile mStored
                        mfc = base { mfcHost = mHost <|> mfcHost base
                                   , mfcUser = mUser <|> mfcUser base
                                   , mfcPort = mPort <|> mfcPort base
                                   , mfcWorkspace = mWs <|> mfcWorkspace base
                                   , mfcKey = fmap T.unpack mKey <|> mfcKey base
                                   , mfcAuth = intentAuth mAuth
                                   }
                        unsaved = isNothing mStored
                        resolveStored = do
                          eKeyPath <- case mfcKey mfc of
                            Nothing  -> pure (Right Nothing)
                            Just ""  -> if unsaved
                                          then pure (Right Nothing)
                                          else resolveMachineKeyOnSave deps paths mn (Just "") mKeyPass mKeyPassSecret
                            Just raw -> resolveMachineKeyOnSave deps paths mn (Just raw) mKeyPass mKeyPassSecret
                          pure $ fmap (\mKeyPath -> (keyFromPath mKeyPath, Nothing)) eKeyPath
                        keyFromPath = \case
                          Nothing -> MkNone
                          Just p
                            | Just p == Just (generatedKeyPath paths mn) ->
                                MkGenerated p (machinePassphraseVaultKey mn)
                            | otherwise ->
                                MkSupplied p (Just (machinePassphraseVaultKey mn))
                    ePrepared <- case mAuth of
                      AuthUnknown raw -> pure (Left (KeyRefused
                        ("unknown authentication method: " <> raw)))
                      AuthPassword -> case mPassword of
                        Just pass | not (T.null pass) ->
                          pure (Right (MkPassword (machinePasswordVaultKey mn), Just pass))
                        _ | mfcAuth base == Just "password" ->
                              pure (Right (MkPassword (machinePasswordVaultKey mn), Nothing))
                          | otherwise -> pure (Left (KeyRefused "Enter a password."))
                      AuthGenerate (Just token)
                        | not (isValidPendingToken token) ->
                            pure (Left (KeyRefused
                              "that pending key token is not valid; press Create key again"))
                        | otherwise -> pure (Right
                            ( MkGenerated (pendingMachineKeyPath paths token)
                                          (pendingPassphraseVaultKey token)
                            , Nothing ))
                      AuthGenerate Nothing -> pure (Left (KeyRefused
                        "there is no pending key to test; press Create key first"))
                      AuthNone -> pure (Right (MkNone, Nothing))
                      AuthKey -> resolveStored
                      AuthAbsent -> resolveStored
                    case ePrepared of
                      Left kr -> keyRefusalResponse kr
                      Right (storedKey, mTypedPassword) ->
                        case buildTestSshConfig paths mfc storedKey of
                          Left msg     -> pure (errJson status400 msg)
                          Right sshCfg -> do
                            ePin <- ensureTestHostKey sshCfg mConfirmHostKey
                            case ePin of
                              Left (mInfo, why) -> pure (jsonOk (object
                                [ "ok" .= False
                                , "os" .= (Nothing :: Maybe Text)
                                , "error" .= why
                                , "host_key" .= fmap hostKeyJson mInfo
                                ]))
                              Right () -> do
                                mVault <- readIORef (vrHandleRef (adVault deps))
                                eRunner <- case mTypedPassword of
                                  Just pass -> Right <$> withDirectSecret paths pass mkRealRemoteRunner
                                  Nothing -> withMachineKeyRunner paths mn mVault sshCfg mkRealRemoteRunner
                                case eRunner of
                                  Left why -> pure (errJson status400 why)
                                  Right runner -> do
                                    test <- probeMachineConnection runner sshCfg
                                    unless unsaved (recordDiscoveredOs paths deps name (ctOs test))
                                    pure (jsonOk (object
                                      [ "ok" .= ctOk test
                                      , "os" .= fmap osText (ctOs test)
                                      , "error" .= ctFailure test
                                      , "host_key" .= (Nothing :: Maybe Value)
                                      ]))
ensureTestHostKey
  :: SshConfig -> Maybe Text -> IO (Either (Maybe HostKeyInfo, Text) ())
ensureTestHostKey sshCfg mConfirm = do
  pinned <- queryPinnedHost sshCfg
  case pinned of
    Pinned _     -> pure (Right ())
    LookupFailed -> pure (Right ())
    NoPins -> do
      eInfos <- probeHostKeys sshCfg
      case eInfos of
        Left why -> pure (Left (Nothing,
          "the host key of " <> getSshHost (scHost sshCfg)
            <> " could not be read (" <> why <> "). Nothing was pinned."))
        Right infos -> case chooseHostKey infos of
          Nothing -> pure (Left (Nothing,
            "the host key of " <> getSshHost (scHost sshCfg)
              <> " could not be read (no keys were presented). Nothing was pinned."))
          Just shown -> case mConfirm of
            Nothing -> pure (Left (Just shown,
              "the host key of " <> getSshHost (scHost sshCfg)
                <> " is not confirmed yet. Compare the fingerprint and confirm it "
                <> "to continue."))
            Just fp -> case find ((== fp) . hkiFingerprint) infos of
              Nothing -> pure (Left (Just shown,
                "the host key of " <> getSshHost (scHost sshCfg)
                  <> " changed since you confirmed it. Nothing was pinned."))
              Just confirmed -> do
                self <- isSelfHostKey defaultHostKeyPaths (hkiKeyLine confirmed)
                if self
                  then pure (Left (Nothing,
                    "its host key is this machine's own key, so it is never pinned."))
                  else do
                    eAppend <- appendKeyToKnownHosts (scKnownHosts sshCfg) (hkiKeyLine confirmed)
                    pure $ case eAppend of
                      Left why' -> Left (Nothing, why')
                      Right ()  -> Right ()

hostKeyJson :: HostKeyInfo -> Value
hostKeyJson info = object
  [ "host" .= hkiHost info
  , "key_type" .= hkiKeyType info
  , "fingerprint" .= hkiFingerprint info
  ]

emptyMachineFile :: MachineFileConfig
emptyMachineFile = MachineFileConfig
  { mfcHost = Nothing, mfcUser = Nothing, mfcPort = Nothing
  , mfcIdentity = Nothing, mfcKey = Nothing, mfcAuth = Nothing
  , mfcOs = Nothing, mfcWorkspace = Nothing }

-- | Record an OS discovered by a connection test. Best effort: a failure to
-- write the config must not turn a working connection into an error.
recordDiscoveredOs :: SealPaths -> ApiDeps -> Text -> Maybe MachineOs -> IO ()
recordDiscoveredOs paths deps name mOs = case mOs of
  Nothing -> pure ()
  Just o  -> do
    eCfg <- loadMachinesConfig paths
    case eCfg of
      Left _ -> pure ()
      Right cfg -> do
        let cfg' = cfg { mcMachines = Map.adjust (\m -> m { mfcOs = Just (osText o) })
                                            name (mcMachines cfg) }
        eRes <- saveMachinesConfig paths cfg'
        when (isRight eRes) (broadcastMachinesChanged (adBroker deps))

buildTestSshConfig :: SealPaths -> MachineFileConfig -> MachineKey -> Either Text SshConfig
buildTestSshConfig paths mfc key = do
  host <- maybe (Left "host is not configured") Right (mfcHost mfc)
  user <- maybe (Left "user is not configured") Right (mfcUser mfc)
  ws   <- maybe (Left "workspace is not configured") Right (mfcWorkspace mfc)
  sshHost <- either (Left . ("host is not usable: " <>)) Right (mkSshHost host)
  sshUser <- either (Left . ("user is not usable: " <>)) Right (mkSshUser user)
  wsPath  <- either (Left . ("workspace is not usable: " <>)) Right (mkRemotePath ws)
  let port = fromMaybe 22 (mfcPort mfc)
  if port < 1 || port > 65535
    then Left "port must be between 1 and 65535"
    else Right SshConfig
      { scHost       = sshHost
      , scUser       = sshUser
      , scPort       = port
      , scKey        = key
      , scKnownHosts = execKnownHostsPath paths
      , scWorkspace  = wsPath
      }

handleMachineDefault :: ApiDeps -> BL.ByteString -> IO Response
handleMachineDefault deps body =
  case A.decode body :: Maybe A.Value of
    Nothing -> pure (errJson status400 "invalid JSON body")
    Just v -> do
      let mName = flattenMaybe $ parseMaybe (withObject "default" (.:? "name")) v
      let paths = srPaths (adSessionRuntime deps)
      withMVar machinesWriteLock $ \_ -> do
        eCfg0 <- loadMachinesConfig paths
        case eCfg0 of
          Left e -> pure (errJson status500 e)
          Right cfg0 -> case mName of
            Nothing -> do
              let cfg1 = cfg0 { mcDefault = Nothing }
              eRes <- saveMachinesConfig paths cfg1
              case eRes of
                Left e -> pure (errJson status500 e)
                Right () -> pure (jsonOk (object ["ok" .= True, "default" .= (Nothing :: Maybe Text)]))
            Just name
              | T.null name -> do
                  let cfg1 = cfg0 { mcDefault = Nothing }
                  eRes <- saveMachinesConfig paths cfg1
                  case eRes of
                    Left e -> pure (errJson status500 e)
                    Right () -> broadcastMachinesChanged (adBroker deps) >> pure (jsonOk (object ["ok" .= True, "default" .= (Nothing :: Maybe Text)]))
              | otherwise -> do
                  eReg <- adSecurityConfig deps >>= \case
                    Left err -> pure (Left err)
                    Right sec -> resolveRegistryForSecurity paths sec
                  case eReg of
                    Left e -> pure (errJson status500 e)
                    Right reg -> do
                      let isInRegistry = any (\mn -> machineNameText mn == name)
                                      (Map.keys (regMachines reg))
                      if isInRegistry
                        then do
                          let cfg1 = cfg0 { mcDefault = Just name }
                          eRes <- saveMachinesConfig paths cfg1
                          case eRes of
                            Left e -> pure (errJson status500 e)
                            Right () -> broadcastMachinesChanged (adBroker deps) >> pure (jsonOk (object ["ok" .= True, "default" .= name]))
                        else pure (errJson status400 ("unknown machine: " <> name))


handleSessionMark :: ApiDeps -> SessionId -> SessionMark -> IO Response
handleSessionMark deps sid mark = do
  ok <- updateSessionMark (srPaths (adSessionRuntime deps)) sid mark
  if not ok then pure (errJson status404 "session not found") else do
    unless (markAllowsTab mark) $ do
      closed <- closeTabForSession (adTabsHandle deps) sid
      when closed (adTabCloseNotifier deps (BoundSession sid))
    triggerBroadcast deps
    pure (jsonOk (object ["ok" .= True]))

parseMarkField :: BL.ByteString -> Maybe SessionMark
parseMarkField body =
  case A.decode body :: Maybe A.Value of
    Just (A.Object o) -> case KeyMap.lookup (Key.fromText "mark") o of
      Just (A.String t) -> either (const Nothing) Just (parseMark t)
      _                 -> Nothing
    _ -> Nothing

handleSessionDescription :: ApiDeps -> SessionId -> BL.ByteString -> IO Response
handleSessionDescription deps sid body =
  case A.decode body :: Maybe A.Value of
    Nothing -> pure (errJson status400 "invalid JSON body")
    Just v  -> do
      let mDesc = case v of
            A.Object o -> case KeyMap.lookup (Key.fromText "description") o of
              Just (A.String t) -> Just t
              _                 -> Nothing
            _ -> Nothing
      ok <- updateSessionDescription (srPaths (adSessionRuntime deps)) sid mDesc
      if ok then triggerBroadcast deps >> pure (jsonOk (object ["ok" .= True]))
            else pure (errJson status404 "session not found")

cloneDepsForApiDeps :: ApiDeps -> IO CloneDeps
cloneDepsForApiDeps deps = do
  pure CloneDeps
    { Clone.cdVault = adVault deps
    , Clone.cdRepoReg = adRepoRegistry deps
    , Clone.cdSshAgent = mkRealSshAgentHandle
    , Clone.cdAgentRegistry = adAgentRegistry deps
    , Clone.cdPinnedKnownHosts = pinnedGithubKnownHosts
    , Clone.cdKeyfilesDir = repoKeysDir (adPaths deps)
    , Clone.cdIsRemote = False
    }

handleSessionAgents :: ApiDeps -> SessionId -> IO Response
handleSessionAgents deps sid = do
  let paths = srPaths (adSessionRuntime deps)
      metaPath = sessionMetaPath paths sid
  exists <- doesFileExist metaPath
  if not exists
    then pure (errJson status404 "session not found")
    else do
      mSessionMeta <- readSessionMeta paths sid
      let mMachine = mSessionMeta >>= smMachine
      (exec, mCache) <- case adMkSessionExec deps of
        Just mk -> do
          e <- mk sid
          pure (e, Nothing)
        Nothing -> case adSend deps of
          Just sendDeps -> do
            cloneDeps <- cloneDepsForApiDeps deps
            sec <- readSecurityConfigOr deps
            e <- cachedSessionExec (sdExecCache sendDeps) paths sec sid cloneDeps mkRealRemoteRunner Nothing mMachine
            pure (e, Just (sdExecCache sendDeps))
          Nothing -> do
            cloneDeps <- cloneDepsForApiDeps deps
            sec <- readSecurityConfigOr deps
            e <- mkSessionExecFor paths sec sid cloneDeps mkRealRemoteRunner Nothing mMachine
            pure (e, Nothing)
      metaEnv <- metaCacheEnvForApi deps
      let wfs = seWorkdirFs exec
      workdirBackend <- case mCache of
        Just cache -> do
          (workdirDefs, _) <-
            cachedWorkdirScan cache sid wfs (seWorkspaceRoot exec) metaEnv
          staticAgentDefBackend workdirDefs
        Nothing -> workdirAgentDefBackend wfs
      let unionBackend = unionAgentDefBackend workdirBackend (adAgentDefs deps)
      defs <- adbList unionBackend
      mDefaultId <- adDefaultAgent deps
      let mUserDefault = mDefaultId >>= rightToMaybe . mkAgentDefId
          mEffectiveDefault
            | Just agentsMd <- agentsMdInUnion defs = Just agentsMd
            | userDefaultResolves defs mUserDefault = mUserDefault
            | otherwise = Nothing
      pure (jsonLBS status200 (A.encode (map (agentInfoJson (fmap agentDefIdText mEffectiveDefault)) defs)))
  where
    userDefaultResolves ds (Just aid) = any ((== aid) . adId) ds
    userDefaultResolves _ Nothing = False
    agentsMdInUnion ds =
      case [ adId d | d <- ds, "--agents-md" `T.isSuffixOf` agentDefIdText (adId d) ] of
        (aid:_) -> Just aid
        []      -> Nothing
    rightToMaybe (Right a) = Just a
    rightToMaybe (Left _) = Nothing

sessionExecFor :: ApiDeps -> SendDeps -> SessionId -> IO SessionExec
sessionExecFor deps sendDeps sid = case adMkSessionExec deps of
  Just mk -> mk sid
  Nothing -> do
    let paths = srPaths (adSessionRuntime deps)
    cloneDeps <- cloneDepsForApiDeps deps
    mMachine <- (>>= smMachine) <$> readSessionMeta paths sid
    mAdopt <- traverse ($ sid) (sdHostKeyAdoption sendDeps)
    sec <- readSecurityConfigOr deps
    cachedSessionExec (sdExecCache sendDeps) paths
      sec sid cloneDeps
      (fromMaybe mkRealRemoteRunner (sdRemoteRunner sendDeps)) mAdopt mMachine

handleAttachmentUpload :: ApiDeps -> Text -> Request -> IO Response
handleAttachmentUpload deps sidText req = case adSend deps of
  Nothing -> pure (errJson status503 "attachments are not available")
  Just sendDeps -> case mkSessionId sidText of
    Left e -> pure (errJson status400 ("invalid session id: " <> e))
    Right sid -> do
      exists <- doesFileExist (sessionMetaPath (srPaths (adSessionRuntime deps)) sid)
      if not exists
        then pure (errJson status404 "session not found")
        else do
          exec <- sessionExecFor deps sendDeps sid
          let queryValue k = case lookup k (queryString req) of
                Just (Just v) -> Just (TE.decodeUtf8Lenient v)
                _ -> Nothing
              upload = UploadRequest
                { _uploadRequest_name = queryValue "name"
                , _uploadRequest_uploadId = queryValue "uploadId"
                , _uploadRequest_declaredType =
                    maybe "" TE.decodeUtf8Lenient (lookup "Content-Type" (requestHeaders req))
                , _uploadRequest_declaredLength = case requestBodyLength req of
                    KnownLength n -> Just (fromIntegral (min n (fromIntegral (maxBound :: Int))))
                    ChunkedBody -> Nothing
                }
          limits <- loadAttachmentLimits (srConfigPath (adSessionRuntime deps))
          r <- handleUpload (sdAttachments sendDeps) limits (uieUntrustedIO (seUIOEnv exec)) sid upload
                 (`collectBodyLimited` req)
          pure $ case r of
            Left err -> jsonLBS (attachmentErrorStatus err) (A.encode (attachmentErrorJson err))
            Right ref -> jsonOk (attachmentJson ref)

handleAttachmentGet :: ApiDeps -> Text -> Text -> Request -> IO Response
handleAttachmentGet deps sidText aid req = case adSend deps of
  Nothing -> pure (errJson status503 "attachments are not available")
  Just sendDeps -> case mkSessionId sidText of
    Left e -> pure (errJson status400 ("invalid session id: " <> e))
    Right sid -> do
      let paths = srPaths (adSessionRuntime deps)
      exists <- doesFileExist (sessionMetaPath paths sid)
      mRef <- if not exists then pure Nothing else do
        known <- lookupAttachment (sdAttachments sendDeps) sid aid
        case known of
          Just r -> pure (Just r)
          Nothing -> findTranscriptAttachment (sessionConversationPath paths sid) aid
      case mRef of
        Nothing -> pure (errJson status404 "no such attachment in this session")
        Just ref -> do
          exec <- sessionExecFor deps sendDeps sid
          let limit = case _attachmentRef_kind ref of
                KindImage -> maxImageBytes
                KindFile -> attachmentBytesCeiling
          eBytes <- uioReadUpload (uieUntrustedIO (seUIOEnv exec)) (_attachmentRef_file ref) limit
          pure $ case eBytes of
            Right bytes | TE.decodeLatin1 (sha256Hash bytes) == _attachmentRef_sha256 ref ->
              attachmentResponse (wantsDownload req) ref bytes
            _ -> errJson status410 "the stored file was changed or removed"
  where
    wantsDownload r = case lookup "download" (queryString r) of
      Just (Just v) -> v `elem` ["1", "true", "yes"]
      _ -> False

attachmentResponse :: Bool -> AttachmentRef -> BC.ByteString -> Response
attachmentResponse forceDownload ref bytes =
  case inlineMediaTypeFor (T.unpack stored) of
    Just mt
      | not forceDownload
      , _attachmentRef_kind ref == KindImage
      , not (imtNeedsSvgCsp mt)
      , imtContentType mt == _attachmentRef_mediaType ref ->
          responseLBS status200
            [ (mkHN "Content-Type", TE.encodeUtf8 (imtContentType mt))
            , (mkHN "Content-Disposition", TE.encodeUtf8 ("inline; filename=\"" <> stored <> "\""))
            , nosniff
            , (mkHN "Cache-Control", "no-store")
            ] body
    _ -> responseLBS status200
           [ (mkHN "Content-Type", "application/octet-stream")
           , (mkHN "Content-Disposition", TE.encodeUtf8 ("attachment; filename=\"" <> stored <> "\""))
           , nosniff
           ] body
  where
    stored = uploadNameText (_attachmentRef_file ref)
    nosniff = (mkHN "X-Content-Type-Options", "nosniff")
    body = BL.fromStrict bytes

findTranscriptAttachment :: FilePath -> Text -> IO (Maybe AttachmentRef)
findTranscriptAttachment convPath aid = do
  present <- doesFileExist convPath
  if not present then pure Nothing else do
    raw <- BC.readFile convPath
    let refs = [ r | line <- BC.lines raw
                   , Just m <- [A.decodeStrict line :: Maybe Message]
                   , CbAttachment r _ <- msgContent m
                   , _attachmentRef_id r == aid ]
    pure (listToMaybe refs)

handleSessionWorkdir :: ApiDeps -> SessionId -> IO Response
handleSessionWorkdir deps sid = do
  let paths = srPaths (adSessionRuntime deps)
      metaPath = sessionMetaPath paths sid
  exists <- doesFileExist metaPath
  if not exists
    then pure (errJson status404 "session not found")
    else do
      mSessionMeta <- readSessionMeta paths sid
      eReg <- adSecurityConfig deps >>= \case
        Left err -> pure (Left err)
        Right sec -> resolveRegistryForSecurity paths sec
      let wdPath = case (mSessionMeta, eReg) of
            (Just meta, Right reg) -> case machineForSession reg meta of
              Right (_, MtSsh sshCfg) -> remoteSessionWorkdirPath sshCfg sid
              _ -> T.pack (sessionWorkdir paths sid)
            _ -> T.pack (sessionWorkdir paths sid)
      pure (jsonLBS status200 (A.encode (object ["path" .= wdPath])))

handleSessionPrompt :: ApiDeps -> SessionId -> BL.ByteString -> IO Response
handleSessionPrompt deps sid body =
  case A.decode body :: Maybe A.Value of
    Nothing -> pure (errJson status400 "invalid JSON body")
    Just v  -> do
      let (mPrompt, mName) = case v of
            A.Object o ->
              let p = case KeyMap.lookup (Key.fromText "prompt") o of
                    Just (A.String t)
                      | not (T.null (T.strip t)) -> Just t
                      | otherwise                -> Nothing
                    _                            -> Nothing
                  n = case KeyMap.lookup (Key.fromText "name") o of
                    Just (A.String t)
                      | not (T.null (T.strip t)) -> Just (T.strip t)
                      | otherwise                -> Nothing
                    _                            -> Nothing
              in (p, n)
            _ -> (Nothing, Nothing)
      ok <- updateSessionSystemOverride (srPaths (adSessionRuntime deps)) sid mPrompt mName
      pure (if ok then jsonOk (object ["ok" .= True])
                  else errJson status404 "session not found")

handleSessionAgent :: ApiDeps -> SessionId -> BL.ByteString -> IO Response
handleSessionAgent deps sid body =
  case A.decode body :: Maybe A.Value of
    Nothing -> pure (errJson status400 "invalid JSON body")
    Just v  -> case parseAgentBinding v of
      AgentClear -> do
        ok <- updateSessionAgent (srPaths (adSessionRuntime deps)) sid Nothing
        pure (if ok then jsonOk (object ["ok" .= True])
                    else errJson status404 "session not found")
      AgentSet aid -> do
        ok <- updateSessionAgent (srPaths (adSessionRuntime deps)) sid (Just aid)
        pure (if ok then jsonOk (object ["ok" .= True])
                    else errJson status404 "session not found")
      AgentInvalid e -> pure (errJson status400 ("invalid agent id: " <> e))

handleSessionSealFrontMatter :: ApiDeps -> SessionId -> BL.ByteString -> IO Response
handleSessionSealFrontMatter deps sid body =
  case parseEnabledFlag body of
    Nothing -> pure (errJson status400 "missing or invalid 'enabled' field")
    Just enabled -> do
      ok <- updateSessionSealFrontMatter (srPaths (adSessionRuntime deps)) sid enabled
      pure (if ok then jsonOk (object ["ok" .= True])
                  else errJson status404 "session not found")

parseEnabledFlag :: BL.ByteString -> Maybe Bool
parseEnabledFlag body =
  case A.decode body :: Maybe A.Value of
    Just (A.Object o) -> case KeyMap.lookup (Key.fromText "enabled") o of
      Just (A.Bool b) -> Just b
      _               -> Nothing
    _ -> Nothing

data AgentBinding = AgentClear | AgentSet AgentDefId | AgentInvalid Text
parseAgentBinding :: A.Value -> AgentBinding
parseAgentBinding (A.Object o) =
  case KeyMap.lookup (Key.fromText "agent") o of
    Nothing                 -> AgentClear
    Just (A.String t)
      | T.null (T.strip t)  -> AgentClear
      | otherwise           -> case mkAgentDefId t of
                                 Right aid -> AgentSet aid
                                 Left e    -> AgentInvalid e
    Just _                  -> AgentInvalid "expected a string"
parseAgentBinding _ = AgentClear

handleAgentGet :: ApiDeps -> Text -> IO Response
handleAgentGet deps aidTxt =
  case mkAgentDefId aidTxt of
    Left e  -> pure (errJson status400 ("invalid agent id: " <> e))
    Right aid -> do
      m <- adbRead (adAgentDefs deps) aid
      case m of
        Nothing -> pure (errJson status404 "agent not found")
        Just d  -> do
          mDef <- adDefaultAgent deps
          pure (jsonOk (agentInfoJson mDef d))

handleAgentCreate :: ApiDeps -> BL.ByteString -> IO Response
handleAgentCreate deps body =
  case A.decode body :: Maybe A.Value of
    Nothing -> pure (errJson status400 "invalid JSON body")
    Just v  -> case parseAgentIdField v of
      Left e -> pure (errJson status400 ("invalid or missing 'id': " <> e))
      Right _ | Just why <- groupFieldProblem v -> pure (errJson status400 why)
      Right aid -> do
        d <- stampAgentDef deps aid v Nothing
        adbUpdate (adAgentDefs deps) d
        broadcastAgentDefsChanged (adBroker deps)
        mDef <- adDefaultAgent deps
        pure (jsonCreated (agentInfoJson mDef d))

handleAgentUpdate :: ApiDeps -> Text -> BL.ByteString -> IO Response
handleAgentUpdate deps aidTxt body =
  case mkAgentDefId aidTxt of
    Left e -> pure (errJson status400 ("invalid agent id: " <> e))
    Right aid -> do
      mExisting <- adbRead (adAgentDefs deps) aid
      case mExisting of
        Nothing -> pure (errJson status404 "agent not found")
        Just existing -> case A.decode body :: Maybe A.Value of
          Nothing -> pure (errJson status400 "invalid JSON body")
          Just v | Just why <- groupFieldProblem v -> pure (errJson status400 why)
          Just v  -> case parseRenameId v of
            Just (Left e) -> pure (errJson status400 ("invalid new_id: " <> e))
            Just (Right newId) | newId /= aid -> do
              taken <- adbRead (adAgentDefs deps) newId
              case taken of
                Just _ -> pure (errJson status409 ("another agent is already called " <> agentDefIdText newId))
                Nothing -> do
                  d <- stampAgentDef deps newId v (Just existing)
                  adbUpdate (adAgentDefs deps) d
                  adbDelete (adAgentDefs deps) aid
                  moved <- moveDefaultAgent deps aid (Just newId)
                  broadcastAgentDefsChanged (adBroker deps)
                  mDef <- adDefaultAgent deps
                  pure $ case moved of
                    Left e  -> errJson status500 ("the agent was renamed, but the default agent could not be moved to it: " <> e)
                    Right () -> jsonOk (agentInfoJson mDef d)
            _ -> do
              d <- stampAgentDef deps aid v (Just existing)
              adbUpdate (adAgentDefs deps) d
              broadcastAgentDefsChanged (adBroker deps)
              mDef <- adDefaultAgent deps
              pure (jsonOk (agentInfoJson mDef d))

parseRenameId :: A.Value -> Maybe (Either Text AgentDefId)
parseRenameId (A.Object o) =
  case KeyMap.lookup (Key.fromText "new_id") o of
    Nothing              -> Nothing
    Just A.Null          -> Nothing
    Just (A.String t)
      | T.null (T.strip t) -> Nothing
      | otherwise         -> Just (mkAgentDefId t)
    Just _               -> Just (Left "new_id must be a string")
parseRenameId _ = Nothing

handleAgentDelete :: ApiDeps -> Text -> IO Response
handleAgentDelete deps aidTxt =
  case mkAgentDefId aidTxt of
    Left e  -> pure (errJson status400 ("invalid agent id: " <> e))
    Right aid -> do
      adbDelete (adAgentDefs deps) aid
      cleared <- moveDefaultAgent deps aid Nothing
      broadcastAgentDefsChanged (adBroker deps)
      pure $ case cleared of
        Left e  -> errJson status500 ("the agent was deleted, but it is still the default agent: " <> e)
        Right () -> noContent

moveDefaultAgent :: ApiDeps -> AgentDefId -> Maybe AgentDefId -> IO (Either Text ())
moveDefaultAgent deps old new = do
  mDef <- adDefaultAgent deps
  if mDef /= Just (agentDefIdText old)
    then pure (Right ())
    else do
      let cfgPath = srConfigPath (adSessionRuntime deps)
      r <- updateRuntimeConfig cfgPath (\cfg -> cfg { rcDefaultAgent = agentDefIdText <$> new })
      pure (void r)

handleAgentGetDefault :: ApiDeps -> IO Response
handleAgentGetDefault deps = do
  mDef <- adDefaultAgent deps
  pure (jsonOk (A.object [ "agent" .= mDef ]))

handleAgentSetDefault :: ApiDeps -> BL.ByteString -> IO Response
handleAgentSetDefault deps body =
  case A.decode body :: Maybe A.Value of
    Nothing -> pure (errJson status400 "invalid JSON body")
    Just v  -> case parseDefaultAgentBody v of
      DefaultClear -> do
        let cfgPath = srConfigPath (adSessionRuntime deps)
        eRes <- updateRuntimeConfig cfgPath (\cfg -> cfg { rcDefaultAgent = Nothing })
        case eRes of
          Left e  -> pure (errJson status500 ("config write failed: " <> e))
          Right _ -> do
            broadcastAgentDefsChanged (adBroker deps)
            pure (jsonOk (A.object [ "agent" .= (Nothing :: Maybe Text) ]))
      DefaultSet aidTxt -> case mkAgentDefId aidTxt of
        Left e -> pure (errJson status400 ("invalid agent id: " <> e))
        Right aid -> do
          m <- adbRead (adAgentDefs deps) aid
          case m of
            Nothing -> pure (errJson status404 "agent not found")
            Just _ -> do
              let cfgPath = srConfigPath (adSessionRuntime deps)
                  val = agentDefIdText aid
              eRes <- updateRuntimeConfig cfgPath (\cfg -> cfg { rcDefaultAgent = Just val })
              case eRes of
                Left e  -> pure (errJson status500 ("config write failed: " <> e))
                Right _ -> do
                  broadcastAgentDefsChanged (adBroker deps)
                  pure (jsonOk (A.object [ "agent" .= val ]))
      DefaultInvalid -> pure (errJson status400 "expected 'agent' to be a string or null")

data DefaultAgentBinding = DefaultClear | DefaultSet Text | DefaultInvalid
parseDefaultAgentBody :: A.Value -> DefaultAgentBinding
parseDefaultAgentBody (A.Object o) =
  case KeyMap.lookup (Key.fromText "agent") o of
    Nothing              -> DefaultClear
    Just A.Null          -> DefaultClear
    Just (A.String t)
      | T.null (T.strip t) -> DefaultClear
      | otherwise         -> DefaultSet t
    Just _               -> DefaultInvalid
parseDefaultAgentBody _ = DefaultClear

stampAgentDef :: ApiDeps -> AgentDefId -> A.Value -> Maybe AgentDef -> IO AgentDef
stampAgentDef _deps aid v mExisting = do
  now <- getCurrentTime
  let o = case v of A.Object o' -> o'; _ -> KeyMap.empty
      lookupStr k = case KeyMap.lookup (Key.fromText k) o of
        Just (A.String t) -> Just t
        _                 -> Nothing
      lookupVal k = KeyMap.lookup (Key.fromText k) o
      nm          = fromMaybe (agentDefIdText aid) (lookupStr "name")
      provider    = fromMaybe "" (lookupStr "provider")
      model       = ModelId (fromMaybe "" (lookupStr "model"))
      mSystem     = case lookupVal "system" of
        Just (A.String t) | not (T.null t) -> Just t
        Just A.Null                        -> Nothing
        Nothing                            -> Nothing
        _                                  -> Nothing
      tools       = maybe AllowAll allowListFromValue (lookupVal "tools")
      mGroup      = T.strip <$> lookupStr "group"
      group_      = case (mGroup, mExisting) of
        (Just g, _) | not (T.null g) -> Just g
        (Nothing, Just ex)           -> adGroup ex
        _                            -> Nothing
      mRole       = T.strip <$> lookupStr "role"
      role_       = case (mRole, mExisting) of
        (Just r, _) | not (T.null r) -> Just r
        (Nothing, Just ex)           -> adRole ex
        _                            -> Nothing
      mDesc       = lookupStr "description"
      description_ = case (mDesc, mExisting) of
        (Just d, _) | not (T.null d) -> Just d
        (Nothing, Just ex)           -> adDescription ex
        _                            -> Nothing
      createdAt   = maybe now adCreatedAt mExisting
      session     = maybe (mkSystemSessionId "web") adSession mExisting
  pure (sanitizeAgentDefFields AgentDef
    { adId        = aid
    , adName      = nm
    , adProvider  = provider
    , adModel     = model
    , adSystem    = mSystem
    , adTools     = tools
    , adGroup     = group_
    , adRole      = role_
    , adDescription = description_
    , adAllowSpawn = mExisting >>= adAllowSpawn
    , adCreatedAt = createdAt
    , adUpdatedAt = now
    , adSession   = session
    })

parseAgentIdField :: A.Value -> Either Text AgentDefId
parseAgentIdField (A.Object o) =
  case KeyMap.lookup (Key.fromText "id") o of
    Just (A.String t)
      | not (T.null (T.strip t)) -> case mkAgentDefId t of
                                      Right aid -> Right aid
                                      Left e    -> Left e
      | otherwise                -> Left "id is empty"
    Just _                       -> Left "id must be a string"
    Nothing                      -> Left "id is required"
parseAgentIdField _ = Left "id is required"

handleSkillGet :: ApiDeps -> Text -> IO Response
handleSkillGet deps sidTxt =
  case mkSkillId sidTxt of
    Left e  -> pure (errJson status400 ("invalid skill id: " <> e))
    Right sid -> do
      m <- sbRead (adSkills deps) sid
      case m of
        Nothing -> pure (errJson status404 "skill not found")
        Just s  -> pure (jsonOk (skillInfoJson s))

handleSkillCreate :: ApiDeps -> BL.ByteString -> IO Response
handleSkillCreate deps body =
  case A.decode body :: Maybe A.Value of
    Nothing -> pure (errJson status400 "invalid JSON body")
    Just v  -> case parseSkillIdField v of
      Left e -> pure (errJson status400 ("invalid or missing 'id': " <> e))
      Right _ | Just why <- groupFieldProblem v -> pure (errJson status400 why)
      Right sid -> do
        s <- stampSkill sid v Nothing
        sbCreate (adSkills deps) s
        broadcastSkillsChanged (adBroker deps)
        pure (jsonCreated (skillInfoJson s))

handleSkillUpdate :: ApiDeps -> Text -> BL.ByteString -> IO Response
handleSkillUpdate deps sidTxt body =
  case mkSkillId sidTxt of
    Left e -> pure (errJson status400 ("invalid skill id: " <> e))
    Right sid -> do
      mExisting <- sbRead (adSkills deps) sid
      case mExisting of
        Nothing -> pure (errJson status404 "skill not found")
        Just existing -> case A.decode body :: Maybe A.Value of
          Nothing -> pure (errJson status400 "invalid JSON body")
          Just v
            | Just why <- groupFieldProblem v -> pure (errJson status400 why)
            | staleFor (skillFieldsJson existing) v -> pure (staleVersionJson (skillInfoJson existing))
            | otherwise -> case parseSkillRenameId v of
                Just (Left e) -> pure (errJson status400 ("invalid new_id: " <> e))
                Just (Right newSid) | newSid /= sid -> do
                  s <- stampSkill newSid v (Just existing)
                  sbUpdate (adSkills deps) s
                  removeOldSkillFile existing s
                  broadcastSkillsChanged (adBroker deps)
                  pure (jsonOk (skillInfoJson s))
                _ -> do
                  s <- stampSkill sid v (Just existing)
                  sbUpdate (adSkills deps) s
                  removeOldSkillFile existing s
                  broadcastSkillsChanged (adBroker deps)
                  pure (jsonOk (skillInfoJson s))
  where
    removeOldSkillFile existing s =
      unless (sameSkillFile existing s) $ sbDelete (adSkills deps) (skId existing)
    sameSkillFile a b =
      fmap T.strip (skGroup a) == fmap T.strip (skGroup b)
        && bareSkillIdText (skId a) == bareSkillIdText (skId b)

parseSkillRenameId :: A.Value -> Maybe (Either Text SkillId)
parseSkillRenameId (A.Object o) =
  case KeyMap.lookup (Key.fromText "new_id") o of
    Nothing              -> Nothing
    Just A.Null          -> Nothing
    Just (A.String t)
      | T.null (T.strip t) -> Nothing
      | otherwise         -> Just (mkSkillId t)
    Just _               -> Just (Left "new_id must be a string")
parseSkillRenameId _ = Nothing

handleSkillDelete :: ApiDeps -> Text -> IO Response
handleSkillDelete deps sidTxt =
  case mkSkillId sidTxt of
    Left e  -> pure (errJson status400 ("invalid skill id: " <> e))
    Right sid -> do
      sbDelete (adSkills deps) sid
      broadcastSkillsChanged (adBroker deps)
      pure noContent

stampSkill :: SkillId -> A.Value -> Maybe Skill -> IO Skill
stampSkill sid v mExisting = do
  now <- getCurrentTime
  let o = case v of A.Object o' -> o'; _ -> KeyMap.empty
      lookupStr k = case KeyMap.lookup (Key.fromText k) o of
        Just (A.String t) -> Just t
        _                 -> Nothing
      description = fromMaybe "" (lookupStr "description")
      body        = fromMaybe "" (lookupStr "body")
      mGroup      = T.strip <$> lookupStr "group"
      group_      = case (mGroup, mExisting) of
        (Just g, _) | not (T.null g) -> Just g
        (Nothing, Just ex)           -> skGroup ex
        _                            -> Nothing
      createdAt   = maybe now skCreatedAt mExisting
      session     = maybe (mkSystemSessionId "web") skSession mExisting
  pure Skill
    { skId          = sid
    , skDescription = description
    , skBody        = body
    , skGroup       = group_
    , skCreatedAt   = createdAt
    , skUpdatedAt   = now
    , skSession     = session
    }

parseSkillIdField :: A.Value -> Either Text SkillId
parseSkillIdField (A.Object o) =
  case KeyMap.lookup (Key.fromText "id") o of
    Just (A.String t)
      | not (T.null (T.strip t)) -> case mkSkillId t of
                                       Right sid -> Right sid
                                       Left e    -> Left e
       | otherwise                -> Left "id is empty"
    Just _                       -> Left "id must be a string"
    Nothing                      -> Left "id is required"
parseSkillIdField _ = Left "id is required"

repoInfoJson :: SourceRepo -> Value
repoInfoJson = A.toJSON

handleRepoGet :: ApiDeps -> Text -> IO Response
handleRepoGet deps ridTxt =
  case mkRepoId ridTxt of
    Left e  -> pure (errJson status400 ("invalid repo id: " <> e))
    Right rid -> do
      eRepos <- rrhList (adRepoRegistry deps)
      case eRepos of
        Left err -> pure (errJson status500 err)
        Right rs -> case findRepo rid rs of
          Nothing -> pure (errJson status404 "repo not found")
          Just r  -> pure (jsonOk (repoInfoJson r))

handleRepoCreate :: ApiDeps -> BL.ByteString -> IO Response
handleRepoCreate deps body =
  case A.decode body :: Maybe A.Value of
    Nothing -> pure (errJson status400 "invalid JSON body")
    Just v  -> case parseRepoFromBody v of
      Left e -> pure (errJson status400 e)
      Right repo -> do
        let genKey = case v of
              A.Object o -> case KeyMap.lookup (Key.fromText "generate_key") o of
                Just (A.Bool True) -> True
                _                  -> False
              _ -> False
            isDeployKey = case srCredential repo of
              CredDeployKey _ -> True
              _              -> False
        if genKey && isDeployKey
          then do
            mh <- readIORef (vrHandleRef (adVault deps))
            case mh of
              Nothing -> pure vaultLockedJson
              Just vh -> do
                let keyfilePath = repoKeysDir (adPaths deps) </> T.unpack (repoIdText (srId repo))
                    vaultKey = cVaultKey (srCredential repo)
                eGen <- generateDeployKey vh vaultKey keyfilePath (repoIdText (srId repo))
                case eGen of
                  Left err -> pure (errJson status500 err)
                  Right pub -> do
                    let repo' = repo { srDeployKeyPublic = Just pub
                                     , srKeyfilePath = Just (T.pack keyfilePath) }
                    eRes <- rrhMutate (adRepoRegistry deps) (upsertRepo repo')
                    case eRes of
                      Left err -> pure (errJson status500 err)
                      Right _  -> do
                        bestEffortCommitRepos deps
                        broadcastReposChanged (adBroker deps)
                        pure (jsonCreated (repoInfoJson repo'))
          else case extractToken v of
            Just _ | isDeployKeyCred (srCredential repo) ->
              pure (errJson status400 "token is only valid for pat/machine_user credentials")
            Just token -> do
              mh <- readIORef (vrHandleRef (adVault deps))
              case mh of
                Nothing -> pure vaultLockedJson
                Just vh -> do
                  ePut <- vhPut vh (cVaultKey (srCredential repo)) (TE.encodeUtf8 token)
                  case ePut of
                    Left ve -> pure (vaultErrJsonWith ve ("vault put failed: " <> T.pack (show ve)))
                    Right _ -> do
                      eRes <- rrhMutate (adRepoRegistry deps) (upsertRepo repo)
                      case eRes of
                        Left err -> pure (errJson status500 err)
                        Right _  -> do
                          bestEffortCommitRepos deps
                          broadcastReposChanged (adBroker deps)
                          pure (jsonCreated (repoInfoJson repo))
            Nothing -> do
              eRes <- rrhMutate (adRepoRegistry deps) (upsertRepo repo)
              case eRes of
                Left err -> pure (errJson status500 err)
                Right _  -> do
                  bestEffortCommitRepos deps
                  broadcastReposChanged (adBroker deps)
                  pure (jsonCreated (repoInfoJson repo))

handleRepoUpdate :: ApiDeps -> Text -> BL.ByteString -> IO Response
handleRepoUpdate deps ridTxt body =
  case mkRepoId ridTxt of
    Left e  -> pure (errJson status400 ("invalid repo id: " <> e))
    Right rid -> do
      eRepos <- rrhList (adRepoRegistry deps)
      case eRepos of
        Left err -> pure (errJson status500 err)
        Right rs
          | not (any ((== rid) . srId) rs) -> pure (errJson status404 "repo not found")
          | otherwise -> case A.decode body :: Maybe A.Value of
              Nothing -> pure (errJson status400 "invalid JSON body")
              Just v  -> case parseRepoWithId rid v of
                Left e -> pure (errJson status400 e)
                Right repo -> do
                  let mOld = findRepo rid rs
                      repo' = case mOld of
                        Just old
                          | srCredential repo == srCredential old
                          , CredDeployKey _ <- srCredential old
                          -> repo { srDeployKeyPublic = srDeployKeyPublic old
                                  , srKeyfilePath     = srKeyfilePath old }
                        _ -> repo
                      kindChanged = case mOld of
                        Just old -> srCredential repo' /= srCredential old
                        Nothing  -> False
                      needsNewSecret = case mOld of
                        Just old -> repoCredentialKindText (srCredential repo') /= repoCredentialKindText (srCredential old)
                                 || cVaultKey (srCredential repo') /= cVaultKey (srCredential old)
                        Nothing  -> False
                      mOldVaultKey = case mOld of
                        Just old | kindChanged -> Just (cVaultKey (srCredential old))
                        _                       -> Nothing
                  case extractToken v of
                    Just _ | isDeployKeyCred (srCredential repo') ->
                      pure (errJson status400 "token is only valid for pat/machine_user credentials")
                    Just token -> do
                      mh <- readIORef (vrHandleRef (adVault deps))
                      case mh of
                        Nothing -> pure vaultLockedJson
                        Just vh -> do
                          let newKey = cVaultKey (srCredential repo')
                          ePut <- vhPut vh newKey (TE.encodeUtf8 token)
                          case ePut of
                            Left ve -> pure (vaultErrJsonWith ve ("vault put failed: " <> T.pack (show ve)))
                            Right _ -> do
                              eRes <- rrhMutate (adRepoRegistry deps) (upsertRepo repo')
                              case eRes of
                                Left err -> pure (errJson status500 err)
                                Right _  -> do
                                  for_ mOldVaultKey $ \oldKey ->
                                    when (oldKey /= newKey && Just oldKey == fmap ownVaultKey mOld) $
                                      void (try @SomeException (vhDelete vh oldKey))
                                  bestEffortCommitRepos deps
                                  broadcastReposChanged (adBroker deps)
                                  pure (jsonOk (repoInfoJson repo'))
                    Nothing
                      | needsNewSecret, not (isDeployKeyCred (srCredential repo')) ->
                        pure (errJson status400
                               ("credential kind changed but no token supplied — paste a "
                              <> repoCredentialKindText (srCredential repo')
                              <> " token to re-authenticate"))
                      | otherwise -> do
                        eRes <- rrhMutate (adRepoRegistry deps) (upsertRepo repo')
                        case eRes of
                          Left err -> pure (errJson status500 err)
                          Right _  -> do
                            bestEffortCommitRepos deps
                            broadcastReposChanged (adBroker deps)
                            pure (jsonOk (repoInfoJson repo'))

handleRepoCheck :: ApiDeps -> Text -> IO Response
handleRepoCheck deps ridTxt =
  case mkRepoId ridTxt of
    Left e -> pure (errJson status400 ("invalid repo id: " <> e))
    Right rid -> do
      eRepos <- rrhList (adRepoRegistry deps)
      case eRepos of
        Left err -> pure (errJson status500 err)
        Right rs -> case findRepo rid rs of
          Nothing -> pure (errJson status404 "repo not found")
          Just r -> sdCheckRepo (adSetup deps) r >>= \case
            Left VaultLocked -> pure vaultLockedJson
            Left VaultNotFound -> pure vaultLockedJson
            Left _ -> pure (errJson status500 "the vault could not be read")
            Right res -> pure (jsonOk (accessResultJson res))

handleRepoBranches :: ApiDeps -> Text -> IO Response
handleRepoBranches deps ridTxt =
  case mkRepoId ridTxt of
    Left e -> pure (errJson status400 ("invalid repo id: " <> e))
    Right rid -> do
      eRepos <- rrhList (adRepoRegistry deps)
      case eRepos of
        Left err -> pure (errJson status500 err)
        Right rs -> case findRepo rid rs of
          Nothing -> pure (errJson status404 "repo not found")
          Just r -> sdRepoBranches (adSetup deps) r >>= \case
            Left VaultLocked -> pure vaultLockedJson
            Left VaultNotFound -> pure vaultLockedJson
            Left _ -> pure (errJson status500 "the vault could not be read")
            Right res -> pure (jsonOk (branchesResultJson res))

ownVaultKey :: SourceRepo -> Text
ownVaultKey r = "seal-" <> repoCredentialKindText (srCredential r) <> "-" <> repoIdText (srId r)

handleRepoDelete :: ApiDeps -> Text -> IO Response
handleRepoDelete deps ridTxt =
  case mkRepoId ridTxt of
    Left e  -> pure (errJson status400 ("invalid repo id: " <> e))
    Right rid -> do
      eRepos <- rrhList (adRepoRegistry deps)
      case eRepos of
        Left err -> pure (errJson status500 err)
        Right rs -> do
          let mRepo = findRepo rid rs
          case mRepo of
            Just repo | CredDeployKey vk <- srCredential repo -> do
              case srKeyfilePath repo of
                Just p -> void (try @SomeException (do
                  let path = T.unpack p
                  _ <- try @SomeException (removeFile path) :: IO (Either SomeException ())
                  _ <- try @SomeException (removeFile (path <> ".pub")) :: IO (Either SomeException ())
                  pure ()))
                Nothing -> pure ()
              mh <- readIORef (vrHandleRef (adVault deps))
              case mh of
                Just vh -> void (try @SomeException (vhDelete vh vk))
                Nothing -> pure ()
            _ -> pure ()
          _eRes <- rrhMutate (adRepoRegistry deps) (removeRepo rid)
          case _eRes of
            Left err -> pure (errJson status500 err)
            Right _  -> do
              bestEffortCommitRepos deps
              broadcastReposChanged (adBroker deps)
              pure noContent

bestEffortCommitRepos :: ApiDeps -> IO ()
bestEffortCommitRepos deps =
  void (try @SomeException (gitCommitAll (adConfigRepo deps) "repos.toml" "seal: update repo registry"))

findRepo :: RepoId -> [SourceRepo] -> Maybe SourceRepo
findRepo rid = foldr (\r acc -> if srId r == rid then Just r else acc) Nothing

extractToken :: A.Value -> Maybe Text
extractToken (A.Object o) = case KeyMap.lookup (Key.fromText "token") o of
  Just (A.String t)
    | not (T.null (T.strip t)) -> Just (T.strip t)
    | otherwise                -> Nothing
  Just A.Null -> Nothing
  Just _      -> Nothing
  Nothing     -> Nothing
extractToken _ = Nothing

isDeployKeyCred :: RepoCredential -> Bool
isDeployKeyCred CredDeployKey{} = True
isDeployKeyCred _               = False

parseRepoFromBody :: A.Value -> Either Text SourceRepo
parseRepoFromBody v@(A.Object o) = do
  ridTxt <- case KeyMap.lookup (Key.fromText "id") o of
    Just (A.String t) | not (T.null (T.strip t)) -> Right t
    Just (A.String _) -> Left "id is empty"
    Just _            -> Left "id must be a string"
    Nothing           -> Left "id is required"
  rid <- mkRepoId ridTxt
  parseRepoWithId rid v
parseRepoFromBody _ = Left "id is required"

parseRepoWithId :: RepoId -> A.Value -> Either Text SourceRepo
parseRepoWithId rid (A.Object o) = do
  url <- case KeyMap.lookup (Key.fromText "url") o of
    Just (A.String t) | not (T.null (T.strip t)) -> Right t
    Just (A.String _) -> Left "url is empty"
    Just _            -> Left "url must be a string"
    Nothing           -> Left "url is required"
  unlessRight (urlShapeValid url) "url is neither SSH (git@<host>:...) nor HTTPS (https://<host>/...)"
  host <- parseRepoHost url
  unlessRight (hostAllowed host) ("host not allowed: " <> host)
  vcsKindTxt <- case KeyMap.lookup (Key.fromText "vcs_kind") o of
    Just (A.String t) | not (T.null (T.strip t)) -> Right t
    Just (A.String _) -> Left "vcs_kind is empty"
    Just _            -> Left "vcs_kind must be a string"
    Nothing           -> Left "vcs_kind is required"
  vcsKind <- parseVcsKind vcsKindTxt
  cred <- case KeyMap.lookup (Key.fromText "credential") o of
    Just (A.Object co) -> parseCredentialObj co
    Just _             -> Left "credential must be an object"
    Nothing            -> Left "credential is required"
  Right SourceRepo { srId = rid, srUrl = url, srVcsKind = vcsKind, srCredential = cred
                   , srDeployKeyPublic = Nothing, srKeyfilePath = Nothing }
parseRepoWithId _ _ = Left "invalid JSON body"

parseCredentialObj :: KeyMap.KeyMap A.Value -> Either Text RepoCredential
parseCredentialObj co = do
  kind <- case KeyMap.lookup (Key.fromText "kind") co of
    Just (A.String t) | not (T.null (T.strip t)) -> Right t
    Just (A.String _) -> Left "credential.kind is empty"
    Just _            -> Left "credential.kind must be a string"
    Nothing           -> Left "credential.kind is required"
  vaultKey <- case KeyMap.lookup (Key.fromText "vault_key") co of
    Just (A.String t) | not (T.null (T.strip t)) -> Right t
    Just (A.String _) -> Left "credential.vault_key is empty"
    Just _            -> Left "credential.vault_key must be a string"
    Nothing           -> Left "credential.vault_key is required"
  mUsername <- case KeyMap.lookup (Key.fromText "username") co of
    Just (A.String t) -> Right (Just t)
    Just A.Null       -> Right Nothing
    Just _            -> Left "credential.username must be a string"
    Nothing           -> Right Nothing
  parseCredentialKind kind vaultKey mUsername

unlessRight :: Bool -> Text -> Either Text ()
unlessRight True _  = Right ()
unlessRight False e = Left e

uiStateJson :: UiState -> Value
uiStateJson s = object
  [ "last_options"  .= usLastOptions s
  , "custom_models" .= usCustomModels s
  , "repo_history"  .= usRepoHistory s
  ]

handleUiStatePut :: ApiDeps -> A.Value -> IO Response
handleUiStatePut deps v =
  case A.fromJSON v :: A.Result LastOptions of
    A.Success opts -> do
      setLastOptions (adUiState deps) opts
      pure (jsonOk (object ["ok" .= True]))
    A.Error err     -> pure (errJson status400 ("invalid last_options: " <> T.pack err))

handleUiCustomModelAdd :: ApiDeps -> A.Value -> IO Response
handleUiCustomModelAdd deps v = do
  let mModel = parseModelField v
  case mModel of
    Nothing -> pure (errJson status400 "missing 'model' field")
    Just m  -> do
      addCustomModel (adUiState deps) m
      pure (jsonOk (object ["ok" .= True]))

parseModelField :: A.Value -> Maybe Text
parseModelField (A.Object o) = case KeyMap.lookup (Key.fromText "model") o of
  Just (A.String t) -> Just t
  _                -> Nothing
parseModelField _ = Nothing

handleUiRepoAdd :: ApiDeps -> A.Value -> IO Response
handleUiRepoAdd deps v = do
  let mUrl = parseUrlField v
  case mUrl of
    Nothing -> pure (errJson status400 "missing 'url' field")
    Just u  -> do
      addRepoHistory (adUiState deps) u
      pure (jsonOk (object ["ok" .= True]))

parseUrlField :: A.Value -> Maybe Text
parseUrlField (A.Object o) = case KeyMap.lookup (Key.fromText "url") o of
  Just (A.String t) -> Just t
  _                 -> Nothing
parseUrlField _ = Nothing

parseHarnessLabel :: A.Value -> Maybe Text
parseHarnessLabel (A.Object o) = case KeyMap.lookup (Key.fromText "harness_id") o of
  Just (A.String h) -> Just h
  _                 -> Nothing
parseHarnessLabel _ = Nothing

tabInsertResponse :: Either Text TabIndex -> Maybe SessionId -> Text -> Response
tabInsertResponse (Left e) _ _ = errJson status400 e
tabInsertResponse (Right idx) mSid kind =
  jsonOk (object
    [ "tab_index" .= tabIndexToInt idx
    , "session_id" .= (sessionIdText <$> mSid)
    , "kind" .= kind
    ])

handleTabRemove :: ApiDeps -> Text -> IO Response
handleTabRemove deps idxTxt =
  case parseIndex idxTxt of
    Nothing   -> pure (errJson status400 "invalid tab index")
    Just idx  -> do
      mRef <- tabRefAt (adTabsHandle deps) idx
      r <- removeTabH (adTabsHandle deps) idx
      case r of
        Left _  -> pure (errJson status404 "tab index out of range")
        Right _ -> do
          triggerBroadcast deps
          maybe (pure ()) (adTabCloseNotifier deps) mRef
          pure noContent

handleTabAck :: ApiDeps -> Text -> IO Response
handleTabAck deps idxTxt =
  case parseIndex idxTxt of
    Nothing   -> pure (errJson status400 "invalid tab index")
    Just _idx -> triggerBroadcast deps >> pure noContent

handleTabDestroy :: ApiDeps -> Text -> BL.ByteString -> IO Response
handleTabDestroy deps idxTxt _body =
  case parseIndex idxTxt of
    Nothing   -> pure (errJson status400 "invalid tab index")
    Just idx  -> do
      mRef <- tabRefAt (adTabsHandle deps) idx
      r <- removeTabH (adTabsHandle deps) idx
      case r of
        Left _  -> pure (errJson status404 "tab index out of range")
        Right _ -> do
          triggerBroadcast deps
          maybe (pure ()) (adTabCloseNotifier deps) mRef
          pure noContent

handleAdopt :: ApiDeps -> BL.ByteString -> IO Response
handleAdopt deps body =
  case A.decode body :: Maybe A.Value of
    Nothing -> pure (errJson status400 "invalid JSON body")
    Just v  -> case parseConsent v of
      Nothing       -> pure (errJson status400 "consent_confirmed is required")
      Just consent  -> case authorizeAdoption (adAdoptConsent deps) consent of
        Left AeConsentMissing      -> pure (errJson status400 "consent_confirmed is required")
        Left AeHeadlessNoConsent   -> pure (errJson status403 "headless runs cannot confirm adoption consent")
        Left (AeAlreadyManaged _)  -> pure (errJson status403 "window already managed")
        Right ()                   -> pure (jsonOk (object ["ok" .= True, "session_id" .= (Nothing :: Maybe Text)]))

parsePathsQuery :: Request -> [Text]
parsePathsQuery req =
  [ TE.decodeUtf8Lenient bs
  | (k, Just bs) <- queryString req
  , k == "paths"
  ]

parsePathQuery :: Request -> Maybe Text
parsePathQuery req =
  case lookup "path" (queryString req) of
    Just (Just bs) -> Just (TE.decodeUtf8Lenient bs)
    Just Nothing   -> Just ""
    Nothing        -> Nothing

validateFilePath :: Text -> Either Text FilePath
validateFilePath txt
  | T.null txt = Left "path is required"
  | T.any (\c -> c == '\NUL' || (isControl c && c /= '/')) txt =
      Left "path contains invalid characters"
  | otherwise = Right (joinPath (lexicalCollapse (splitDirectories (T.unpack txt))))

handleFilesList :: ApiDeps -> Request -> IO Response
handleFilesList deps req = do
  if not (adFileExplorerEnabled deps)
    then pure (errJson status403 "file explorer disabled (gateway is not loopback)")
    else do
        mPath <- case parsePathQuery req of
          Nothing -> do
            eHome <- feResolveHome (adFileExplorer deps)
            case eHome of
              Left err -> pure (Left err)
              Right home -> pure (Right (T.pack home))
          Just p -> pure (Right p)
        case mPath of
          Left err -> pure (fileExplorerErrResponse err)
          Right pathTxt
            | T.null pathTxt -> pure (errJson status400 "path is required")
            | otherwise -> case validateFilePath pathTxt of
                Left e -> pure (errJson status400 e)
                Right path -> unlessBlocked deps path $ do
                  eListing <- feListDirectory (adFileExplorer deps) path
                  case eListing of
                    Left err -> pure (fileExplorerErrResponse err)
                    Right listing -> do
                      extra <- filterM (fmap isNothing . checkBlockedPath deps)
                        (map (joinPath . lexicalCollapse . splitDirectories . T.unpack)
                          (filter (not . T.null) (parsePathsQuery req)))
                      eRail <-
                        if null extra
                          then pure (Right [])
                          else feListDirectories (adFileExplorer deps) extra
                      case eRail of
                        Left _ -> pure (jsonLBS status200 (A.encode (fileListingJson listing)))
                        Right [] -> pure (jsonLBS status200 (A.encode (fileListingJson listing)))
                        Right rail ->
                          pure (jsonLBS status200 (A.encode
                            (case fileListingJson listing of
                               Object o -> Object (KeyMap.insert "rail" (A.toJSON (map fileListingJson rail)) o)
                               other -> other)))

handleFileContent :: ApiDeps -> Request -> IO Response
handleFileContent deps req = do
  if not (adFileExplorerEnabled deps)
    then pure (errJson status403 "file explorer disabled (gateway is not loopback)")
    else case parsePathQuery req of
        Nothing -> pure (errJson status400 "path is required")
        Just pathTxt
          | T.null pathTxt -> pure (errJson status400 "path is required")
          | otherwise -> case validateFilePath pathTxt of
              Left e -> pure (errJson status400 e)
              Right path -> unlessBlocked deps path $ do
                eContent <- feReadFile (adFileExplorer deps) path
                case eContent of
                  Left err -> pure (fileExplorerErrResponse err)
                  Right content -> pure (jsonLBS status200 (A.encode (fileContentJson content)))

handleFileDownload :: ApiDeps -> Request -> IO Response
handleFileDownload deps req = do
  if not (adFileExplorerEnabled deps)
    then pure (errJson status403 "file explorer disabled (gateway is not loopback)")
    else case parsePathQuery req of
        Nothing -> pure (errJson status400 "path is required")
        Just pathTxt
          | T.null pathTxt -> pure (errJson status400 "path is required")
          | otherwise -> case validateFilePath pathTxt of
              Left e -> pure (errJson status400 e)
              Right path -> unlessBlocked deps path $
                case (wantsInline req, inlineMediaTypeFor path) of
                  (True, Just mt) -> serveInline deps path mt
                  _ -> serveAttachment deps path

wantsInline :: Request -> Bool
wantsInline req =
  case lookup "inline" (queryString req) of
    Just (Just v) -> v `elem` ["1", "true", "yes"]
    _ -> False

serveAttachment :: ApiDeps -> FilePath -> IO Response
serveAttachment deps path = do
  eBytes <- feReadFileBytes (adFileExplorer deps) path
  case eBytes of
    Left err -> pure (fileExplorerErrResponse err)
    Right (bs, truncated) -> do
      let basename = takeFileName path
          disposition = "attachment; filename=\"" <> basename <> "\""
          truncatedHdr = (mkHN "X-Truncated", if truncated then "true" else "false")
          nosniffHdr = (mkHN "X-Content-Type-Options", "nosniff")
          dispHdr = (mkHN "Content-Disposition", BC.pack disposition)
          octetHdr = (mkHN "Content-Type", "application/octet-stream")
      pure (responseLBS status200 [octetHdr, dispHdr, nosniffHdr, truncatedHdr]
             (BL.fromStrict bs))

serveInline :: ApiDeps -> FilePath -> InlineMediaType -> IO Response
serveInline deps path mt = do
      eStat <- feStatFile (adFileExplorer deps) path
      case eStat of
        Left err -> pure (fileExplorerErrResponse err)
        Right stat
          | fsSize stat > fromIntegral (adMediaPreviewBytes deps) ->
              pure (errJson status413 "image exceeds the preview size limit")
          | otherwise -> do
              let basename = takeFileName path
                  size = fsSize stat
                  baseHdrs =
                    [ (mkHN "Content-Type", TE.encodeUtf8 (imtContentType mt))
                    , (mkHN "Content-Disposition", BC.pack ("inline; filename=\"" <> basename <> "\""))
                    , (mkHN "X-Content-Type-Options", "nosniff")
                    , (mkHN "Cache-Control", "no-store")
                    , (mkHN "Content-Length", BC.pack (show size))
                    ]
                  hdrs
                    | imtNeedsSvgCsp mt =
                        (mkHN "Content-Security-Policy", TE.encodeUtf8 svgHardeningCsp) : baseHdrs
                    | otherwise = baseHdrs
              pure (responseStream status200 hdrs (streamPreview deps path size))

streamPreview :: ApiDeps -> FilePath -> Integer -> StreamingBody
streamPreview deps path total write flush = go 0
  where
    chunkSize = max 1 (adDownloadChunkBytes deps)
    go !off
      | off >= total = pure ()
      | otherwise = do
          eChunk <- feReadRange (adFileExplorer deps) path off chunkSize
          case eChunk of
            Left _ -> pure ()
            Right bs
              | BS.null bs -> pure ()
              | otherwise -> do
                  write (BB.byteString bs)
                  flush
                  go (off + fromIntegral (BS.length bs))

-- | Handle GET @/api/files/site/:root/*rest@ — a folder served as a
-- website, read-only, through the same file-explorer handle as every other
-- file route. Design §2.2.
--
-- The flow, in order:
--
--   1. the explorer gate (@adFileExplorerEnabled@) — the same 403 JSON the
--      other file routes answer;
--   2. the bare root (no segments) is a 301 to @<root>\/@ — never a 200,
--      because a document served at the bare root would resolve @style.css@
--      against @/api/files/site/@ instead of the site's own root (measured);
--   3. the directory marker: a URL ending in @\/@ arrives with a trailing
--      @""@ segment, which is consumed and @index.html@ appended;
--   4. @siteRelPath@ on the remaining segments — any segment with @\/@,
--      @\\@, @..@, a control character or a blocked name is the message page;
--   5. the read: a directory answers 301 to the same URL plus @\/@;
--   6. the confinement: the candidate is @feCanonicalize@d and must EQUAL
--      @canonRoot \</\> rel@ (that equality, not a prefix test, is what
--      refuses a symlink — an in-root link canonicalises elsewhere) and lie
--      under @canonRoot@; and 'checkBlockedPath' (the same check every file
--      route uses, with the workdirs exemption) — its @Just _@ is the
--      message page here, not the 403 JSON 'unlessBlocked' would answer,
--      because a previewed page must never see a raw error body;
--   7. @feStatFile@ for the size, then @feReadRange@ in
--      @adDownloadChunkBytes@ chunks via 'streamPreview' — no ceiling and no
--      buffering.
--
-- Every response carries the header list of design §2.4 — including the
-- scriptless CSP on images and SVG, because an SVG is a document too — and
-- no @Content-Disposition@.
handleSiteFile :: ApiDeps -> Text -> [Text] -> IO Response
handleSiteFile deps rootSeg rest
  | not (adFileExplorerEnabled deps) = pure siteDisabledResponse
  | otherwise = case validateFilePath rootSeg of
      Left _ -> pure (siteMessagePageResponse rootSeg (joinSegments rest))
      Right root ->
        serveSiteTree deps (SiteServing
          { srvRoot    = root
          , srvRootSeg = rootSeg
          , srvUrl     = siteUrlFor root
          , srvCsp     = sitePreviewCsp
          , srvMediaType = siteMediaTypeFor
          }) rest

siteDisabledResponse :: Response
siteDisabledResponse =
  errJson status403 "file explorer disabled (gateway is not loopback)"

handleMintSitePreview :: ApiDeps -> BL.ByteString -> IO Response
handleMintSitePreview deps body
  | not (adFileExplorerEnabled deps) = pure siteDisabledResponse
  | otherwise = case decodeSitePreviewRequest body of
      Nothing -> pure (errJson status400 "a folder path is required")
      Just (rawRoot, mFile) -> case validateFilePath rawRoot of
        Left err -> pure (errJson status400 err)
        Right root -> case adPreviewOrigin deps of
          Nothing -> pure (errJson status503 "the preview origin is not running")
          Just h -> do
            base <- previewOriginBaseUrl h
            case base of
              Nothing -> pure (errJson status503 "the preview origin is not running")
              Just origin -> do
                tok <- mintPreviewSite h root
                let rel = siteRelSegments mFile
                pure (jsonOk (object
                  [ "url"    .= (origin <> previewOriginUrl tok rel)
                  , "token"  .= tok
                  , "origin" .= origin
                  ]))

decodeSitePreviewRequest :: BL.ByteString -> Maybe (Text, Maybe Text)
decodeSitePreviewRequest raw = do
  A.Object o <- A.decode raw
  t <- KeyMap.lookup "root" o
  case t of
    A.String s -> Just (s, fileField o)
    _          -> Nothing
  where
    fileField o = case KeyMap.lookup "file" o of
      Just (A.String f) | not (T.null f) -> Just f
      _ -> Nothing

siteRelSegments :: Maybe Text -> [Text]
siteRelSegments Nothing = ["index.html"]
siteRelSegments (Just f) = fromRight ["index.html"] (siteRelPath (T.splitOn "/" f))

data SiteServing = SiteServing
  { srvRoot    :: FilePath
  , srvRootSeg :: Text
  , srvUrl     :: [Text] -> Text
  , srvCsp     :: Text
  , srvMediaType :: FilePath -> Maybe Text
  }

serveSiteTree :: ApiDeps -> SiteServing -> [Text] -> IO Response
serveSiteTree deps srv rest
  | null rest = pure (siteRedirect (TE.encodeUtf8 (srvUrl srv [] <> "/")))
  | otherwise = do
      let (relSegs, isDir) = case unsnocSegs rest of
            Just (prefix, "") -> (prefix, True)
            _                 -> (rest, False)
          target = if isDir then relSegs <> ["index.html"] else rest
      case siteRelPath target of
        Left _ -> pure (siteMessagePageResponse (srvRootSeg srv) (joinSegments rest))
        Right [] -> pure (siteRedirect (TE.encodeUtf8 (srvUrl srv [] <> "/")))
        Right rel -> serveSiteFile deps srv rel (joinSegments rest)

serveSiteFile :: ApiDeps -> SiteServing -> [Text] -> Text -> IO Response
serveSiteFile deps srv rel rawPath = do
  eCanonRoot <- feCanonicalize (adFileExplorer deps) (srvRoot srv)
  case eCanonRoot of
    Left _ -> pure (siteMessagePageResponse (srvRootSeg srv) rawPath)
    Right canonRoot -> do
      let candidate = canonRoot </> joinPath (map T.unpack rel)
          fileName = case unsnocSegs rel of
            Just (_, name) -> name
            Nothing -> ""
      eCanon <- feCanonicalize (adFileExplorer deps) candidate
      case eCanon of
        Left _ -> pure (siteMessagePageResponse (srvRootSeg srv) rawPath)
        Right canon
          | canon /= candidate -> pure (siteMessagePageResponse (srvRootSeg srv) rawPath)
          | not (splitDirectories canonRoot `isPrefixOf` splitDirectories canon) ->
              pure (siteMessagePageResponse (srvRootSeg srv) rawPath)
          | otherwise -> do
              mBlocked <- checkBlockedPath deps canon
              case mBlocked of
                Just _ -> pure (siteMessagePageResponse (srvRootSeg srv) rawPath)
                Nothing -> do
                  eStat <- feStatFile (adFileExplorer deps) candidate
                  case eStat of
                    Left FeIsDirectory ->
                      pure (siteRedirect (TE.encodeUtf8 (srvUrl srv rel <> "/")))
                    Left _ -> pure (siteMessagePageResponse (srvRootSeg srv) rawPath)
                    Right stat -> do
                      let size = fsSize stat
                          typeHdr = maybe
                            "application/octet-stream" TE.encodeUtf8
                            (srvMediaType srv (T.unpack fileName))
                          hdrs =
                            [ (mkHN "Content-Type", typeHdr)
                            , (mkHN "X-Content-Type-Options", "nosniff")
                            , (mkHN "Cache-Control", "no-store")
                            , (mkHN "Content-Security-Policy", TE.encodeUtf8 (srvCsp srv))
                            , (mkHN "Referrer-Policy", "no-referrer")
                            , (mkHN "Content-Length", BC.pack (show size))
                            ]
                      pure (responseStream status200 hdrs (streamPreview deps candidate size))

siteRedirect :: BC.ByteString -> Response
siteRedirect loc =
  responseLBS status301
    [ (mkHN "Location", loc), (mkHN "Cache-Control", "no-store") ]
    ""

siteUrlFor :: FilePath -> [Text] -> Text
siteUrlFor root rel =
  "/api/files/site/" <> encodeSeg (T.pack root) <> mconcat ["/" <> encodeSeg s | s <- rel]

encodeSeg :: Text -> Text
encodeSeg = TE.decodeUtf8 . urlEncode True . TE.encodeUtf8

siteMessagePageResponse :: Text -> Text -> Response
siteMessagePageResponse root path =
  responseLBS status404
    [ (mkHN "Content-Type", "text/html; charset=utf-8")
    , (mkHN "X-Content-Type-Options", "nosniff")
    , (mkHN "Cache-Control", "no-store")
    , (mkHN "Content-Security-Policy", TE.encodeUtf8 siteMessageCsp)
    ]
    (BL.fromStrict (TE.encodeUtf8 (siteMessagePage root path)))

joinSegments :: [Text] -> Text
joinSegments = T.intercalate "/"

unsnocSegs :: [a] -> Maybe ([a], a)
unsnocSegs xs = case reverse xs of
  (lastOne : revPrefix) -> Just (reverse revPrefix, lastOne)
  []                    -> Nothing

handleFileStat :: ApiDeps -> Request -> IO Response
handleFileStat deps req = do
  if not (adFileExplorerEnabled deps)
    then pure (errJson status403 "file explorer disabled")
    else case parsePathQuery req of
        Nothing -> pure (errJson status400 "path is required")
        Just pathTxt
          | T.null pathTxt -> pure (errJson status400 "path is required")
          | otherwise -> case validateFilePath pathTxt of
              Left e -> pure (errJson status400 e)
              Right path -> do
                eStat <- feStatFile (adFileExplorer deps) path
                case eStat of
                  Left err -> pure (fileExplorerErrResponse err)
                  Right stat -> do
                    mBlocked <- checkBlockedPath deps path
                    case mBlocked of
                      Just resp -> pure resp
                      Nothing -> pure (jsonLBS status200 (A.encode (fileStatJson stat)))

handleFileManifest :: ApiDeps -> Request -> IO Response
handleFileManifest deps req = do
  if not (adFileExplorerEnabled deps)
    then pure (errJson status403 "file explorer disabled")
    else case parsePathQuery req of
        Nothing -> pure (errJson status400 "path is required")
        Just pathTxt
          | T.null pathTxt -> pure (errJson status400 "path is required")
          | otherwise -> case validateFilePath pathTxt of
              Left e -> pure (errJson status400 e)
              Right path -> do
                mBlocked <- checkBlockedPath deps path
                case mBlocked of
                  Just resp -> pure resp
                  Nothing -> do
                    eStat <- feStatFile (adFileExplorer deps) path
                    case eStat of
                      Left err -> pure (fileExplorerErrResponse err)
                      Right stat -> do
                        let chunkSize = adDownloadChunkBytes deps
                            size = fsSize stat
                            chunkCount = ceiling (fromIntegral size / fromIntegral chunkSize :: Double)
                            manifestJson = object
                              [ "path" .= fsPath stat
                              , "size" .= size
                              , "mtimeEpoch" .= fsMtimeEpoch stat
                              , "chunkSize" .= chunkSize
                              , "chunkCount" .= chunkCount
                              ]
                        if fromIntegral chunkSize * chunkCount < size
                          then pure (errJson status500 "inconsistent manifest: chunkSize * chunkCount < size")
                          else pure (jsonLBS status200 (A.encode manifestJson))

handleFileChunk :: ApiDeps -> Request -> IO Response
handleFileChunk deps req = do
  if not (adFileExplorerEnabled deps)
    then pure (errJson status403 "file explorer disabled")
    else case parsePathQuery req of
        Nothing -> pure (errJson status400 "path is required")
        Just pathTxt
          | T.null pathTxt -> pure (errJson status400 "path is required")
          | otherwise -> case validateFilePath pathTxt of
              Left e -> pure (errJson status400 e)
              Right path -> do
                mBlocked <- checkBlockedPath deps path
                case mBlocked of
                  Just resp -> pure resp
                  Nothing -> case parseChunkParams req of
                    Left e -> pure (errJson status400 e)
                    Right (index, reqSize, reqMtime) -> do
                      eStat <- feStatFile (adFileExplorer deps) path
                      case eStat of
                        Left err -> pure (fileExplorerErrResponse err)
                        Right stat1 -> do
                          let actualSize = fsSize stat1
                              actualMtime = fsMtimeEpoch stat1
                              chunkSize = adDownloadChunkBytes deps
                              chunkCount = if chunkSize <= 0
                                then 0
                                else ceiling (fromIntegral actualSize / fromIntegral chunkSize :: Double)
                          if actualSize /= reqSize || mtimeMismatch reqMtime actualMtime
                            then pure (errJson status409 "file changed (size or mtime mismatch)")
                            else if index < 0 || index >= chunkCount
                              then pure (errJson status416 "chunk index out of range")
                              else do
                                let offset = fromIntegral index * fromIntegral chunkSize
                                    len = min chunkSize (fromIntegral actualSize - fromIntegral offset)
                                eBytes <- feReadRange (adFileExplorer deps) path offset len
                                case eBytes of
                                  Left err -> pure (fileExplorerErrResponse err)
                                  Right bs -> do
                                    eStat2 <- feStatFile (adFileExplorer deps) path
                                    case eStat2 of
                                      Left err -> pure (fileExplorerErrResponse err)
                                      Right stat2 ->
                                        if fsSize stat2 /= actualSize || mtimeMismatch reqMtime (fsMtimeEpoch stat2)
                                          then pure (errJson status409 "file changed during read")
                                          else do
                                            let sha = sha256Hash bs
                                                basename = takeFileName path
                                                disposition = "attachment; filename=\"" <> basename <> "\""
                                                hdrs =
                                                  [ (mkHN "Content-Type", "application/octet-stream")
                                                  , (mkHN "X-Content-Type-Options", "nosniff")
                                                  , (mkHN "Content-Disposition", BC.pack disposition)
                                                  , (mkHN "Cache-Control", "no-store")
                                                  , (mkHN "X-Chunk-SHA256", sha)
                                                  , (mkHN "X-Chunk-Index", BC.pack (show index))
                                                  , (mkHN "X-Chunk-ChunkSize", BC.pack (show len))
                                                  , (mkHN "Content-Length", BC.pack (show (BS.length bs)))
                                                  ]
                                            pure (responseLBS status200 hdrs (BL.fromStrict bs))

mtimeMismatch :: Maybe Integer -> Maybe Integer -> Bool
mtimeMismatch reqMtime actualMtime = case (reqMtime, actualMtime) of
  (Nothing, _) -> False
  (Just _, Nothing) -> True
  (Just r, Just a) -> r /= a

parseChunkParams :: Request -> Either Text (Int, Integer, Maybe Integer)
parseChunkParams req = do
  index <- case lookupInt "index" req of
    Just i -> Right i
    Nothing -> Left "index is required"
  size <- case lookupInt64 "size" req of
    Just s -> Right s
    Nothing -> Left "size is required"
  let mtime = lookupInt64 "mtime" req
  pure (index, size, mtime)

lookupInt :: Text -> Request -> Maybe Int
lookupInt key req =
  case lookup (TE.encodeUtf8 key) (queryString req) of
    Just (Just bs) -> readMaybe (BC.unpack bs)
    _ -> Nothing

lookupInt64 :: Text -> Request -> Maybe Integer
lookupInt64 key req =
  case lookup (TE.encodeUtf8 key) (queryString req) of
    Just (Just bs) -> readMaybe (BC.unpack bs)
    _ -> Nothing

fileStatJson :: FileStat -> Value
fileStatJson stat = object
  [ "path" .= fsPath stat
  , "size" .= fsSize stat
  , "mtimeEpoch" .= fsMtimeEpoch stat
  ]

checkBlockedPath :: ApiDeps -> FilePath -> IO (Maybe Response)
checkBlockedPath deps path =
  if adDownloadAllowBlocked deps
    then pure Nothing
    else do
      eCanon <- feCanonicalize (adFileExplorer deps) path
      case eCanon of
        Left (FeExec _) -> pure (Just (errJson status502 "execution machine unreachable"))
        Left err        -> pure (Just (fileExplorerErrResponse err))
        Right canon -> case blockedSegment canon of
          -- Fast path: the overwhelming majority of paths carry no blocked
          -- segment, so do not spend a canonicalization on the exemption root.
          Nothing -> pure Nothing
          Just _ -> do
            allowed <- isUnderWorkdirsRoot deps canon
            pure (if allowed then Nothing else Just (errJson status403 "blocked_path"))

unlessBlocked :: ApiDeps -> FilePath -> IO Response -> IO Response
unlessBlocked deps path act = checkBlockedPath deps path >>= maybe act pure

-- | Whether a canonical path sits inside the harness's per-session workdir
-- cache. The root is canonicalized through the same file-explorer handle as
-- the candidate (local or remote) so @\/tmp@ vs @\/private\/tmp@ style
-- differences do not defeat the prefix test. When the root cannot be
-- canonicalized (e.g. it does not exist yet) the exemption does not apply.
isUnderWorkdirsRoot :: ApiDeps -> FilePath -> IO Bool
isUnderWorkdirsRoot deps canon = do
  eRoot <- feCanonicalize (adFileExplorer deps) (workdirsRoot (adPaths deps))
  pure $ case eRoot of
    Left _ -> False
    Right root -> splitDirectories root `isPrefixOf` splitDirectories canon

fileExplorerErrResponse :: FileExplorerErr -> Response
fileExplorerErrResponse = \case
  FeNotFound -> errJson status404 "path not found"
  FeIsDirectory -> errJson status400 "path is a directory"
  FeNotADirectory -> errJson status400 "path is not a directory"
  FePermissionDenied -> errJson status403 "permission denied"
  FeIo msg -> errJson status500 ("I/O error: " <> msg)
  FeExec msg -> errJson status500 ("exec error: " <> msg)
  FeTruncated -> errJson status500 "output truncated"
  FeTooLarge -> errJson status413 "file exceeds the preview size limit"
  FeDisabled -> errJson status403 "file explorer disabled (gateway is not loopback)"

fileListingJson :: FileListing -> Value
fileListingJson listing = object
  [ "path" .= flPath listing
  , "entries" .= map fileEntryJson (flEntries listing)
  , "truncated" .= flTruncated listing
  , "warning" .= flWarning listing
  ]

fileEntryJson :: FileEntry -> Value
fileEntryJson entry = object
  [ "name" .= feName entry
  , "isDir" .= feIsDir entry
  , "isSymlink" .= feIsSymlink entry
  , "size" .= feSize entry
  , "mtime" .= feMtime entry
  ]

fileContentJson :: FileContent -> Value
fileContentJson content = object
  [ "path" .= fcPath content
  , "content" .= fcContent content
  , "truncated" .= fcTruncated content
  , "linesRead" .= fcLinesRead content
  , "isBinary" .= fcIsBinary content
  ]

parseConsent :: A.Value -> Maybe Bool
parseConsent (A.Object o) = case KeyMap.lookup (Key.fromText "consent_confirmed") o of
  Just (A.Bool b) -> Just b
  _               -> Nothing
parseConsent _ = Nothing

parseIndex :: Text -> Maybe TabIndex
parseIndex t =
  case decimal t of
    Right (n, rest) | T.null rest, n >= 0 ->
      case mkTabIndex n of
        Right idx -> Just idx
        Left _    -> Nothing
    _ -> Nothing

tabRefAt :: TabsHandle -> TabIndex -> IO (Maybe TabRef)
tabRefAt h idx = do
  tl <- snapshotTabs h
  pure (tRef <$> lookupTab tl idx)

handleTranscript :: ApiDeps -> Text -> Request -> IO Response
handleTranscript deps sidTxt req =
  case mkSessionId sidTxt of
    Left _  -> pure (jsonLBS status200 (A.encode ([] :: [Value])))
    Right sid -> do
      let paths = srPaths (adSessionRuntime deps)
      active <- readIORef (srActive (adSessionRuntime deps))
      mOwn <- readSessionMeta paths sid
      let activeModel = maybe (smModel active) smModel mOwn
          activeCreated = maybe (smCreatedAt active) smCreatedAt mOwn
      tReadStart <- getCurrentTime
      let mLimit = parseLimitQuery req
      globalLogIO DebugS $ ls $ "[http] handleTranscript: mLimit=" <> show mLimit
      (entries, tt0) <- readTranscriptEntriesTimed paths activeModel (showIso activeCreated) sid (limitFromMaybe mLimit)
      tEncStart <- getCurrentTime
      let totalCount = ttEntryCount tt0
          hasMore = case mLimit of
            Just n  -> n < totalCount
            Nothing -> False
          shown = case parseNatQuery "preview_bytes" req >>= clampPreviewBytes of
            Just n  -> map (previewEntry n) entries
            Nothing -> entries
          body = A.encode shown
      tEncEnd <- getCurrentTime
      let tt = setEncodeMs (msDiff tEncStart tEncEnd) (msDiff tReadStart tEncEnd) tt0
          timingHeader = (mkHN "Server-Timing", renderServerTiming tt)
          hasMoreHdr = (mkHN "X-Has-More", if hasMore then "true" else "false")
          totalCountHdr = (mkHN "X-Total-Count", BC.pack (show totalCount))
      pure (responseLBS status200 [jsonHeader, timingHeader, hasMoreHdr, totalCountHdr] body)
  where
    msDiff a b = round (realToFrac (b `diffUTCTime` a) * 1000 :: Double)

handleToolResultSlice :: ApiDeps -> Text -> Request -> IO Response
handleToolResultSlice deps sidTxt req =
  case (mkSessionId sidTxt, mEntry, num "block", num "part", num "offset") of
    (Left _, _, _, _, _) -> pure (errJsonCode status404 ErrSessionNotFound "session not found")
    (Right sid, Just entryId, Just blockN, Just partN, Just offset) -> do
      let paths = srPaths (adSessionRuntime deps)
          readPart = do
            active <- readIORef (srActive (adSessionRuntime deps))
            mOwn <- readSessionMeta paths sid
            let model = maybe (smModel active) smModel mOwn
                created = maybe (smCreatedAt active) smCreatedAt mOwn
            (entries, _) <- readTranscriptEntriesTimed paths model (showIso created) sid ReadAll
            pure (listToMaybe [ e | e <- entries, entryIdOf e == Just entryId ] >>= toolResultText blockN partN)
      files <- sessionTranscriptDir paths sid
      size <- sum <$> mapM fileSizeOr0
        [stfConversation files, stfEntries files, stfLegacy files]
      found <- case adPartCache deps of
        Just cache -> cachedPart cache (PartKey sidTxt entryId blockN partN size) readPart
        Nothing -> readPart
      pure $ case found of
        Nothing -> errJson status404 "tool result not found"
        Just t -> case slicePart offset limit t of
          Left e -> errJson status400 e
          Right sl -> jsonOk (object
            [ "text" .= sliceText sl
            , "offset" .= sliceOffset sl
            , "nextOffset" .= sliceNext sl
            , "totalBytes" .= sliceTotal sl
            ])
    _ -> pure (errJson status400 "entry, block, part and offset are required")
  where
    num key = parseNatQuery key req
    limit = maybe maxSliceBytes (max 1 . min maxSliceBytes) (num "limit")
    mEntry = case lookup "entry" (queryString req) of
      Just (Just bs) | not (BS.null bs), BS.length bs <= 128 -> either (const Nothing) Just (TE.decodeUtf8' bs)
      _ -> Nothing
    fileSizeOr0 path = do
      exists <- doesFileExist path
      if exists then getFileSize path else pure 0
    entryIdOf = \case
      Object o | Just (String i) <- KeyMap.lookup "id" o -> Just i
      _ -> Nothing

handleToolOutputSlice :: ApiDeps -> Text -> Request -> IO Response
handleToolOutputSlice deps sidTxt req =
  case mkSessionId sidTxt of
    Left _ -> pure (errJsonCode status404 ErrSessionNotFound "session not found")
    Right sid -> case mFile of
      Nothing -> pure (errJson status400 "file must be a log name such as 000008.log")
      Just file -> do
        let paths = srPaths (adSessionRuntime deps)
        dir <- sessionReadDir paths sid
        let logDir = dir </> "tool-output"
            path = logDir </> T.unpack file
        exists <- doesFileExist path
        if not exists
          then pure (errJson status404 "tool output not found")
          else do
            eChecked <- try @IOException $ do
              cd <- canonicalizePath logDir
              cp <- canonicalizePath path
              pure (T.pack (cd <> "/") `T.isPrefixOf` T.pack cp)
            case eChecked of
              Left _ -> pure (errJson status404 "tool output not found")
              Right False -> pure (errJson status404 "tool output not found")
              Right True -> do
                bytes <- BS.readFile path
                let txt = TE.decodeUtf8Lenient bytes
                case slicePart offset limit txt of
                  Left e -> pure (errJson status400 e)
                  Right sl -> pure (jsonOk (object
                    [ "text" .= sliceText sl
                    , "offset" .= sliceOffset sl
                    , "nextOffset" .= sliceNext sl
                    , "totalBytes" .= sliceTotal sl
                    ]))
  where
    limit = maybe maxSliceBytes (max 1 . min maxSliceBytes) (parseNatQuery "limit" req)
    offset = fromMaybe 0 (parseNatQuery "offset" req)
    mFile = case lookup "file" (queryString req) of
      Just (Just bs) | not (BS.null bs), BS.length bs <= 32 ->
        case TE.decodeUtf8' bs of
          Right t | isLogFileName t -> Just t
          _ -> Nothing
      _ -> Nothing

parseNatQuery :: ByteString -> Request -> Maybe Int
parseNatQuery key req = case lookup key (queryString req) of
  Just (Just bs) | not (BS.null bs), BS.length bs <= 12, BC.all (`elem` ['0' .. '9']) bs -> readMaybe (BC.unpack bs)
  _ -> Nothing

parseLimitQuery :: Request -> Maybe Int
parseLimitQuery req =
  case lookup "limit" (queryString req) of
    Just (Just bs) -> case readMaybe (BC.unpack bs) of
      Just n  -> Just (max 0 (min n 1000))
      Nothing -> Nothing
    _ -> Nothing

handleListQuestions :: ApiDeps -> Text -> IO Response
handleListQuestions deps sidTxt =
  case mkSessionId sidTxt of
    Left _ -> pure (jsonLBS status200 (A.encode ([] :: [Value])))
    Right sid -> case adSend deps of
      Nothing -> pure (jsonLBS status200 (A.encode ([] :: [Value])))
      Just sendDeps -> do
        pending <- pendingForSession (sdAskReply sendDeps) sid
        let vals = map questionJson pending
        pure (jsonLBS status200 (A.encode vals))

questionJson :: PendingQuestionInfo -> Value
questionJson info =
  let base = [ "id" .= askIdText (pqiId info)
             , "kind" .= pqiKind info
             , "question" .= pqiQuestion info
             , "createdAt" .= pqiCreatedAt info
             ]
      withMeta = case pqiMeta info of
        Nothing -> base
        Just m  -> base ++ ["meta" .= m]
      withOptions = case pqiOptions info of
        [] -> withMeta
        os -> withMeta ++ ["options" .= os]
  in object withOptions

handleSubagentStop :: ApiDeps -> SessionId -> SessionId -> IO Response
handleSubagentStop deps parentSid childSid = do
  let paths = srPaths (adSessionRuntime deps)
  listing <- subagentListing paths parentSid
  if not (any ((== childSid) . srRunChild) (slRows listing))
    then pure (errJson status404 "no such sub-agent under this session")
    else do
      now <- getCurrentTime
      case adSend deps of
        Nothing -> pure (jsonOk (object ["stopped" .= True, "cascaded" .= (0 :: Int)]))
        Just sendDeps -> do
          insts <- listAgents (bRuntime (sdBackends sendDeps))
          let mine = [i | i <- insts, aiSession i == childSid]
          let stopOne = void . stopAgent (bRuntime (sdBackends sendDeps)) . aiSubagentId
          mapM_ stopOne mine
          cancelled <- cancelRunsForParent
            (bRunRecords (sdBackends sendDeps)) childSid now "stopped"
          pure (jsonOk (object
            [ "stopped" .= True
            , "cascaded" .= length cancelled
            ]))

handleSubagentAgain :: ApiDeps -> SessionId -> SessionId -> IO Response
handleSubagentAgain deps parentSid childSid = do
  let paths = srPaths (adSessionRuntime deps)
  listing <- subagentListing paths parentSid
  case [ r | r <- slRows listing, srRunChild r == childSid ] of
    [] -> pure (errJson status404 "no such sub-agent under this session")
    (row : _) -> do
      mGoal <- goalOfChild paths parentSid childSid
      case mGoal of
        Nothing -> pure (errJson status409
          "this run recorded no goal (it predates goal capture), so it cannot be sent again")
        Just goal -> case adSend deps of
          Nothing -> pure (errJson status503 "spawning is unavailable")
          Just sendDeps -> do
            r <- sendSubagentAgain sendDeps parentSid (srRunAgent row) goal
            pure $ case r of
              Left err -> errJson status400 err
              Right () -> jsonOk (object
                [ "sentAgain" .= True
                , "agent" .= srRunAgent row
                ])

goalOfChild :: SealPaths -> SessionId -> SessionId -> IO (Maybe Text)
goalOfChild paths parentSid childSid = do
  loc <- locateSession paths parentSid
  case loc of
    Located pdir -> do
      mRec <- readAgentRecord (pdir </> "agents" </> T.unpack (sessionIdText childSid))
      pure (mRec >>= arGoal)
    _ -> pure Nothing

handleSessionSubagents :: ApiDeps -> SessionId -> IO Response
handleSessionSubagents deps sid = do
  let paths = srPaths (adSessionRuntime deps)
  exists <- doesFileExist (sessionMetaPath paths sid)
  if not exists
    then pure (errJsonCode status404 ErrSessionNotFound "session not found")
    else do
      listing <- subagentListing paths sid
      liveStates <- case adSend deps of
        Nothing -> pure []
        Just sendDeps -> do
          insts <- listAgents (bRuntime (sdBackends sendDeps))
          pure [ (aiSession i, aiStatus i) | i <- insts ]
      pure (jsonOk (object
        [ "agents" .= map (subagentRowJson (Map.fromList liveStates)) (slRows listing)
        , "truncated" .= slTruncated listing
        ]))

subagentRowJson :: Map.Map SessionId AgentStatus -> SubagentRow -> Value
subagentRowJson liveStates r = object
  [ "agent" .= srRunAgent r
  , "provider" .= srRunProvider r
  , "model" .= srRunModel r
  , "childSession" .= sessionIdText (srRunChild r)
  , "parentSession" .= sessionIdText (srRunParent r)
  , "depth" .= srRunDepth r
  , "state" .= stateWord r
  , "startedAt" .= srRunStartedAt r
  , "endedAt" .= srRunEndedAt r
  , "cause" .= srRunCause r
  , "activity" .= fmap activityJson (srRunActivity r)
  , "transcript" .= (if srRunTranscript r then ("available" :: Text) else "missing")
  ]
  where
    stateWord :: SubagentRow -> Text
    stateWord row = case (srRunEndedAt row, Map.lookup (srRunChild row) liveStates) of
      (Just _, _)        -> settledWord (srRunState row)
      (Nothing, Just st) -> liveWord st
      (Nothing, Nothing) -> settledWord (srRunState row)
    settledWord :: AgentState -> Text
    settledWord = \case
      AgentStarting -> "starting"
      AgentRunning  -> "running"
      AgentDone     -> "done"
      AgentFailed   -> "failed"
      AgentStopped  -> "stopped"
    liveWord :: AgentStatus -> Text
    liveWord = \case
      Starting    -> "starting"
      Running     -> "running"
      Idle        -> "running"
      Stopped     -> "stopped"
      Interrupted -> "stopped"
      Crashed _   -> "failed"

activityJson :: Activity -> Value
activityJson a = object ["tool" .= aTool a, "line" .= aLine a]

handleSessionState :: ApiDeps -> SessionId -> IO Response
handleSessionState deps sid = do
  let paths = srPaths (adSessionRuntime deps)
  exists <- doesFileExist (sessionMetaPath paths sid)
  if not exists
    then pure (jsonLBS status404 (A.encode (apiErrorJson ErrSessionNotFound "session not found")))
    else do
      background <- case adSend deps of
        Just sendDeps -> do
          insts <- listAgents (bRuntime (sdBackends sendDeps))
          pure (length [ () | i <- insts, aiParentSession i == sid, not (aiPeer i), aiStatus i `elem` [Starting, Running] ])
        Nothing -> pure 0
      let questionsNow = maybe (pure []) (\sd -> pendingForSession (sdAskReply sd) sid) (adSend deps)
          readState broker n = do
            turns <- liveTurns broker sid
            live <- readLiveReply broker sid
            qs <- questionsNow
            pure (n, listToMaybe turns, live, qs)
      (n, mTurn, mLive, qs) <- case adBroker deps of
        Just broker -> withSessionSendLock broker sid (readState broker)
        Nothing -> (0, Nothing, Nothing,) <$> questionsNow
      let turnState t
            | _liveTurn_phase t == TurnRunning && not (null qs) = "waiting_for_answer"
            | otherwise = turnPhaseText (_liveTurn_phase t)
          turnJson t = object
            [ "turnId" .= _liveTurn_id t
            , "kind" .= ("user" :: Text)
            , "state" .= turnState t
            , "startedAt" .= _liveTurn_startedAt t
            ]
          liveJson r = object
            [ "responseId" .= _liveReply_responseId r
            , "turnId" .= _liveReply_turnId r
            , "rev" .= _liveReply_rev r
            , "text" .= _liveReply_text r
            ]
      pure (jsonOk (object
        [ "sessionId" .= sessionIdText sid
        , "bootId" .= fmap sbBootId (adBroker deps)
        , "seq" .= (n :: Int)
        , "turn" .= fmap turnJson mTurn
        , "live" .= fmap liveJson mLive
        , "questions" .= map questionJson qs
        , "queue" .= A.Null
        , "backgroundAgents" .= background
        ]))

agentInfoJson :: Maybe Text -> AgentDef -> Value
agentInfoJson mDefaultId d = A.object
  [ "name" .= agentDefIdText (adId d)
  , "isDefault" .= (Just (agentDefIdText (adId d)) == mDefaultId)
  , "id" .= agentDefIdText (adId d)
  , "displayName" .= adName d
  , "provider" .= adProvider d
  , "model" .= adModel d
  , "system" .= adSystem d
  , "tools" .= allowListToValue (adTools d)
  , "group" .= adGroup d
  , "created_at" .= adCreatedAt d
  , "updated_at" .= adUpdatedAt d
  , "session" .= adSession d
  ]

allowListToValue :: AllowList OpName -> Value
allowListToValue AllowAll       = String "all"
allowListToValue (AllowOnly xs) = A.toJSON (map unOpNameText (Set.toList xs))
  where unOpNameText (OpName t) = t

allowListFromValue :: Value -> AllowList OpName
allowListFromValue (String "all") = AllowAll
allowListFromValue (A.Array xs)   = AllowOnly (Set.fromList [ OpName t | String t <- V.toList xs ])
allowListFromValue _               = AllowAll

skillInfoJson :: Skill -> Value
skillInfoJson = withVersion . skillFieldsJson

skillFieldsJson :: Skill -> Value
skillFieldsJson s = A.object
  [ "id" .= skillIdText (skId s)
  , "description" .= skDescription s
  , "group" .= skGroup s
  , "body" .= skBody s
  , "created_at" .= skCreatedAt s
  , "updated_at" .= skUpdatedAt s
  , "session" .= skSession s
  ]

jsonCreated :: Value -> Response
jsonCreated v = responseLBS status201 [jsonHeader] (A.encode v)

providerInfoJson
  :: RuntimeConfig -> Set.Set Text -> Maybe OllamaReadiness -> KnownProvider -> Value
providerInfoJson cfg cfgSet mReadiness p =
  object $
    [ "name" .= providerLabel p
    , "configured" .= Set.member (providerLabel p) cfgSet
    , "models" .= providerModels cfg (providerLabel p)
    ]
    <> readinessFields mReadiness (p == OllamaProvider) SnakeCaseKeys

data ReadinessKeyCasing = SnakeCaseKeys | CamelCaseKeys

readinessFields :: Maybe OllamaReadiness -> Bool -> ReadinessKeyCasing -> [Pair]
readinessFields mReadiness isOllama casing = case mReadiness of
  Just st | isOllama ->
    [ Key.fromText "readiness" .= readinessWire st
    ] <> case st of
      RdReady count -> [ Key.fromText (countKey casing) .= count ]
      _             -> []
  _ -> []
  where
    countKey SnakeCaseKeys = "readiness_models"
    countKey CamelCaseKeys = "readinessModels"

providerTested :: ApiDeps -> Either FailureCause () -> IO ()
providerTested deps result = for_ (adHealth deps) $ \h -> do
  now <- getCurrentTime
  for_ (either (`providerOutcomeOf` now) (const (Just (ProviderAnswered now))) result)
    (_healthDeps_providerTested h)

handleProvidersAll :: ApiDeps -> IO Response
handleProvidersAll deps = do
  let cfgPath = srConfigPath (adSessionRuntime deps)
  withReadableConfig cfgPath $ \cfg -> do
    mh <- readIORef (vrHandleRef (adVault deps))
    let readinessFor n = do
          r <- adOllamaReadiness deps n
          pure (if resolvedKind cfg n == Just OllamaProvider then Just r else Nothing)
    details <- mapM (\kp -> case providerLabel kp of
                       lbl -> do
                         r <- readinessFor lbl
                         providerDetailJson cfg mh r kp) knownProviders
    custom <- mapM (\name -> do
                      r <- readinessFor name
                      customProviderDetailJson cfg mh r name) (customProviderNames cfg)
    listed <- lmRecall (sdListedModels (adSetup deps))
    pure (jsonLBS status200 (A.encode (map (withListed listed) (details <> custom))))

withListed :: Map.Map Text Listed -> Value -> Value
withListed listed = \case
  Object o
    | Just (String name) <- KeyMap.lookup "name" o
    , Just l <- Map.lookup name listed ->
        Object (KeyMap.insert "listedModels" (A.toJSON (_listed_names l))
          (KeyMap.insert "listedAt" (A.toJSON (_listed_at l)) o))
  v -> v

providerDetailJson
  :: RuntimeConfig -> Maybe VaultHandle -> Maybe OllamaReadiness
  -> KnownProvider -> IO Value
providerDetailJson cfg mh mReadiness kp =
  providerDetailJsonFor cfg mh mReadiness lbl lbl
  where
    lbl = providerLabel kp

customProviderDetailJson
  :: RuntimeConfig -> Maybe VaultHandle -> Maybe OllamaReadiness -> Text -> IO Value
customProviderDetailJson cfg mh mReadiness name =
  providerDetailJsonFor cfg mh mReadiness name (kindLabel cfg name)

providerDetailJsonFor
  :: RuntimeConfig -> Maybe VaultHandle -> Maybe OllamaReadiness
  -> Text -> Text -> IO Value
providerDetailJsonFor cfg mh mReadiness name typeId = do
  authStatus <- providerAuthStatusByName mh cfg name
  let isDef = rcDefaultProvider cfg == Just name
      dModel = providerDefaultModel cfg name
      bUrl = providerBaseUrl cfg name
      models = providerModels cfg name
      builtIn = parseProvider name
      requiresBaseUrl = maybe True providerRequiresBaseUrl builtIn
      requiresName = maybe True providerRequiresName builtIn
  pure $ object $
    [ "name" .= name
    , "type" .= typeId
    , "isDefault" .= isDef
    , "defaultModel" .= dModel
    , "models" .= models
    , "baseUrl" .= bUrl
    , "authStatus" .= authStatus
    , "requiresBaseUrl" .= requiresBaseUrl
    , "requiresName" .= requiresName
    ]
    <> readinessFields mReadiness (resolvedKind cfg name == Just OllamaProvider) CamelCaseKeys

providerAuthStatusByName :: Maybe VaultHandle -> RuntimeConfig -> Text -> IO Text
providerAuthStatusByName mh cfg name = case parseProvider name of
  Just kp -> providerAuthStatus mh cfg kp
  Nothing -> case instanceKind cfg name of
    Left _ -> pure "none"
    Right OllamaProvider -> instanceAuthStatus mh cfg name
    Right _ -> case mh of
      Nothing -> pure "none"
      Just vh -> probeVault vh (vaultKeyNameForName name)
  where
    instanceAuthStatus mvh c n = do
      let isCloud = case providerBaseUrl c n of
            Just u  -> hostKindFor u == OhCloud
            Nothing -> False
      case mvh of
        Nothing -> pure (if isCloud then "none" else "keyless")
        Just vh -> do
          eKey <- vhGet vh (vaultKeyNameForName n)
          case eKey of
            Right _ -> pure "api-key"
            Left VaultLocked -> pure "vault-locked"
            Left _ -> pure (if isCloud then "none" else "keyless")

providerAuthStatus :: Maybe VaultHandle -> RuntimeConfig -> KnownProvider -> IO Text
providerAuthStatus mh cfg kp = case kp of
  OllamaProvider -> do
    let baseUrl = fromMaybe defaultOllamaBaseUrl (providerBaseUrl cfg "ollama")
    if not (ollamaNeedsKey baseUrl)
      then pure "keyless"
      else case mh of
        Nothing   -> pure "none"
        Just vh   -> probeVault vh (vaultKeyName OllamaProvider)
  AnthropicProvider -> case mh of
    Nothing   -> pure "none"
    Just vh   -> do
      eOAuth <- vhGet vh anthropicOAuthKey
      case eOAuth of
        Right _         -> pure "oauth"
        Left VaultLocked -> pure "vault-locked"
        Left _           -> probeVault vh (vaultKeyName AnthropicProvider)
  OpenRouterProvider -> case mh of
    Nothing   -> pure "none"
    Just vh   -> probeVault vh (vaultKeyName OpenRouterProvider)
  OllamaCloudProvider -> case mh of
    Nothing   -> pure "none"
    Just vh   -> probeVault vh (vaultKeyName OllamaCloudProvider)
  OpenAIProvider -> case mh of
    Nothing   -> pure "none"
    Just vh   -> probeVault vh (vaultKeyName OpenAIProvider)
  OpenAICompatibleProvider -> case mh of
    Nothing   -> pure "none"
    Just vh   -> probeVault vh (vaultKeyName OpenAICompatibleProvider)

probeVault :: VaultHandle -> Text -> IO Text
probeVault vh key = do
  r <- vhGet vh key
  pure $ case r of
    Right _                   -> "api-key"
    Left VaultLocked          -> "vault-locked"
    Left (VaultKeyNotFound _) -> "none"
    Left _                    -> "none"

handleProviderCreate :: ApiDeps -> BL.ByteString -> IO Response
handleProviderCreate deps body =
  case A.decode body :: Maybe A.Value of
    Nothing -> pure (errJson status400 "invalid JSON body")
    Just v  -> case parseMaybe (withObject "provider" (.: "name")) v of
      Nothing -> pure (errJson status400 "name is required")
      Just name | T.null name -> pure (errJson status400 "name must not be empty")
                | otherwise -> do
        let mType = parseMaybe (withObject "provider" (.: "type")) v
            mApiKey = parseMaybe (withObject "provider" (.: "api_key")) v
            mBaseUrl = parseMaybe (withObject "provider" (.: "base_url")) v
            mDefaultModel = parseMaybe (withObject "provider" (.: "default_model")) v
            mModels = parseMaybe (withObject "provider" (.: "models")) v :: Maybe [Text]
            cfgPath = srConfigPath (adSessionRuntime deps)
        withReadableConfig cfgPath $ \cfg0 -> case resolveCreateTarget cfg0 name mType mBaseUrl of
          Left (status, msg) -> pure (errJson status msg)
          Right (lbl, typeId, vKey, defModel) -> do
            vaultResult <- storeProviderKey deps vKey mApiKey
            case vaultResult of
              Left r -> pure r
              Right () -> do
                let isOllamaInstance = typeId == "ollama"
                    seedCfg :: RuntimeConfig -> RuntimeConfig
                    seedCfg cfg1 =
                      let cfg2 = cfg1 { rcDefaultProvider = rcDefaultProvider cfg1 <|> Just lbl }
                          cfg3 = upsertProvider lbl (\p -> if isOllamaInstance || isJust (pcDefaultModel p)
                                                              then p
                                                              else p { pcDefaultModel = Just (let ModelId t = defModel in t) }) cfg2
                          cfg4 = case mBaseUrl of
                            Just u | not (T.null u) -> upsertProvider lbl (\p -> p { pcBaseUrl = Just u }) cfg3
                            _ -> cfg3
                          cfg5 = case mDefaultModel of
                            Just dm | not (T.null dm) -> upsertProvider lbl (\p -> p { pcDefaultModel = Just dm }) cfg4
                            _ -> cfg4
                          cfg6 = case mModels of
                            Just ms -> upsertProvider lbl (\p -> p { pcModels = Just (normalizeModels ms) }) cfg5
                            _ -> cfg5
                          cfg7 = if isOllamaInstance
                                   then upsertProvider lbl (\p -> p { pcProviderType = Just "ollama" }) cfg6
                                   else cfg6
                      in cfg7
                eRes <- updateRuntimeConfig cfgPath seedCfg
                case eRes of
                  Left e -> pure (errJson status500 e)
                  Right _ -> do
                    eCfg <- loadRuntimeConfig cfgPath
                    let cfg = fromRight defaultRuntimeConfig eCfg
                    mh <- readIORef (vrHandleRef (adVault deps))
                    readiness <- adOllamaReadiness deps lbl
                    detail <- providerDetailJsonFor cfg mh (Just readiness) lbl typeId
                    pure (jsonLBS status201 (A.encode detail))

normalizeModels :: [Text] -> [Text]
normalizeModels = filter (not . T.null) . map T.strip

resolveCreateTarget
  :: RuntimeConfig -> Text -> Maybe Text -> Maybe Text
  -> Either (Status, Text) (Text, Text, Text, ModelId)
resolveCreateTarget cfg name mType mBaseUrl = case parseProvider name of
  Just kp
    | maybe False (/= providerLabel kp) mType ->
        Left (status400, "provider type does not match name: " <> name)
    | otherwise ->
        Right (providerLabel kp, providerLabel kp, vaultKeyName kp, defaultModelFor kp)
  Nothing
    | mType /= Just "openai-compatible" && mType /= Just "ollama" ->
        Left (status400, "unknown provider: " <> name)
    | otherwise -> case validateProviderName name of
        Left e -> Left (status400, e)
        Right ()
          | Map.member name (rcProviders cfg) ->
              Left (status409, "provider already exists: " <> name)
          | maybe True (T.null . T.strip) mBaseUrl ->
              Left (status400, "base_url is required for an OpenAI-compatible provider")
          | mType == Just "ollama" ->
              Right ( name, "ollama", vaultKeyNameForName name
                    , defaultModelFor OllamaProvider )
          | otherwise ->
              Right ( name, "openai-compatible", vaultKeyNameForName name
                    , defaultModelFor OpenAICompatibleProvider )

resolveExistingTarget :: RuntimeConfig -> Text -> Maybe (Text, Text, Text)
resolveExistingTarget cfg name = case parseProvider name of
  Just kp -> Just (providerLabel kp, providerLabel kp, vaultKeyName kp)
  Nothing
    | name `elem` customProviderNames cfg ->
        Just (name, kindLabel cfg name, vaultKeyNameForName name)
    | otherwise -> Nothing

storeProviderKey :: ApiDeps -> Text -> Maybe Text -> IO (Either Response ())
storeProviderKey deps vKey mApiKey = case mApiKey of
  Just key | not (T.null key) -> do
    mh <- readIORef (vrHandleRef (adVault deps))
    case mh of
      Nothing -> Left <$> vaultNotOpenJson deps
      Just vh -> do
        r <- vhPut vh vKey (TE.encodeUtf8 key)
        pure $ case r of
          Left e  -> Left (vaultErrJson e)
          Right _ -> Right ()
  _ -> pure (Right ())

vaultNotOpenJson :: ApiDeps -> IO Response
vaultNotOpenJson deps = do
  sec <- readSecurityConfigOr deps
  let path = maybe (vaultFilePath (adPaths deps)) T.unpack (scVaultPath sec)
  exists <- doesFileExist path
  pure $ responseLBS status500 [jsonHeader] $ A.encode $ object
    [ "error" .= ("vault not configured \x2014 run /vault setup" :: Text)
    , "code" .= ErrVaultNotOpen
    , "state" .= (if exists then "locked" else "missing" :: Text)
    ]

handleProviderUpdate :: ApiDeps -> Text -> BL.ByteString -> IO Response
handleProviderUpdate deps name body = do
  let cfgPath = srConfigPath (adSessionRuntime deps)
  withReadableConfig cfgPath $ \cfg0 -> case resolveExistingTarget cfg0 name of
    Nothing -> pure (errJson status400 ("unknown provider: " <> name))
    Just (lbl, typeId, vKey) -> case A.decode body :: Maybe A.Value of
      Nothing -> pure (errJson status400 "invalid JSON body")
      Just v  -> do
        let mApiKey = parseMaybe (withObject "provider" (.: "api_key")) v
            mBaseUrl = parseMaybe (withObject "provider" (.: "base_url")) v
            mDefaultModel = parseMaybe (withObject "provider" (.: "default_model")) v
            mModels = parseMaybe (withObject "provider" (.: "models")) v :: Maybe [Text]
        vaultResult <- storeProviderKey deps vKey mApiKey
        case vaultResult of
          Left r -> pure r
          Right () -> do
            let updateCfg :: RuntimeConfig -> RuntimeConfig
                updateCfg cfg =
                  let cfg1 = case mBaseUrl of
                        Just u | not (T.null u) -> upsertProvider lbl (\p -> p { pcBaseUrl = Just u }) cfg
                        Just _ | isJust (parseProvider name) -> upsertProvider lbl (\p -> p { pcBaseUrl = Nothing }) cfg
                        _ -> cfg
                      cfg2 = case mDefaultModel of
                        Just dm | not (T.null dm) -> upsertProvider lbl (\p -> p { pcDefaultModel = Just dm }) cfg1
                        _ -> cfg1
                      cfg3 = case mModels of
                        Just ms -> upsertProvider lbl (\p -> p { pcModels = Just (normalizeModels ms) }) cfg2
                        _ -> cfg2
                  in cfg3
            eRes <- updateRuntimeConfig cfgPath updateCfg
            case eRes of
              Left e -> pure (errJson status500 e)
              Right _ -> do
                eCfg <- loadRuntimeConfig cfgPath
                let cfg = fromRight defaultRuntimeConfig eCfg
                mh <- readIORef (vrHandleRef (adVault deps))
                readiness <- adOllamaReadiness deps lbl
                detail <- providerDetailJsonFor cfg mh (Just readiness) lbl typeId
                pure (jsonOk detail)

handleProviderDelete :: ApiDeps -> Text -> IO Response
handleProviderDelete deps name = do
  let cfgPath = srConfigPath (adSessionRuntime deps)
  withReadableConfig cfgPath $ \cfg0 -> case resolveExistingTarget cfg0 name of
    Nothing -> pure (errJson status400 ("unknown provider: " <> name))
    Just (lbl, _typeId, vKey) -> do
      mh <- readIORef (vrHandleRef (adVault deps))
      case mh of
        Nothing -> pure (errJson status500 "vault not configured \x2014 run /vault setup")
        Just vh -> do
          let keys = vKey : [ anthropicOAuthKey | parseProvider name == Just AnthropicProvider ]
          removed <- removeVaultKeys vh keys
          let isCustom = isNothing (parseProvider name)
              resetsSection = isCustom || parseProvider name == Just OllamaProvider
              removeSection c = if resetsSection then deleteProvider lbl c else c
          case removed of
           Left ve -> pure (vaultErrJsonWith ve "the provider's key could not be removed from the vault; nothing was changed")
           Right () -> if resetsSection || rcDefaultProvider cfg0 == Just lbl
            then do
              eSaved <- updateRuntimeConfig cfgPath $ \c ->
                let c1 = removeSection c
                in if rcDefaultProvider c1 == Just lbl
                     then c1 { rcDefaultProvider = Nothing, rcDefaultModel = Nothing }
                     else c1
              case eSaved of
                Left e   -> pure (errJson status500
                            ("the credentials were removed, but the provider config could not be updated: " <> e))
                Right () -> pure noContent
            else pure noContent

handleAttachmentSettingsGet :: ApiDeps -> IO Response
handleAttachmentSettingsGet deps =
  withReadableConfig (srConfigPath (adSessionRuntime deps)) $ \cfg ->
    pure (jsonOk (attachmentSettingsJson cfg))

handleAttachmentSettingsPut :: ApiDeps -> BL.ByteString -> IO Response
handleAttachmentSettingsPut deps body = case A.decode body of
  Nothing -> pure (errJson status400 "invalid JSON body")
  Just v -> withReadableConfig cfgPath $ \cfg0 -> case applyAttachmentSettings v cfg0 of
    Left e -> pure (errJson status400 e)
    Right _ -> do
      eRes <- updateRuntimeConfig cfgPath (\c -> fromRight c (applyAttachmentSettings v c))
      case eRes of
        Left e -> pure (errJson status500 e)
        Right () -> withReadableConfig cfgPath (pure . jsonOk . attachmentSettingsJson)
  where
    cfgPath = srConfigPath (adSessionRuntime deps)

handleContextSettingsGet :: ApiDeps -> IO Response
handleContextSettingsGet deps =
  withReadableConfig (srConfigPath (adSessionRuntime deps)) $ \cfg ->
    pure (jsonOk (contextSettingsJson cfg))

handleContextSettingsPut :: ApiDeps -> BL.ByteString -> IO Response
handleContextSettingsPut deps body = case A.decode body of
  Nothing -> pure (errJson status400 "invalid JSON body")
  Just v -> withReadableConfig cfgPath $ \cfg0 -> case applyContextSettings v cfg0 of
    Left e -> pure (errJson status400 e)
    Right _ -> do
      eRes <- updateRuntimeConfig cfgPath (\c -> fromRight c (applyContextSettings v c))
      case eRes of
        Left e -> pure (errJson status500 e)
        Right () -> withReadableConfig cfgPath (pure . jsonOk . contextSettingsJson)
  where
    cfgPath = srConfigPath (adSessionRuntime deps)

withReadableConfig :: FilePath -> (RuntimeConfig -> IO Response) -> IO Response
withReadableConfig cfgPath handler = do
  eCfg <- loadRuntimeConfig cfgPath
  case eCfg of
    Left _    -> pure (errJsonCode status503 ErrSettingsUnreadable "Seal can't read its settings file, so nothing was shown or changed. Fix the file, then try again.")
    Right cfg -> handler cfg

removeVaultKeys :: VaultHandle -> [Text] -> IO (Either VaultError ())
removeVaultKeys _ [] = pure (Right ())
removeVaultKeys vh (k : ks) = do
  r <- vhDelete vh k
  case r of
    Right ()                  -> removeVaultKeys vh ks
    Left (VaultKeyNotFound _) -> removeVaultKeys vh ks
    Left e                    -> pure (Left e)

handleProviderIcon :: ApiDeps -> Text -> IO Response
handleProviderIcon deps name = do
  case (adHttpManager deps, adIconCache deps) of
    (Nothing, _) -> pure (errJson status404 "icon resolution not available")
    (_, Nothing) -> do
      cache <- newIconCache
      handleProviderIconWith cache deps name
    (Just _mgr, Just cache) -> handleProviderIconWith cache deps name

handleProviderIconWith :: IconCache -> ApiDeps -> Text -> IO Response
handleProviderIconWith cache deps name = do
  let cfgPath = srConfigPath (adSessionRuntime deps)
  eCfg <- loadRuntimeConfig cfgPath
  let cfg = fromRight defaultRuntimeConfig eCfg
      mBaseUrl = providerBaseUrl cfg name
  case mBaseUrl of
    Nothing -> pure (errJson status404 "no base URL configured for this provider")
    Just baseUrl -> case adHttpManager deps of
      Nothing -> pure (errJson status404 "icon resolution not available")
      Just mgr -> do
        result <- resolveProviderIconBytes cache mgr baseUrl
        case result of
          IconNotFound -> pure (errJson status404 "no icon found")
          IconFound bytes contentType ->
            pure (responseLBS status200
              [ (mkHN "Content-Type", TE.encodeUtf8 contentType)
              , (mkHN "Cache-Control", "public, max-age=600")
              ] (BL.fromStrict bytes))


-- | Handle GET /api/channels — returns all configured chat channels
-- (multi-instance Signal/Telegram) as a JSON array of camelCase detail
-- objects. Legacy @[signal]@\/@[telegram]@ sections are migrated into the
-- channel map on load ('migrateLegacyChannels'), so they appear here too.
-- Telegram tokens are NEVER returned; @authStatus@ probes the vault.
handleChannelsList :: ApiDeps -> IO Response
handleChannelsList deps = do
  let cfgPath = srConfigPath (adSessionRuntime deps)
  withReadableConfig cfgPath $ \cfg -> do
    mh <- readIORef (vrHandleRef (adVault deps))
    details <- mapM (channelDetailJson mh) (Map.toList (rcChannels cfg))
    pure (jsonLBS status200 (A.encode details))

channelDetailJson :: Maybe VaultHandle -> (ChannelId, ChannelConfig) -> IO Value
channelDetailJson mh (cid, cc) = do
  authStatus <- channelAuthStatus mh cid cc
  pure $ object
    [ "id" .= channelIdText cid
    , "kind" .= channelKindToText (ccKind cc)
    , "label" .= ccLabel cc
    , "account" .= ccAccount cc
    , "textChunkLimit" .= ccTextChunkLimit cc
    , "allowFrom" .= allowFromJson (ccAllowFrom cc)
    , "authStatus" .= authStatus
    ]

allowFromJson :: AllowList Text -> Value
allowFromJson AllowAll       = Null
allowFromJson (AllowOnly xs) = A.toJSON (Set.toList xs)

channelAuthStatus :: Maybe VaultHandle -> ChannelId -> ChannelConfig -> IO Text
channelAuthStatus mh cid cc = case ccKind cc of
  Signal -> pure (credStatus (ccAccount cc))
  Telegram -> case mh of
    Nothing -> pure "vault-locked"
    Just vh -> do
      r <- vhGet vh (telegramVaultKeyFor cid)
      case r of
        Right _             -> pure "configured"
        Left VaultLocked    -> pure "vault-locked"
        Left (VaultKeyNotFound _) -> pure (credStatus (ccToken cc))
        Left _              -> pure (credStatus (ccToken cc))
  _ -> pure "missing-credential"
  where
    credStatus :: Maybe Text -> Text
    credStatus (Just t) | not (T.null t) = "configured"
    credStatus _ = "missing-credential"

handleChannelCreate :: ApiDeps -> BL.ByteString -> IO Response
handleChannelCreate deps body =
  case A.decode body :: Maybe A.Value of
    Nothing -> pure (errJson status400 "invalid JSON body")
    Just v  -> case parseMaybe (withObject "channel" (.: "id")) v of
      Nothing -> pure (errJson status400 "id is required")
      Just cidTxt
        | T.null cidTxt -> pure (errJson status400 "id must not be empty")
        | otherwise -> case mkChannelId cidTxt of
            Left e  -> pure (errJson status400 ("invalid id: " <> e))
            Right cid -> case parseMaybe (withObject "channel" (.: "kind")) v of
              Nothing -> pure (errJson status400 "kind is required")
              Just kindTxt -> case restrictChannelKind kindTxt of
                Left e  -> pure (errJson status400 e)
                Right kind -> do
                  let cfgPath = srConfigPath (adSessionRuntime deps)
                      mLabel = parseMaybe (withObject "channel" (.: "label")) v
                      mAccount = parseMaybe (withObject "channel" (.: "account")) v
                      mToken = parseMaybe (withObject "channel" (.: "token")) v
                      mChunkLimit = parseMaybe (withObject "channel" (.: "text_chunk_limit")) v
                      mAllowFrom = parseMaybe (withObject "channel" (.: "allow_from")) v
                      allowFrom = case mAllowFrom of
                        Just xs -> AllowOnly (Set.fromList xs)
                        Nothing -> AllowAll
                  withReadableConfig cfgPath $ \cfg0 -> if Map.member cid (rcChannels cfg0)
                    then pure (errJson status409 ("channel already exists: " <> channelIdText cid))
                    else do
                      vaultResult <- case (kind, mToken) of
                        (Telegram, Just tok) | not (T.null tok) -> do
                          mh <- readIORef (vrHandleRef (adVault deps))
                          case mh of
                            Nothing -> pure (Left (errJson status500 "vault not configured \x2014 run /vault setup"))
                            Just vh -> do
                              r <- vhPut vh (telegramVaultKeyFor cid) (TE.encodeUtf8 tok)
                              pure $ case r of
                                Left e' -> Left (vaultErrJson e')
                                Right _ -> Right ()
                        _ -> pure (Right ())
                      case vaultResult of
                        Left resp -> pure resp
                        Right () -> do
                          let newCc = ChannelConfig
                                { ccKind = kind
                                , ccLabel = mLabel
                                , ccAccount = mAccount
                                , ccToken = Nothing
                                , ccTextChunkLimit = mChunkLimit
                                , ccAllowFrom = allowFrom
                                }
                          eRes <- updateRuntimeConfig cfgPath
                            (\c -> c { rcChannels = Map.insert cid newCc (rcChannels c) })
                          case eRes of
                            Left e -> pure (errJson status500 e)
                            Right _ -> do
                              eCfg2 <- loadRuntimeConfig cfgPath
                              let cfg2 = fromRight defaultRuntimeConfig eCfg2
                              mh <- readIORef (vrHandleRef (adVault deps))
                              case Map.lookup cid (rcChannels cfg2) of
                                Just cc -> do
                                  detail <- channelDetailJson mh (cid, cc)
                                  pure (jsonLBS status201 (A.encode detail))
                                Nothing -> pure (errJson status500 "channel not found after create")

handleChannelUpdate :: ApiDeps -> Text -> BL.ByteString -> IO Response
handleChannelUpdate deps cidTxt body =
  case mkChannelId cidTxt of
    Left e -> pure (errJson status400 ("invalid id: " <> e))
    Right cid -> case A.decode body :: Maybe A.Value of
      Nothing -> pure (errJson status400 "invalid JSON body")
      Just v  -> do
        let cfgPath = srConfigPath (adSessionRuntime deps)
        eCfg <- loadRuntimeConfig cfgPath
        let cfg0 = fromRight defaultRuntimeConfig eCfg
        case Map.lookup cid (rcChannels cfg0) of
          Nothing -> pure (errJson status404 ("channel not found: " <> channelIdText cid))
          Just cc -> do
            let mLabel = parseMaybe (withObject "channel" (.: "label")) v
                mAccount = parseMaybe (withObject "channel" (.: "account")) v
                mToken = parseMaybe (withObject "channel" (.: "token")) v
                mChunkLimit = parseMaybe (withObject "channel" (.: "text_chunk_limit")) v
                mAllowFrom = parseMaybe (withObject "channel" (.: "allow_from")) v
            vaultResult <- case (ccKind cc, mToken) of
              (Telegram, Just tok) | not (T.null tok) -> do
                mh <- readIORef (vrHandleRef (adVault deps))
                case mh of
                  Nothing -> pure (Left (errJson status500 "vault not configured \x2014 run /vault setup"))
                  Just vh -> do
                    r <- vhPut vh (telegramVaultKeyFor cid) (TE.encodeUtf8 tok)
                    pure $ case r of
                      Left e' -> Left (vaultErrJson e')
                      Right _ -> Right ()
              _ -> pure (Right ())
            case vaultResult of
              Left resp -> pure resp
              Right () -> do
                let updatedCc = cc
                      { ccLabel = mLabel <|> ccLabel cc
                      , ccAccount = mAccount <|> ccAccount cc
                      , ccTextChunkLimit = mChunkLimit <|> ccTextChunkLimit cc
                      , ccAllowFrom = case mAllowFrom of
                          Just xs -> AllowOnly (Set.fromList xs)
                          Nothing -> ccAllowFrom cc
                      }
                eRes <- updateRuntimeConfig cfgPath
                  (\c -> c { rcChannels = Map.insert cid updatedCc (rcChannels c) })
                case eRes of
                  Left e -> pure (errJson status500 e)
                  Right _ -> do
                    eCfg2 <- loadRuntimeConfig cfgPath
                    let cfg2 = fromRight defaultRuntimeConfig eCfg2
                    mh <- readIORef (vrHandleRef (adVault deps))
                    case Map.lookup cid (rcChannels cfg2) of
                      Just cc2 -> do
                        detail <- channelDetailJson mh (cid, cc2)
                        pure (jsonOk detail)
                      Nothing -> pure (errJson status500 "channel not found after update")

handleChannelDelete :: ApiDeps -> Text -> IO Response
handleChannelDelete deps cidTxt =
  case mkChannelId cidTxt of
    Left e -> pure (errJson status400 ("invalid id: " <> e))
    Right cid -> do
      let cfgPath = srConfigPath (adSessionRuntime deps)
      withReadableConfig cfgPath $ \cfg0 -> do
        let mExisting = Map.lookup cid (rcChannels cfg0)
            isLegacySignal = channelIdText cid == "signal"
            isLegacyTelegram = channelIdText cid == "telegram"
        forM_ mExisting $ \c -> case ccKind c of
          Telegram -> do
            mh <- readIORef (vrHandleRef (adVault deps))
            forM_ mh $ \vh -> void (vhDelete vh (telegramVaultKeyFor cid))
          _ -> pure ()
        let needsWrite = isJust mExisting
              || (isLegacySignal && isJust (rcSignal cfg0))
              || (isLegacyTelegram && isJust (rcTelegram cfg0))
        if not needsWrite
          then pure noContent
          else do
            let updateCfg c0 =
                  let c1 = deleteChannel cid c0
                      c2 = if isLegacySignal
                             then c1 { rcSignal = Nothing }
                             else c1
                      c3 = if isLegacyTelegram
                             then c2 { rcTelegram = Nothing }
                             else c2
                  in c3
            eRes <- updateRuntimeConfig cfgPath updateCfg
            case eRes of
              Left e  -> pure (errJson status500 e)
              Right _ -> pure noContent

handleProviderDefaultGet :: ApiDeps -> IO Response
handleProviderDefaultGet deps = do
  let cfgPath = srConfigPath (adSessionRuntime deps)
  eCfg <- loadRuntimeConfig cfgPath
  let def = case eCfg of
        Right cfg -> rcDefaultProvider cfg
        Left _    -> Nothing
  pure (jsonOk (object ["provider" .= def]))

handleProviderDefaultPut :: ApiDeps -> BL.ByteString -> IO Response
handleProviderDefaultPut deps body =
  case A.decode body :: Maybe A.Value of
    Nothing -> pure (errJson status400 "invalid JSON body")
    Just v  -> case parseMaybe (withObject "default" (.: "provider")) v of
      Nothing -> pure (errJson status400 "provider field is required")
      Just mProv -> do
        let cfgPath = srConfigPath (adSessionRuntime deps)
        eCfg0 <- loadRuntimeConfig cfgPath
        let cfg0 = fromRight defaultRuntimeConfig eCfg0
            customs = customProviderNames cfg0
            mValid = case mProv of
              Nothing -> Just Nothing
              Just p | T.null p  -> Just Nothing
                     | isNothing (parseProvider p) && p `notElem` customs -> Nothing
                     | otherwise -> Just (Just p)
        case mValid of
          Nothing -> pure (errJson status400 ("unknown provider: " <> T.pack (show mProv)))
          Just validProv -> do
            eRes <- updateRuntimeConfig cfgPath (\cfg -> cfg { rcDefaultProvider = validProv })
            case eRes of
              Left e  -> pure (errJson status500 e)
              Right _ -> pure (jsonOk (object ["provider" .= validProv]))

providerModelsJson :: Text -> [Value]
providerModelsJson pTxt =
  case parseProvider pTxt of
    Nothing -> []
    Just p  -> map (modelEntryJson p) (staticModelsFor p)

staticModelsFor :: KnownProvider -> [Text]
staticModelsFor AnthropicProvider =
  [ "claude-sonnet-4-20250514"
  , "claude-opus-4-8"
  , "claude-haiku-4-5"
  ]
staticModelsFor OllamaProvider = ["llama3.2", "llama3.1"]
staticModelsFor OpenRouterProvider = ["deepseek/deepseek-v4.1-flash-1017"]
staticModelsFor OpenAIProvider = ["gpt-4o-mini", "gpt-4-turbo"]
staticModelsFor OllamaCloudProvider = []
staticModelsFor OpenAICompatibleProvider = []

modelEntryJson :: KnownProvider -> Text -> Value
modelEntryJson _p mName = object
  [ "name" .= mName
  , "contextWindow" .= modelContextWindow mName
  ]

jsonOk :: Value -> Response
jsonOk v = jsonLBS status200 (A.encode v)

jsonLBS :: Status -> BL.ByteString -> Response
jsonLBS st = responseLBS st [jsonHeader]

jsonNoStore :: Status -> BL.ByteString -> Response
jsonNoStore st = responseLBS st [jsonHeader, noStoreHeader]

noStoreHeader :: Header
noStoreHeader = (mkHN "Cache-Control", "no-store")

noContent :: Response
noContent = responseLBS status204 [] ""

errJson :: Status -> Text -> Response
errJson st msg = responseLBS st [jsonHeader]
  (A.encode (apiErrorJson (codeForStatus st) msg))

itemVersion :: Value -> Text
itemVersion = TE.decodeUtf8 . sha256Hash . BL.toStrict . A.encode

withVersion :: Value -> Value
withVersion v@(A.Object o) = A.Object (KeyMap.insert "version" (A.String (itemVersion v)) o)
withVersion v = v

staleFor :: Value -> Value -> Bool
staleFor stored = \case
  A.Object o | Just (A.String iv) <- KeyMap.lookup "if_version" o -> iv /= itemVersion stored
  _ -> False

staleVersionJson :: Value -> Response
staleVersionJson current = responseLBS status409 [jsonHeader]
  (A.encode (apiErrorJsonWith ErrStaleVersion "This was changed since it was read. Nothing was saved." current))

errJsonCode :: Status -> ApiErrorCode -> Text -> Response
errJsonCode st code msg = responseLBS st [jsonHeader] (A.encode (apiErrorJson code msg))

vaultErrJson :: VaultError -> Response
vaultErrJson e = vaultErrJsonWith e (T.pack (show e))

vaultErrJsonWith :: VaultError -> Text -> Response
vaultErrJsonWith e = case e of
  VaultLocked -> errJsonCode status500 ErrVaultLocked
  _ -> errJson status500

vaultLockedJson :: Response
vaultLockedJson = errJsonCode status500 ErrVaultLocked "vault locked — run /vault unlock"

deployKeyInfoJson :: Text -> Text -> Value
deployKeyInfoJson pubKey instructions =
  object [ "public_key" .= pubKey, "setup_instructions" .= instructions ]

deployKeyInstructions :: Text -> Text
deployKeyInstructions url =
  case parseRepoHost url of
    Right host | host == "github.com" ->
      "Go to your GitHub repo → Settings → Deploy keys → Add deploy key. Paste the public key above. Do NOT check \"Allow write access\" unless you need push. The key is ready immediately — no further action needed."
    Right host ->
      "Add the public key above to your " <> host <> " repo's deploy-key settings. The key is ready immediately."
    Left _ ->
      "Add the public key above to your repo's deploy-key settings."

handleRepoDeployKey :: ApiDeps -> Text -> IO Response
handleRepoDeployKey deps ridTxt =
  case mkRepoId ridTxt of
    Left e  -> pure (errJson status400 ("invalid repo id: " <> e))
    Right rid -> do
      eRepos <- rrhList (adRepoRegistry deps)
      case eRepos of
        Left err -> pure (errJson status500 err)
        Right rs -> case findRepo rid rs of
          Nothing -> pure (errJson status404 "repo not found")
          Just r  -> case srDeployKeyPublic r of
            Nothing -> pure (errJson status404 "repo has no deploy key (not a deploy-key repo, or key not generated)")
            Just pk -> pure (jsonOk (deployKeyInfoJson pk (deployKeyInstructions (srUrl r))))

handleRepoDeployKeyGenerate :: ApiDeps -> Text -> IO Response
handleRepoDeployKeyGenerate deps ridTxt =
  case mkRepoId ridTxt of
    Left e  -> pure (errJson status400 ("invalid repo id: " <> e))
    Right rid -> do
      eRepos <- rrhList (adRepoRegistry deps)
      case eRepos of
        Left err -> pure (errJson status500 err)
        Right rs -> case findRepo rid rs of
          Nothing -> pure (errJson status404 "repo not found")
          Just r  -> case srCredential r of
            CredDeployKey _ -> do
              mh <- readIORef (vrHandleRef (adVault deps))
              case mh of
                Nothing -> pure vaultLockedJson
                Just vh -> do
                  let keyfilePath = T.unpack (fromMaybe (T.pack (repoKeysDir (adPaths deps) </> T.unpack (repoIdText rid))) (srKeyfilePath r))
                      vaultKey = cVaultKey (srCredential r)
                  eGen <- generateDeployKey vh vaultKey keyfilePath (repoIdText rid)
                  case eGen of
                    Left err -> pure (errJson status500 err)
                    Right newPub -> do
                      let r' = r { srDeployKeyPublic = Just newPub
                                 , srKeyfilePath = Just (T.pack keyfilePath) }
                      eRes <- rrhMutate (adRepoRegistry deps) (upsertRepo r')
                      case eRes of
                        Left err -> pure (errJson status500 err)
                        Right _  -> do
                          bestEffortCommitRepos deps
                          broadcastReposChanged (adBroker deps)
                          pure (jsonOk (deployKeyInfoJson newPub (deployKeyInstructions (srUrl r))))
            _ -> pure (errJson status404 "repo is not a deploy-key repo")

-- | Handle GET /api/secrets — list all vault key names. Values are NEVER
-- returned. Returns 200 + a JSON array of key-name strings. 500 when the
-- vault is unconfigured or locked.
handleSecretList :: ApiDeps -> IO Response
handleSecretList deps = do
  mh <- readIORef (vrHandleRef (adVault deps))
  case mh of
    Nothing -> pure (errJson status500 "vault not configured — run /vault setup")
    Just vh -> do
      eKeys <- vhList vh
      case eKeys of
        Left e   -> pure (vaultErrJson e)
        Right ks -> pure (jsonLBS status200 (A.encode ks))

handleSecretPut :: ApiDeps -> BL.ByteString -> IO Response
handleSecretPut deps body =
  case A.decode body :: Maybe A.Value of
    Nothing -> pure (errJson status400 "invalid JSON body")
    Just v  -> case extractSecretName v of
      Nothing -> pure (errJson status400 "name is required")
      Just name | T.null name -> pure (errJson status400 "name must not be empty")
                | otherwise -> case extractSecretValue v of
        Nothing -> pure (errJson status400 "value is required")
        Just val | T.null val -> pure (errJson status400 "value must not be empty")
                 | otherwise -> do
          mh <- readIORef (vrHandleRef (adVault deps))
          case mh of
            Nothing -> pure (errJson status500 "vault not configured — run /vault setup")
            Just vh -> do
              eRes <- vhPut vh name (TE.encodeUtf8 val)
              case eRes of
                Left e  -> pure (vaultErrJson e)
                Right _ -> pure (jsonLBS status201 (A.encode (object ["name" .= name])))

handleSecretUpdate :: ApiDeps -> Text -> BL.ByteString -> IO Response
handleSecretUpdate deps name body =
  case A.decode body :: Maybe A.Value of
    Nothing -> pure (errJson status400 "invalid JSON body")
    Just v  -> case extractSecretValue v of
      Nothing -> pure (errJson status400 "value is required")
      Just val | T.null val -> pure (errJson status400 "value must not be empty")
               | otherwise -> do
        mh <- readIORef (vrHandleRef (adVault deps))
        case mh of
          Nothing -> pure (errJson status500 "vault not configured — run /vault setup")
          Just vh -> do
            eRes <- vhPut vh name (TE.encodeUtf8 val)
            case eRes of
              Left e  -> pure (vaultErrJson e)
              Right _ -> pure (jsonOk (object ["name" .= name]))

handleSecretDelete :: ApiDeps -> Text -> IO Response
handleSecretDelete deps name = do
  mh <- readIORef (vrHandleRef (adVault deps))
  case mh of
    Nothing -> pure (errJson status500 "vault not configured — run /vault setup")
    Just vh -> do
      eRes <- vhDelete vh name
      case eRes of
        Left (VaultKeyNotFound _) -> pure noContent
        Left e                    -> pure (vaultErrJson e)
        Right _                   -> pure noContent

data KeyKind = KeyUnencrypted | KeyEncrypted
  deriving stock (Eq, Show)

data KeyRefusal = NeedsPassphrase Text | KeyRefused Text
  deriving stock (Eq, Show)

keyRefusalMessage :: KeyRefusal -> Text
keyRefusalMessage = \case
  NeedsPassphrase msg -> msg
  KeyRefused msg      -> msg

keyRefusalCode :: KeyRefusal -> ApiErrorCode
keyRefusalCode = \case
  NeedsPassphrase _ -> ErrKeyPassphraseRequired
  KeyRefused _      -> ErrBadRequest

keyRefusalResponse :: KeyRefusal -> IO Response
keyRefusalResponse kr = pure (jsonLBS status400 (A.encode
  (apiErrorJson (keyRefusalCode kr) (keyRefusalMessage kr))))

classifyKeyFile :: FilePath -> IO (Either Text KeyKind)
classifyKeyFile path = do
  isFile <- doesFileExist path
  if not isFile
    then pure (Left "not found")
    else do
      _ <- try @IOException (setFileMode path 0o600)
      (ec, _out, err) <- readCreateProcessWithExitCode
        (proc "ssh-keygen" ["-y", "-P", "", "-f", path]) ""
      pure $ case ec of
        ExitSuccess -> Right KeyUnencrypted
        ExitFailure _
          | "incorrect passphrase" `T.isInfixOf` T.pack err -> Right KeyEncrypted
          | otherwise -> Left "not a usable SSH private key"

readPassphraseSecret :: ApiDeps -> Text -> IO (Either KeyRefusal Text)
readPassphraseSecret deps secret = do
  mh <- readIORef (vrHandleRef (adVault deps))
  case mh of
    Nothing -> pure (Left (KeyRefused vaultClosedText))
    Just vh -> do
      eVal <- vhGet vh secret
      pure $ case eVal of
        Left (VaultKeyNotFound _) ->
          Left (KeyRefused ("the secret \"" <> secret <> "\" is not in the vault"))
        Left _ -> Left (KeyRefused vaultClosedText)
        Right bytes ->
          let pass = TE.decodeUtf8Lenient bytes
          in if T.null pass
               then Left (KeyRefused ("the secret \"" <> secret <> "\" is empty"))
               else Right pass

resolveMachineKeyOnSave
  :: ApiDeps
  -> SealPaths
  -> MachineName
  -> Maybe FilePath
  -> Maybe Text
  -> Maybe Text
  -> IO (Either KeyRefusal (Maybe FilePath))
resolveMachineKeyOnSave deps paths name mRaw mSuppliedPass mSuppliedSecret =
  case mRaw of
    Nothing -> pure (Right Nothing)
    Just raw
      | isBlankKey raw -> generate
      | otherwise ->
          case normalizeKeyPath raw of
            Left why -> pure (Left (KeyRefused ("key is not usable: " <> why)))
            Right path -> do
              kind <- classifyKeyFile path
              case kind of
                Left why -> pure (Left (KeyRefused ("key \"" <> T.pack path <> "\" is " <> why)))
                Right KeyUnencrypted -> pure (Right (Just path))
                Right KeyEncrypted -> storeSuppliedPass path
  where
    vaultClosedMsg =
      "the vault is not open, so Seal cannot store a passphrase. Unlock the "
        <> "vault and try again."

    withVault act = do
      stored <- readIORef (vrHandleRef (adVault deps))
      case stored of
        Nothing -> pure (Left (KeyRefused vaultClosedMsg))
        Just vh -> act vh

    storeSuppliedPass path = case (mSuppliedPass, mSuppliedSecret) of
      (Just _, Just _) ->
        pure (Left (KeyRefused
          "supply either a passphrase or a stored secret, not both"))
      (Just pass, _) | not (T.null pass) -> storePass path pass
      (_, Just secret) -> do
        eRead <- readPassphraseSecret deps secret
        case eRead of
          Left kr    -> pure (Left kr)
          Right pass -> storePass path pass
      _ -> do
        stored <- readIORef (vrHandleRef (adVault deps))
        alreadyHave <- case stored of
          Nothing -> pure False
          Just vh -> do
            eExisting <- vhGet vh (machinePassphraseVaultKey name)
            pure $ case eExisting of
              Right bytes -> not (BS.null bytes)
              Left _      -> False
        if alreadyHave
          then pure (Right (Just path))
          else pure (Left (NeedsPassphrase
                             ("key \"" <> T.pack path <> "\" is encrypted; its passphrase is required")))

    storePass path pass = withVault $ \vh -> do
      ePut <- vhPut vh (machinePassphraseVaultKey name) (TE.encodeUtf8 pass)
      pure $ case ePut of
        Left _   -> Left (KeyRefused vaultClosedMsg)
        Right () -> Right (Just path)

    -- Generate. The machine path has its own pinned plan (ecdsa-sha2-nistp384);
    -- it must never share 'generateDeployKey' and regress to ed25519.
    generate = withVault $ \vh -> do
      let keyfile = generatedKeyPath paths name
      eGen <- generateMachineKey vh (machinePassphraseVaultKey name) keyfile
                                (machineNameText name)
      pure $ case eGen of
        Left why   -> Left (KeyRefused ("could not generate a key: " <> why))
        Right _pub -> Right (Just keyfile)

machineKeyPublic :: Maybe FilePath -> IO (Maybe Text)
machineKeyPublic Nothing = pure Nothing
machineKeyPublic (Just keyfile) = do
  let pub = keyfile <> ".pub"
  exists <- doesFileExist pub
  if not exists
    then pure Nothing
    else do
      bytes <- try @IOException (BS.readFile pub)
      pure $ case bytes of
        Left _     -> Nothing
        Right body -> Just (T.strip (TE.decodeUtf8Lenient body))

keyFileAlgorithmFromFile :: FilePath -> IO (Maybe Text)
keyFileAlgorithmFromFile path = do
  eRes <- try @IOException $ do
    fd <- openFd path ReadOnly defaultFileFlags { nonBlock = True }
    st <- getFdStatus fd
    if isRegularFile st
      then do
        h <- fdToHandle fd
        bs <- BS.hGet h keyAlgorithmPrefixLimit
        hClose h
        pure (keyFileAlgorithm bs)
      else closeFd fd >> pure Nothing
  pure (fromRight Nothing eRes)

keyAlgorithmPrefixLimit :: Int
keyAlgorithmPrefixLimit = 4096

machineKeyAlgorithm :: Maybe FilePath -> IO (Maybe Text)
machineKeyAlgorithm Nothing = pure Nothing
machineKeyAlgorithm (Just p) = keyFileAlgorithmFromFile p
extractSecretName :: A.Value -> Maybe Text
extractSecretName = parseMaybe (withObject "secret" (.: "name"))

extractSecretValue :: A.Value -> Maybe Text
extractSecretValue = parseMaybe (withObject "secret" (.: "value"))

data KeygenPlan = KeygenPlan
  { kpAlgArgs       :: [String]
  , kpCommentPrefix :: String
  }
  deriving stock (Eq, Show)

machineKeygenPlan :: KeygenPlan
machineKeygenPlan = KeygenPlan ["-t", "ecdsa", "-b", "384"] "seal-machine-key-"

deployKeygenPlan :: KeygenPlan
deployKeygenPlan = KeygenPlan ["-t", "ed25519"] "seal-deploy-key-"

keygenArgv :: KeygenPlan -> FilePath -> Text -> Text -> [String]
keygenArgv plan keyfile passphrase comment =
  kpAlgArgs plan
    <> [ "-f", keyfile
       , "-N", T.unpack passphrase
       , "-C", kpCommentPrefix plan <> T.unpack comment
       ]

generateMachineKey :: VaultHandle -> Text -> FilePath -> Text -> IO (Either Text Text)
generateMachineKey = generateKeypairWith machineKeygenPlan

generateDeployKey :: VaultHandle -> Text -> FilePath -> Text -> IO (Either Text Text)
generateDeployKey = generateKeypairWith deployKeygenPlan

generateKeypairWith :: KeygenPlan -> VaultHandle -> Text -> FilePath -> Text -> IO (Either Text Text)
generateKeypairWith plan vh vaultKey keyfilePath comment = do
  let keyfilesDir = takeDirectory keyfilePath
  createDirectoryIfMissing True keyfilesDir
  let pubPath = keyfilePath <> ".pub"
  ignoringDoesNotExist $ removeFile keyfilePath
  ignoringDoesNotExist $ removeFile pubPath
  rawPass <- getRandomBytes 32
  let passphrase = TE.decodeUtf8Lenient (B64.encode rawPass)
  ePut <- vhPut vh vaultKey (TE.encodeUtf8 passphrase)
  case ePut of
    Left ve -> pure (Left ("vault put failed: " <> T.pack (show ve)))
    Right _ -> do
      let args = keygenArgv plan keyfilePath passphrase comment
      (ec, _out, err) <- readCreateProcessWithExitCode (proc "ssh-keygen" args) ""
      case ec of
        ExitSuccess -> do
          pubExists <- doesFileExist pubPath
          if pubExists
            then do
              pubBytes <- BS.readFile pubPath
              pure (Right (TE.decodeUtf8Lenient pubBytes))
            else pure (Left "ssh-keygen succeeded but .pub file not found")
        ExitFailure n -> pure (Left ("ssh-keygen failed (exit " <> T.pack (show n) <> "): " <> T.pack err))

isUnder :: FilePath -> FilePath -> Bool
isUnder parent child =
  let p = splitDirectories parent
      c = splitDirectories child
  in take (length p) c == p && length c > length p

ignoringDoesNotExist :: IO () -> IO ()
ignoringDoesNotExist act = void (try act :: IO (Either SomeException ()))

jsonHeader :: Header
jsonHeader = (mkHN "Content-Type", "application/json")

mkHN :: String -> HeaderName
mkHN = CI.mk . BC.pack
