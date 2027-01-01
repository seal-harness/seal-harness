{-# LANGUAGE OverloadedStrings #-}
-- | 'Seal.Cron.Runner' driven with fakes: a fake executor, a fake session
-- opener, a fake run-row writer. The real filesystem is used only for the
-- existence checks the runner does itself ('doesDirectoryExist' /
-- 'doesFileExist'), inside a private temporary directory.
module Seal.Cron.RunnerSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Exception (ErrorCall (..), throwIO)
import Data.IORef
import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime (..), fromGregorian, secondsToDiffTime)
import System.Directory (canonicalizePath, createDirectoryIfMissing, doesPathExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Core.Types (SessionId, mkSystemSessionId, sessionIdText)
import Seal.Cron.Program (ProgramExit (..), ProgramOutcome (..))
import Seal.Cron.Runner
import Seal.Cron.Types
import Seal.Tools.Args (textBinArg, textBinName)
import Seal.Tools.Exec.UntrustedIO (ProgramSpec (..))

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------

sampleStart :: UTCTime
sampleStart = UTCTime (fromGregorian 2026 12 31) (secondsToDiffTime (9 * 3600))

-- | The fake world: a temp directory laid out as a home with a @bin@, a
-- @.seal@, a work directory, plus the IORefs that record every effect.
data Fake = Fake
  { fDeps      :: RunnerDeps
  , fHome      :: FilePath
  , fSealHome  :: FilePath
  , fBin       :: FilePath
  , fWorkdir   :: FilePath
  , fRow       :: IORef CronRun
  , fWrites    :: IORef Int
  , fAnnounces :: IORef Int
  , fPrompts   :: IORef [Text]
  , fOnFailed  :: IORef [Text]
  , fSpecs     :: IORef [ProgramSpec]
  }

realResolve :: FilePath -> IO (Maybe FilePath)
realResolve p = do
  ex <- doesPathExist p
  if ex then Just <$> canonicalizePath p else pure Nothing

withFake
  :: (ProgramSpec -> IO (Either Text ProgramOutcome))
  -> (CronJob -> Text -> IO (Either Text SessionId))
  -> (Fake -> IO ())
  -> IO ()
withFake runFake openFake body = withSystemTempDirectory "seal-runner-spec-" $ \tmp -> do
  root <- canonicalizePath tmp
  let home = root </> "home"
      sealHome = home </> ".seal"
      bin = home </> "bin"
      workdir = home </> "work"
  createDirectoryIfMissing True bin
  createDirectoryIfMissing True workdir
  createDirectoryIfMissing True (sealHome </> "keys")
  createDirectoryIfMissing True (home </> "x")
  createDirectoryIfMissing True (bin </> "dirprog")     -- a directory, not a program
  writeFile (bin </> "check-mail") ""
  writeFile (bin </> "notallowed") ""
  writeFile (bin </> "slowprog") ""
  writeFile (workdir </> "local") ""
  writeFile (sealHome </> "secret") ""
  rowRef <- newIORef (pendingRow sampleStart)
  writes <- newIORef 0
  announces <- newIORef 0
  prompts <- newIORef []
  onFailed <- newIORef []
  specs <- newIORef []
  let deps = RunnerDeps
        { rdAllowed = Set.fromList
            [ bin </> "check-mail", bin </> "slowprog"
            , workdir </> "local", sealHome </> "secret" ]
        , rdHome = home
        , rdSealHome = sealHome
        , rdPathEnv = [bin]
        , rdLimitSecs = 42
        , rdResolve = realResolve
        , rdRun = \pspec -> modifyIORef' specs (pspec :) >> runFake pspec
        , rdWriteRun = \_ f -> modifyIORef' writes (+ 1) >> modifyIORef' rowRef f
        , rdAnnounce = modifyIORef' announces (+ 1)
        , rdOpenSession = \job p -> modifyIORef' prompts (p :) >> openFake job p
        , rdOnFailed = \_ r -> modifyIORef' onFailed (fromMaybe "" (crError r) :)
        }
  body Fake
    { fDeps = deps, fHome = home, fSealHome = sealHome, fBin = bin
    , fWorkdir = workdir, fRow = rowRef, fWrites = writes
    , fAnnounces = announces, fPrompts = prompts, fOnFailed = onFailed
    , fSpecs = specs }

pendingRow :: UTCTime -> CronRun
pendingRow ts = CronRun
  { crJobId = jobId
  , crSessionId = ""
  , crStartedAt = ts
  , crEndedAt = Nothing
  , crStatus = CrPending
  , crError = Nothing
  , crOutput = Nothing
  , crOutputChars = Nothing
  }

jobId :: CronJobId
jobId = case mkCronJobId "prog-job" of Right j -> j; Left _ -> error "jobId"

programJob :: CronProgram -> CronJob
programJob prog = CronJob
  { cjId = jobId
  , cjName = "Program job"
  , cjSchedule = case mkCronExpr "* * * * *" of Right e -> e; Left _ -> error "expr"
  , cjTimezone = Nothing
  , cjTask = CtProgram prog
  , cjAgentDefId = Nothing
  , cjProvider = Nothing
  , cjModel = Nothing
  , cjEnabled = True
  , cjOneShot = False
  , cjCreatedAt = sampleStart
  , cjUpdatedAt = sampleStart
  , cjLastFire = Nothing
  , cjRunCount = 0
  , cjConsecutiveFailures = 0
  }

messageJob :: CronJob
messageJob = (programJob (CronProgram "x" "" Nothing False ""))
  { cjTask = CtMessage "hello" }

-- | A program schedule in the temp home: @~/bin/check-mail@.
simple :: CronJob
simple = programJob (CronProgram "~/bin/check-mail" "" Nothing False "")

-- | Wait for a condition the forked completion sets; fail after ~2 s.
waitUntil :: String -> IO Bool -> IO ()
waitUntil what p = go (200 :: Int)
  where
    go 0 = fail ("timed out waiting for " <> what)
    go n = do
      ok <- p
      if ok then pure () else threadDelay 10_000 >> go (n - 1)

exit0 :: Text -> Int -> ProgramOutcome
exit0 = ProgramOutcome (PeExited 0)

-- ---------------------------------------------------------------------------
-- Spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = do
  describe "startProgram refusals (design D5 steps 1-5)" $ do
    it "refuses a missing working directory" $ withFake (\_ -> pure (Right (exit0 "" 0))) (\_ _ -> errSid) $ \f -> do
      let job = programJob (CronProgram "~/bin/check-mail" "" (Just "~/nope") False "")
      r <- startProgram (fDeps f) job sampleStart
      r `shouldBe` Left ("working directory not found: " <> T.pack (fHome f </> "nope"))

    it "refuses a working directory inside ~/.seal canonically (~/x/../.seal/keys)" $
      withFake (\_ -> pure (Right (exit0 "" 0))) (\_ _ -> errSid) $ \f -> do
        let job = programJob (CronProgram "~/bin/check-mail" "" (Just "~/x/../.seal/keys") False "")
        r <- startProgram (fDeps f) job sampleStart
        r `shouldSatisfy` isLeftWith "working directory not allowed: "

    it "refuses a program that does not exist" $ withFake (\_ -> pure (Right (exit0 "" 0))) (\_ _ -> errSid) $ \f -> do
      let job = programJob (CronProgram "nosuchprog" "" Nothing False "")
      r <- startProgram (fDeps f) job sampleStart
      r `shouldBe` Left "not found: nosuchprog"

    it "refuses a program that is a directory (not found)" $ withFake (\_ -> pure (Right (exit0 "" 0))) (\_ _ -> errSid) $ \f -> do
      let job = programJob (CronProgram "dirprog" "" Nothing False "")
      r <- startProgram (fDeps f) job sampleStart
      r `shouldBe` Left "not found: dirprog"

    it "refuses a program the operator has not allowed" $ withFake (\_ -> pure (Right (exit0 "" 0))) (\_ _ -> errSid) $ \f -> do
      let job = programJob (CronProgram "~/bin/notallowed" "" Nothing False "")
      r <- startProgram (fDeps f) job sampleStart
      r `shouldBe` Left "not allowed: ~/bin/notallowed"

    it "refuses a program inside ~/.seal even when it is allow-listed" $ withFake (\_ -> pure (Right (exit0 "" 0))) (\_ _ -> errSid) $ \f -> do
      let p = T.pack (fSealHome f </> "secret")
          job = programJob (CronProgram p "" Nothing False "")
      r <- startProgram (fDeps f) job sampleStart
      r `shouldBe` Left ("not allowed: " <> p)

    it "refuses a message job" $ withFake (\_ -> pure (Right (exit0 "" 0))) (\_ _ -> errSid) $ \f -> do
      r <- startProgram (fDeps f) messageJob sampleStart
      r `shouldBe` Left "not a program schedule"

    it "a refusal forks nothing: no run written, no announce, no program run" $
      withFake (\_ -> pure (Right (exit0 "" 0))) (\_ _ -> errSid) $ \f -> do
        let job = programJob (CronProgram "~/bin/notallowed" "" Nothing False "")
        _ <- startProgram (fDeps f) job sampleStart
        threadDelay 30_000
        readIORef (fWrites f) `shouldReturn` 0
        readIORef (fAnnounces f) `shouldReturn` 0
        readIORef (fSpecs f) `shouldReturn` []
        readIORef (fOnFailed f) `shouldReturn` []

  describe "startProgram resolution (design D2/D5 step 2)" $ do
    it "searchs the PATH for a bare name and canonicalizes it for the allow-list" $
      withFake (\_ -> pure (Right (exit0 "" 0))) (\_ _ -> errSid) $ \f -> do
        let job = programJob (CronProgram "check-mail" "a b" Nothing False "")
        r <- startProgram (fDeps f) job sampleStart
        r `shouldBe` Right ()
        waitFor 1 (fSpecs f) "the program to run"
        specs <- readIORef (fSpecs f)
        case specs of
          (s : _) -> do
            T.unpack (textBinName (psProgram s)) `shouldBe` fBin f </> "check-mail"
            map textBinArg (psArgs s) `shouldBe` ["a", "b"]
            psWorkdir s `shouldBe` fHome f
            psLimit s `shouldBe` 42
          [] -> fail "no program spec recorded"

    it "joins a ./program to the working directory" $
      withFake (\_ -> pure (Right (exit0 "" 0))) (\_ _ -> errSid) $ \f -> do
        let job = programJob (CronProgram "./local" "" (Just "~/work") False "")
        r <- startProgram (fDeps f) job sampleStart
        r `shouldBe` Right ()
        waitFor 1 (fSpecs f) "the program to run"
        specs <- readIORef (fSpecs f)
        map (T.unpack . textBinName . psProgram) specs `shouldBe` [fWorkdir f </> "local"]
        map psWorkdir specs `shouldBe` [fWorkdir f]

    it "passes literal argv: ;, &&, $HOME, * reach the program as typed" $
      withFake (\_ -> pure (Right (exit0 "" 0))) (\_ _ -> errSid) $ \f -> do
        let job = programJob (CronProgram "~/bin/check-mail" "a;b && $HOME * 'q'" Nothing False "")
        r <- startProgram (fDeps f) job sampleStart
        r `shouldBe` Right ()
        waitFor 1 (fSpecs f) "the program to run"
        specs <- readIORef (fSpecs f)
        map (map textBinArg . psArgs) specs `shouldBe` [["a;b", "&&", "$HOME", "*", "'q'"]]

  describe "startProgram does not block the tick (design D5/bhv 1)" $ do
    it "returns Right () before a slow program finishes" $
      withFake (\_ -> threadDelay 300_000 >> pure (Right (exit0 "" 0))) (\_ _ -> errSid) $ \f -> do
        r <- startProgram (fDeps f) simple sampleStart
        r `shouldBe` Right ()
        readIORef (fWrites f) `shouldReturn` 0
        row0 <- readIORef (fRow f)
        crStatus row0 `shouldBe` CrPending
        waitUntil "the completion write" $ (>= 1) <$> readIORef (fWrites f)
        readIORef (fRow f) >>= \row -> crStatus row `shouldBe` CrCompleted

  describe "completion (design D5)" $ do
    it "exit 0, box off, no output: Completed, no session, output fields set, announces" $
      withFake (\_ -> pure (Right (exit0 "" 0))) (\_ _ -> errSid) $ \f -> do
        _ <- startProgram (fDeps f) simple sampleStart
        waitUntil "the completion write" $ (>= 1) <$> readIORef (fWrites f)
        row <- readIORef (fRow f)
        crStatus row `shouldBe` CrCompleted
        crError row `shouldBe` Nothing
        -- crEndedAt is when the completion happened, not the run's start time.
        crEndedAt row `shouldSatisfy` maybe False (/= sampleStart)
        crSessionId row `shouldBe` ""
        crOutput row `shouldBe` Just ""
        crOutputChars row `shouldBe` Just 0
        readIORef (fPrompts f) `shouldReturn` []
        readIORef (fAnnounces f) `shouldReturn` 1
        readIORef (fOnFailed f) `shouldReturn` []

    it "exit 0, box off, output printed: Completed with the output, no session" $
      withFake (\_ -> pure (Right (exit0 "hello" 5))) (\_ _ -> errSid) $ \f -> do
        _ <- startProgram (fDeps f) simple sampleStart
        waitUntil "the completion write" $ (>= 1) <$> readIORef (fWrites f)
        row <- readIORef (fRow f)
        crStatus row `shouldBe` CrCompleted
        crOutput row `shouldBe` Just "hello"
        crOutputChars row `shouldBe` Just 5
        readIORef (fPrompts f) `shouldReturn` []

    it "exit 0, box on, output printed: one session with the composed prompt; row stays Running" $
      withFake (\_ -> pure (Right (exit0 "hello" 5))) (\_ _ -> pure (Right sid1)) $ \f -> do
        let job = programJob (CronProgram "~/bin/check-mail" "" Nothing True "tell me")
        _ <- startProgram (fDeps f) job sampleStart
        waitForPrompt f
        prompts <- readIORef (fPrompts f)
        case prompts of
          (p : _) -> do
            ("The scheduled program printed:" `T.isPrefixOf` p) `shouldBe` True
            ("hello" `T.isInfixOf` p) `shouldBe` True
            ("tell me" `T.isInfixOf` p) `shouldBe` True
            ("cut off" `T.isInfixOf` p) `shouldBe` False
          [] -> fail "no prompt recorded"
        row <- readIORef (fRow f)
        crStatus row `shouldBe` CrRunning
        crSessionId row `shouldBe` sessionIdText sid1
        crOutput row `shouldBe` Just "hello"
        readIORef (fAnnounces f) `shouldReturn` 1
        readIORef (fOnFailed f) `shouldReturn` []

    it "exit 0, box on, nothing printed (blank prefix): no session, Completed" $
      withFake (\_ -> pure (Right (exit0 "   " 3))) (\_ _ -> errSid) $ \f -> do
        let job = programJob (CronProgram "~/bin/check-mail" "" Nothing True "tell me")
        _ <- startProgram (fDeps f) job sampleStart
        waitUntil "the completion write" $ (>= 1) <$> readIORef (fWrites f)
        row <- readIORef (fRow f)
        crStatus row `shouldBe` CrCompleted
        readIORef (fPrompts f) `shouldReturn` []

    it "exit 0, box on, output cut: the session prompt carries the cut line" $
      withFake (\_ -> pure (Right (exit0 (T.replicate 4000 "a") 12340))) (\_ _ -> errSid) $ \f -> do
        let job = programJob (CronProgram "~/bin/check-mail" "" Nothing True "")
        _ <- startProgram (fDeps f) job sampleStart
        waitForPrompt f
        prompts <- readIORef (fPrompts f)
        case prompts of
          (p : _) -> ("… cut off (12,340 characters in all)" `T.isInfixOf` p) `shouldBe` True
          [] -> fail "no prompt recorded"

    it "PeTimedOut n: Failed 'stopped after n seconds', output kept, rdOnFailed called" $
      withFake (\_ -> pure (Right (ProgramOutcome (PeTimedOut 42) "partial" 7))) (\_ _ -> errSid) $ \f -> do
        _ <- startProgram (fDeps f) simple sampleStart
        waitUntil "the completion write" $ (>= 1) <$> readIORef (fWrites f)
        row <- readIORef (fRow f)
        crStatus row `shouldBe` CrFailed
        crError row `shouldBe` Just "stopped after 42 seconds"
        crOutput row `shouldBe` Just "partial"
        crOutputChars row `shouldBe` Just 7
        readIORef (fOnFailed f) `shouldReturn` ["stopped after 42 seconds"]
        readIORef (fAnnounces f) `shouldReturn` 1

    it "PeExited 1: Failed 'exited with status 1', output kept, rdOnFailed called" $
      withFake (\_ -> pure (Right (ProgramOutcome (PeExited 1) "oops" 4))) (\_ _ -> errSid) $ \f -> do
        _ <- startProgram (fDeps f) simple sampleStart
        waitUntil "the completion write" $ (>= 1) <$> readIORef (fWrites f)
        row <- readIORef (fRow f)
        crStatus row `shouldBe` CrFailed
        crError row `shouldBe` Just "exited with status 1"
        crOutput row `shouldBe` Just "oops"
        readIORef (fOnFailed f) `shouldReturn` ["exited with status 1"]

    it "rdRun Left: Failed with that text, no output fields, rdOnFailed called" $
      withFake (\_ -> pure (Left "could not spawn: boom")) (\_ _ -> errSid) $ \f -> do
        _ <- startProgram (fDeps f) simple sampleStart
        waitUntil "the completion write" $ (>= 1) <$> readIORef (fWrites f)
        row <- readIORef (fRow f)
        crStatus row `shouldBe` CrFailed
        crError row `shouldBe` Just "could not spawn: boom"
        crOutput row `shouldBe` Nothing
        crOutputChars row `shouldBe` Nothing
        readIORef (fOnFailed f) `shouldReturn` ["could not spawn: boom"]

    it "session-open Left: Failed with that text, output kept, rdOnFailed called" $
      withFake (\_ -> pure (Right (exit0 "hello" 5))) (\_ _ -> pure (Left "session refused")) $ \f -> do
        let job = programJob (CronProgram "~/bin/check-mail" "" Nothing True "tell me")
        _ <- startProgram (fDeps f) job sampleStart
        waitUntil "the completion write" $ (>= 1) <$> readIORef (fWrites f)
        row <- readIORef (fRow f)
        crStatus row `shouldBe` CrFailed
        crError row `shouldBe` Just "session refused"
        crOutput row `shouldBe` Just "hello"
        readIORef (fOnFailed f) `shouldReturn` ["session refused"]

    it "an exception escaping the executor is a failed run (not a wedged Running row)" $
      withFake (\_ -> throwIO (ErrorCall "executor exploded")) (\_ _ -> errSid) $ \f -> do
        _ <- startProgram (fDeps f) simple sampleStart
        waitUntil "the completion write" $ (>= 1) <$> readIORef (fWrites f)
        row <- readIORef (fRow f)
        crStatus row `shouldBe` CrFailed
        crError row `shouldSatisfy` maybe False ("executor exploded" `T.isInfixOf`)
        readIORef (fOnFailed f) `shouldReturn` [fromMaybe "" (crError row)]

    it "a timed-out run's crEndedAt is the completion time, not the start" $
      withFake (\_ -> pure (Right (ProgramOutcome (PeTimedOut 42) "" 0))) (\_ _ -> errSid) $ \f -> do
        _ <- startProgram (fDeps f) simple sampleStart
        waitUntil "the completion write" $ (>= 1) <$> readIORef (fWrites f)
        row <- readIORef (fRow f)
        crStartedAt row `shouldBe` sampleStart
        crEndedAt row `shouldSatisfy` maybe False (/= sampleStart)

    it "completion for an older start time leaves a newer row alone" $
      withFake (\_ -> pure (Right (exit0 "hello" 5))) (\_ _ -> errSid) $ \f -> do
        let otherStart = UTCTime (fromGregorian 2026 12 31) (secondsToDiffTime (10 * 3600))
        writeIORef (fRow f) (pendingRow otherStart)
        _ <- startProgram (fDeps f) simple sampleStart
        waitUntil "the completion write" $ (>= 1) <$> readIORef (fWrites f)
        row <- readIORef (fRow f)
        crStatus row `shouldBe` CrPending
        crStartedAt row `shouldBe` otherStart
        crOutput row `shouldBe` Nothing

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

sid1 :: SessionId
sid1 = mkSystemSessionId "sess-1"

errSid :: IO (Either Text SessionId)
errSid = pure (Left "unexpected session open")

isLeftWith :: Text -> Either Text a -> Bool
isLeftWith pre (Left e) = pre `T.isPrefixOf` e
isLeftWith _ (Right _) = False

waitForPrompt :: Fake -> IO ()
waitForPrompt f = waitUntil "the session open" $ do
  ps <- readIORef (fPrompts f)
  pure (not (null ps))

waitFor :: Int -> IORef [a] -> String -> IO ()
waitFor n ref what = waitUntil what $ (>= n) . length <$> readIORef ref
