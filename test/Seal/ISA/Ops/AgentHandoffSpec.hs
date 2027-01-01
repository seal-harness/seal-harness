{-# LANGUAGE OverloadedStrings #-}
module Seal.ISA.Ops.AgentHandoffSpec (spec) where

import Control.Concurrent (threadDelay, myThreadId)
import Control.Monad (forM_, void)
import Data.Aeson (Value (..), object, (.=))
import Data.Aeson.KeyMap qualified as KeyMap
import Data.IORef
import Data.Text (Text)
import Data.Text qualified as T
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Agent.Def.Backend
import Seal.Agent.Def.Types (adId, agentDefIdText, mkAgentDefId)
import Seal.Agent.Runtime.Delegation qualified as Del
import Seal.Agent.Runtime.Delegation
  ( ChildWorkerOutcome (..)
  , ChildExitReason (..)
  , defaultDelegationConfig
  , newSpawnPauseFlag
  , SpawnPauseFlag
  )
import Seal.Agent.Runtime.Registry
  ( AgentRuntime
  , newAgentRuntime
  , listAgents
  , aiParentSession
  , aiStatus
  , hasRunningChildren
  , registerRunningAgent
  , AgentStatus (Running)
  )
import Seal.Config.Paths (SealPaths (..), sessionDir)
import Seal.Core.Types (SessionId, mkSystemSessionId)
import Seal.ISA.Opcode
  ( OpResult (..), localBackend, opAuthorize, opRun, toDesc, toInSchema )
import Seal.ISA.Ops.Agent
  ( AgentStartWiring (..)
  , AgentHandoffDeps (..)
  , gateOpen
  , agentDefWriteOp
  , agentManageOp
  )
import Seal.Providers.Class (ToolResultPart (..))
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (saveSessionMeta)
import Seal.Types.App (App, runApp)
import Seal.Types.Config (defaultConfig)
import Seal.Types.Env (mkEnv)
import Seal.Logging.Logger (testSealLogger)

runTestApp :: App a -> IO a
runTestApp act = do logger <- testSealLogger; env <- mkEnv logger defaultConfig; runApp env act

sampleSession :: SessionId
sampleSession = mkSystemSessionId "s1"

samplePaths :: SealPaths
samplePaths = SealPaths
  { spHome = "/tmp/seal-test"
  , spConfig = "/tmp/seal-test/config"
  , spState = "/tmp/seal-test/state"
  , spKeys = "/tmp/seal-test/keys"
  , spCache = "/tmp/seal-test/cache"
  }

-- | A worker that records it ran and returns a completed outcome.
recordingWorker :: IORef Int -> Del.AgentWorkerBuilder
recordingWorker ref _ _ _ _ = do
  modifyIORef' ref (+1)
  pure (ChildWorkerOutcome (Just "done") CerCompleted 0 0 (Just (mkSystemSessionId "handoff-child")))

-- | A worker that records the def id it was given and that it ran.
recordingWorkerSeen :: IORef (Maybe Text) -> IORef Int -> Del.AgentWorkerBuilder
recordingWorkerSeen seenRef ref def _ _ _ = do
  writeIORef seenRef (Just (agentDefIdText (adId def)))
  modifyIORef' ref (+1)
  pure (ChildWorkerOutcome (Just "done") CerCompleted 0 0 (Just (mkSystemSessionId "handoff-child")))

-- | A caller meta with the given bound agent, at the sample session id.
boundAgentMeta :: Text -> SessionMeta
boundAgentMeta aid = boundAgentMeta' { smAgent = Just (either (error . T.unpack) id (mkAgentDefId aid)) }

-- | A caller meta with no bound agent, at the sample session id.
boundAgentMeta' :: SessionMeta
boundAgentMeta' =
  SessionMeta
    { smId = sampleSession
    , smProvider = "ollama"
    , smModel = "llama3"
    , smChannel = "web"
    , smParent = Nothing
    , smAgent = Nothing
    , smSystemOverride = Nothing
    , smAgentName = Nothing
    , smDescription = Nothing
    , smSealFrontMatter = True
    , smRepoUrl = Nothing
    , smMachine = Nothing
    , smRepoBranch = Nothing
    , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
    , smCreatedAt = read "1970-01-01 00:00:00 UTC"
    , smLastActive = read "1970-01-01 00:00:00 UTC"
    }

-- | A stub worker that should never be called (used in authorize tests).
stubWorker :: Del.AgentWorkerBuilder
stubWorker _ _ _ _ = pure (ChildWorkerOutcome (Just "stub") CerCompleted 0 0 Nothing)

-- | Build a minimal AgentStartWiring for handoff tests.
mkWiring :: AgentDefBackend -> AgentRuntime -> SpawnPauseFlag -> AgentStartWiring
mkWiring backend rt pauseFlag = AgentStartWiring
  { aswDefBackend = backend
  , aswRuntime = rt
  , aswConfig = pure defaultDelegationConfig
  , aswPauseFlag = pauseFlag
  , aswParentActivity = Nothing
  , aswMintSession = pure (mkSystemSessionId "fresh-session")
  , aswParentDepth = 0
  , aswWorker = stubWorker
  , aswGate = gateOpen
  , aswPaths = samplePaths
  , aswParentSession = sampleSession
  , aswRunRecords = Nothing
  , aswOnIdleCompletion = Nothing
  , aswOnSubagentSpawn = Nothing
  , aswOnSubagentSettle = Nothing
  , aswDefaultAgent = pure Nothing
  }

-- | Handoff deps with a stub worker and no tab callback (tests).
stubDeps :: Del.AgentWorkerBuilder -> AgentHandoffDeps
stubDeps worker = AgentHandoffDeps { ahdWorker = worker, ahdEnsureTab = Nothing }

-- | Handoff deps that track whether ensureTab was called.
tabTrackingDeps :: IORef Bool -> Del.AgentWorkerBuilder -> AgentHandoffDeps
tabTrackingDeps ref worker = AgentHandoffDeps
  { ahdWorker = worker
  , ahdEnsureTab = Just (\_ -> writeIORef ref True)
  }

spec :: Spec
spec = describe "Seal.ISA.Ops.AgentHandoff" $ do
  describe "AGENT_MANAGE action=handoff (authorize)" $ do
    it "accepts action=handoff with id + goal" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      let wiring = mkWiring backend rt pauseFlag
      case opAuthorize (agentManageOp wiring (stubDeps stubWorker))
                       (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text), "goal" .= ("do stuff" :: Text)]) of
        Right () -> pure ()
        Left e   -> expectationFailure ("expected authorize to pass, got: " <> T.unpack e)

    it "rejects missing goal" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      let wiring = mkWiring backend rt pauseFlag
      case opAuthorize (agentManageOp wiring (stubDeps stubWorker))
                       (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)]) of
        Left e   -> T.isInfixOf "goal" e `shouldBe` True
        Right () -> expectationFailure "expected authorize to reject missing goal"

    it "accepts goal-only (no id): the agent is resolved at run time" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      let wiring = mkWiring backend rt pauseFlag
      case opAuthorize (agentManageOp wiring (stubDeps stubWorker))
                       (object ["action" .= ("handoff" :: Text), "goal" .= ("do stuff" :: Text)]) of
        Right () -> pure ()
        Left e   -> expectationFailure ("expected authorize to accept goal-only, got: " <> T.unpack e)

    it "rejects a blank goal" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      let wiring = mkWiring backend rt pauseFlag
      case opAuthorize (agentManageOp wiring (stubDeps stubWorker))
                       (object ["action" .= ("handoff" :: Text), "goal" .= ("   " :: Text)]) of
        Left e   -> T.isInfixOf "goal" e `shouldBe` True
        Right () -> expectationFailure "expected authorize to reject a blank goal"

    it "accepts notify true and false" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      let wiring = mkWiring backend rt pauseFlag
          auth = opAuthorize (agentManageOp wiring (stubDeps stubWorker))
      auth (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text),
                    "goal" .= ("go" :: Text), "notify" .= False]) `shouldBe` Right ()
      auth (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text),
                    "goal" .= ("go" :: Text), "notify" .= True]) `shouldBe` Right ()

    it "refuses a notify that is not a boolean (null included)" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      let wiring = mkWiring backend rt pauseFlag
          auth v = opAuthorize (agentManageOp wiring (stubDeps stubWorker))
                     (object (["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text),
                               "goal" .= ("go" :: Text)] <> v))
      case auth ["notify" .= ("yes" :: Text)] of
        Left e -> T.isInfixOf "notify" e `shouldBe` True
        Right () -> expectationFailure "expected a string notify to be refused"
      case auth ["notify" .= (Null :: Value)] of
        Left e -> T.isInfixOf "notify" e `shouldBe` True
        Right () -> expectationFailure "expected a null notify to be refused"

    it "rejects batch mode (tasks array instead of goal)" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      let wiring = mkWiring backend rt pauseFlag
      case opAuthorize (agentManageOp wiring (stubDeps stubWorker))
                       (object ["action" .= ("handoff" :: Text)
                               , "tasks" .= [object ["id" .= ("a1" :: Text), "goal" .= ("go" :: Text)]]]) of
        Left e   -> T.isInfixOf "goal" e `shouldBe` True
        Right () -> expectationFailure "expected authorize to reject batch mode (no top-level goal)"

  describe "AGENT_MANAGE action=handoff (goal-only: which agent?)" $ do
    it "uses the session's bound agent (smAgent) when no id is given" $
      withSystemTempDirectory "seal-handoff-bound" $ \tmp -> do
        let paths = samplePathsAt tmp
        backend <- noneBackend
        rt <- newAgentRuntime
        pauseFlag <- newSpawnPauseFlag
        ran <- newIORef (0 :: Int)
        seen <- newIORef (Nothing :: Maybe Text)
        _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                               (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                       , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
        saveSessionMeta paths (boundAgentMeta "a1")
        let wiring = (mkWiring backend rt pauseFlag) { aswPaths = paths }
            deps = stubDeps (recordingWorkerSeen seen ran)
        r <- runTestApp (opRun (agentManageOp wiring deps) localBackend
                              (object ["action" .= ("handoff" :: Text), "goal" .= ("go" :: Text)]))
        orIsError r `shouldBe` False
        threadDelay 100000
        readIORef ran `shouldReturn` 1
        readIORef seen `shouldReturn` Just "a1"

    it "falls back to the configured default agent when the session has none" $
      withSystemTempDirectory "seal-handoff-default" $ \tmp -> do
        let paths = samplePathsAt tmp
        backend <- noneBackend
        rt <- newAgentRuntime
        pauseFlag <- newSpawnPauseFlag
        ran <- newIORef (0 :: Int)
        seen <- newIORef (Nothing :: Maybe Text)
        _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                               (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                       , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
        saveSessionMeta paths boundAgentMeta'
        let wiring = (mkWiring backend rt pauseFlag)
              { aswPaths = paths
              , aswDefaultAgent = pure (Just (either (error . T.unpack) id (mkAgentDefId "a1"))) }
            deps = stubDeps (recordingWorkerSeen seen ran)
        r <- runTestApp (opRun (agentManageOp wiring deps) localBackend
                              (object ["action" .= ("handoff" :: Text), "goal" .= ("go" :: Text)]))
        orIsError r `shouldBe` False
        threadDelay 100000
        readIORef ran `shouldReturn` 1
        readIORef seen `shouldReturn` Just "a1"

    it "fails truthfully when no agent is named, none is bound, and no default exists" $
      withSystemTempDirectory "seal-handoff-none" $ \tmp -> do
        let paths = samplePathsAt tmp
        backend <- noneBackend
        rt <- newAgentRuntime
        pauseFlag <- newSpawnPauseFlag
        ran <- newIORef (0 :: Int)
        saveSessionMeta paths boundAgentMeta'
        let wiring = (mkWiring backend rt pauseFlag) { aswPaths = paths }
            deps = stubDeps (recordingWorker ran)
        r <- runTestApp (opRun (agentManageOp wiring deps) localBackend
                              (object ["action" .= ("handoff" :: Text), "goal" .= ("go" :: Text)]))
        orIsError r `shouldBe` True
        case orParts r of
          [TrpText t] -> T.isInfixOf "no agent" t `shouldBe` True
          _ -> expectationFailure "expected one text part naming the missing agent"
        readIORef ran `shouldReturn` 0

  describe "AGENT_MANAGE action=handoff (goal-only precedence)" $ do
    it "prefers the session's bound agent over the configured default" $
      withSystemTempDirectory "seal-handoff-precedence" $ \tmp -> do
        let paths = samplePathsAt tmp
        backend <- noneBackend
        rt <- newAgentRuntime
        pauseFlag <- newSpawnPauseFlag
        ran <- newIORef (0 :: Int)
        seen <- newIORef (Nothing :: Maybe Text)
        forM_ (["a1", "a2"] :: [Text]) $ \aid ->
          void (runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                                 (object ["id" .= aid, "name" .= ("g" :: Text)
                                         , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)])))
        saveSessionMeta paths (boundAgentMeta "a1")
        let wiring = (mkWiring backend rt pauseFlag)
              { aswPaths = paths
              , aswDefaultAgent = pure (Just (either (error . T.unpack) id (mkAgentDefId "a2"))) }
            deps = stubDeps (recordingWorkerSeen seen ran)
        r <- runTestApp (opRun (agentManageOp wiring deps) localBackend
                              (object ["action" .= ("handoff" :: Text), "goal" .= ("go" :: Text)]))
        orIsError r `shouldBe` False
        threadDelay 100000
        readIORef seen `shouldReturn` Just "a1"

  describe "AGENT_MANAGE action=handoff (run)" $ do
    it "returns immediately with session_id + subagent_id (running)" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      ran <- newIORef (0 :: Int)
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                     , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      let wiring = mkWiring backend rt pauseFlag
          deps = stubDeps (recordingWorker ran)
      r <- runTestApp (opRun (agentManageOp wiring deps) localBackend
                            (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                    , "goal" .= ("do the thing" :: Text)]))
      orIsError r `shouldBe` False
      case orParts r of
        [TrpText t] -> do
          T.isInfixOf "running" t `shouldBe` True
          T.isInfixOf "handoff" t `shouldBe` True
        _ -> expectationFailure "expected a single text part"
      threadDelay 100000
      readIORef ran `shouldReturn` 1

    it "a def-resolution failure (no child session) still delivers the completion" $ do
      withSystemTempDirectory "seal-handoff-resolve-fail" $ \tmp -> do
        let paths = samplePathsAt tmp
        backend <- noneBackend
        rt <- newAgentRuntime
        pauseFlag <- newSpawnPauseFlag
        saveSessionMeta paths (callerMetaWithRepo Nothing)
        ran <- newIORef (0 :: Int)
        wokeRef <- newIORef (0 :: Int)
        let wiring = (mkWiringAt paths backend rt pauseFlag)
                       { aswOnIdleCompletion = Just (modifyIORef' wokeRef (+1)) }
        r <- runTestApp (opRun (agentManageOp wiring (stubDeps (recordingWorker ran))) localBackend
                              (object ["action" .= ("handoff" :: Text), "id" .= ("nope" :: Text)
                                      , "goal" .= ("go" :: Text)]))
        orIsError r `shouldBe` False
        threadDelay 150000
        -- there is no peer session id, so the completion message is the only
        -- thing that can be delivered — and it must be delivered
        sidecar <- liftIOReadFile (sessionDir paths sampleSession </> "agent-completions.jsonl")
        T.isInfixOf "[subagent " sidecar `shouldBe` True
        readIORef wokeRef `shouldReturn` 1

    it "returns success immediately even for unknown def (error is async)" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      ran <- newIORef (0 :: Int)
      let wiring = mkWiring backend rt pauseFlag
          deps = stubDeps (recordingWorker ran)
      r <- runTestApp (opRun (agentManageOp wiring deps) localBackend
                            (object ["action" .= ("handoff" :: Text), "id" .= ("nope" :: Text)
                                    , "goal" .= ("go" :: Text)]))
      orIsError r `shouldBe` False
      threadDelay 100000
      readIORef ran `shouldReturn` 0

    it "registers the agent in the runtime after a delay (visible via listAgents)" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      ran <- newIORef (0 :: Int)
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                     , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      let wiring = mkWiring backend rt pauseFlag
          deps = stubDeps (recordingWorker ran)
      _ <- runTestApp (opRun (agentManageOp wiring deps) localBackend
                            (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                    , "goal" .= ("do the thing" :: Text)]))
      threadDelay 100000
      insts <- listAgents rt
      length insts `shouldBe` 1

  describe "AGENT_MANAGE action=handoff (active_tab)" $ do
    it "calls ensureTab by default (active_tab not specified)" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      ran <- newIORef (0 :: Int)
      tabCalled <- newIORef False
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                     , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      let wiring = mkWiring backend rt pauseFlag
          deps = tabTrackingDeps tabCalled (recordingWorker ran)
      _ <- runTestApp (opRun (agentManageOp wiring deps) localBackend
                            (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                    , "goal" .= ("do the thing" :: Text)]))
      readIORef tabCalled `shouldReturn` True

    it "calls ensureTab when active_tab=true" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      ran <- newIORef (0 :: Int)
      tabCalled <- newIORef False
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                     , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      let wiring = mkWiring backend rt pauseFlag
          deps = tabTrackingDeps tabCalled (recordingWorker ran)
      _ <- runTestApp (opRun (agentManageOp wiring deps) localBackend
                            (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                    , "goal" .= ("do the thing" :: Text)
                                    , "active_tab" .= True]))
      readIORef tabCalled `shouldReturn` True

    it "does NOT call ensureTab when active_tab=false" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      ran <- newIORef (0 :: Int)
      tabCalled <- newIORef False
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                     , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      let wiring = mkWiring backend rt pauseFlag
          deps = tabTrackingDeps tabCalled (recordingWorker ran)
      _ <- runTestApp (opRun (agentManageOp wiring deps) localBackend
                            (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                    , "goal" .= ("do the thing" :: Text)
                                    , "active_tab" .= False]))
      readIORef tabCalled `shouldReturn` False

  specHandoffTitle
  specHandoffRepo
