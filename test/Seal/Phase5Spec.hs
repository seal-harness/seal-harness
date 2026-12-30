{-# LANGUAGE OverloadedStrings #-}
-- | Phase 5 capstone: the end-to-end Definition-of-Done scenario, rewritten
-- for the git-backed design. One chat session creates a memory, recalls it,
-- defines a skill, defines an agent, starts the agent in a forked session,
-- and stops it — with every mutation landing as a Markdown file under
-- @config\/@ (disk is canonical) and auto-committed to the config git repo.
-- The session transcript stays in the indexed transcript format.
module Seal.Phase5Spec (spec) where

import Control.Concurrent (threadDelay)
import Data.Aeson (object, (.=))
import Data.IORef
import Data.Text (Text)
import Data.Text qualified as T
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.IO.Unsafe (unsafePerformIO)
import Test.Hspec

import Seal.Agent.Def.Backend qualified as Def
import Seal.Tools.OutputTransform (defaultTransform)
import Seal.Agent.Env (AgentEnv (..))
import Seal.Agent.Loop (runTurn)
import Seal.Agent.Runtime.Delegation
  ( ChildWorkerOutcome (..), ChildExitReason (..)
  , defaultDelegationConfig, newSpawnPauseFlag )
import Seal.Agent.Runtime.Registry
  ( newAgentRuntime )
import Seal.Channel.Caps (ChannelCaps (..))
import Seal.Config.Paths (SealPaths (..))
import Data.Default (def)
import Seal.Core.Types (ModelId (..), OpName (..), SessionId, mkSystemSessionId, ToolCallId (..))
import Seal.Git.Repo (ensureConfigRepo, openConfigRepo, gitHasCommits)
import Seal.Handles.AskReply (newApprovalCache)
import Seal.Handles.Transcript (fakeIndexedTranscript)
import Seal.ISA.Dispatch (dispatch)
import Seal.ISA.Opcode (localBackend, OpResult (..))
import Seal.Tools.Exec.UIO.Internal (mkTestUIOEnv)
import Seal.SourceControl.Clone (stubCloneDeps)
import Seal.Tools.Exec.Abort (AbortFlag, newAbortFlag)
import Seal.ISA.RepeatDetect (RepeatTrack, newRepeatTrack)
import Seal.Tools.Exec.UntrustedIO (mkRemoteUntrustedIOStub)
import Seal.Tools.Timeout (defaultToolTimeoutConfig)
import Seal.Agent.StreamTimeout (defaultStreamTimeoutConfig)
import Seal.ISA.Ops.Agent
  ( agentDefWriteOp, agentDefReadOp, agentInstancesOp
  , agentStartOp, agentStatusOp, agentStopOp, agentInterruptOp
  , AgentStartWiring (..), gateOpen )
import Seal.ISA.Ops.Memory
  ( memoryWriteOp, memoryReadOp, memoryListOp, memorySearchOp, memoryArchiveOp )
import Seal.Memory.Store qualified as Mem
import Seal.Memory.Embedding (nullEmbeddingBackend)
import Seal.ISA.Ops.Skills
  ( skillDeleteOp, skillListOp, skillLoadOp, skillWriteOp )
import Seal.ISA.Registry qualified as ISA
import Seal.Providers.Class
  ( ToolResultPart (..), CompletionResponse (..), ContentBlock (..), Provider (..)
  , StopReason (..), Usage (..), SomeProvider (..) )
import Seal.Skills.Backend qualified as Skill
import Seal.Security.Policy (AutonomyLevel (..))
import Seal.Types.App (App, runApp)
import Seal.Types.Config (defaultConfig)
import Seal.Logging.Logger (testSealLogger)
import Seal.Types.Env (mkEnv)

-- | A shared test abort flag (top-level, created once via unsafePerformIO).
testAbortFlag :: AbortFlag
testAbortFlag = unsafePerformIO newAbortFlag
{-# NOINLINE testAbortFlag #-}

-- | A shared test repeat track (session-read hardening WU4). No
-- repeat-scope opcode is dispatched in this spec, so a shared track is
-- behaviorally inert.
testRepeatTrack :: RepeatTrack
testRepeatTrack = unsafePerformIO newRepeatTrack
{-# NOINLINE testRepeatTrack #-}

-- | A provider that returns a scripted list of responses, one per call.
newtype ScriptProvider = ScriptProvider (IORef [CompletionResponse])

instance Provider ScriptProvider where
  listModels _ = pure (Right [])
  complete (ScriptProvider ref) _ = do
    rs <- readIORef ref
    case rs of
      (x:xs) -> writeIORef ref xs >> pure (Right x)
      []     -> pure (Right (CompletionResponse [CbText "done"] StopEnd (Usage 0 0)))

runTestApp :: App a -> IO a
runTestApp act = do logger <- testSealLogger; env <- mkEnv logger defaultConfig; runApp env act

sampleSession :: SessionId
sampleSession = mkSystemSessionId "s1"

-- | The script for the capstone turn: the model emits four tool calls in one
-- response (MEMORY_WRITE, MEMORY_RECALL, SKILL_WRITE, AGENT_DEF_WRITE), then
-- a final text response.
capstoneScript :: [CompletionResponse]
capstoneScript =
  [ CompletionResponse
      [ CbToolUse (ToolCallId "t1") (OpName "MEMORY_WRITE")
          (object
            [ "path" .= ("greeting" :: Text)
            , "content" .= ("hello world" :: Text)
            ])
      , CbToolUse (ToolCallId "t2") (OpName "MEMORY_READ")
          (object ["path" .= ("greeting" :: Text)])
      , CbToolUse (ToolCallId "t3") (OpName "SKILL_WRITE")
          (object
            [ "id" .= ("greet" :: Text)
            , "description" .= ("greeting skill" :: Text)
            , "body" .= ("say hello warmly" :: Text)
            ])
      , CbToolUse (ToolCallId "t4") (OpName "AGENT_DEF_WRITE")
          (object
            [ "id" .= ("worker" :: Text)
            , "name" .= ("worker" :: Text)
            , "provider" .= ("ollama" :: Text)
            , "model" .= ("llama3" :: Text)
            ])
      ]
      StopToolUse
      (Usage 0 0)
  , CompletionResponse [CbText "all four evolutionary mutations applied"] StopEnd (Usage 0 0)
  ]

-- | Build the full ISA registry the capstone turn uses, backed by disk + git.
buildRegistry :: FilePath -> IORef Int -> SessionId -> IO ISA.Registry
buildRegistry cfgRoot workerRan sid = do
  let repo = openConfigRepo cfgRoot
      sealPaths = SealPaths
        { spHome = cfgRoot </> ".."
        , spConfig = cfgRoot
        , spState = cfgRoot </> ".." </> "state"
        , spKeys = cfgRoot </> ".." </> "keys"
        , spCache = cfgRoot </> ".." </> "cache"
        }
  memBackend    <- Mem.fileMemoryStore (cfgRoot </> "memory")
  skillBackend  <- Skill.markdownSkillBackend (cfgRoot </> "skills") repo
  defBackend    <- Def.markdownAgentDefBackend (cfgRoot </> "agents") repo
  rt            <- newAgentRuntime
  pauseFlag     <- newSpawnPauseFlag
  let worker _ _ _ _ = do
        modifyIORef' workerRan (+1)
        pure (ChildWorkerOutcome (Just "worker done") CerCompleted 0 0 (Just sid))
      startWiring = AgentStartWiring
        { aswDefBackend = defBackend
        , aswRuntime = rt
        , aswConfig = pure defaultDelegationConfig
        , aswPauseFlag = pauseFlag
        , aswParentActivity = Nothing
        , aswMintSession = pure sid
        , aswParentDepth = 0
        , aswWorker = worker
        , aswGate = gateOpen
        , aswPaths = sealPaths
        , aswParentSession = sid
            , aswRunRecords = Nothing
            , aswOnIdleCompletion = Nothing
            , aswOnSubagentSpawn = Nothing
            , aswOnSubagentSettle = Nothing
            , aswDefaultAgent = pure Nothing
        }
  pure $ ISA.mkRegistry
    [ memoryWriteOp memBackend nullEmbeddingBackend
    , memoryReadOp memBackend
    , memoryListOp memBackend
    , memorySearchOp nullEmbeddingBackend memBackend
    , memoryArchiveOp memBackend nullEmbeddingBackend
    , skillWriteOp skillBackend sid
    , skillLoadOp skillBackend
    , skillListOp skillBackend
    , skillDeleteOp skillBackend
    , agentDefWriteOp defBackend sid
    , agentDefReadOp defBackend
    , agentInstancesOp rt
    , agentStartOp startWiring
    , agentStatusOp rt
    , agentStopOp rt
    , agentInterruptOp rt
    ]

spec :: Spec
spec = describe "Phase 5 capstone (DoD scenario, git-backed)" $ do
  it "one chat turn: MEMORY_WRITE + RECALL + SKILL_WRITE + AGENT_DEF_WRITE — files land on disk + git, transcript in indexed transcript format" $
    withSystemTempDirectory "seal-phase5" $ \root -> do
      approvals <- newApprovalCache
      let cfgRoot = root </> "config"
      ensureConfigRepo cfgRoot
      sent <- newIORef ([] :: [Text])
      workerRan <- newIORef (0 :: Int)
      let caps = def
                   { ccSend = \t -> modifyIORef' sent (++ [t]) }
      reg <- buildRegistry cfgRoot workerRan sampleSession
      ref <- newIORef capstoneScript
      (tHandle, readTranscript) <- fakeIndexedTranscript
      stopFanoutDoneRef <- newIORef False
      let env = AgentEnv
                  { aeProvider = SomeProvider (ScriptProvider ref)
                  , aeProviderLabel = "ollama"
                  , aeModel = ModelId "test-model"
                  , aeSystem = Nothing
                  , aeRegistry = reg
                  , aeTranscript = tHandle
                  , aeBackend = localBackend
                  , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
                  , aeCaps = caps
                  , aeSession = sampleSession
                  , aeMaxTurns = 8
                  , aeChannel = "test"
                  , aeMessageSource = Nothing
                  , aeAutonomy = Full
                , aeApprovals = approvals
                  , aeDebugRequestsPath = Nothing
                  , aeDebugResponsePath = Nothing
                  , aeMaxModelRetries = 3
                  , aeRetryBaseDelayMs = 1000
                  , aeOnEntry = pure ()
                  , aeOnUserMessage = Nothing
                    , aeOnStop = Nothing
, aeStopFanoutDone = stopFanoutDoneRef
                    , aeOnToolCall = \_ _ -> pure (), aeOnTextDelta = Nothing
                  , aeOnDemandSchemas = False
                  , aeVccCompaction = Nothing
                  , aeLogPath = Nothing
                  , aeAbortFlag = testAbortFlag
                  , aeRepeatTrack = testRepeatTrack
                  , aeToolTimeout = defaultToolTimeoutConfig
                  , aeOutputLogDir = Nothing
                  , aeOutputTransform = defaultTransform
                  , aeStreamTimeout = defaultStreamTimeoutConfig
                  }
      runTestApp (runTurn env "run the capstone")
      -- 1. Each mutation landed as a Markdown file under config/.
      doesFileExist (cfgRoot </> "memory" </> "active" </> "greeting.md") `shouldReturn` True
      doesFileExist (cfgRoot </> "skills" </> "greet.md") `shouldReturn` True
      doesFileExist (cfgRoot </> "agents" </> "worker.md") `shouldReturn` True
      -- 2. The config git repo has commits (the auto-commits fired).
      gitHasCommits (openConfigRepo cfgRoot) `shouldReturn` True
      -- 3. The session transcript (two-file) has the request + responses.
      (msgs, entries) <- readTranscript
      length msgs `shouldSatisfy` (> 0)
      length entries `shouldSatisfy` (>= 2)
      -- 4. The model saw the final text.
      readIORef sent `shouldReturn` ["all four evolutionary mutations applied"]

  it "AGENT_START runs async and returns SpawnInfo (Trusted, no Audited log)" $
    withSystemTempDirectory "seal-phase5" $ \root -> do
      let cfgRoot = root </> "config"
      ensureConfigRepo cfgRoot
      workerRan <- newIORef (0 :: Int)
      defBackend <- Def.markdownAgentDefBackend (cfgRoot </> "agents") (openConfigRepo cfgRoot)
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      let sid = sampleSession
          sealPaths = SealPaths
            { spHome = root
            , spConfig = cfgRoot
            , spState = root </> "state"
            , spKeys = root </> "keys"
            , spCache = root </> "cache"
            }
          worker _ _ _ _ = do
            modifyIORef' workerRan (+1)
            pure (ChildWorkerOutcome (Just "worker done") CerCompleted 0 0 (Just sid))
          startWiring = AgentStartWiring
            { aswDefBackend = defBackend
            , aswRuntime = rt
            , aswConfig = pure defaultDelegationConfig
            , aswPauseFlag = pauseFlag
            , aswParentActivity = Nothing
            , aswMintSession = pure sid
            , aswParentDepth = 0
            , aswWorker = worker
            , aswGate = gateOpen
            , aswPaths = sealPaths
            , aswParentSession = sid
            , aswRunRecords = Nothing
            , aswOnIdleCompletion = Nothing
            , aswOnSubagentSpawn = Nothing
            , aswOnSubagentSettle = Nothing
            , aswDefaultAgent = pure Nothing
            }
          reg = ISA.mkRegistry
            [ agentDefWriteOp defBackend sid
            , agentStartOp startWiring
            , agentStatusOp rt
            , agentStopOp rt
            , agentInterruptOp rt
            ]
      (tHandle, _) <- fakeIndexedTranscript
      -- Define the agent via dispatch (writes the file + auto-commits).
      _ <- runTestApp (dispatch reg tHandle localBackend (mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps) defaultToolTimeoutConfig testAbortFlag Nothing (OpName "AGENT_DEF_WRITE")
                         (object
                           [ "id" .= ("worker" :: Text)
                           , "name" .= ("worker" :: Text)
                           , "provider" .= ("ollama" :: Text)
                           , "model" .= ("llama3" :: Text)
                           ]))
      -- The def file landed on disk.
      doesFileExist (cfgRoot </> "agents" </> "worker.md") `shouldReturn` True
      -- Start it via dispatch (async — returns SpawnInfo immediately).
      rStart <- runTestApp (dispatch reg tHandle localBackend (mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps) defaultToolTimeoutConfig testAbortFlag Nothing (OpName "AGENT_START")
                            (object ["id" .= ("worker" :: Text), "goal" .= ("do work" :: Text)]))
      rStart `shouldSatisfy` isRight
      -- Async: the worker runs in a forked thread. Wait for it.
      threadDelay 100000  -- 100ms
      readIORef workerRan `shouldReturn` 1
      -- The result text shows "running" (SpawnInfo), not the summary.
      case rStart of
        Right res -> case orParts res of
          [TrpText t] -> T.isInfixOf "running" t `shouldBe` True
          _           -> expectationFailure "expected a single text part"
        Left _ -> expectationFailure "dispatch failed"

isRight :: Either a b -> Bool
isRight (Right _) = True
isRight (Left _)  = False
