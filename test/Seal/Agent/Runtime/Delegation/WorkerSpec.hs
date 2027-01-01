{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.Runtime.Delegation.WorkerSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Exception (SomeException, catch, throwIO)
import Data.Aeson (Value (..), object, withObject, (.:), (.:?), (.=))
import Data.Aeson.Types (parseMaybe)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Control.Monad (join)
import Data.List (findIndex)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime, diffUTCTime, getCurrentTime)
import System.Directory
  ( createDirectoryIfMissing, doesDirectoryExist, doesFileExist )
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Test.QuickCheck

import Seal.Agent.Def.Backend (noneBackend)
import Seal.Agent.Def.Types (AgentDef (..), AgentDefId (..), agentDefIdText)
import Seal.Agent.Runtime.AgentRecord (AgentRecord (..), AgentState (..), readAgentRecord)
import Seal.Agent.Runtime.Delegation ( ChildExitReason (..)
  , defaultDelegationConfig, newSpawnPauseFlag
  , ChildProviderInfo (..)
  , ChildRunHooks (..)
  , ChildTask (..)
  , ChildWorkerOutcome (..)
  , RepoSpec (..)
  )
import Seal.Agent.Runtime.Delegation.Worker
import Seal.Agent.Runtime.Registry (newAgentRuntime)
import Seal.Core.TurnEngine (broadcastSessionEntries)
import Seal.Gateway.StreamBroker (newStreamBroker, readEntryCursor)
import Seal.Channel.Caps (AskPrompt (..), ChannelCaps (..))
import Seal.Config.Machines (localMachineName, mkMachineName)
import Seal.Config.File
  ( defaultMaxTurns, defaultMaxModelRetries, defaultModelRetryBaseDelayMs )
import Seal.Tools.OutputTransform (defaultTransform)
import Seal.Config.Paths
  ( SealPaths (..), agentSessionDir, sessionDir, sessionEntriesPath, sessionMetaPath )
import Seal.Core.Types
  ( ModelId (..), OpName (..), SessionId, ToolCallId (..), mkSystemSessionId
  , sessionIdText )
import Seal.Agent.ContextChoice (ChoiceAnswer (..))
import Seal.Handles.AskReply (AskKind (..), newApprovalCache, noPromptReply)
import Seal.Handles.Transcript (readEntries, withIndexedTranscript)
import Seal.ISA.Opcode (Opcode (..), OpResult (..), localBackend, opRun)
import Seal.ISA.Ops.Agent
  ( AgentHandoffDeps (..), AgentStartWiring (..), agentDefWriteOp, agentManageOp, gateOpen )
import Seal.ISA.Registry (lookupOp, mkRegistry)
import Seal.ISA.RepeatDetect (newSessionRepeatRegistry, lookupOrCreateRepeatTrack)
import Seal.Logging.Logger (testSealLogger)
import Seal.Providers.Class
  ( CompletionResponse (..), ContentBlock (..), Provider (..), SomeProvider (..)
  , StopReason (..), ToolResultPart (..), Usage (..) )
import Seal.Security.Policy (AllowList (..), AutonomyLevel (..))
import Seal.Session.Meta (SessionMeta (..), readSessionMeta)
import Seal.Session.Store (saveChildSessionMeta, saveSessionMeta)
import Seal.SourceControl.Clone (stubCloneDeps)
import Seal.TestHelpers.Arbitrary ()
import Seal.TestHelpers.ScriptProvider (ScriptProvider (..))
import Seal.Tools.Exec.UIO (uioLiftIO)
import Seal.Tools.Exec.Abort (newAbortFlag)
import Seal.Tools.Exec.UIO.Internal
  (mkRemoteUntrustedIOStub, mkTestUIOEnv)
import Seal.Tools.Timeout (defaultToolTimeoutConfig)
import Seal.Agent.StreamTimeout (defaultStreamTimeoutConfig)
import Seal.Transcript.Entries (EntryKind (..), EntryRecord (..))
import Seal.Types.App (runApp)
import Seal.Types.Config (defaultConfig)
import Seal.Types.Env (mkEnv)
import Seal.Util.StrictIO (decodeFileStrict)
import System.FilePath ((</>))

agentStart :: OpName
agentStart = OpName "AGENT_START"

newtype CountingProvider = CountingProvider (IORef [CompletionResponse], IORef Int)

