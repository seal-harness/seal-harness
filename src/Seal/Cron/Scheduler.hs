{-# LANGUAGE OverloadedStrings #-}
-- | The cron scheduler: a background thread that ticks at a configurable
-- interval, checks for due jobs, and fires them via a 'CronFireDelegate'.
-- Includes anti-runaway blocklist, overlap protection, max concurrent runs,
-- error handling (backoff + auto-disable), and one-shot auto-disable.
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
  , fireNow
  , fireGuarded
  , cronGuardsPass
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

-- | Opcodes removed from cron-spawned session registries.
-- These are removed via 'filterBlocklistedWith' (ops-list removal, not
-- catalog hiding) so 'lookupOp' returns 'Nothing' for them.
cronSpawnBlocklist :: Set OpName
cronSpawnBlocklist = Set.fromList
  [ OpName "CRON_MANAGE"
  , OpName "SECRET_MANAGE"
  , OpName "AGENT_MANAGE"
  , OpName "AGENT_DEF_MANAGE"
  ]

-- | Default tick interval in seconds (60s).
defaultTickInterval :: Int
defaultTickInterval = 60

-- | Default max concurrent cron runs.
defaultMaxConcurrent :: Int
defaultMaxConcurrent = 5

-- | Max consecutive failures before auto-disable.
maxConsecutiveFailures :: Int
maxConsecutiveFailures = 5

-- | The scheduler configuration. The 'csFireDelegate' fires a job and
-- returns the spawned session id. The 'csNotifyHuman' callback is used
-- for SHOW_HUMAN notifications (e.g. auto-disable after failures).
-- The 'csClock' is injectable for deterministic testing.
data CronScheduler = CronScheduler
  { csStore         :: CronStore
  , csFireDelegate  :: CronFireDelegate
  , csClock         :: IO UTCTime
  , csTickInterval  :: Int               -- ^ seconds
  , csStopSignal    :: TVar Bool
  , csMaxConcurrent :: Int
  , csNotifyHuman   :: Text -> IO ()     -- ^ SHOW_HUMAN callback
  }

-- | Run the cron scheduler: tick, check for due jobs and fire them, then
-- sleep until just after the next whole 'csTickInterval' (counted from the
-- epoch, so whole minutes for the default), when schedules fall due. Runs
-- until the stop signal is set; the caller forks it.
startCronScheduler :: CronScheduler -> IO ()
startCronScheduler scheduler = do
  stop <- readTVarIO (csStopSignal scheduler)
  unless stop $ do
    tick scheduler
    now <- getCurrentTime
    threadDelay (untilNextTick (csTickInterval scheduler) now)
    startCronScheduler scheduler

-- | How long after a whole interval the scheduler wakes, in microseconds, so
-- the clock it reads then is past the moment a schedule fell due.
tickMargin :: Int
tickMargin = 50_000

-- | Microseconds from @now@ until 'tickMargin' after the next whole
-- @interval@ seconds since the epoch. On a whole interval it is a full one.
untilNextTick :: Int -> UTCTime -> Int
untilNextTick interval now =
  let period = toInteger (max 1 interval) * 1_000_000
      micros = floor (utcTimeToPOSIXSeconds now * 1_000_000) :: Integer
  in fromInteger (period - micros `mod` period) + tickMargin

-- | One tick: check for due jobs and fire them.
tick :: CronScheduler -> IO ()
tick scheduler = do
  now <- csClock scheduler
  jobs <- csList (csStore scheduler) True  -- enabled only
  mapM_ (fireIfDue scheduler now) jobs

-- | Fire a job if it's due (next_fire <= now). The next fire time is computed
-- from the job's last fire time (or creation time if never fired), not from
-- @now@ — this is the standard cron pattern: "the scheduled time for the next
-- run has arrived." Computing from @now@ would always return a future time
-- (the next minute boundary after now), so no job would ever be due.
--
-- The overlap and concurrency guards live in 'fireGuarded', so the clock and
-- @CRON_MANAGE trigger@ (a program schedule fires "exactly as the clock
-- would") cannot drift apart (design D4).
fireIfDue :: CronScheduler -> UTCTime -> CronJob -> IO ()
fireIfDue scheduler now job = do
  let refTime = fromMaybe (cjCreatedAt job) (cjLastFire job)
  mNextFire <- computeNextFire (cjSchedule job) (cjTimezone job) refTime
  case mNextFire of
    Nothing -> pure ()
    Just nextFire
      | nextFire > now -> pure ()  -- next scheduled fire is still in the future
      | otherwise -> void (fireGuarded (csStore scheduler) (csMaxConcurrent scheduler)
                              (csFireDelegate scheduler) (csNotifyHuman scheduler)
                              now job)

-- | Do the overlap check and the concurrency budget allow this job to fire at
-- @now@? Pure in the store's contents, so tick and trigger share it.
--
-- * overlap: the newest row is still active ('isRunActive');
-- * budget: fewer than @budget@ runs are active across every enabled job.
--
-- @budget@ is the caller's: the scheduler passes 'csMaxConcurrent' and
-- @CRON_MANAGE trigger@ passes 'defaultMaxConcurrent' (the value @seal serve@
-- actually uses), so the two paths cannot disagree.
cronGuardsPass :: CronStore -> Int -> UTCTime -> CronJob -> IO Bool
cronGuardsPass store budget now job = do
  runs <- csListRuns store (cjId job) 1
  case runs of
    (r:_) | isRunActive now r -> pure False  -- overlap, skip
    _ -> do
      activeCount <- countActiveRuns store now
      pure (activeCount < budget)

-- | Count currently active runs (Pending or Running) across all enabled jobs.
countActiveRuns :: CronStore -> UTCTime -> IO Int
countActiveRuns store now = do
  allJobs <- csList store True
  activeRuns <- mapM countJobActive allJobs
  pure (sum activeRuns)
  where
    countJobActive job = do
      runs <- csListRuns store (cjId job) 10
      pure (length (filter (isRunActive now) runs))

-- | Check the guards, then fire. The guard check is inside, not a caller
-- precondition, so no caller can skip it.
fireGuarded
  :: CronStore
  -> Int
  -> CronFireDelegate
  -> (Text -> IO ())
  -> UTCTime
  -> CronJob
  -> IO (Either Text CronFireOutcome)
fireGuarded store budget fire notifyHuman now job = do
  ok <- cronGuardsPass store budget now job
  if ok
    then fireNow store fire notifyHuman now job
    else pure (Left "skipped: a run is still in flight, or the run limit is reached")

-- | Fire a single job: record a Pending run, call the fire delegate, update
-- the run row and the job's counters.
--
-- Both outcomes of a successful fire stamp the row Running (a session to
-- watch, or a program that is running — the row keeps the overlap protection
-- and the concurrency budget working for a program run too). A failure moves
-- the row to Failed and runs 'checkAutoDisable'.
--
-- A program schedule advances @cjLastFire@/@cjRunCount@ on a failed fire as
-- well (design D4, an accepted divergence from a message schedule): a failing
-- program is the normal case, and not advancing would fire it again on the
-- very next tick, burning the five-failure budget in five minutes instead of
-- five scheduled runs.
fireNow
  :: CronStore
  -> CronFireDelegate
  -> (Text -> IO ())
  -> UTCTime
  -> CronJob
  -> IO (Either Text CronFireOutcome)
fireNow store fire notifyHuman now job = do
  let jid = cjId job
  -- Record a Pending run
  let pendingRun = CronRun
        { crJobId = jid
        , crSessionId = ""
        , crStartedAt = now
        , crEndedAt = Nothing
        , crStatus = CrPending
        , crError = Nothing
        , crOutput = Nothing
        , crOutputChars = Nothing
        }
  -- Persist the run BEFORE firing. The dispatcher's ACK-before-execute
  -- principle applies here for the same reason: a completion callback can
  -- arrive as soon as the turn starts, and it can only update a row that
  -- already exists. (The original code only wrote a row after the delegate
  -- returned, so a fast turn's completion matched nothing and the job wedged.)
  csRecordRun store jid pendingRun
  -- Fire the job
  eResult <- fire job now
  case eResult of
    Left err -> do
      -- Fire failed: move the pending row to Failed
      csUpdateRun store jid
        (applyRunOutcome now (Left err))
      -- A program schedule counts a failed fire as a run (design D4).
      when (isProgramJob job) $ updateJobAfterFire store now job
      -- Check consecutive failures for auto-disable
      checkAutoDisable store notifyHuman now job
      pure (Left err)
    Right outcome -> do
      -- Fire succeeded: stamp the session id (empty for a program) and move
      -- Pending -> Running. If a completion already landed, markRunning leaves
      -- the terminal row alone (terminal rows are never regressed).
      let sid = case outcome of
            CronSessionStarted s -> SCT.sessionIdText s
            CronProgramStarted   -> ""
      csUpdateRun store jid (markRunning sid now)
      -- Update job's lastFire and runCount
      updateJobAfterFire store now job
      -- One-shot auto-disable: only on a fire that actually started
      when (cjOneShot job) $
        void $ csModify store jid $ \j -> j { cjEnabled = False, cjUpdatedAt = now }
      pure (Right outcome)

-- | Is this job a program schedule? (A program run has no session, and its
-- counters advance on a failed fire too.)
isProgramJob :: CronJob -> Bool
isProgramJob job = case cjTask job of
  CtProgram _ -> True
  CtMessage _ -> False

-- | Is this run still occupying a concurrency slot at @now@?
--
-- A run counts as active only while it is genuinely in flight. Two things make
-- that false: a terminal status, and a run older than 'cronStaleAfterSeconds'
-- (whose completion callback was lost, or which belonged to a process that
-- died). Without the age bound, a single lost completion wedges scheduling
-- until restart; that is the bug this predicate exists to prevent.
isRunActive :: UTCTime -> CronRun -> Bool
isRunActive now r =
  (crStatus r == CrPending || crStatus r == CrRunning)
    && diffUTCTime now (crStartedAt r) < fromIntegral cronStaleAfterSeconds

-- | How long a Pending/Running run is trusted before it is treated as stale.
-- Six hours: long enough that no realistic turn is cut off (a turn that runs
-- longer has its own problems), short enough that a lost completion recovers
-- without an operator restarting the daemon.
cronStaleAfterSeconds :: Int64
cronStaleAfterSeconds = 6 * 60 * 60

-- | Apply a turn outcome to a run row. Idempotent: an already-terminal row is
-- returned unchanged, so a duplicate completion callback cannot regress a
-- completed run back to failed.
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

-- | Mark every run left @Pending@/@Running@ as failed, returning how many were
-- repaired. Called once at startup: a row still active at process start cannot
-- belong to the current process, so no turn can be in flight for it. Without
-- this, a store wedged by the completion bug would stay wedged after the fix
-- ships.
reconcileStaleRuns :: CronStore -> UTCTime -> IO Int
reconcileStaleRuns store now = do
  jobs <- csList store False
  counts <- mapM (reconcileJob store now) jobs
  pure (sum counts)

-- | Reconcile one job's run history. Every row still marked Pending/Running is
-- repairable regardless of age: at startup the current process has performed no
-- fires, so *any* active row belongs to a previous process, and no turn can be
-- in flight for it. 'csUpdateRun' maps the transformation over the whole
-- history, which is what repairs a store wedged by repeated fires rather than
-- only its newest row.
reconcileJob :: CronStore -> UTCTime -> CronJob -> IO Int
reconcileJob store now job = do
  runs <- csListRuns store (cjId job) maxRetainedRuns
  let stale = length (filter isStillActive runs)
  when (stale > 0) $
    csUpdateRun store (cjId job) (applyRunOutcome now (Left reconcileMessage))
  pure stale
  where
    isStillActive r = crStatus r == CrPending || crStatus r == CrRunning

-- | The store's run-retention window. Reconciliation inspects this many rows so
-- no row the store would show is left unrepaired.
maxRetainedRuns :: Int
maxRetainedRuns = 100

reconcileMessage :: Text
reconcileMessage =
  "reconciled at startup: run did not complete before the previous process exited"

-- | Update job's lastFire and runCount after a successful fire. Only those
-- fields change, on the job as it is stored now.
updateJobAfterFire :: CronStore -> UTCTime -> CronJob -> IO ()
updateJobAfterFire store now job =
  void $ csModify store (cjId job) $ \j -> j
    { cjLastFire = Just now
    , cjRunCount = cjRunCount j + 1
    , cjUpdatedAt = now
    }

-- | Check if a job should be auto-disabled after consecutive failures.
-- @job@ may be the copy read when the run started; only the switch-off
-- fields are changed, on the job as it is stored now, so edits saved during
-- the run are kept.
checkAutoDisable :: CronStore -> (Text -> IO ()) -> UTCTime -> CronJob -> IO ()
checkAutoDisable store notifyHuman now job = do
  runs <- csListRuns store (cjId job) maxConsecutiveFailures
  let recentFailures = length (filter (\r -> crStatus r == CrFailed) runs)
  when (recentFailures >= maxConsecutiveFailures) $ do
    -- Auto-disable the job
    void $ csModify store (cjId job) $ \j -> j
      { cjEnabled = False
      , cjUpdatedAt = now
      , cjConsecutiveFailures = recentFailures
      }
    -- Notify operator via SHOW_HUMAN
    notifyHuman
      ("cron job '" <> cjName job <> "' (id: " <> cronJobIdText (cjId job)
       <> ") auto-disabled after " <> T.pack (show maxConsecutiveFailures) <> " consecutive failures")
