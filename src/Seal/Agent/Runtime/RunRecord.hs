{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE DeriveGeneric #-}
module Seal.Agent.Runtime.RunRecord
  (
    SubagentRunRecord (..)
  , RunId
  , RunOutcome (..)
  , EndReason (..)
  , SpawnMode (..)
  , CleanupMode (..)
  , GenerationToken (..)
  , RunRecordRegistry
  , newRunRecordRegistry
  , createRun
  , completeRun
  , listRunsForParent
  , findLatestRunForChild
  , countPendingDescendants
  , descendantSettled
  , shouldDeferDelivery
  , maxAnnounceRetries
  , computeAnnounceBackoff
  , announceRetriesExhausted
  , recordAnnounceAttempt
  , CompletionSignal
  , registerCompletionSignal
  , awaitCompletion
  , cancelRunsForParent
  , registerEndedHook
  , runRecordPath
  , saveRunRecordToDisk
  , loadRunRecord
  ) where

import Control.Concurrent.STM
import Control.Exception (try, IOException)
import Control.Monad (forM_)
import Data.Aeson
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BSL
import Data.IORef
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isNothing, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock (UTCTime, getCurrentTime)
import GHC.Generics (Generic)
import System.Directory
  (createDirectoryIfMissing, doesFileExist, renameFile)
import System.FilePath ((</>), takeDirectory, (<.>))
import System.Random (randomRIO)

import Seal.Agent.Runtime.Delegation
  (SubagentId (..), subagentIdText, ChildResult (..), ChildStatus (..))
import Seal.Core.Types (SessionId, mkSystemSessionId, sessionIdText)

type RunId = Text

data RunOutcome
  = OutcomeOk
  | OutcomeError
  | OutcomeTimeout
  | OutcomeKilled
  | OutcomeUnknown
  deriving stock (Eq, Show)

instance ToJSON RunOutcome where
  toJSON = \case
    OutcomeOk      -> "ok"
    OutcomeError   -> "error"
    OutcomeTimeout -> "timeout"
    OutcomeKilled  -> "killed"
    OutcomeUnknown -> "unknown"

instance FromJSON RunOutcome where
  parseJSON = withText "RunOutcome" $ \case
    "ok"      -> pure OutcomeOk
    "error"   -> pure OutcomeError
    "timeout" -> pure OutcomeTimeout
    "killed"  -> pure OutcomeKilled
    "unknown" -> pure OutcomeUnknown
    other     -> fail ("unknown RunOutcome: " <> T.unpack other)

data EndReason
  = EndComplete
  | EndError
  | EndTimeout
  | EndKilled
  deriving stock (Eq, Show)

instance ToJSON EndReason where
  toJSON = \case
    EndComplete -> "complete"
    EndError    -> "error"
    EndTimeout  -> "timeout"
    EndKilled   -> "killed"

instance FromJSON EndReason where
  parseJSON = withText "EndReason" $ \case
    "complete" -> pure EndComplete
    "error"    -> pure EndError
    "timeout"  -> pure EndTimeout
    "killed"   -> pure EndKilled
    other      -> fail ("unknown EndReason: " <> T.unpack other)

data SpawnMode
  = SpawnForeground
  | SpawnBackground
  deriving stock (Eq, Show)

instance ToJSON SpawnMode where
  toJSON SpawnForeground = "foreground"
  toJSON SpawnBackground = "background"

instance FromJSON SpawnMode where
  parseJSON = withText "SpawnMode" $ \case
    "foreground" -> pure SpawnForeground
    "background" -> pure SpawnBackground
    other        -> fail ("unknown SpawnMode: " <> T.unpack other)

data CleanupMode
  = CleanupDelete
  | CleanupKeep
  deriving stock (Eq, Show)

instance ToJSON CleanupMode where
  toJSON CleanupDelete = "delete"
  toJSON CleanupKeep   = "keep"

instance FromJSON CleanupMode where
  parseJSON = withText "CleanupMode" $ \case
    "delete" -> pure CleanupDelete
    "keep"   -> pure CleanupKeep
    other    -> fail ("unknown CleanupMode: " <> T.unpack other)

newtype GenerationToken = GenerationToken Int
  deriving stock (Eq, Show)
  deriving newtype (ToJSON, FromJSON)

data SubagentRunRecord = SubagentRunRecord
  { rrrRunId                    :: !RunId
  , rrrSubagentId               :: !SubagentId
  , rrrChildSessionKey          :: !SessionId
  , rrrParentSessionKey         :: !SessionId
  , rrrControllerSessionKey     :: !SessionId
  , rrrStartedAt                :: !UTCTime
  , rrrEndedAt                  :: !(Maybe UTCTime)
  , rrrOutcome                  :: !RunOutcome
  , rrrEndedReason              :: !(Maybe EndReason)
  , rrrExpectsCompletionMessage :: !Bool
  , rrrFrozenResultText         :: !(Maybe Text)
  , rrrAnnounceRetryCount       :: !Int
  , rrrLastAnnounceRetryAt      :: !(Maybe UTCTime)
  , rrrSpawnMode                :: !SpawnMode
  , rrrCleanup                  :: !CleanupMode
  , rrrDepth                    :: !Int
  , rrrWakeOnDescendantSettle   :: !Bool
  , rrrCleanupHandled           :: !Bool
  , rrrCleanupCompletedAt       :: !(Maybe UTCTime)
  , rrrEndedHookEmittedAt       :: !(Maybe UTCTime)
  , rrrSuppressAnnounceReason   :: !(Maybe Text)
  , rrrGenerationToken          :: !(Maybe GenerationToken)
  } deriving stock (Eq, Show)
    deriving (Generic)

instance ToJSON SubagentRunRecord where
  toJSON r = object
    [ "run_id"                     .= rrrRunId r
    , "subagent_id"                .= subagentIdText (rrrSubagentId r)
    , "child_session_key"          .= sessionIdText (rrrChildSessionKey r)
    , "parent_session_key"         .= sessionIdText (rrrParentSessionKey r)
    , "controller_session_key"     .= sessionIdText (rrrControllerSessionKey r)
    , "started_at"                 .= rrrStartedAt r
    , "ended_at"                   .= rrrEndedAt r
    , "outcome"                    .= rrrOutcome r
    , "ended_reason"               .= rrrEndedReason r
    , "expects_completion_message" .= rrrExpectsCompletionMessage r
    , "frozen_result_text"         .= rrrFrozenResultText r
    , "announce_retry_count"       .= rrrAnnounceRetryCount r
    , "last_announce_retry_at"     .= rrrLastAnnounceRetryAt r
    , "spawn_mode"                 .= rrrSpawnMode r
    , "cleanup"                    .= rrrCleanup r
    , "depth"                      .= rrrDepth r
    , "wake_on_descendant_settle"  .= rrrWakeOnDescendantSettle r
    , "cleanup_handled"            .= rrrCleanupHandled r
    , "cleanup_completed_at"       .= rrrCleanupCompletedAt r
    , "ended_hook_emitted_at"      .= rrrEndedHookEmittedAt r
    , "suppress_announce_reason"   .= rrrSuppressAnnounceReason r
    , "generation_token"           .= rrrGenerationToken r
    ]

instance FromJSON SubagentRunRecord where
  parseJSON = withObject "SubagentRunRecord" $ \o -> do
    runId          <- o .:  "run_id"
    subagentIdT    <- o .:  "subagent_id"
    childSessionT  <- o .:  "child_session_key"
    parentSessionT <- o .:  "parent_session_key"
    controllerT    <- o .:  "controller_session_key"
    startedAt      <- o .:  "started_at"
    endedAt        <- o .:? "ended_at"
    outcome        <- o .:  "outcome"
    endedReason    <- o .:? "ended_reason"
    expectsMsg     <- o .:  "expects_completion_message"
    frozenResult   <- o .:? "frozen_result_text"
    retryCount     <- o .:  "announce_retry_count"
    lastRetryAt    <- o .:? "last_announce_retry_at"
    spawnMode      <- o .:  "spawn_mode"
    cleanup        <- o .:  "cleanup"
    depth          <- o .:  "depth"
    wakeOnSettle   <- o .:  "wake_on_descendant_settle"
    cleanupHandled <- o .:  "cleanup_handled"
    cleanupDoneAt  <- o .:? "cleanup_completed_at"
    hookEmittedAt  <- o .:? "ended_hook_emitted_at"
    suppressReason <- o .:? "suppress_announce_reason"
    genToken       <- o .:? "generation_token"
    pure SubagentRunRecord
      { rrrRunId                    = runId
      , rrrSubagentId               = SubagentId subagentIdT
      , rrrChildSessionKey          = mkSystemSessionId childSessionT
      , rrrParentSessionKey         = mkSystemSessionId parentSessionT
      , rrrControllerSessionKey     = mkSystemSessionId controllerT
      , rrrStartedAt                = startedAt
      , rrrEndedAt                  = endedAt
      , rrrOutcome                  = outcome
      , rrrEndedReason              = endedReason
      , rrrExpectsCompletionMessage = expectsMsg
      , rrrFrozenResultText         = frozenResult
      , rrrAnnounceRetryCount       = retryCount
      , rrrLastAnnounceRetryAt      = lastRetryAt
      , rrrSpawnMode                = spawnMode
      , rrrCleanup                  = cleanup
      , rrrDepth                    = depth
      , rrrWakeOnDescendantSettle   = wakeOnSettle
      , rrrCleanupHandled           = cleanupHandled
      , rrrCleanupCompletedAt       = cleanupDoneAt
      , rrrEndedHookEmittedAt       = hookEmittedAt
      , rrrSuppressAnnounceReason   = suppressReason
      , rrrGenerationToken          = genToken
      }

data RunRecordRegistry = RunRecordRegistry
  { rrrRegistry  :: !(TVar (Map RunId SubagentRunRecord))
  , rrrHooks     :: !(IORef [SubagentRunRecord -> IO ()])
  , rrrSignals   :: !(TVar (Map RunId (TMVar SubagentRunRecord)))
  }

newRunRecordRegistry :: IO RunRecordRegistry
newRunRecordRegistry = do
  tv <- newTVarIO Map.empty
  hooksRef <- newIORef []
  signalsTv <- newTVarIO Map.empty
  pure (RunRecordRegistry tv hooksRef signalsTv)

createRun
  :: RunRecordRegistry
  -> SubagentId
  -> SessionId
  -> SessionId
  -> Int
  -> SpawnMode
  -> IO SubagentRunRecord
createRun reg subagentId childSid parentSid depth mode = do
  now <- getCurrentTime
  token <- GenerationToken <$> randomRIO (1, maxBound :: Int)
  let runId = subagentIdText subagentId
      expectsMsg = case mode of
        SpawnForeground -> False
        SpawnBackground -> True
      rec = SubagentRunRecord
        { rrrRunId                    = runId
        , rrrSubagentId               = subagentId
        , rrrChildSessionKey          = childSid
        , rrrParentSessionKey         = parentSid
        , rrrControllerSessionKey     = parentSid
        , rrrStartedAt                = now
        , rrrEndedAt                  = Nothing
        , rrrOutcome                  = OutcomeUnknown
        , rrrEndedReason              = Nothing
        , rrrExpectsCompletionMessage = expectsMsg
        , rrrFrozenResultText         = Nothing
        , rrrAnnounceRetryCount       = 0
        , rrrLastAnnounceRetryAt      = Nothing
        , rrrSpawnMode                = mode
        , rrrCleanup                  = CleanupDelete
        , rrrDepth                    = depth
        , rrrWakeOnDescendantSettle   = False
        , rrrCleanupHandled           = False
        , rrrCleanupCompletedAt       = Nothing
        , rrrEndedHookEmittedAt       = Nothing
        , rrrSuppressAnnounceReason   = Nothing
        , rrrGenerationToken          = Just token
        }
  atomically $ modifyTVar' (rrrRegistry reg) (Map.insert runId rec)
  pure rec

completeRun
  :: RunRecordRegistry
  -> RunId
  -> Maybe GenerationToken
  -> ChildResult
  -> UTCTime
  -> IO (Maybe SubagentRunRecord)
completeRun reg runId mToken result now = do
  mRec <- atomically $ do
    records <- readTVar (rrrRegistry reg)
    case Map.lookup runId records of
      Nothing -> pure Nothing
      Just rec
        | isJust (rrrEndedAt rec) -> pure Nothing
        | tokenMismatch (rrrGenerationToken rec) mToken -> pure Nothing
        | otherwise -> do
            let (outcome, endReason) = outcomeForResult result
                rec' = rec
                  { rrrEndedAt = Just now
                  , rrrOutcome = outcome
                  , rrrEndedReason = Just endReason
                  , rrrFrozenResultText = frozenText result
                  , rrrEndedHookEmittedAt = Just now
                  }
            writeTVar (rrrRegistry reg) (Map.insert runId rec' records)
            fillCompletionSignal reg rec'
            pure (Just rec')
  forM_ mRec $ \rec -> do
    hooks <- readIORef (rrrHooks reg)
    forM_ hooks $ \hook -> hook rec
  pure mRec

listRunsForParent :: RunRecordRegistry -> SessionId -> IO [SubagentRunRecord]
listRunsForParent reg parentSid = do
  records <- readTVarIO (rrrRegistry reg)
  pure (filter (\r -> rrrParentSessionKey r == parentSid)
               (Map.elems records))

findLatestRunForChild
  :: RunRecordRegistry -> SessionId -> IO (Maybe SubagentRunRecord)
findLatestRunForChild reg childSid = do
  records <- readTVarIO (rrrRegistry reg)
  let matching = filter (\r -> rrrChildSessionKey r == childSid)
                         (Map.elems records)
  pure (case matching of
          [] -> Nothing
          xs -> Just (latestByStartedAt xs))
  where
    latestByStartedAt = foldr1 (\a b ->
      if rrrStartedAt a >= rrrStartedAt b then a else b)

countPendingDescendants :: RunRecordRegistry -> SessionId -> IO Int
countPendingDescendants reg parentSid = do
  records <- readTVarIO (rrrRegistry reg)
  pure (length (filter (\r -> rrrParentSessionKey r == parentSid
                          && isNothing (rrrEndedAt r))
                       (Map.elems records)))

descendantSettled :: RunRecordRegistry -> SessionId -> IO Bool
descendantSettled reg sid = do
  n <- countPendingDescendants reg sid
  pure (n == 0)

shouldDeferDelivery :: RunRecordRegistry -> SessionId -> IO Bool
shouldDeferDelivery reg childSid = do
  settled <- descendantSettled reg childSid
  pure (not settled)

maxAnnounceRetries :: Int
maxAnnounceRetries = 3

announceBackoffBase :: Double
announceBackoffBase = 1.0

computeAnnounceBackoff :: Int -> Double
computeAnnounceBackoff attempt =
  announceBackoffBase * (2 ^ safeAttempt)
  where
    safeAttempt = min attempt 30

announceRetriesExhausted :: Int -> Bool
announceRetriesExhausted n = n >= maxAnnounceRetries

recordAnnounceAttempt
  :: RunRecordRegistry
  -> RunId
  -> UTCTime
  -> IO (Maybe SubagentRunRecord)
recordAnnounceAttempt reg runId now = do
  atomically $ do
    records <- readTVar (rrrRegistry reg)
    case Map.lookup runId records of
      Nothing -> pure Nothing
      Just rec -> do
        let rec' = rec
              { rrrAnnounceRetryCount = rrrAnnounceRetryCount rec + 1
              , rrrLastAnnounceRetryAt = Just now
              }
        writeTVar (rrrRegistry reg) (Map.insert runId rec' records)
        pure (Just rec')

newtype CompletionSignal = CompletionSignal (TMVar SubagentRunRecord)

instance Show CompletionSignal where
  show _ = "CompletionSignal"

registerCompletionSignal
  :: RunRecordRegistry
  -> RunId
  -> IO (Maybe CompletionSignal)
registerCompletionSignal reg runId = do
  atomically $ do
    records <- readTVar (rrrRegistry reg)
    if Map.member runId records
      then do
        signals <- readTVar (rrrSignals reg)
        case Map.lookup runId signals of
          Just tmv -> pure (Just (CompletionSignal tmv))
          Nothing -> do
            tmv <- newEmptyTMVar
            writeTVar (rrrSignals reg) (Map.insert runId tmv signals)
            pure (Just (CompletionSignal tmv))
      else pure Nothing

awaitCompletion :: CompletionSignal -> Int -> IO (Maybe SubagentRunRecord)
awaitCompletion (CompletionSignal tmv) timeoutMicros = do
  timer <- registerDelay timeoutMicros
  atomically $ do
    mRec <- tryReadTMVar tmv
    case mRec of
      Just rec -> pure (Just rec)
      Nothing -> do
        expired <- readTVar timer
        if expired
          then pure Nothing
          else retry

fillCompletionSignal :: RunRecordRegistry -> SubagentRunRecord -> STM ()
fillCompletionSignal reg rec = do
  signals <- readTVar (rrrSignals reg)
  case Map.lookup (rrrRunId rec) signals of
    Nothing -> pure ()
    Just tmv -> do
      mExisting <- tryReadTMVar tmv
      case mExisting of
        Just _  -> pure ()
        Nothing -> putTMVar tmv rec

cancelRunsForParent
  :: RunRecordRegistry
  -> SessionId
  -> UTCTime
  -> Text
  -> IO [SubagentRunRecord]
cancelRunsForParent reg parentSid now reason = do
  cancelled <- atomically $ do
    records <- readTVar (rrrRegistry reg)
    let allRecs = Map.elems records
        pendingByParent :: Map.Map SessionId [SubagentRunRecord]
        pendingByParent = Map.fromListWith (++)
          [ (rrrParentSessionKey r, [r])
          | r <- allRecs, isNothing (rrrEndedAt r)
          ]
        collect :: [SessionId] -> [SubagentRunRecord] -> [SubagentRunRecord]
        collect [] acc = acc
        collect (sid : rest) acc =
          case Map.lookup sid pendingByParent of
            Nothing -> collect rest acc
            Just children ->
              let newAcc = acc ++ children
                  newFront = map rrrChildSessionKey children ++ rest
              in collect newFront newAcc
        pending = collect [parentSid] []
        updated = map (\r -> r { rrrEndedAt = Just now
                               , rrrOutcome = OutcomeKilled
                               , rrrEndedReason = Just EndKilled
                               , rrrSuppressAnnounceReason = Just reason
                               , rrrEndedHookEmittedAt = Just now
                               })
                      pending
        newMap = foldr (\r m -> Map.insert (rrrRunId r) r m) records updated
    writeTVar (rrrRegistry reg) newMap
    forM_ updated (fillCompletionSignal reg)
    pure updated
  hooks <- readIORef (rrrHooks reg)
  forM_ cancelled $ \rec -> forM_ hooks $ \hook -> hook rec
  pure cancelled

registerEndedHook
  :: RunRecordRegistry -> (SubagentRunRecord -> IO ()) -> IO ()
registerEndedHook reg hook =
  atomicModifyIORef' (rrrHooks reg) (\hooks -> (hooks ++ [hook], ()))

runRecordPath :: FilePath -> RunId -> FilePath
runRecordPath sessionDirPath runId =
  sessionDirPath </> "agents" </> T.unpack runId </> "run-record.json"

saveRunRecordToDisk :: FilePath -> SubagentRunRecord -> IO ()
saveRunRecordToDisk sessionDirPath rec = do
  let path = runRecordPath sessionDirPath (rrrRunId rec)
      tmp  = path <.> "tmp"
  eWrite <- try @IOException $ do
    createDirectoryIfMissing True (takeDirectory path)
    BS.writeFile tmp (BSL.toStrict (encode rec))
    renameFile tmp path
  case eWrite of
    Left _err -> pure ()
    Right _   -> pure ()

loadRunRecord :: FilePath -> RunId -> IO (Maybe SubagentRunRecord)
loadRunRecord sessionDirPath runId = do
  let path = runRecordPath sessionDirPath runId
  exists <- doesFileExist path
  if not exists
    then pure Nothing
    else do
      eRaw <- try @IOException (BS.readFile path)
      case eRaw of
        Left _ -> pure Nothing
        Right raw -> case eitherDecodeStrict' raw of
          Left _   -> pure Nothing
          Right rec -> pure (Just rec)

tokenMismatch :: Maybe GenerationToken -> Maybe GenerationToken -> Bool
tokenMismatch (Just expected) (Just provided) = expected /= provided
tokenMismatch (Just _)        Nothing         = True
tokenMismatch Nothing         _               = False

outcomeForResult :: ChildResult -> (RunOutcome, EndReason)
outcomeForResult result =
  case crStatus result of
    CsCompleted   -> (OutcomeOk, EndComplete)
    CsFailed      -> (OutcomeOk, EndComplete)
    CsTimeout     -> (OutcomeTimeout, EndTimeout)
    CsInterrupted -> (OutcomeKilled, EndKilled)
    CsError       -> (OutcomeError, EndError)

frozenText :: ChildResult -> Maybe Text
frozenText result =
  case crSummary result of
    Just s  -> Just s
    Nothing -> crError result