instance Provider CountingProvider where
  complete (CountingProvider (scriptRef, countRef)) _ = do
    modifyIORef' countRef (+ 1)
    let pop rs = case rs of
          (r : rest) -> (rest, r)
          []         -> ([], CompletionResponse [CbText "done"] StopEnd (Usage 0 0))
    fmap Right (atomicModifyIORef' scriptRef pop)
  listModels _ = pure (Right [])

degenerateResponse :: CompletionResponse
degenerateResponse = CompletionResponse [] StopEnd (Usage 0 0)

toolUseResponse :: Text -> CompletionResponse
toolUseResponse tid =
  CompletionResponse [CbToolUse (ToolCallId tid) agentStart Null] StopToolUse (Usage 0 0)

spec :: Spec
spec = describe "Seal.Agent.Runtime.Delegation.Worker" $ do
  describe "childBlocklist" $ do
    it "always drops AGENT_START (the gated nested op is the enforcement)" $ do
      Set.member agentStart (childBlocklist (Just "leaf") True) `shouldBe` False
      Set.member agentStart (childBlocklist Nothing True) `shouldBe` False
      Set.member agentStart (childBlocklist (Just "orchestrator") True) `shouldBe` False
      Set.member agentStart (childBlocklist (Just "orchestrator") False) `shouldBe` False

    it "always blocks the rest of the blocklist (membership)" $ do
      let bl = childBlocklist (Just "orchestrator") True
      Set.member (OpName "AGENT_DEF_WRITE") bl `shouldBe` True
      Set.member (OpName "AGENT_DEF_DELETE") bl `shouldBe` True
      Set.member (OpName "AGENT_INSTANCES") bl `shouldBe` True
      Set.member (OpName "AGENT_STATUS") bl `shouldBe` True
      Set.member (OpName "AGENT_STOP") bl `shouldBe` True
      Set.member (OpName "AGENT_INTERRUPT") bl `shouldBe` True

    it "is a subset of the static delegationBlocklist (property)" $
      property $ \r e ->
        Set.isSubsetOf (childBlocklist (roleText <$> r) e) delegationBlocklist

  describe "narrowAllowList (role-aware)" $ do
    it "keeps AGENT_START (present-but-rejecting via the gate)" $
      narrowAllowListWith
        (childBlocklist (Just "leaf") True)
        (AllowOnly (Set.fromList [agentStart, OpName "FILE_READ"]))
        `shouldBe` AllowOnly (Set.fromList [agentStart, OpName "FILE_READ"])

  describe "effectiveRole" $ do
    it "orchestrator def + no ctRole = orchestrator" $
      effectiveRole (Just "orchestrator") Nothing `shouldBe` Just "orchestrator"

    it "orchestrator def + ctRole leaf = leaf (narrowing)" $
      effectiveRole (Just "orchestrator") (Just "leaf") `shouldBe` Just "leaf"

    it "orchestrator def + ctRole orchestrator = orchestrator (no-op)" $
      effectiveRole (Just "orchestrator") (Just "orchestrator") `shouldBe` Just "orchestrator"

    it "orchestrator def + garbage ctRole = orchestrator (ignored, not widened)" $
      effectiveRole (Just "orchestrator") (Just "admin") `shouldBe` Just "orchestrator"

    it "leaf def + ctRole orchestrator = leaf (never widened)" $
      effectiveRole (Just "leaf") (Just "orchestrator") `shouldBe` Just "leaf"

    it "leaf def + garbage ctRole = leaf" $
      effectiveRole (Just "leaf") (Just "admin") `shouldBe` Just "leaf"

    it "no def role + anything = leaf" $ do
      effectiveRole Nothing Nothing `shouldBe` Nothing
      effectiveRole Nothing (Just "orchestrator") `shouldBe` Nothing

    it "a leaf def can never be widened by any task input (property)" $
      property $ \ct -> ioProperty $
        case effectiveRole (Just "leaf") (fmap roleText ct) of
          Nothing     -> pure ()
          Just "leaf" -> pure ()
          Just other  -> expectationFailure ("widened to: " <> T.unpack other)

  describe "resolveExitReason (WU-2: structural exit reason)" $ do
    it "a genuine final answer (fanoutDone, summary present) is CerCompleted" $ do
      resolveExitReason (Just "done") True Nothing `shouldBe` CerCompleted
    it "crash reason wins even when a summary leaked in (the WU-1 bug shape)" $ do
      resolveExitReason (Just "child runTurn raised: kaboom") False (Just CerError)
        `shouldBe` CerError
    it "summary text is never treated as completion when the fanout never fired" $ do
      resolveExitReason (Just "(stopped: reached the 90-turn limit for this message. Ask again to continue, or raise `max_turns` in config.toml.)") False Nothing
        `shouldBe` CerMaxIterations
    it "provider error text classifies to CerError, not completion" $ do
      resolveExitReason (Just "ollama/llama3> provider error: connection refused") False Nothing
        `shouldBe` CerError
    it "retry-exhausted text classifies to CerError" $ do
      resolveExitReason (Just "ollama/llama3> The model returned an unusable response (no text or tool calls) after 3 attempts. This is typically a temporary model issue — try sending your message again. Details are in the session's seal.log.") False Nothing
        `shouldBe` CerError
    it "truncation text classifies to CerError" $ do
      resolveExitReason (Just "ollama/llama3> partial text\n\n(stopped: response truncated at the 4096-token output limit after 3 continuation attempts. Send any message to continue.)") False Nothing
        `shouldBe` CerError
    it "abort text (exact (stopped)) classifies to CerInterrupted" $ do
      resolveExitReason (Just "(stopped)") False Nothing `shouldBe` CerInterrupted
    it "a stopped reply's text classifies to CerInterrupted even though its fan-out fired" $ do
      resolveExitReason (Just "partial answer\n\n(stopped)") True Nothing `shouldBe` CerInterrupted
      resolveExitReason (Just "(stopped)") True Nothing `shouldBe` CerInterrupted
    it "non-completion with no summary is CerMaxIterations (preserved residual)" $ do
      resolveExitReason Nothing False Nothing `shouldBe` CerMaxIterations
    it "fanoutDone with no summary is still CerCompleted (fanout is the completion signal)" $ do
      resolveExitReason Nothing True Nothing`shouldBe` CerCompleted
    it "a fanoutDone text that happens to contain an abort marker is STILL CerCompleted (crash reason absent — real answers win)" $ do
      resolveExitReason (Just "I did the work, then typed (stopped) as part of my answer") True Nothing
        `shouldBe` CerCompleted

  describe "the child's durable run record is written before the provider resolves" $ do
    it "still records the run when the provider fails to resolve" $
      withSystemTempDirectory "seal-worker-record" $ \tmp -> do
        anchorRef <- newIORef Nothing
        lineageRef <- newIORef Nothing
        deps0 <- mkWorkerDepsIO tmp anchorRef lineageRef
        let deps = deps0 { dwdResolveProvider = \_def -> pure (Left "no provider key") }
            childSid = mkSystemSessionId "child"
            parentSid = dwdParentSid deps
        hooks <- mkHooks
        _ <- mkDelegateWorker deps sampleAgentDef childSid
               (ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing True) hooks
        mRec <- readAgentRecord (agentSessionDir (dwdPaths deps) parentSid childSid)
        case mRec of
          Nothing -> expectationFailure "no run record was written"
          Just rec -> do
            arState rec `shouldBe` AgentRunning
            arAgent rec `shouldBe` agentDefIdText (adId sampleAgentDef)
            arParentSession rec `shouldBe` parentSid

    it "records the child's own provider and model" $
      withSystemTempDirectory "seal-worker-record" $ \tmp -> do
        anchorRef <- newIORef Nothing
        lineageRef <- newIORef Nothing
        deps0 <- mkWorkerDepsIO tmp anchorRef lineageRef
        ref <- newIORef []
        let deps = deps0
              { dwdResolveProvider = \_def ->
                  pure (Right (SomeProvider (ScriptProvider ref), ModelId "glm-5"
                             , ChildProviderInfo "ollama-cloud" Nothing Nothing))
              }
            childSid = mkSystemSessionId "child"
            parentSid = dwdParentSid deps
        hooks <- mkHooks
        _ <- mkDelegateWorker deps sampleAgentDef childSid
               (ChildTask "a1" "go" Nothing Nothing False Nothing Nothing True) hooks
        mRec <- readAgentRecord (agentSessionDir (dwdPaths deps) parentSid childSid)
        (mRec >>= arModel) `shouldBe` Just "glm-5"

  describe "dwdOnEntry receives the child's session id (WU-5)" $ do
    it "the on-entry hook is called with the child's sid, not the parent's" $ do
      withSystemTempDirectory "seal-worker-onentry" $ \tmp -> do
        hookSidRef <- newIORef (Nothing :: Maybe SessionId)
        anchorRef <- newIORef Nothing
        lineageRef <- newIORef Nothing
        deps0 <- mkWorkerDepsIO tmp anchorRef lineageRef
        let deps = deps0 { dwdOnEntry = writeIORef hookSidRef . Just }
            worker = mkDelegateWorker deps
            task = ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing True
            childSid = mkSystemSessionId "child"
        hooks <- mkHooks
        _ <- worker sampleAgentDef childSid task hooks
        mSeen <- readIORef hookSidRef
        mSeen `shouldBe` Just childSid

  describe "the child's caps (WU-4: nobody to ask)" $ do
    it "ccContextChoice is fail-closed (ChoiceNoPerson) and ccContextNotice writes the child transcript" $
      withSystemTempDirectory "seal-worker-choice" $ \tmp -> do
        capsRef <- newIORef Nothing
        anchorRef <- newIORef Nothing
        lineageRef <- newIORef Nothing
        deps0 <- mkWorkerDepsIO tmp anchorRef lineageRef
        written <- newIORef False
        let deps = deps0
              { dwdChildRegistry = \lineage _def _depth _role _sid caps -> do
                  writeIORef capsRef (Just caps)
                  writeIORef lineageRef (Just lineage)
                  ccContextNotice caps "Request not sent: no person is available."
                  writeIORef written True
                  pure (mkRegistry [])
              }
            childSid = mkSystemSessionId "choicechild"
        hooks <- mkHooks
        _ <- mkDelegateWorker deps sampleAgentDef childSid
               (ChildTask "a1" "go" Nothing Nothing False Nothing Nothing True) hooks
        readIORef written `shouldReturn` True
        mCaps <- readIORef capsRef
        case mCaps of
          Nothing -> expectationFailure "the child caps were not handed to the registry"
          Just caps -> do
            capAnswer <- ccContextChoice caps (AskPrompt "q" [] AkAskHuman)
            capAnswer `shouldBe` ChoiceNoPerson
        entries <- readEntries (agentSessionDir (dwdPaths deps) sampleSession childSid </> "entries.jsonl")
        let notices = [ v | e <- entries
                          , Just (String v) <- [Map.lookup "sessionNotice" (erMeta e)] ]
        notices `shouldBe` ["Request not sent: no person is available."]

  describe "one notice per run end on the real first-turn path (WU-4 DoD 7)" $ do
    it "the production first turn appends exactly one peer notice to the originator" $ do
      withSystemTempDirectory "seal-worker-firstturn" $ \tmp -> do
        logger <- testSealLogger
        appEnv <- mkEnv logger defaultConfig
        deps <- sampleWorkerDeps tmp
        let paths = dwdPaths deps
            originator = mkSystemSessionId "originator-1"
        createDirectoryIfMissing True (sessionDir paths originator)
        now <- getCurrentTime
        saveSessionMeta paths (nestedMeta originator Nothing "test" "llama3" now True)
        backend <- noneBackend
        _ <- runApp appEnv $ opRun (agentDefWriteOp backend originator) localBackend
               (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                       , "provider" .= ("test" :: Text), "model" .= ("test-model" :: Text)])
        rt <- newAgentRuntime
        pauseFlag <- newSpawnPauseFlag
        ranRef <- newIORef (0 :: Int)
        wokeRef <- newIORef (0 :: Int)
        let realWorker = mkDelegateWorker deps { dwdTopLevel = True }
            countingWorker d childSid task hooks = do
              modifyIORef' ranRef (+1)
              realWorker d childSid task hooks
            wiring = AgentStartWiring
              { aswDefBackend = backend
              , aswRuntime = rt
              , aswConfig = pure defaultDelegationConfig
              , aswPauseFlag = pauseFlag
              , aswParentActivity = Nothing
              , aswMintSession = pure (mkSystemSessionId "peer-first-turn")
              , aswParentDepth = 0
              , aswWorker = \_ _ _ _ -> pure (ChildWorkerOutcome Nothing CerError 0 0 Nothing)
              , aswGate = gateOpen
              , aswPaths = paths
              , aswParentSession = originator
              , aswRunRecords = Nothing
              , aswOnIdleCompletion = Just (modifyIORef' wokeRef (+1))
              , aswOnSubagentSpawn = Nothing
              , aswOnSubagentSettle = Nothing
              , aswDefaultAgent = pure Nothing
              }
            handoffDeps = AgentHandoffDeps { ahdWorker = countingWorker, ahdEnsureTab = Nothing }
        _ <- runApp appEnv $ opRun (agentManageOp wiring handoffDeps) localBackend
               (object ["action" .= ("handoff" :: Text), "id" .= ("a1" :: Text)
                       , "goal" .= ("go" :: Text)])
        threadDelay 400000
        readIORef ranRef `shouldReturn` 1
        sidecar <- readFile (sessionDir paths originator </> "agent-completions.jsonl")
        let ls = filter (not . T.null) (T.lines (T.pack sidecar))
        length ls `shouldBe` 1
        T.isInfixOf "[session " (T.pack sidecar) `shouldBe` True
        T.isInfixOf "[subagent " (T.pack sidecar) `shouldBe` False

  describe "writeSpawnRecord writes arNotify from ctNotify (WU-4)" $ do
    let spawnWith :: Bool -> IO (Maybe (Maybe Bool))
        spawnWith notify = withSystemTempDirectory "seal-worker-notify" $ \tmp -> do
          anchorRef <- newIORef Nothing
          deps0 <- sampleWorkerDeps tmp
          let deps = deps0 { dwdTopLevel = True }
              worker = mkDelegateWorker deps
              childSid = mkSystemSessionId "handoff-notify-child"
              task = ChildTask "a1" "go" Nothing Nothing True Nothing Nothing notify
          hooks <- mkHooks
          _ <- worker sampleAgentDef childSid task hooks
                 `catch` \(_e :: SomeException) ->
                   pure (ChildWorkerOutcome Nothing CerError 0 0 (Just childSid))
          _ <- readIORef anchorRef
          rec <- readAgentRecord (sessionDir (dwdPaths deps) childSid)
          pure (fmap arNotify rec)
    it "writes Just True when the task says notify" $
      spawnWith True `shouldReturn` Just (Just True)
    it "writes Just False when the task says no notify" $
      spawnWith False `shouldReturn` Just (Just False)

  describe "dwdRunStarted (a handoff session shows as working)" $ do
    let runWith :: Bool -> (FilePath -> IO DelegationWorkerDeps) -> IO [Either SessionId Bool]
        runWith topLevel mkDeps = withSystemTempDirectory "seal-worker-run" $ \tmp -> do
          seen <- newIORef []
          deps0 <- mkDeps tmp
          let deps = deps0
                { dwdTopLevel = topLevel
                , dwdRunStarted = \sid -> do
                    modifyIORef' seen (Left sid :)
                    pure (\ok -> modifyIORef' seen (Right ok :))
                }
          hooks <- mkHooks
          _ <- mkDelegateWorker deps sampleAgentDef (mkSystemSessionId "child")
                 (ChildTask "a1" "go" Nothing Nothing True Nothing Nothing True) hooks
          reverse <$> readIORef seen
        child = mkSystemSessionId "child"
    it "tells when the run starts and that it completed" $
      runWith True sampleWorkerDeps `shouldReturn` [Left child, Right True]
    it "tells that a crashed run did not complete" $
      runWith True mkCrashingWorkerDepsIO `shouldReturn` [Left child, Right False]
    it "says nothing for a nested child, which its parent stands for" $
      runWith False sampleWorkerDeps `shouldReturn` []

  describe "broadcastSessionEntries — production path (WU-5)" $ do
    it "a handoff child's entries are live-broadcast while it runs (cursor advances)" $ do
      withSystemTempDirectory "seal-wu5-broadcast" $ \tmp -> do
        broker <- newStreamBroker 4
        let paths = samplePaths tmp
            childSid = mkSystemSessionId "handoff-child"
        deps0 <- sampleWorkerDeps tmp
        let deps = deps0
              { dwdTopLevel = True
              , dwdOnEntry = broadcastSessionEntries (Just broker) paths
              }
            worker = mkDelegateWorker deps
            task = ChildTask (agentDefIdText (adId sampleAgentDef)) "continue the work"
                             Nothing Nothing True Nothing Nothing True
        hooks <- mkHooks
        _ <- worker sampleAgentDef childSid task hooks
                  `catch` \(_e :: SomeException) ->
                    pure (ChildWorkerOutcome Nothing CerError 0 0 (Just childSid))
        cursor <- readEntryCursor broker childSid
        cursor `shouldSatisfy` (> 0)

    it "a nested child's entries ARE broadcast, because the reader resolves the child dir" $ do
      withSystemTempDirectory "seal-wu5-nested" $ \tmp -> do
        broker <- newStreamBroker 4
        let paths = samplePaths tmp
            childSid = mkSystemSessionId "nested-child"
        deps0 <- sampleWorkerDeps tmp
        let deps = deps0
              { dwdTopLevel = False
              , dwdOnEntry = broadcastSessionEntries (Just broker) paths
              }
            worker = mkDelegateWorker deps
            task = ChildTask (agentDefIdText (adId sampleAgentDef)) "continue the work"
                             Nothing Nothing False Nothing Nothing True
        hooks <- mkHooks
        _ <- worker sampleAgentDef childSid task hooks
                  `catch` \(_e :: SomeException) ->
                    pure (ChildWorkerOutcome Nothing CerError 0 0 (Just childSid))
        cursor <- readEntryCursor broker childSid
        cursor `shouldSatisfy` (> 0)

  describe "loop limits come from config, not from the worker (#160)" $ do

    it "the child stops at the configured max_turns, not at 90" $
      withSystemTempDirectory "seal-worker-maxturns" $ \tmp -> do
        countRef <- newIORef 0
        scriptRef <- newIORef (repeat (toolUseResponse "t1"))
        deps0 <- mkDepsWithProvider tmp
                 (SomeProvider (CountingProvider (scriptRef, countRef)))
        let deps = deps0 { dwdMaxTurns = 2 }
            worker = mkDelegateWorker deps
            task = ChildTask "a1" "go" Nothing Nothing False Nothing Nothing True
            childSid = mkSystemSessionId "child"
        hooks <- mkHooks
        outcome <- worker sampleAgentDef childSid task hooks
        cwoExitReason outcome `shouldBe` CerMaxIterations
        cwoSummary outcome `shouldSatisfy` maybe False
          ("(stopped: reached the 2-turn limit" `T.isInfixOf`)

    it "the child retries a failed model call only as many times as configured" $
      withSystemTempDirectory "seal-worker-retries" $ \tmp -> do
        countRef <- newIORef 0
        scriptRef <- newIORef (repeat degenerateResponse)
        deps0 <- mkDepsWithProvider tmp
                 (SomeProvider (CountingProvider (scriptRef, countRef)))
        let deps = deps0 { dwdMaxModelRetries = 1, dwdRetryBaseDelayMs = 1 }
            worker = mkDelegateWorker deps
            task = ChildTask "a1" "go" Nothing Nothing False Nothing Nothing True
            childSid = mkSystemSessionId "child"
        hooks <- mkHooks
        _ <- worker sampleAgentDef childSid task hooks
        readIORef countRef `shouldReturn` 2

    it "the child retry delay follows the configured base delay" $
      withSystemTempDirectory "seal-worker-delay" $ \tmp -> do
        countRef <- newIORef 0
        scriptRef <- newIORef [degenerateResponse, CompletionResponse [CbText "ok"] StopEnd (Usage 0 0)]
        deps0 <- mkDepsWithProvider tmp
                 (SomeProvider (CountingProvider (scriptRef, countRef)))
        let deps = deps0 { dwdMaxModelRetries = 3, dwdRetryBaseDelayMs = 40 }
            worker = mkDelegateWorker deps
            task = ChildTask "a1" "go" Nothing Nothing False Nothing Nothing True
            childSid = mkSystemSessionId "child"
        hooks <- mkHooks
        start <- getCurrentTime
        _ <- worker sampleAgentDef childSid task hooks
        end <- getCurrentTime
        readIORef countRef `shouldReturn` 2
        let elapsed = realToFrac (diffUTCTime end start) :: Double
        elapsed `shouldSatisfy` (> 0.030)
        elapsed `shouldSatisfy` (< 0.500)

    it "a child with the default deps still gets the compiled-in budget (no behaviour change when unconfigured)" $
      withSystemTempDirectory "seal-worker-defaults" $ \tmp -> do
        deps <- sampleWorkerDeps tmp
        dwdMaxTurns deps `shouldBe` defaultMaxTurns
        dwdMaxModelRetries deps `shouldBe` defaultMaxModelRetries
        dwdRetryBaseDelayMs deps `shouldBe` defaultModelRetryBaseDelayMs

  describe "mkDelegateWorker exit reason (WU-2 behavioral)" $ do
    it "normal completion reports CerCompleted with the final answer as summary" $ do
      withSystemTempDirectory "seal-worker-exit" $ \tmp -> do
        anchorRef <- newIORef Nothing
        lineageRef <- newIORef Nothing
        deps <- mkWorkerDepsIO tmp anchorRef lineageRef
        let worker = mkDelegateWorker deps
            task = ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing True
            childSid = mkSystemSessionId "child"
        hooks <- mkHooks
        outcome <- worker sampleAgentDef childSid task hooks
        cwoExitReason outcome `shouldBe` CerCompleted
        cwoSummary outcome `shouldBe` Just "ollama/test-model> done"
    it "a synchronously crashing runTurn yields CerError with NO summary (the reason is structural, not textual)" $ do
      withSystemTempDirectory "seal-worker-crash" $ \tmp -> do
        deps <- mkCrashingWorkerDepsIO tmp
        let worker = mkDelegateWorker deps
            task = ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing True
            childSid = mkSystemSessionId "child"
        hooks <- mkHooks
        outcome <- worker sampleAgentDef childSid task hooks
        cwoExitReason outcome `shouldBe` CerError
        cwoSummary outcome `shouldBe` Nothing

  describe "intersectAllowList (def tools ∧ base ops)" $ do
    it "AllowOnly keeps only ops that exist in the base set" $ do
      let base = Set.fromList [agentStart, OpName "FILE_READ"]
      intersectAllowList (AllowOnly (Set.fromList [agentStart, OpName "GHOST_OP"]))
                         (`Set.member` base)
        `shouldBe` AllowOnly (Set.fromList [agentStart])

    it "unknown tool names silently drop (no error)" $ do
      let base = Set.fromList [OpName "FILE_READ"]
      intersectAllowList (AllowOnly (Set.fromList [OpName "GHOST_OP"]))
                         (`Set.member` base)
        `shouldBe` AllowOnly Set.empty

    it "AllowAll stays AllowAll" $
      intersectAllowList AllowAll (`Set.member` Set.empty) `shouldBe` AllowAll

    it "intersection is always a subset of base ops (property)" $
      property $ \allowList ->
        case intersectAllowList allowList (`Set.member` baseSet) of
          AllowOnly xs -> Set.isSubsetOf xs baseSet
          AllowAll     -> True

  describe "childCcPrompt (children cannot prompt — truthful gate denial)" $ do
    it "a gate prompt returns the no-prompt sentinel (the loop maps it to a policy denial)" $
      childCcPrompt (AskPrompt "Allow SHELL_EXEC {}? [y/N] " [] AkGate)
        `shouldReturn` noPromptReply

    it "an ASK_HUMAN prompt returns no reply (today's behavior)" $
      childCcPrompt (AskPrompt "what next?" [] AkAskHuman) `shouldReturn` ""

  describe "mkDelegateWorker workdir anchoring (WU-4)" $ do
    it "calls dwdMkUIOEnv with Just parentWorkdir when ctIsolateWorkdir=False" $ do
      withSystemTempDirectory "seal-worker-anchor" $ \tmp -> do
        anchorRef <- newIORef (Nothing :: Maybe (Maybe FilePath))
        deps <- mkWorkerDepsIO tmp anchorRef =<< newIORef Nothing
        let worker = mkDelegateWorker deps
            task = ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing True
            childSid = mkSystemSessionId "child"
        hooks <- mkHooks
        _ <- worker sampleAgentDef childSid task hooks
          `catch` \(_e :: SomeException) -> pure (ChildWorkerOutcome Nothing CerError 0 0 (Just childSid))
        captured <- readIORef anchorRef
        captured `shouldSatisfy` isJust
        captured `shouldBe` Just (Just "/fake/parent/workdir")

    it "calls dwdMkUIOEnv with Nothing when ctIsolateWorkdir=True" $ do
      withSystemTempDirectory "seal-worker-anchor" $ \tmp -> do
        anchorRef <- newIORef (Nothing :: Maybe (Maybe FilePath))
        deps <- mkWorkerDepsIO tmp anchorRef =<< newIORef Nothing
        let worker = mkDelegateWorker deps
            task = ChildTask "a1" "do the thing" Nothing Nothing True Nothing Nothing True
            childSid = mkSystemSessionId "child"
        hooks <- mkHooks
        _ <- worker sampleAgentDef childSid task hooks
          `catch` \(_e :: SomeException) -> pure (ChildWorkerOutcome Nothing CerError 0 0 (Just childSid))
        captured <- readIORef anchorRef
        captured `shouldSatisfy` isJust
        captured `shouldBe` Just Nothing

  describe "mkDelegateWorker child meta persistence (WU3)" $ do
    it "writes session.json with smParent = parent into the child dir" $ do
      withSystemTempDirectory "seal-worker-meta" $ \tmp -> do
        let paths = samplePaths tmp
        now <- getCurrentTime
        let parentMeta = SessionMeta
              { smId = sampleSession, smProvider = "anthropic"
              , smModel = "claude-opus-4", smChannel = "web"
              , smParent = Nothing
              , smAgent = Nothing, smSystemOverride = Nothing, smAgentName = Nothing
              , smDescription = Nothing
              , smSealFrontMatter = True
              , smRepoUrl = Nothing
              ,smMachine    = Nothing
              , smRepoBranch = Nothing
              , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
              , smCreatedAt = now, smLastActive = now }
        saveSessionMeta paths parentMeta
        anchorRef <- newIORef (Nothing :: Maybe (Maybe FilePath))
        deps <- mkWorkerDepsIO tmp anchorRef =<< newIORef Nothing
        let worker = mkDelegateWorker deps
            task = ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing True
            childSid = mkSystemSessionId "child"
        hooks <- mkHooks
        _ <- worker sampleAgentDef childSid task hooks
          `catch` \(_e :: SomeException) -> pure (ChildWorkerOutcome Nothing CerError 0 0 (Just childSid))
        let childMetaPath = agentSessionDir paths sampleSession childSid </> "session.json"
        exists <- doesFileExist childMetaPath
        exists `shouldBe` True
        mMeta <- decodeFileStrict childMetaPath
        fmap smParent mMeta `shouldBe` Just (Just sampleSession)
        fmap smId mMeta `shouldBe` Just childSid
        fmap smChannel mMeta `shouldBe` Just "agent"
        fmap smProvider mMeta `shouldBe` Just "anthropic"
        fmap smModel mMeta `shouldBe` Just "claude-opus-4"

  describe "nested child placement (nested-session-meta WU-1)" $ do

    it "places a level-2 child under its grandparent's tree, with no phantom" $
      withSystemTempDirectory "seal-worker-nested-placement" $ \tmp -> do
        let paths = samplePaths tmp
        let l0 = sampleSession
        now <- getCurrentTime
        saveSessionMeta paths
          (nestedMeta l0 Nothing "anthropic" "claude-opus-4" now True)
        let l1 = mkSystemSessionId "20260701-120001-l1"
            l1Dir = agentSessionDir paths l0 l1
        createDirectoryIfMissing True l1Dir
        saveChildSessionMeta paths (sessionDir paths l0) l1
          (nestedMeta l1 (Just l0) "anthropic" "claude-opus-4" now True)
        anchorRef <- newIORef (Nothing :: Maybe (Maybe FilePath))
        deps0 <- mkWorkerDepsIO tmp anchorRef =<< newIORef Nothing
        let deps = deps0 { dwdParentSid = l1, dwdParentLineage = [l1, l0] }
            worker = mkDelegateWorker deps
            task = ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing True
            l2 = mkSystemSessionId "20260701-120002-l2"
        hooks <- mkHooks
        _ <- worker sampleAgentDef l2 task hooks
          `catch` \(_e :: SomeException) ->
            pure (ChildWorkerOutcome Nothing CerError 0 0 (Just l2))
        let expectedDir = l1Dir </> "agents" </> T.unpack (sessionIdText l2)
        doesFileExist (expectedDir </> "session.json") `shouldReturn` True
        doesFileExist (expectedDir </> "conversation.jsonl") `shouldReturn` True
        doesDirectoryExist (sessionDir paths l1) `shouldReturn` False

    it "gives a nested child its own seal.log (WU-4, #398)" $
      withSystemTempDirectory "seal-worker-childlog" $ \tmp -> do
        let paths = samplePaths tmp
            l0 = sampleSession
            l1 = mkSystemSessionId "20260701-120001-l1"
            l1Dir = agentSessionDir paths l0 l1
        now <- getCurrentTime
        saveSessionMeta paths (nestedMeta l0 Nothing "anthropic" "claude-opus-4" now True)
        createDirectoryIfMissing True l1Dir
        saveChildSessionMeta paths (sessionDir paths l0) l1
          (nestedMeta l1 (Just l0) "anthropic" "claude-opus-4" now True)
        anchorRef <- newIORef (Nothing :: Maybe (Maybe FilePath))
        deps0 <- mkWorkerDepsIO tmp anchorRef =<< newIORef Nothing
        let deps = deps0 { dwdParentSid = l1, dwdParentLineage = [l1, l0] }
            worker = mkDelegateWorker deps
            task = ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing True
            l2 = mkSystemSessionId "20260701-120002-l2"
        hooks <- mkHooks
        _ <- worker sampleAgentDef l2 task hooks
          `catch` \(_e :: SomeException) ->
            pure (ChildWorkerOutcome Nothing CerError 0 0 (Just l2))
        doesFileExist (l1Dir </> "agents" </> T.unpack (sessionIdText l2) </> "seal.log")
          `shouldReturn` True

    it "readSessionMeta finds a nested child's meta (defect A's real fix, WU-3)" $
      withSystemTempDirectory "seal-meta-nested" $ \tmp -> do
        let paths = samplePaths tmp
            l0 = sampleSession
            l1 = mkSystemSessionId "20260701-120001-l1"
            l1Dir = agentSessionDir paths l0 l1
        now <- getCurrentTime
        saveSessionMeta paths (nestedMeta l0 Nothing "anthropic" "claude-opus-4" now True)
        createDirectoryIfMissing True l1Dir
        saveChildSessionMeta paths (sessionDir paths l0) l1
          (nestedMeta l1 (Just l0) "anthropic" "claude-opus-4" now True)
        mMeta <- readSessionMeta paths l1
        fmap smId mMeta `shouldBe` Just l1
        fmap smProvider mMeta `shouldBe` Just "anthropic"

    it "readSessionMeta returns Nothing for a directory with no session" $
      -- The phantom holds no session.json. A bare directory must not be
      -- mistaken for a session, or a stale phantom would shadow a real one.
      withSystemTempDirectory "seal-meta-phantom" $ \tmp -> do
        let paths = samplePaths tmp
            ghost = mkSystemSessionId "20260701-120003-ghost"
        createDirectoryIfMissing True (sessionDir paths ghost)
        mMeta <- readSessionMeta paths ghost
        mMeta `shouldBe` (Nothing :: Maybe SessionMeta)

    it "does not create a phantom when re-saving a nested session's meta" $
      withSystemTempDirectory "seal-worker-nested-resave" $ \tmp -> do
        let paths = samplePaths tmp
            l0 = sampleSession
            l1 = mkSystemSessionId "20260701-120001-l1"
            l1Dir = agentSessionDir paths l0 l1
        now <- getCurrentTime
        saveSessionMeta paths (nestedMeta l0 Nothing "anthropic" "claude-opus-4" now True)
        createDirectoryIfMissing True l1Dir
        saveChildSessionMeta paths (sessionDir paths l0) l1
          (nestedMeta l1 (Just l0) "anthropic" "claude-opus-4" now True)
        saveSessionMeta paths (nestedMeta l1 (Just l0) "anthropic" "claude-opus-4" now True)
        doesFileExist (l1Dir </> "session.json") `shouldReturn` True
        doesDirectoryExist (sessionDir paths l1) `shouldReturn` False
        doesDirectoryExist (sessionDir paths l1 </> "agents")
          `shouldReturn` False

  describe "mkDelegateWorker lineage threading (WU3)" $ do
    it "passes childSid : dwdParentLineage to the child-registry seam" $ do
      withSystemTempDirectory "seal-worker-lineage" $ \tmp -> do
        lineageRef <- newIORef (Nothing :: Maybe [SessionId])
        anchorRef <- newIORef (Nothing :: Maybe (Maybe FilePath))
        deps <- mkWorkerDepsIO tmp anchorRef lineageRef
        let worker = mkDelegateWorker deps
            task = ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing True
            childSid = mkSystemSessionId "child"
        hooks <- mkHooks
        _ <- worker sampleAgentDef childSid task hooks
          `catch` \(_e :: SomeException) -> pure (ChildWorkerOutcome Nothing CerError 0 0 (Just childSid))
        captured <- readIORef lineageRef
        captured `shouldBe` Just [childSid, sampleSession, grandparentSid]

  describe "handoffMachine (where a handoff session runs)" $ do
    let named t = either (error "bad machine name") id (mkMachineName t)
        parentOn m = Just ((callerMeta Nothing Nothing) { smMachine = m })

    it "runs where the calling session runs" $
      handoffMachine (parentOn (Just (named "builder"))) (Just localMachineName)
        `shouldBe` Just (named "builder")

    it "takes the default as it is now when the caller recorded no machine" $ do
      handoffMachine (parentOn Nothing) (Just (named "builder")) `shouldBe` Just (named "builder")
      handoffMachine Nothing (Just localMachineName) `shouldBe` Just localMachineName

    it "records none only when there is no default either" $
      handoffMachine (parentOn Nothing) Nothing `shouldBe` Nothing

  describe "handoffRepo (the one handoff repo rule)" $ do
    let parent r b = Just (callerMeta r b)
        urlOf = fmap rsUrl
        branchOf = fmap rsBranch

    it "inherits both the repo and the branch when nothing is supplied" $ do
      let r = handoffRepo Nothing Nothing (parent (Just "https://a/b.git") (Just "main"))
      urlOf r `shouldBe` Just "https://a/b.git"
      branchOf r `shouldBe` Just (Just "main")

    it "an explicit repo stands alone (no branch carried from another repo)" $ do
      let r = handoffRepo (Just "https://x/y.git") Nothing
                        (parent (Just "https://a/b.git") (Just "main"))
      urlOf r `shouldBe` Just "https://x/y.git"
      branchOf r `shouldBe` Just Nothing

    it "an explicit branch overrides the inherited one (same repo)" $
      branchOf (handoffRepo Nothing (Just "release/1.2")
                  (parent (Just "https://a/b.git") (Just "main")))
        `shouldBe` Just (Just "release/1.2")

    it "an explicit repo + branch is used as given" $
      handoffRepo (Just "https://x/y.git") (Just "dev") Nothing
        `shouldBe` Just (RepoSpec "https://x/y.git" (Just "dev"))

    it "treats blank values on either side as absent" $
      handoffRepo (Just "  ") (Just " ")
        (parent (Just "https://a/b.git") (Just "main"))
        `shouldBe` Just (RepoSpec "https://a/b.git" (Just "main"))

    it "is Nothing when the caller has no repo" $ do
      handoffRepo Nothing Nothing Nothing `shouldBe` Nothing
      handoffRepo Nothing Nothing (parent Nothing (Just "main")) `shouldBe` Nothing

    it "drops an inherited branch that no longer validates" $
      handoffRepo Nothing Nothing (parent (Just "https://a/b.git") (Just "bad branch"))
        `shouldBe` Just (RepoSpec "https://a/b.git" Nothing)

    it "trims the values it carries" $
      handoffRepo (Just "  https://x/y.git  ") (Just "  dev  ") Nothing
        `shouldBe` Just (RepoSpec "https://x/y.git" (Just "dev"))

    it "is idempotent (feeding the result back as explicit changes nothing)" $ do
      let meta = parent (Just "https://a/b.git") (Just "main")
          r = handoffRepo Nothing Nothing meta
      handoffRepo (urlOf r) (join (branchOf r)) meta `shouldBe` r

  describe "readSessionMeta (the single session.json reader)" $ do
    it "round-trips a session meta" $ withSystemTempDirectory "seal-meta-read" $ \tmp -> do
      let paths = samplePaths tmp
      saveSessionMeta paths (sampleMetaWithRepo (Just "https://a/b.git"))
      mMeta <- readSessionMeta paths sampleSession
      fmap smRepoUrl mMeta `shouldBe` Just (Just "https://a/b.git")
      fmap smId mMeta `shouldBe` Just sampleSession

    it "returns Nothing when session.json is missing" $
      withSystemTempDirectory "seal-meta-missing" $ \tmp -> do
        mMeta <- readSessionMeta (samplePaths tmp) (mkSystemSessionId "nope")
        mMeta `shouldBe` (Nothing :: Maybe SessionMeta)

    it "returns Nothing when session.json is undecodable (no throw)" $
      withSystemTempDirectory "seal-meta-bad" $ \tmp -> do
        let paths = samplePaths tmp
        createDirectoryIfMissing True (sessionDir paths sampleSession)
        writeFile (sessionMetaPath paths sampleSession) "not json"
        mMeta <- readSessionMeta paths sampleSession
        mMeta `shouldBe` (Nothing :: Maybe SessionMeta)

  describe "writeHandoffMeta (handoff session meta)" $ do
    it "inherits the caller's repo, binds the def, and has no parent" $
      withSystemTempDirectory "seal-handoff-meta" $ \tmp -> do
        let paths = samplePaths tmp
            childSid = mkSystemSessionId "handoff"
        saveSessionMeta paths (callerMeta (Just "https://a/b.git") (Just "main"))
        runHandoffWorker tmp childSid Nothing
        mMeta <- readSessionMeta paths childSid
        fmap smRepoUrl mMeta `shouldBe` Just (Just "https://a/b.git")
        fmap smRepoBranch mMeta `shouldBe` Just (Just "main")
        fmap smParent mMeta `shouldBe` Just Nothing
        fmap smAgent mMeta `shouldBe` Just (Just (adId sampleAgentDef))
        fmap smAgentName mMeta `shouldBe` Just (Just "test-agent")

    it "an explicit repo takes over, with its own branch" $
      withSystemTempDirectory "seal-handoff-meta-explicit" $ \tmp -> do
        let paths = samplePaths tmp
            childSid = mkSystemSessionId "handoff"
        saveSessionMeta paths (callerMeta (Just "https://a/b.git") (Just "main"))
        runHandoffWorker tmp childSid (Just (RepoSpec "https://explicit/x.git" (Just "dev")))
        mMeta <- readSessionMeta paths childSid
        fmap smRepoUrl mMeta `shouldBe` Just (Just "https://explicit/x.git")
        fmap smRepoBranch mMeta `shouldBe` Just (Just "dev")

    it "a blank def name leaves smAgentName Nothing" $
      withSystemTempDirectory "seal-handoff-meta-noname" $ \tmp -> do
        let paths = samplePaths tmp
            childSid = mkSystemSessionId "handoff"
        runHandoffWorkerWith (sampleAgentDef { adName = "   " }) tmp childSid Nothing Nothing
        mMeta <- readSessionMeta paths childSid
        fmap smAgentName mMeta `shouldBe` Just Nothing

  describe "the handoff session's title (#160)" $ do

    it "names the session from the task's description" $
      withSystemTempDirectory "seal-handoff-title" $ \tmp -> do
        let paths = samplePaths tmp
            childSid = mkSystemSessionId "handoff"
        saveSessionMeta paths (callerMeta (Just "https://a/b.git") (Just "main"))
        runHandoffWorkerWith sampleAgentDef tmp childSid Nothing (Just "Setup repo step")
        mMeta <- readSessionMeta paths childSid
        fmap smDescription mMeta `shouldBe` Just (Just "Setup repo step")

    it "leaves the session named after its agent when no description was given" $
      withSystemTempDirectory "seal-handoff-notitle" $ \tmp -> do
        let paths = samplePaths tmp
            childSid = mkSystemSessionId "handoff"
        saveSessionMeta paths (callerMeta (Just "https://a/b.git") (Just "main"))
        runHandoffWorkerWith sampleAgentDef tmp childSid Nothing Nothing
        mMeta <- readSessionMeta paths childSid
        fmap smDescription mMeta `shouldBe` Just Nothing
        fmap smAgentName mMeta `shouldBe` Just (Just "test-agent")

  describe "handoffRepoRegistry" $ do
    it "always contains SETUP_REPO (a def allow-list cannot drop it)" $
      case lookupOp (handoffRepoRegistry stubCloneDeps Full []) (OpName "SETUP_REPO") of
        Just _  -> pure ()
        Nothing -> expectationFailure "SETUP_REPO missing from the handoff repo registry"

  describe "dispatchHandoffRepo (audited SETUP_REPO for the new session)" $ do
    it "dispatches the url and records invocation + result in the transcript" $
      withSystemTempDirectory "seal-handoff-clone" $ \tmp -> do
        let paths = samplePaths tmp
            sid = mkSystemSessionId "handoff"
        createDirectoryIfMissing True (sessionDir paths sid)
        seen <- newIORef []
        runDispatch paths sid seen (OpResult [TrpText "fake cloned"] False (object []))
        readIORef seen `shouldReturn` [("https://a/b.git", Just "main")]
        entries <- readEntries (sessionEntriesPath paths sid)
        let setupEntries = filter isSetupRepoEntry entries
        length setupEntries `shouldBe` 2
        length (filter (Map.member "result" . erMeta) setupEntries) `shouldBe` 1

    it "records an error result and returns normally (no throw)" $
      withSystemTempDirectory "seal-handoff-clone-fail" $ \tmp -> do
        let paths = samplePaths tmp
            sid = mkSystemSessionId "handoff"
        createDirectoryIfMissing True (sessionDir paths sid)
        seen <- newIORef []
        runDispatch paths sid seen (OpResult [TrpText "clone exploded"] True (object []))
        entries <- readEntries (sessionEntriesPath paths sid)
        let setupEntries = filter isSetupRepoEntry entries
        length (filter (Map.member "result" . erMeta) setupEntries) `shouldBe` 1

    it "returns normally when the registry has no SETUP_REPO" $
      withSystemTempDirectory "seal-handoff-clone-missing" $ \tmp -> do
        let paths = samplePaths tmp
            sid = mkSystemSessionId "handoff"
        createDirectoryIfMissing True (sessionDir paths sid)
        logger <- testSealLogger
        appEnv <- mkEnv logger defaultConfig
        abortFlag <- newAbortFlag
        withIndexedTranscript (sessionDir paths sid) $ \h ->
          runApp appEnv (dispatchHandoffRepo h (mkRegistry [])
                          (mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps)
                          defaultToolTimeoutConfig abortFlag
                          (RepoSpec "https://a/b.git" Nothing) Nothing)
        entries <- readEntries (sessionEntriesPath paths sid)
        entries `shouldBe` []

  describe "mkDelegateWorker handoff repo checkout ordering" $ do
    it "the SETUP_REPO invocation precedes the first request entry" $
      withSystemTempDirectory "seal-handoff-order" $ \tmp -> do
        let paths = samplePaths tmp
            childSid = mkSystemSessionId "handoff"
        saveSessionMeta paths (callerMeta (Just "https://a/b.git") (Just "main"))
        runHandoffWorker tmp childSid Nothing
        entries <- readEntries (sessionEntriesPath paths childSid)
        let idxSetup = findIndex isSetupRepoEntry entries
            idxFirstReq = findIndex ((== EKRequest) . erKind) entries
        idxSetup `shouldSatisfy` isJust
        idxFirstReq `shouldSatisfy` isJust
        (idxSetup, idxFirstReq) `shouldSatisfy` uncurry (<)

  where
    roleText :: Text -> Text
    roleText t = case T.strip t of
      "" -> "leaf"
      r  -> r

baseSet :: Set.Set OpName
baseSet = Set.fromList
  [ agentStart, OpName "FILE_READ", OpName "FILE_WRITE", OpName "MEMORY_READ" ]

mkCrashingWorkerDepsIO :: FilePath -> IO DelegationWorkerDeps
mkCrashingWorkerDepsIO tmp = do
  anchorRef <- newIORef Nothing
  lineageRef <- newIORef Nothing
  deps <- mkWorkerDepsIO tmp anchorRef lineageRef
  pure deps
    { dwdOnEntry = \_ -> throwIO (userError "crash: on-entry hook blew up")
    }

sampleSession :: SessionId
sampleSession = mkSystemSessionId "parent"

grandparentSid :: SessionId
grandparentSid = mkSystemSessionId "grandparent"

sampleAgentDef :: AgentDef
sampleAgentDef = AgentDef
  { adId = AgentDefId "a1"
  , adName = "test-agent"
  , adProvider = "ollama"
  , adModel = ModelId "test-model"
  , adSystem = Nothing
  , adTools = AllowAll
  , adGroup = Nothing
  , adRole = Nothing
  , adDescription = Nothing
, adAllowSpawn = Nothing
  , adCreatedAt = read "1970-01-01 00:00:00 UTC"
  , adUpdatedAt = read "1970-01-01 00:00:00 UTC"
  , adSession = sampleSession
  }

nestedMeta :: SessionId -> Maybe SessionId -> Text -> Text -> UTCTime -> Bool
           -> SessionMeta
nestedMeta sid mParent prov mdl now frontMatter = SessionMeta
  { smId = sid, smProvider = prov, smModel = mdl, smChannel = "agent"
  , smParent = mParent
  , smAgent = Nothing, smSystemOverride = Nothing, smAgentName = Nothing
  , smDescription = Nothing
  , smSealFrontMatter = frontMatter
  , smRepoUrl = Nothing, smMachine = Nothing, smRepoBranch = Nothing
  , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
  , smCreatedAt = now, smLastActive = now }

mkWorkerDepsIO
  :: FilePath -> IORef (Maybe (Maybe FilePath)) -> IORef (Maybe [SessionId])
  -> IO DelegationWorkerDeps
mkWorkerDepsIO tmp anchorRef lineageRef = do
  logger <- testSealLogger
  appEnv <- mkEnv logger defaultConfig
  approvals <- newApprovalCache
  repeatReg <- newSessionRepeatRegistry
  let paths' = samplePaths tmp
  parentExists <- doesFileExist (sessionDir paths' sampleSession </> "session.json")
  now <- getCurrentTime
  if parentExists
    then pure ()
    else saveSessionMeta paths'
           (nestedMeta sampleSession Nothing "test" "llama3" now True)
  pure DelegationWorkerDeps
    { dwdPaths = paths'
    , dwdParentSid = sampleSession
    , dwdParentLineage = [sampleSession, grandparentSid]
    , dwdAppEnv = appEnv
    , dwdMkUIOEnv = \anchor _childSid -> do
        writeIORef anchorRef (Just anchor)
        pure (mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps)
    , dwdParentWorkdir = Just "/fake/parent/workdir"
    , dwdAutonomy = Full
    , dwdApprovals = approvals
    , dwdOnDemand = False
    , dwdVccCompaction = Nothing
    , dwdParentDepth = 0
    , dwdResolveProvider = \_def -> do
        ref <- newIORef []
        pure (Right (SomeProvider (ScriptProvider ref), ModelId "test-model", ChildProviderInfo "test" Nothing Nothing))
    , dwdResolveProviderOverride = Nothing
    , dwdUnionDefBackend = error "dwdUnionDefBackend: unused (no nested AGENT_START in this test)"
    , dwdChildRegistry = \lineage _def _depth _role _sid (_caps :: ChannelCaps) -> do
        writeIORef lineageRef (Just lineage)
        pure (mkRegistry [])
    , dwdChildSystemPrompt = \_ _ -> pure Nothing
    , dwdOnEntry = \_ -> pure ()
    , dwdChannel = "test"
    , dwdAbortFlag = const newAbortFlag
    , dwdRepeatTrack = lookupOrCreateRepeatTrack repeatReg
    , dwdToolTimeout = defaultToolTimeoutConfig
    , dwdStreamTimeout = defaultStreamTimeoutConfig
    , dwdOutputTransform = defaultTransform
    , dwdMaxTurns = defaultMaxTurns
    , dwdMaxModelRetries = defaultMaxModelRetries
    , dwdRetryBaseDelayMs = defaultModelRetryBaseDelayMs
    , dwdTopLevel = False
    , dwdRunStarted = \_ -> pure (const (pure ()))
    }

mkDepsWithProvider :: FilePath -> SomeProvider -> IO DelegationWorkerDeps
mkDepsWithProvider tmp prov = do
  deps <- sampleWorkerDeps tmp
  pure deps
    { dwdResolveProvider = \_def ->
        pure (Right (prov, ModelId "test-model", ChildProviderInfo "test" Nothing Nothing))
    }

sampleWorkerDeps :: FilePath -> IO DelegationWorkerDeps
sampleWorkerDeps tmp = do
  anchorRef <- newIORef Nothing
  lineageRef <- newIORef Nothing
  mkWorkerDepsIO tmp anchorRef lineageRef

samplePaths :: FilePath -> SealPaths
samplePaths tmp = SealPaths
  { spHome = tmp
  , spConfig = tmp </> "config"
  , spState = tmp </> "state"
  , spKeys = tmp </> "keys"
  , spCache = tmp </> "cache"
  }

mkHooks :: IO ChildRunHooks
mkHooks = do
  traceRef <- newIORef []
  readRef <- newIORef []
  writtenRef <- newIORef []
  interruptedRef <- newIORef False
  providerRef <- newIORef Nothing
  pure (ChildRunHooks traceRef readRef writtenRef interruptedRef providerRef)

sampleMetaWithRepo :: Maybe Text -> SessionMeta
sampleMetaWithRepo mRepo = SessionMeta
  { smId = sampleSession
  , smProvider = "anthropic"
  , smModel = "claude-opus-4"
  , smChannel = "cli"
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

callerMeta :: Maybe Text -> Maybe Text -> SessionMeta
callerMeta mRepo mBranch = (sampleMetaWithRepo mRepo) { smRepoBranch = mBranch }

fakeSetupRepoOp :: IORef [(Text, Maybe Text)] -> OpResult -> Opcode
fakeSetupRepoOp seen result = UntrustedOpcode
  { uoName = OpName "SETUP_REPO"
  , uoDesc = "test fake SETUP_REPO"
  , uoInSchema = object []
  , uoOutSchema = object []
  , uoAuthorize = const (Right ())
  , uoRun = \v -> do
      uioLiftIO $ case parseMaybe (withObject "in" (\o -> (,) <$> o .: "url" <*> o .:? "branch")) v of
        Just arg -> modifyIORef' seen (<> [arg])
        Nothing  -> pure ()
      pure result
  }

isSetupRepoEntry :: EntryRecord -> Bool
isSetupRepoEntry e = case Map.lookup "op" (erMeta e) of
  Nothing -> False
  Just v  -> (parseMaybe (withObject "op" (.: "name")) v :: Maybe Text) == Just "SETUP_REPO"

runDispatch :: SealPaths -> SessionId -> IORef [(Text, Maybe Text)] -> OpResult -> IO ()
runDispatch paths sid seen result = do
  logger <- testSealLogger
  appEnv <- mkEnv logger defaultConfig
  abortFlag <- newAbortFlag
  withIndexedTranscript (sessionDir paths sid) $ \h ->
    runApp appEnv (dispatchHandoffRepo h
                    (mkRegistry [fakeSetupRepoOp seen result])
                    (mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps)
                    defaultToolTimeoutConfig abortFlag
                    (RepoSpec "https://a/b.git" (Just "main")) (Just "web"))

runHandoffWorker :: FilePath -> SessionId -> Maybe RepoSpec -> IO ()
runHandoffWorker tmp childSid mRepo =
  runHandoffWorkerWith sampleAgentDef tmp childSid mRepo Nothing

runHandoffWorkerWith :: AgentDef -> FilePath -> SessionId -> Maybe RepoSpec -> Maybe Text -> IO ()
runHandoffWorkerWith agentDef tmp childSid mRepo mTitle = do
  anchorRef <- newIORef (Nothing :: Maybe (Maybe FilePath))
  deps0 <- mkWorkerDepsIO tmp anchorRef =<< newIORef Nothing
  let deps = deps0 { dwdTopLevel = True }
      worker = mkDelegateWorker deps
      task = ChildTask (agentDefIdText (adId agentDef)) "continue the work"
                       Nothing Nothing True mRepo mTitle True
  hooks <- mkHooks
  _ <- worker agentDef childSid task hooks
         `catch` \(_e :: SomeException) ->
           pure (ChildWorkerOutcome Nothing CerError 0 0 (Just childSid))
  pure ()