-- ---------------------------------------------------------------------------
-- Handoff repo propagation (AGENT_MANAGE action=handoff, `repo` input)
-- ---------------------------------------------------------------------------

-- | A worker that captures the 'ChildTask' it was handed (and runs nothing),
-- so the opcode's task construction can be asserted.
taskRecordingWorker :: IORef (Maybe Del.ChildTask) -> Del.AgentWorkerBuilder
taskRecordingWorker ref _def _childSid task _hooks = do
  writeIORef ref (Just task)
  pure (ChildWorkerOutcome (Just "done") CerCompleted 0 0
         (Just (mkSystemSessionId "handoff-child")))

-- | 'AgentStartWiring' over an explicit 'SealPaths' (so the caller's
-- @session.json@ can be seeded in a temp dir).
mkWiringAt :: SealPaths -> AgentDefBackend -> AgentRuntime -> SpawnPauseFlag -> AgentStartWiring
mkWiringAt paths backend rt pauseFlag =
  (mkWiring backend rt pauseFlag) { aswPaths = paths }

-- | A caller session meta carrying the given repo.
callerMetaWithRepo :: Maybe Text -> SessionMeta
callerMetaWithRepo mRepo = SessionMeta
  { smId = sampleSession
  , smProvider = "ollama"
  , smModel = "llama3"
  , smChannel = "web"
  , smParent = Nothing
  , smAgent = Nothing
  , smSystemOverride = Nothing
  , smAgentName = Nothing
  , smDescription = Nothing
  , smSealFrontMatter = True
  , smRepoUrl = mRepo
  ,smMachine    = Nothing
  , smRepoBranch = Nothing
  , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
  , smCreatedAt = t
  , smLastActive = t
  }
  where
    t = read "1970-01-01 00:00:00 UTC"

