{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.Runtime.Delegation
  (
    DelegationConfig (..)
  , defaultDelegationConfig
  , resolveDelegationConfig
  , fromFileConfig
  , SubagentId (..)
  , mkSubagentId
  , subagentIdText
  , ChildTask (..)
  , RepoSpec (..)
  , ChildResult (..)
  , ChildExitReason (..)
  , ChildStatus (..)
  , ChildProviderInfo (..)
  , renderChildProviderInfo
  , endpointHostOf
  , ToolTraceEntry (..)
  , AgentWorkerBuilder
  , ChildRunHooks (..)
  , ChildWorkerOutcome (..)
  , catchChildSync
  , runChildWithTimeout
  , withHeartbeat
    , DelegateInput (..)
    , runDelegate
    , runDelegateAsync
    , SpawnInfo (..)
    , AgentCompletionCallback
    , SpawnCallback
  , SpawnPauseFlag (..)
  , newSpawnPauseFlag
  , setSpawnPaused
  , isSpawnPaused
  , ParentActivity (..)
  , newParentActivity
  , touchParentActivity
  ) where

import Control.Concurrent (forkIO, killThread, myThreadId, threadDelay, ThreadId)
import Control.Concurrent.STM
  ( TVar, atomically, newTVarIO, readTVar, readTVarIO, writeTVar
  , modifyTVar', retry )
import Control.Concurrent.MVar
  ( MVar, newEmptyMVar, newMVar, putMVar, readMVar, tryPutMVar
  , tryTakeMVar )
import Control.Exception (SomeAsyncException (..), SomeException, bracket, catch, fromException, throwIO)
import Control.Monad (forM, void, when)
import Data.Foldable (for_)
import Data.IORef (IORef, newIORef, readIORef)
import Data.Maybe (fromMaybe)
import Data.Aeson (object, ToJSON (..), (.=))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock (diffUTCTime, getCurrentTime, UTCTime)
import System.Random (randomRIO)
import System.Timeout (timeout)
import Katip (Severity (..), ls)
import Seal.Logging.Global (globalLogIO)

import Seal.Agent.Def.Types (AgentDef (..))
import Seal.Core.Types (SessionId, sessionIdText)
import qualified Seal.Config.File as ConfigFile

catchChildSync
  :: IO a
  -> (SomeException -> IO a)
  -> IO a
catchChildSync act handler =
  act `catch` \e -> case fromException e :: Maybe SomeAsyncException of
    Just _  -> throwIO e
    Nothing -> handler e

runChildWithTimeout :: Int -> IO ChildWorkerOutcome -> IO (Maybe ChildWorkerOutcome)
runChildWithTimeout = timeout

withHeartbeat
  :: Maybe ParentActivity
  -> Int
  -> IO a
  -> IO a
withHeartbeat mParentActivity tickMicros action =
  bracket
    (do stop <- newEmptyMVar
        tid <- forkIO (heartbeatLoop mParentActivity stop tickMicros)
        pure (stop, tid))
    (\(stop, tid) -> tryPutMVar stop () >> killThread tid)
    (const action)


data DelegationConfig = DelegationConfig
  { dcMaxConcurrentChildren :: Maybe Int
  , dcChildTimeoutSeconds :: Maybe Double
  , dcMaxSpawnDepth :: Maybe Int
  , dcOrchestratorEnabled :: Maybe Bool
  , dcProvider :: Maybe Text
  , dcModel :: Maybe Text
  , dcBaseUrl :: Maybe Text
  , dcApiKey :: Maybe Text
  , dcApiMode :: Maybe Text
  , dcSubagentAutoApprove :: Maybe Bool
  } deriving stock (Eq, Show)

defaultDelegationConfig :: DelegationConfig
defaultDelegationConfig = DelegationConfig
  { dcMaxConcurrentChildren = Nothing
  , dcChildTimeoutSeconds   = Nothing
  , dcMaxSpawnDepth          = Nothing
  , dcOrchestratorEnabled    = Nothing
  , dcProvider               = Nothing
  , dcModel                  = Nothing
  , dcBaseUrl                 = Nothing
  , dcApiKey                  = Nothing
  , dcApiMode                 = Nothing
  , dcSubagentAutoApprove    = Nothing
  }

defaultMaxConcurrentChildren :: Int
defaultMaxConcurrentChildren = 3

defaultChildTimeoutSeconds :: Double
defaultChildTimeoutSeconds = 600

defaultMaxSpawnDepth :: Int
defaultMaxSpawnDepth = 3

minSpawnDepth :: Int
minSpawnDepth = 1

maxSpawnDepthCap :: Int
maxSpawnDepthCap = 3

minChildTimeoutSeconds :: Double
minChildTimeoutSeconds = 30

resolveDelegationConfig :: DelegationConfig
                       -> (Int, Double, Int, Bool)
resolveDelegationConfig cfg =
  ( maxConc
  , childTimeout
  , maxDepth
  , orchEnabled
  )
  where
    maxConc = max 1 $ fromMaybe defaultMaxConcurrentChildren (dcMaxConcurrentChildren cfg)
    childTimeout = max minChildTimeoutSeconds $
                     fromMaybe defaultChildTimeoutSeconds (dcChildTimeoutSeconds cfg)
    rawDepth = fromMaybe defaultMaxSpawnDepth (dcMaxSpawnDepth cfg)
    maxDepth = max minSpawnDepth (min maxSpawnDepthCap rawDepth)
    orchEnabled = fromMaybe True (dcOrchestratorEnabled cfg)

fromFileConfig :: Maybe ConfigFile.DelegationFileConfig -> DelegationConfig
fromFileConfig Nothing = defaultDelegationConfig
fromFileConfig (Just dfc) = DelegationConfig
  { dcMaxConcurrentChildren = ConfigFile.dfcMaxConcurrentChildren dfc
  , dcChildTimeoutSeconds   = ConfigFile.dfcChildTimeoutSeconds dfc
  , dcMaxSpawnDepth          = ConfigFile.dfcMaxSpawnDepth dfc
  , dcOrchestratorEnabled    = ConfigFile.dfcOrchestratorEnabled dfc
  , dcProvider               = ConfigFile.dfcProvider dfc
  , dcModel                  = ConfigFile.dfcModel dfc
  , dcBaseUrl                 = ConfigFile.dfcBaseUrl dfc
  , dcApiKey                  = ConfigFile.dfcApiKey dfc
  , dcApiMode                 = ConfigFile.dfcApiMode dfc
  , dcSubagentAutoApprove    = ConfigFile.dfcSubagentAutoApprove dfc
  }

newtype SubagentId = SubagentId { unSubagentId :: Text }
  deriving stock (Eq, Ord, Show)

mkSubagentId :: Text -> IO SubagentId
mkSubagentId defIdText = do
  suffix <- randomRIO (0 :: Int, 0xFFFFFFFF)
  pure (SubagentId (defIdText <> "-" <> showHexI32 suffix))

subagentIdText :: SubagentId -> Text
subagentIdText (SubagentId t) = t

showHexI32 :: Int -> Text
showHexI32 n = T.justifyRight 8 '0' (T.pack (go n))
  where
    go x
      | x <= 0    = "0"
      | otherwise = loop x ""
    loop y acc
      | y == 0    = acc
      | otherwise = let (q, r) = y `divMod` 16
                        c = if r < 10 then toEnum (r + fromEnum '0')
                                      else toEnum (r - 10 + fromEnum 'a')
                    in loop q (c : acc)

data RepoSpec = RepoSpec
  { rsUrl    :: !Text
  , rsBranch :: !(Maybe Text)
  } deriving stock (Eq, Show)

data ChildTask = ChildTask
  { ctDefId   :: !Text
  , ctGoal    :: !Text
  , ctContext :: !(Maybe Text)
  , ctRole    :: !(Maybe Text)
  , ctIsolateWorkdir :: !Bool
  , ctRepo :: !(Maybe RepoSpec)
  , ctDescription :: !(Maybe Text)
  , ctNotify :: !Bool
  } deriving stock (Eq, Show)

data ChildExitReason
  = CerCompleted
  | CerMaxIterations
  | CerTimeout
  | CerInterrupted
  | CerError
  deriving stock (Eq, Show)

data ChildStatus
  = CsCompleted
  | CsFailed
  | CsTimeout
  | CsInterrupted
  | CsError
  deriving stock (Eq, Show)

data ToolTraceEntry = ToolTraceEntry
  { tteTool        :: !Text
  , tteArgsBytes   :: !Int
  , tteResultBytes :: !Int
  , tteIsError     :: !Bool
  } deriving stock (Eq, Show)

instance ToJSON ToolTraceEntry where
  toJSON t = object
    [ "tool"         .= tteTool t
    , "args_bytes"   .= tteArgsBytes t
    , "result_bytes" .= tteResultBytes t
    , "is_error"     .= tteIsError t
    ]

data ChildProviderInfo = ChildProviderInfo
  { cpiLabel :: !Text
  , cpiModel :: !(Maybe Text)
  , cpiHost  :: !(Maybe Text)
  } deriving stock (Eq, Show)
renderChildProviderInfo :: ChildProviderInfo -> Text
renderChildProviderInfo cpi =
  T.intercalate " "
    ( providerPart
    : [ "model=" <> m | Just m <- [cpiModel cpi], not (T.null m) ] )
  where
    label = cpiLabel cpi
    providerPart
      | T.null label = ""
      | otherwise = case cpiHost cpi of
          Just h | not (T.null h) -> "provider=" <> label <> "@" <> h
          _                       -> "provider=" <> label

-- | Extract the non-secret HOST (@host@ or @host:port@) from a base URL.
-- Deliberately drops the scheme, path, query, and any userinfo, so an API key
-- embedded in a URL can never reach a transcript via this route. A URL the
-- parser cannot make sense of yields 'Nothing' rather than echoing the raw
-- string (that string is exactly what we must not leak).
endpointHostOf :: Text -> Maybe Text
endpointHostOf raw
  | T.null stripped = Nothing
  | not hasScheme   = Nothing
  | otherwise =
      let (authority, _path) = T.break (`elem` ['/', '?', '#']) afterScheme
          hostPort = snd (T.breakOnEnd "@" authority)
      in if T.null hostPort then Nothing else Just hostPort
  where
    stripped = T.strip raw
    (_, afterScheme') = T.breakOn "://" stripped
    hasScheme = not (T.null afterScheme')
    afterScheme = T.drop 3 afterScheme'

data ChildResult = ChildResult
  { crTaskIndex       :: !Int
  , crStatus          :: !ChildStatus
  , crSummary         :: !(Maybe Text)
  , crExitReason      :: !ChildExitReason
  , crDurationSeconds :: !Double
  , crSubagentId      :: !SubagentId
  , crTokensInput     :: !Int
  , crTokensOutput    :: !Int
  , crToolTrace       :: ![ToolTraceEntry]
  , crError           :: !(Maybe Text)
  , crFilesRead       :: ![Text]
  , crFilesWritten    :: ![Text]
  , crChildSession    :: !(Maybe SessionId)
  , crProvider        :: !(Maybe ChildProviderInfo)
  } deriving stock (Eq, Show)

instance ToJSON ChildResult where
  toJSON r = object
    [ "task_index"       .= crTaskIndex r
    , "subagent_id"      .= subagentIdText (crSubagentId r)
    , "status"           .= T.pack (show (crStatus r))
    , "summary"          .= crSummary r
    , "exit_reason"      .= T.pack (show (crExitReason r))
    , "duration_seconds" .= crDurationSeconds r
    , "tokens_input"     .= crTokensInput r
    , "tokens_output"    .= crTokensOutput r
    , "tool_trace"       .= crToolTrace r
    , "error"            .= crError r
    , "files_read"       .= crFilesRead r
    , "files_written"    .= crFilesWritten r
    , "child_session"    .= fmap sessionIdText (crChildSession r)
    , "provider"         .= (cpiLabel <$> crProvider r)
    , "model"            .= (cpiModel =<< crProvider r)
    , "endpoint_host"    .= (cpiHost =<< crProvider r)
    ]

type AgentWorkerBuilder
  =  AgentDef
  -> SessionId
  -> ChildTask
  -> ChildRunHooks
  -> IO ChildWorkerOutcome

data ChildRunHooks = ChildRunHooks
  { crhToolTrace    :: IORef [ToolTraceEntry]
  , crhFilesRead    :: IORef [Text]
  , crhFilesWritten :: IORef [Text]
  , crhInterrupted  :: IORef Bool
  , crhProvider     :: IORef (Maybe ChildProviderInfo)
  }

errorFromOutcome :: ChildWorkerOutcome -> Maybe Text
errorFromOutcome o = case cwoExitReason o of
  CerError -> cwoSummary o
  _        -> Nothing

data ChildWorkerOutcome = ChildWorkerOutcome
  { cwoSummary      :: !(Maybe Text)
  , cwoExitReason   :: !ChildExitReason
  , cwoTokensInput  :: !Int
  , cwoTokensOutput :: !Int
  , cwoChildSession :: !(Maybe SessionId)
  }

newtype SpawnPauseFlag = SpawnPauseFlag (TVar Bool)

newSpawnPauseFlag :: IO SpawnPauseFlag
newSpawnPauseFlag = SpawnPauseFlag <$> newTVarIO False

setSpawnPaused :: SpawnPauseFlag -> Bool -> IO Bool
setSpawnPaused (SpawnPauseFlag tv) paused = do
  atomically (writeTVar tv paused)
  pure paused

isSpawnPaused :: SpawnPauseFlag -> IO Bool
isSpawnPaused (SpawnPauseFlag tv) = readTVarIO tv

newtype ParentActivity = ParentActivity (MVar ())

newParentActivity :: IO ParentActivity
newParentActivity = ParentActivity <$> newMVar ()

touchParentActivity :: ParentActivity -> IO ()
touchParentActivity (ParentActivity mv) =
  void (tryPutMVar mv () >> tryTakeMVar mv)

data DelegateInput
  = DiSingle !ChildTask
  | DiBatch ![ChildTask]

data SpawnInfo = SpawnInfo
  { siSubagentId   :: !SubagentId
  , siChildSession :: !SessionId
  , siTaskIndex    :: !Int
  } deriving stock (Eq, Show)

type AgentCompletionCallback = ChildResult -> IO ()

type SpawnCallback = SubagentId -> AgentDef -> SessionId -> ThreadId -> IO ()

runDelegate
  :: DelegationConfig
  -> SpawnPauseFlag
  -> Maybe ParentActivity
  -> Int
  -> DelegateInput
  -> (ChildTask -> IO (Either Text (AgentDef, AgentWorkerBuilder, SessionId)))
  -> IO (Either Text [ChildResult])
runDelegate cfg pauseFlag mParentActivity parentDepth input resolveTask = do
  paused <- isSpawnPaused pauseFlag
  if paused
    then pure (Left "Delegation spawning is paused. Clear the pause via the TUI or the AGENT_INTERRUPT RPC before retrying.")
    else do
      let (maxConc, childTimeout, maxDepth, _orchEnabled) = resolveDelegationConfig cfg
      if parentDepth >= maxDepth
        then pure (Left ("Delegation depth limit reached (depth=" <> T.pack (show parentDepth)
                          <> ", max_spawn_depth=" <> T.pack (show maxDepth)
                          <> "). Raise delegation.max_spawn_depth in config.toml if deeper nesting is required (cap: "
                          <> T.pack (show maxSpawnDepthCap) <> ")."))
        else do
          tasks <- case input of
            DiSingle t -> pure [t]
            DiBatch ts -> pure ts
          if null tasks
            then pure (Left "No tasks provided.")
            else do
              when (length tasks > maxConc) $
                pure ()
              runBatch maxConc childTimeout tasks
  where
    runBatch :: Int -> Double -> [ChildTask] -> IO (Either Text [ChildResult])
    runBatch maxConc childTimeout tasks =
      case tasks of
        [t] -> do
          r <- runOne 0 t childTimeout
          pure (Right [r])
        _   -> do
          sem <- newTVarIO maxConc
          mvars <- forM (zip [0 ..] tasks) $ \(idx, task) -> do
            resMVar <- newEmptyMVar
            void (forkIO $
              bracketSem sem $
                runOne idx task childTimeout >>= putMVar resMVar)
            pure resMVar
          results <- forM mvars readMVar
          pure (Right results)

    bracketSem :: TVar Int -> IO a -> IO a
    bracketSem sem act = bracket acquire release (const act)
      where
        acquire = atomically $ do
          n <- readTVar sem
          if n > 0
            then writeTVar sem (n - 1)
            else retry
        release _ = atomically (modifyTVar' sem (+1))

    runOne :: Int -> ChildTask -> Double -> IO ChildResult
    runOne idx task childTimeout = do
      subagentId <- mkSubagentId (ctDefId task)
      let micros = round (childTimeout * 1000000) :: Int
      start <- getCurrentTime
      traceRef     <- newIORef []
      readRef     <- newIORef []
      writtenRef  <- newIORef []
      interruptedRef <- newIORef False
      providerRef <- newIORef (Nothing :: Maybe ChildProviderInfo)
      let hooks = ChildRunHooks traceRef readRef writtenRef interruptedRef providerRef
      mRes <- resolveTask task >>= \case
        Left err -> pure (Left err)
        Right (def, worker, childSid) -> do
          let runWithCatch =
                catchChildSync (worker def childSid task hooks) $ \e ->
                                       pure (ChildWorkerOutcome
                                         (Just (T.pack (show (e :: SomeException))))
                                         CerError 0 0 (Just childSid))
          mOutcome <- withHeartbeat mParentActivity heartbeatTickMicros $
                      runChildWithTimeout micros runWithCatch
          pure (maybe (Left "timeout") Right mOutcome)
      end <- getCurrentTime
      let dur = realToFrac (end `diffUTCTime` start) :: Double
      case mRes of
        Left err -> do
          providerInfo <- readIORef providerRef
          pure (ChildResult
                  { crTaskIndex = idx
                  , crStatus = if err == "timeout" then CsTimeout else CsError
                  , crSummary = Nothing
                  , crExitReason = if err == "timeout" then CerTimeout else CerError
                  , crDurationSeconds = dur
                  , crSubagentId = subagentId
                  , crTokensInput = 0
                  , crTokensOutput = 0
                  , crToolTrace = []
                  , crError = Just (if err == "timeout"
                                      then "Subagent timed out after " <> T.pack (show childTimeout) <> "s."
                                      else err)
                  , crFilesRead = []
                  , crFilesWritten = []
                  , crChildSession = Nothing
                  , crProvider = providerInfo
                  })
        Right outcome -> do
          traceList <- readIORef traceRef
          filesRead <- readIORef readRef
          filesWritten <- readIORef writtenRef
          providerInfo <- readIORef providerRef
          pure (ChildResult
                  { crTaskIndex = idx
                  , crStatus = childStatusFor (cwoExitReason outcome)
                  , crSummary = cwoSummary outcome
                  , crExitReason = cwoExitReason outcome
                  , crDurationSeconds = dur
                  , crSubagentId = subagentId
                  , crTokensInput = cwoTokensInput outcome
                  , crTokensOutput = cwoTokensOutput outcome
                  , crToolTrace = reverse traceList
                  , crError = errorFromOutcome outcome
                  , crFilesRead = reverse filesRead
                  , crFilesWritten = reverse filesWritten
                  , crChildSession = cwoChildSession outcome
                  , crProvider = providerInfo
                   })

runDelegateAsync
  :: DelegationConfig
  -> SpawnPauseFlag
  -> Maybe ParentActivity
  -> Int
  -> DelegateInput
  -> (ChildTask -> IO (Either Text (AgentDef, AgentWorkerBuilder)))
  -> AgentCompletionCallback
  -> SpawnCallback
  -> IO SessionId
  -> (ChildResult -> IO ())
  -> IO (Either Text [SpawnInfo])
runDelegateAsync cfg pauseFlag mParentActivity parentDepth input resolveTask callback spawnCallback mintSession settle = do
  paused <- isSpawnPaused pauseFlag
  if paused
    then pure (Left "Delegation spawning is paused. Clear the pause via the TUI or the AGENT_INTERRUPT RPC before retrying.")
    else do
      let (maxConc, childTimeout, maxDepth, _orchEnabled) = resolveDelegationConfig cfg
      if parentDepth >= maxDepth
        then pure (Left ("Delegation depth limit reached (depth=" <> T.pack (show parentDepth)
                          <> ", max_spawn_depth=" <> T.pack (show maxDepth)
                          <> "). Raise delegation.max_spawn_depth in config.toml if deeper nesting is required (cap: "
                          <> T.pack (show maxSpawnDepthCap) <> ")."))
        else do
          tasks <- case input of
            DiSingle t -> pure [t]
            DiBatch ts -> pure ts
          if null tasks
            then pure (Left "No tasks provided.")
            else do
              spawnInfos <- runBatchAsync maxConc childTimeout tasks
              pure (Right spawnInfos)
  where
    runBatchAsync :: Int -> Double -> [ChildTask] -> IO [SpawnInfo]
    runBatchAsync maxConc childTimeout tasks =
      case tasks of
        [t] -> do
          si <- spawnOne 0 t childTimeout Nothing
          pure [si]
        _   -> do
          sem <- newTVarIO maxConc
          forM (zip [0 ..] tasks) $ \(idx, task) -> do
            spawnOne idx task childTimeout (Just sem)

    spawnOne :: Int -> ChildTask -> Double -> Maybe (TVar Int) -> IO SpawnInfo
    spawnOne idx task childTimeout mSem = do
      subagentId <- mkSubagentId (ctDefId task)
      let micros = round (childTimeout * 1000000) :: Int
          mkChild :: IO SpawnInfo
          mkChild = do
            childSid <- mintSession
            start <- getCurrentTime
            traceRef     <- newIORef []
            readRef     <- newIORef []
            writtenRef  <- newIORef []
            interruptedRef <- newIORef False
            providerRef <- newIORef (Nothing :: Maybe ChildProviderInfo)
            let hooks = ChildRunHooks traceRef readRef writtenRef interruptedRef providerRef
            mResolve <- resolveTask task
            case mResolve of
              Left err -> do
                end <- getCurrentTime
                let dur = realToFrac (end `diffUTCTime` start) :: Double
                    result = mkErrorResult idx subagentId dur err Nothing
                void (forkIO (settle result >> callback result))
              Right (def, worker) -> do
                globalLogIO DebugS (ls ("[idle-diag] about to fork child worker: subagent=" <> subagentIdText subagentId
                  <> " childSid=" <> sessionIdText childSid))
                void $ forkIO $ do
                  tid <- myThreadId
                  globalLogIO DebugS (ls ("[idle-diag] forked thread started, calling spawnCallback: subagent=" <> subagentIdText subagentId))
                  spawnCallback subagentId def childSid tid
                  globalLogIO DebugS (ls ("[idle-diag] spawnCallback completed, starting worker: subagent=" <> subagentIdText subagentId))
                  case mSem of
                    Nothing -> runWorker idx task childTimeout subagentId childSid micros start traceRef readRef writtenRef def worker hooks
                    Just sem -> bracketSem sem $
                      runWorker idx task childTimeout subagentId childSid micros start traceRef readRef writtenRef def worker hooks
            pure (SpawnInfo subagentId childSid idx)
      case mSem of
        Nothing -> mkChild
        Just sem -> bracketSem sem mkChild

    runWorker :: Int -> ChildTask -> Double -> SubagentId -> SessionId -> Int
             -> UTCTime -> IORef [ToolTraceEntry] -> IORef [Text] -> IORef [Text]
             -> AgentDef -> AgentWorkerBuilder -> ChildRunHooks -> IO ()
    runWorker idx task childTimeout subagentId childSid micros start traceRef readRef writtenRef def worker hooks = do
      let runWithCatch =
            catchChildSync (worker def childSid task hooks) $ \e ->
                                   pure (ChildWorkerOutcome
                                     (Just (T.pack (show (e :: SomeException))))
                                     CerError 0 0 (Just childSid))
      mOutcome <- withHeartbeat mParentActivity heartbeatTickMicros $
                  runChildWithTimeout micros runWithCatch
      end <- getCurrentTime
      let dur = realToFrac (end `diffUTCTime` start) :: Double
      case mOutcome of
        Nothing -> do
          let result = mkTimeoutResult idx subagentId dur childSid childTimeout
          callback result
        Just outcome -> do
          traceList <- readIORef traceRef
          filesRead <- readIORef readRef
          filesWritten <- readIORef writtenRef
          providerInfo <- readIORef (crhProvider hooks)
          let result = ChildResult
                { crTaskIndex = idx
                , crStatus = childStatusFor (cwoExitReason outcome)
                , crSummary = cwoSummary outcome
                , crExitReason = cwoExitReason outcome
                , crDurationSeconds = dur
                , crSubagentId = subagentId
                , crTokensInput = cwoTokensInput outcome
                , crTokensOutput = cwoTokensOutput outcome
                , crToolTrace = reverse traceList
                , crError = errorFromOutcome outcome
                , crFilesRead = reverse filesRead
                , crFilesWritten = reverse filesWritten
                , crChildSession = cwoChildSession outcome
                , crProvider = providerInfo
                }
          settle result
          callback result

    bracketSem :: TVar Int -> IO a -> IO a
    bracketSem sem act = bracket acquire release (const act)
      where
        acquire = atomically $ do
          n <- readTVar sem
          if n > 0
            then writeTVar sem (n - 1)
            else retry
        release _ = atomically (modifyTVar' sem (+1))

mkErrorResult :: Int -> SubagentId -> Double -> Text -> Maybe SessionId -> ChildResult
mkErrorResult idx sid dur err mChildSession = ChildResult
  { crTaskIndex = idx
  , crStatus = CsError
  , crSummary = Nothing
  , crExitReason = CerError
  , crDurationSeconds = dur
  , crSubagentId = sid
  , crTokensInput = 0
  , crTokensOutput = 0
  , crToolTrace = []
  , crError = Just err
  , crFilesRead = []
  , crFilesWritten = []
  , crChildSession = mChildSession
  , crProvider = Nothing
  }

mkTimeoutResult :: Int -> SubagentId -> Double -> SessionId -> Double -> ChildResult
mkTimeoutResult idx sid dur childSid childTimeout = ChildResult
  { crTaskIndex = idx
  , crStatus = CsTimeout
  , crSummary = Nothing
  , crExitReason = CerTimeout
  , crDurationSeconds = dur
  , crSubagentId = sid
  , crTokensInput = 0
  , crTokensOutput = 0
  , crToolTrace = []
  , crError = Just ("Subagent timed out after " <> T.pack (show childTimeout) <> "s.")
  , crFilesRead = []
  , crFilesWritten = []
  , crChildSession = Just childSid
  , crProvider = Nothing
  }

childStatusFor :: ChildExitReason -> ChildStatus
childStatusFor = \case
  CerCompleted    -> CsCompleted
  CerMaxIterations -> CsFailed
  CerTimeout      -> CsTimeout
  CerInterrupted  -> CsInterrupted
  CerError        -> CsError

heartbeatTickMicros :: Int
heartbeatTickMicros = 30000000

heartbeatLoop :: Maybe ParentActivity -> MVar () -> Int -> IO ()
heartbeatLoop mParentActivity stopRef tickMicros = loop
  where
    loop = do
      stop <- tryTakeMVar stopRef
      case stop of
        Just ()  -> pure ()
        Nothing  -> do
          for_ mParentActivity touchParentActivity
          threadDelay tickMicros
          loop
