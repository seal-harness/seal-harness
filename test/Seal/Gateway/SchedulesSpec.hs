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
import Data.Time (UTCTime (..), addUTCTime, fromGregorian)
import Network.HTTP.Types (statusCode)
import Test.Hspec

import Seal.Cron.Store (CronStore (..), memoryCronStore)
import Seal.Cron.Types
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
  , crEndedAt = Just (addUTCTime 60 at), crStatus = status, crError = err }

field :: Text -> Value -> Maybe Value
field k (Object o) = KeyMap.lookup (Key.fromText k) o
field _ _ = Nothing

okBody :: ScheduleReply -> IO Value
okBody (Right v) = pure v
okBody (Left (st, _, msg)) = fail ("refused " <> show (statusCode st) <> ": " <> T.unpack msg)

spec :: Spec
spec = describe "Seal.Gateway.Schedules" $ do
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
