{-# LANGUAGE OverloadedStrings #-}
module Seal.ProblemsSpec (spec) where

import Control.Concurrent.MVar (newMVar)
import Control.Concurrent.STM (newTVarIO)
import Control.Monad (forM_)
import Data.Aeson (toJSON)
import Data.Aeson qualified as A
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict qualified as Map
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime (..), addUTCTime, fromGregorian)
import System.Directory (createDirectory, createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Config.Paths (SealPaths (..))
import Seal.Cron.Scheduler (CronScheduler (..), reconcileStaleRuns, tick)
import Seal.Cron.Store (CronStore (..), memoryCronStore)
import Seal.Cron.Types (CronJob (..), CronRun (..), CronRunStatus (..), mkCronExpr, mkCronJobId)
import Seal.Problems
import Seal.Problems.Model
import Seal.Transcript.Entries (EntryKind (..), EntryRecord (..))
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

pathsIn :: FilePath -> SealPaths
pathsIn dir = SealPaths
  { spHome = dir, spState = dir </> "state", spConfig = dir </> "config"
  , spKeys = dir </> "keys", spCache = dir </> "cache" }

failureEntry :: Text -> UTCTime -> EntryRecord
failureEntry eid at = EntryRecord
  { erId = eid, erTimestamp = at, erKind = EKHarness, erConvLen = 1
  , erEnvelope = Nothing, erUsage = Nothing, erStop = Nothing, erDurationMs = Nothing
  , erHarness = Just "turn-failure", erCorrelation = Just "r"
  , erMeta = Map.fromList
      [ ("failure", toJSON TurnFailure { tfHeadline = "h", tfCause = CauseNoSpace, tfRef = "r" }) ] }

writeEntries :: SealPaths -> Text -> [EntryRecord] -> IO ()
writeEntries paths sid es = do
  let dir = spState paths </> "sessions" </> T.unpack sid
  createDirectoryIfMissing True dir
  BS.writeFile (dir </> "entries.jsonl")
    (BS.concat [ BL.toStrict (A.encode e) <> "\n" | e <- es ])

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
      lock <- newMVar ()
      let scheduler = CronScheduler
            { csStore = recordingCronStore h store
            , csFireDelegate = \_ -> pure (Left "could not start")
            , csClock = readIORef clock
            , csTickInterval = 60
            , csStopSignal = stop
            , csMaxConcurrent = 5
            , csNotifyHuman = \_ -> pure ()
            , csStartLock = lock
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
                                     , crStatus = status, crError = Nothing, crChangeId = Nothing }
      csRecordRun store (cjId everyMinute) ((run t0 CrFailed) { crSessionId = "" })
      csRecordRun store (cjId everyMinute) (run (addUTCTime 60 t0) CrRunning)
      h <- openProblems (dir </> "problems.jsonl") (\_ -> pure ())
      _ <- reconcileStaleRuns (recordingCronStore h store) (addUTCTime 120 t0)
      codeCounts h `shouldReturn` [("schedule-interrupted", 1)]

  it "imports the last 30 days of saved failures once, as imported, telling nobody" $
    withSystemTempDirectory "problems" $ \dir -> do
      let paths = pathsIn dir
          now = addUTCTime (40 * 86400) t0
          old = failureEntry "old" t0
          recent n = failureEntry n (addUTCTime (35 * 86400) t0)
      writeEntries paths "s1" [old, recent "e1", (recent "x") { erHarness = Just "other" }]
      writeEntries paths "s2" [recent "e2"]
      store <- memoryCronStore
      csCreate store everyMinute
      csRecordRun store (cjId everyMinute) CronRun
        { crJobId = cjId everyMinute, crSessionId = "", crStartedAt = addUTCTime (39 * 86400) t0
        , crEndedAt = Nothing, crStatus = CrFailed, crError = Just "no deps", crChangeId = Nothing }
      told <- newIORef (0 :: Int)
      let path = problemsLogPath paths
      h <- openProblems path (\_ -> modifyIORef' told (+ 1))
      reconcileProblems h paths store now `shouldReturn` 3
      readIORef told `shouldReturn` 0
      lines' <- filter (not . BS.null) . BC.lines <$> BS.readFile path
      map (fmap _occurrence_imported . A.decodeStrict) lines' `shouldBe` replicate 3 (Just True)
      h' <- openProblems path (\_ -> pure ())
      reconcileProblems h' paths store now `shouldReturn` 0

  it "puts back, once, a failure whose line was lost in a crash" $
    withSystemTempDirectory "problems" $ \dir -> do
      let paths = pathsIn dir
          now = addUTCTime 3600 t0
      writeEntries paths "s1" [failureEntry "e1" t0]
      store <- memoryCronStore
      let path = problemsLogPath paths
      h <- openProblems path (\_ -> pure ())
      _ <- reconcileProblems h paths store now
      writeEntries paths "s1" [failureEntry "e1" t0, failureEntry "e2" (addUTCTime 60 t0)]
      h' <- openProblems path (\_ -> pure ())
      reconcileProblems h' paths store now `shouldReturn` 1
      reconcileProblems h' paths store now `shouldReturn` 0
      st <- readProblemsState h'
      map _problem_count (problemsNewestFirst st) `shouldBe` [2]

  it "resolves a problem once, keeps it resolved after a restart, and tells the listener once" $
    withSystemTempDirectory "problems" $ \dir -> do
      let path = dir </> "problems.jsonl"
      told <- newIORef (0 :: Int)
      h <- openProblems path (\_ -> modifyIORef' told (+ 1))
      _ <- recordOccurrence h (failed "e1")
      pid <- problemIdOf h
      first <- resolveProblem h pid (addUTCTime 60 t0)
      fmap (fmap _resolution_how . _problem_resolved) (resolvedOf first) `shouldBe` Just (Just ResolvedByPerson)
      second <- resolveProblem h pid (addUTCTime 120 t0)
      -- The second answer says it was already resolved, at the first time.
      case second of
        AlreadyResolved p -> fmap _resolution_at (_problem_resolved p) `shouldBe` Just (addUTCTime 60 t0)
        other -> expectationFailure ("expected already resolved, got " <> show other)
      readIORef told `shouldReturn` 2
      resolveProblem h "p_unknown_1" t0 `shouldReturn` NoSuchProblem
      saved <- readProblemsState h
      h' <- openProblems path (\_ -> pure ())
      readProblemsState h' `shouldReturn` saved

  it "resolves what worked again in one saved change, and lists a later failure as new" $
    withSystemTempDirectory "problems" $ \dir -> do
      let path = dir </> "problems.jsonl"
      told <- newIORef (0 :: Int)
      h <- openProblems path (\_ -> modifyIORef' told (+ 1))
      _ <- recordOccurrence h (failed "e1")
      resolveWorkedAgain h [WorkedInSession "s1", WorkedInSession "s1"] (addUTCTime 60 t0) `shouldReturn` 1
      resolveWorkedAgain h [WorkedInSession "s1"] (addUTCTime 90 t0) `shouldReturn` 0
      readIORef told `shouldReturn` 2
      _ <- recordOccurrence h ((failed "e2") { _occurrence_at = addUTCTime 120 t0 })
      st <- readProblemsState h
      map _problem_reopenedAfter (unresolvedNewestFirst st) `shouldBe` [Just (addUTCTime 60 t0)]
      map (fmap _resolution_how . _problem_resolved) (resolvedNewestFirst st) `shouldBe` [Just ResolvedWorkedAgain]

  it "resolves a schedule's failures when a later run of it works" $
    withSystemTempDirectory "problems" $ \dir -> do
      store <- memoryCronStore
      csCreate store everyMinute
      h <- openProblems (dir </> "problems.jsonl") (\_ -> pure ())
      let rec' = recordingCronStore h store
          run start status = CronRun { crJobId = cjId everyMinute, crSessionId = ""
                                     , crStartedAt = start, crEndedAt = Just start
                                     , crStatus = status, crError = Just "no deps", crChangeId = Nothing }
      csRecordRun rec' (cjId everyMinute) ((run t0 CrRunning) { crEndedAt = Nothing })
      csUpdateRun rec' (cjId everyMinute) (\r -> if crStartedAt r == t0 then r { crStatus = CrFailed, crEndedAt = Just t0 } else r)
      (length . unresolvedNewestFirst <$> readProblemsState h) `shouldReturn` 1
      let later = addUTCTime 120 t0
      csRecordRun rec' (cjId everyMinute) ((run later CrRunning) { crSessionId = "s9", crEndedAt = Nothing, crError = Nothing })
      csUpdateRun rec' (cjId everyMinute) (\r -> if crStartedAt r == later then r { crStatus = CrCompleted, crEndedAt = Just later } else r)
      st <- readProblemsState h
      length (unresolvedNewestFirst st) `shouldBe` 0
      map (fmap _resolution_how . _problem_resolved) (resolvedNewestFirst st) `shouldBe` [Just ResolvedWorkedAgain]

problemIdOf :: ProblemsHandle -> IO Text
problemIdOf h = do
  st <- readProblemsState h
  case problemsNewestFirst st of
    (p : _) -> pure (_problem_id p)
    [] -> fail "no problem"

resolvedOf :: ResolveOutcome -> Maybe Problem
resolvedOf = \case
  Resolved p -> Just p
  _ -> Nothing