-- ---------------------------------------------------------------------------
-- The handoff session's title (`description` input) (#160)
-- ---------------------------------------------------------------------------

specHandoffTitle :: Spec
specHandoffTitle = describe "AGENT_MANAGE action=handoff (title)" $ do
  it "passes `description` through as the task's title" $
    withSystemTempDirectory "seal-handoff-title-op" $ \tmp -> do
      let paths = samplePathsAt tmp
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                     , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      taskRef <- newIORef Nothing
      let wiring = mkWiringAt paths backend rt pauseFlag
      r <- runTestApp (opRun (agentManageOp wiring (stubDeps (taskRecordingWorker taskRef))) localBackend
                            (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                    , "goal" .= ("go" :: Text)
                                    , "description" .= ("Setup repo step" :: Text)]))
      orIsError r `shouldBe` False
      threadDelay 100000
      mTask <- readIORef taskRef
      fmap Del.ctDescription mTask `shouldBe` Just (Just "Setup repo step")

  it "omits the title when `description` is absent (today's behaviour)" $
    withSystemTempDirectory "seal-handoff-title-absent" $ \tmp -> do
      let paths = samplePathsAt tmp
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                     , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      taskRef <- newIORef Nothing
      let wiring = mkWiringAt paths backend rt pauseFlag
      r <- runTestApp (opRun (agentManageOp wiring (stubDeps (taskRecordingWorker taskRef))) localBackend
                            (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                    , "goal" .= ("go" :: Text)]))
      orIsError r `shouldBe` False
      threadDelay 100000
      mTask <- readIORef taskRef
      fmap Del.ctDescription mTask `shouldBe` Just Nothing

  it "treats a blank `description` as absent (whitespace is not a title)" $
    withSystemTempDirectory "seal-handoff-title-blank" $ \tmp -> do
      let paths = samplePathsAt tmp
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                     , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      taskRef <- newIORef Nothing
      let wiring = mkWiringAt paths backend rt pauseFlag
      r <- runTestApp (opRun (agentManageOp wiring (stubDeps (taskRecordingWorker taskRef))) localBackend
                            (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                    , "goal" .= ("go" :: Text)
                                    , "description" .= ("   " :: Text)]))
      orIsError r `shouldBe` False
      threadDelay 100000
      mTask <- readIORef taskRef
      fmap Del.ctDescription mTask `shouldBe` Just Nothing

  it "offers `description` in the tool schema (the model can only pass what it is told about)" $ do
    backend <- noneBackend
    rt <- newAgentRuntime
    pauseFlag <- newSpawnPauseFlag
    let wiring = mkWiring backend rt pauseFlag
        schema = toInSchema (agentManageOp wiring (stubDeps stubWorker))
    case schema of
      Object o -> case KeyMap.lookup "properties" o of
        Just (Object props) -> KeyMap.member "description" props `shouldBe` True
        _ -> expectationFailure "AGENT_MANAGE schema has no properties object"
      _ -> expectationFailure "AGENT_MANAGE schema is not an object"

