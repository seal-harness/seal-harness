{-# LANGUAGE OverloadedStrings #-}
-- | The schedule routes beyond create, read, update and delete:
-- @GET /api/cron/:id/runs@, @POST /api/cron/preview@ and
-- @POST /api/cron/:id/run@.
--
-- A run row is shown with its times, status and session only. Its error
-- text is never sent: it can hold whatever a provider answered.
module Seal.Gateway.Schedules
  ( ScheduleReply
  , scheduleRuns
  , runsSinceCreated
  , runJson
  , schedulePreview
  , RunNow
  , scheduleRunNow
  , isChangeId
  ) where

import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.Maybe (isJust)

import Data.Aeson (Value, object, withObject, (.:), (.:?), (.=))
import Data.Aeson.Types (parseMaybe)
import Data.Time (UTCTime)
import Data.Text (Text)
import Data.Text qualified as T
import Network.HTTP.Types (Status, status400, status404, status409)

import Seal.Cron.Scheduler (RunNowOutcome (..), maxRetainedRuns)
import Seal.Cron.Store (CronStore (..))
import Seal.Cron.Types
  ( CronJob (..), CronRun (..), cronJobIdText, mkCronExpr, mkCronJobId, mkCronTimeZone
  , nextFires, validateCronTimeZone )
import Seal.Gateway.ApiError (ApiErrorCode (..), apiErrorCodeText)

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
  , "manual" .= isJust (crChangeId r)
  ]

-- | @POST /api/cron/preview@: whether a schedule and its time zone can be
-- used and, when they can, its next three runs after @now@, worked out as
-- the scheduler works them out. Nothing is saved: this takes no store.
--
-- A schedule or zone that can't be used is a normal answer (200, @valid@
-- false, with a code); only a body without a schedule is refused.
schedulePreview :: UTCTime -> Value -> IO ScheduleReply
schedulePreview now body = case parseMaybe parser body of
  Nothing -> pure (Left (status400, ErrBadRequest, "expected a schedule"))
  Just (schedText, zoneText) -> case mkCronExpr schedText of
    Left e -> pure (Right (invalid ErrInvalidSchedule "schedule" e))
    Right expr -> case zoneText of
      Nothing -> fires expr Nothing
      Just z | T.null z -> fires expr Nothing
      Just z -> case mkCronTimeZone z of
        Left _ -> pure (Right (unknownZone z))
        Right zone -> validateCronTimeZone zone >>= \case
          Left _ -> pure (Right (unknownZone z))
          Right () -> fires expr (Just zone)
  where
    parser = withObject "preview" $ \o -> (,) <$> o .: "schedule" <*> o .:? "timezone"
    fires expr zone = do
      ts <- nextFires 3 expr zone now
      pure (Right (object [ "valid" .= True, "nextRuns" .= ts ]))
    unknownZone z = invalid ErrUnknownTimeZone "timezone" ("unknown time zone: " <> z)
    invalid code fieldName msg = object
      [ "valid" .= False, "code" .= apiErrorCodeText code, "field" .= (fieldName :: Text), "error" .= msg ]

-- | Start a run of a schedule now, under a change id ('newRunNow').
type RunNow = CronJob -> Text -> IO RunNowOutcome

-- | A change id: 1 to 128 characters from @[A-Za-z0-9:._-]@, chosen by
-- the client.
isChangeId :: Text -> Bool
isChangeId t = not (T.null t) && T.length t <= 128 && T.all ok t
  where ok c = isAsciiLower c || isAsciiUpper c || isDigit c || c `elem` (":._-" :: String)

-- | @POST /api/cron/:id/run@ with @{changeId}@: one run per change id. A
-- repeated id answers with its run and @duplicate: true@; a schedule with
-- an open run is refused with @run_in_progress@.
scheduleRunNow :: RunNow -> CronStore -> Text -> Value -> IO ScheduleReply
scheduleRunNow runNow store raw body = case parseMaybe (withObject "run" (.: "changeId")) body of
  Just changeId | isChangeId changeId -> withSchedule store raw $ \job ->
    runNow job changeId >>= \case
      RunNowStarted r -> pure (Right (answer changeId False r))
      RunNowRepeated r -> pure (Right (answer changeId True r))
      RunNowInProgress -> pure (Left (status409, ErrRunInProgress, "a run of this schedule is already in progress"))
  _ -> pure (Left (status400, ErrBadRequest, "expected a changeId of 1 to 128 letters, digits or :._-"))
  where
    answer changeId duplicate r = object
      [ "ok" .= True, "duplicate" .= (duplicate :: Bool), "changeId" .= changeId, "run" .= runJson r ]
