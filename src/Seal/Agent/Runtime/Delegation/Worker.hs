{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.Runtime.Delegation.Worker
  ( mkDelegateWorker
  , childCcPrompt
  , delegationBlocklist
  , childBlocklist
  , effectiveRole
  , intersectAllowList
  , filterBlocklistedWith
  , narrowAllowListWith
  , handoffRepo
  , handoffMachine
  , handoffRepoRegistry
  , dispatchHandoffRepo
  , DelegationWorkerDeps (..)
  , resolveExitReason
  , resolveChildProvider
  , defNamedProvider
  ) where

import Control.Applicative ((<|>))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Seal.Agent.Runtime.AgentRecord
  ( Activity (..), AgentRecord (..), AgentState (..), readAgentRecord
  , writeAgentRecord )
import Control.Exception (SomeException, catch, mask, onException)
import Control.Monad.IO.Class (liftIO)
import Data.Aeson (Value (..), object, toJSON, (.=))
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, listToMaybe)
import Data.IORef (atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (getCurrentTime)
import Katip (Severity (..), ls)
import System.Directory (createDirectoryIfMissing)

import Seal.Agent.Def.Backend (AgentDefBackend)
import Seal.Agent.Def.Types (AgentDef (..), agentDefIdText)
import Seal.Agent.Env (AgentEnv (..))
import Seal.Agent.StreamTimeout (StreamTimeoutConfig)
import Seal.Agent.VccCompaction (VccConfig)
import Seal.Agent.Loop (ChildStopKind (..), childStopKind, runTurn)
import Seal.Agent.Runtime.Delegation
  ( AgentWorkerBuilder
  , ChildExitReason (..)
  , ChildTask (..)
  , ChildWorkerOutcome (..)
  , ChildProviderInfo (..)
  , ChildRunHooks (..)
  , RepoSpec (..)
  , catchChildSync
  )
import Seal.Channel.Caps (AskPrompt (..), ChannelCaps (..))
import Data.Default (def)
import System.FilePath ((</>))

import Seal.Tools.OutputLog (OutputLogDir (..))
import Seal.Tools.OutputTransform (TransformConfig)
import Seal.Config.Paths
  ( SealPaths, SessionLocation (..), locateSession, sessionDir, sessionLogPath )
import Seal.Core.Types (ModelId (..), OpName (..), SessionId, sessionIdText)
import Seal.Handles.AskReply (ApprovalCache, AskKind (..), noPromptReply)
import Seal.Handles.Transcript (IndexedTranscriptHandle (..), IndexedTranscriptWrite (..), recordSessionNoticeEntry, withIndexedTranscript)
import Seal.ISA.Dispatch (dispatch, recordSetupRepoResult)
import Seal.ISA.Opcode (localBackend)
import Seal.ISA.Ops.Repo (setupRepoOp)
import Seal.ISA.Registry (Registry, mkRegistry)
import Seal.ISA.RepeatDetect (RepeatTrack)
import Seal.Logging.Exceptions (mkCorrelationId)
import Seal.Logging.Global (globalLogIO)
import Seal.Providers.Class (SomeProvider)
import Seal.Providers.Registry
  ( resolveDefaultModelForName )
import Seal.Config.File (RuntimeConfig (..), providerDefaultModel)
import Seal.Security.Policy (AllowList (..), AutonomyLevel)
import Seal.Harness.Id (harnessIdToText, newHarnessId)
import Seal.Session.Log (appendSessionLog)
import Seal.Transcript.Entries (EntryKind (..), EntryRecord (..))
import Seal.Transcript.TurnFailure (classify, renderForLog, renderForModel, tfHeadline, tfRef)
import Seal.Session.Meta (SessionMeta (..), readSessionMeta)
import Seal.Session.Store (saveChildSessionMeta, saveSessionMeta)
import Seal.SourceControl.Clone (CloneDeps)
import Seal.Tools.Args (branchNameText, mkBranchName)
import Seal.Tools.Exec.Abort (AbortFlag)
import Seal.Config.Machines (MachineName, Selectable)
import Seal.Session.Machine (defaultMachineNow)
import Seal.Tools.Exec.Machine (rtSelectable)
import Seal.Tools.Exec.UIO.Internal (UIOEnv (..), runUIOWithEnv)
import Seal.Tools.Exec.UIOGit (uioCdCloneDeps)
import Seal.Tools.Timeout (ToolTimeoutConfig)
import Seal.Types.App (App, runApp)
import Seal.Types.Env (Env)

-- | Opcodes that a child agent must NEVER have access to. Mirrors Hermes'
-- @DELEGATE_BLOCKED_TOOLS@. Stripping these means a child cannot:
--
--   * recursively spawn its own subagents (@AGENT_START@) — that would
--     bypass the depth cap;
--   * mutate agent definitions (@AGENT_DEF_WRITE@ / @AGENT_DEF_DELETE@) —
--     only the parent should evolve the def store;
--   * introspect or control live instances (@AGENT_INSTANCES@ /
--     @AGENT_STATUS@ / @AGENT_STOP@ / @AGENT_INTERRUPT@) — those are
--     parent/operator controls, not child tools.
delegationBlocklist :: Set.Set OpName
delegationBlocklist = Set.fromList
  [ OpName "AGENT_START"
  , OpName "AGENT_DEF_WRITE"
  , OpName "AGENT_DEF_DELETE"
  , OpName "AGENT_INSTANCES"
  , OpName "AGENT_STATUS"
  , OpName "AGENT_STOP"
  , OpName "AGENT_INTERRUPT"
  ]

childBlocklist :: Maybe Text -> Bool -> Set.Set OpName
childBlocklist _ _ = Set.delete (OpName "AGENT_START") delegationBlocklist

effectiveRole :: Maybe Text -> Maybe Text -> Maybe Text
effectiveRole defRole (Just "leaf") = case defRole of
  Just "orchestrator" -> Just "leaf"
  other               -> other
effectiveRole defRole _ = defRole

intersectAllowList :: AllowList OpName -> (OpName -> Bool) -> AllowList OpName
intersectAllowList AllowAll _         = AllowAll
intersectAllowList (AllowOnly xs) inBase = AllowOnly (Set.filter inBase xs)

narrowAllowListWith :: Set.Set OpName -> AllowList OpName -> AllowList OpName
narrowAllowListWith _ AllowAll       = AllowAll
narrowAllowListWith bl (AllowOnly xs) = AllowOnly (Set.difference xs bl)

filterBlocklistedWith :: [opcode] -> Set.Set OpName -> (opcode -> OpName) -> [opcode]
filterBlocklistedWith ops bl getName =
  [ o | o <- ops, not (getName o `Set.member` bl) ]

data DelegationWorkerDeps = DelegationWorkerDeps
  { dwdPaths        :: SealPaths
  , dwdParentSid    :: SessionId
  , dwdParentLineage :: [SessionId]
  , dwdAppEnv       :: Env
  , dwdMkUIOEnv :: Maybe FilePath -> SessionId -> IO UIOEnv
  , dwdParentWorkdir :: Maybe FilePath
  , dwdAutonomy     :: AutonomyLevel
  , dwdApprovals    :: ApprovalCache
  , dwdOnDemand     :: Bool
  , dwdVccCompaction :: Maybe VccConfig
  , dwdParentDepth  :: Int
  , dwdResolveProvider
      :: AgentDef
      -> IO (Either Text (SomeProvider, ModelId, ChildProviderInfo))
  , dwdResolveProviderOverride
      :: Maybe (AgentDef -> IO (Either Text (SomeProvider, ModelId, ChildProviderInfo)))
  , dwdUnionDefBackend :: AgentDefBackend
  , dwdChildRegistry
      :: [SessionId] -> AgentDef -> Int -> Maybe Text -> SessionId -> ChannelCaps -> IO Registry
  , dwdChildSystemPrompt :: AgentDef -> ChildTask -> IO (Maybe Text)
  , dwdOnEntry :: SessionId -> IO ()
  , dwdChannel :: Text
  , dwdAbortFlag :: SessionId -> IO AbortFlag
  , dwdRepeatTrack :: SessionId -> IO RepeatTrack
  , dwdToolTimeout :: ToolTimeoutConfig
  , dwdStreamTimeout :: StreamTimeoutConfig
  , dwdOutputTransform :: TransformConfig
  , dwdTopLevel :: !Bool
  , dwdMaxTurns :: Int
  , dwdMaxModelRetries :: Int
  , dwdRetryBaseDelayMs :: Int
  , dwdRunStarted :: SessionId -> IO (Bool -> IO ())
  }

childCcPrompt :: AskPrompt -> IO Text
childCcPrompt ap = case apKind ap of
  AkGate -> pure noPromptReply
  AkAskHuman -> pure ""

mkDelegateWorker :: DelegationWorkerDeps -> AgentWorkerBuilder
mkDelegateWorker deps agentDef childSid task hooks = do
  let topLevel = dwdTopLevel deps
      paths    = dwdPaths deps
      childDepth = if topLevel then 0 else dwdParentDepth deps + 1
  mParentDir <-
    if topLevel
      then pure (Right (sessionDir paths (dwdParentSid deps)))
      else do
        loc <- locateSession paths (dwdParentSid deps)
        case loc of
          Located pdir -> pure (Right pdir)
          NotFound ->
            pure (Left ("agent start failed: cannot locate the parent session "
                         <> sessionIdText (dwdParentSid deps)
                         <> " — no directory for that id holds a session."
                         <> " The spawn cannot be placed, so it is not started."))
          LookupFailed e ->
            pure (Left ("agent start failed: looking up the parent session "
                         <> sessionIdText (dwdParentSid deps)
                         <> " failed: " <> e))
  case mParentDir of
    Left why -> do
      -- Report, do not throw: a thrown exception would bypass crError entirely
      -- and manufacture a fresh "unknown error", the very defect this change
      -- exists to end. Log against the PARENT's log — the child has no dir.
      appendSessionLog (Just (sessionLogPath paths (dwdParentSid deps))) "ERROR" why
      globalLogIO ErrorS (ls why)
      writeIORef (crhProvider hooks) (defNamedProvider agentDef)
      pure (ChildWorkerOutcome (Just why) CerError 0 0 (Just childSid))
    Right parentDir -> do
      let childDir = if topLevel
                       then sessionDir paths childSid
                       else parentDir </> "agents" </> T.unpack (sessionIdText childSid)
      createDirectoryIfMissing True childDir
      runChild childDir parentDir topLevel childDepth
  where
    runChild childDir parentDirForMeta isTopLvl depth = do
      writeSpawnRecord deps childDir agentDef task childSid depth
      let resolve = case dwdResolveProviderOverride deps of
            Just testResolve -> testResolve agentDef
            Nothing          -> dwdResolveProvider deps agentDef
      eProv <- resolve
      case eProv of
        Left err -> do
          let partial = defNamedProvider agentDef
          writeIORef (crhProvider hooks) partial
          pure (ChildWorkerOutcome
                 (Just ("agent start failed: " <> err))
                 CerError 0 0 (Just childSid))
        Right (prov, model, identity) -> do
          writeIORef (crhProvider hooks) (Just identity)
          mExisting <- readAgentRecord childDir
          case mExisting of
            Just rec -> writeAgentRecord childDir rec
              { arProvider = Just (cpiLabel identity)
              , arModel = let ModelId m = model in if T.null m then Nothing else Just m
              }
            Nothing -> pure ()
          withIndexedTranscript childDir $ \childTHandle -> do
            mRepo <- if isTopLvl
                       then writeHandoffMeta deps childSid agentDef (ctRepo task)
                                                (ctDescription task)
                       else writeChildMeta deps parentDirForMeta childSid (ctDescription task) >> pure Nothing
            terminalReasonRef <- newIORef (Nothing :: Maybe ChildExitReason)
            let started = if isTopLvl then dwdRunStarted deps childSid else pure (const (pure ()))
                ended finish exitCase = do
                  crashed <- isJust <$> readIORef terminalReasonRef
                  finish (not crashed && exitCase)
            generalRun started ended $ do
              summaryRef <- newIORef (Nothing :: Maybe Text)
              stopFanoutDoneRef <- newIORef False
              let capturingCaps = def
                    { ccSend = \t -> atomicModifyIORef' summaryRef (const (Just t, ()))
                    , ccStreaming    = False
                    , ccPrompt       = childCcPrompt
                    , ccContextNotice = recordSessionNoticeEntry childTHandle
                    }
              let childLineage = if isTopLvl
                                   then [childSid]
                                   else childSid : dwdParentLineage deps
              childReg <- dwdChildRegistry deps childLineage agentDef depth
                                            (effectiveRole (adRole agentDef) (ctRole task))
                                            childSid capturingCaps
              let anchor = if ctIsolateWorkdir task then Nothing else dwdParentWorkdir deps
              childUioEnv <- dwdMkUIOEnv deps anchor childSid
              childSystem <- dwdChildSystemPrompt deps agentDef task
              childAbortFlag <- dwdAbortFlag deps childSid
              childRepeatTrack <- dwdRepeatTrack deps childSid
              case mRepo of
                Nothing -> pure ()
                Just repo -> do
                  cloneDeps <- runUIOWithEnv childUioEnv uioCdCloneDeps
                  runApp (dwdAppEnv deps) $
                    dispatchHandoffRepo childTHandle
                      (handoffRepoRegistry cloneDeps (dwdAutonomy deps)
                         (rtSelectable (uieMachines childUioEnv)))
                      childUioEnv (dwdToolTimeout deps) childAbortFlag
                      repo (Just (dwdChannel deps))
              let childEnvOnStop = Just (\t -> atomicModifyIORef' summaryRef (const (Just t, ())))
              let env = AgentEnv
                    { aeProvider   = prov
                    , aeProviderLabel = providerLabel agentDef
                    , aeModel      = model
                    , aeSystem     = childSystem
                    , aeRegistry   = childReg
                    , aeTranscript = childTHandle
                    , aeBackend    = localBackend
                    , aeUIOEnv     = childUioEnv
                    , aeCaps       = capturingCaps
                    , aeSession    = childSid
                    , aeMaxTurns   = dwdMaxTurns deps
                    , aeChannel    = dwdChannel deps
                    , aeMessageSource = Nothing
                    , aeAutonomy   = dwdAutonomy deps
                    , aeApprovals  = dwdApprovals deps
                    , aeDebugRequestsPath = Nothing
                        , aeDebugResponsePath = Nothing
                        , aeMaxModelRetries = dwdMaxModelRetries deps
                        , aeRetryBaseDelayMs = dwdRetryBaseDelayMs deps
                    , aeOnEntry    = dwdOnEntry deps childSid
                    , aeOnUserMessage = Nothing
                    , aeOnStop     = childEnvOnStop
                    , aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \name input ->
                        updateActivity deps childDir agentDef childSid (toolActivity name input)
                    , aeOnTextDelta = Nothing
                    , aeOnDemandSchemas = dwdOnDemand deps
                    , aeVccCompaction = dwdVccCompaction deps
                    , aeLogPath    = Just (childDir </> "seal.log")
                     , aeAbortFlag  = childAbortFlag
                     , aeRepeatTrack = childRepeatTrack
                     , aeOutputLogDir = Just (OutputLogDir (childDir </> "tool-output"))
                    , aeOutputTransform = dwdOutputTransform deps
                    , aeToolTimeout = dwdToolTimeout deps
                    , aeStreamTimeout = dwdStreamTimeout deps
                    }
              catchChildSync (runApp (dwdAppEnv deps) (runTurn env (ctGoal task))) $ \e -> do
                writeIORef terminalReasonRef (Just CerError)
                reportChildFailure childTHandle childDir childSid e
              summary <- readIORef summaryRef
              fanoutDone <- readIORef stopFanoutDoneRef
              terminalReason <- readIORef terminalReasonRef
              let exitReason = resolveExitReason summary fanoutDone terminalReason
              pure (ChildWorkerOutcome summary exitReason 0 0 (Just childSid))
    generalRun :: IO f -> (f -> Bool -> IO ()) -> IO r -> IO r
    generalRun started ended act = mask $ \restore -> do
      finish <- started
      r <- restore act `onException` ended finish False
      ended finish True
      pure r
    providerLabel d = if T.null (adProvider d) then "ollama" else adProvider d

resolveExitReason
  :: Maybe Text
  -> Bool
  -> Maybe ChildExitReason
  -> ChildExitReason
resolveExitReason summary fanoutDone terminalReason = fromMaybe fallback classified
  where
    fallback = CerMaxIterations
    kindToReason = \case
      CskMaxTurns       -> CerMaxIterations
      CskProviderError  -> CerError
      CskRetryExhausted -> CerError
      CskTruncation     -> CerError
      CskAbort          -> CerInterrupted
    classified = case (terminalReason, fanoutDone) of
      (Just reason, _) -> Just reason
      (Nothing, True)
        | (childStopKind <$> summary) == Just (Just CskAbort) -> Just CerInterrupted
        | otherwise -> Just CerCompleted
      (Nothing, False)  -> case summary of
        Just s -> case childStopKind s of
          Just kind -> Just (kindToReason kind)
          Nothing  -> Nothing
        Nothing -> Nothing

writeChildMeta :: DelegationWorkerDeps -> FilePath -> SessionId -> Maybe Text -> IO ()
writeChildMeta deps parentDir childSid mDescription = do
  mParent <- loadParentMeta deps
  now <- getCurrentTime
  let (provider, model) = case mParent of
        Just pm -> (smProvider pm, smModel pm)
        Nothing -> ("unknown", "unknown")
  saveChildSessionMeta (dwdPaths deps) parentDir childSid SessionMeta
    { smId = childSid
    , smProvider = provider
    , smModel = model
    , smChannel = "agent"
    , smParent = Just (dwdParentSid deps)
    , smAgent = Nothing
    , smSystemOverride = Nothing
    , smAgentName = Nothing
    , smDescription = mDescription
    , smSealFrontMatter = True
    , smRepoUrl = Nothing
    ,smMachine    = Nothing
    , smRepoBranch = Nothing
    , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
    , smCreatedAt = now
    , smLastActive = now
    }

loadParentMeta :: DelegationWorkerDeps -> IO (Maybe SessionMeta)
loadParentMeta deps = readSessionMeta (dwdPaths deps) (dwdParentSid deps)

handoffRepo :: Maybe Text -> Maybe Text -> Maybe SessionMeta -> Maybe RepoSpec
handoffRepo explicitUrl explicitBranch mParent = case nonBlank explicitUrl of
  Just url -> Just (RepoSpec url (validBranch (nonBlank explicitBranch)))
  Nothing  -> do
    url <- mParent >>= nonBlank . smRepoUrl
    let inherited = mParent >>= validBranch . smRepoBranch
        branch = validBranch (nonBlank explicitBranch)
    pure (RepoSpec url (pick branch inherited))
  where
    nonBlank :: Maybe Text -> Maybe Text
    nonBlank Nothing  = Nothing
    nonBlank (Just t)
      | T.null (T.strip t) = Nothing
      | otherwise          = Just (T.strip t)
    validBranch :: Maybe Text -> Maybe Text
    validBranch Nothing  = Nothing
    validBranch (Just b) = case mkBranchName b of
      Right bn -> Just (branchNameText bn)
      Left _   -> Nothing
    pick (Just x) _ = Just x
    pick Nothing y  = y

handoffMachine :: Maybe SessionMeta -> Maybe MachineName -> Maybe MachineName
handoffMachine mParent mDefault = (mParent >>= smMachine) <|> mDefault

handoffRepoRegistry :: CloneDeps -> AutonomyLevel -> [Selectable] -> Registry
handoffRepoRegistry cloneDeps autonomy selectable =
  mkRegistry [setupRepoOp cloneDeps autonomy selectable]

dispatchHandoffRepo
  :: IndexedTranscriptHandle -> Registry -> UIOEnv -> ToolTimeoutConfig
  -> AbortFlag -> RepoSpec -> Maybe Text -> App ()
dispatchHandoffRepo h reg uioEnv toolTimeout abortFlag repo mChannel = do
  let input = object
        ([ "url" .= rsUrl repo ]
         <> maybe [] (\b -> ["branch" .= b]) (rsBranch repo))
  res <- dispatch reg h localBackend uioEnv toolTimeout abortFlag Nothing
                    (OpName "SETUP_REPO") input
  case res of
    Left dErr ->
      liftIO (globalLogIO WarningS
               (ls ("[handoff] SETUP_REPO dispatch failed for " <> rsUrl repo
                    <> ": " <> T.pack (show dErr))))
    Right opRes ->
      liftIO (recordSetupRepoResult h (OpName "SETUP_REPO") input opRes mChannel)

writeHandoffMeta
  :: DelegationWorkerDeps -> SessionId -> AgentDef -> Maybe RepoSpec -> Maybe Text
  -> IO (Maybe RepoSpec)
writeHandoffMeta deps childSid agentDef taskRepo mDescription = do
  mParent <- loadParentMeta deps
  now <- getCurrentTime
  let (provider, model) = case mParent of
        Just pm -> (smProvider pm, smModel pm)
        Nothing -> ("unknown", "unknown")
      repo = handoffRepo (rsUrl <$> taskRepo) (taskRepo >>= rsBranch) mParent
      agentName = let n = T.strip (adName agentDef)
                  in if T.null n then Nothing else Just n
  mDefault <- case mParent >>= smMachine of
    Just _  -> pure Nothing
    Nothing -> defaultMachineNow (dwdPaths deps)
  saveSessionMeta (dwdPaths deps) SessionMeta
    { smId = childSid
    , smProvider = provider
    , smModel = model
    , smChannel = "agent"
    , smParent = Nothing
    , smAgent = Just (adId agentDef)
    , smSystemOverride = Nothing
    , smAgentName = agentName
    , smDescription = mDescription
    , smSealFrontMatter = True
    , smRepoUrl = rsUrl <$> repo
    , smMachine = handoffMachine mParent mDefault
    , smRepoBranch = repo >>= rsBranch
    , smBranchedFrom = Nothing
    -- The handoff names the agent this session runs; a repository it
    -- clones must not replace it.
    , smAgentChosen = True
    , smModelChosen = True
    , smCreatedAt = now
    , smLastActive = now
    }
  pure repo

-- | Record a crashed child worker's failure on its own transcript and log.
--
-- Deliberately minimal: the child has no 'TurnDeps' here, so this writes the
-- durable entry and the operator-log line itself rather than going through
-- 'Seal.Core.TurnEngine.reportTurnFailure'. Every step is best-effort --
-- reporting a failure must never take the worker down with it.
reportChildFailure
  :: IndexedTranscriptHandle -> FilePath -> SessionId -> SomeException -> IO ()
reportChildFailure childHandle childDir childSid e = do
  corr <- mkCorrelationId
  let failure = classify Nothing e corr
  (do now <- getCurrentTime
      hid <- newHarnessId
      prior <- itwReadConversation childHandle
      let entry = EntryRecord
            { erId = harnessIdToText hid
            , erTimestamp = now
            , erKind = EKHarness
            , erConvLen = 1
            , erEnvelope = Nothing
            , erUsage = Nothing
            , erStop = Nothing
            , erDurationMs = Nothing
            , erHarness = Just "turn-failure"
            , erCorrelation = Just (tfRef failure)
            , erMeta = Map.fromList
                [ ("headline", String (tfHeadline failure))
                , ("failure", toJSON failure) ]
            }
      itwRecordAndAck childHandle
        (IndexedTranscriptWrite (prior <> [renderForModel failure]) entry))
    `catch` \(_ :: SomeException) -> pure ()
  appendSessionLog (Just (childDir </> "seal.log"))
    "ERROR" (renderForLog failure <> "; child=" <> sessionIdText childSid)


defNamedProvider :: AgentDef -> Maybe ChildProviderInfo
defNamedProvider agentDef
  | T.null label = Nothing
  | otherwise    = Just (ChildProviderInfo label Nothing Nothing)
  where
    label = T.strip (adProvider agentDef)

-- | Resolve a child's provider label + model, or explain why it cannot.
--
-- Replaces the old @fallbackMeta@ (issue #374), which supplied the hardcoded
-- pair @provider = \"ollama\"@ / @model = \"glm-5.2:cloud\"@ whenever the
-- parent's @session.json@ could not be read. That guess was invisible: a child
-- would run a provider the operator never configured, with no error, no log
-- line, and nothing in the notification saying so. Precedence is now explicit:
--
--   1. the def's own @provider@ / @model@ (a def may set either independently);
--   2. the parent session meta field;
--   3. the operator's CONFIG default (@[providers.<label>] default_model@,
--      then @default_model@, then the implementation's default for that
--      provider) — a configured choice, not one baked into the source tree.
--
-- When the parent meta is UNREADABLE and the def does not fully specify
-- provider AND model, resolution FAILS with an error naming the exact file.
-- A spawn that cannot know its lineage's provider must not guess: the guess is
-- how children ended up attempting @glm-5.2:cloud@ on someone else's box.
--
-- The @FilePath@ is the parent's @session.json@ path, passed in (rather than
-- recomputed here) so the error can name the file the operator should inspect
-- and so tests can inject an arbitrary path.
resolveChildProvider
  :: RuntimeConfig
  -> FilePath
  -> Maybe SessionMeta
  -> AgentDef
  -> Either Text (Text, ModelId)
resolveChildProvider cfg metaPath mParentMeta agentDef = do
  provider <- case providerCandidates of
    (v : _) -> Right v
    []      -> Left (missingMeta "provider"
                     <> noProviderDefaultSuffix)
  model <- case modelCandidates provider of
    (v : _) -> Right (ModelId v)
    []      -> Left (missingMeta "model"
                     <> noModelDefaultSuffix)
  pure (provider, model)
  where
    defProvider = T.strip (adProvider agentDef)
    defModel = let ModelId m = adModel agentDef in T.strip m

    metaProvider = maybe "" (T.strip . smProvider) mParentMeta
    metaModel    = maybe "" (T.strip . smModel) mParentMeta

    -- Ordered, blank-dropped candidates: "absent" and "explicitly blank" are
    -- the same thing here (a def with no override).
    -- Issue #374: when the parent meta is UNREADABLE (not merely blank), a
    -- config default must not be used to paper over it. The def's own provider
    -- is a deliberate choice and stands; otherwise the spawn fails and names
    -- the file. Otherwise a corrupt session.json would silently route the
    -- child to a provider its lineage never had — the exact masking that made
    -- the old hardcoded fallback so hard to diagnose.
    providerCandidates
      | Nothing <- mParentMeta = nonEmpty [ defProvider ]
      | otherwise              = nonEmpty
          [ defProvider
          , metaProvider
          , maybe "" T.strip (rcDefaultProvider cfg)
          ]

    modelCandidates provider
      | Nothing <- mParentMeta = nonEmpty [ defModel ]
      | otherwise              = nonEmpty
          [ defModel
          , metaModel
          , maybe "" T.strip (providerDefaultModel cfg provider)
          , maybe "" T.strip (rcDefaultModel cfg)
          , let ModelId m = resolveDefaultModelForName cfg provider in m
          ]

    missingMeta what
      | Nothing <- mParentMeta =
          "cannot resolve child provider: parent session meta unreadable ("
            <> T.pack metaPath <> ") and the agent def specifies no " <> what
            <> ". Fix the file, or set " <> what <> " on the def."
      | otherwise =
          "cannot resolve child provider: no " <> what <> " on the agent def,"
            <> " the parent session meta (" <> T.pack metaPath <> "),"

    noProviderDefaultSuffix
      | Nothing <- mParentMeta = ""
      | otherwise = " and no default_provider is configured."
    noModelDefaultSuffix
      | Nothing <- mParentMeta = ""
      | otherwise = " and no default_model is configured."

    nonEmpty = filter (not . T.null)

writeSpawnRecord
  :: DelegationWorkerDeps -> FilePath -> AgentDef -> ChildTask -> SessionId -> Int
  -> IO ()
writeSpawnRecord deps childDir agentDef task childSid depth = do
  now <- getCurrentTime
  let mLabel = defNamedProvider agentDef
  writeAgentRecord childDir AgentRecord
    { arAgent         = agentDefIdText (adId agentDef)
    , arParentSession = dwdParentSid deps
    , arChildSession  = childSid
    , arProvider      = cpiLabel <$> mLabel
    , arModel         = modelOf agentDef
    , arDepth         = depth
    , arStartedAt     = now
    , arEndedAt       = Nothing
    , arState         = AgentRunning
    , arCause         = Nothing
    , arActivity      = Nothing
    , arGoal          = nonEmpty (ctGoal task)
    , arContext       = ctContext task >>= nonEmpty
    , arNotify        = Just (ctNotify task)
    }
  where
    modelOf d = let ModelId m = adModel d in if T.null m then Nothing else Just m
    nonEmpty t = if T.null (T.strip t) then Nothing else Just t

updateActivity :: DelegationWorkerDeps -> FilePath -> AgentDef -> SessionId -> Activity -> IO ()
updateActivity _deps childDir _agentDef _childSid activity = do
  mRec <- readAgentRecord childDir
  case mRec of
    Just rec
      | arState rec == AgentRunning
      , arActivity rec /= Just activity ->
          writeAgentRecord childDir rec { arActivity = Just activity }
    _ -> pure ()

toolActivity :: OpName -> Value -> Activity
toolActivity (OpName name) input =
  Activity { aTool = name, aLine = clipLine (tellingInput input) }
  where
    clipLine t =
      let flat = T.unwords (T.words t)
      in if T.length flat > 100 then T.take 99 flat <> "…" else flat

tellingInput :: Value -> Text
tellingInput (Object o) =
  fromMaybe "" $ listToMaybe
    [ t
    | k <- ["command", "cmd", "binary", "file_path", "path", "pattern"
           , "query", "url", "question", "action", "name", "id"]
    , Just (String t) <- [KeyMap.lookup (Key.fromText k) o]
    , not (T.null t)
    ]
tellingInput _ = ""

