{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.SchedulesSpec (spec) where

import Data.Aeson (Value (..))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Control.Concurrent.MVar (newMVar)
import Control.Monad (forM_)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Maybe (mapMaybe)
import Data.Time (UTCTime (..), addUTCTime, fromGregorian)
import Network.HTTP.Types (statusCode)
import Test.Hspec

import Seal.Core.Types (mkSystemSessionId)
import Seal.Cron.Scheduler (CronScheduler (..), newRunNow, tick)
import Seal.Cron.Store (CronStore (..), memoryCronStore)
import Seal.Cron.Types
import Seal.Gateway.ApiError (apiErrorCodeText)
import Seal.Gateway.Schedules

t0 :: UTCTime
t0 = UTCTime (fromGregorian 2026 11 1) 0

minutes :: Int -> UTCTime
minutes n = addUTCTime (fromIntegral n * 60) t0

right :: Either Text a -> a
right = either (error . T.unpack) id

nightlyId :: CronJobId
nightlyId = right (mkCronJobId "nightly")

nightly :: CronJob
nightly = CronJob
  { cjId = nightlyId, cjName = "nightly", cjSchedule = right (mkCronExpr "0 3 * * *")
  , cjTimezone = Nothing, cjPrompt = "check", cjAgentDefId = Nothing, cjProvider = Nothing
  , cjModel = Nothing, cjEnabled = True, cjOneShot = False, cjCreatedAt = t0, cjUpdatedAt = t0
  , cjLastFire = Nothing, cjRunCount = 0, cjConsecutiveFailures = 0 }

run :: UTCTime -> CronRunStatus -> Text -> Maybe Text -> CronRun
run at status sid err = CronRun
  { crJobId = nightlyId, crSessionId = sid, crStartedAt = at
  , crEndedAt = Just (addUTCTime 60 at), crStatus = status, crError = err, crChangeId = Nothing }

field :: Text -> Value -> Maybe Value
field k (Object o) = KeyMap.lookup (Key.fromText k) o
field _ _ = Nothing

okBody :: ScheduleReply -> IO Value
okBody (Right v) = pure v
okBody (Left (st, _, msg)) = fail ("refused " <> show (statusCode st) <> ": " <> T.unpack msg)

preview :: UTCTime -> [(Key.Key, Value)] -> IO Value
preview now body = okBody =<< schedulePreview now (A.object body)

times :: Value -> [Value]
times v = case field "nextRuns" v of
  Just (Array a) -> foldr (:) [] a
  _ -> []

utcAt :: Integer -> Int -> Int -> Int -> UTCTime
utcAt y m d h = UTCTime (fromGregorian y m d) (fromIntegral (h * 3600))

spec :: Spec
spec = describe "Seal.Gateway.Schedules" $ do
  describe "preview" $ do
    it "gives the next three runs, across a change of the clocks" $ do
      -- Berlin moves its clocks forward on 29 March 2026: 09:00 is 08:00 UTC before, 07:00 after.
      v <- preview (utcAt 2026 3 27 12) ["schedule" A..= ("0 9 * * *" :: Text), "timezone" A..= ("Europe/Berlin" :: Text)]
      field "valid" v `shouldBe` Just (Bool True)
      times v `shouldBe` map A.toJSON [utcAt 2026 3 28 8, utcAt 2026 3 29 7, utcAt 2026 3 30 7]

    it "gives the times the scheduler then fires the schedule at" $ do
      let now = utcAt 2026 3 27 12
      v <- preview now ["schedule" A..= ("0 9 * * *" :: Text), "timezone" A..= ("Europe/Berlin" :: Text)]
      let expected = mapMaybe (A.decode . A.encode) (times v) :: [UTCTime]
      length expected `shouldBe` 3
      store <- memoryCronStore
      csCreate store nightly
        { cjSchedule = right (mkCronExpr "0 9 * * *"), cjTimezone = Just (right (mkCronTimeZone "Europe/Berlin"))
        , cjCreatedAt = now, cjUpdatedAt = now }
      clock <- newIORef now
      fired <- newIORef []
      lock <- newMVar ()
      let scheduler = CronScheduler
            { csStore = store
            , csFireDelegate = \_ -> do
                t <- readIORef clock
                modifyIORef' fired (t :)
                pure (Right (mkSystemSessionId "s"))
            , csClock = readIORef clock
            , csTickInterval = 60
            , csStopSignal = error "unused in tick"
            , csMaxConcurrent = 5
            , csNotifyHuman = \_ -> pure ()
            , csStartLock = lock
            }
      forM_ expected $ \t -> do
        writeIORef clock (addUTCTime (-60) t)
        tick scheduler
        writeIORef clock t
        tick scheduler
        -- The run ends before the next one is due.
        csUpdateRun store nightlyId (\r -> r { crStatus = CrCompleted })
      reverse <$> readIORef fired `shouldReturn` expected

    it "gives no runs for a date that never comes" $ do
      v <- preview t0 ["schedule" A..= ("0 0 30 2 *" :: Text)]
      field "valid" v `shouldBe` Just (Bool True)
      times v `shouldBe` []

    it "says unknown_time_zone for a zone Seal doesn't know" $
      forM_ ["Not/AZone", "nowhere", "../etc"] $ \zone -> do
        v <- preview t0 ["schedule" A..= ("0 3 * * *" :: Text), "timezone" A..= (zone :: Text)]
        (field "valid" v, field "code" v) `shouldBe` (Just (Bool False), Just (String "unknown_time_zone"))

    it "says invalid_schedule for a schedule that can't be read" $ do
      v <- preview t0 ["schedule" A..= ("0 25 * * *" :: Text), "timezone" A..= ("Europe/Berlin" :: Text)]
      (field "valid" v, field "code" v) `shouldBe` (Just (Bool False), Just (String "invalid_schedule"))

    it "treats no zone and an empty zone as UTC" $ do
      a <- preview t0 ["schedule" A..= ("0 3 * * *" :: Text)]
      b <- preview t0 ["schedule" A..= ("0 3 * * *" :: Text), "timezone" A..= ("" :: Text)]
      times a `shouldBe` map A.toJSON [utcAt 2026 11 1 3, utcAt 2026 11 2 3, utcAt 2026 11 3 3]
      times b `shouldBe` times a

    it "refuses a body without a schedule" $ do
      r <- schedulePreview t0 (A.object [])
      either (\(st, _, _) -> statusCode st) (const 200) r `shouldBe` 400

  describe "run now" $ do
    let setup = do
          store <- memoryCronStore
          csCreate store nightly
          calls <- newIORef (0 :: Int)
          lock <- newMVar ()
          runNow <- newRunNow CronScheduler
            { csStore = store
            , csFireDelegate = \_ -> modifyIORef' calls (+ 1) >> pure (Right (mkSystemSessionId "s9"))
            , csClock = pure (minutes 1)
            , csTickInterval = 60
            , csStopSignal = error "unused"
            , csMaxConcurrent = 5
            , csNotifyHuman = \_ -> pure ()
            , csStartLock = lock
            }
          pure (store, calls, scheduleRunNow runNow store "nightly" . A.object . (: []) . ("changeId" A..=))
        status = either (\(st, _, _) -> statusCode st) (const 200)
    it "starts a run and answers with it, marked as asked for by a person" $ do
      (store, calls, post) <- setup
      v <- okBody =<< post ("c1" :: Text)
      (field "duplicate" v, field "changeId" v) `shouldBe` (Just (Bool False), Just (String "c1"))
      (field "run" v >>= field "manual", field "run" v >>= field "sessionId") `shouldBe` (Just (Bool True), Just (String "s9"))
      readIORef calls `shouldReturn` 1
      listed <- okBody =<< scheduleRuns store "nightly"
      case field "runs" listed of
        Just (Array a) -> fmap (field "manual") (foldr (:) [] a) `shouldBe` [Just (Bool True)]
        other -> expectationFailure ("no runs: " <> show other)

    it "answers a repeated change id with the first run and starts nothing" $ do
      (_, calls, post) <- setup
      _ <- post ("c1" :: Text)
      v <- okBody =<< post ("c1" :: Text)
      field "duplicate" v `shouldBe` Just (Bool True)
      readIORef calls `shouldReturn` 1

    it "refuses with run_in_progress while a run is open" $ do
      (_, calls, post) <- setup
      _ <- post ("c1" :: Text)
      r <- post ("c2" :: Text)
      either (\(st, code, _) -> (statusCode st, apiErrorCodeText code)) (const (200, "")) r `shouldBe` (409, "run_in_progress")
      readIORef calls `shouldReturn` 1

    it "refuses a missing or malformed change id and starts nothing" $ do
      (_, calls, post) <- setup
      forM_ ["", "has space", T.replicate 129 "a"] $ \bad -> status <$> post bad `shouldReturn` 400
      store <- memoryCronStore
      status <$> scheduleRunNow (\_ _ -> error "must not run") store "nightly" (A.object []) `shouldReturn` 400
      readIORef calls `shouldReturn` 0

  describe "runs" $ do
    it "lists runs newest first with time, status and session, without error text or runs older than the schedule" $ do
      store <- memoryCronStore
      csCreate store nightly
      -- A row left by a deleted schedule with the same id.
      csRecordRun store nightlyId (run (minutes (-10)) CrCompleted "old" Nothing)
      csRecordRun store nightlyId (run (minutes 10) CrFailed "s1" (Just "provider said: key sk-123 rejected"))
      csRecordRun store nightlyId (run (minutes 20) CrCompleted "s2" Nothing)
      v <- okBody =<< scheduleRuns store "nightly"
      let rows = case field "runs" v of
            Just (Array a) -> foldr (:) [] a
            _ -> []
      map (field "sessionId") rows `shouldBe` [Just (String "s2"), Just (String "s1")]
      map (field "status") rows `shouldBe` [Just (String "completed"), Just (String "failed")]
      map (field "startedAt") rows `shouldBe` map (Just . A.toJSON) [minutes 20, minutes 10]
      map (field "error") rows `shouldBe` [Nothing, Nothing]
      let encoded = TE.decodeUtf8 (BL.toStrict (A.encode v))
      ("sk-123" `T.isInfixOf` encoded) `shouldBe` False

    it "gives a run that has no session yet a null session" $ do
      store <- memoryCronStore
      csCreate store nightly
      csRecordRun store nightlyId ((run (minutes 5) CrPending "" Nothing) { crEndedAt = Nothing })
      v <- okBody =<< scheduleRuns store "nightly"
      case field "runs" v of
        Just (Array a) -> fmap (field "sessionId") (foldr (:) [] a) `shouldBe` [Just Null]
        other -> expectationFailure ("no runs: " <> show other)

    it "answers 404 for a schedule that doesn't exist" $ do
      store <- memoryCronStore
      r <- scheduleRuns store "nightly"
      either (\(st, _, _) -> statusCode st) (const 200) r `shouldBe` 404
