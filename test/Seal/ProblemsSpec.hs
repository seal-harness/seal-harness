{-# LANGUAGE OverloadedStrings #-}
module Seal.ProblemsSpec (spec) where

import Control.Concurrent.STM (newTVarIO)
import Control.Monad (forM_)
import Data.ByteString qualified as BS
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime (..), addUTCTime, fromGregorian)
import System.Directory (createDirectory)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Cron.Scheduler (CronScheduler (..), reconcileStaleRuns, tick)
import Seal.Cron.Store (CronStore (..), memoryCronStore)
import Seal.Cron.Types (CronJob (..), CronRun (..), CronRunStatus (..), mkCronExpr, mkCronJobId)
import Seal.Problems
import Seal.Problems.Model
import Seal.Transcript.TurnFailure (FailureCause (..), TurnFailure (..))

t0 :: UTCTime
t0 = UTCTime (fromGregorian 2026 11 1) 0

failed :: Text -> Occurrence
failed eid = turnOccurrence Nothing StartedWeb "s1" eid t0
  TurnFailure { tfHeadline = "h", tfCause = CauseNoSpace, tfRef = "r" }

everyMinute :: CronJob
everyMinute = CronJob
  { cjId = either (error . T.unpack) id (mkCronJobId "minutely"), cjName = "minutely"
  , cjSchedule = either (error . T.unpack) id (mkCronExpr "* * * * *"), cjTimezone = Nothing
  , cjPrompt = "p", cjAgentDefId = Nothing, cjProvider = Nothing, cjModel = Nothing
  , cjEnabled = True, cjOneShot = False, cjCreatedAt = t0, cjUpdatedAt = t0
  , cjLastFire = Nothing, cjRunCount = 0, cjConsecutiveFailures = 0 }

codeCounts :: ProblemsHandle -> IO [(Text, Int)]
codeCounts h = do
  st <- readProblemsState h
  pure [ (problemCodeWire (_problem_code p), _problem_count p) | p <- problemsNewestFirst st ]

spec :: Spec
spec = describe "Seal.Problems" $ do
  it "saves each failure once, tells the listener after saving, and rebuilds it after a restart" $
    withSystemTempDirectory "problems" $ \dir -> do
      let path = dir </> "problems.jsonl"
      seen <- newIORef []
      h <- openProblems path (\st -> modifyIORef' seen (_problemsState_version st :))
      recordOccurrence h (failed "e1") `shouldReturn` True
      recordOccurrence h (failed "e1") `shouldReturn` False
      recordOccurrence h (failed "e2") `shouldReturn` True
      readIORef seen `shouldReturn` [2, 1]
      saved <- readProblemsState h
      h' <- openProblems path (\_ -> pure ())
      readProblemsState h' `shouldReturn` saved

  it "skips a torn last line and keeps appending after it" $
    withSystemTempDirectory "problems" $ \dir -> do
      let path = dir </> "problems.jsonl"
      h <- openProblems path (\_ -> pure ())
      _ <- recordOccurrence h (failed "e1")
      BS.appendFile path "{\"type\":\"occ"
      h' <- openProblems path (\_ -> pure ())
      (_problemsState_version <$> readProblemsState h') `shouldReturn` 1
      recordOccurrence h' (failed "e2") `shouldReturn` True
      h'' <- openProblems path (\_ -> pure ())
      (_problemsState_version <$> readProblemsState h'') `shouldReturn` 2

  it "changes nothing in memory when the line can't be saved" $
    withSystemTempDirectory "problems" $ \dir -> do
      let path = dir </> "problems.jsonl"
      h <- openProblems path (\_ -> pure ())
      -- A directory in the file's place makes the append fail.
      createDirectory path
      recordOccurrence h (failed "e1") `shouldThrow` anyIOException
      (_problemsState_version <$> readProblemsState h) `shouldReturn` 0

  it "records runs that could not start and the switch-off that follows, once each" $
    withSystemTempDirectory "problems" $ \dir -> do
      store <- memoryCronStore
      csCreate store everyMinute
      h <- openProblems (dir </> "problems.jsonl") (\_ -> pure ())
      clock <- newIORef t0
      stop <- newTVarIO False
      let scheduler = CronScheduler
            { csStore = recordingCronStore h store
            , csFireDelegate = \_ -> pure (Left "could not start")
            , csClock = readIORef clock
            , csTickInterval = 60
            , csStopSignal = stop
            , csMaxConcurrent = 5
            , csNotifyHuman = \_ -> pure ()
            }
      forM_ [1 .. 5 :: Int] $ \i -> do
        writeIORef clock (addUTCTime (fromIntegral i * 120) t0)
        tick scheduler
      counts <- codeCounts h
      lookup "schedule-start-failed" counts `shouldBe` Just 5
      lookup "schedule-switched-off" counts `shouldBe` Just 1

  it "records a run cut off by a restart, but not a run that had already failed" $
    withSystemTempDirectory "problems" $ \dir -> do
      store <- memoryCronStore
      csCreate store everyMinute
      let run start status = CronRun { crJobId = cjId everyMinute, crSessionId = "s1"
                                     , crStartedAt = start, crEndedAt = Nothing
                                     , crStatus = status, crError = Nothing }
      csRecordRun store (cjId everyMinute) ((run t0 CrFailed) { crSessionId = "" })
      csRecordRun store (cjId everyMinute) (run (addUTCTime 60 t0) CrRunning)
      h <- openProblems (dir </> "problems.jsonl") (\_ -> pure ())
      _ <- reconcileStaleRuns (recordingCronStore h store) (addUTCTime 120 t0)
      codeCounts h `shouldReturn` [("schedule-interrupted", 1)]
