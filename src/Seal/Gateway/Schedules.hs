{-# LANGUAGE OverloadedStrings #-}
-- | The schedule routes beyond create, read, update and delete:
-- @GET /api/cron/:id/runs@.
--
-- A run row is shown with its times, status and session only. Its error
-- text is never sent: it can hold whatever a provider answered.
module Seal.Gateway.Schedules
  ( ScheduleReply
  , scheduleRuns
  , runsSinceCreated
  , runJson
  ) where

import Data.Aeson (Value, object, (.=))
import Data.Text (Text)
import Data.Text qualified as T
import Network.HTTP.Types (Status, status400, status404)

import Seal.Cron.Scheduler (maxRetainedRuns)
import Seal.Cron.Store (CronStore (..))
import Seal.Cron.Types (CronJob (..), CronRun (..), cronJobIdText, mkCronJobId)
import Seal.Gateway.ApiError (ApiErrorCode (..))

-- | A route's answer: the JSON body, or a refusal with its status and code.
type ScheduleReply = Either (Status, ApiErrorCode, Text) Value

-- | Read a schedule by its id from the path.
withSchedule :: CronStore -> Text -> (CronJob -> IO ScheduleReply) -> IO ScheduleReply
withSchedule store raw k = case mkCronJobId raw of
  Left e -> pure (Left (status400, ErrBadRequest, "invalid cron job id: " <> e))
  Right jid -> csRead store jid >>= \case
    Nothing -> pure (Left (status404, ErrNotFound, "cron job not found: " <> cronJobIdText jid))
    Just job -> k job

-- | @GET /api/cron/:id/runs@: the schedule's runs, newest first.
scheduleRuns :: CronStore -> Text -> IO ScheduleReply
scheduleRuns store raw = withSchedule store raw $ \job -> do
  runs <- csListRuns store (cjId job) maxRetainedRuns
  pure (Right (object [ "runs" .= map runJson (runsSinceCreated job runs) ]))

-- | The rows of this schedule only. Rows are kept per schedule id, so a
-- schedule that reuses a deleted one's id would otherwise show its runs.
runsSinceCreated :: CronJob -> [CronRun] -> [CronRun]
runsSinceCreated job = filter ((>= cjCreatedAt job) . crStartedAt)

-- | One run as the page shows it. No error text.
runJson :: CronRun -> Value
runJson r = object
  [ "startedAt" .= crStartedAt r
  , "endedAt" .= crEndedAt r
  , "status" .= crStatus r
  , "sessionId" .= (if T.null (crSessionId r) then Nothing else Just (crSessionId r))
  ]
