{-# LANGUAGE OverloadedStrings #-}
module Seal.Cron.Scheduler
  ( CronScheduler (..)
  , startCronScheduler
  , tick
  , untilNextTick
  , tickMargin
  , cronSpawnBlocklist
  , defaultTickInterval
  , defaultMaxConcurrent
  , maxConsecutiveFailures
  , applyRunOutcome
  , markRunning
  , isRunActive
  , cronStaleAfterSeconds
  , reconcileStaleRuns
  , checkAutoDisable
  ) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.STM (TVar, readTVarIO)
import Control.Monad (unless, void, when)
import Data.Maybe (fromMaybe)
import Data.Int (Int64)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime, diffUTCTime, getCurrentTime)
import Data.Time.Clock.POSIX (utcTimeToPOSIXSeconds)
import Seal.Core.Types (OpName (..))
import Seal.Core.Types qualified as SCT (sessionIdText)
import Seal.Cron.Types
import Seal.Cron.Store
import Seal.ISA.Ops.Cron (CronFireDelegate)

cronSpawnBlocklist :: Set OpName
cronSpawnBlocklist = Set.fromList
  [ OpName "CRON_MANAGE"
  , OpName "SECRET_MANAGE"
  , OpName "AGENT_MANAGE"
  , OpName "AGENT_DEF_MANAGE"
  ]

defaultTickInterval :: Int
defaultTickInterval = 60

defaultMaxConcurrent :: Int
defaultMaxConcurrent = 5

maxConsecutiveFailures :: Int
maxConsecutiveFailures = 5

data CronScheduler = CronScheduler
  { csStore         :: CronStore
  , csFireDelegate  :: CronFireDelegate
  , csClock         :: IO UTCTime
  , csTickInterval  :: Int
  , csStopSignal    :: TVar Bool
  , csMaxConcurrent :: Int
  , csNotifyHuman   :: Text -> IO ()
  }

startCronScheduler :: CronScheduler -> IO ()
startCronScheduler scheduler = do
  stop <- readTVarIO (csStopSignal scheduler)
  unless stop $ do
    tick scheduler
    now <- getCurrentTime
    threadDelay (untilNextTick (csTickInterval scheduler) now)
    startCronScheduler scheduler

tickMargin :: Int
tickMargin = 50_000

untilNextTick :: Int -> UTCTime -> Int
untilNextTick interval now =
  let period = toInteger (max 1 interval) * 1_000_000
      micros = floor (utcTimeToPOSIXSeconds now * 1_000_000) :: Integer
  in fromInteger (period - micros `mod` period) + tickMargin

tick :: CronScheduler -> IO ()
tick scheduler = do
  now <- csClock scheduler
  jobs <- csList (csStore scheduler) True
  mapM_ (fireIfDue scheduler now) jobs

fireIfDue :: CronScheduler -> UTCTime -> CronJob -> IO ()
fireIfDue scheduler now job = do
  let refTime = fromMaybe (cjCreatedAt job) (cjLastFire job)
  mNextFire <- computeNextFire (cjSchedule job) (cjTimezone job) refTime
  case mNextFire of
    Nothing -> pure ()
    Just nextFire
      | nextFire > now -> pure ()
      | otherwise -> do
          runs <- csListRuns (csStore scheduler) (cjId job) 1
          case runs of
            (r:_) | isRunActive now r -> pure ()
            _ -> do
              activeCount <- countActiveRuns scheduler now
              when (activeCount < csMaxConcurrent scheduler) $ do
                fireJob scheduler now job

countActiveRuns :: CronScheduler -> UTCTime -> IO Int
countActiveRuns scheduler now = do
  allJobs <- csList (csStore scheduler) True
  activeRuns <- mapM countJobActive allJobs
  pure (sum activeRuns)
  where
    countJobActive job = do
      runs <- csListRuns (csStore scheduler) (cjId job) 10
      pure (length (filter (isRunActive now) runs))