specHandoffRepo :: Spec
specHandoffRepo = describe "AGENT_MANAGE action=handoff (repo)" $ do
  it "passes an explicit repo through with an isolated workdir" $
    withSystemTempDirectory "seal-handoff-op" $ \tmp -> do
      let paths = samplePathsAt tmp
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                     , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      taskRef <- newIORef Nothing
      let wiring = mkWiringAt paths backend rt pauseFlag
      r <- runTestApp (opRun (agentManageOp wiring (stubDeps (taskRecordingWorker taskRef))) localBackend
                            (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                    , "goal" .= ("go" :: Text)
                                    , "repo" .= ("https://explicit/x.git" :: Text)
                                    , "branch" .= ("dev" :: Text)]))
      orIsError r `shouldBe` False
      threadDelay 100000
      mTask <- readIORef taskRef
      fmap Del.ctRepo mTask `shouldBe` Just (Just (Del.RepoSpec "https://explicit/x.git" (Just "dev")))
      fmap Del.ctIsolateWorkdir mTask `shouldBe` Just True

  it "inherits the caller's repo when `repo` is absent, and says so" $
    withSystemTempDirectory "seal-handoff-inherit" $ \tmp -> do
      let paths = samplePathsAt tmp
      saveSessionMeta paths ((callerMetaWithRepo (Just "https://caller/repo.git"))
                              { smRepoBranch = Just "release/1.2" })
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                     , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      taskRef <- newIORef Nothing
      let wiring = mkWiringAt paths backend rt pauseFlag
      r <- runTestApp (opRun (agentManageOp wiring (stubDeps (taskRecordingWorker taskRef))) localBackend
                            (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                    , "goal" .= ("go" :: Text)]))
      orIsError r `shouldBe` False
      case orParts r of
        [TrpText t] -> do
          T.isInfixOf "https://caller/repo.git" t `shouldBe` True
          T.isInfixOf "@release/1.2" t `shouldBe` True
        _ -> expectationFailure "expected a single text part"
      threadDelay 100000
      mTask <- readIORef taskRef
      fmap Del.ctRepo mTask
        `shouldBe` Just (Just (Del.RepoSpec "https://caller/repo.git" (Just "release/1.2")))

  it "leaves ctRepoUrl Nothing (and reports none) when nobody has a repo" $
    withSystemTempDirectory "seal-handoff-none" $ \tmp -> do
      let paths = samplePathsAt tmp
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                     , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      taskRef <- newIORef Nothing
      let wiring = mkWiringAt paths backend rt pauseFlag
      r <- runTestApp (opRun (agentManageOp wiring (stubDeps (taskRecordingWorker taskRef))) localBackend
                            (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                    , "goal" .= ("go" :: Text)]))
      orIsError r `shouldBe` False
      case orParts r of
        [TrpText t] -> T.isInfixOf "repo: none" t `shouldBe` True
        _           -> expectationFailure "expected a single text part"
      threadDelay 100000
      mTask <- readIORef taskRef
      fmap Del.ctRepo mTask `shouldBe` Just Nothing

  it "rejects an invalid repo and does not spawn" $
    withSystemTempDirectory "seal-handoff-bad" $ \tmp -> do
      let paths = samplePathsAt tmp
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      ran <- newIORef (0 :: Int)
      let wiring = mkWiringAt paths backend rt pauseFlag
      r <- runTestApp (opRun (agentManageOp wiring (stubDeps (recordingWorker ran))) localBackend
                            (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                    , "goal" .= ("go" :: Text)
                                    , "repo" .= ("https://x/y.git; rm -rf /" :: Text)]))
      orIsError r `shouldBe` True
      case orParts r of
        [TrpText t] -> T.isInfixOf "repo" t `shouldBe` True
        _           -> expectationFailure "expected a single text part"
      threadDelay 100000
      readIORef ran `shouldReturn` 0

  it "an explicit branch switches the branch of the inherited repo" $
    withSystemTempDirectory "seal-handoff-branch" $ \tmp -> do
      let paths = samplePathsAt tmp
      saveSessionMeta paths ((callerMetaWithRepo (Just "https://caller/repo.git"))
                              { smRepoBranch = Just "main" })
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                     , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      taskRef <- newIORef Nothing
      let wiring = mkWiringAt paths backend rt pauseFlag
      r <- runTestApp (opRun (agentManageOp wiring (stubDeps (taskRecordingWorker taskRef))) localBackend
                            (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                    , "goal" .= ("go" :: Text)
                                    , "branch" .= ("release/9" :: Text)]))
      orIsError r `shouldBe` False
      threadDelay 100000
      mTask <- readIORef taskRef
      fmap Del.ctRepo mTask
        `shouldBe` Just (Just (Del.RepoSpec "https://caller/repo.git" (Just "release/9")))

  it "rejects an invalid branch and does not spawn" $
    withSystemTempDirectory "seal-handoff-badbranch" $ \tmp -> do
      let paths = samplePathsAt tmp
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      ran <- newIORef (0 :: Int)
      let wiring = mkWiringAt paths backend rt pauseFlag
      r <- runTestApp (opRun (agentManageOp wiring (stubDeps (recordingWorker ran))) localBackend
                            (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                    , "goal" .= ("go" :: Text)
                                    , "branch" .= ("bad branch" :: Text)]))
      orIsError r `shouldBe` True
      case orParts r of
        [TrpText t] -> T.isInfixOf "branch" t `shouldBe` True
        _           -> expectationFailure "expected a single text part"
      threadDelay 100000
      readIORef ran `shouldReturn` 0

  describe "AGENT_MANAGE action=handoff (WU-4: parent linkage)" $ do
    -- Three defects fixed by WU-4 (plan §4): the handoff callback
    -- registered the child as its own parent, never appended the
    -- completion to the caller's sidecar, and never woke an idle parent.
    -- The fix mirrors handleStartBackground's callback shape.
    it "registers the handoff child with the SPAWNING session as parent (not itself)" $ do
      withSystemTempDirectory "seal-handoff-parent" $ \tmp -> do
        let paths = samplePathsAt tmp
        backend <- noneBackend
        rt <- newAgentRuntime
        pauseFlag <- newSpawnPauseFlag
        _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                               (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                       , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
        ran <- newIORef (0 :: Int)
        let wiring = mkWiringAt paths backend rt pauseFlag
        r <- runTestApp (opRun (agentManageOp wiring (stubDeps (recordingWorker ran))) localBackend
                              (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                      , "goal" .= ("go" :: Text)]))
        orIsError r `shouldBe` False
        threadDelay 150000
        insts <- listAgents rt
        case insts of
          [i] -> aiParentSession i `shouldBe` sampleSession
          _   -> expectationFailure "expected exactly one registered instance"
    it "a running handoff does not keep the caller busy: it is a peer, not a child" $ do
      withSystemTempDirectory "seal-handoff-idle" $ \tmp -> do
        let paths = samplePathsAt tmp
        backend <- noneBackend
        rt <- newAgentRuntime
        pauseFlag <- newSpawnPauseFlag
        _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                               (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                       , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
        ran <- newIORef (0 :: Int)
        let wiring = mkWiringAt paths backend rt pauseFlag
            slowWorker d s t h = threadDelay 2000000 >> recordingWorker ran d s t h
        r <- runTestApp (opRun (agentManageOp wiring (stubDeps slowWorker)) localBackend
                              (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                      , "goal" .= ("go" :: Text)]))
        orIsError r `shouldBe` False
        threadDelay 150000
        insts <- listAgents rt
        map aiStatus insts `shouldBe` [Running]
        hasRunningChildren rt sampleSession `shouldReturn` False

    it "appends the handoff completion to the CALLER's sidecar (visible in the parent transcript)" $ do
      withSystemTempDirectory "seal-handoff-sidecar" $ \tmp -> do
        let paths = samplePathsAt tmp
        backend <- noneBackend
        rt <- newAgentRuntime
        pauseFlag <- newSpawnPauseFlag
        -- Production invariant: the CALLER session always has a state
        -- dir (its transcript lives there). The sidecar append targets
        -- <state>/sessions/<caller>/agent-completions.jsonl; create the
        -- caller's dir by persisting its meta, as the real gateway does.
        saveSessionMeta paths (callerMetaWithRepo Nothing)
        _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                               (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                       , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
        ran <- newIORef (0 :: Int)
        let wiring = mkWiringAt paths backend rt pauseFlag
        r <- runTestApp (opRun (agentManageOp wiring (stubDeps (recordingWorker ran))) localBackend
                              (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                      , "goal" .= ("go" :: Text)]))
        orIsError r `shouldBe` False
        threadDelay 150000
        -- The sidecar file lives at <state>/sessions/<parent>/agent-completions.jsonl
        sidecar <- liftIOReadFile (sessionDir paths sampleSession </> "agent-completions.jsonl")
        -- ^ the sidecar the turn engine drains at the next turn start
        --   (Handles.Transcript.completionSidecarPath)
        T.isInfixOf "done" sidecar `shouldBe` True
    it "fires the idle-completion hook so an idle parent wakes" $ do
      withSystemTempDirectory "seal-handoff-wake" $ \tmp -> do
        let paths = samplePathsAt tmp
        backend <- noneBackend
        rt <- newAgentRuntime
        pauseFlag <- newSpawnPauseFlag
        _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                               (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                       , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
        ran <- newIORef (0 :: Int)
        wokeRef <- newIORef (0 :: Int)
        let wiring' = (mkWiringAt paths backend rt pauseFlag)
                        { aswOnIdleCompletion = Just (modifyIORef' wokeRef (+1)) }
        r <- runTestApp (opRun (agentManageOp wiring' (stubDeps (recordingWorker ran))) localBackend
                              (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                      , "goal" .= ("go" :: Text)]))
        orIsError r `shouldBe` False
        threadDelay 150000
        readIORef wokeRef `shouldReturn` 1

  describe "AGENT_MANAGE action=handoff (notify, WU-4)" $ do
    let mkPaths' = samplePathsAt

    it "says the originator will be told when notify is on (default)" $ do
      withSystemTempDirectory "seal-handoff-notify-on" $ \tmp -> do
        let paths = mkPaths' tmp
        backend <- noneBackend
        rt <- newAgentRuntime
        pauseFlag <- newSpawnPauseFlag
        _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                               (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                       , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
        ran <- newIORef (0 :: Int)
        r <- runTestApp (opRun (agentManageOp (mkWiringAt paths backend rt pauseFlag)
                                              (stubDeps (recordingWorker ran))) localBackend
                             (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                     , "goal" .= ("go" :: Text)]))
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "You will be told when this session stops thinking" t `shouldBe` True
            T.isInfixOf "No completion notification will be delivered" t `shouldBe` False
          _ -> expectationFailure "expected one text part"
        threadDelay 150000

    it "says it will NOT be told when notify is false, and appends nothing" $ do
      withSystemTempDirectory "seal-handoff-notify-off" $ \tmp -> do
        let paths = mkPaths' tmp
        backend <- noneBackend
        rt <- newAgentRuntime
        pauseFlag <- newSpawnPauseFlag
        saveSessionMeta paths (callerMetaWithRepo Nothing)
        _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                               (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                       , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
        ran <- newIORef (0 :: Int)
        wokeRef <- newIORef (0 :: Int)
        let wiring' = (mkWiringAt paths backend rt pauseFlag)
                        { aswOnIdleCompletion = Just (modifyIORef' wokeRef (+1)) }
        r <- runTestApp (opRun (agentManageOp wiring' (stubDeps (recordingWorker ran))) localBackend
                              (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                      , "goal" .= ("go" :: Text), "notify" .= False]))
        case orParts r of
          [TrpText t] -> T.isInfixOf "You will NOT be told" t `shouldBe` True
          _ -> expectationFailure "expected one text part"
        threadDelay 150000
        sidecarExists <- doesFileExist (sessionDir paths sampleSession </> "agent-completions.jsonl")
        sidecarExists `shouldBe` False
        readIORef wokeRef `shouldReturn` 0

    it "writes the peer notice (not the sub-agent completion) and exactly one line" $ do
      withSystemTempDirectory "seal-handoff-notice" $ \tmp -> do
        let paths = mkPaths' tmp
        backend <- noneBackend
        rt <- newAgentRuntime
        pauseFlag <- newSpawnPauseFlag
        saveSessionMeta paths (callerMetaWithRepo Nothing)
        _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                               (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                       , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
        ran <- newIORef (0 :: Int)
        r <- runTestApp (opRun (agentManageOp (mkWiringAt paths backend rt pauseFlag)
                                              (stubDeps (recordingWorker ran))) localBackend
                             (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                     , "goal" .= ("go" :: Text)]))
        orIsError r `shouldBe` False
        threadDelay 150000
        sidecar <- liftIOReadFile (sessionDir paths sampleSession </> "agent-completions.jsonl")
        -- exactly one JSON message line
        length (filter (not . T.null) (T.lines sidecar)) `shouldBe` 1
        T.isInfixOf "[session " sidecar `shouldBe` True
        T.isInfixOf "is waiting for input]" sidecar `shouldBe` True
        T.isInfixOf "[subagent " sidecar `shouldBe` False

    it "a failed first run yields a failed notice, never waiting-for-input" $ do
      withSystemTempDirectory "seal-handoff-failed" $ \tmp -> do
        let paths = mkPaths' tmp
        backend <- noneBackend
        rt <- newAgentRuntime
        pauseFlag <- newSpawnPauseFlag
        saveSessionMeta paths (callerMetaWithRepo Nothing)
        _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                               (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                       , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
        let failingWorker _ _ _ _ =
              pure (ChildWorkerOutcome (Just "boom") CerError 0 0 (Just (mkSystemSessionId "handoff-child")))
        r <- runTestApp (opRun (agentManageOp (mkWiringAt paths backend rt pauseFlag)
                                              (stubDeps failingWorker)) localBackend
                             (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                     , "goal" .= ("go" :: Text)]))
        orIsError r `shouldBe` False
        threadDelay 150000
        sidecar <- liftIOReadFile (sessionDir paths sampleSession </> "agent-completions.jsonl")
        T.isInfixOf "failed]" sidecar `shouldBe` True
        T.isInfixOf "is waiting for input]" sidecar `shouldBe` False

    it "carries the parsed notify on the ChildTask" $ do
      withSystemTempDirectory "seal-handoff-spawnrecord" $ \tmp -> do
        let paths = mkPaths' tmp
        backend <- noneBackend
        rt <- newAgentRuntime
        pauseFlag <- newSpawnPauseFlag
        _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                               (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                       , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
        -- a worker that records the task it was handed
        taskRef <- newIORef (Nothing :: Maybe Del.ChildTask)
        let captureWorker _ _ t _ = do
              writeIORef taskRef (Just t)
              pure (ChildWorkerOutcome (Just "ok") CerCompleted 0 0 (Just (mkSystemSessionId "handoff-child")))
        _ <- runTestApp (opRun (agentManageOp (mkWiringAt paths backend rt pauseFlag)
                                              (stubDeps captureWorker)) localBackend
                             (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                     , "goal" .= ("go" :: Text), "notify" .= False]))
        threadDelay 150000
        mt <- readIORef taskRef
        fmap Del.ctNotify mt `shouldBe` Just False


  describe "AGENT_MANAGE action=handoff (first-turn idle gate, WU-4)" $ do
    it "a peer that still has a running child is NOT reported waiting for input" $ do
      withSystemTempDirectory "seal-handoff-gate" $ \tmp -> do
        let paths = samplePathsAt tmp
        backend <- noneBackend
        rt <- newAgentRuntime
        pauseFlag <- newSpawnPauseFlag
        saveSessionMeta paths (callerMetaWithRepo Nothing)
        _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                               (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                       , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
        -- a running child of the handoff peer, registered BEFORE the worker ends
        let childSid = mkSystemSessionId "handoff-child-with-child"
        wokeRef <- newIORef (0 :: Int)
        let wiring' = (mkWiringAt paths backend rt pauseFlag)
                        { aswOnIdleCompletion = Just (modifyIORef' wokeRef (+1)) }
            -- the worker registers a running child of the peer, then completes
            childMakingWorker _ peerSid' _ _ = do
              registerRunningAgent rt (either (error . T.unpack) id (mkAgentDefId "a1"))
                (Del.SubagentId "grandchild-1") peerSid' childSid 1 =<< myThreadId
              pure (ChildWorkerOutcome (Just "done") CerCompleted 0 0 (Just peerSid'))
        r <- runTestApp (opRun (agentManageOp wiring' (stubDeps childMakingWorker)) localBackend
                             (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                                     , "goal" .= ("go" :: Text)]))
        orIsError r `shouldBe` False
        threadDelay 150000
        sidecarExists <- doesFileExist (sessionDir paths sampleSession </> "agent-completions.jsonl")
        sidecarExists `shouldBe` False
        readIORef wokeRef `shouldReturn` 0

  it "exposes `repo` and `branch` in the AGENT_MANAGE input schema and names them in toDesc" $ do
    backend <- noneBackend
    rt <- newAgentRuntime
    pauseFlag <- newSpawnPauseFlag
    let op = agentManageOp (mkWiring backend rt pauseFlag) (stubDeps stubWorker)
    let schema = T.pack (show (toInSchema op))
    T.isInfixOf "repo" schema `shouldBe` True
    T.isInfixOf "branch" schema `shouldBe` True
    T.isInfixOf "repo" (toDesc op) `shouldBe` True
    T.isInfixOf "branch" (toDesc op) `shouldBe` True
    T.isInfixOf "fire-and-forget" (toDesc op) `shouldBe` False
    T.isInfixOf "notify" schema `shouldBe` True

liftIOReadFile :: FilePath -> IO Text
liftIOReadFile p = do
  s <- readFile p
  pure (T.pack s)


-- | A 'SealPaths' fixture rooted at @tmp@.
samplePathsAt :: FilePath -> SealPaths
samplePathsAt tmp = SealPaths
  { spHome = tmp
  , spConfig = tmp </> "config"
  , spState = tmp </> "state"
  , spKeys = tmp </> "keys"
  , spCache = tmp </> "cache"
  }
