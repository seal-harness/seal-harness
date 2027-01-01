{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.Runtime.Delegation.ConcurrentSpec (spec) where

import Control.Concurrent (ThreadId, forkIO, killThread, myThreadId, threadDelay)
import Control.Concurrent.MVar (newEmptyMVar, takeMVar)
import Control.Exception (AsyncException (..), SomeException, fromException, throwIO, try)
import Control.Monad (forever, unless, void)
import Seal.Agent.Loop (ChildStopKind (..), childStopKind)
import Data.IORef (newIORef, readIORef, atomicModifyIORef', modifyIORef', writeIORef)
import Data.List (nub)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (fromGregorian)
import Data.Time.Clock (UTCTime (..), diffUTCTime, getCurrentTime)
import Test.Hspec

import Seal.Agent.Def.Types (AgentDef (..), AgentDefId (..))
import Seal.Agent.Runtime.Delegation
import Seal.Core.Types (ModelId (..), SessionId, mkSystemSessionId)
import Seal.Security.Policy (AllowList (..))

fixedTime :: UTCTime
fixedTime = UTCTime (fromGregorian 2026 1 1) 0

stubDef :: Text -> AgentDef
stubDef defId = AgentDef
  { adId          = AgentDefId defId
  , adName        = defId <> " Name"
  , adProvider    = "test"
  , adModel       = ModelId "test-model"
  , adSystem      = Nothing
  , adTools       = AllowAll
  , adGroup       = Nothing
  , adRole        = Nothing
  , adDescription = Nothing
    , adAllowSpawn = Nothing
  , adCreatedAt   = fixedTime
  , adUpdatedAt   = fixedTime
  , adSession     = mkSystemSessionId "test-session"
  }

mkSessionMinter :: IO (IO SessionId)
mkSessionMinter = do
  ref <- newIORef (0 :: Int)
  pure $ do
    n <- atomicModifyIORef' ref (\x -> let y = x + 1 in (y, x))
    pure (mkSystemSessionId ("child-" <> T.pack (show n)))

mkResolver
  :: AgentWorkerBuilder
  -> IO (ChildTask -> IO (Either Text (AgentDef, AgentWorkerBuilder, SessionId)))
mkResolver worker = do
  minter <- mkSessionMinter
  let defId = "test-def"
  pure $ \_task -> do
    sid <- minter
    pure (Right (stubDef defId, worker, sid))

delayedWorker
  :: Int
  -> AgentWorkerBuilder
delayedWorker ms _def sid task _hooks = do
  threadDelay (ms * 1000)
  pure (ChildWorkerOutcome
          (Just ("done: " <> ctGoal task))
          CerCompleted
          0 0 (Just sid))

variableDelayWorker :: AgentWorkerBuilder
variableDelayWorker _def sid task _hooks = do
  let ms = readGoalMs (ctGoal task)
  threadDelay (ms * 1000)
  pure (ChildWorkerOutcome
          (Just ("done: " <> ctGoal task))
          CerCompleted
          0 0 (Just sid))

readGoalMs :: Text -> Int
readGoalMs t = case reads (T.unpack t) of
  [(n, _)] -> n
  _        -> 50

safeHead :: [a] -> a
safeHead (x:_) = x
safeHead []    = error "safeHead: empty list (caller should have asserted length first)"

mkBatch :: Int -> Text -> DelegateInput
mkBatch n goal = DiBatch [ ChildTask "test-def" goal Nothing Nothing False Nothing Nothing True | _ <- [1..n] ]

mkVariableBatch :: [Text] -> DelegateInput
mkVariableBatch goals = DiBatch [ ChildTask "test-def" g Nothing Nothing False Nothing Nothing True | g <- goals ]

runWith
  :: DelegateInput
  -> AgentWorkerBuilder
  -> IO (Either Text [ChildResult])
runWith input worker = do
  pauseFlag <- newSpawnPauseFlag
  resolver <- mkResolver worker
  runDelegate defaultDelegationConfig pauseFlag Nothing 0 input resolver

runWithConcurrency
  :: Int
  -> DelegateInput
  -> AgentWorkerBuilder
  -> IO (Either Text [ChildResult])
runWithConcurrency maxConc input worker = do
  pauseFlag <- newSpawnPauseFlag
  resolver <- mkResolver worker
  let cfg = defaultDelegationConfig { dcMaxConcurrentChildren = Just maxConc }
  runDelegate cfg pauseFlag Nothing 0 input resolver

timeIt :: IO a -> IO (a, Double)
timeIt act = do
  start <- getCurrentTime
  a <- act
  end <- getCurrentTime
  pure (a, realToFrac (end `diffUTCTime` start))

data ActivitySpy = ActivitySpy
  { asActivity :: ParentActivity
  , asTouches :: IO Int
  , asStop :: IO ()
  }

mkActivitySpy :: IO ActivitySpy
mkActivitySpy = do
  cell <- newEmptyMVar
  touches <- newIORef (0 :: Int)
  spyTid <- forkIO $ forever $ do
    takeMVar cell
    modifyIORef' touches (+ 1)
  pure ActivitySpy
    { asActivity = ParentActivity cell
    , asTouches = readIORef touches
    , asStop = killThread spyTid
    }

waitUntil :: Int -> IO Bool -> Expectation
waitUntil budgetMicros check = loop budgetMicros
  where
    loop remaining
      | remaining <= 0 = expectationFailure "waitUntil: condition not met before budget expired"
      | otherwise = do
          ok <- check
          unless ok $ do
            threadDelay 5000
            loop (remaining - 5000)

spec :: Spec
spec = describe "Seal.Agent.Runtime.Delegation.Concurrent" $ do

  describe "batch of 3 concurrent children — all succeed" $ do
    it "returns 3 results, all CsCompleted, with correct summaries" $ do
      let batch = mkBatch 3 "work"
      eResults <- runWith batch (delayedWorker 100)
      case eResults of
        Left err -> expectationFailure ("expected Right, got Left: " <> T.unpack err)
        Right results -> do
          length results `shouldBe` 3
          all ((== CsCompleted) . crStatus) results `shouldBe` True
          all (\r -> case crSummary r of
                  Just s -> "done: work" `T.isInfixOf` s
                  Nothing -> False) results
            `shouldBe` True

  describe "parallel execution — 3 children @100ms, total wall < 250ms" $ do
    it "completes in less than 250ms (proving concurrency, not serialization)" $ do
      let batch = mkBatch 3 "work"
      (eResults, elapsed) <- timeIt (runWith batch (delayedWorker 100))
      case eResults of
        Left err -> expectationFailure ("expected Right, got Left: " <> T.unpack err)
        Right results -> do
          length results `shouldBe` 3
          elapsed `shouldSatisfy` (< 0.250)

  describe "result order preservation — tasks complete out of order, results stay in task order" $ do
    it "task indices are 0,1,2 in order even though task 0 is slowest" $ do
      let batch = mkVariableBatch ["200", "50", "10"]
      eResults <- runWith batch variableDelayWorker
      case eResults of
        Left err -> expectationFailure ("expected Right, got Left: " <> T.unpack err)
        Right results -> do
          length results `shouldBe` 3
          map crTaskIndex results `shouldBe` [0, 1, 2]
          crSummary (safeHead results) `shouldBe` Just "done: 200"
          crSummary (results !! 1) `shouldBe` Just "done: 50"
          crSummary (results !! 2) `shouldBe` Just "done: 10"

  describe "error isolation — one child throws, siblings still complete" $ do
    it "task 1 throws, tasks 0 and 2 are CsCompleted, task 1 is CsError" $ do
      let selectiveWorker _def sid task _hooks =
            case ctGoal task of
              "throw" -> throwIO (userError "kaboom")
              _       -> do
                threadDelay 50000
                pure (ChildWorkerOutcome
                        (Just ("done: " <> ctGoal task))
                        CerCompleted 0 0 (Just sid))
          batch = mkVariableBatch ["normal-a", "throw", "normal-b"]
      eResults <- runWith batch selectiveWorker
      case eResults of
        Left err -> expectationFailure ("expected Right, got Left: " <> T.unpack err)
        Right results -> do
          length results `shouldBe` 3
          crStatus (safeHead results) `shouldBe` CsCompleted
          crStatus (results !! 1) `shouldBe` CsError
          crStatus (results !! 2) `shouldBe` CsCompleted
          crSummary (results !! 1) `shouldSatisfy` maybe False ("kaboom" `T.isInfixOf`)
          crError (results !! 1) `shouldSatisfy` maybe False ("kaboom" `T.isInfixOf`)
          crSummary (safeHead results) `shouldBe` Just "done: normal-a"
          crSummary (results !! 2) `shouldBe` Just "done: normal-b"

  describe "timeout isolation — one child reports CerTimeout, siblings still complete" $ do
    it "task 1 returns CerTimeout, tasks 0 and 2 are CsCompleted" $ do
      let selectiveWorker _def sid task _hooks =
            case ctGoal task of
              "slow" -> pure (ChildWorkerOutcome
                               (Just "timed out")
                               CerTimeout 0 0 (Just sid))
              _      -> do
                threadDelay 50000
                pure (ChildWorkerOutcome
                        (Just ("done: " <> ctGoal task))
                        CerCompleted 0 0 (Just sid))
          batch = mkVariableBatch ["fast-a", "slow", "fast-b"]
      eResults <- runWith batch selectiveWorker
      case eResults of
        Left err -> expectationFailure ("expected Right, got Left: " <> T.unpack err)
        Right results -> do
          length results `shouldBe` 3
          crStatus (safeHead results) `shouldBe` CsCompleted
          crStatus (results !! 1) `shouldBe` CsTimeout
          crStatus (results !! 2) `shouldBe` CsCompleted

  describe "unique subagent IDs — 5 concurrent children get distinct IDs" $ do
    it "all 5 subagent IDs are unique" $ do
      let batch = mkBatch 5 "work"
      eResults <- runWith batch (delayedWorker 50)
      case eResults of
        Left err -> expectationFailure ("expected Right, got Left: " <> T.unpack err)
        Right results -> do
          length results `shouldBe` 5
          let sids = map (subagentIdText . crSubagentId) results
          length (nub sids) `shouldBe` 5

  describe "concurrency cap = 1 — 3 children @100ms serialize (~300ms total)" $ do
    it "total wall time >= 280ms (proving serialization)" $ do
      let batch = mkBatch 3 "work"
      (eResults, elapsed) <- timeIt (runWithConcurrency 1 batch (delayedWorker 100))
      case eResults of
        Left err -> expectationFailure ("expected Right, got Left: " <> T.unpack err)
        Right results -> do
          length results `shouldBe` 3
          all ((== CsCompleted) . crStatus) results `shouldBe` True
          elapsed `shouldSatisfy` (>= 0.280)

  describe "concurrency cap = 2 — 4 children @100ms in 2 waves (~200ms total)" $ do
    it "total wall time < 350ms (2 waves of 2, not 4 × 100ms)" $ do
      let batch = mkBatch 4 "work"
      (eResults, elapsed) <- timeIt (runWithConcurrency 2 batch (delayedWorker 100))
      case eResults of
        Left err -> expectationFailure ("expected Right, got Left: " <> T.unpack err)
        Right results -> do
          length results `shouldBe` 4
          all ((== CsCompleted) . crStatus) results `shouldBe` True
          elapsed `shouldSatisfy` (< 0.350)

  describe "single-task — no thread pool, synchronous result" $ do
    it "returns 1 result with CsCompleted" $ do
      let input = DiSingle (ChildTask "test-def" "solo work" Nothing Nothing False Nothing Nothing True)
      eResults <- runWith input (delayedWorker 50)
      case eResults of
        Left err -> expectationFailure ("expected Right, got Left: " <> T.unpack err)
        Right results -> do
          length results `shouldBe` 1
          crStatus (safeHead results) `shouldBe` CsCompleted
          crSummary (safeHead results) `shouldBe` Just "done: solo work"
          crTaskIndex (safeHead results) `shouldBe` 0

  describe "empty batch — rejected with error" $ do
    it "returns Left \"No tasks provided.\"" $ do
      let input = DiBatch []
      eResults <- runWith input (delayedWorker 10)
      case eResults of
        Left err -> err `shouldBe` "No tasks provided."
        Right _ -> expectationFailure "expected Left, got Right"

  describe "spawn-pause flag — blocks new delegation" $ do
    it "returns Left when the pause flag is set" $ do
      pauseFlag <- newSpawnPauseFlag
      _ <- setSpawnPaused pauseFlag True
      resolver <- mkResolver (delayedWorker 10)
      let input = DiSingle (ChildTask "test-def" "work" Nothing Nothing False Nothing Nothing True)
      eResults <- runDelegate defaultDelegationConfig pauseFlag Nothing 0 input resolver
      case eResults of
        Left err -> err `shouldSatisfy` ("paused" `T.isInfixOf`)
        Right _ -> expectationFailure "expected Left (paused), got Right"

  describe "async-exception truthfulness — ThreadKilled escapes runDelegate" $ do
    it "a worker throwing ThreadKilled propagates out of runDelegate instead of becoming Right [CsError]" $ do
      let killedWorker _def _sid _task _hooks = throwIO ThreadKilled
          task = ChildTask "test-def" "doomed to be killed" Nothing Nothing False Nothing Nothing True
      runWith (DiSingle task) killedWorker
        `shouldThrow` (== ThreadKilled)

  describe "catchChildSync" $ do
    it "invokes the handler for a synchronous exception" $ do
      e <- catchChildSync (throwIO (userError "sync boom")) pure
      show (e :: SomeException) `shouldContain` "sync boom"
    it "rethrows ThreadKilled instead of invoking the handler" $

      catchChildSync (throwIO ThreadKilled) (pure . Just . show)
        `shouldThrow` (== ThreadKilled)

  describe "runChildWithTimeout" $ do
    it "returns Nothing for a worker that outlives the budget" $ do
      let slowWorker = do
            threadDelay 5000000
            pure (ChildWorkerOutcome (Just "too late") CerCompleted 0 0 Nothing)
      r <- runChildWithTimeout 50000 slowWorker
      case r of
        Nothing -> pure ()
        Just _  -> expectationFailure "expected Nothing for an over-budget worker, got Just"
    it "returns Just the outcome for a worker that finishes within the budget" $ do
      let fastWorker = pure (ChildWorkerOutcome (Just "done") CerCompleted 0 0 Nothing)
      r <- runChildWithTimeout 50000 fastWorker
      case r of
        Nothing -> expectationFailure "expected Just for a within-budget worker, got Nothing"
        Just o -> do
          cwoSummary o `shouldBe` Just "done"
          cwoExitReason o `shouldBe` CerCompleted

  describe "withHeartbeat" $ do
    let tickMicros = 20000

    it "keeps touching the parent-activity cell while a normal action runs, and stops once it returns" $ do
      spy <- mkActivitySpy
      withHeartbeat (Just (asActivity spy)) tickMicros (threadDelay 100000)
      during <- asTouches spy
      during `shouldSatisfy` (>= 1)
      threadDelay (3 * tickMicros)
      c1 <- asTouches spy
      threadDelay (3 * tickMicros)
      c2 <- asTouches spy
      c2 `shouldBe` c1
      asStop spy

    it "stops the heartbeat when the action propagates ThreadKilled (AGENT_STOP's kill)" $ do
      spy <- mkActivitySpy
      r <- try (withHeartbeat (Just (asActivity spy)) tickMicros (throwIO ThreadKilled) :: IO ())
      case r of
        Left e -> fromException e `shouldBe` (Just ThreadKilled :: Maybe AsyncException)
        Right () -> expectationFailure "expected ThreadKilled to propagate out of withHeartbeat, got ()"
      threadDelay (3 * tickMicros)
      c1 <- asTouches spy
      threadDelay (3 * tickMicros)
      c2 <- asTouches spy
      c2 `shouldBe` c1
      asStop spy

    it "stops the heartbeat when the running thread is killed from outside (the production AGENT_STOP shape)" $ do
      spy <- mkActivitySpy
      selfTid <- myThreadId
      void (forkIO (threadDelay 20000 >> killThread selfTid))
      r <- try (withHeartbeat (Just (asActivity spy)) tickMicros (threadDelay 5000000) :: IO ())
      case r of
        Left e -> fromException e `shouldBe` (Just ThreadKilled :: Maybe AsyncException)
        Right () -> expectationFailure "expected ThreadKilled to propagate out of withHeartbeat, got ()"
      threadDelay (3 * tickMicros)
      c1 <- asTouches spy
      threadDelay (3 * tickMicros)
      c2 <- asTouches spy
      c2 `shouldBe` c1
      asStop spy

  ------------------------------------------------------------------
  -- 16. Async path: a ThreadKilled worker is truthful
  ------------------------------------------------------------------
  -- AGENT_STOP kills the registered child thread (aiThreadId) with
  -- ThreadKilled. On the async path the kill lands in the forked worker
  -- thread; WU-1's seam makes it propagate out of runWorker, so the
  -- completion callback must NOT fire — a stopped child is not a child
  -- that "completed with an error". The heartbeat bracket on this path
  -- is the same 'withHeartbeat' call as the sync path; the 30s
  -- production tick makes direct leak observation here cost 30s+, so
  -- the leak-kill itself is covered by the 'withHeartbeat' unit tests
  -- above at a 20ms tick (structural coverage for this call site).
  describe "runDelegateAsync — a ThreadKilled worker registers but never delivers a completion" $ do
    it "spawn callback fires, completion callback never does" $ do
      spy <- mkActivitySpy
      startedRef <- newIORef False
      resultsRef <- newIORef ([] :: [ChildResult])
      spawnedRef <- newIORef ([] :: [ThreadId])
      pauseFlag <- newSpawnPauseFlag
      minter <- mkSessionMinter
      let killedWorker _def _sid _task _hooks = do
            writeIORef startedRef True
            throwIO ThreadKilled
          resolver _task = pure (Right (stubDef "test-def", killedWorker))
          onDone r = modifyIORef' resultsRef (r :)
          onSpawn _sid _def _childSid tid = modifyIORef' spawnedRef (tid :)
          task = ChildTask "test-def" "async kill" Nothing Nothing False Nothing Nothing True
      eSpawned <- runDelegateAsync defaultDelegationConfig pauseFlag (Just (asActivity spy)) 0
                    (DiSingle task) resolver onDone onSpawn minter (const (pure ()))
      case eSpawned of
        Left err -> expectationFailure ("expected Right, got Left: " <> T.unpack err)
        Right sis -> length sis `shouldBe` 1
      waitUntil 500000 (readIORef startedRef)
      threadDelay 60000
      results <- readIORef resultsRef
      length results `shouldBe` 0
      spawned <- readIORef spawnedRef
      length spawned `shouldBe` 1
      asStop spy

  describe "childStopKind (WU-2)" $ do
    it "classifies the max-turns marker" $
      childStopKind "(stopped: reached the 90-turn limit for this message. Ask again to continue, or raise `max_turns` in config.toml.)"
        `shouldBe` Just CskMaxTurns
    it "classifies the provider-error marker" $
      childStopKind "anthropic/claude-opus-4> provider error: rate limited"
        `shouldBe` Just CskProviderError
    it "classifies the retry-exhausted marker" $
      childStopKind "ollama/llama3> The model returned an unusable response (no text or tool calls) after 3 attempts. This is typically a temporary model issue — try sending your message again. Details are in the session's seal.log."
        `shouldBe` Just CskRetryExhausted
    it "classifies the truncation marker" $
      childStopKind "ollama/llama3> partial\n\n(stopped: response truncated at the 4096-token output limit after 3 continuation attempts. Send any message to continue.)"
        `shouldBe` Just CskTruncation
    it "classifies the abort marker (exact)" $
      childStopKind "(stopped)" `shouldBe` Just CskAbort
    it "classifies the abort marker after partial text" $
      childStopKind "partial answer\n\n(stopped)" `shouldBe` Just CskAbort
    it "does not classify a genuine final answer" $
      childStopKind "Here is your answer: the build succeeded." `shouldBe` Nothing
    it "does not classify text that merely mentions stopping" $
      childStopKind "I stopped the server and restarted it." `shouldBe` Nothing