fireJob :: CronScheduler -> UTCTime -> CronJob -> IO ()
fireJob scheduler now job = do
  let jid = cjId job
  let pendingRun = CronRun
        { crJobId = jid
        , crSessionId = ""
        , crStartedAt = now
        , crEndedAt = Nothing
        , crStatus = CrPending
        , crError = Nothing
        }
  csRecordRun (csStore scheduler) jid pendingRun
  eResult <- csFireDelegate scheduler job
  case eResult of
    Left err -> do
      csUpdateRun (csStore scheduler) jid
        (applyRunOutcome now (Left err))
      checkAutoDisable (csStore scheduler) (csNotifyHuman scheduler) now job
    Right sessionId -> do
      csUpdateRun (csStore scheduler) jid
        (markRunning (SCT.sessionIdText sessionId) now)
      updateJobAfterFire scheduler now job
      when (cjOneShot job) $ do
        now' <- csClock scheduler
        void $ csModify (csStore scheduler) jid $ \j -> j { cjEnabled = False, cjUpdatedAt = now' }

isRunActive :: UTCTime -> CronRun -> Bool
isRunActive now r =
  (crStatus r == CrPending || crStatus r == CrRunning)
    && diffUTCTime now (crStartedAt r) < fromIntegral cronStaleAfterSeconds

cronStaleAfterSeconds :: Int64
cronStaleAfterSeconds = 6 * 60 * 60

applyRunOutcome :: UTCTime -> Either Text () -> CronRun -> CronRun
applyRunOutcome now outcome r
  | isTerminal (crStatus r) = r
  | otherwise = case outcome of
      Right () -> r { crStatus = CrCompleted, crEndedAt = Just now }
      Left e   -> r { crStatus = CrFailed, crEndedAt = Just now, crError = Just e }

-- | Stamp the session id and move @Pending -> Running@. Leaves a terminal row
-- alone: a completion can arrive before the delegate returns, and the late
-- "Running" write must not overwrite it.
markRunning :: Text -> UTCTime -> CronRun -> CronRun
markRunning sid _now r
  | isTerminal (crStatus r) = r
  | otherwise = r { crSessionId = sid, crStatus = CrRunning }

isTerminal :: CronRunStatus -> Bool
isTerminal CrCompleted = True
isTerminal CrFailed    = True
isTerminal _           = False

reconcileStaleRuns :: CronStore -> UTCTime -> IO Int
reconcileStaleRuns store now = do
  jobs <- csList store False
  counts <- mapM (reconcileJob store now) jobs
  pure (sum counts)

reconcileJob :: CronStore -> UTCTime -> CronJob -> IO Int
reconcileJob store now job = do
  runs <- csListRuns store (cjId job) maxRetainedRuns
  let stale = length (filter isStillActive runs)
  when (stale > 0) $
    csUpdateRun store (cjId job) (applyRunOutcome now (Left reconcileMessage))
  pure stale
  where
    isStillActive r = crStatus r == CrPending || crStatus r == CrRunning

maxRetainedRuns :: Int
maxRetainedRuns = 100

reconcileMessage :: Text
reconcileMessage =
  "reconciled at startup: run did not complete before the previous process exited"

updateJobAfterFire :: CronScheduler -> UTCTime -> CronJob -> IO ()
updateJobAfterFire scheduler now job =
  void $ csModify (csStore scheduler) (cjId job) $ \j -> j
    { cjLastFire = Just now
    , cjRunCount = cjRunCount j + 1
    , cjUpdatedAt = now
    }

checkAutoDisable :: CronStore -> (Text -> IO ()) -> UTCTime -> CronJob -> IO ()
checkAutoDisable store notifyHuman now job = do
  runs <- csListRuns store (cjId job) maxConsecutiveFailures
  let recentFailures = length (filter (\r -> crStatus r == CrFailed) runs)
  when (recentFailures >= maxConsecutiveFailures) $ do
    void $ csModify store (cjId job) $ \j -> j
      { cjEnabled = False
      , cjUpdatedAt = now
      , cjConsecutiveFailures = recentFailures
      }
    notifyHuman
      ("cron job '" <> cjName job <> "' (id: " <> cronJobIdText (cjId job)
       <> ") auto-disabled after " <> T.pack (show maxConsecutiveFailures) <> " consecutive failures")
