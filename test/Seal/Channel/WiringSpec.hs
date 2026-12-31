{-# LANGUAGE OverloadedStrings #-}
module Seal.Channel.WiringSpec (spec) where

import Data.IORef
import System.IO.Unsafe (unsafePerformIO)
import Test.Hspec

import Seal.Tools.OutputTransform (defaultTransform)
import Seal.Agent.Env
import Seal.Tools.Exec.UIO.Internal (mkTestUIOEnv)
import Seal.SourceControl.Clone (stubCloneDeps)
import Seal.Tools.Exec.Abort (AbortFlag, newAbortFlag)
import Seal.ISA.RepeatDetect (RepeatTrack, newRepeatTrack)
import Seal.Tools.Exec.UntrustedIO (mkRemoteUntrustedIOStub)
import Seal.Tools.Timeout (defaultToolTimeoutConfig)
import Seal.Agent.StreamTimeout (defaultStreamTimeoutConfig)
import Seal.Channel.Cli
import Seal.Core.Types
import Seal.Handles.AskReply (newApprovalCache)
import Seal.Handles.Transcript
import Seal.ISA.Opcode
import qualified Seal.ISA.Registry as ISA
import Seal.Providers.Class
import Seal.Security.Policy (AutonomyLevel (..))
import Seal.TestHelpers.FakeCaps
import Seal.Logging.Logger (testSealLogger)
import Seal.Types.Config
import Seal.Types.Env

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

-- | A scripted provider: pops responses from the list in order;
-- returns a "done" sentinel when exhausted.
newtype ScriptProvider = ScriptProvider (IORef [CompletionResponse])

instance Provider ScriptProvider where
  listModels _ = pure (Right [])
  complete (ScriptProvider ref) _ = do
    rs <- readIORef ref
    case rs of
      (x:xs) -> writeIORef ref xs >> pure (Right x)
      []     -> pure (Right (CompletionResponse [CbText "done"] StopEnd (Usage 0 0)))

spec :: Spec
spec = describe "Seal.Channel.Cli.handlePlain" $
  it "routes a scripted provider response through runTurn to ccSend" $ do
    approvals <- newApprovalCache
    (fc, caps) <- makeFakeCaps []
    ref <- newIORef
             [ CompletionResponse [CbText "hello from model"] StopEnd (Usage 0 0) ]
    (h, _) <- fakeIndexedTranscript
    stopFanoutDoneRef <- newIORef False
    let agentEnv = AgentEnv
          { aeProvider = SomeProvider (ScriptProvider ref)
          , aeProviderLabel = "ollama"
          , aeModel = ModelId "test-model"
          , aeSystem = Nothing
          , aeRegistry = ISA.mkRegistry []
          , aeTranscript = h
          , aeBackend = localBackend
          , aeUIOEnv = mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps
          , aeCaps = caps
          , aeSession = either (error "sid") id (mkSessionId "cli")
          , aeMaxTurns = 4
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
    logger <- testSealLogger
    env <- mkEnv logger defaultConfig
    handlePlain agentEnv env "hi"
    sent <- getSent fc
    sent `shouldBe` ["hello from model"]
