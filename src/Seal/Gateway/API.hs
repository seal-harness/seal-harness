{-# LANGUAGE OverloadedStrings #-}
-- | The REST API surface the SPA calls: sessions/tabs/agents/providers + send.
-- A manual WAI router (no servant/scotty dep) using @http-types@.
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
  ( SessionRuntime (..), defaultSessionSelection, listArchivedSessions
  , listSessions, newSession, newSessionMeta, resolveDefaultAgent
  , saveSessionMeta, updateSessionAgent
  , updateSessionArchived, updateSessionSystemOverride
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

-- | The dependencies the API needs (injected so the test can supply fakes).
data ApiDeps = ApiDeps
  { adSessionRuntime  :: SessionRuntime
  , adTabsHandle      :: TabsHandle
  , adHarnessRegistry :: HarnessRegistry    -- ^ the live harness registry
  , adAdoptConsent    :: Maybe ConsentChannel  -- ^ 'Just CcWeb' for the web gateway; 'Nothing' headless
  , adAgentDefs       :: AgentDefBackend      -- ^ for /api/agents (T11) + /api/agents CRUD
  , adSkills          :: SkillBackend         -- ^ for /api/skills CRUD
  , adProviders       :: IO [KnownProvider]   -- ^ for /api/providers; an action that yields the *configured* provider subset (T11). The handler emits all 'knownProviders', flagging each as @configured@ by membership here.
  , adOllamaReadiness :: Text -> IO OllamaReadiness
    -- ^ Ollama's *observed* readiness — the read side of the probe cache
    -- ('Seal.Providers.OllamaReadinessProbe.OllamaProbes.oprReadiness').
    --
    -- A handler reads the cached value and never probes inline (design D2.4):
    -- an outbound HTTP round-trip inside a request handler would put a
    -- 2 s-latency, single-flight-capped probe on the request path and let a
    -- stalled daemon starve every later request. Refreshes happen out of band
    -- (the startup warm plus the TTL check inside @oprReadiness@).
    --
    -- @pure RdPending@ in tests (see @noOllamaReadiness@ in
    -- @Seal.TestHelpers.ApiTestHarness@), so no spec touches the network or
    -- the real PATH.
  , adUiState         :: UiStateHandle        -- ^ for /api/ui/state + /api/ui/custom-models (persisted UI recall)
  , adSend            :: Maybe SendDeps       -- ^ the agent-loop plumbing for POST /send; Nothing = stub responses (tests)
  , adDefaultAgent    :: IO (Maybe Text)        -- ^ re-read @default_agent@ from config.toml on each call (so a PUT /api/agents/default is reflected without a restart)
  , adBroker          :: Maybe StreamBroker      -- ^ the WS broker for pushing @lists@ frames (W6 broadcast triggers); 'Nothing' in tests without a broker
  , adTabCloseNotifier :: TabCloseNotifier      -- ^ invoked after a tab is closed via the REST API so attached channels are notified; 'noTabCloseNotifier' in tests
  , adRepoRegistry     :: RepoRegistryHandle    -- ^ for /api/repos CRUD (W4)
  , adAgentRegistry    :: AgentRegistryHandle   -- ^ the shared ssh-agent registry (one per process)
  , adConfigRepo       :: ConfigRepo            -- ^ for the best-effort @gitCommitAll@ audit-commit of repos.toml after a mutation (W4)
  , adVault            :: VaultRuntime          -- ^ the vault runtime (for deploy-key generation: passphrase put/delete)
  , adPaths            :: SealPaths             -- ^ the seal paths (for repoKeysDir — the encrypted keyfile location)
  , adWsHealth         :: IO StreamHealth
    -- ^ The CURRENT liveness of the WS stream server, read fresh on every
    -- @\/api\/health@ call. The health endpoint used to report the
    -- CONFIGURED @ws_port@ unconditionally, so a server whose WS had
    -- failed to bind (the port was already taken by another process)
    -- still advertised the dead port — the web frontend then connected to
    -- a non-WebSocket port and its transcript froze permanently. The
    -- status is now the truth: @up@, @down@ or @failed@.
    -- The port lives in this record too, so @\/api\/health@ reports the
    -- port the WS server actually attempted to bind — one source of truth
    -- for both the port and its status, so they can never disagree.
  , adSecurityConfig   :: IO (Either Text SecurityConfig)
    -- ^ The security config, read on each use. An 'IO' read because the setup
    -- wizard writes @allow_localhost@ once and the running gateway must see it
    -- without a restart; an 'IORef' seeded at boot and written only by that one
    -- route. 'Left' is FAIL-CLOSED: the same answer the boot refusal gives,
    -- never the permissive default. (For mkSessionExec in handleSessionAgents —
    -- remote-mode repo-agent discovery.)
  , adMkSessionExec    :: Maybe (SessionId -> IO SessionExec)
    -- ^ Test injection seam for 'handleSessionAgents': when 'Just', the
    -- handler calls this instead of the real 'mkSessionExec' (which would
    -- shell out over SSH). Used by the W6 RED 'ApiSpec' remote-mode test to
    -- inject a stub-remote 'WorkdirFs' (via 'mkInMemWorkdirFs') seeded with
    -- a fixture repo's @.agents/agents.md@, so repo-agent discovery is
    -- exercised without a live SSH connection. 'Nothing' in production
    -- (the handler builds the real 'SessionExec' via 'mkSessionExec').
  , adCanonicalOrigin  :: Maybe Text
    -- ^ The origin the boot plan resolved for this gateway
    -- (@http://localhost:8080@ for a loopback bind), or 'Nothing' when access
    -- control is off on a wildcard bind and no origin could be resolved. The
    -- mutation guard compares each mutating request's @Origin@ against it; it is
    -- the same value WebAuthn verifies @clientDataJSON.origin@ against, so the
    -- HTTP and WebSocket surfaces share one trust anchor.
  , adSetup            :: SetupDeps
    -- ^ The setup endpoints' injected seams (vault provisioning + provider
    -- resolution). Real wiring in 'Seal.Command.Serve'; 'stubSetupDeps' in the
    -- test literals, which fail closed rather than touching the filesystem.
  , adAbortReg         :: SessionAbortRegistry  -- ^ per-session abort registry (design Blocker Resolution #2). The @POST /api/sessions/:id/stop@ endpoint calls 'setSessionAbort' on this.
  , adCronStore        :: CronStore
    -- ^ The cron job store (file-based under @config/cron/@). Used by
    -- the cron REST endpoints to read and manage cron jobs.
  , adFileExplorer     :: FileExplorerHandle  -- ^ the file explorer capability handle (local or remote)
  , adFileExplorerEnabled :: Bool  -- ^ 'False' when the operator has disabled it via [gateway] file_explorer_enabled = false. Routes return 403.
  , adPreviewOrigin :: Maybe PreviewOriginHandle
    -- ^ The preview origin's token store ("Seal.Gateway.PreviewToken"), when
    -- the preview listener is running. 'Nothing' in tests and when the
    -- listener failed to bind: @POST \/api\/files\/site-preview@ then answers
    -- 503, never a URL that does not answer.
  , adDownloadPromptBytes :: Int    -- ^ the size threshold (bytes) above which the frontend prompts the user before downloading (default 256 MiB).
  , adDownloadChunkBytes  :: Int    -- ^ the chunk size for chunked downloads (default 4 MiB). Also the second Int passed to 'mkLocalFileExplorer'/'mkRemoteFileExplorer'.
  , adMediaPreviewBytes   :: Int
    -- ^ The byte ceiling for an inline image preview (@inline=1@ on
    -- @\/api\/files\/download@). A file over this size is refused with 413
    -- rather than truncated, because a truncated image cannot be decoded.
    -- Bounds both gateway memory and the per-file remote transport.
    -- Default 32 MiB.
  , adDownloadAllowBlocked :: Bool  -- ^ when 'True', the chunked download routes skip 'blockedSegment' enforcement (SEC-B3 override; default 'False').
  , adHttpManager :: Maybe Manager
    -- ^ The shared TLS HTTP manager (for the provider favicon proxy
    -- endpoint). 'Nothing' in tests; 'Just mgr' in production.
  , adIconCache :: Maybe IconCache
    -- ^ In-memory cache of resolved favicons. 'Nothing' in tests;
    -- 'Just cache' in production.
  , adHealth :: Maybe HealthDeps
    -- ^ The health checks. 'Nothing' in tests that don't use them: their
    -- route then answers 503.
  , adPartCache :: Maybe PartCache
    -- ^ The tool-result part last sliced, so a large result loaded in parts
    -- reads the transcript once. 'Nothing' reads it for every slice.
    -- 'Nothing' in tests that don't use it: its route then answers 501.
  }

-- | The REST API as a WAI Application.
apiApp :: ApiDeps -> Application
apiApp deps req respond
  -- The mutation guard runs before the route table: a cross-origin request that
  -- would change state is refused here, so no handler (present or future) can
  -- forget the check.
  | guardApplies req
  , Rejected why <- sameOriginVerdict (adCanonicalOrigin deps) (guardHeadersFrom req) =
      respond (errJson status403 ("cross-origin request rejected: " <> why))
  | otherwise = dispatchApi deps req respond

-- | Which requests the mutation guard covers: every method that can change
-- state, plus the setup status probe (whose body describes system state).
-- Reads and @OPTIONS@ preflights are not guarded — the CORS removal is what
-- protects them from a hostile page reading the response.
guardApplies :: Request -> Bool
guardApplies req =
  requestMethod req `elem` [methodPost, methodPut, methodDelete]
    || pathInfo req == ["api", "setup"]

-- | The security config for a site that needs a VALUE. FAIL-CLOSED: a read
-- that fails yields a config with local execution NOT permitted, so no caller
-- can turn a broken read into permission to run commands on this machine.
readSecurityConfigOr :: ApiDeps -> IO SecurityConfig
readSecurityConfigOr deps = fromRight unreadableSecurityConfig <$> adSecurityConfig deps

-- | What a failed security.toml read stands for: the operator's defaults, with
-- local execution explicitly refused (the absent section would mean @True@).
unreadableSecurityConfig :: SecurityConfig
unreadableSecurityConfig =
  defaultSecurityConfig { scUntrustedExec = Just (UntrustedExecFileConfig False False) }

-- | May commands run on this machine? FAIL-CLOSED: a security config that
-- cannot be read answers NO, never the permissive default.
allowsLocalhost :: ApiDeps -> IO Bool
allowsLocalhost deps = either (const False) allowLocalhostFromSecurity <$> adSecurityConfig deps

-- | The setup handlers' view of the running gateway. 'adPaths' (not
-- 'VaultRuntime.vrPaths', which is a test stub) supplies the real paths.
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

-- | The route table.
dispatchApi :: ApiDeps -> Application
dispatchApi deps req respond =
  case (requestMethod req, pathInfo req) of
    (m', ["api", "health"]) | m' == methodGet ->
      do
        wsHealth <- adWsHealth deps
        previewOrigin <- maybe (pure Nothing) previewOriginBaseUrl (adPreviewOrigin deps)
        respond (jsonOk (object
          [ "status" .= ("ok" :: Text)
          -- The port comes from the WS health state, not from the
          -- configured value: the health state is the authority on what
          -- the WS server actually did (which port it attempted to bind).
          -- In production the two agree; deriving it from one source
          -- keeps @wsPort@ and @wsMessage@ from ever disagreeing.
          , "wsPort" .= shPort wsHealth
          , "wsStatus" .= streamHealthStatus wsHealth
          , "wsMessage" .= streamHealthMessage wsHealth
          -- The preview origin's origin, or null when its listener is not
          -- running. Its port is ephemeral, so the frontend learns it here
          -- rather than from configuration.
          , "previewOrigin" .= previewOrigin
          , "bootId" .= fmap sbBootId (adBroker deps)
          , "features" .= gatewayFeatures
          ]))
    -- The first-run setup wizard (issue #303). These live ahead of every
    -- capture arm; the literal "setup" segment cannot be confused with a
    -- capture, and the passkey middleware has already authorised the request
    -- (see Seal.Gateway.Setup's module header for the trust boundary).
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
    -- POST /api/setup/local-execution -> record the one-time local-execution
    -- choice. 409 once recorded; the middleware refuses the service token.
    (m', ["api", "setup", "local-execution"]) | m' == methodPost -> do
      r <- handleSetupLocalExecution (setupEnv deps) req
      broadcastMachinesChanged (adBroker deps)
      respond r
    (m', ["api", "providers", name, "test"]) | m' == methodPost ->
      respond =<< handleProviderTest (setupEnv deps) (providerTested deps) name req
    -- GET /api/commands -> the slash-command menu as
    -- [{"name": …, "synopsis": …}], one entry per registered CommandSpec
    -- (canonical names only — aliases are not advertised). The chat channels
    -- render this as /help on Signal/Telegram. [] when the send plumbing is
    -- unwired: the registry lives on SendDeps, so a gateway without it has no
    -- menu to report.
    (m', ["api", "commands"]) | m' == methodGet ->
      respond =<< handleCommands deps
    -- GET /api/machines -> the execution machines registry for the web UI.
    -- Returns the extended { machines: [...], default } shape with per-entry
    -- config fields (host, user, port, workspace, is_local, selectable,
    -- reason, summary). Identity (SSH key path) is never exposed.
    (m', ["api", "machines"]) | m' == methodGet ->
      respond =<< handleMachines deps
    -- POST /api/machines/key/classify -> {key_algorithm} for a typed path.
    -- Literal "key" precedes the :name capture below.
    (m', ["api", "machines", "key", "classify"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< handleMachineKeyClassify deps body
    -- POST /api/machines/:name/key -> mint a pending key (201).
    (m', ["api", "machines", name, "key"]) | m' == methodPost ->
      respond =<< handleMachineKeyCreate deps name
    -- DELETE /api/machines/:name/key/:token -> discard a pending key (204).
    (m', ["api", "machines", name, "key", token]) | m' == methodDelete ->
      respond =<< handleMachineKeyDiscard deps name token
    -- GET /api/machines/:name -> full config for one machine. 404 for unknown.
    (m', ["api", "machines", name]) | m' == methodGet ->
      respond =<< handleMachineGet deps name
    -- POST /api/machines -> create a new machine. 201 on success,
    -- 400 on validation error, 409 on duplicate name.
    (m', ["api", "machines"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< handleMachineCreate deps body
    -- PUT /api/machines/default -> set/clear default machine.
    -- Literal "default" must precede :name capture (same as providers/agents).
    (m', ["api", "machines", "default"]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< handleMachineDefault deps body
    -- PUT /api/machines/:name -> update (partial patch). 404 for unknown,
    -- 400 for "local".
    (m', ["api", "machines", name]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< handleMachineUpdate deps name body
    -- DELETE /api/machines/:name -> delete. 204 idempotent. 400 for "local".
    (m', ["api", "machines", name]) | m' == methodDelete ->
      respond =<< handleMachineDelete deps name
    -- POST /api/machines/:name/test -> reach the machine, learn its OS, and
    -- (with a passphrase) store the one for a supplied encrypted key. 404 for
    -- unknown, 400 for "local". Fields for a machine that is not saved yet may
    -- be supplied in the body, so the Add form tests exactly what it is about
    -- to create; those overrides include the key, since a test that ignores the
    -- key on screen is not a test of the connection the operator is setting up.
    (m', ["api", "machines", name, "test"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< handleMachineTest deps name body
    (m', ["api", "tabs"]) | m' == methodGet -> do
      tl <- snapshotTabs (adTabsHandle deps)
      let tabsJson = map tabToJson (tlTabs tl)
      respond (jsonLBS status200 (A.encode tabsJson))
    -- GET /api/lists -> the partitioned snapshot (tabs + recentSessions +
    -- archivedSessions + tabSessions). Mutually exclusive by construction
    -- via 'partitionSessions'. The bare 'ListsSnapshotWire' (no @type@
    -- field — the WS @lists@ frame wraps it with @{"type": "lists", ...}@).
    -- The frontend's primary source (WS) and REST fallback (this endpoint).
    -- GET /api/version -> this build's version, commit and system, for the
    -- Copy report. Behind sign-in, unlike /api/health: the exact build is
    -- not told to whoever can reach the port.
    (m', ["api", "version"]) | m' == methodGet ->
      respond (jsonOk (object
        [ "version" .= sealVersion
        , "commit" .= sealCommit
        , "system" .= sealSystem
        ]))
    -- GET /api/health/checks -> the system health checks, read from what the
    -- gateway already knows; nothing is run ('Seal.Gateway.Health').
    (m', ["api", "health", "checks"]) | m' == methodGet -> case adHealth deps of
      Nothing -> respond (errJson status503 "health checks are not available")
      Just hd -> respond . jsonOk . healthJson =<< runHealthChecks (_healthDeps_sources hd)
    -- POST /api/client-log -> a line from the browser, written to the
    -- gateway's log with a [web] prefix. Frontend-only failures (the live
    -- socket reconnecting, a frame that never arrived) otherwise leave no
    -- trace on the server, which is where the gateway's own diagnostics
    -- live. The body is tiny and bounded; the route is behind the same
    -- access control as every other /api route. It carries no secrets: the
    -- frontend only sends connection lifecycle facts.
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
    -- GET /api/sessions -> the recent, non-archived sessions. Archiving is a
    -- pure UI hint persisted as an @archived@ marker file in the session
    -- directory (the transcript + session.json stay on disk); 'listSessions'
    -- filters those out, and 'listArchivedSessions' returns them via
    -- @/api/sessions/archived@.
    (m', ["api", "sessions"]) | m' == methodGet -> do
      let paths = srPaths (adSessionRuntime deps)
      metas <- listSessions paths
      machineFallback <- resolveFallbackMachine paths
      infos <- mapM (sessionInfoJsonWithSnippet machineFallback paths) metas
      respond (jsonLBS status200 (A.encode infos))
    -- GET /api/sessions/archived -> the archived sessions (those carrying an
    -- @archived@ marker file). Same shape as /api/sessions.
    (m', ["api", "sessions", "archived"]) | m' == methodGet -> do
      let paths = srPaths (adSessionRuntime deps)
      metas <- listArchivedSessions paths
      machineFallback <- resolveFallbackMachine paths
      infos <- mapM (sessionInfoJsonWithSnippet machineFallback paths) metas
      respond (jsonLBS status200 (A.encode infos))
    -- T11: GET /api/sessions/:id/transcript -> the parsed @entries.jsonl@
    -- lines, as a JSON array. Missing file -> @[]@; unparseable lines are
    -- skipped.
    (m', ["api", "sessions", sid, "transcript"]) | m' == methodGet ->
      respond =<< handleTranscript deps sid req
    -- GET /api/sessions/:id/transcript/tool-result -> one slice of a tool
    -- result the transcript route sent shortened.
    (m', ["api", "sessions", sid, "transcript", "tool-result"]) | m' == methodGet ->
      respond =<< handleToolResultSlice deps sid req
    -- GET /api/sessions/:id/tool-output?file=&offset=&limit= -> one slice of a
    -- tool-output log file, addressed by its six-digit name.
    (m', ["api", "sessions", sid, "tool-output"]) | m' == methodGet ->
      respond =<< handleToolOutputSlice deps sid req
    -- POST /api/sessions/:id/send. When the agent-loop plumbing is wired
    -- ('adSend' = 'Just'), route the message through the real agent loop
    -- (slash registry vs plain turn) and return the outcome. When 'adSend'
    -- is 'Nothing' (tests without the full runtime), fall back to the stub
    -- response so the contract is preserved.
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
    -- POST /api/sessions/:id/stop — abort the session's in-flight tool call
    -- (and any future tool call until the next turn starts). Returns 200
    -- {aborted: true, pending: bool} where pending=true means no turn was
    -- in flight (the flag is set but will be cleared at the next runTurn
    -- entry). The abort flag is looked up from the SessionAbortRegistry
    -- (design Blocker Resolution #2 — ApiDeps has no AgentEnv at this call
    -- site). Trust boundary: loopback-only, matching /api/repos.
    (m', ["api", "sessions", sid, "stop"]) | m' == methodPost -> do
       case mkSessionId sid of
         Left e   -> respond (errJson status400 ("invalid session id: " <> e))
         Right sId -> do
           setSessionAbort (adAbortReg deps) sId
           broadcastTurnsStopping (adBroker deps) sId
           -- Close the session's open questions, so a turn waiting on one
           -- (possibly on a channel that can't answer) ends too.
           forM_ (adSend deps) $ \sendDeps -> cancelSessionQuestions sendDeps sId
           -- Cascade cancellation (WU-4): when a session is stopped, cancel
           -- all pending child runs recursively. The RunRecordRegistry is
           -- accessed via the wired SendDeps (Nothing in tests without the
           -- full runtime — no children to cancel in that case).
           now <- getCurrentTime
           forM_ (adSend deps) $ \sendDeps ->
             cancelRunsForParent (bRunRecords (sdBackends sendDeps)) sId now "killed"
           -- pending: whether a turn is currently in flight. Determined via a
           -- non-blocking tryReadMVar on the session's lock (from sdLocks if
           -- adSend is wired; else assume not-in-flight). True = no turn in
           -- flight (the abort will be a no-op, cleared at next runTurn entry).
           pending <- case adSend deps of
             Just sendDeps -> sessionTurnInFlight (sdLocks sendDeps) sId
             Nothing       -> pure True
           -- The turn the Stop reached (the session's current one), if any.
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
    -- POST /api/sessions/:id/setup-repo — clone a repo into the session's
    -- workdir before the first turn (the web "set up repo" combo box calls
    -- this). Body: {"url":"<git url>"} or {"url":"<git url>",
    -- "branch":"<branch or tag>"} — the branch is optional and lands in
    -- the SETUP_REPO dispatch payload, so the opcode clones that ref (or
    -- switches an existing clone to it). Returns 200 {ok:true, message}
    -- with the opcode's text result, 400 on an invalid url/branch. When
    -- 'adSend' is Nothing (tests without the full runtime), returns a stub
    -- 200.
    (m', ["api", "sessions", sid, "setup-repo"]) | m' == methodPost -> do
      body <- collectBody req
      case parseSetupRepoBody body of
        Nothing -> respond (errJson status400 "missing or invalid 'url' field")
        Just (url, mBranch) -> case adSend deps of
          Nothing -> respond (jsonOk (object ["ok" .= True, "target" .= ("" :: Text), "status" .= ("stubbed" :: Text)]))
          Just sendDeps -> case mkSessionId sid of
            Left e -> respond (errJson status400 ("invalid session id: " <> e))
            Right sId -> do
              -- Broadcast agent-defs-changed after a successful SETUP_REPO so
              -- the frontend's session-scoped Agent dropdown re-fetches (the
              -- clone may have introduced repo-local .agents/ defs). The
              -- existing BeAgentDefsChanged event is reused (§3.6).
              eRes <- handleSetupRepo sendDeps sId url mBranch
              when (isRight eRes) $
                broadcastAgentDefsChanged (adBroker deps)
              respond (handleSetupRepoResponse eRes)
    -- GET /api/sessions/:id/agents — the session-scoped agent-defs list
    -- (workdir ⊕ user, workdir-wins). Returns 200 + AgentInfo[] with
    -- isDefault per §3.2 (repo agents.md > user default_agent > none);
    -- 404 for an unknown session (no session.json). The frontend's
    -- Session setup Agent dropdown populates from this (W3).
    (m', ["api", "sessions", sid, "agents"]) | m' == methodGet -> do
      case mkSessionId sid of
        Left e -> respond (errJson status400 ("invalid session id: " <> e))
        Right sId -> respond =<< handleSessionAgents deps sId
    -- GET /api/sessions/:id/subagents — the sub-agents this session started,
    -- as the panel lists them. Read from each child's agent.json, bounded.
    (m', ["api", "sessions", sid, "subagents"]) | m' == methodGet ->
      case mkSessionId sid of
        Left e -> respond (errJson status400 ("invalid session id: " <> e))
        Right sId -> respond =<< handleSessionSubagents deps sId
    -- POST /api/sessions/:id/subagents/:child/again — start a new run of the
    -- same agent with the same goal.
    (m', ["api", "sessions", sid, "subagents", child, "again"]) | m' == methodPost ->
      case (mkSessionId sid, mkSessionId child) of
        (Left e, _) -> respond (errJson status400 ("invalid session id: " <> e))
        (_, Left e) -> respond (errJson status400 ("invalid child session id: " <> e))
        (Right sId, Right cId) -> respond =<< handleSubagentAgain deps sId cId
    -- POST /api/sessions/:id/subagents/:child/stop — stop one sub-agent and
    -- its descendants, and nothing else.
    (m', ["api", "sessions", sid, "subagents", child, "stop"]) | m' == methodPost ->
      case (mkSessionId sid, mkSessionId child) of
        (Left e, _) -> respond (errJson status400 ("invalid session id: " <> e))
        (_, Left e) -> respond (errJson status400 ("invalid child session id: " <> e))
        (Right sId, Right cId) -> respond =<< handleSubagentStop deps sId cId
    -- GET /api/sessions/:id/workdir — returns the session's workdir
    -- absolute path as JSON: {"path": "<path>"}. The path is computed
    -- from the security config: local mode →
    -- @<cache>/workdirs/<sid>@; remote mode →
    -- @<remote-workspace>/workdirs/<sid>@. The frontend uses this for
    -- the "open session workdir in Files" link in the chat header.
    -- POST /api/sessions/:id/attachments?name=<file name>&uploadId=<id> —
    -- store one attached file or image (the raw body) in the session's
    -- working copy ('Seal.Gateway.Attachments'). A repeated uploadId gets
    -- the first answer.
    (m', ["api", "sessions", sid, "attachments"]) | m' == methodPost ->
      respond =<< handleAttachmentUpload deps sid req
    -- GET /api/sessions/:id/attachments/:attachmentId — an attached image
    -- served inline for preview (allowlisted raster type, nosniff), any
    -- other attachment (or ?download=1) as a download.
    (m', ["api", "sessions", sid, "attachments", aid]) | m' == methodGet ->
      respond =<< handleAttachmentGet deps sid aid req
    (m', ["api", "sessions", sid, "workdir"]) | m' == methodGet ->
      case mkSessionId sid of
        Left e -> respond (errJson status400 ("invalid session id: " <> e))
        Right sId -> respond =<< handleSessionWorkdir deps sId
    -- PUT /api/sessions/:id/description — set or clear the user-set
    -- display title for a session (the chat-header pencil). Body:
    -- {"description":"<text>"} (empty/missing/whitespace clears it).
    -- Persists via 'updateSessionDescription' (a field on session.json)
    -- and triggers a lists broadcast so the sidebar picks up the new
    -- label without a refresh. Returns 200 {ok:true} on success, 404
    -- when the session has no session.json on disk, 400 on invalid JSON.
    (m', ["api", "sessions", sid, "description"]) | m' == methodPut -> do
      body <- collectBody req
      case mkSessionId sid of
        Left e  -> respond (errJson status400 ("invalid session id: " <> e))
        Right sId -> respond =<< handleSessionDescription deps sId body
    -- PUT /api/sessions/:id/archived — set or clear the archive flag. Body:
    -- {"archived": true|false}. Persists via 'updateSessionArchived' (a marker
    -- file in the session directory). Returns 200 {ok:true} on success, 404
    -- when the session has no session.json on disk, 400 on invalid JSON or a
    -- missing/non-boolean @archived@ field.
    (m', ["api", "sessions", sid, "archived"]) | m' == methodPut -> do
      body <- collectBody req
      case mkSessionId sid of
        Left e  -> respond (errJson status400 ("invalid session id: " <> e))
        Right sId -> case parseArchivedFlag body of
          Nothing       -> respond (errJson status400 "missing or invalid 'archived' field")
          Just archived -> respond =<< handleSessionArchived deps sId archived
    -- PUT /api/sessions/:id/mark — set or clear the session's mark. Body:
    -- {"mark": "on_hold"|"done"|"abandoned"|"active"}. Persists via
    -- 'updateSessionMark' (a marker file beside `archived`). Returns 200
    -- {ok:true}, 404 when the session has no session.json, 400 for a
    -- malformed id or a word outside the closed set. The 400 texts are fixed
    -- and never echo the caller-supplied id.
    (m', ["api", "sessions", sid, "mark"]) | m' == methodPut -> do
      body <- collectBody req
      case mkSessionId sid of
        Left _   -> respond (errJson status400 "invalid session id")
        Right sId -> case parseMarkField body of
          Nothing    -> respond (errJson status400 "missing or invalid 'mark' field")
          Just mark  -> respond =<< handleSessionMark deps sId mark
    -- PUT /api/sessions/:id/prompt — set or clear an ad-hoc system prompt
    -- override for the session (the Session setup screen's "Use a one-off
    -- agent file" upload). Body: {"prompt":"<text>"} (empty/missing
    -- clears). When set, 'plainTurn' uses this verbatim as the system
    -- prompt instead of the bound agent's 'adSystem'. Returns 200 {ok:true}
    -- on success, 404 when the session doesn't exist.
    (m', ["api", "sessions", sid, "prompt"]) | m' == methodPut -> do
      body <- collectBody req
      case mkSessionId sid of
        Left e  -> respond (errJson status400 ("invalid session id: " <> e))
        Right sId -> respond =<< handleSessionPrompt deps sId body
    -- PUT /api/sessions/:id/agent — bind (or clear) the session's agent
    -- definition. Body: {"agent":"<id>"} (empty/missing clears). Persists
    -- the updated 'SessionMeta' to disk so subsequent /send turns pick up
    -- the new system prompt. Returns 200 {ok:true} on success, 404 when
    -- the session doesn't exist, 400 on an invalid agent id.
    (m', ["api", "sessions", sid, "agent"]) | m' == methodPut -> do
      body <- collectBody req
      case mkSessionId sid of
        Left e  -> respond (errJson status400 ("invalid session id: " <> e))
        Right sId -> respond =<< handleSessionAgent deps sId body
    -- PUT /api/sessions/:id/seal-front-matter — set whether the harness
    -- injects its own front matter (the static guidance blocks, the
    -- auto-loaded seal-usage skill, the codegraph skill, and the
    -- available-skills / available-agents catalogs) into this session's
    -- system prompt. Body: {"enabled": true|false}. When false, the
    -- system prompt is the selected agent's prompt and nothing else.
    -- Persists to session.json so subsequent /send turns pick it up.
    -- Returns 200 {ok:true} on success, 404 when the session doesn't
    -- exist, 400 on an invalid body or a missing/non-boolean 'enabled'.
    (m', ["api", "sessions", sid, "seal-front-matter"]) | m' == methodPut -> do
      body <- collectBody req
      case mkSessionId sid of
        Left e  -> respond (errJson status400 ("invalid session id: " <> e))
        Right sId -> respond =<< handleSessionSealFrontMatter deps sId body
    -- GET /api/sessions/:id/questions -> the session's pending ASK_HUMAN
    -- questions (oldest-first). The frontend renders these as dismissible
    -- prompts; the operator answers via POST .../questions/:qid/answer or
    -- cancels via POST .../questions/:qid/cancel. Requires 'adSend' (the
    -- 'AskReplyStore' lives on the 'SendDeps'); returns [] when unwired.
    -- GET /api/sessions/:id/state -> what the session is doing right now:
    -- its current turn, the reply being streamed, its open questions, and
    -- the number of the last stream event this reflects ('seq'). 404 with
    -- code session_not_found for an unknown session.
    (m', ["api", "sessions", sid, "state"]) | m' == methodGet ->
      case mkSessionId sid of
        Left e -> respond (errJson status400 ("invalid session id: " <> e))
        Right sId -> respond =<< handleSessionState deps sId
    (m', ["api", "sessions", sid, "questions"]) | m' == methodGet ->
      case adSend deps of
        Nothing -> respond (jsonLBS status200 (A.encode ([] :: [Value])))
        Just _sendDeps -> respond =<< handleListQuestions deps sid
    -- POST /api/sessions/:id/questions/:qid/answer -> deliver the operator's
    -- approval scope OR a free-text answer to a pending ASK_HUMAN question,
    -- unblocking the agent-loop thread. Body: {"scope":"once|for_session|
    -- always|rejected"} (the confirmation gate) OR {"answer":"<text>"} (an
    -- ASK_HUMAN reply — a chosen option label or a typed "Other"). Both
    -- fields present → 400 (ambiguous); neither → 400. Returns 200
    -- {ok:true, accepted:true} when the answer was accepted, or
    -- {ok:true, accepted:false} when already answered/cancelled/unknown.
    -- A malformed ask id or body yields 400.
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
    -- POST /api/sessions/:id/questions/:qid/cancel -> cancel a pending
    -- ASK_HUMAN question (the operator dismissed it). Returns 200
    -- {ok:true, cancelled:true} when the question was pending and is now
    -- cancelled, or 200 {ok:true, cancelled:false} when it was already
    -- resolved or unknown. A malformed ask id yields 400.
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
    -- T11: GET /api/agents -> the agent defs. @isDefault@ is a UI
    -- convenience; it's resolved against 'adDefaultAgent' (the configured
    -- @default_agent@ id) by name. The full def (provider/model/system/
    -- tools/timestamps) is returned so the Agents CRUD UI can render + edit
    -- every field. The @name@ field carries the agent's id (not the
    -- human-readable display name) so the frontend can echo it back as
    -- @body.agent@ / PUT /agent and the backend can re-validate it via
    -- 'mkAgentDefId'. The display name lives in the def's frontmatter.
    (m', ["api", "agents"]) | m' == methodGet -> do
      defs <- adbList (adAgentDefs deps)
      mDef <- adDefaultAgent deps
      respond (jsonLBS status200 (A.encode (map (agentInfoJson mDef) defs)))
    -- GET /api/agents/default -> the configured default agent id (or null).
    -- Must precede the /api/agents/:id routes so "default" isn't captured
    -- as an agent id.
    (m', ["api", "agents", "default"]) | m' == methodGet ->
      respond =<< handleAgentGetDefault deps
    -- PUT /api/agents/default -> set the default agent. Body:
    -- {"agent":"<id>"} to set, {"agent":null} (or empty) to clear. Persists
    -- to config.toml so the change survives restarts. 400 on a malformed
    -- id; 404 when the named agent doesn't exist.
    (m', ["api", "agents", "default"]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< handleAgentSetDefault deps body
    -- GET /api/agents/:id -> a single agent def by id. 404 when absent or
    -- the id fails 'mkAgentDefId'.
    (m', ["api", "agents", aid]) | m' == methodGet ->
      respond =<< handleAgentGet deps aid
    -- POST /api/agents -> create a new agent def. The id is the caller's
    -- (must pass 'isValidAgentDefId'); provider/model/system/tools are
    -- optional. Returns 201 + the created def on success, 400 on a bad id
    -- or invalid body. If a def with the id already exists, it is REPLACED
    -- (matching the backend's idempotent 'adbUpdate').
    (m', ["api", "agents"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< handleAgentCreate deps body
    -- PUT /api/agents/:id -> replace an existing agent def. The body may
    -- omit the id (it's taken from the path); the path id must pass
    -- 'isValidAgentDefId'. Returns 200 + the updated def on success, 400 on
    -- a bad id or invalid body, 404 when no def exists at that id.
    (m', ["api", "agents", aid]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< handleAgentUpdate deps aid body
    -- DELETE /api/agents/:id -> remove a def. Idempotent (204 whether or
    -- not the def existed). 400 on a malformed id.
    (m', ["api", "agents", aid]) | m' == methodDelete ->
      respond =<< handleAgentDelete deps aid
    -- GET /api/tools -> the tools an agent can be given, by name, in the
    -- order the model is offered them.
    (m', ["api", "tools"]) | m' == methodGet ->
      respond (jsonOk (A.toJSON [ A.object [ "name" .= n ] | OpName n <- sessionToolNames ]))
    -- GET /api/skills -> all skills, sorted by id.
    (m', ["api", "skills"]) | m' == methodGet -> do
      skills <- sbList (adSkills deps)
      respond (jsonLBS status200 (A.encode (map skillInfoJson skills)))
    -- GET /api/skills/:id -> a single skill by id. 404 when absent or the id
    -- fails 'mkSkillId'.
    (m', ["api", "skills", sid]) | m' == methodGet ->
      respond =<< handleSkillGet deps sid
    -- POST /api/skills -> create a new skill. The id is the caller's; the
    -- body must include @description@ and @body@. Returns 201 + the created
    -- skill. Replaces an existing skill with the same id (idempotent
    -- 'sbCreate').
    (m', ["api", "skills"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< handleSkillCreate deps body
    -- PUT /api/skills/:id -> replace an existing skill. Body may omit the
    -- id (taken from the path). Returns 200 + the updated skill, or 404
    -- when no skill exists at that id.
    (m', ["api", "skills", sid]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< handleSkillUpdate deps sid body
    -- DELETE /api/skills/:id -> remove a skill. Idempotent (204 whether or
    -- not the skill existed). 400 on a malformed id.
    (m', ["api", "skills", sid]) | m' == methodDelete ->
      respond =<< handleSkillDelete deps sid
    -- GET /api/repos -> all repos in the registry. A corrupt repos.toml
    -- surfaces as 500 (NOT a silent empty list — the AC5/S2 mitigation).
    (m', ["api", "repos"]) | m' == methodGet -> do
      eRepos <- rrhList (adRepoRegistry deps)
      case eRepos of
        Left err -> respond (errJson status500 err)
        Right rs -> respond (jsonLBS status200 (A.encode (map repoInfoJson rs)))
    -- POST /api/repos -> create/replace a repo (idempotent upsert, 201).
    (m', ["api", "repos"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< handleRepoCreate deps body
    -- GET /api/repos/:id -> a single repo by id. 404 when absent, 400 on a
    -- malformed id.
    (m', ["api", "repos", rid]) | m' == methodGet ->
      respond =<< handleRepoGet deps rid
    -- PUT /api/repos/:id -> replace an existing repo (ids are stable; no
    -- rename). 200 on success, 404 when the id doesn't already exist, 400
    -- on a malformed id or invalid body.
    (m', ["api", "repos", rid]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< handleRepoUpdate deps rid body
    -- DELETE /api/repos/:id -> remove a repo. Idempotent (204 whether or
    -- not the repo existed). 400 on a malformed id.
    (m', ["api", "repos", rid]) | m' == methodDelete ->
      respond =<< handleRepoDelete deps rid
    -- GET /api/repos/:id/deploy-key -> the deploy-key public key + setup
    -- instructions (host-aware). 404 if the repo is absent or not a
    -- deploy-key repo; 400 on a malformed id.
    (m', ["api", "repos", rid, "deploy-key"]) | m' == methodGet ->
      respond =<< handleRepoDeployKey deps rid
    -- POST /api/repos/:id/deploy-key/generate -> rotation: generate a new
    -- keypair (overwrites the encrypted keyfile + passphrase) + returns the
    -- new public key + instructions. 404/400 as above.
    (m', ["api", "repos", rid, "deploy-key", "generate"]) | m' == methodPost ->
      respond =<< handleRepoDeployKeyGenerate deps rid
    -- POST /api/repos/:id/check -> can Seal read the repository with its
    -- saved sign-in? 200 {ok:true, how, latencyMs} or {ok:false, cause,
    -- error}; 400 bad id, 404 unknown repo, vault not open -> the locked
    -- vault answer. Nothing is stored.
    (m', ["api", "repos", rid, "check"]) | m' == methodPost ->
      respond =<< handleRepoCheck deps rid
    -- GET /api/repos/:id/branches -> the repository's branches and its
    -- default one, read from the same probe as the check. 200 {ok:true,
    -- branches, default, truncated} or {ok:false, cause, error}; 400 bad
    -- id, 404 unknown repo, vault not open -> the locked vault answer.
    (m', ["api", "repos", rid, "branches"]) | m' == methodGet ->
      respond =<< handleRepoBranches deps rid
    -- GET /api/secrets -> all vault key names (values are NEVER returned).
    -- 500 when the vault is unconfigured/locked. Trust boundary:
    -- loopback-only, matching /api/repos.
    (m', ["api", "secrets"]) | m' == methodGet ->
      respond =<< handleSecretList deps
    -- POST /api/secrets -> store a secret (upsert). Body: {name, value}.
    -- Returns 201 + {"name": ...} (the value is never echoed). 400 on a
    -- missing/empty name or value. 500 when the vault is unconfigured/locked.
    (m', ["api", "secrets"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedSecrets =<< handleSecretPut deps body
    -- PUT /api/secrets/:name -> update a secret (upsert). Body: {value}.
    -- The name is taken from the path. Returns 200 + {"name": ...}.
    -- 400 on a missing/empty value. 500 when the vault is
    -- unconfigured/locked.
    (m', ["api", "secrets", sname]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedSecrets =<< handleSecretUpdate deps sname body
    -- DELETE /api/secrets/:name -> remove a secret. Idempotent (204
    -- whether or not the key existed). 500 when the vault is
    -- unconfigured/locked.
    (m', ["api", "secrets", sname]) | m' == methodDelete ->
      respond =<< announceSaved deps ChangedSecrets =<< handleSecretDelete deps sname
    -- T11: GET /api/providers -> every provider Seal knows how to build, each
    -- flagged with whether it is *configured* (has a usable credential or is
    -- keyless). The frontend renders all supported providers in the "new tab"
    -- form, marking the unconfigured ones so the user knows which still need
    -- a key. @isDefault@ / @defaultModel@ are UI conveniences not threaded into
    -- 'ApiDeps' for T11, so only @name@ + @configured@ are emitted.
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
    -- GET /api/providers/all -> ALL known providers with full status
    -- details (authStatus, isDefault, defaultModel, baseUrl) for the
    -- ProvidersView CRUD page. Literal "all" must precede :p/models.
    (m', ["api", "providers", "all"]) | m' == methodGet ->
      respond =<< handleProvidersAll deps
    -- POST /api/providers -> add/update a provider (store API key in vault,
    -- seed config defaults). 201 on success, 400 on unknown provider.
    (m', ["api", "providers"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedProviders =<< handleProviderCreate deps body
    -- GET /api/providers/default -> the configured default provider.
    -- Literal "default" must precede :name variable routes.
    (m', ["api", "providers", "default"]) | m' == methodGet ->
      respond =<< handleProviderDefaultGet deps
    -- PUT /api/providers/default -> set or clear the default provider.
    -- Literal "default" must precede :name variable routes.
    (m', ["api", "providers", "default"]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedProviders =<< handleProviderDefaultPut deps body
    -- PUT /api/providers/:name -> update a provider's config (rotate key,
    -- set base_url / default_model). 200 on success, 400 on unknown.
    -- Literal "default" must precede this (WU-3).
    (m', ["api", "providers", p]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedProviders =<< handleProviderUpdate deps p body
    -- DELETE /api/providers/:name -> remove vault credentials + clear default.
    (m', ["api", "providers", p]) | m' == methodDelete -> do
     resp <- handleProviderDelete deps p
     -- A removed provider's remembered model names go with it.
     when (statusIsSuccessful (responseStatus resp)) $
       lmForget (sdListedModels (adSetup deps)) p
     respond =<< announceSaved deps ChangedProviders resp
    -- GET /api/providers/:name/icon — proxy the provider's favicon.
    -- Fetches the root page, extracts <link rel="icon">, and returns the
    -- image bytes with the correct Content-Type. 404 when no icon found.
    (m', ["api", "providers", p, "icon"]) | m' == methodGet ->
      respond =<< handleProviderIcon deps p
    -- T11: GET /api/providers/:p/models -> a STATIC list of models for the
    -- provider (the real /v1/models upstream call needs vault credentials +
    -- a live HTTP request and is out of scope). Context windows come from
    -- 'Seal.Providers.ContextWindow'.
    (m', ["api", "providers", p, "models"]) | m' == methodGet ->
      respond (jsonLBS status200 (A.encode (providerModelsJson p)))
    -- T11: GET /api/providers/:p/models/:m/context -> the context-window +
    -- max-output-tokens for the model (from 'Seal.Providers.ContextWindow').
    (m', ["api", "providers", _p, "models", m, "context"]) | m' == methodGet ->
      respond (jsonOk (object
        [ "contextWindow" .= modelContextWindow m
        , "maxOutputTokens" .= modelMaxOutputTokens m
        ]))
    -- GET /api/channels -> the configured chat channels (multi-instance
    -- Signal/Telegram). Returns a JSON array of channel detail objects
    -- (camelCase: id, kind, label, account, textChunkLimit, allowFrom,
    -- authStatus). Legacy [signal]/[telegram] sections are migrated into
    -- the channel map on load (design §3.3).
    (m', ["api", "channels"]) | m' == methodGet ->
      respond =<< handleChannelsList deps
    -- POST /api/channels -> create a new channel. Body (snake_case):
    -- {id, kind, label?, account?, token?, text_chunk_limit?, allow_from?}.
    -- Validates id (mkChannelId), kind (signal/telegram), duplicate (409).
    -- Telegram tokens stored in vault. Returns 201 + detail.
    (m', ["api", "channels"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedChannels =<< handleChannelCreate deps body
    -- PUT /api/channels/:id -> update an existing channel's fields. Body
    -- (snake_case, all optional): {label?, account?, token?, text_chunk_limit?,
    -- allow_from?}. kind is immutable. 404 for unknown id. Rotates vault
    -- key if token present (Telegram). Returns 200 + detail.
    (m', ["api", "channels", cid]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedChannels =<< handleChannelUpdate deps cid body
    -- DELETE /api/channels/:id -> remove a channel. Idempotent (204 for
    -- missing). Deletes the Telegram vault key. Nullifies the legacy
    -- [signal]/[telegram] field when the id is a legacy default.
    (m', ["api", "channels", cid]) | m' == methodDelete ->
      respond =<< announceSaved deps ChangedChannels =<< handleChannelDelete deps cid
    -- GET /api/ui/state -> the persisted last-chosen "new tab" options and
    -- the custom-model id history. The frontend loads this on mount so the
    -- form opens with the last-used selection; the custom-model combobox
    -- is populated from the history list.
    -- GET /api/settings/attachments -> the attachment limits, their
    -- defaults and bounds. PUT changes them (checked; written atomically).
    (m', ["api", "settings", "attachments"]) | m' == methodGet ->
      respond =<< handleAttachmentSettingsGet deps
    (m', ["api", "settings", "attachments"]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedAttachments =<< handleAttachmentSettingsPut deps body
    -- GET /api/settings/context -> the context-warning threshold, its
    -- default and bounds. PUT changes it (checked; written atomically).
    (m', ["api", "settings", "context"]) | m' == methodGet ->
      respond =<< handleContextSettingsGet deps
    (m', ["api", "settings", "context"]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedContext =<< handleContextSettingsPut deps body
    (m', ["api", "ui", "state"]) | m' == methodGet -> do
      st <- getUiState (adUiState deps)
      respond (jsonLBS status200 (A.encode (uiStateJson st)))
    -- PUT /api/ui/state -> replace the last-chosen options. The body is the
    -- `last_options` object (the frontend's NewTabSpec shape). Custom-model
    -- history is NOT touched here (it's append-only via /api/ui/custom-models).
    (m', ["api", "ui", "state"]) | m' == methodPut -> do
      body <- collectBody req
      case A.decode body :: Maybe A.Value of
        Just v  -> respond =<< handleUiStatePut deps v
        Nothing -> respond (errJson status400 "invalid JSON body")
    -- POST /api/ui/custom-models -> add a custom model id to the persisted
    -- history. Body: { "model": "<id>" }. Idempotent + deduped + capped.
    (m', ["api", "ui", "custom-models"]) | m' == methodPost -> do
      body <- collectBody req
      case A.decode body :: Maybe A.Value of
        Just v  -> respond =<< handleUiCustomModelAdd deps v
        Nothing -> respond (errJson status400 "invalid JSON body")
    -- POST /api/ui/repos -> add a repo URL to the persisted history. Body:
    -- { "url": "<url>" }. Idempotent + deduped + capped. The "set up repo"
    -- combo box records a URL here on submit so the history populates.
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
    -- POST /api/sessions/new — create a bare session (no tab attached) and
    -- focus it. The "Recent Sessions +" button calls this. Body is optional
    -- (provider/model/agent override config defaults when present, matching
    -- POST /api/tabs/new's provider branch).
    (m', ["api", "sessions", "new"]) | m' == methodPost -> do
      body <- collectBody req
      case A.decode body :: Maybe A.Value of
        Just v  -> respond =<< handleSessionNew deps v
        Nothing -> respond =<< handleSessionNew deps (A.object [])
    -- POST /api/sessions/:id/new — rebind the tab (if any) bound to :id to a
    -- fresh session, and return the new sid + tab_index + rebound flag +
    -- rebind_error. Body is optional (provider/model/channel overrides). The
    -- old session is kept on disk. 404 when :id doesn't resolve to an
    -- on-disk session (matches handleSessionPrompt/handleSessionAgent —
    -- prevents orphan-session spam).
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
    -- GET /api/files — directory listing (file explorer). Non-loopback guard +
    -- Origin header validation. Path query param defaults to $HOME when absent.
    (m', ["api", "files"]) | m' == methodGet ->
      respond =<< handleFilesList deps req
    -- GET /api/files/content — file content as JSON (text, paged, binary-aware).
    (m', ["api", "files", "content"]) | m' == methodGet ->
      respond =<< handleFileContent deps req
    -- GET /api/files/download — raw file download as application/octet-stream.
    (m', ["api", "files", "download"]) | m' == methodGet ->
      respond =<< handleFileDownload deps req
    -- GET /api/files/stat — file metadata (size + mtime) for chunked downloads.
    (m', ["api", "files", "stat"]) | m' == methodGet ->
      respond =<< handleFileStat deps req
    -- GET /api/files/download/manifest — O(1) chunk manifest for resumable downloads.
    (m', ["api", "files", "download", "manifest"]) | m' == methodGet ->
      respond =<< handleFileManifest deps req
    -- GET /api/files/download/chunk — a single byte range of a file.
    (m', ["api", "files", "download", "chunk"]) | m' == methodGet ->
      respond =<< handleFileChunk deps req
    -- GET /api/files/site/:root/*rest — the static-site preview. A
    -- variable-length arm (the `Rest` RouteSeg in DispatchRoutes.hs), so it
    -- is a cons pattern rather than a list: :root is the previewed folder and
    -- :rest is the path inside it (zero or more segments).
    (m', "api" : "files" : "site" : root : rest) | m' == methodGet ->
      respond =<< handleSiteFile deps root rest
    -- POST /api/files/site-preview — mint a preview-origin token for a
    -- folder. The second listener serves the folder at /s/<token>/… on its
    -- own origin, where script may run; the folder is pinned HERE, so the
    -- URL carries only the token.
    (m', ["api", "files", "site-preview"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< handleMintSitePreview deps body
    (m', ["api", "openapi.json"]) | m' == methodGet ->
      respond (jsonLBS status200 encodeOpenApi)
    (m', ["api", "openapi"]) | m' == methodGet ->
      respond (responseLBS status200 [("Content-Type", "text/html")] swaggerUiHtml)
    -- GET /api/cron -> list all cron jobs (cheap fields, no next-fire).
    (m', ["api", "cron"]) | m' == methodGet ->
      respond =<< handleCronList deps
    -- POST /api/cron -> create a new cron job (disabled by default).
    (m', ["api", "cron"]) | m' == methodPost -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedSchedules =<< handleCronCreate deps body
    -- GET /api/cron/:id -> read a single cron job (full fields + next_fire).
    (m', ["api", "cron", jid]) | m' == methodGet ->
      respond =<< handleCronGet deps jid
    -- PUT /api/cron/:id -> update a cron job (partial patch).
    (m', ["api", "cron", jid]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedSchedules =<< handleCronUpdate deps jid body
    -- DELETE /api/cron/:id -> delete a cron job (idempotent, 204).
    (m', ["api", "cron", jid]) | m' == methodDelete ->
      respond =<< announceSaved deps ChangedSchedules =<< handleCronDelete deps jid
    -- A preflight for a mutation no longer gets a CORS grant (see below), so a
    -- cross-origin ``simple'' request never reaches the handler either.
    (_m', _) | requestMethod req == methodOptions ->
      respond (responseLBS status204 [] "")
    _ -> respond (responseLBS status404 [("Content-Type", "application/json")] "{\"error\":\"not found\"}")

-- | Pass a save's response on, first telling every open page that @area@
-- changed when the save succeeded (a 2xx). A refused or failed save
-- announces nothing.
announceSaved :: ApiDeps -> ChangedArea -> Response -> IO Response
announceSaved deps area resp = do
  when (statusIsSuccessful (responseStatus resp)) $
    broadcastChanged (adBroker deps) area
  pure resp

-- | A static Swagger UI page that fetches @\/api\/openapi.json@ and renders
-- the spec. Served at @GET \/api\/openapi@ (no external dependencies — the
-- Swagger UI dist is loaded from @unpkg.com@).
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

-- ---------------------------------------------------------------------------
-- Cron CRUD handlers
-- ---------------------------------------------------------------------------

-- | List all cron jobs as JSON summaries. The summary omits @next_fire@
-- (which requires a timezone load per job) and includes
-- @consecutive_failures@ (the signal that a job is failing).
handleCronList :: ApiDeps -> IO Response
handleCronList deps = do
  jobs <- csList (adCronStore deps) False
  pure (jsonLBS status200 (A.encode (map cronJobSummaryJson jobs)))

-- | Create a cron job. The body is parsed into a dedicated input record
-- (never into 'CronJob' -- no mass assignment). The job defaults to
-- @enabled = false@ unless the body says otherwise.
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

-- | Read a single cron job by id, including @next_fire@.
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

-- | Update a cron job (partial patch). Validates exactly as create.
handleCronUpdate :: ApiDeps -> Text -> BL.ByteString -> IO Response
handleCronUpdate deps jidText body =
  case mkCronJobId jidText of
    Left e -> pure (errJson status400 ("invalid cron job id: " <> e))
    Right jid -> case A.decode body :: Maybe A.Value of
      Nothing -> pure (errJson status400 "invalid JSON body")
      Just v -> case parseCronUpdateInput v of
        Left e -> pure (errJson status400 e)
        Right upd -> do
          -- Made on the job as stored now, so a change Seal made since the
          -- read to an edited part (e.g. switching it off) makes a save
          -- with that read's version stale; a recorded run doesn't.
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

-- | Delete a cron job. Idempotent (204 whether or not it existed).
handleCronDelete :: ApiDeps -> Text -> IO Response
handleCronDelete deps jidText =
  case mkCronJobId jidText of
    Left e -> pure (errJson status400 ("invalid cron job id: " <> e))
    Right jid -> do
      _ <- CronOps.deleteJob (adCronStore deps) jid
      pure noContent

-- | The parts of a schedule a person edits, plus whether it is on: what its
-- @version@ is computed from. Run bookkeeping (last run, run count,
-- failures in a row, update time) is left out, so a run doesn't make an
-- open edit stale; the scheduler switching it off does.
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

-- | The list-summary JSON shape: omits @next_fire@, includes
-- @consecutive_failures@.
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

-- | The detail JSON shape: includes @next_fire@.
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

-- | The create-input record. Dedicated type so a client cannot set
-- @created_at@, @run_count@, @consecutive_failures@, or @last_fire@.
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


-- | The largest client-log body accepted: enough for a line and a few
-- fields, small enough that the sink can never be used to buffer anything.
maxClientLogBytes :: Int
maxClientLogBytes = 8192

-- | Write one browser log line to the gateway's log. The body is
-- @{"level": "info"|"warn"|"debug", "msg": "..."}@; the message is capped
-- and stripped of line breaks so a client cannot forge extra log lines.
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

-- | Read the entire request body (collect chunks until empty).
collectBody :: Request -> IO BL.ByteString
collectBody req = go []
  where
    go acc = do
      chunk <- getRequestBodyChunk req
      if BC.null chunk
        then pure (BL.fromChunks (reverse acc))
        else go (chunk : acc)

-- | Flatten 'Maybe (Maybe a)' to 'Maybe a'. Used for optional JSON fields
-- parsed with Aeson '.:?' which returns @Maybe (Maybe a)@ — absent is
-- @Nothing@, present is @Just (Maybe a)@.
flattenMaybe :: Maybe (Maybe a) -> Maybe a
flattenMaybe Nothing = Nothing
flattenMaybe (Just x) = x

-- | Enrich an inbound 'MessageSource' with the web gateway's
-- passkey / client-ip information without rejecting the source.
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

-- | Derive the client IP address for an inbound API request, preferring a
-- (single-valued) @X-Forwarded-For@ or @X-Real-IP@ header (the first
-- comma-separated entry) and falling back to the WAI connection's
-- 'remoteHost'. Returns 'Nothing' when no address can be derived.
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

-- | Push a fresh @lists@ snapshot to every WS subscriber. Called after
-- every state change that affects the sidebar partition (W6 broadcast
-- trigger). No-op when 'adBroker' is 'Nothing' (tests without a broker).
-- The WS envelope (@{"type": "lists", ...}@) is added by
-- 'Seal.Gateway.Broadcast.broadcastListsSnapshot'.
triggerBroadcast :: ApiDeps -> IO ()
triggerBroadcast deps =
  case adBroker deps of
    Nothing      -> pure ()
    Just broker  -> broadcastListsSnapshot broker (adTabsHandle deps) (srPaths (adSessionRuntime deps))

-- | Parse the @url@ (required) and @branch@ (optional) fields from a POST
-- /setup-repo body. 'Nothing' when the body is not a JSON object or @url@
-- is missing, blank, or a non-string. The branch is 'Nothing' when the
-- field is absent, @null@, a non-string, or blank/whitespace — only a
-- non-blank string is a branch. Both values are returned as parsed (the
-- SETUP_REPO input parser in 'Seal.Gateway.Send' trims and validates).
parseSetupRepoBody :: BL.ByteString -> Maybe (Text, Maybe Text)
parseSetupRepoBody body =
  case A.decode body :: Maybe A.Value of
    Just (A.Object o) -> case KeyMap.lookup (Key.fromText "url") o of
      Just (A.String t) | not (T.null (T.strip t)) ->
        Just (t, branchOf o)
      _ -> Nothing
    _ -> Nothing
  where
    -- An absent, null, non-string, or blank @branch@ means "the remote's
    -- default branch"; a non-string is never read as a branch.
    branchOf o = case KeyMap.lookup (Key.fromText "branch") o of
      Just (A.String b) | not (T.null (T.strip b)) -> Just b
      _ -> Nothing

-- | Agent-metadata cache env for API-driven scans, or 'Nothing' when there is
-- no remote machine to cache against.
--
-- __IO now, because the coordinates moved.__ Before this feature the single
-- remote came straight out of the already-loaded 'SecurityConfig'. Now every
-- machine lives in @machines.toml@, so answering "what are the session
-- machine's coordinates" means reading that file — and the machine registry is
-- boot-only config, which is why it is re-read here rather than snapshotted on
-- 'ApiDeps' (an operator who adds a machine should not have to restart).
--
-- In local mode the workdir IS local, so the per-file crawl has no SSH round
-- trips to amortize and there is deliberately no cache: 'Nothing'.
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

-- | Build the @POST /api/sessions/:id/setup-repo@ response from the
-- 'Either' returned by 'Seal.Gateway.Send.handleSetupRepo': 400 carrying
-- the error text (invalid url/branch, unknown session, dispatch failure,
-- clone failure) or 200 @{ok:true, message}@ carrying the opcode's text
-- result. Exported so the mapping is unit-testable.
handleSetupRepoResponse :: Either Text Text -> Response
handleSetupRepoResponse eRes =
  case eRes of
    Left err -> errJson status400 err
    -- The opcode dispatched + recorded into the transcript. Return
    -- ok:true with the opcode's message text so the frontend can show
    -- it (and the user sees the result in the chat transcript too).
    Right msg -> jsonOk (object [ "ok" .= True, "message" .= msg ])

-- | Map an integer HTTP status code to a 'Status'. The send outcome carries
-- an Int (so 'Seal.Gateway.Send' doesn't depend on @http-types@); this
-- rehydrates it. Unknown codes fall back to 500.
statusFromInt :: Int -> Status
statusFromInt 200 = status200
statusFromInt 400 = status400
statusFromInt 404 = status404
statusFromInt 409 = status409
statusFromInt 413 = status413
statusFromInt 502 = status502
statusFromInt 500 = status500
statusFromInt _   = status500

-- | Parse the @kind@ field from a JSON body.
parseKind :: A.Value -> Maybe Text
parseKind (A.Object o) = case KeyMap.lookup (Key.fromText "kind") o of
  Just (A.String k) -> Just k
  _                 -> Nothing
parseKind _ = Nothing

-- | Parse the @provider@ and @model@ fields from a POST /api/tabs/new body.
-- Defaults to @("ollama", "llama3.2")@ when either is missing — the frontend
-- always sends both (the NewTabComposer preselects them), so the fallback is
-- purely defensive.
parseProviderModel :: A.Value -> (Text, Text)
parseProviderModel v = case v of
  A.Object o ->
    let lookupT k = case KeyMap.lookup (Key.fromText k) o of
          Just (A.String t) | not (T.null t) -> Just t
          _                                   -> Nothing
    in ( fromMaybe "ollama" (lookupT "provider")
       , fromMaybe "llama3.2" (lookupT "model") )
  _ -> ("ollama", "llama3.2")

-- | Parse the optional @agent@ field from a POST /api/tabs/new body into an
-- 'AgentDefId'. Returns 'Nothing' when absent/empty/invalid.
parseAgentField :: A.Value -> Maybe AgentDefId
parseAgentField (A.Object o) =
  case KeyMap.lookup (Key.fromText "agent") o of
    Just (A.String t) | not (T.null t) -> eitherToMaybe (mkAgentDefId t)
    _                                  -> Nothing
  where eitherToMaybe (Right x) = Just x
        eitherToMaybe (Left _)   = Nothing
parseAgentField _ = Nothing

-- | Handle POST /api/tabs/new.
handleTabNew :: ApiDeps -> A.Value -> IO Response
handleTabNew deps v =
  case parseKind v of
    Nothing       -> pure (errJson status400 "missing or invalid 'kind' field")
    Just "shell"  -> pure (errJson status501 "shell/ssh tabs require Phase 4 untrusted execution")
    Just "ssh"    -> pure (errJson status501 "shell/ssh tabs require Phase 4 untrusted execution")
    Just "attach" -> pure (errJson status501 "attach flow goes through /api/adopt")
    Just "provider" -> do
      -- Mint the session id first, then insert the tab, and only persist
      -- session.json AFTER the tab insert succeeds. If the insert fails
      -- (full tab list, or a rare I2 collision), no session.json is left
      -- on disk — otherwise the orphaned session would surface in Recent
      -- Sessions with no tab to back it. newSessionMeta mints the id
      -- without touching disk; saveSessionMeta writes the atomically.
      --
      -- Branching (see Seal.Session.Branch) rides on THIS arm: three
      -- cases, distinguished by the two optional branch fields.
      let paths = srPaths (adSessionRuntime deps)
          (provider, model) = parseProviderModel v
          mAgent = parseAgentField v
          mBranchFrom = parseBranchFrom v
          mBranchLen  = parseBranchConvLen v
          mMachine    = parseMachineField v
      case (mBranchFrom, mBranchLen) of
        -- A client that sends branch_from IS branching. Silently handing
        -- it an empty session is the exact bug this feature fixes, so a
        -- missing anchor is a loud error — reachable from a stale cached
        -- bundle, since a render index like "12" is a valid SessionId.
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
                      -- No tab for it: the fork goes, folder and all.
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
        -- Inserting a tab does not validate that the session exists, so a
        -- well-formed id for a deleted session would create a dead tab.
        -- Mirror handleSessionRebindNew's existence guard.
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

-- | The non-branching provider path, extracted so the branch cases above
-- stay readable. Mints, inserts the tab, then persists — the original
-- ordering, unchanged.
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

-- | Parse the optional @branch_from@ field (a PARENT SESSION id).
parseBranchFrom :: A.Value -> Maybe SessionId
parseBranchFrom v = case v of
  A.Object o -> case KeyMap.lookup (Key.fromText "branch_from") o of
    Just (A.String t) -> either (const Nothing) Just (mkSessionId (T.strip t))
    _                 -> Nothing
  _ -> Nothing

-- | Read the optional @machine@ field from a new-tab body.
--
-- Parsed as raw text and handed to 'mkMachineName' by the store; a name that
-- does not validate is stored as-is and then rejected by the resolver on the
-- first turn, which is the same treatment an unknown name gets from the model.
-- The picker only ever offers names from @GET \/api\/machines@, so an invalid
-- value here means a hand-written request.
parseMachineField :: Value -> Maybe MachineName
parseMachineField v =
  case parseMaybe (withObject "body" (.:? "machine")) v
         :: Maybe (Maybe Text) of
    Just (Just raw) | not (T.null (T.strip raw)) -> toName (T.strip raw)
    _                                           -> Nothing
  where
    toName t
      -- `local` is reserved: 'mkMachineName' refuses it by design, so it comes
      -- from the registry's own constant rather than a parse.
      | t == "local" = Just localMachineName
      | otherwise = case mkMachineName t of
          Right nm -> Just nm
          Left _   -> Nothing

-- | Validate an optional @machine@ field from a session-creation body against
-- the LIVE machine registry, so the chat-channel @/new@ path fails exactly as
-- the registry @/new@ path does: an unknown or forbidden name is a @400@ here,
-- before any session is minted, rather than a session that resolves to the
-- default machine on its first turn.
--
-- An absent or blank field means the default machine, resolved NOW and
-- recorded (the implicit @local@ included), so the session keeps running where
-- it started when the default changes later. 'Right Nothing' only when there
-- is no default to resolve (unreadable @machines.toml@, or no selectable
-- machine): the session then resolves at call time, as before.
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

-- | Read the raw optional @machine@ text from a request body. Absent, blank,
-- or non-string yields 'Nothing'.
lookupMachineText :: A.Value -> Maybe Text
lookupMachineText v = case v of
  A.Object o -> case KeyMap.lookup (Key.fromText "machine") o of
    Just (A.String t) | not (T.null (T.strip t)) -> Just (T.strip t)
    _ -> Nothing
  _ -> Nothing

-- | Parse the optional @branch_conv_len@ field: a non-negative
-- conversation length. Absent, non-numeric, or negative ⇒ 'Nothing'.
parseBranchConvLen :: A.Value -> Maybe Int
parseBranchConvLen v = case v of
  A.Object o -> case KeyMap.lookup (Key.fromText "branch_conv_len") o of
    Just (A.Number n) ->
      let i = round n :: Int
      in if i >= 0 then Just i else Nothing
    _ -> Nothing
  _ -> Nothing

-- | Parse the @session_id@ field of a @POST /api/tabs/new {kind:"resume"}@ body.
parseResumeSessionId :: A.Value -> Maybe SessionId
parseResumeSessionId v = case v of
  A.Object o -> case KeyMap.lookup (Key.fromText "session_id") o of
    Just (A.String t) -> either (const Nothing) Just (mkSessionId t)
    _                 -> Nothing
  _ -> Nothing

-- | Handle @POST /api/tabs/:index/rename@. Body: @{"label": "<text>"}@.
-- Replies @200 {ok, tab_index, label}@, @404@ when the index is out of range,
-- @400@ on a missing/blank label.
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

-- | Parse the @label@ field of a @POST /api/tabs/:index/rename@ body.
-- A missing, blank, or non-string label is rejected.
parseLabelBody :: BL.ByteString -> Maybe Text
parseLabelBody body =
  case A.decode body :: Maybe A.Value of
    Just (A.Object o) -> case KeyMap.lookup (Key.fromText "label") o of
      Just (A.String t) | not (T.null (T.strip t)) -> Just (T.strip t)
      _ -> Nothing
    _ -> Nothing

-- | Handle POST /api/sessions/new — create a bare session (no tab attached)
-- and return its id. The "Recent Sessions +" button calls this. Body is
-- optional; provider/model/agent override the CONFIG defaults when present
-- — so a user who configured `default_provider = "anthropic"` gets
-- anthropic as the default, not a hardcoded fallback. When the body omits
-- a field, the config default applies; when no default agent is
-- configured, the session starts unbound. Does NOT touch TabsHandle.
--
-- The optional boolean @headless@ field selects the session's channel label:
-- @true@ labels it @"bg"@ (a background session, invisible to Active Tabs
-- because 'Seal.Core.TurnEngine.shouldAutoTab' is @False@ for that label),
-- anything else @"web"@. Everything else — no tab, one broadcast — is
-- identical for both.
--
-- With @branch_from@ (a session id) and @branch_conv_len@ the new session is
-- a fork of that session: see 'handleSessionFork'.
handleSessionNew :: ApiDeps -> A.Value -> IO Response
handleSessionNew deps v = case (parseBranchFrom v, parseBranchConvLen v) of
  (Just _, Nothing) ->
    pure (errJson status400
           "branch_from requires branch_conv_len (the conversation \
           \length to inherit from the parent session)")
  (Just parentSid, Just n) -> handleSessionFork deps parentSid n
  (Nothing, _) -> handleBareSessionNew deps v

-- | A fork made without a tab: a new session that starts with the first
-- @n@ conversation lines of @parentSid@, keeps its provider, model and
-- agent, and links back to it. Tabs in use don't matter, and a fork that
-- fails leaves no folder ('forkSession'). 404 when the parent is unknown.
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
      -- An agent named in the request is the person's choice: a repository
      -- cloned into the session later does not replace it. The same holds
      -- for a provider or model named in the request.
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
    -- Absent, null, or non-boolean @headless@ means "not headless" (the
    -- web UI omits the field entirely).
    lookupBodyBool k = case objOf v >>= KeyMap.lookup (Key.fromText k) of
      Just (A.Bool b) -> b
      _               -> False
    eitherToMaybe (Right x) = Just x
    eitherToMaybe (Left _)  = Nothing

-- | Handle POST /api/sessions/:id/new — rebind the tab (if any) bound to
-- :id to a fresh session, and return the new sid + tab_index + rebound
-- flag. The old session is kept on disk (still in /session list). 404 when
-- :id doesn't resolve to an on-disk session (prevents orphan-session spam;
-- matches handleSessionPrompt/handleSessionAgent).
--
-- The optional body carries @{provider?, model?, channel?}@:
--
--   * an absent @provider@\/@model@ inherits the old session's value, so a
--     mid-session @\/model use@ survives @\/new@;
--   * an absent @channel@ means @"web"@;
--   * @agent@ is ALWAYS resolved from the config defaults
--     ('resolveDefaultAgent') — the old session's agent is deliberately not
--     inherited (D8, golden parity).
--
-- A failed rebind answers @200@ with @rebound: false@ and the raw
-- @rebind_error@ instead of a @400@: the session is minted before the
-- rebind, so a 4xx would discard the id the caller needs to print both the
-- warning and the confirmation line.
handleSessionRebindNew :: ApiDeps -> Text -> A.Value -> IO Response
handleSessionRebindNew deps sidTxt body =
  case mkSessionId sidTxt of
    Left e  -> pure (errJson status400 ("invalid session id: " <> e))
    Right oldSid -> do
      -- Validate the optional machine BEFORE minting: an unknown or forbidden
      -- name must fail at /new time with the valid choices, exactly as the
      -- registry /new path does, rather than mint a session that cannot run.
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

-- | The response body of @POST \/api\/sessions\/:id\/new@. Pure, so the
-- rebind-failure branch (reachable only via an out-of-range race or a
-- same-millisecond sid collision) is pinned by a unit test rather than an
-- unreliable integration test.
--
-- @tab_index@ is 'Nothing' when no tab was bound to the old session; when a
-- tab was bound it is the index of the tab we attempted to rebind (on
-- failure that tab stays bound to the old session). @rebind_error@ carries
-- the raw 'rebindTabH' error text; a 'Nothing' here serialises to JSON null.
rebindNewResponse :: Text -> Maybe Int -> Bool -> Maybe Text -> Text -> Text -> A.Value
rebindNewResponse newSid mTabIndex rebound mRebindError provider model = object
  [ "session_id"   .= newSid
  , "tab_index"    .= mTabIndex
  , "rebound"      .= rebound
  , "rebind_error" .= mRebindError
  , "provider"     .= provider
  , "model"        .= model
  ]

-- | Look up a non-empty string field of a JSON body. A missing body, a
-- non-object body, an empty string and a non-string value all read as
-- 'Nothing' (so the caller's default applies).
bodyStr :: Text -> A.Value -> Maybe Text
bodyStr k (A.Object o) = case KeyMap.lookup (Key.fromText k) o of
  Just (A.String t) | not (T.null t) -> Just t
  _                                 -> Nothing
bodyStr _ _ = Nothing

-- | Handle @GET \/api\/commands@ — the slash-command menu, one entry per
-- registered 'CommandSpec' in registry order. Canonical names only (aliases
-- are never advertised). Returns @[]@ when the send plumbing is unwired: the
-- registry lives on 'SendDeps', so a gateway without it has no menu.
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

-- | A global write lock serializing all @machines.toml@ mutations. Matches the
-- 'configWriteLock' pattern in "Seal.Config.File" — a top-level
-- @unsafePerformIO (newMVar ())@ with @{-# NOINLINE #-}@. Prevents the
-- lost-update race when two browser tabs mutate @machines.toml@ concurrently.
{-# NOINLINE machinesWriteLock #-}
machinesWriteLock :: MVar ()
machinesWriteLock = unsafePerformIO (newMVar ())

-- | Handle @GET \/api\/machines@ — the execution machines registry for the
-- web UI. Returns a rich per-entry shape: each machine has its config fields
-- (host, user, port, workspace), selection status, a reason if unusable, and a
-- display summary. The top-level @default@ field (string or null) is preserved
-- for the new-tab picker's backward compat.
--
-- A malformed @machines.toml@ yields an empty machine list rather than a 500.
-- The picker's job is to show what may be chosen; if nothing can be resolved,
-- showing nothing (and letting the first tool call explain why) is better than
-- a request that fails in a way the UI cannot render.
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

-- | Build a JSON entry for one selectable machine in the list response.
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

-- | Build a JSON entry for a rejected machine (configured but unusable).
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

-- | Strip the "machines.toml: machine \"x\" is unusable: " prefix from
-- 'renderMachineConfigError' so the UI doesn't repeat the name.
strippedReason :: MachineName -> RejectReason -> Text
strippedReason nm r =
  let full = renderMachineConfigError nm r
      marker = "is unusable: "
  in case T.breakOn marker full of
       (_, rest) | not (T.null rest) -> T.strip (T.drop (T.length marker) rest)
       _                             -> full

-- | Extract the host Text from an 'SshConfig'.
sshHostText :: SshConfig -> Text
sshHostText sc = getSshHost (scHost sc)

-- | Extract the user Text from an 'SshConfig'.
sshUserText :: SshConfig -> Text
sshUserText sc = getSshUser (scUser sc)

-- | Extract the workspace Text from an 'SshConfig'.
sshWorkspaceText :: SshConfig -> Text
sshWorkspaceText sc = getRemotePath (scWorkspace sc)

-- | How a machine request wants its authentication settled. WU-3 understands
-- @key@, @none@ and @generate@ (with an optional pending token); @password@ is
-- WU-4's and is not parsed here.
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

-- | The persisted method selector for an intent. Anything but password is the
-- historical key mode, which the file spells by omitting @auth@.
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

-- | @POST \/api\/machines\/:name\/key@ — mint a pending keypair without
-- touching the machine's live key. Returns @201 {pending_key, public_key}@.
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

-- | @DELETE \/api\/machines\/:name\/key\/:token@ — discard a pending keypair
-- and its pending passphrase. 204 whether or not it still existed.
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

-- | @POST \/api\/machines\/key\/classify@ — report the algorithm of an
-- operator-supplied key file. Canonicalises both the path and the Seal home
-- and refuses a path under it; otherwise reads a bounded regular-file prefix
-- with no subprocess and no vault.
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


-- | Handle @GET \/api\/machines\/:name@ — full config for one machine.
-- Returns 404 for unknown machines. Special-cases @local@ with a synthetic
-- detail (is_local true, host "this machine", empty user/workspace, port 0).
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

-- | The synthetic detail for the @local@ machine.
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

-- | Build a machine detail JSON object (the GET /:name and POST/PUT response).
machineDetailJson :: Text -> MachineFileConfig -> Bool -> Bool -> Maybe Text -> Maybe Text -> Bool -> Value
machineDetailJson name mfc isDef isLocal mPub mKeyAlg sealOwned = object
  [ "name" .= name
  , "host" .= fromMaybe "" (mfcHost mfc)
  , "user" .= fromMaybe "" (mfcUser mfc)
  , "port" .= fromMaybe 22 (mfcPort mfc)
  , "workspace" .= fromMaybe "" (mfcWorkspace mfc)
  , "is_default" .= isDef
  , "is_local" .= isLocal
  -- The configured value is echoed back so the editor can show what is set.
  -- An empty string means "generate"; null means "not set".
  , "key" .= mfcKey mfc
  -- The PUBLIC key only, and only when Seal can read it without touching the
  -- private half. Never the passphrase (which lives in the vault) and never
  -- the private key. Mirrors the @deploy_key_public@ precedent on SourceRepo.
  , "key_public" .= mPub
  -- The key file's public-key algorithm, parsed with no passphrase and no
  -- subprocess. Null when there is no key or it cannot be classified.
  , "key_algorithm" .= mKeyAlg
  , "auth" .= mfcAuth mfc
  , "password_set" .= (mfcAuth mfc == Just "password")
  , "key_seal_owned" .= sealOwned
  -- Recorded by Test connection, never typed by the operator. Advisory.
  , "os" .= mfcOs mfc
  ]

-- | Pure validation of machine input fields (the create path). Returns
-- 'Left' with a human-readable error message on validation failure, or
-- 'Right' with a validated 'MachineFileConfig' (identity always 'Nothing' —
-- the CRUD API never sets it).
--
-- Validation rules:
--
--   1. Name via 'mkMachineName' (rejects @"local"@, @"."@, @".."@, leading
--      dash\/dot, invalid chars, too long).
--   2. Additionally reject @"default"@ (route collision with
--      @PUT \/api\/machines\/default@).
--   3. Host required (non-empty), 'isLoopbackHost' rejects loopback.
--   4. User required (non-empty).
--   5. Workspace required (non-empty).
--   6. Port optional, 1-65535, defaults to 22.
validateMachineInput
  :: Text          -- ^ name
  -> Text          -- ^ host
  -> Text          -- ^ user
  -> Maybe Int     -- ^ port (optional, defaults to 22)
  -> Text          -- ^ workspace
  -> Maybe FilePath -- ^ key (optional: 'Nothing' = unset, 'Just ""' = generate)
  -> Either Text MachineFileConfig
validateMachineInput name host user mPort workspace mKey = do
  -- 1. Name validation via mkMachineName
  _ <- case mkMachineName name of
    Left e -> Left e
    Right mn -> Right mn
  -- 2. Reject "default" (route collision)
  if name == "default"
    then Left "machine name \"default\" is reserved"
    else do
      -- 3. Host required + loopback check
      let trimmedHost = T.strip host
      if T.null trimmedHost
        then Left "host is required"
        else if isLoopbackHost trimmedHost
          then Left ("host \"" <> trimmedHost <> "\" is this machine")
          else do
            -- 4. User required
            let trimmedUser = T.strip user
            if T.null trimmedUser
              then Left "user is required"
              else do
                -- 5. Workspace required
                let trimmedWs = T.strip workspace
                if T.null trimmedWs
                  then Left "workspace is required"
                  else do
                    -- 6. Port range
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

-- | Wrap 'validateMachineInput' with a 409 collision check against the
-- existing 'MachinesConfig'. Returns 'Either (Status, Text) MachineFileConfig'
-- so the handler can distinguish 400 (validation) from 409 (duplicate).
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

-- | Handle @POST \/api\/machines@ — create a new machine. Validates via
-- 'validateNewMachine', inserts into @machines.toml@, returns 201 with the
-- machine detail. 400 on validation error, 409 on duplicate name.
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
          -- An auth-bearing request changes what an empty key field means:
          -- `{auth:'key'}` on Add means "no key", not "generate".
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
                            -- The first machine in a remote-only install becomes
                            -- the default. Without this there is no default and
                            -- no local, so every new session fails with
                            -- NoMachineSelected. An install where local is
                            -- allowed keeps its implicit local default.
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

-- | Handle @PUT \/api\/machines\/:name@ — update an existing machine. Partial
-- patch semantics: absent fields preserve the existing value. @mfcIdentity@ is
-- always preserved from the existing config (never touched by the CRUD API).
-- 404 for unknown machines, 400 for @local@.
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
                        -- @null@ (absent) preserves the stored key; a string
                        -- replaces it. @"\"\"@ means "generate a new one" only
                        -- when no auth intent is present.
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
                          -- Clearing is config-first and needs no journal.
                          AuthNone -> pure (Right Nothing)
                          -- Password auth wins; the key line is left untouched.
                          AuthPassword -> pure (Right (mfcKey existing))
                          AuthGenerate (Just token)
                            | not (isValidPendingToken token) ->
                                pure (Left (KeyRefused
                                  "that pending key token is not valid; press Create key again"))
                            | otherwise -> pure (Right (Just (generatedKeyPath paths mn)))
                          AuthGenerate Nothing -> pure (Left (KeyRefused
                            "there is no pending key to save; press Create key first"))
                          -- @{auth:'key'} with no path on an existing machine
                          -- keeps the stored key; an unrelated edit cannot clear it.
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
                                    -- A successful clear is config-first; only
                                    -- now remove the Seal-owned files and the
                                    -- machine's secrets.
                                    when (mAuth == AuthNone) (clearMachineSecrets deps paths mn existing)
                                    -- Switching away from password forgets it;
                                    -- the save still succeeds.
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

-- | Save the config, promoting a pending key as part of the same commit. The
-- caller holds both locks.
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

-- | Store (or replace) a machine's login password. Never writes plaintext.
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

-- | Best-effort deletion of the secrets a cleared machine owned: only a
-- Seal-owned keyfile (never a user path), the machine passphrase and password.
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

-- | Validate the present fields in a partial-patch update. Only non-empty
-- values are checked; a present-but-empty string is a validation error.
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

-- | Handle @DELETE \/api\/machines\/:name@ — delete a machine. 204 idempotent
-- (a missing machine is not an error). Clears @mcDefault@ if the deleted
-- machine was the default. 400 for @local@.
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
            -- Clean up a keyfile Seal generated, and only one Seal generated.
            -- The test is a prefix check against Seal's own key directory, not
            -- a judgement about the path: a user-supplied key can never live
            -- there, so a machine that pointed at someone's ~/.ssh/id_ed25519 is
            -- guaranteed to leave it alone. There is no case in which reading
            -- a config field is grounds for deleting a file we did not create.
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
                -- The machine's passphrase is an orphan now; best effort.
                mh <- readIORef (vrHandleRef (adVault deps))
                forM_ mh $ \vh -> case mkMachineName name of
                  Left _ -> pure ()
                  Right mn -> do
                    _ <- vhDelete vh (machinePassphraseVaultKey mn)
                    _ <- vhDelete vh (machinePasswordVaultKey mn)
                    pure ()
                broadcastMachinesChanged (adBroker deps)
                pure noContent

-- | Handle @POST \/api\/machines\/:name\/test@ — Test connection.
--
-- Three things happen, in the order a person would do them:
--
--   1. __The key is settled first.__ A machine whose key Seal cannot use cannot
--      be tested, and this is where the operator finds that out — at the field,
--      not mid-session. A supplied encrypted key gets its passphrase stored here
--      (the human typed it into this request), which is the same rule as save
--      time: ask once, while someone is present.
--   2. __The machine is reached__ ('probeMachineConnection'), which reports
--      unreachable versus unpinned-host-key versus command-ran distinctly.
--   3. __The discovered OS is recorded on the machine__, so anything that later
--      wants the platform does not have to ask again.
--
-- Test connection never *silently* trusts a new host key. It reports the
-- unpinned key with its fingerprint; only a request that echoes the same
-- fingerprint pins it, so a button labelled "test" cannot adopt a machine
-- without the human seeing what they are trusting. A changed key is refused.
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
              -- Fields for testing a machine that has not been saved yet (the
              -- Add machine form). When a field is present it wins over what is
              -- stored, so the operator tests what they are about to add rather
              -- than what happens to be on disk.
              mHost = flattenMaybe (parseMaybe (withObject "test" (.:? "host")) v)
              mUser = flattenMaybe (parseMaybe (withObject "test" (.:? "user")) v)
              mPort = flattenMaybe (parseMaybe (withObject "test" (.:? "port")) v)
              mWs   = flattenMaybe (parseMaybe (withObject "test" (.:? "workspace")) v)
              -- The key is a field the test depends on, so it is merged like the
              -- rest. Omitting it was why an unsaved machine was tested with
              -- whatever ssh found by default instead of the key on screen: an
              -- encrypted key was never exercised, so its passphrase was never
              -- asked for and the machine "answered" via the agent.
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
                -- What to test: the unsaved fields when given, else the stored row.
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
                        -- The key-based modes keep their existing save-time
                        -- classification; password and pending were settled above.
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
                                    -- Only a saved machine can have its OS
                                    -- recorded; an unsaved one will get it on
                                    -- the next test after it is added.
                                    unless unsaved (recordDiscoveredOs paths deps name (ctOs test))
                                    pure (jsonOk (object
                                      [ "ok" .= ctOk test
                                      , "os" .= fmap osText (ctOs test)
                                      , "error" .= ctFailure test
                                      , "host_key" .= (Nothing :: Maybe Value)
                                      ]))
-- | Whether the host key may be used for this test. An unpinned key is
-- returned to the UI with its fingerprint; confirming the same fingerprint
-- pins it in the harness-owned known-hosts file and lets the test run. A key
-- that changed between the prompt and the confirmation is not pinned.
--
-- @ssh-keyscan@ fetches each requested key type over its own connection and
-- prints them as they answer, so the order of the keys it returns is not
-- stable. Confirm by matching the human's fingerprint against every presented
-- key, not against whichever line happened to arrive first.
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

-- | An empty machine row, for testing fields that are not stored yet.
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

-- | Build the 'SshConfig' for a stored machine row, for a connection test.
--
-- The same smart constructors and the same known-hosts file as resolution, so a
-- test reaches the machine exactly the way a session would. 'Left' is a
-- configuration problem the operator has to fix, phrased for a human.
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

-- | Handle @PUT \/api\/machines\/default@ — set or clear the default machine.
-- Body: @{"name": "linux-builder"}@ or @{"name": null}@. Validates the name
-- against the resolved registry (includes @local@ when @allow_localhost@).
-- 400 for an unknown or unselectable machine.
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
                      -- Check membership against the resolved registry. The
                      -- @local@ machine is in @regMachines@ (when
                      -- @allow_localhost@ is on) but @mkMachineName "local"@
                      -- returns 'Left' (reserved), so we compare by raw text
                      -- via 'machineNameText' instead. This lets the operator
                      -- set @local@ as the default (design §2.8).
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


-- | Handle PUT /api/sessions/:id/archived. Sets or clears the archive flag
-- via 'updateSessionArchived'; archiving also closes the session's tab.
-- Returns 200 {ok:true} on success, 404 when the session has no
-- @session.json@ on disk.
handleSessionArchived :: ApiDeps -> SessionId -> Bool -> IO Response
handleSessionArchived deps sid archived = do
  ok <- updateSessionArchived (srPaths (adSessionRuntime deps)) sid archived
  if not ok then pure (errJson status404 "session not found") else do
    -- Archiving closes the session's own tab, so the client need not look
    -- it up by position. Attached channels hear of it like any tab close.
    when archived $ do
      closed <- closeTabForSession (adTabsHandle deps) sid
      when closed (adTabCloseNotifier deps (BoundSession sid))
    triggerBroadcast deps
    pure (jsonOk (object ["ok" .= True]))

-- | Handle PUT /api/sessions/:id/mark. Body: {"mark": <word>}. Persists via
-- 'updateSessionMark' (a marker file in the session directory, beside
-- @archived@). Returns 200 {ok:true}, 404 when the session has no
-- @session.json@, 400 for an invalid id or a word outside the closed set.
--
-- A non-active mark closes the session's own tab, exactly as archiving does,
-- so the tab slot is freed and attached channels learn the chat address is
-- gone. A running turn is NOT stopped: a mark files a session, it does not
-- end one.
handleSessionMark :: ApiDeps -> SessionId -> SessionMark -> IO Response
handleSessionMark deps sid mark = do
  ok <- updateSessionMark (srPaths (adSessionRuntime deps)) sid mark
  if not ok then pure (errJson status404 "session not found") else do
    -- Only a non-active mark closes the tab. `active` clears the mark and
    -- deliberately does NOT open one: an idle, tabless session stays in
    -- Recent, exactly as {"archived": false} leaves one without a tab. It is
    -- not a second way back to Active tabs — a message is (design §5.3).
    unless (markAllowsTab mark) $ do
      closed <- closeTabForSession (adTabsHandle deps) sid
      when closed (adTabCloseNotifier deps (BoundSession sid))
    triggerBroadcast deps
    pure (jsonOk (object ["ok" .= True]))

-- | Parse the @mark@ field of a PUT /api/sessions/:id/mark body. 'Nothing'
-- for a missing field, a non-string, or a word outside the closed set — the
-- route turns that into a fixed 400.
parseMarkField :: BL.ByteString -> Maybe SessionMark
parseMarkField body =
  case A.decode body :: Maybe A.Value of
    Just (A.Object o) -> case KeyMap.lookup (Key.fromText "mark") o of
      Just (A.String t) -> either (const Nothing) Just (parseMark t)
      _                 -> Nothing
    _ -> Nothing

-- | Handle PUT /api/sessions/:id/description. Parses the @description@
-- field from the body (an empty/missing/whitespace value clears it),
-- and persists via 'updateSessionDescription'. Triggers a lists broadcast
-- so the sidebar picks up the new label without a refresh. Returns 200
-- {ok:true} on success, 404 when the session has no @session.json@ on
-- disk, 400 on invalid JSON.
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

-- | Handle GET /api/sessions/:id/agents — the session-scoped agent-defs
-- list (workdir ⊕ user, workdir-wins). Returns 200 + the unioned
-- @AgentInfo[]@ with @isDefault@ per §3.2:
--
--   1. If the user's configured @default_agent@ resolves (id is in the
--      union), that def is @isDefault=true@.
--   2. Else if @agents-md@ (the repo's @.agents\/agents.md@) is in the
--      union, it is @isDefault=true@ (the repo default fallback).
--   3. Else no entry is marked default.
--
-- 404 for an unknown session (no @session.json@). 200 + user-only defs for
-- a known session with an empty/missing workdir (the workdir contributes
-- @[]@). Reuses 'agentInfoJson' for the wire shape so the frontend's
-- | Build 'CloneDeps' from 'ApiDeps' for 'mkSessionExec' in
-- 'handleSessionAgents'. Mirrors 'mkCloneDepsFromSend' but sources from
-- 'ApiDeps' fields. The ssh-agent is real; pinned host keys are
-- compile-time-embedded.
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

-- 'AgentInfo'/'AgentDefInfo' types deserialize unchanged.
handleSessionAgents :: ApiDeps -> SessionId -> IO Response
handleSessionAgents deps sid = do
  let paths = srPaths (adSessionRuntime deps)
      metaPath = sessionMetaPath paths sid
  exists <- doesFileExist metaPath
  if not exists
    then pure (errJson status404 "session not found")
    else do
      -- Production: build the session exec through the SHARED cache (same
      -- instance the turn engine uses) so the remote mkdir -p bootstrap and
      -- the workdir discovery scan each run once per session, not once per
      -- frontend fetch. The adMkSessionExec seam (tests) bypasses the cache.
      -- This session's recorded machine, so the exec (and therefore the
      -- discovery scan) follows the machine the session is on rather than the
      -- current default.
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
          -- One shared scan; serve the union from a static backend.
          (workdirDefs, _) <-
            cachedWorkdirScan cache sid wfs (seWorkspaceRoot exec) metaEnv
          staticAgentDefBackend workdirDefs
        Nothing -> workdirAgentDefBackend wfs
      let unionBackend = unionAgentDefBackend workdirBackend (adAgentDefs deps)
      defs <- adbList unionBackend
      mDefaultId <- adDefaultAgent deps
      -- Precedence: repo agents.md > user default_agent > none. The repo's
      -- project-level agents.md is the initial selection when it exists
      -- (it carries the project's intended persona); the user's configured
      -- default_agent is the fallback when no repo agents.md is present.
      let mUserDefault = mDefaultId >>= rightToMaybe . mkAgentDefId
          mEffectiveDefault
            | Just agentsMd <- agentsMdInUnion defs = Just agentsMd
            | userDefaultResolves defs mUserDefault = mUserDefault
            | otherwise = Nothing
      pure (jsonLBS status200 (A.encode (map (agentInfoJson (fmap agentDefIdText mEffectiveDefault)) defs)))
  where
    userDefaultResolves ds (Just aid) = any ((== aid) . adId) ds
    userDefaultResolves _ Nothing = False
    -- The repo default is the prefixed agents-md def (e.g.
    -- @vtag--agents-md@). The prefix is the repo's top-level dir name, which
    -- varies per session, so we match by the @"--agents-md"@ suffix rather
    -- than the bare 'deriveAgentsMdId'. Returns the full prefixed id so the
    -- @isDefault@ flag is set on the right def.
    agentsMdInUnion ds =
      case [ adId d | d <- ds, "--agents-md" `T.isSuffixOf` agentDefIdText (adId d) ] of
        (aid:_) -> Just aid
        []      -> Nothing
    rightToMaybe (Right a) = Just a
    rightToMaybe (Left _) = Nothing

-- | The session's execution bundle, through the same shared cache the turn
-- engine uses (the 'adMkSessionExec' seam replaces it in tests).
sessionExecFor :: ApiDeps -> SendDeps -> SessionId -> IO SessionExec
sessionExecFor deps sendDeps sid = case adMkSessionExec deps of
  Just mk -> mk sid
  Nothing -> do
    let paths = srPaths (adSessionRuntime deps)
    cloneDeps <- cloneDepsForApiDeps deps
    -- The session's recorded machine, so files go where its work is.
    mMachine <- (>>= smMachine) <$> readSessionMeta paths sid
    mAdopt <- traverse ($ sid) (sdHostKeyAdoption sendDeps)
    sec <- readSecurityConfigOr deps
    cachedSessionExec (sdExecCache sendDeps) paths
      sec sid cloneDeps
      (fromMaybe mkRealRemoteRunner (sdRemoteRunner sendDeps)) mAdopt mMachine

-- | Handle POST /api/sessions/:id/attachments. The file name and the
-- client's upload id come in the query string (a header cannot carry every
-- file name), the declared type in @Content-Type@, the bytes as the raw
-- body, read only up to the limit. Same sign-in and cross-site guard as
-- every other mutating route.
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

-- | Handle GET /api/sessions/:id/attachments/:attachmentId.
--
-- The attachment is looked up among this session's uploads, then in the
-- session's own transcript (so sent attachments survive a restart). Its
-- bytes are read from the working copy and must still match the recorded
-- hash; a changed or missing file is 410.
--
-- An image is served inline only when the existing preview allowlist
-- ('inlineMediaTypeFor') types its stored name the same as its sniffed
-- media type, and never as SVG: an image attachment is PNG, JPEG, WebP or
-- GIF by its bytes. Everything else is the hardened download
-- (octet-stream, attachment, nosniff).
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

-- | The response for an attachment's bytes (see 'handleAttachmentGet').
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
    -- The stored name is letters, digits, '.', '-' and '_' only, so it is
    -- safe inside the quoted filename.
    stored = uploadNameText (_attachmentRef_file ref)
    nosniff = (mkHN "X-Content-Type-Options", "nosniff")
    body = BL.fromStrict bytes

-- | An attachment recorded in a session's conversation, by id.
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

-- | Handle GET /api/sessions/:id/workdir — returns the session's workdir
-- absolute path as JSON: @{"path": "<path>"}@. The path is computed from
-- the security config: local mode → @\<cache\>\/workdirs\/\<sid\>@ (via
-- 'sessionWorkdir'); remote mode →
-- @\<remote-workspace\>\/workdirs\/\<sid\>@ (via
-- 'remoteSessionWorkdirPath'). 404 when the session has no session.json
-- on disk.
handleSessionWorkdir :: ApiDeps -> SessionId -> IO Response
handleSessionWorkdir deps sid = do
  let paths = srPaths (adSessionRuntime deps)
      metaPath = sessionMetaPath paths sid
  exists <- doesFileExist metaPath
  if not exists
    then pure (errJson status404 "session not found")
    else do
      -- The workdir lives on the session's execution machine, and "the
      -- session's" is its /recorded/ machine ('smMachine') — not the current
      -- default, which may have moved since. A resumed session therefore reports
      -- the path where its work actually is. 'machineForSession' is the same
      -- resolver the turn engine uses, so the two cannot disagree about where a
      -- session runs.
      mSessionMeta <- readSessionMeta paths sid
      eReg <- adSecurityConfig deps >>= \case
        Left err -> pure (Left err)
        Right sec -> resolveRegistryForSecurity paths sec
      let wdPath = case (mSessionMeta, eReg) of
            (Just meta, Right reg) -> case machineForSession reg meta of
              Right (_, MtSsh sshCfg) -> remoteSessionWorkdirPath sshCfg sid
              _ -> T.pack (sessionWorkdir paths sid)
            -- An unresolvable machine falls back to the local path shape, so the
            -- frontend always has something to show. 'handleSessionAgents' is
            -- where an unusable machine surfaces as an error.
            _ -> T.pack (sessionWorkdir paths sid)
      pure (jsonLBS status200 (A.encode (object ["path" .= wdPath])))

-- | Parse the @archived@ boolean field from a PUT /api/sessions/:id/archived
-- body. Returns 'Nothing' when the body is invalid JSON or the field is
-- missing/non-boolean.
parseArchivedFlag :: BL.ByteString -> Maybe Bool
parseArchivedFlag body =
  case A.decode body :: Maybe A.Value of
    Just (A.Object o) -> case KeyMap.lookup (Key.fromText "archived") o of
      Just (A.Bool b) -> Just b
      _               -> Nothing
    _ -> Nothing

-- | Handle PUT /api/sessions/:id/prompt. Parses the @prompt@ field from
-- the body (an empty/missing value clears the override), trims it, and
-- persists via 'updateSessionSystemOverride'. The optional @name@ field
-- is a fallback display label (e.g. the uploaded filename) used when the
-- file content has no TOML frontmatter @id@. Returns 200 {ok:true} on
-- success, 404 when the session has no @session.json@ on disk, 400 on
-- invalid JSON.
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

-- | Handle PUT /api/sessions/:id/agent. Parses the @agent@ field from the
-- body (an empty/missing value clears the binding), validates it as an
-- 'AgentDefId', and persists the change via 'updateSessionAgent'. Returns
-- 200 {ok:true} on success, 404 when the session has no @session.json@ on
-- disk, 400 on an invalid agent id or JSON.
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

-- | Handle PUT /api/sessions/:id/seal-front-matter. Parses the @enabled@
-- boolean field from the body and persists it via
-- 'updateSessionSealFrontMatter'. When 'True' (the default), the harness
-- injects its front matter into the session's system prompt; when
-- 'False', the system prompt is the selected agent's prompt and nothing
-- else. Returns 200 {ok:true} on success, 404 when the session has no
-- @session.json@ on disk, 400 on invalid JSON or a missing/non-boolean
-- @enabled@ field.
handleSessionSealFrontMatter :: ApiDeps -> SessionId -> BL.ByteString -> IO Response
handleSessionSealFrontMatter deps sid body =
  case parseEnabledFlag body of
    Nothing -> pure (errJson status400 "missing or invalid 'enabled' field")
    Just enabled -> do
      ok <- updateSessionSealFrontMatter (srPaths (adSessionRuntime deps)) sid enabled
      pure (if ok then jsonOk (object ["ok" .= True])
                  else errJson status404 "session not found")

-- | Parse the @enabled@ boolean field from a PUT
-- /api/sessions/:id/seal-front-matter body. Returns 'Nothing' when the
-- body is invalid JSON or the field is missing/non-boolean. Mirrors
-- 'parseArchivedFlag'.
parseEnabledFlag :: BL.ByteString -> Maybe Bool
parseEnabledFlag body =
  case A.decode body :: Maybe A.Value of
    Just (A.Object o) -> case KeyMap.lookup (Key.fromText "enabled") o of
      Just (A.Bool b) -> Just b
      _               -> Nothing
    _ -> Nothing

-- | Parse the @agent@ field for PUT /api/sessions/:id/agent. Distinguishes
-- "absent/empty" (clear the binding) from "present but malformed" (400).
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

-- ── Agent CRUD ───────────────────────────────────────────────────────────

-- | Handle GET /api/agents/:id. Returns 200 + the def on success, 404 when
-- the def is absent, 400 on a malformed id.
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

-- | Handle POST /api/agents. The body carries @id@, optional @name@
-- (defaults to the id), @provider@, @model@, @system@, @tools@. Provenance
-- fields (@created_at@ / @updated_at@ / @session@) are stamped server-side
-- so the client cannot forge them. The id must pass 'isValidAgentDefId'.
-- An existing def with the same id is REPLACED (matches the idempotent
-- 'adbUpdate' semantics). Returns 201 + the created def.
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

-- | Handle PUT /api/agents/:id. The path id is authoritative for finding
-- the existing def; the body may carry a @new_id@ field to RENAME the def
-- (the old id is deleted, the new one is written — provenance is
-- preserved). Without @new_id@ the id is unchanged. The body may also
-- supply @name@ / @provider@ / @model@ / @system@ / @tools@. Returns 200 +
-- the updated def, 404 when no def exists at the path id, 400 on a bad id
-- or invalid @new_id@.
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

-- | Parse an optional @new_id@ field from a JSON body for rename-on-PUT.
-- Returns 'Nothing' when the field is absent or @null@; @Just (Left err)@
-- on a malformed value; @Just (Right aid)@ on a valid 'AgentDefId'.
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

-- | Handle DELETE /api/agents/:id. Idempotent: 204 whether or not the def
-- existed. 400 on a malformed id.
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

-- | When the configured default agent is @old@, point it at @new@ (or
-- clear it with 'Nothing'), so it never names an agent that is gone. Any
-- other default is left alone.
moveDefaultAgent :: ApiDeps -> AgentDefId -> Maybe AgentDefId -> IO (Either Text ())
moveDefaultAgent deps old new = do
  mDef <- adDefaultAgent deps
  if mDef /= Just (agentDefIdText old)
    then pure (Right ())
    else do
      let cfgPath = srConfigPath (adSessionRuntime deps)
      r <- updateRuntimeConfig cfgPath (\cfg -> cfg { rcDefaultAgent = agentDefIdText <$> new })
      pure (void r)

-- | Handle GET /api/agents/default. Returns 200 + {"agent": "<id>"} or
-- {"agent": null} when no default is configured.
handleAgentGetDefault :: ApiDeps -> IO Response
handleAgentGetDefault deps = do
  mDef <- adDefaultAgent deps
  pure (jsonOk (A.object [ "agent" .= mDef ]))

-- | Handle PUT /api/agents/default. Body: {"agent":"<id>"} to set,
-- {"agent":null} or {} to clear. Persists to config.toml via
-- 'updateRuntimeConfig' so the change survives restarts. The named agent
-- must exist (404 otherwise) so users can't set a default to a def that
-- isn't on disk. 400 on a malformed id or invalid JSON.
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

-- | Parse the @agent@ field from a PUT /api/agents/default body.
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

-- | Build an 'AgentDef' from a JSON body + the authoritative id. When
-- @mExisting@ is 'Just', provenance (@created_at@ / @session@) is preserved
-- from the existing def; otherwise both are stamped now (@session@ = @"web"@).
-- @updated_at@ is always re-stamped. The body may supply @name@ (defaults to
-- the id), @provider@ (default @""@), @model@ (default @""@), @system@
-- (default 'Nothing' when absent or @null@), and @tools@ (default 'AllowAll').
-- The spawn setting isn't edited here: an existing def keeps its own.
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

-- | Parse the @id@ field from a POST /api/agents body. Returns 'Left' with
-- an error message when absent, empty, or fails 'isValidAgentDefId'.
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

-- ── Skill CRUD ───────────────────────────────────────────────────────────

-- | Handle GET /api/skills/:id. Returns 200 + the skill on success, 404
-- when absent, 400 on a malformed id.
handleSkillGet :: ApiDeps -> Text -> IO Response
handleSkillGet deps sidTxt =
  case mkSkillId sidTxt of
    Left e  -> pure (errJson status400 ("invalid skill id: " <> e))
    Right sid -> do
      m <- sbRead (adSkills deps) sid
      case m of
        Nothing -> pure (errJson status404 "skill not found")
        Just s  -> pure (jsonOk (skillInfoJson s))

-- | Handle POST /api/skills. The body carries @id@, @description@, and
-- @body@. Provenance (@created_at@ / @updated_at@ / @session@) is stamped
-- server-side. An existing skill with the same id is REPLACED (matches the
-- idempotent 'sbCreate' semantics). Returns 201 + the created skill.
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

-- | Handle PUT /api/skills/:id. The path id is authoritative for finding
-- the existing skill; the body may carry a @new_id@ field to RENAME the
-- skill (old id deleted, new one written — provenance preserved). Without
-- @new_id@ the id is unchanged. Returns 200 + the updated skill, 404 when
-- no skill exists at the path id, 400 on a bad id or invalid @new_id@.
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
    -- After a rename or a group change the old file is removed, by the
    -- existing skill's own (group-qualified) id. When the new skill was
    -- written to the same file, nothing is removed.
    removeOldSkillFile existing s =
      unless (sameSkillFile existing s) $ sbDelete (adSkills deps) (skId existing)
    sameSkillFile a b =
      fmap T.strip (skGroup a) == fmap T.strip (skGroup b)
        && bareSkillIdText (skId a) == bareSkillIdText (skId b)

-- | Parse an optional @new_id@ field for rename-on-PUT of a skill.
-- 'Nothing' when absent/null/empty; @Just (Left err)@ on a malformed
-- value; @Just (Right sid)@ on a valid 'SkillId'.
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

-- | Handle DELETE /api/skills/:id. Idempotent: 204 whether or not the
-- skill existed. 400 on a malformed id.
handleSkillDelete :: ApiDeps -> Text -> IO Response
handleSkillDelete deps sidTxt =
  case mkSkillId sidTxt of
    Left e  -> pure (errJson status400 ("invalid skill id: " <> e))
    Right sid -> do
      sbDelete (adSkills deps) sid
      broadcastSkillsChanged (adBroker deps)
      pure noContent

-- | Build a 'Skill' from a JSON body + the authoritative id. When
-- @mExisting@ is 'Just', provenance (@created_at@ / @session@) is preserved
-- from the existing skill; otherwise both are stamped now (@session@ =
-- @"web"@). @updated_at@ is always re-stamped. The body may supply
-- @description@ (default @""@) and @body@ (default @""@).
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

-- | Parse the @id@ field from a POST /api/skills body. Returns 'Left' with
-- an error message when absent, empty, or fails 'mkSkillId'.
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

-- ── Repo CRUD ─────────────────────────────────────────────────────────────

-- | Map a 'SourceRepo' to the frontend's repo descriptor JSON. Uses the W1
-- 'ToJSON SourceRepo' instance (the credential object carries only vault
-- key /names/ + a public username — never secret bytes).
repoInfoJson :: SourceRepo -> Value
repoInfoJson = A.toJSON

-- | Handle GET /api/repos/:id. Returns 200 + the repo on success, 404 when
-- absent, 400 on a malformed id.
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

-- | Handle POST /api/repos. The body carries @id@, @url@, @vcs_kind@, and a
-- @credential@ object (@{kind, vault_key, username?}@). Validates the id
-- ('mkRepoId'), URL shape ('urlShapeValid'), host allow-list
-- ('parseRepoHost' + 'hostAllowed'), VCS kind, and credential kind. An
-- existing repo with the same id is REPLACED (idempotent upsert, mirrors
-- 'handleSkillCreate'). Returns 201 + the created descriptor. After a
-- successful write, a best-effort @gitCommitAll@ audit-commits
-- @repos.toml@ (a commit failure is swallowed — the registry write already
-- succeeded) and a @repos-changed@ WS broadcast is fired.
handleRepoCreate :: ApiDeps -> BL.ByteString -> IO Response
handleRepoCreate deps body =
  case A.decode body :: Maybe A.Value of
    Nothing -> pure (errJson status400 "invalid JSON body")
    Just v  -> case parseRepoFromBody v of
      Left e -> pure (errJson status400 e)
      Right repo -> do
        -- Check for generate_key: true (iff credential.kind == deploy_key).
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
            -- Generate the keypair + store the repo with the public key.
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
              -- A token is only meaningful for PAT/MachineUser credentials
              -- (the two token-bearing kinds); a deploy key's secret is
              -- server-generated via generate_key. Fail closed (400).
              pure (errJson status400 "token is only valid for pat/machine_user credentials")
            Just token -> do
              -- PAT/MachineUser: store the token in the vault under the
              -- repo's vault key BEFORE upserting the descriptor (mirrors
              -- generateDeployKey's vhPut-before-upsert ordering). The
              -- descriptor carries only the vault key NAME — never the token.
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
              -- Standard upsert (no token, no key generation). The vault is
              -- untouched — the operator may have pre-populated the token
              -- out-of-band via /vault add.
              eRes <- rrhMutate (adRepoRegistry deps) (upsertRepo repo)
              case eRes of
                Left err -> pure (errJson status500 err)
                Right _  -> do
                  bestEffortCommitRepos deps
                  broadcastReposChanged (adBroker deps)
                  pure (jsonCreated (repoInfoJson repo))

-- | Handle PUT /api/repos/:id. The path id is authoritative; the body must
-- carry @url@, @vcs_kind@, and @credential@ (the id may be omitted — it is
-- taken from the path). The id must ALREADY exist (404 otherwise); ids are
-- stable (no @new_id@ rename). Returns 200 + the updated descriptor on
-- success. Same validation + best-effort commit + broadcast as Create.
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
                  -- Preserve server-managed deploy-key state (the public
                  -- key + encrypted keyfile path) from the existing entry
                  -- when the PUT body keeps the same deploy-key credential.
                  -- The frontend's edit-mode Save never sends these fields
                  -- (they are generated server-side); without this, the
                  -- upsert would wipe them and the key would "disappear"
                  -- from the UI even though the keyfile still exists on
                  -- disk. Credential vault key names are also stable
                  -- identifiers — match on credential equality.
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
                      -- Whether the new credential reads a secret the old
                      -- one didn't: another kind or another vault key. A
                      -- bot account renamed under the same kind and key
                      -- keeps the token already stored.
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
                      -- Token present + PAT/MachineUser. The change is made
                      -- so the repository always has a working sign-in:
                      -- vhPut the new token under the new vault key first,
                      -- then upsert the descriptor, and only then remove the
                      -- old vault key when the credential kind changed (and
                      -- the key differs). A failed put or upsert leaves the
                      -- old descriptor and its secret as they were; a failed
                      -- removal only leaves an unused secret behind.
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
                                  -- Only a secret Seal named for this
                                  -- repository is removed; a stored secret the
                                  -- person chose may be used elsewhere.
                                  for_ mOldVaultKey $ \oldKey ->
                                    when (oldKey /= newKey && Just oldKey == fmap ownVaultKey mOld) $
                                      void (try @SomeException (vhDelete vh oldKey))
                                  bestEffortCommitRepos deps
                                  broadcastReposChanged (adBroker deps)
                                  pure (jsonOk (repoInfoJson repo'))
                    Nothing
                      | needsNewSecret, not (isDeployKeyCred (srCredential repo')) ->
                        -- Kind changed to a token-bearing credential (PAT or
                        -- MachineUser) but no token was supplied: the new vault
                        -- key has no entry. Fail closed (400) — the operator
                        -- must paste a token to re-authenticate under the new
                        -- kind. (Switching TO a deploy key needs no token —
                        -- its secret is server-generated via generate_key, so
                        -- that falls through to the standard upsert.)
                        pure (errJson status400
                               ("credential kind changed but no token supplied — paste a "
                              <> repoCredentialKindText (srCredential repo')
                              <> " token to re-authenticate"))
                      | otherwise -> do
                        -- No token + kind unchanged (or switching to a deploy
                        -- key): preserve the existing vault entry (the PUT
                        -- doesn't touch the vault).
                        eRes <- rrhMutate (adRepoRegistry deps) (upsertRepo repo')
                        case eRes of
                          Left err -> pure (errJson status500 err)
                          Right _  -> do
                            bestEffortCommitRepos deps
                            broadcastReposChanged (adBroker deps)
                            pure (jsonOk (repoInfoJson repo'))

-- | Handle POST /api/repos/:id/check. A check that asked the host (or found
-- nothing to ask with) is 200 either way, with a fixed cause code on
-- failure and never the host's text. Only "nothing was checked" is an
-- HTTP error: a malformed id (400), an unknown repo (404), a vault that is
-- not open (the locked-vault answer).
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

-- | Handle GET /api/repos/:id/branches. Shaped like 'handleRepoCheck': a
-- listing that asked the host is 200 either way, with the check's cause
-- code on failure and never the host's text.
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

-- | The secret name Seal gives a repository's own token or key:
-- @seal-\<kind\>-\<id\>@.
ownVaultKey :: SourceRepo -> Text
ownVaultKey r = "seal-" <> repoCredentialKindText (srCredential r) <> "-" <> repoIdText (srId r)

-- | Handle DELETE /api/repos/:id. Idempotent: 204 whether or not the repo
-- existed. 400 on a malformed id. Best-effort @gitCommitAll@ + broadcast
-- after a successful mutation.
handleRepoDelete :: ApiDeps -> Text -> IO Response
handleRepoDelete deps ridTxt =
  case mkRepoId ridTxt of
    Left e  -> pure (errJson status400 ("invalid repo id: " <> e))
    Right rid -> do
      -- Look up the repo BEFORE deleting (to get the keyfile path + vault key
      -- for cleanup).
      eRepos <- rrhList (adRepoRegistry deps)
      case eRepos of
        Left err -> pure (errJson status500 err)
        Right rs -> do
          let mRepo = findRepo rid rs
          -- Delete the encrypted keyfile + .pub (if present) + the vault
          -- passphrase (best-effort — swallow IO errors so a missing file
          -- doesn't block the delete).
          case mRepo of
            Just repo | CredDeployKey vk <- srCredential repo -> do
              -- Delete the encrypted keyfile + .pub.
              case srKeyfilePath repo of
                Just p -> void (try @SomeException (do
                  let path = T.unpack p
                  _ <- try @SomeException (removeFile path) :: IO (Either SomeException ())
                  _ <- try @SomeException (removeFile (path <> ".pub")) :: IO (Either SomeException ())
                  pure ()))
                Nothing -> pure ()
              -- Delete the passphrase from the vault (best-effort).
              mh <- readIORef (vrHandleRef (adVault deps))
              case mh of
                Just vh -> void (try @SomeException (vhDelete vh vk))
                Nothing -> pure ()
            _ -> pure ()
          -- Delete the repo from the registry.
          _eRes <- rrhMutate (adRepoRegistry deps) (removeRepo rid)
          case _eRes of
            Left err -> pure (errJson status500 err)
            Right _  -> do
              bestEffortCommitRepos deps
              broadcastReposChanged (adBroker deps)
              pure noContent

-- | Best-effort @gitCommitAll repos.toml@ after a registry mutation. The
-- registry write already succeeded (atomic write+rename), so a commit
-- failure (missing repo, git not on PATH, nothing to commit) is swallowed
-- — wrapped in @try @SomeException@ so it never propagates to the HTTP
-- response.
bestEffortCommitRepos :: ApiDeps -> IO ()
bestEffortCommitRepos deps =
  void (try @SomeException (gitCommitAll (adConfigRepo deps) "repos.toml" "seal: update repo registry"))

-- | Find a repo by id within a loaded list (the registry handle exposes
-- only @rrhList@, so a single-repo lookup filters the whole list).
findRepo :: RepoId -> [SourceRepo] -> Maybe SourceRepo
findRepo rid = foldr (\r acc -> if srId r == rid then Just r else acc) Nothing

-- | Extract a top-level, write-only @token@ field from the raw JSON request
-- body (mirrors the @genKey@ extraction). Returns @Just t@ when the field is a
-- non-empty (post-trim) string; @Nothing@ when absent, null, or empty. The
-- token is ephemeral — it is never persisted in the 'SourceRepo' (which
-- carries only the vault key NAME); it goes straight to the vault via 'vhPut'.
extractToken :: A.Value -> Maybe Text
extractToken (A.Object o) = case KeyMap.lookup (Key.fromText "token") o of
  Just (A.String t)
    | not (T.null (T.strip t)) -> Just (T.strip t)
    | otherwise                -> Nothing
  Just A.Null -> Nothing
  Just _      -> Nothing
  Nothing     -> Nothing
extractToken _ = Nothing

-- | True iff the credential is a deploy key (the one credential kind that
-- never carries a user-supplied token — its secret is server-generated).
isDeployKeyCred :: RepoCredential -> Bool
isDeployKeyCred CredDeployKey{} = True
isDeployKeyCred _               = False

-- | Parse a 'SourceRepo' from a POST /api/repos body. The @id@ field is
-- authoritative and validated via 'mkRepoId'. Validates URL shape, host
-- allow-list, VCS kind, and credential kind; returns a 'Left' error message
-- on any validation failure.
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

-- | Parse a 'SourceRepo' from a JSON body when the 'RepoId' is already
-- known (e.g. taken from the PUT path). Validates @url@, @vcs_kind@, and
-- @credential@. The @id@ field in the body (if present) is ignored — the
-- path id wins.
parseRepoWithId :: RepoId -> A.Value -> Either Text SourceRepo
parseRepoWithId rid (A.Object o) = do
  url <- case KeyMap.lookup (Key.fromText "url") o of
    Just (A.String t) | not (T.null (T.strip t)) -> Right t
    Just (A.String _) -> Left "url is empty"
    Just _            -> Left "url must be a string"
    Nothing           -> Left "url is required"
  -- URL shape (SSH scp-form or HTTPS) — guards against malformed input
  -- before the host allow-list check.
  unlessRight (urlShapeValid url) "url is neither SSH (git@<host>:...) nor HTTPS (https://<host>/...)"
  -- Host allow-list (GitHub-first). A URL whose parsed host is not in
  -- 'githubHosts' is rejected with 400.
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

-- | Parse the @credential@ object (@{kind, vault_key, username?}@) into a
-- 'RepoCredential' via 'parseCredentialKind'.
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

-- | Fail with @err@ when the predicate is @False@, otherwise pass through.
unlessRight :: Bool -> Text -> Either Text ()
unlessRight True _  = Right ()
unlessRight False e = Left e

-- | Encode the persisted 'UiState' for GET /api/ui/state. The shape mirrors
-- the on-disk JSON: an object with @last_options@ (the LastOptions record)
-- and @custom_models@ (a list of strings, most-recent first).
uiStateJson :: UiState -> Value
uiStateJson s = object
  [ "last_options"  .= usLastOptions s
  , "custom_models" .= usCustomModels s
  , "repo_history"  .= usRepoHistory s
  ]

-- | Handle PUT /api/ui/state. The body is the @last_options@ object (the
-- frontend's NewTabSpec shape). Decodes the `kind` field defensively (the
-- frontend always sends it); an invalid body yields a 400.
handleUiStatePut :: ApiDeps -> A.Value -> IO Response
handleUiStatePut deps v =
  case A.fromJSON v :: A.Result LastOptions of
    A.Success opts -> do
      setLastOptions (adUiState deps) opts
      pure (jsonOk (object ["ok" .= True]))
    A.Error err     -> pure (errJson status400 ("invalid last_options: " <> T.pack err))

-- | Handle POST /api/ui/custom-models. The body is @{"model":"<id>"}@. A
-- blank/missing model is a no-op success (the frontend shouldn't send one,
-- but the store is defensive).
handleUiCustomModelAdd :: ApiDeps -> A.Value -> IO Response
handleUiCustomModelAdd deps v = do
  let mModel = parseModelField v
  case mModel of
    Nothing -> pure (errJson status400 "missing 'model' field")
    Just m  -> do
      addCustomModel (adUiState deps) m
      pure (jsonOk (object ["ok" .= True]))

-- | Parse the @model@ field from a JSON body.
parseModelField :: A.Value -> Maybe Text
parseModelField (A.Object o) = case KeyMap.lookup (Key.fromText "model") o of
  Just (A.String t) -> Just t
  _                -> Nothing
parseModelField _ = Nothing

-- | Handle POST /api/ui/repos. The body is @{"url":"<url>"}@. A
-- blank/missing url is a no-op success (the frontend shouldn't send one,
-- but the store is defensive).
handleUiRepoAdd :: ApiDeps -> A.Value -> IO Response
handleUiRepoAdd deps v = do
  let mUrl = parseUrlField v
  case mUrl of
    Nothing -> pure (errJson status400 "missing 'url' field")
    Just u  -> do
      addRepoHistory (adUiState deps) u
      pure (jsonOk (object ["ok" .= True]))

-- | Parse the @url@ field from a JSON body.
parseUrlField :: A.Value -> Maybe Text
parseUrlField (A.Object o) = case KeyMap.lookup (Key.fromText "url") o of
  Just (A.String t) -> Just t
  _                 -> Nothing
parseUrlField _ = Nothing

-- | Parse the @harness_id@ field (the flavour-name or @custom:<binary>@
-- encoding) into the tab's label.
parseHarnessLabel :: A.Value -> Maybe Text
parseHarnessLabel (A.Object o) = case KeyMap.lookup (Key.fromText "harness_id") o of
  Just (A.String h) -> Just h
  _                 -> Nothing
parseHarnessLabel _ = Nothing

-- | Build the 200 response for a tab insert (Right idx) or a 400 error
-- (Left err). The body is the widened NewTabResponse.
tabInsertResponse :: Either Text TabIndex -> Maybe SessionId -> Text -> Response
tabInsertResponse (Left e) _ _ = errJson status400 e
tabInsertResponse (Right idx) mSid kind =
  jsonOk (object
    [ "tab_index" .= tabIndexToInt idx
    , "session_id" .= (sessionIdText <$> mSid)
    , "kind" .= kind
    ])

-- | Handle POST /api/tabs/:index/close + /dismiss (remove the tab).
-- Snapshots the tab's 'TabRef' before removing so attached channels can be
-- notified via 'adTabCloseNotifier'.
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

-- | Handle POST /api/tabs/:index/acknowledge + /release (no-op for T10).
handleTabAck :: ApiDeps -> Text -> IO Response
handleTabAck deps idxTxt =
  case parseIndex idxTxt of
    Nothing   -> pure (errJson status400 "invalid tab index")
    Just _idx -> triggerBroadcast deps >> pure noContent

-- | Handle POST /api/tabs/:index/destroy (remove + delete from registry if
-- harness; for T10 just remove). Notifies attached channels via
-- 'adTabCloseNotifier' (same as close).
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

-- | Handle POST /api/adopt (consent-gated; the actual adoption wiring is
-- Phase 6a's domain).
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

-- ---------------------------------------------------------------------------
-- File explorer routes (design §5.4)
-- ---------------------------------------------------------------------------

-- | Parse the @path@ query parameter from a WAI request. Returns 'Nothing'
-- when absent. Returns @Just ""@ for an explicitly empty value (the handler
-- treats empty as a 400 error).
-- | Parse the repeatable @paths@ query parameter (used by the file explorer to
-- request several directory listings in one round trip). Returns @[]@ when
-- absent. Order is preserved.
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

-- | Validate a path: reject empty paths, NUL bytes, and other control
-- characters. Apply 'lexicalCollapse' before returning the cleaned path.
validateFilePath :: Text -> Either Text FilePath
validateFilePath txt
  | T.null txt = Left "path is required"
  | T.any (\c -> c == '\NUL' || (isControl c && c /= '/')) txt =
      Left "path contains invalid characters"
  | otherwise = Right (joinPath (lexicalCollapse (splitDirectories (T.unpack txt))))

-- | Handle GET /api/files — directory listing. Parses the @path@ query
-- parameter (defaults to @feResolveHome@ when absent), calls
-- 'feListDirectory', and returns a JSON 'FileListing' or an error response
-- (404/400/403).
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
                      -- Optional batched rail listings: one extra SSH round
                      -- trip for N directories instead of N. A blocked
                      -- location is left out of the batch.
                      extra <- filterM (fmap isNothing . checkBlockedPath deps)
                        (map (joinPath . lexicalCollapse . splitDirectories . T.unpack)
                          (filter (not . T.null) (parsePathsQuery req)))
                      eRail <-
                        if null extra
                          then pure (Right [])
                          else feListDirectories (adFileExplorer deps) extra
                      case eRail of
                        -- No `paths` (or the batch failed): keep the ORIGINAL
                        -- response shape so existing clients are unaffected.
                        Left _ -> pure (jsonLBS status200 (A.encode (fileListingJson listing)))
                        Right [] -> pure (jsonLBS status200 (A.encode (fileListingJson listing)))
                        Right rail ->
                          -- Batched: the single-listing fields stay at the top
                          -- level (backwards compatible) and `rail` is added.
                          pure (jsonLBS status200 (A.encode
                            (case fileListingJson listing of
                               Object o -> Object (KeyMap.insert "rail" (A.toJSON (map fileListingJson rail)) o)
                               other -> other)))

-- | Handle GET /api/files/content — file content as JSON. Parses the @path@
-- query parameter, calls 'feReadFile', returns a JSON 'FileContent' or an
-- error response (404/400/403). Audit-logs the access.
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

-- | Handle GET /api/files/download — raw file bytes.
--
-- Two modes, selected by the @inline@ query parameter:
--
-- * **Attachment (default, no @inline@)** — @application\/octet-stream@,
--   @Content-Disposition: attachment@, @X-Content-Type-Options: nosniff@,
--   read through 'feReadFileBytes' at the viewer ceiling with @X-Truncated@.
--   This contract is unchanged; the chunked downloader depends on it.
--
-- * **Inline (@inline=1@)** — for the file explorer's image preview only.
--   Serves a real @Content-Type@ so the browser decodes the bytes, at
--   @inline@ disposition, and still @nosniff@. Two independent gates keep
--   this from becoming a general render-anything endpoint:
--
--   1. 'inlineMediaTypeFor' allowlists only raster image extensions. SVG and
--      HTML are refused, so they can never be rendered in this origin.
--   2. The body is streamed in bounded chunks and the size ceiling is
--      checked from the file's stat before the first byte is sent: a file
--      over the ceiling is refused with 413 instead of a truncated image.
--
--   A path failing the allowlist falls back to the attachment behaviour
--   rather than erroring: the caller asked for bytes, and attachment bytes
--   are always safe.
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

-- | Whether the caller asked for the inline (renderable) response.
wantsInline :: Request -> Bool
wantsInline req =
  case lookup "inline" (queryString req) of
    Just (Just v) -> v `elem` ["1", "true", "yes"]
    _ -> False

-- | The hardened download response: octet-stream, attachment, nosniff,
-- read through the viewer ceiling with an explicit @X-Truncated@ marker.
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

-- | The inline image response: real @Content-Type@, @inline@ disposition,
-- still @nosniff@ so the browser trusts our declared type over the bytes.
-- The caller ('handleFileDownload') has already refused a blocked location.
--
-- The body is streamed ('responseStream') one bounded chunk at a time instead
-- of being read whole and concatenated. Reading the whole file would hold
-- every chunk plus a copy for 'BS.concat' at peak, per concurrent request;
-- streaming keeps the per-request working set at one chunk regardless of the
-- preview ceiling.
serveInline :: ApiDeps -> FilePath -> InlineMediaType -> IO Response
serveInline deps path mt = do
      eStat <- feStatFile (adFileExplorer deps) path
      case eStat of
        Left err -> pure (fileExplorerErrResponse err)
        Right stat
          -- 413 carries the real size so the UI can explain the refusal
          -- instead of showing a broken image.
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
                  -- SVG is a scriptable DOCUMENT, and this URL is fetchable
                  -- directly as well as via <img>. Navigating to it loads the
                  -- file as a document in this passkey-authenticated origin,
                  -- where its script would run. The CSP neutralises that path
                  -- without affecting <img> rendering. Omitting it for SVG
                  -- would be a stored-XSS vector.
                  hdrs
                    | imtNeedsSvgCsp mt =
                        (mkHN "Content-Security-Policy", TE.encodeUtf8 svgHardeningCsp) : baseHdrs
                    | otherwise = baseHdrs
              pure (responseStream status200 hdrs (streamPreview deps path size))

-- | Stream exactly @total@ bytes from @path@. Each read is bounded by the
-- download chunk size, so memory is O(chunk), not O(file). A read failure
-- after the headers are sent can only end the body early; the declared
-- 'Content-Length' makes that a client-visible truncation.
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
              -- A zero-byte chunk before EOF would loop forever.
              | BS.null bs -> pure ()
              | otherwise -> do
                  write (BB.byteString bs)
                  flush
                  go (off + fromIntegral (BS.length bs))

-- ---------------------------------------------------------------------------
-- The static-site preview (GET /api/files/site/:root/*rest)
-- ---------------------------------------------------------------------------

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

-- | The 403 both site origins answer when the file explorer is switched off.
-- The preview origin serves the same folders the explorer serves, so it
-- refuses for the same reason and with the same body.
siteDisabledResponse :: Response
siteDisabledResponse =
  errJson status403 "file explorer disabled (gateway is not loopback)"

-- | @POST \/api\/files\/site-preview@ — mint a token for one folder, and
-- answer the URL the preview origin serves it at.
--
-- The folder is pinned server-side here, which is the whole point: the
-- preview origin serves the site at @\/s\/\<token>\/…@, so a document that
-- can run script cannot name a different folder.
--
-- 403 when the file explorer is switched off (the preview's gate is the
-- explorer's gate); 400 for a body that does not name a usable folder; 503
-- when the preview listener is not running, since a URL that does not
-- answer is worse than an honest refusal.
handleMintSitePreview :: ApiDeps -> BL.ByteString -> IO Response
handleMintSitePreview deps body
  | not (adFileExplorerEnabled deps) = pure siteDisabledResponse
  | otherwise = case decodeSitePreviewRequest body of
      Nothing -> pure (errJson status400 "a folder path is required")
      Just rawRoot -> case validateFilePath rawRoot of
        Left err -> pure (errJson status400 err)
        Right root -> case adPreviewOrigin deps of
          Nothing -> pure (errJson status503 "the preview origin is not running")
          Just h -> do
            base <- previewOriginBaseUrl h
            case base of
              Nothing -> pure (errJson status503 "the preview origin is not running")
              Just origin -> do
                tok <- mintPreviewSite h root
                pure (jsonOk (object
                  [ "url"    .= (origin <> previewOriginUrl tok ["index.html"])
                  , "token"  .= tok
                  , "origin" .= origin
                  ]))

-- | The request body of a site-preview mint: @{"root": "/srv/www"}@.
decodeSitePreviewRequest :: BL.ByteString -> Maybe Text
decodeSitePreviewRequest raw = do
  A.Object o <- A.decode raw
  t <- KeyMap.lookup "root" o
  case t of
    A.String s -> Just s
    _          -> Nothing

-- | How one site is served: which folder its files come from, how that
-- folder is named in a refusal, what URL a relative path resolves against,
-- and which CSP its responses carry.
--
-- Two callers build one. 'handleSiteFile' builds it from the root segment in
-- the URL and the scriptless 'sitePreviewCsp' — the in-pane preview, served
-- from the gateway's own origin. The preview origin
-- ("Seal.Gateway.SitePreviewOrigin") builds it from a minted token's pinned
-- root and the scripted 'sitePreviewOriginCsp'.
data SiteServing = SiteServing
  { srvRoot    :: FilePath
  , srvRootSeg :: Text
  , srvUrl     :: [Text] -> Text
  , srvCsp     :: Text
  , srvMediaType :: FilePath -> Maybe Text
    -- ^ what a file name is typed as. The two origins differ here as well as
    -- in their CSP: the gateway origin's table refuses script and fonts (the
    -- page cannot run them safely there), while the preview origin serves
    -- them, because its CSP allows them and its origin is not the gateway's.
  }

-- | Serve one site path: the directory rules, then the file.
--
--   1. the bare root (no relative segments) answers 301 to @<root>/@, so
--      the document has the site root as its base URL;
--   2. a trailing @""@ segment is the directory marker: it is consumed and
--      @index.html@ appended;
--   3. 'siteRelPath' refuses @..@, a @/@ or @\\@ inside a segment, a control
--      character and every blocked name — the message page;
--   4. a path of nothing but @.@ / @""@ segments is the site root again.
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
        -- a path of only "." / "" segments: nothing to serve
        Right [] -> pure (siteRedirect (TE.encodeUtf8 (srvUrl srv [] <> "/")))
        Right rel -> serveSiteFile deps srv rel (joinSegments rest)

-- | Serve one file inside the site: confine, stat, then stream.
-- @rel@ is non-empty (the caller handles the empty case as the bare root).
serveSiteFile :: ApiDeps -> SiteServing -> [Text] -> Text -> IO Response
serveSiteFile deps srv rel rawPath = do
  eCanonRoot <- feCanonicalize (adFileExplorer deps) (srvRoot srv)
  case eCanonRoot of
    Left _ -> pure (siteMessagePageResponse (srvRootSeg srv) rawPath)
    Right canonRoot -> do
      let candidate = canonRoot </> joinPath (map T.unpack rel)
          -- the file's own name: the last segment, and rel is never empty here
          fileName = case unsnocSegs rel of
            Just (_, name) -> name
            Nothing -> ""
      eCanon <- feCanonicalize (adFileExplorer deps) candidate
      case eCanon of
        Left _ -> pure (siteMessagePageResponse (srvRootSeg srv) rawPath)
        Right canon
          -- the equality IS the confinement: a symlink (in-root or escaping)
          -- canonicalises to somewhere else, so it fails here.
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

-- | A 301 to @loc@ (already percent-encoded, as the site URL builder
-- produces it).
siteRedirect :: BC.ByteString -> Response
siteRedirect loc =
  responseLBS status301
    [ (mkHN "Location", loc), (mkHN "Cache-Control", "no-store") ]
    ""

-- | The site URL for a root and relative segments, built the way the pane
-- builds it: the root is ONE percent-encoded segment (splitting it on @/@
-- would break base-URL resolution for every asset).
siteUrlFor :: FilePath -> [Text] -> Text
siteUrlFor root rel =
  "/api/files/site/" <> encodeSeg (T.pack root) <> mconcat ["/" <> encodeSeg s | s <- rel]

-- | Percent-encode one path segment. 'urlEncode' escapes everything that
-- could separate or split a segment, including @\/@; the result has no
-- separator in it, so a root and a relative segment encode the same way.
encodeSeg :: Text -> Text
encodeSeg = TE.decodeUtf8 . urlEncode True . TE.encodeUtf8

-- | The message page as a response: the escaped document, the message CSP,
-- nosniff, no-store.
siteMessagePageResponse :: Text -> Text -> Response
siteMessagePageResponse root path =
  responseLBS status404
    [ (mkHN "Content-Type", "text/html; charset=utf-8")
    , (mkHN "X-Content-Type-Options", "nosniff")
    , (mkHN "Cache-Control", "no-store")
    , (mkHN "Content-Security-Policy", TE.encodeUtf8 siteMessageCsp)
    ]
    (BL.fromStrict (TE.encodeUtf8 (siteMessagePage root path)))

-- | The relative path as one display string (for the message page).
joinSegments :: [Text] -> Text
joinSegments = T.intercalate "/"

-- | All but the last element, and the last — total, and without depending on
-- @Data.List.unsnoc@ (base 4.20, above this package's declared floor).
unsnocSegs :: [a] -> Maybe ([a], a)
unsnocSegs xs = case reverse xs of
  (lastOne : revPrefix) -> Just (reverse revPrefix, lastOne)
  []                    -> Nothing

-- | Handle GET /api/files/stat — file metadata (size + mtime) for the
-- chunked download path. Returns JSON @{path, size, mtimeEpoch}@ where
-- @mtimeEpoch@ is @null@ when unavailable. Enforces SEC-B3 blocked-path
-- check on the canonical path.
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

-- | Handle GET /api/files/download/manifest — O(1) chunk manifest for
-- resumable downloads. Computes @chunkCount = ceiling(size / chunkSize)@
-- and returns JSON with path, size, mtimeEpoch, chunkSize, chunkCount.
-- Validates @chunkSize * chunkCount >= size@ (rejects inconsistent
-- manifests). Enforces SEC-B3 blocked-path check. Audit-logs the download
-- at @InfoS@ on this request (one line per download, not per chunk).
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

-- | Handle GET /api/files/download/chunk — a single byte range of a file.
-- Parses @path@, @index@, @size@, @mtime@ query params. Re-stats the file;
-- if size/mtime mismatch the request → 409 (null mtime → size-only
-- comparison). If @index@ out of range → 416. Reads the chunk via
-- @feReadRange@, computes SHA256 → @X-Chunk-SHA256@ header. Re-stats AFTER
-- the read → 409 if file changed between read and re-stat. Enforces
-- SEC-B3 blocked-path check.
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

-- | Compare requested mtime against actual. When the request mtime is
-- absent (Nothing), skip the mtime check (size-only comparison). When
-- both are present, they must match. When the request has a mtime but
-- the actual mtime is unavailable (Nothing), that's a mismatch.
mtimeMismatch :: Maybe Integer -> Maybe Integer -> Bool
mtimeMismatch reqMtime actualMtime = case (reqMtime, actualMtime) of
  (Nothing, _) -> False          -- no mtime in request → skip check
  (Just _, Nothing) -> True      -- request expects mtime but stat has none
  (Just r, Just a) -> r /= a     -- both present → must match

-- | Parse the @index@, @size@, and @mtime@ query params for the chunk
-- endpoint. @index@ and @size@ are required integers; @mtime@ is
-- optional (null → size-only comparison).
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

-- | Look up an integer query parameter (Int).
lookupInt :: Text -> Request -> Maybe Int
lookupInt key req =
  case lookup (TE.encodeUtf8 key) (queryString req) of
    Just (Just bs) -> readMaybe (BC.unpack bs)
    _ -> Nothing

-- | Look up an integer query parameter (Integer).
lookupInt64 :: Text -> Request -> Maybe Integer
lookupInt64 key req =
  case lookup (TE.encodeUtf8 key) (queryString req) of
    Just (Just bs) -> readMaybe (BC.unpack bs)
    _ -> Nothing

-- | Encode a 'FileStat' as a JSON 'Value' for the stat endpoint.
fileStatJson :: FileStat -> Value
fileStatJson stat = object
  [ "path" .= fsPath stat
  , "size" .= fsSize stat
  , "mtimeEpoch" .= fsMtimeEpoch stat
  ]

-- | SEC-B3 blocked-path enforcement. Canonicalizes the path (local:
-- 'canonicalizePath', remote: @readlink -f@), then runs 'blockedSegment'.
-- Returns @Just resp@ (403) if the path is blocked and the override is
-- not set; @Nothing@ if the path is allowed (or the override is set).
--
-- The harness's own per-session workdirs are exempt: they live under
-- @~\/.seal\/cache\/workdirs@ and hold agent output the operator is meant to
-- retrieve. The exemption is matched on the CANONICAL path, so a symlink in
-- a workdir that resolves into a blocked location is still refused.
checkBlockedPath :: ApiDeps -> FilePath -> IO (Maybe Response)
checkBlockedPath deps path =
  if adDownloadAllowBlocked deps
    then pure Nothing
    else do
      eCanon <- feCanonicalize (adFileExplorer deps) path
      case eCanon of
        Left _ -> pure (Just (errJson status403 "blocked_path"))
        Right canon -> case blockedSegment canon of
          -- Fast path: the overwhelming majority of paths carry no blocked
          -- segment, so do not spend a canonicalization on the exemption root.
          Nothing -> pure Nothing
          Just _ -> do
            allowed <- isUnderWorkdirsRoot deps canon
            pure (if allowed then Nothing else Just (errJson status403 "blocked_path"))

-- | Run the action only when 'checkBlockedPath' lets the path through;
-- otherwise answer its 403 @blocked_path@. Every file route goes through
-- this, so listing, showing and downloading refuse the same locations.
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

-- | Map a 'FileExplorerErr' to an HTTP error response.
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

-- | Encode a 'FileListing' as a JSON 'Value' (for the API response).
fileListingJson :: FileListing -> Value
fileListingJson listing = object
  [ "path" .= flPath listing
  , "entries" .= map fileEntryJson (flEntries listing)
  , "truncated" .= flTruncated listing
  , "warning" .= flWarning listing
  ]

-- | Encode a 'FileEntry' as a JSON 'Value'.
fileEntryJson :: FileEntry -> Value
fileEntryJson entry = object
  [ "name" .= feName entry
  , "isDir" .= feIsDir entry
  , "isSymlink" .= feIsSymlink entry
  , "size" .= feSize entry
  , "mtime" .= feMtime entry
  ]

-- | Encode a 'FileContent' as a JSON 'Value' (for the API response).
fileContentJson :: FileContent -> Value
fileContentJson content = object
  [ "path" .= fcPath content
  , "content" .= fcContent content
  , "truncated" .= fcTruncated content
  , "linesRead" .= fcLinesRead content
  , "isBinary" .= fcIsBinary content
  ]

-- | Parse the @consent_confirmed@ field from a JSON body.
parseConsent :: A.Value -> Maybe Bool
parseConsent (A.Object o) = case KeyMap.lookup (Key.fromText "consent_confirmed") o of
  Just (A.Bool b) -> Just b
  _               -> Nothing
parseConsent _ = Nothing

-- | Parse a tab index from its text form (a non-negative integer).
parseIndex :: Text -> Maybe TabIndex
parseIndex t =
  case decimal t of
    Right (n, rest) | T.null rest, n >= 0 ->
      case mkTabIndex n of
        Right idx -> Just idx
        Left _    -> Nothing
    _ -> Nothing

-- | Look up the 'TabRef' at a tab index ('Nothing' if out of range). Used
-- by close/destroy to snapshot the backing ref before removal so attached
-- channels can be notified.
tabRefAt :: TabsHandle -> TabIndex -> IO (Maybe TabRef)
tabRefAt h idx = do
  tl <- snapshotTabs h
  pure (tRef <$> lookupTab tl idx)

-- | T11: handle GET /api/sessions/:id/transcript. Returns the session's
-- transcript as the frontend's @TranscriptEntry@ shape
-- (@id@/@timestamp@/@direction@/@payload@/@model@/@harness@/@raw@).
--
-- Two on-disk formats are supported:
--   1. The legacy @transcript.jsonl@ (one Haskell 'TranscriptEntry' per line,
--      @te*@-prefixed fields). Each line is mapped to the frontend shape.
--   2. The new two-file @conversation.jsonl@ (one 'Message' per line,
--      @msgRole@/@msgContent@). Each line is synthesized into a
--      @TranscriptEntry@-shaped JSON (User → request, Assistant → response);
--      timestamps/model are not available in this file so they're set to
--      the session's @smCreatedAt@/@smModel@ from @session.json@.
--
-- Missing files -> @[]@; unparseable lines are skipped.
--
-- Emits a @Server-Timing@ header (per <https://www.w3.org/TR/server-timing/>)
-- with per-phase durations (file-read / parse / reconstruct / rewrite / total)
-- and the transcript source (legacy / conv+entries / conv-only / missing) +
-- entry count. The frontend parses this via @performance.getEntriesByName@ or
-- by reading the @Server-Timing@ response header directly to direct
-- optimization work without needing a separate tracing harness.
handleTranscript :: ApiDeps -> Text -> Request -> IO Response
handleTranscript deps sidTxt req =
  case mkSessionId sidTxt of
    Left _  -> pure (jsonLBS status200 (A.encode ([] :: [Value])))
    Right sid -> do
      let paths = srPaths (adSessionRuntime deps)
      active <- readIORef (srActive (adSessionRuntime deps))
      -- The meta of the session ASKED FOR, wherever it lives: a sub-agent's
      -- session.json is under the parent that started it. Using the focused
      -- session's meta here rebuilt every session's transcript with whichever
      -- tab happened to be active.
      mOwn <- readSessionMeta paths sid
      let activeModel = maybe (smModel active) smModel mOwn
          activeCreated = maybe (smCreatedAt active) smCreatedAt mOwn
      tReadStart <- getCurrentTime
      let mLimit = parseLimitQuery req
      globalLogIO DebugS $ ls $ "[http] handleTranscript: mLimit=" <> show mLimit
      (entries, tt0) <- readTranscriptEntriesTimed paths activeModel (showIso activeCreated) sid (limitFromMaybe mLimit)
      tEncStart <- getCurrentTime
      -- When a limit was applied, readTranscriptEntriesTimed already
      -- returned only the last N entries. totalCount comes from the
      -- timings (ttEntryCount is the full count before limiting).
      let totalCount = ttEntryCount tt0
          hasMore = case mLimit of
            Just n  -> n < totalCount
            Nothing -> False
          -- A client that asks for previews gets long tool results shortened.
          shown = case parseNatQuery "preview_bytes" req >>= clampPreviewBytes of
            Just n  -> map (previewEntry n) entries
            Nothing -> entries
          body = A.encode shown
      tEncEnd <- getCurrentTime
      -- Fold the encode duration + the gap between read-complete and
      -- encode-start (negligible) into the timings so the @en@ token
      -- reflects the JSON-serialization cost and @tt@ reflects the full
      -- read+encode cost. This is where the slow tab's time is hiding —
      -- A.encode of a deeply-nested Value tree (web_fetch tool_result
      -- carrying full page HTML) is pathologically slow on large strings.
      let tt = setEncodeMs (msDiff tEncStart tEncEnd) (msDiff tReadStart tEncEnd) tt0
          timingHeader = (mkHN "Server-Timing", renderServerTiming tt)
          hasMoreHdr = (mkHN "X-Has-More", if hasMore then "true" else "false")
          totalCountHdr = (mkHN "X-Total-Count", BC.pack (show totalCount))
      pure (responseLBS status200 [jsonHeader, timingHeader, hasMoreHdr, totalCountHdr] body)
  where
    msDiff a b = round (realToFrac (b `diffUTCTime` a) * 1000 :: Double)

-- | GET /api/sessions/:id/transcript/tool-result?entry=&block=&part=&offset=&limit=
-- One slice of a tool-result text part, by UTF-8 byte offset: @text@,
-- @offset@, @nextOffset@ (null at the end) and @totalBytes@. @limit@ is at
-- most 'maxSliceBytes' (also its default). The part is read from the same
-- entries the transcript route serves, so a slice never holds more than
-- the transcript does. 404 when the session, entry or part isn't there;
-- 400 for a missing number or an offset that doesn't start a character.
handleToolResultSlice :: ApiDeps -> Text -> Request -> IO Response
handleToolResultSlice deps sidTxt req =
  case (mkSessionId sidTxt, mEntry, num "block", num "part", num "offset") of
    (Left _, _, _, _, _) -> pure (errJsonCode status404 ErrSessionNotFound "session not found")
    (Right sid, Just entryId, Just blockN, Just partN, Just offset) -> do
      let paths = srPaths (adSessionRuntime deps)
          readPart = do
            active <- readIORef (srActive (adSessionRuntime deps))
            -- Same correction as handleTranscript: the requested session's own
            -- meta, so a slice of a child's tool result is reconstructed with
            -- the child's model rather than the focused tab's.
            mOwn <- readSessionMeta paths sid
            let model = maybe (smModel active) smModel mOwn
                created = maybe (smCreatedAt active) smCreatedAt mOwn
            (entries, _) <- readTranscriptEntriesTimed paths model (showIso created) sid ReadAll
            pure (listToMaybe [ e | e <- entries, entryIdOf e == Just entryId ] >>= toolResultText blockN partN)
      -- The sizes must come from the directory the read resolves, not from
      -- sessions/<sid>: for a child the latter are all absent, so every size
      -- read 0 and the cache could not tell a grown transcript from the one it
      -- had already sliced.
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

-- | GET /api/sessions/:id/tool-output?file=000008.log&offset=&limit=
-- One slice of a session's tool-output log file, read through the same
-- six-digit-name rule as SESSION_MANAGE and the same paging shape as
-- 'handleToolResultSlice'. 404 when the session or file isn't there.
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

-- | A non-negative whole number from the query string: digits only, at
-- most twelve of them, so it can't overflow. 'Nothing' when absent or not
-- such a number.
parseNatQuery :: ByteString -> Request -> Maybe Int
parseNatQuery key req = case lookup key (queryString req) of
  Just (Just bs) | not (BS.null bs), BS.length bs <= 12, BC.all (`elem` ['0' .. '9']) bs -> readMaybe (BC.unpack bs)
  _ -> Nothing

-- | Parse the @limit@ query parameter from a WAI request. Returns
-- 'Nothing' when absent or unparseable; clamps to @[0, 1000]@.
parseLimitQuery :: Request -> Maybe Int
parseLimitQuery req =
  case lookup "limit" (queryString req) of
    Just (Just bs) -> case readMaybe (BC.unpack bs) of
      Just n  -> Just (max 0 (min n 1000))
      Nothing -> Nothing
    _ -> Nothing

-- | Handle GET /api/sessions/:id/questions. Returns the session's pending
-- ASK_HUMAN questions as JSON objects (@id@/@question@/@createdAt@/@meta?@/
-- @options?@), oldest first. Requires 'adSend' (the 'AskReplyStore' lives on
-- 'SendDeps'); returns @[]@ when unwired or the session id is invalid.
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

-- | One open question, as GET /api/sessions/:id/questions lists it.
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

-- | POST /api/sessions/:id/subagents/:child/stop — stop ONE sub-agent and
-- everything it started, and nothing else.
--
-- Scoped to the child rather than to the parent on purpose: stopping the parent
-- is @\/stop@ on the parent's own route, and the panel's Stop belongs to the
-- row it was pressed on. The cascade ("and everything it started") is the run
-- record registry's existing 'cancelRunsForParent', which walks the same
-- parent/child linkage the panel renders.
--
-- The child is checked to be a descendant of @:id@ first. Without that, any
-- child id would be stoppable through any parent's path, and the breadcrumb the
-- page shows would not describe what the request actually did.
--
-- Stopping an already-settled child is a no-op SUCCESS: the operator asked for
-- a state it is already in, and a 404 there would be a lie about the world.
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
          -- Kill the child's own thread(s), if any is still running.
          let mine = [i | i <- insts, aiSession i == childSid]
          let stopOne = void . stopAgent (bRuntime (sdBackends sendDeps)) . aiSubagentId
          mapM_ stopOne mine
          -- Then cascade to its descendants through the run-record linkage.
          cancelled <- cancelRunsForParent
            (bRunRecords (sdBackends sendDeps)) childSid now "stopped"
          pure (jsonOk (object
            [ "stopped" .= True
            , "cascaded" .= length cancelled
            ]))

-- | POST /api/sessions/:id/subagents/:child/again — start a NEW run of the same
-- agent with the SAME goal the child was given.
--
-- The goal comes from the child's own @agent.json@, which is why that record
-- carries it. A record written before the field existed has no goal, and this
-- REFUSES rather than starting a run with an empty task: a button that silently
-- re-runs an agent with nothing to do is worse than one that says it cannot.
--
-- The new run is an ordinary spawn of the parent, so it lands under the parent
-- the panel is reading and appears there like any other child, with a fresh
-- child session. The previous session is history and is not reused.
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

-- | The goal a child was given, read from its own @agent.json@.
goalOfChild :: SealPaths -> SessionId -> SessionId -> IO (Maybe Text)
goalOfChild paths parentSid childSid = do
  loc <- locateSession paths parentSid
  case loc of
    Located pdir -> do
      mRec <- readAgentRecord (pdir </> "agents" </> T.unpack (sessionIdText childSid))
      pure (mRec >>= arGoal)
    _ -> pure Nothing

-- | GET /api/sessions/:id/subagents — the sub-agents a session started, as the
-- panel lists them.
--
-- Read from disk (each child's @agent.json@), not from the in-memory registry:
-- the registry is empty after a restart, and a run that finished yesterday must
-- still be listed. The live registry is joined in only to give a STILL-RUNNING
-- child the state the registry knows and the disk record cannot (the record is
-- written at spawn and settled at the end, so between those it says
-- @running@ — which is right, but a crash that never settled the record would
-- otherwise read as running forever).
--
-- Answers 404 for a session with no @session.json@, matching every other
-- per-session read. An unknown-but-valid id is not a 404 here: the walk simply
-- finds no children, which is the honest answer.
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

-- | One row. @state@ is the projection the requirements' five words come from:
-- the disk record's state, refined by the live registry when the child is still
-- running.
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
    -- Disk wins once it has settled: a settled record is history, and the
    -- registry entry it may still have is a leftover of the same run.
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

-- | GET /api/sessions/:id/state. The turn, the streamed reply and the open
-- questions are read while the session's send lock is held, so together
-- they are the state right after stream event @seq@: a client that has
-- applied every event up to @seq@ and this snapshot is up to date. A turn
-- that is running while the session has an open question is
-- @waiting_for_answer@.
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

-- | Map an 'AgentDef' to the frontend's 'AgentInfo' JSON shape. @isDefault@
-- is a UI convenience resolved by id against the configured
-- @default_agent@ id (threaded via 'adDefaultAgent'). The @name@ field
-- carries the agent's id (not the human-readable display name) so the
-- frontend can echo it back as @body.agent@ / PUT /agent and the backend
-- can re-validate it via 'mkAgentDefId'. The display name lives in the
-- def's frontmatter and isn't needed by the dropdown.
--
-- The full def (provider/model/system/tools/timestamps) is included so the
-- Agents CRUD UI can render + edit every field without a second round-trip.
-- The @tools@ field uses the same wire shape as 'AgentDef''s JSON instance:
-- @"all"@ or an array of opcode-name strings.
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

-- | Render an 'AllowList OpName' as a JSON value: @"all"@ for 'AllowAll', or
-- an array of opcode-name strings for 'AllowOnly'. Mirrors the instance in
-- "Seal.Agent.Def.Types" but inlined here to avoid an orphan instance.
allowListToValue :: AllowList OpName -> Value
allowListToValue AllowAll       = String "all"
allowListToValue (AllowOnly xs) = A.toJSON (map unOpNameText (Set.toList xs))
  where unOpNameText (OpName t) = t

-- | Decode an 'AllowList OpName' from @"all"@, an array of opcode-name
-- strings, or @null@/missing (treated as 'AllowAll').
allowListFromValue :: Value -> AllowList OpName
allowListFromValue (String "all") = AllowAll
allowListFromValue (A.Array xs)   = AllowOnly (Set.fromList [ OpName t | String t <- V.toList xs ])
allowListFromValue _               = AllowAll

-- | Map a 'Skill' to the frontend's 'SkillInfo' JSON shape (snake_case keys
-- match the wire convention used elsewhere). The body is included in full
-- so the Skills CRUD UI can render + edit it without a second round-trip.
skillInfoJson :: Skill -> Value
skillInfoJson = withVersion . skillFieldsJson

-- | A skill's fields, without its version.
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

-- | A 201 Created with a JSON body + CORS headers.
jsonCreated :: Value -> Response
jsonCreated v = responseLBS status201 [jsonHeader] (A.encode v)

-- | Map a 'KnownProvider' to the frontend's 'ProviderInfo' JSON shape:
-- @name@ + @configured@ (membership in the configured-provider set) plus the
-- operator's frequently-used @models@ for the new-tab model combobox.
providerInfoJson
  :: RuntimeConfig -> Set.Set Text -> Maybe OllamaReadiness -> KnownProvider -> Value
providerInfoJson cfg cfgSet mReadiness p =
  object $
    [ "name" .= providerLabel p
    , "configured" .= Set.member (providerLabel p) cfgSet
    , "models" .= providerModels cfg (providerLabel p)
    ]
    <> readinessFields mReadiness (p == OllamaProvider) SnakeCaseKeys

-- | Which casing an endpoint's count key uses. Each endpoint keeps its own
-- existing convention (design "Wire format"): @\/api\/providers@ is lowercase
-- snake_case, @\/api\/providers\/all@ is camelCase 1:1, @\/api\/setup@ is
-- snake_case.
data ReadinessKeyCasing = SnakeCaseKeys | CamelCaseKeys

-- | The two readiness fields, emitted for an **Ollama-kind** row only
-- (@isOllama@ is computed by the caller from the instance's kind). A
-- non-Ollama row, and a generic OpenAI-compatible instance, emits neither key
-- — absent, not null — so the frontend's absent-field fallback covers them
-- and no consumer has to distinguish "no readiness" from "readiness is null".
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

-- | A provider test that really called a provider tells the provider health
-- check how it went, as a finished turn does.
providerTested :: ApiDeps -> Either FailureCause () -> IO ()
providerTested deps result = for_ (adHealth deps) $ \h -> do
  now <- getCurrentTime
  for_ (either (`providerOutcomeOf` now) (const (Just (ProviderAnswered now))) result)
    (_healthDeps_providerTested h)

-- | Handle GET /api/providers/all — returns ALL known providers with full
-- status details for the ProvidersView CRUD page. Each provider object
-- includes name, isDefault, defaultModel, models, baseUrl, and authStatus.
handleProvidersAll :: ApiDeps -> IO Response
handleProvidersAll deps = do
  let cfgPath = srConfigPath (adSessionRuntime deps)
  withReadableConfig cfgPath $ \cfg -> do
    mh <- readIORef (vrHandleRef (adVault deps))
    -- Each row gets ITS OWN readiness: asking for one shared value would show
    -- the built-in's badge on every instance (design §5.3).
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

-- | Add what a provider last really listed (@listedModels@, in its order,
-- and @listedAt@) to its row. A provider never listed since the gateway
-- started gets neither key.
withListed :: Map.Map Text Listed -> Value -> Value
withListed listed = \case
  Object o
    | Just (String name) <- KeyMap.lookup "name" o
    , Just l <- Map.lookup name listed ->
        Object (KeyMap.insert "listedModels" (A.toJSON (_listed_names l))
          (KeyMap.insert "listedAt" (A.toJSON (_listed_at l)) o))
  v -> v

-- | Build the detailed JSON object for a single built-in provider, including
-- its auth status (derived from the vault + config), default-model, base-URL,
-- and whether it is the configured default provider.
providerDetailJson
  :: RuntimeConfig -> Maybe VaultHandle -> Maybe OllamaReadiness
  -> KnownProvider -> IO Value
providerDetailJson cfg mh mReadiness kp =
  providerDetailJsonFor cfg mh mReadiness lbl lbl
  where
    lbl = providerLabel kp

-- | Build the detailed JSON object for a named instance. @typeId@ is the
-- instance's own KIND ('kindLabel'), never a hardcoded "openai-compatible".
customProviderDetailJson
  :: RuntimeConfig -> Maybe VaultHandle -> Maybe OllamaReadiness -> Text -> IO Value
customProviderDetailJson cfg mh mReadiness name =
  providerDetailJsonFor cfg mh mReadiness name (kindLabel cfg name)

-- | The shared detail object. @typeId@ is the implementation ("anthropic",
-- "ollama", "ollama-cloud", "openrouter", "openai", "openai-compatible");
-- @name@ is the instance name.
providerDetailJsonFor
  :: RuntimeConfig -> Maybe VaultHandle -> Maybe OllamaReadiness
  -> Text -> Text -> IO Value
providerDetailJsonFor cfg mh mReadiness name typeId = do
  authStatus <- providerAuthStatusByName mh cfg name
  let isDef = rcDefaultProvider cfg == Just name
      dModel = providerDefaultModel cfg name
      bUrl = providerBaseUrl cfg name
      models = providerModels cfg name
      -- Whether the operator must SUPPLY these, not whether the form shows
      -- them (D7: required and visible are different questions). A built-in
      -- carries its own answer; an unresolved/unknown name is a custom
      -- OpenAI-compatible instance, which requires both by definition.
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
    -- Only an Ollama-kind row carries readiness (design §5.5); the gate is
    -- the instance's KIND, not its name and not the typeId string.
    <> readinessFields mReadiness (resolvedKind cfg name == Just OllamaProvider) CamelCaseKeys

-- | Auth status for an instance name. Kind-aware and PROBE-FIRST (§4.3): an
-- Ollama instance probes the vault first — a stored key is "api-key" on ANY
-- host (the key IS sent), and only with no key does the host decide: a
-- non-cloud address is "keyless", a cloud one "none". An unresolvable kind
-- (a bad provider_type) is never a usable provider: "none".
providerAuthStatusByName :: Maybe VaultHandle -> RuntimeConfig -> Text -> IO Text
providerAuthStatusByName mh cfg name = case parseProvider name of
  -- a built-in: its own rule, unchanged
  Just kp -> providerAuthStatus mh cfg kp
  -- a named instance: ask its KIND
  Nothing -> case instanceKind cfg name of
    Left _ -> pure "none"
    Right OllamaProvider -> instanceAuthStatus mh cfg name
    -- a generic instance reads ITS OWN name-derived key (Constraint 3)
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

-- | Determine the auth status for a provider by probing the vault. For
-- Ollama, a keyless local base URL returns "keyless" without touching the
-- vault. For Anthropic, OAuth tokens take precedence over an API key.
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

-- | Probe the vault for a single key and return the auth status string.
probeVault :: VaultHandle -> Text -> IO Text
probeVault vh key = do
  r <- vhGet vh key
  pure $ case r of
    Right _                   -> "api-key"
    Left VaultLocked          -> "vault-locked"
    Left (VaultKeyNotFound _) -> "none"
    Left _                    -> "none"

-- | Handle POST /api/providers — add or update a provider. Stores the API
-- key in the vault (when present) and seeds config defaults
-- (default_provider if unset, per-provider default_model if unset). Built-in
-- providers keep their upsert semantics; a custom OpenAI-compatible instance
-- (sent with @type: "openai-compatible"@) must have a unique name. Returns 201 + the
-- provider detail on success, 400 on an unknown/invalid name, 409 on a
-- duplicate custom name, 500 on vault error.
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
                          -- The Ollama shape does NOT seed default_model: the
                          -- built-in default ("llama3.2") is a name the remote
                          -- daemon almost certainly does not have, and the model
                          -- is required at creation (Decisions taken 2).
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
                          -- the kind is written ONLY for the Ollama shape: a
                          -- built-in's name fixes its kind, and a generic
                          -- instance keeps the absent-means-openai-compatible
                          -- default (no config migration, Constraint 7).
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

-- | Trim and drop blank entries from the operator's frequent-model list.
normalizeModels :: [Text] -> [Text]
normalizeModels = filter (not . T.null) . map T.strip

-- | Resolve a POST target. Built-ins keep their own name/key; a custom
-- instance requires @type: "openai-compatible"@, a valid name, and a name not already in
-- the config.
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
              -- an Ollama instance: its own section, its own vault key, and
              -- the Ollama default model (a hand-edited section may omit one)
              Right ( name, "ollama", vaultKeyNameForName name
                    , defaultModelFor OllamaProvider )
          | otherwise ->
              Right ( name, "openai-compatible", vaultKeyNameForName name
                    , defaultModelFor OpenAICompatibleProvider )

-- | Resolve an existing provider name (built-in or custom) to its config key,
-- implementation type, and vault key. 'Nothing' for an unknown name.
resolveExistingTarget :: RuntimeConfig -> Text -> Maybe (Text, Text, Text)
resolveExistingTarget cfg name = case parseProvider name of
  Just kp -> Just (providerLabel kp, providerLabel kp, vaultKeyName kp)
  Nothing
    | name `elem` customProviderNames cfg ->
        -- the instance's OWN kind, never the literal "openai-compatible":
        -- the PUT reply and the frontend's list.put both consume this typeId
        Just (name, kindLabel cfg name, vaultKeyNameForName name)
    | otherwise -> Nothing

-- | Store a non-empty API key in the vault. An absent/empty key is a no-op.
-- 'Left' the error reply when the key could not be stored.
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

-- | The reply when a key can't be saved because no vault is open: the
-- @vault_not_open@ code, and whether the vault file exists (@locked@:
-- reopening it helps) or not (@missing@: it has to be made first). The
-- message is the one this reply always had.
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

-- | Handle PUT /api/providers/:name — update a provider's config. If
-- @api_key@ is present and non-empty, rotates the vault key. If
-- @base_url@ or @default_model@ are present, updates the config. Does NOT
-- change @default_provider@. Returns 200 + the provider detail, 400 on
-- unknown provider.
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
                        -- An empty address clears a built-in's own address, so
                        -- it goes back to its default. A custom provider has
                        -- no default, so it keeps the one it has.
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

-- | Handle DELETE /api/providers/:name — remove all vault credentials for
-- the provider (its API key, and for Anthropic also the OAuth sign-in) and clear
-- @default_provider@ / @default_model@ if set to this provider. A custom
-- OpenAI-compatible instance also has its config section removed, and so does
-- Ollama (which resets its address and models to the defaults). Returns 204
-- (idempotent — missing keys are not an error). 500 when the vault is not
-- configured or locked, or a key can't be removed; the configuration is then
-- left unchanged.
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
          -- The OAuth sign-in belongs to Anthropic alone.
          let keys = vKey : [ anthropicOAuthKey | parseProvider name == Just AnthropicProvider ]
          removed <- removeVaultKeys vh keys
          -- A custom instance goes with its section. Ollama is always there
          -- and needs no key, so removing it resets its saved address and
          -- models to the defaults.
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

-- | Handle GET /api/settings/attachments: the limits in effect, the
-- defaults and the bounds ('attachmentSettingsJson').
handleAttachmentSettingsGet :: ApiDeps -> IO Response
handleAttachmentSettingsGet deps =
  withReadableConfig (srConfigPath (adSessionRuntime deps)) $ \cfg ->
    pure (jsonOk (attachmentSettingsJson cfg))

-- | Handle PUT /api/settings/attachments: change any of the limits (or
-- @null@ to go back to the default). 400 when a value is out of range or
-- not a whole number, or a key is unknown; nothing is written then.
handleAttachmentSettingsPut :: ApiDeps -> BL.ByteString -> IO Response
handleAttachmentSettingsPut deps body = case A.decode body of
  Nothing -> pure (errJson status400 "invalid JSON body")
  Just v -> withReadableConfig cfgPath $ \cfg0 -> case applyAttachmentSettings v cfg0 of
    Left e -> pure (errJson status400 e)
    Right _ -> do
      -- Re-apply inside the write, so a concurrent change to another
      -- setting is kept.
      eRes <- updateRuntimeConfig cfgPath (\c -> fromRight c (applyAttachmentSettings v c))
      case eRes of
        Left e -> pure (errJson status500 e)
        Right () -> withReadableConfig cfgPath (pure . jsonOk . attachmentSettingsJson)
  where
    cfgPath = srConfigPath (adSessionRuntime deps)

-- | Handle GET /api/settings/context: the threshold in effect, its default
-- and its bounds ('contextSettingsJson').
handleContextSettingsGet :: ApiDeps -> IO Response
handleContextSettingsGet deps =
  withReadableConfig (srConfigPath (adSessionRuntime deps)) $ \cfg ->
    pure (jsonOk (contextSettingsJson cfg))

-- | Handle PUT /api/settings/context: set the threshold, or @null@ to go
-- back to the default. 400 when the value is out of range or not a whole
-- number, or the key is unknown; nothing is written then.
--
-- The response is the full settings JSON, because the page's @save@ shows
-- what the gateway answered rather than what it sent.
handleContextSettingsPut :: ApiDeps -> BL.ByteString -> IO Response
handleContextSettingsPut deps body = case A.decode body of
  Nothing -> pure (errJson status400 "invalid JSON body")
  Just v -> withReadableConfig cfgPath $ \cfg0 -> case applyContextSettings v cfg0 of
    Left e -> pure (errJson status400 e)
    Right _ -> do
      -- Re-apply inside the write, so a concurrent change to another section
      -- (providers, channels, attachments) is kept.
      eRes <- updateRuntimeConfig cfgPath (\c -> fromRight c (applyContextSettings v c))
      case eRes of
        Left e -> pure (errJson status500 e)
        Right () -> withReadableConfig cfgPath (pure . jsonOk . contextSettingsJson)
  where
    cfgPath = srConfigPath (adSessionRuntime deps)

-- | Load the settings file and run the handler with it. When the file
-- exists but can't be read, answer 503 before anything else happens: acting
-- on the built-in defaults instead would change keys or show "nothing set
-- up" based on settings that aren't the real ones.
withReadableConfig :: FilePath -> (RuntimeConfig -> IO Response) -> IO Response
withReadableConfig cfgPath handler = do
  eCfg <- loadRuntimeConfig cfgPath
  case eCfg of
    Left _    -> pure (errJsonCode status503 ErrSettingsUnreadable "Seal can't read its settings file, so nothing was shown or changed. Fix the file, then try again.")
    Right cfg -> handler cfg

-- | Delete each key from the vault, stopping at the first failure. A key
-- that isn't there counts as removed. 'Left' the first failed delete's error.
removeVaultKeys :: VaultHandle -> [Text] -> IO (Either VaultError ())
removeVaultKeys _ [] = pure (Right ())
removeVaultKeys vh (k : ks) = do
  r <- vhDelete vh k
  case r of
    Right ()                  -> removeVaultKeys vh ks
    Left (VaultKeyNotFound _) -> removeVaultKeys vh ks
    Left e                    -> pure (Left e)

-- | Handle GET /api/providers/:name/icon — proxy the provider's favicon.
-- Looks up the provider's base URL from config, derives the root page URL,
-- fetches the HTML, extracts the @<link rel="icon">@ href, fetches the icon
-- image bytes, and returns them with the correct Content-Type. Returns 404
-- when no icon is found or the HTTP manager / cache is not available.
handleProviderIcon :: ApiDeps -> Text -> IO Response
handleProviderIcon deps name = do
  case (adHttpManager deps, adIconCache deps) of
    (Nothing, _) -> pure (errJson status404 "icon resolution not available")
    (_, Nothing) -> do
      cache <- newIconCache
      handleProviderIconWith cache deps name
    (Just _mgr, Just cache) -> handleProviderIconWith cache deps name

-- | The shared icon-resolution path, given a cache + the deps.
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


-- ---------------------------------------------------------------------------
-- Channel CRUD handlers (design §3.7)
-- ---------------------------------------------------------------------------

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

-- | Build the camelCase detail JSON for one channel. Wire keys match the
-- frontend's @ChannelDetail@ TS type 1:1 (no mapping function): @id@,
-- @kind@, @label@, @account@, @textChunkLimit@, @allowFrom@, @authStatus@.
-- The token is never included. @authStatus@ is @configured@,
-- @missing-credential@, or @vault-locked@ (probes vault for Telegram).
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

-- | Encode an 'AllowList' as the @allowFrom@ wire field: 'AllowAll' → JSON
-- null (the frontend treats null as "allow everyone"); 'AllowOnly' → a JSON
-- array of strings.
allowFromJson :: AllowList Text -> Value
allowFromJson AllowAll       = Null
allowFromJson (AllowOnly xs) = A.toJSON (Set.toList xs)

-- | Determine the @authStatus@ for a channel by probing the vault (Telegram)
-- or checking the account field (Signal).
-- * Signal: @configured@ if 'ccAccount' is set (non-empty), else
--   @missing-credential@. No vault involvement.
-- * Telegram: the vault token takes precedence; if the vault is locked →
--   @vault-locked@; if the vault key is absent, fall back to 'ccToken'
--   (the config-level migration token) → @configured@ if present, else
--   @missing-credential@.
channelAuthStatus :: Maybe VaultHandle -> ChannelId -> ChannelConfig -> IO Text
channelAuthStatus mh cid cc = case ccKind cc of
  Signal -> pure (credStatus (ccAccount cc))
  Telegram -> case mh of
    -- No handle = vault unconfigured/locked (the test harness models a
    -- locked vault as a 'Nothing' handle). Fail closed: can't probe →
    -- @vault-locked@ (a token may exist but is unreachable).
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

-- | Handle POST /api/channels — create a new channel. Input wire keys are
-- snake_case (matching @ChannelInput@ 1:1): @id@, @kind@, @label?@,
-- @account?@, @token?@, @text_chunk_limit?@, @allow_from?@. Validates @id@
-- via 'mkChannelId' (400 on failure), @kind@ via 'restrictChannelKind'
-- (400 on non-signal/telegram), and duplicate id (409). Telegram tokens
-- are stored in the vault (never in config). Returns 201 + the detail.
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
                  -- duplicate check (after migration so legacy ids conflict)
                  withReadableConfig cfgPath $ \cfg0 -> if Map.member cid (rcChannels cfg0)
                    then pure (errJson status409 ("channel already exists: " <> channelIdText cid))
                    else do
                      -- store token in vault (Telegram only)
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

-- | Handle PUT /api/channels/:id — update an existing channel's fields.
-- Input wire keys are snake_case (all optional): @label?@, @account?@,
-- @token?@, @text_chunk_limit?@, @allow_from?@. @kind@ is immutable (a
-- @kind@ in the body is silently ignored). 404 for an unknown id. For
-- Telegram, a present @token@ rotates the vault key. Returns 200 + detail.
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
            -- rotate vault key if token present (Telegram only)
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

-- | Handle DELETE /api/channels/:id — remove a channel. Idempotent (204
-- whether or not the id existed). Deletes the Telegram vault key. When the
-- deleted id is a legacy default (@signal@ / @telegram@), nullifies the
-- corresponding legacy field (@rcSignal@ / @rcTelegram@) in the same
-- transaction so the legacy section no longer re-synthesizes on the next
-- load (design §3.3 deletion-respawn prevention).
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
        -- delete the Telegram vault key (idempotent — missing key is fine)
        forM_ mExisting $ \c -> case ccKind c of
          Telegram -> do
            mh <- readIORef (vrHandleRef (adVault deps))
            forM_ mh $ \vh -> void (vhDelete vh (telegramVaultKeyFor cid))
          _ -> pure ()
        -- Skip the write entirely when there is nothing to persist (the
        -- channel is absent AND no legacy field needs nullifying). This keeps
        -- DELETE idempotent without requiring the config dir to pre-exist.
        let needsWrite = isJust mExisting
              || (isLegacySignal && isJust (rcSignal cfg0))
              || (isLegacyTelegram && isJust (rcTelegram cfg0))
        if not needsWrite
          then pure noContent
          else do
            -- remove the channel + nullify the matching legacy field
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

-- | Handle GET /api/providers/default — returns the configured
-- @default_provider@ from config.toml as @{"provider": "anthropic"}@ or
-- @{"provider": null}@ when no default is set.
handleProviderDefaultGet :: ApiDeps -> IO Response
handleProviderDefaultGet deps = do
  let cfgPath = srConfigPath (adSessionRuntime deps)
  eCfg <- loadRuntimeConfig cfgPath
  let def = case eCfg of
        Right cfg -> rcDefaultProvider cfg
        Left _    -> Nothing
  pure (jsonOk (object ["provider" .= def]))

-- | Handle PUT /api/providers/default — sets or clears the default
-- provider. Body: @{"provider": "anthropic"}@ or @{"provider": null}@.
-- 400 on unknown provider name. 200 on success.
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
            -- Validate non-null/non-empty provider names; null/empty clears.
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

-- | T11: the STATIC model list for a provider. The real @/v1/models@
-- upstream call needs vault credentials + a live HTTP request and is out of
-- scope. Unknown providers -> @[]@. Each model's @contextWindow@ comes from
-- 'Seal.Providers.ContextWindow'.
providerModelsJson :: Text -> [Value]
providerModelsJson pTxt =
  case parseProvider pTxt of
    Nothing -> []
    Just p  -> map (modelEntryJson p) (staticModelsFor p)

-- | The static model id list for a provider (T11 best-known table).
staticModelsFor :: KnownProvider -> [Text]
staticModelsFor AnthropicProvider =
  [ "claude-sonnet-4-20250514"
  , "claude-opus-4-8"
  , "claude-haiku-4-5"
  ]
staticModelsFor OllamaProvider = ["llama3.2", "llama3.1"]
staticModelsFor OpenRouterProvider = ["deepseek/deepseek-v4.1-flash-1017"]
-- | Both ids are sized by 'Seal.Providers.ContextWindow' ("gpt-4o-" prefix and
-- "gpt-4-turbo"). Bare @gpt-4o@ is deliberately absent: the table's clause has
-- a trailing dash, so it would score 0 and render no percentage.
staticModelsFor OpenAIProvider = ["gpt-4o-mini", "gpt-4-turbo"]
-- | Empty for the same reason the generic type's is: Ollama Cloud's live
-- catalogue is the operator's own, and 'listModels' already fetches it.
staticModelsFor OllamaCloudProvider = []
-- | Empty on purpose: a generic endpoint owns its catalogue, and inventing
-- model ids here would be a guess the UI would present as fact.
staticModelsFor OpenAICompatibleProvider = []

-- | One model entry: @{name, contextWindow}@.
modelEntryJson :: KnownProvider -> Text -> Value
modelEntryJson _p mName = object
  [ "name" .= mName
  , "contextWindow" .= modelContextWindow mName
  ]

-- | A 200 OK with a JSON body + CORS headers.
jsonOk :: Value -> Response
jsonOk v = jsonLBS status200 (A.encode v)

-- | A response with a raw JSON bytestring + CORS headers.
jsonLBS :: Status -> BL.ByteString -> Response
jsonLBS st = responseLBS st [jsonHeader]

-- | A JSON response with @Cache-Control: no-store@ so the browser never
-- serves a stale cached copy. Used for endpoints whose response changes
-- when the underlying config file is mutated (e.g. GET /api/machines).
jsonNoStore :: Status -> BL.ByteString -> Response
jsonNoStore st = responseLBS st [jsonHeader, noStoreHeader]

-- | The @Cache-Control: no-store@ header.
noStoreHeader :: Header
noStoreHeader = (mkHN "Cache-Control", "no-store")

-- | A 204 No Content (no body).
noContent :: Response
noContent = responseLBS status204 [] ""

-- | A JSON error response with a status code: the message as @error@ and
-- the status's stable @code@.
errJson :: Status -> Text -> Response
errJson st msg = responseLBS st [jsonHeader]
  (A.encode (apiErrorJson (codeForStatus st) msg))

-- | The version of a stored item: a hash of its JSON, so any change to the
-- item gives a new one. Nothing extra is saved.
itemVersion :: Value -> Text
itemVersion = TE.decodeUtf8 . sha256Hash . BL.toStrict . A.encode

-- | The item's JSON with its @version@ added.
withVersion :: Value -> Value
withVersion v@(A.Object o) = A.Object (KeyMap.insert "version" (A.String (itemVersion v)) o)
withVersion v = v

-- | Whether a save body names an @if_version@ that the stored item (its JSON
-- without the version; for a schedule, its edited parts) no longer has. A
-- body without one is never stale.
staleFor :: Value -> Value -> Bool
staleFor stored = \case
  A.Object o | Just (A.String iv) <- KeyMap.lookup "if_version" o -> iv /= itemVersion stored
  _ -> False

-- | The 409 for a stale save, with the item as it is stored now.
staleVersionJson :: Value -> Response
staleVersionJson current = responseLBS status409 [jsonHeader]
  (A.encode (apiErrorJsonWith ErrStaleVersion "This was changed since it was read. Nothing was saved." current))

-- | An error reply with a specific code instead of the one its status gives.
errJsonCode :: Status -> ApiErrorCode -> Text -> Response
errJsonCode st code msg = responseLBS st [jsonHeader] (A.encode (apiErrorJson code msg))

-- | A failed vault operation as a 500. A locked vault gets the
-- @vault_locked@ code; the message stays the error's own text.
vaultErrJson :: VaultError -> Response
vaultErrJson e = vaultErrJsonWith e (T.pack (show e))

-- | 'vaultErrJson' with a message of the caller's own.
vaultErrJsonWith :: VaultError -> Text -> Response
vaultErrJsonWith e = case e of
  VaultLocked -> errJsonCode status500 ErrVaultLocked
  _ -> errJson status500

-- | The reply when no vault handle is open, worded as before.
vaultLockedJson :: Response
vaultLockedJson = errJsonCode status500 ErrVaultLocked "vault locked — run /vault unlock"

----------------------------------------------------------------------------
-- Deploy-key generation endpoints (W5)
----------------------------------------------------------------------------

-- | The JSON shape returned by GET /api/repos/:id/deploy-key and POST
-- /api/repos/:id/deploy-key/generate: @{public_key, setup_instructions}@.
deployKeyInfoJson :: Text -> Text -> Value
deployKeyInfoJson pubKey instructions =
  object [ "public_key" .= pubKey, "setup_instructions" .= instructions ]

-- | Host-aware setup instructions for a deploy key. GitHub repos get the
-- GitHub-specific template; others get a generic fallback interpolating
-- the URL + host.
deployKeyInstructions :: Text -> Text
deployKeyInstructions url =
  case parseRepoHost url of
    Right host | host == "github.com" ->
      "Go to your GitHub repo → Settings → Deploy keys → Add deploy key. Paste the public key above. Do NOT check \"Allow write access\" unless you need push. The key is ready immediately — no further action needed."
    Right host ->
      "Add the public key above to your " <> host <> " repo's deploy-key settings. The key is ready immediately."
    Left _ ->
      "Add the public key above to your repo's deploy-key settings."

-- | Handle GET /api/repos/:id/deploy-key. Returns 200 + the deploy-key
-- public key + host-aware setup instructions. 404 if the repo is absent or
-- not a deploy-key repo (srDeployKeyPublic is Nothing). 400 on a malformed id.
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

-- | Handle POST /api/repos/:id/deploy-key/generate. Rotation: generate a
-- new random 32-byte passphrase (base64) → vhPut under the SAME vault key
-- name → ssh-keygen overwrites the encrypted keyfile → read the .pub →
-- upsert the SourceRepo with the new srDeployKeyPublic. Returns 200 + the
-- new public key + instructions. 404 if the repo is absent or not a
-- deploy-key repo. 400 on a malformed id. 500 if the vault is locked or
-- ssh-keygen fails.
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
              -- Resolve the vault handle.
              mh <- readIORef (vrHandleRef (adVault deps))
              case mh of
                Nothing -> pure vaultLockedJson
                Just vh -> do
                  -- Generate a new passphrase + overwrite the keyfile.
                  let keyfilePath = T.unpack (fromMaybe (T.pack (repoKeysDir (adPaths deps) </> T.unpack (repoIdText rid))) (srKeyfilePath r))
                      vaultKey = cVaultKey (srCredential r)
                  eGen <- generateDeployKey vh vaultKey keyfilePath (repoIdText rid)
                  case eGen of
                    Left err -> pure (errJson status500 err)
                    Right newPub -> do
                      -- Upsert the repo with the new public key.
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

----------------------------------------------------------------------------
-- /api/secrets — vault secrets CRUD
----------------------------------------------------------------------------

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

-- | Handle POST /api/secrets — store a secret (upsert). Body: {name,
-- value}. Returns 201 + {"name": ...} (the value is never echoed). 400 on
-- a missing/empty name or value. 500 when the vault is unconfigured/locked.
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

-- | Handle PUT /api/secrets/:name — update a secret (upsert). Body:
-- {value}. The name is taken from the path. Returns 200 + {"name": ...}.
-- 400 on a missing/empty value. 500 when the vault is unconfigured/locked.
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

-- | Handle DELETE /api/secrets/:name — remove a secret. Idempotent: 204
-- whether or not the key existed. 500 when the vault is unconfigured/locked.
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

-- ---------------------------------------------------------------------------
-- Machine keys (B15)
-- ---------------------------------------------------------------------------

-- | Classify an existing key file without ever reading its contents into a
-- place a human can see.
--
-- The probe is @ssh-keygen -y -P '' -f <path>@, the only reliable classifier
-- available: exit 0 means the key parses and needs no passphrase; exit 255 with
-- "incorrect passphrase" means it parses but is encrypted; anything else means
-- it is not a usable key.
--
-- __The mode is set first, deliberately.__ A key at 0644 makes @ssh-keygen@
-- print "UNPROTECTED PRIVATE KEY FILE" and exit non-zero, which is
-- indistinguishable from a parse failure — the permissions error would
-- masquerade as "not a key". Verified on OpenSSH 10.2p1.
--
-- Note this function is about /usability/, not trust: setting the mode is a
-- repair of something the operator already asked us to use.
data KeyKind = KeyUnencrypted | KeyEncrypted
  deriving stock (Eq, Show)

-- | Why a key could not be settled. 'NeedsPassphrase' is the one case the
-- client must react to by asking the human something, so it is distinguished
-- rather than being folded into the message text.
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

-- | The HTTP reply for a key that could not be settled. 400 either way; the
-- code is what tells the client whether to ask the human for a passphrase.
keyRefusalResponse :: KeyRefusal -> IO Response
keyRefusalResponse kr = pure (jsonLBS status400 (A.encode
  (apiErrorJson (keyRefusalCode kr) (keyRefusalMessage kr))))

classifyKeyFile :: FilePath -> IO (Either Text KeyKind)
classifyKeyFile path = do
  isFile <- doesFileExist path
  if not isFile
    then pure (Left "not found")
    else do
      -- Best effort: if the mode cannot be set the probe below reports the
      -- truth and we relay it. Not fatal on its own.
      _ <- try @IOException (setFileMode path 0o600)
      (ec, _out, err) <- readCreateProcessWithExitCode
        (proc "ssh-keygen" ["-y", "-P", "", "-f", path]) ""
      pure $ case ec of
        ExitSuccess -> Right KeyUnencrypted
        ExitFailure _
          | "incorrect passphrase" `T.isInfixOf` T.pack err -> Right KeyEncrypted
          | otherwise -> Left "not a usable SSH private key"

-- | Read a passphrase from an existing vault secret, named by the human.
--
-- The request carries only the secret's NAME — never its value — so the value
-- is read here, on the server, exactly as a repository's credential names a
-- vault key. A missing secret is refused at the field rather than being turned
-- into a bare "needs passphrase": the human chose it, so it should be there.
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

-- | Resolve the @key@ field of a machine being created or updated.
--
-- This is the save-time half of 'resolveKey': it performs the IO the pure
-- resolver cannot, and it is the ONLY place a keypair is generated. It runs
-- under the machines write lock, while a human is demonstrably present.
--
-- Rules, matching the requirements table:
--
--   * Field absent ('Nothing')          → no key. Today's behaviour.
--   * Field blank (@Just ""@)            → generate.
--   * Field names a missing path         → generate (per the requirements; the
--     PR body flags this as the one rule I would reconsider, because it is
--     indistinguishable from a typo).
--   * Field names an existing key        → classify. Unencrypted: use directly.
--     Encrypted: store the supplied passphrase — or the value of the stored
--     secret the human named — in the vault.
--   * Field names a non-key file         → refuse with the path, at the field.
--
-- __Vault closed is a refusal, never a downgrade.__ Generating requires storing a
-- passphrase. If the vault is unavailable, this fails rather than writing an
-- unencrypted private key to disk, which would be the worst available outcome
-- in a security product.
resolveMachineKeyOnSave
  :: ApiDeps
  -> SealPaths
  -> MachineName               -- ^ already validated by 'validateMachineInput'
  -> Maybe FilePath            -- ^ the @key@ field as sent
  -> Maybe Text                -- ^ a passphrase supplied by the human, if any
  -> Maybe Text                -- ^ or the name of a stored secret to use as it
  -> IO (Either KeyRefusal (Maybe FilePath))
resolveMachineKeyOnSave deps paths name mRaw mSuppliedPass mSuppliedSecret =
  case mRaw of
    -- Absent: no key. Today's behaviour, exactly.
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

    -- A supplied encrypted key. A passphrase typed now is stored; a stored
    -- secret named by the human is read here and stored under the same machine
    -- key, so the value never leaves the server. Otherwise the one already in
    -- the vault is reused.
    --
    -- Reusing it is not an optimisation, it is required for the machine to work
    -- at all after it is saved: every later operation on an encrypted key —
    -- Test connection, a re-save that touched some other field — would otherwise
    -- demand a passphrase the operator has already given, and there is no
    -- question on screen for them to answer.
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
      -- Nothing typed: accept a passphrase that is already stored for this
      -- machine, and only ask if there is none.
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
          -- An encrypted key with no passphrase anywhere cannot be used by Seal,
          -- ever. Refusing here, rather than saving and failing at connect time,
          -- is the whole point of prompting at save time. The refusal is tagged
          -- so the client can tell "ask the human for a passphrase" apart from
          -- any other 400 without matching on this sentence.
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

-- | The public half of a machine's key, for display. 'Nothing' when the machine
-- has no key, when it is a user-supplied key (Seal cannot read its public half
-- without the private one, and will not), or when the file is gone.
--
-- Only ever the PUBLIC key. The private key half is never read, returned, or
-- logged.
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

-- | Classify a key file's public-key algorithm from a bounded prefix of a
-- regular file. Rejects fifos/devices and anything past the cap, so an
-- operator-supplied path cannot stall a gateway request. No subprocess.
keyFileAlgorithmFromFile :: FilePath -> IO (Maybe Text)
keyFileAlgorithmFromFile path = do
  eRes <- try @IOException $ do
    -- Open non-blocking first, then fstat the OPEN fd: a stat-then-open would
    -- let a regular file be swapped for a fifo between the two, and opening a
    -- fifo with a writer-less read could block a request.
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

-- | The algorithm for a machine's configured key, if any.
machineKeyAlgorithm :: Maybe FilePath -> IO (Maybe Text)
machineKeyAlgorithm Nothing = pure Nothing
machineKeyAlgorithm (Just p) = keyFileAlgorithmFromFile p
-- | Extract the @name@ field from a JSON object (the secret name).
extractSecretName :: A.Value -> Maybe Text
extractSecretName = parseMaybe (withObject "secret" (.: "name"))

-- | Extract the @value@ field from a JSON object (the secret value).
extractSecretValue :: A.Value -> Maybe Text
extractSecretValue = parseMaybe (withObject "secret" (.: "value"))

-- | A keypair's fixed recipe: the algorithm argv and the comment prefix
-- (including its trailing '-'). There is no default constructor and no
-- "algorithm" argument, so the machine path cannot choose a type by accident.
data KeygenPlan = KeygenPlan
  { kpAlgArgs       :: [String]
  , kpCommentPrefix :: String
  }
  deriving stock (Eq, Show)

-- | The machine plan. NIST P-384, never ed25519, never nistp256: @-t ecdsa@
-- without @-b 384@ silently produces nistp256 (verified on OpenSSH 10.2p1),
-- which is the trap this line exists to avoid. There is no algorithm
-- parameter anywhere on the machine path.
machineKeygenPlan :: KeygenPlan
machineKeygenPlan = KeygenPlan ["-t", "ecdsa", "-b", "384"] "seal-machine-key-"

-- | The repo-deploy plan. Unchanged algorithm and argv; deploy keys are a
-- separate compatibility surface (requirements constraint 1).
deployKeygenPlan :: KeygenPlan
deployKeygenPlan = KeygenPlan ["-t", "ed25519"] "seal-deploy-key-"

-- | Pure argv projection, exported so a test can assert it byte-for-byte.
keygenArgv :: KeygenPlan -> FilePath -> Text -> Text -> [String]
keygenArgv plan keyfile passphrase comment =
  kpAlgArgs plan
    <> [ "-f", keyfile
       , "-N", T.unpack passphrase
       , "-C", kpCommentPrefix plan <> T.unpack comment
       ]

-- | Mint a keypair for a MACHINE. No algorithm argument: 'machineKeygenPlan'
-- is the only place the key type is chosen.
generateMachineKey :: VaultHandle -> Text -> FilePath -> Text -> IO (Either Text Text)
generateMachineKey = generateKeypairWith machineKeygenPlan

-- | Mint a REPO DEPLOY keypair (algorithm and argv unchanged).
generateDeployKey :: VaultHandle -> Text -> FilePath -> Text -> IO (Either Text Text)
generateDeployKey = generateKeypairWith deployKeygenPlan

-- | The mechanics both share: a CSPRNG 32-byte passphrase (base64) → vhPut →
-- ssh-keygen → read the .pub. NOT exported; the algorithm lives in the plan,
-- never in a default, so this primitive cannot mint a key whose type it chose.
generateKeypairWith :: KeygenPlan -> VaultHandle -> Text -> FilePath -> Text -> IO (Either Text Text)
generateKeypairWith plan vh vaultKey keyfilePath comment = do
  -- Ensure the parent directory exists (ssh-keygen won't create it).
  let keyfilesDir = takeDirectory keyfilePath
  createDirectoryIfMissing True keyfilesDir
  -- Remove any existing keyfile + .pub so ssh-keygen does not prompt
  -- "Overwrite (y/n)?" interactively (the server pipes empty stdin, so
  -- ssh-keygen would exit 1 on the prompt). Rotation semantics: the new
  -- keypair replaces the old.
  let pubPath = keyfilePath <> ".pub"
  ignoringDoesNotExist $ removeFile keyfilePath
  ignoringDoesNotExist $ removeFile pubPath
  -- A CSPRNG passphrase, base64-encoded. (Not randomRIO: a filename and a
  -- vault key name are exactly the kind of secret-adjacent value this repo
  -- already generates with system entropy.)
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

-- | Is @child@ inside @parent@? A lexical prefix test on normalised paths,
-- used to decide whether a keyfile is one Seal created.
--
-- Lexical, not canonicalised, on purpose: @canonicalizePath@ on a path that no
-- longer exists throws, and the file is about to be deleted. The value was
-- written by Seal itself from a validated machine name, so there is no symlink
-- to resolve — and if someone has since replaced the directory, the delete
-- simply fails and is ignored.
isUnder :: FilePath -> FilePath -> Bool
isUnder parent child =
  let p = splitDirectories parent
      c = splitDirectories child
  in take (length p) c == p && length c > length p

-- | Remove a file, swallowing 'isDoesNotExistError' so callers don't need
-- to pre-check existence. Avoids a TOCTOU race between doesFileExist and
-- removeFile (two processes could both delete the same keyfile).
ignoringDoesNotExist :: IO () -> IO ()
ignoringDoesNotExist act = void (try act :: IO (Either SomeException ()))

----------------------------------------------------------------------------
-- CORS headers
jsonHeader :: Header
jsonHeader = (mkHN "Content-Type", "application/json")

-- | Make a HeaderName from a String.
mkHN :: String -> HeaderName
mkHN = CI.mk . BC.pack
