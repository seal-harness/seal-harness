module Seal.Agent.Env
  ( AgentEnv (..)
  , TurnEnv (..)
  , mkSessionAgentEnv
  ) where

import Data.IORef (IORef)
import Data.Text (Text)

import Seal.Channel.Caps (ChannelCaps)
import Seal.Core.MessageSource (MessageSource)
import Data.Aeson (Value)
import Seal.Core.Types (ModelId, OpName, SessionId)
import Seal.Handles.AskReply (ApprovalCache)
import Seal.Handles.Transcript (IndexedTranscriptHandle (..))
import Seal.Agent.StreamTimeout (StreamTimeoutConfig)
import Seal.Agent.VccCompaction (VccConfig)
import Seal.ISA.Opcode (BackendExec, localBackend)
import Seal.ISA.Registry (Registry)
import Seal.ISA.RepeatDetect (RepeatTrack)
import Seal.Providers.Class (SomeProvider)
import Seal.Security.Policy (AutonomyLevel)
import Seal.Tools.Exec.Abort (AbortFlag)
import Seal.Tools.Exec.UIO.Internal (UIOEnv)
import Seal.Tools.Timeout (ToolTimeoutConfig)
import Seal.Tools.OutputLog (OutputLogDir)
import Seal.Tools.OutputTransform (TransformConfig)

data AgentEnv = AgentEnv
  { aeProvider :: SomeProvider
  , aeProviderLabel :: Text
  , aeModel :: ModelId
  , aeSystem :: Maybe Text
  , aeRegistry :: Registry
  , aeTranscript :: IndexedTranscriptHandle
  , aeBackend :: BackendExec
  , aeUIOEnv :: UIOEnv
  , aeAbortFlag :: AbortFlag
  , aeRepeatTrack :: RepeatTrack
  , aeOutputLogDir :: Maybe OutputLogDir
  , aeOutputTransform :: TransformConfig
  , aeToolTimeout :: ToolTimeoutConfig
  , aeStreamTimeout :: StreamTimeoutConfig
  , aeCaps :: ChannelCaps
  , aeSession :: SessionId
  , aeMaxTurns :: Int
  , aeChannel :: Text
  , aeMessageSource :: Maybe MessageSource
  , aeAutonomy :: AutonomyLevel
  , aeApprovals :: ApprovalCache
  , aeDebugRequestsPath :: Maybe FilePath
  , aeDebugResponsePath :: Maybe FilePath
  , aeMaxModelRetries :: Int
  , aeRetryBaseDelayMs :: Int
  , aeOnEntry :: IO ()
  , aeOnUserMessage :: Maybe (IO ())
  , aeOnStop     :: Maybe (Text -> IO ())
  , aeStopFanoutDone :: IORef Bool
    -- ^ Flipped to 'True' by the loop's final-answer and stopped-reply
    -- branches after 'aeOnStop' delivers the text, so the turn engine's
    -- bracket cleanup skips 'fanoutLastReply' (which would re-send the
    -- last-assistant text — the double-delivery bug). The error and
    -- max-turns branches do NOT set it: the engine's cleanup must still
    -- deliver the notice text on those paths.
  , aeOnToolCall :: OpName -> Value -> IO ()
  , aeOnTextDelta :: Maybe (Text -> IO ())
  , aeOnDemandSchemas :: Bool
  , aeVccCompaction :: Maybe VccConfig
  , aeLogPath :: Maybe FilePath
  }

data TurnEnv = TurnEnv
  { teCaps          :: ChannelCaps
  , teProvider      :: SomeProvider
  , teProviderLabel :: Text
  , teModel         :: ModelId
  , teSession       :: SessionId
  , teSystem        :: Maybe Text
  , teRegistry      :: Registry
  , teTranscript    :: IndexedTranscriptHandle
  , teUioEnv        :: UIOEnv
  , teDebugReqPath  :: Maybe FilePath
  , teDebugRespPath :: Maybe FilePath
  , teMaxModelRetries :: Int
  , teRetryBaseDelayMs :: Int
  , teAutonomy      :: AutonomyLevel
  , teApprovals     :: ApprovalCache
  , teOnEntry       :: IO ()
  , teOnDemand      :: Bool
  , teVccCompaction :: Maybe VccConfig
  , teLogPath       :: Maybe FilePath
  , teMaxTurns      :: Int
  , teOnUserMessage :: Maybe (IO ())
  , teChannel       :: Text
  , teOnStop        :: Maybe (Text -> IO ())
  , teStopFanoutDone :: IORef Bool
  , teOnToolCall    :: OpName -> Value -> IO ()
  , teOnTextDelta   :: Maybe (Text -> IO ())
  , teAbortFlag     :: AbortFlag
  , teRepeatTrack   :: RepeatTrack
  , teOutputLogDir  :: Maybe OutputLogDir
  , teOutputTransform :: TransformConfig
  , teToolTimeout   :: ToolTimeoutConfig
  , teStreamTimeout :: StreamTimeoutConfig
  }

mkSessionAgentEnv :: TurnEnv -> AgentEnv
mkSessionAgentEnv te = AgentEnv
  { aeProvider   = teProvider te
  , aeProviderLabel = teProviderLabel te
  , aeModel      = teModel te
  , aeSystem     = teSystem te
  , aeRegistry   = teRegistry te
  , aeTranscript = teTranscript te
  , aeBackend    = localBackend
  , aeUIOEnv     = teUioEnv te
  , aeCaps       = teCaps te
  , aeSession    = teSession te
  , aeMaxTurns   = teMaxTurns te
  , aeChannel    = teChannel te
  , aeMessageSource = Nothing
  , aeAutonomy   = teAutonomy te
  , aeApprovals  = teApprovals te
  , aeDebugRequestsPath = teDebugReqPath te
  , aeDebugResponsePath = teDebugRespPath te
  , aeMaxModelRetries = teMaxModelRetries te
  , aeRetryBaseDelayMs = teRetryBaseDelayMs te
  , aeOnEntry    = teOnEntry te
  , aeOnUserMessage = teOnUserMessage te
  , aeOnStop     = teOnStop te
  , aeStopFanoutDone = teStopFanoutDone te
  , aeOnToolCall = teOnToolCall te
  , aeOnTextDelta = teOnTextDelta te
  , aeOnDemandSchemas = teOnDemand te
  , aeVccCompaction = teVccCompaction te
  , aeLogPath    = teLogPath te
  , aeAbortFlag  = teAbortFlag te
  , aeRepeatTrack = teRepeatTrack te
  , aeOutputLogDir = teOutputLogDir te
  , aeOutputTransform = teOutputTransform te
  , aeToolTimeout = teToolTimeout te
  , aeStreamTimeout = teStreamTimeout te
  }
