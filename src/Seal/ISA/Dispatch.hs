{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
-- | The dispatcher. Runs the pure authorization gate, then — for Untrusted
-- opcodes — durably records the invocation (itwRecordAndAck) BEFORE executing,
-- so no untrusted action runs until its audit entry is on disk. Trusted
-- opcodes record concurrently with execution.
--
-- Invariant: for an Untrusted opcode, itwRecordAndAck completes before opRun
-- is called. This ordering is the whole point of the module.
--
-- There is no longer an Audited branch: the four evolutionary stores
-- (memory, skills, agent-defs) are file-backed under @config\/@ and versioned
-- by git; their opcodes are Trusted file writes that auto-commit. The session
-- transcript (indexed transcript format) remains the per-session record of every opcode
-- invocation, recorded here as an 'EKHarness' entry.
--
-- Opcode invocations are recorded as 'EKHarness' entries in @entries.jsonl@:
-- the opcode name goes into 'erMeta' under @"op"@, and the secret-free input
-- goes into 'erMeta' under @"input"@. No conversation lines are added.
module Seal.ISA.Dispatch
  ( DispatchError (..)
  , dispatch
  , dispatchOn
  , recordSkillLoadResult
  , recordSetupRepoResult
  ) where

import Control.Monad.IO.Class (liftIO)
import Control.Monad.Reader (ask)
import Data.Aeson (Value (..), object, withObject, (.:), (.=))
import Data.Aeson qualified as A
import Data.Aeson.Types (parseMaybe)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (getCurrentTime)

import Seal.Core.Types (OpName (..), ToolCallId (..), TrustLevel (..))
import Seal.Handles.Transcript (IndexedTranscriptHandle (..), IndexedTranscriptWrite (..))
import Seal.ISA.Opcode
import Seal.ISA.Registry
import Seal.Providers.Class (ContentBlock (..), pattern Message, Role (..), ToolResultPart (..))
import Seal.Transcript.Entries (EntryKind (..), EntryRecord (..))
import Seal.Types.App
import Seal.Tools.Exec.Abort (AbortFlag)
import Seal.Tools.Exec.Timeout (runWithTimeoutAbortRetry)
import Seal.Tools.Exec.UIO.Internal (UIOEnv (..))
import Seal.Tools.Exec.Machine
  ( MachineError (..), rtResolve, rtSelectable, rtSession )
import Seal.ISA.Ops.Machine
  ( machineField, renderMachineError )
import Seal.Config.Machines
  ( MachineName, Selectable (..), localMachineName, machineNameText, mkMachineName )
import Seal.Tools.Exec.UIO (runUIOWithEnv)
import Seal.Tools.Timeout (Microseconds (..), ToolError, ToolTimeoutConfig, errorClass, extractPerCallTimeout, renderToolError)

data DispatchError = OpNotFound OpName | Denied Text | ExecFailed Text
  deriving stock (Eq, Show)

resolvedErrClass :: Text
resolvedErrClass = "machine"

dispatch
  :: Registry -> IndexedTranscriptHandle -> BackendExec -> UIOEnv
  -> ToolTimeoutConfig -> AbortFlag
  -> Maybe ToolCallId
  -> OpName -> Value
  -> App (Either DispatchError OpResult)
dispatch reg h backend uioEnv tt abort mCallId name input =
  fmap fst (dispatchOn reg h backend uioEnv tt abort mCallId name input)

-- | 'dispatch', also reporting WHICH machine the call ran on.
--
-- The machine is resolved inside 'dispatch' anyway (to pick the handle and,
-- for an untrusted call, to stamp the ACK). Callers that act on the result —
-- notably the post-@SETUP_REPO@ hooks in 'Seal.Core.TurnEngine', which must not
-- re-scan the SESSION machine's workdir after a clone landed on ANOTHER one —
-- need that name, and re-deriving it outside would be a second resolution that
-- could disagree.
--
-- 'Nothing' for a Trusted opcode (there is no machine) and for a call that
-- never reached resolution (not found, denied). 'Just' the RESOLVED machine for
-- an untrusted call that got as far as picking a target, including one whose
-- bootstrap then failed: the caller still needs to know where it was aimed.
dispatchOn
  :: Registry -> IndexedTranscriptHandle -> BackendExec -> UIOEnv
  -> ToolTimeoutConfig -> AbortFlag
  -> Maybe ToolCallId
  -> OpName -> Value
  -> App (Either DispatchError OpResult, Maybe MachineName)
dispatchOn reg h backend uioEnv toolTimeout abortFlag mCallId name input =
  case lookupOp reg name of
    Nothing -> pure (Left (OpNotFound name), Nothing)
    Just op ->
      case opAuthorize op input of
        Left why -> pure (Left (Denied why), Nothing)
        Right () -> do
          let
              Microseconds perCallMicros = extractPerCallTimeout input toolTimeout
          case op of
            UntrustedOpcode {} -> do
              case resolveMachineForCall uioEnv input of
                Left merr -> do
                  let requested = machineField input
                  entry' <- liftIO (mkInvocationEntry name input mCallId (requested, Just resolvedErrClass))
                  liftIO (itwRecordAndAck h (IndexedTranscriptWrite [] entry'))
                  pure (Left (ExecFailed (renderMachineError name merr)), Nothing)
                Right resolved -> do
                  -- Fetch-or-bootstrap the machine's capabilities, then build
                  -- the per-call environment. Swapping BOTH fields is required:
                  -- CloneDeps is transport-bound, so a call routed to another
                  -- machine must not inherit the session machine's transport.
                  resolvedCaps <- liftIO (rtResolve (uieMachines uioEnv) resolved)
                  case resolvedCaps of
                    Left merr -> do
                      entry' <- liftIO (mkInvocationEntry name input mCallId (Just (machineNameText resolved), Just resolvedErrClass))
                      liftIO (itwRecordAndAck h (IndexedTranscriptWrite [] entry'))
                      pure (Left (ExecFailed (renderMachineError name merr))
                             , Just resolved)
                    Right (handle', deps') -> do
                      let callEnv = uioEnv { uieUntrustedIO = handle'
                                           , uieCloneDeps   = deps' }
                      entry' <- liftIO (mkInvocationEntry name input mCallId (Just (machineNameText resolved), Nothing))
                      liftIO (itwRecordAndAck h (IndexedTranscriptWrite [] entry'))
                      let ioAction :: IO (Either ToolError OpResult)
                          ioAction = do
                            r <- runUIOWithEnv callEnv (uoRun op input)
                            pure (Right r)
                      raced <- liftIO (runWithTimeoutAbortRetry toolTimeout abortFlag (Microseconds perCallMicros) ioAction)
                      case raced of
                        Right opResult -> pure (Right opResult, Just resolved)
                        Left toolErr -> do
                          liftIO (recordToolError h name input toolErr perCallMicros)
                          pure (Left (ExecFailed (renderToolError name toolErr)), Just resolved)
            TrustedOpcode {} ->
              case opTrust op of
                Trusted -> do
                  entry <- liftIO (mkInvocationEntry name input mCallId (Nothing, Nothing))
                  liftIO (itwRecordAsync h (IndexedTranscriptWrite [] entry))
                  addNoMachine <$> runTrustedOpcode h backend toolTimeout abortFlag op name input perCallMicros
                Audited -> do
                  entry <- liftIO (mkInvocationEntry name input mCallId (Nothing, Nothing))
                  liftIO (itwRecordAsync h (IndexedTranscriptWrite [] entry))
                  addNoMachine <$> runTrustedOpcode h backend toolTimeout abortFlag op name input perCallMicros
                Untrusted ->
                  error "dispatch: invariant violation — Untrusted trust on a TrustedOpcode"
  where
    addNoMachine r = (r, Nothing)

    runTrustedOpcode
      :: IndexedTranscriptHandle -> BackendExec -> ToolTimeoutConfig -> AbortFlag
      -> Opcode -> OpName -> Value -> Int
      -> App (Either DispatchError OpResult)
    runTrustedOpcode h' backend' tt abort op' nm inp micros
      | opBlocking op' = do
          r <- toRun op' backend' inp
          pure (Right r)
      | otherwise = do
          env <- ask
          let ioAction :: IO (Either ToolError OpResult)
              ioAction = do
                r <- runApp env (toRun op' backend' inp)
                pure (Right r)
          raced <- liftIO (runWithTimeoutAbortRetry tt abort (Microseconds micros) ioAction)
          case raced of
            Right opResult -> pure (Right opResult)
            Left toolErr -> do
              liftIO (recordToolError h' nm inp toolErr micros)
              pure (Left (ExecFailed (renderToolError nm toolErr)))

mkInvocationEntry
  :: OpName -> Value -> Maybe ToolCallId -> (Maybe Text, Maybe Text) -> IO EntryRecord
mkInvocationEntry name input mCallId (mMachine, mErrClass) = do
  now <- getCurrentTime
  let machineField' = case mMachine of
        Nothing -> []
        Just nm -> [("machine", String nm)]
      callIdField' = case mCallId of
        Nothing -> []
        Just (ToolCallId cid) -> [("callId", String cid)]
      errField = case mErrClass of
        Nothing -> []
        Just cls -> [("error", String cls)]
  pure EntryRecord
    { erId = ""
    , erTimestamp = now
    , erKind = EKHarness
    , erConvLen = 0
    , erEnvelope = Nothing
    , erUsage = Nothing
    , erStop = Nothing
    , erDurationMs = Nothing
    , erHarness = Nothing
    , erCorrelation = Nothing
    , erMeta = Map.fromList $
        [ ("op", object ["name" .= name])
        , ("input", input) ]
        <> callIdField' <> machineField' <> errField
    }

recordSkillLoadResult :: IndexedTranscriptHandle -> OpName -> Value -> OpResult -> Maybe Text -> IO ()
recordSkillLoadResult h (OpName nm) input result mChannel
  | isSkillLoadOp nm input && not (orIsError result) = do
      now <- getCurrentTime
      let channelMeta = case mChannel of
            Just ch  -> [("channel", A.String ch)]
            Nothing  -> []
          entry = EntryRecord
            { erId = ""
            , erTimestamp = now
            , erKind = EKHarness
            , erConvLen = length convMsgs
            , erEnvelope = Nothing
            , erUsage = Nothing
            , erStop = Nothing
            , erDurationMs = Nothing
            , erHarness = Nothing
            , erCorrelation = Nothing
            , erMeta = Map.fromList
                ([ ("op", object ["name" .= OpName nm])
                 , ("input", input)
                 , ("result", orRecorded result)
                 ] <> channelMeta)
            }
          bodyText = T.intercalate "\n" [ t | TrpText t <- orParts result ]
          convMsgs =
            [ Message Assistant [CbText bodyText] | not (T.null bodyText) ]
      itwRecordAndAck h (IndexedTranscriptWrite convMsgs entry)
  | otherwise = pure ()

isSkillLoadOp :: Text -> Value -> Bool
isSkillLoadOp nm input =
  nm == "SKILL_LOAD"
  || (nm == "SKILL_MANAGE" && parseAction input == Just ("load" :: Text))
  where
    parseAction = parseMaybe (withObject "input" (.: "action"))

recordSetupRepoResult :: IndexedTranscriptHandle -> OpName -> Value -> OpResult -> Maybe Text -> IO ()
recordSetupRepoResult h (OpName nm) input result mChannel = do
  now <- getCurrentTime
  let channelMeta = case mChannel of
        Just ch  -> [("channel", A.String ch)]
        Nothing  -> []
      entry = EntryRecord
        { erId = ""
        , erTimestamp = now
        , erKind = EKHarness
        , erConvLen = length convMsgs
        , erEnvelope = Nothing
        , erUsage = Nothing
        , erStop = Nothing
        , erDurationMs = Nothing
        , erHarness = Nothing
        , erCorrelation = Nothing
        , erMeta = Map.fromList
            ([ ("op", object ["name" .= OpName nm])
             , ("input", input)
             , ("result", orRecorded result)
            ] <> channelMeta)
            }
      bodyText = T.intercalate "\n" [ t | TrpText t <- orParts result ]
      convMsgs = [ Message Assistant [CbText bodyText] | not (T.null bodyText) ]
  itwRecordAndAck h (IndexedTranscriptWrite convMsgs entry)

recordToolError :: IndexedTranscriptHandle -> OpName -> Value -> ToolError -> Int -> IO ()
recordToolError h name input toolErr timeoutMicros = do
  now <- getCurrentTime
  let entry = EntryRecord
        { erId = ""
        , erTimestamp = now
        , erKind = EKHarness
        , erConvLen = 0
        , erEnvelope = Nothing
        , erUsage = Nothing
        , erStop = Nothing
        , erDurationMs = Nothing
        , erHarness = Nothing
        , erCorrelation = Nothing
        , erMeta = Map.fromList
            [ ("op", object ["name" .= name])
            , ("input", input)
            , ("error", A.String (errorClass toolErr))
            , ("timeout_s", A.toJSON (timeoutMicros `div` 1_000_000))
            ]
        }
  itwRecordAndAck h (IndexedTranscriptWrite [] entry)

resolveMachineForCall
  :: UIOEnv
  -> Value
  -> Either MachineError MachineName
resolveMachineForCall uioEnv input =
  case machineField input of
    Nothing  -> Right (rtSession (uieMachines uioEnv))
    Just raw ->
      case mkMachineName raw of
        Right name | name `elem` selectableNames uioEnv -> Right name
        _ -> Left (MachineUnknown raw (selectableNames uioEnv))

selectableNames :: UIOEnv -> [MachineName]
selectableNames uioEnv =
  [ nm | SelMachine nm <- rtSelectable (uieMachines uioEnv) ]
    <> [ localMachineName | SelLocal <- rtSelectable (uieMachines uioEnv) ]
