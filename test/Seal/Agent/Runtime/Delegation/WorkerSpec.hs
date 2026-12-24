{-# LANGUAGE OverloadedStrings #-}
-- | Pure-function tests for the W2 delegation mechanics (issue #154):
-- the role-aware child blocklist, the effective-role resolver, and the
-- def-tools intersection. The integration behavior (nested AGENT_START,
-- depth plumb) lives in Gateway.AgentIntegrationSpec.
module Seal.Agent.Runtime.Delegation.WorkerSpec (spec) where

import Control.Exception (SomeException, catch, throwIO)
import Data.Aeson (Value (..), object, withObject, (.:), (.:?), (.=))
import Data.Aeson.Types (parseMaybe)
import Data.ByteString.Char8 qualified as BS8
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Control.Monad (join)
import Data.List (findIndex)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime, diffUTCTime, getCurrentTime)
import System.Directory
  ( createDirectoryIfMissing, doesDirectoryExist, doesFileExist )
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Test.QuickCheck

import Seal.Agent.Def.Types (AgentDef (..), AgentDefId (..), agentDefIdText)
import Seal.Agent.Runtime.AgentRecord (AgentRecord (..), AgentState (..), readAgentRecord)
import Seal.Agent.Runtime.Delegation ( ChildExitReason (..)
  , ChildProviderInfo (..)
  , ChildResult (..)
  , ChildRunHooks (..)
  , ChildStatus (..)
  , ChildTask (..)
  , ChildWorkerOutcome (..)
  , RepoSpec (..)
  , SubagentId (..)
  )
import Seal.Agent.Runtime.Delegation.Worker
import Seal.Core.TurnEngine (broadcastSessionEntries)
import Seal.Gateway.StreamBroker (newStreamBroker, readEntryCursor)
import Seal.Channel.Caps (AskPrompt (..), ChannelCaps)
import Seal.Config.Machines (localMachineName, mkMachineName)
import Seal.Config.File
  ( defaultMaxTurns, defaultMaxModelRetries, defaultModelRetryBaseDelayMs )
import Seal.Config.Paths
  ( SealPaths (..), agentSessionDir, sessionDir, sessionEntriesPath, sessionMetaPath )
import Seal.Core.Types
  ( ModelId (..), OpName (..), SessionId, ToolCallId (..), mkSystemSessionId
  , sessionIdText )
import Seal.Handles.AskReply (AskKind (..), newApprovalCache, noPromptReply)
import Seal.Handles.Transcript
  ( IndexedTranscriptWrite (..), appendCompletionToSidecar, itwRecordAndAck
  , readAndClearCompletions, readEntries, withIndexedTranscript )
import Seal.ISA.Opcode (Opcode (..), OpResult (..))
import Seal.ISA.Ops.Agent (completionMessage)
import Seal.ISA.Registry (lookupOp, mkRegistry)
import Seal.ISA.RepeatDetect (newSessionRepeatRegistry, lookupOrCreateRepeatTrack)
import Seal.Logging.Logger (testSealLogger)
import Seal.Providers.Class
  ( CompletionResponse (..), ContentBlock (..), Provider (..), SomeProvider (..)
  , StopReason (..), ToolResultPart (..), Usage (..) )
import Seal.Security.Policy (AllowList (..), AutonomyLevel (..))
import Seal.Session.Meta (SessionMeta (..), readSessionMeta)
import Seal.Session.Store (saveChildSessionMeta, saveSessionMeta)
import Seal.SourceControl.Clone (stubCloneDeps)
import Seal.TestHelpers.Arbitrary ()
import Seal.TestHelpers.ScriptProvider (ScriptProvider (..))
import Seal.Tools.Exec.UIO (uioLiftIO)
import Seal.Tools.Exec.Abort (newAbortFlag)
import Seal.Tools.Exec.UIO.Internal
  (mkRemoteUntrustedIOStub, mkTestUIOEnv)
import Seal.Tools.Timeout (defaultToolTimeoutConfig)
import Seal.Agent.StreamTimeout (defaultStreamTimeoutConfig)
import Seal.Transcript.Entries (EntryKind (..), EntryRecord (..))
import Seal.Types.App (runApp)
import Seal.Types.Config (defaultConfig)
import Seal.Types.Env (mkEnv)
import Seal.Util.StrictIO (decodeFileStrict)
import System.FilePath ((</>))

agentStart :: OpName
agentStart = OpName "AGENT_START"

-- | A provider that pops one scripted response per call and counts the calls,
-- so a test can assert how many model attempts a turn actually made. The
-- count is the observable for @max_model_retries@: retries are loop-internal,
-- but every retry is another @complete@.
newtype CountingProvider = CountingProvider (IORef [CompletionResponse], IORef Int)

instance Provider CountingProvider where
  complete (CountingProvider (scriptRef, countRef)) _ = do
    modifyIORef' countRef (+ 1)
    let pop rs = case rs of
          (r : rest) -> (rest, r)
          []         -> ([], CompletionResponse [CbText "done"] StopEnd (Usage 0 0))
    fmap Right (atomicModifyIORef' scriptRef pop)
  listModels _ = pure (Right [])

-- | One response that carries neither text nor a tool call: what the loop
-- calls a degenerate response and retries.
degenerateResponse :: CompletionResponse
degenerateResponse = CompletionResponse [] StopEnd (Usage 0 0)

-- | A response that asks for a tool call and never answers: a turn that will
-- keep going until the loop's own budget stops it. The opcode need not exist
-- in the child's registry — an unknown tool still consumes a turn.
toolUseResponse :: Text -> CompletionResponse
toolUseResponse tid =
  CompletionResponse [CbToolUse (ToolCallId tid) agentStart Null] StopToolUse (Usage 0 0)

spec :: Spec
spec = describe "Seal.Agent.Runtime.Delegation.Worker" $ do
  describe "childBlocklist" $ do
    it "always drops AGENT_START (the gated nested op is the enforcement)" $ do
      Set.member agentStart (childBlocklist (Just "leaf") True) `shouldBe` False
      Set.member agentStart (childBlocklist Nothing True) `shouldBe` False
      Set.member agentStart (childBlocklist (Just "orchestrator") True) `shouldBe` False
      Set.member agentStart (childBlocklist (Just "orchestrator") False) `shouldBe` False

    it "always blocks the rest of the blocklist (membership)" $ do
      let bl = childBlocklist (Just "orchestrator") True
      Set.member (OpName "AGENT_DEF_WRITE") bl `shouldBe` True
      Set.member (OpName "AGENT_DEF_DELETE") bl `shouldBe` True
      Set.member (OpName "AGENT_INSTANCES") bl `shouldBe` True
      Set.member (OpName "AGENT_STATUS") bl `shouldBe` True
      Set.member (OpName "AGENT_STOP") bl `shouldBe` True
      Set.member (OpName "AGENT_INTERRUPT") bl `shouldBe` True

    it "is a subset of the static delegationBlocklist (property)" $
      property $ \r e ->
        Set.isSubsetOf (childBlocklist (roleText <$> r) e) delegationBlocklist

  describe "narrowAllowList (role-aware)" $ do
    it "keeps AGENT_START (present-but-rejecting via the gate)" $
      narrowAllowListWith
        (childBlocklist (Just "leaf") True)
        (AllowOnly (Set.fromList [agentStart, OpName "FILE_READ"]))
        `shouldBe` AllowOnly (Set.fromList [agentStart, OpName "FILE_READ"])

  describe "effectiveRole" $ do
    it "orchestrator def + no ctRole = orchestrator" $
      effectiveRole (Just "orchestrator") Nothing `shouldBe` Just "orchestrator"

    it "orchestrator def + ctRole leaf = leaf (narrowing)" $
      effectiveRole (Just "orchestrator") (Just "leaf") `shouldBe` Just "leaf"

    it "orchestrator def + ctRole orchestrator = orchestrator (no-op)" $
      effectiveRole (Just "orchestrator") (Just "orchestrator") `shouldBe` Just "orchestrator"

    it "orchestrator def + garbage ctRole = orchestrator (ignored, not widened)" $
      effectiveRole (Just "orchestrator") (Just "admin") `shouldBe` Just "orchestrator"

    it "leaf def + ctRole orchestrator = leaf (never widened)" $
      effectiveRole (Just "leaf") (Just "orchestrator") `shouldBe` Just "leaf"

    it "leaf def + garbage ctRole = leaf" $
      effectiveRole (Just "leaf") (Just "admin") `shouldBe` Just "leaf"

    it "no def role + anything = leaf" $ do
      effectiveRole Nothing Nothing `shouldBe` Nothing
      effectiveRole Nothing (Just "orchestrator") `shouldBe` Nothing

    it "a leaf def can never be widened by any task input (property)" $
      property $ \ct -> ioProperty $
        case effectiveRole (Just "leaf") (fmap roleText ct) of
          Nothing     -> pure ()
          Just "leaf" -> pure ()
          Just other  -> expectationFailure ("widened to: " <> T.unpack other)

  describe "resolveExitReason (WU-2: structural exit reason)" $ do
    it "a genuine final answer (fanoutDone, summary present) is CerCompleted" $ do
      resolveExitReason (Just "done") True Nothing `shouldBe` CerCompleted
    it "crash reason wins even when a summary leaked in (the WU-1 bug shape)" $ do
      resolveExitReason (Just "child runTurn raised: kaboom") False (Just CerError)
        `shouldBe` CerError
    it "summary text is never treated as completion when the fanout never fired" $ do
      resolveExitReason (Just "(stopped: reached the 90-turn limit for this message. Ask again to continue, or raise `max_turns` in config.toml.)") False Nothing
        `shouldBe` CerMaxIterations
    it "provider error text classifies to CerError, not completion" $ do
      resolveExitReason (Just "ollama/llama3> provider error: connection refused") False Nothing
        `shouldBe` CerError
    it "retry-exhausted text classifies to CerError" $ do
      resolveExitReason (Just "ollama/llama3> The model returned an unusable response (no text or tool calls) after 3 attempts. This is typically a temporary model issue — try sending your message again. Details are in the session's seal.log.") False Nothing
        `shouldBe` CerError
    it "truncation text classifies to CerError" $ do
      resolveExitReason (Just "ollama/llama3> partial text\n\n(stopped: response truncated at the 4096-token output limit after 3 continuation attempts. Send any message to continue.)") False Nothing
        `shouldBe` CerError
    it "abort text (exact (stopped)) classifies to CerInterrupted" $ do
      resolveExitReason (Just "(stopped)") False Nothing `shouldBe` CerInterrupted
    it "a stopped reply's text classifies to CerInterrupted even though its fan-out fired" $ do
      resolveExitReason (Just "partial answer\n\n(stopped)") True Nothing `shouldBe` CerInterrupted
      resolveExitReason (Just "(stopped)") True Nothing `shouldBe` CerInterrupted
    it "non-completion with no summary is CerMaxIterations (preserved residual)" $ do
      resolveExitReason Nothing False Nothing `shouldBe` CerMaxIterations
    it "fanoutDone with no summary is still CerCompleted (fanout is the completion signal)" $ do
      resolveExitReason Nothing True Nothing`shouldBe` CerCompleted
    it "a fanoutDone text that happens to contain an abort marker is STILL CerCompleted (crash reason absent — real answers win)" $ do
      resolveExitReason (Just "I did the work, then typed (stopped) as part of my answer") True Nothing
        `shouldBe` CerCompleted

  describe "the child's durable run record is written before the provider resolves" $ do
    it "still records the run when the provider fails to resolve" $
      -- The case the record exists for: a sub-agent that never starts has no
      -- transcript at all (the worker returns before opening one), so without
      -- a record written ahead of resolution this child leaves an empty
      -- directory and the operator is told nothing.
      withSystemTempDirectory "seal-worker-record" $ \tmp -> do
        anchorRef <- newIORef Nothing
        lineageRef <- newIORef Nothing
        deps0 <- mkWorkerDepsIO tmp anchorRef lineageRef
        let deps = deps0 { dwdResolveProvider = \_def -> pure (Left "no provider key") }
            childSid = mkSystemSessionId "child"
            parentSid = dwdParentSid deps
        hooks <- mkHooks
        _ <- mkDelegateWorker deps sampleAgentDef childSid
               (ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing) hooks
        mRec <- readAgentRecord (agentSessionDir (dwdPaths deps) parentSid childSid)
        case mRec of
          Nothing -> expectationFailure "no run record was written"
          Just rec -> do
            arState rec `shouldBe` AgentRunning
            arAgent rec `shouldBe` agentDefIdText (adId sampleAgentDef)
            arParentSession rec `shouldBe` parentSid

    it "records the child's own provider and model" $
      withSystemTempDirectory "seal-worker-record" $ \tmp -> do
        anchorRef <- newIORef Nothing
        lineageRef <- newIORef Nothing
        deps0 <- mkWorkerDepsIO tmp anchorRef lineageRef
        ref <- newIORef []
        let deps = deps0
              { dwdResolveProvider = \_def ->
                  pure (Right (SomeProvider (ScriptProvider ref), ModelId "glm-5"
                             , ChildProviderInfo "ollama-cloud" Nothing Nothing))
              }
            childSid = mkSystemSessionId "child"
            parentSid = dwdParentSid deps
        hooks <- mkHooks
        _ <- mkDelegateWorker deps sampleAgentDef childSid
               (ChildTask "a1" "go" Nothing Nothing False Nothing Nothing) hooks
        mRec <- readAgentRecord (agentSessionDir (dwdPaths deps) parentSid childSid)
        (mRec >>= arModel) `shouldBe` Just "glm-5"

  describe "dwdOnEntry receives the child's session id (WU-5)" $ do
    it "the on-entry hook is called with the child's sid, not the parent's" $ do
      withSystemTempDirectory "seal-worker-onentry" $ \tmp -> do
        hookSidRef <- newIORef (Nothing :: Maybe SessionId)
        anchorRef <- newIORef Nothing
        lineageRef <- newIORef Nothing
        deps0 <- mkWorkerDepsIO tmp anchorRef lineageRef
        let deps = deps0 { dwdOnEntry = writeIORef hookSidRef . Just }
            worker = mkDelegateWorker deps
            task = ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing
            childSid = mkSystemSessionId "child"
        hooks <- mkHooks
        _ <- worker sampleAgentDef childSid task hooks
        -- The worker completes (ScriptProvider yields "done"); the hook
        -- must have fired with the CHILD's sid.
        mSeen <- readIORef hookSidRef
        mSeen `shouldBe` Just childSid

  describe "dwdRunStarted (a handoff session shows as working)" $ do
    let runWith :: Bool -> (FilePath -> IO DelegationWorkerDeps) -> IO [Either SessionId Bool]
        runWith topLevel mkDeps = withSystemTempDirectory "seal-worker-run" $ \tmp -> do
          seen <- newIORef []
          deps0 <- mkDeps tmp
          let deps = deps0
                { dwdTopLevel = topLevel
                , dwdRunStarted = \sid -> do
                    modifyIORef' seen (Left sid :)
                    pure (\ok -> modifyIORef' seen (Right ok :))
                }
          hooks <- mkHooks
          _ <- mkDelegateWorker deps sampleAgentDef (mkSystemSessionId "child")
                 (ChildTask "a1" "go" Nothing Nothing True Nothing Nothing) hooks
          reverse <$> readIORef seen
        child = mkSystemSessionId "child"
    it "tells when the run starts and that it completed" $
      runWith True sampleWorkerDeps `shouldReturn` [Left child, Right True]
    it "tells that a crashed run did not complete" $
      runWith True mkCrashingWorkerDepsIO `shouldReturn` [Left child, Right False]
    it "says nothing for a nested child, which its parent stands for" $
      runWith False sampleWorkerDeps `shouldReturn` []

  describe "broadcastSessionEntries — production path (WU-5)" $ do
    -- The reviewer-found gap: the sid-threading test proves the hook
    -- receives the child's sid, but nothing exercised the PRODUCTION
    -- helper. These tests run the real helper against a real broker.
    it "a handoff child's entries are live-broadcast while it runs (cursor advances)" $ do
      withSystemTempDirectory "seal-wu5-broadcast" $ \tmp -> do
        broker <- newStreamBroker 4
        let paths = samplePaths tmp
            childSid = mkSystemSessionId "handoff-child"
        deps0 <- sampleWorkerDeps tmp
        let deps = deps0
              { dwdTopLevel = True
              , dwdOnEntry = broadcastSessionEntries (Just broker) paths
              }
            worker = mkDelegateWorker deps
            task = ChildTask (agentDefIdText (adId sampleAgentDef)) "continue the work"
                             Nothing Nothing True Nothing Nothing
        hooks <- mkHooks
        _ <- worker sampleAgentDef childSid task hooks
                  `catch` \(_e :: SomeException) ->
                    pure (ChildWorkerOutcome Nothing CerError 0 0 (Just childSid))
        -- The worker recorded at least one transcript entry (the task
        -- goal) and the hook broadcast it: the broker's per-session
        -- entry cursor for the child must be > 0.
        cursor <- readEntryCursor broker childSid
        cursor `shouldSatisfy` (> 0)

    it "a nested child's entries ARE broadcast, because the reader resolves the child dir" $ do
      -- This was a recorded limitation: 'broadcastSessionEntries' looked the
      -- session's meta up with a top-level-only reader and read its transcript
      -- from @sessions/<sid>@, so a nested child's entries were never
      -- broadcast and the cursor stayed 0. Both halves were fixed —
      -- 'readSessionMeta' locates the session, and the transcript reader
      -- resolves the child dir — so a nested child now behaves like any other
      -- session. Pinned in the positive direction so a regression to the old
      -- behaviour is caught rather than silently restoring the limitation.
      withSystemTempDirectory "seal-wu5-nested" $ \tmp -> do
        broker <- newStreamBroker 4
        let paths = samplePaths tmp
            childSid = mkSystemSessionId "nested-child"
        deps0 <- sampleWorkerDeps tmp
        let deps = deps0
              { dwdTopLevel = False
              , dwdOnEntry = broadcastSessionEntries (Just broker) paths
              }
            worker = mkDelegateWorker deps
            task = ChildTask (agentDefIdText (adId sampleAgentDef)) "continue the work"
                             Nothing Nothing False Nothing Nothing
        hooks <- mkHooks
        _ <- worker sampleAgentDef childSid task hooks
                  `catch` \(_e :: SomeException) ->
                    pure (ChildWorkerOutcome Nothing CerError 0 0 (Just childSid))
        cursor <- readEntryCursor broker childSid
        cursor `shouldSatisfy` (> 0)

  describe "loop limits come from config, not from the worker (#160)" $ do
    -- The bug: the worker built the child's AgentEnv from literals —
    -- aeMaxTurns = 90, aeMaxModelRetries = 3, aeRetryBaseDelayMs = 1000 — so a
    -- delegated session (AGENT_START child and AGENT_MANAGE handoff alike)
    -- ignored config.toml, while a top-level turn honoured it
    -- (TurnEngine.hs:909 feeding Env.hs:275). Each test below drives a REAL
    -- child turn whose behaviour depends on the value, so reverting the fix
    -- turns the test red. They assert what the child DID, never that a field
    -- was assigned.

    it "the child stops at the configured max_turns, not at 90" $
      withSystemTempDirectory "seal-worker-maxturns" $ \tmp -> do
        -- The child asks for a tool call on every response and never produces
        -- a final answer, so the only thing that can end the turn is the turn
        -- budget. A 2-turn budget stops it on the third iteration. (The
        -- opcode is not in the child's registry, so each call returns an
        -- error result — an error result still consumes a turn, which is what
        -- this test is measuring.)
        countRef <- newIORef 0
        scriptRef <- newIORef (repeat (toolUseResponse "t1"))
        deps0 <- mkDepsWithProvider tmp
                 (SomeProvider (CountingProvider (scriptRef, countRef)))
        let deps = deps0 { dwdMaxTurns = 2 }
            worker = mkDelegateWorker deps
            task = ChildTask "a1" "go" Nothing Nothing False Nothing Nothing
            childSid = mkSystemSessionId "child"
        hooks <- mkHooks
        outcome <- worker sampleAgentDef childSid task hooks
        cwoExitReason outcome `shouldBe` CerMaxIterations
        cwoSummary outcome `shouldSatisfy` maybe False
          ("(stopped: reached the 2-turn limit" `T.isInfixOf`)

    it "the child retries a failed model call only as many times as configured" $
      withSystemTempDirectory "seal-worker-retries" $ \tmp -> do
        -- Every response is degenerate, so each attempt is a retry until the
        -- budget runs out. max_model_retries = 1 means two attempts total
        -- (the first call plus one retry), not four (the old literal 3).
        countRef <- newIORef 0
        scriptRef <- newIORef (repeat degenerateResponse)
        deps0 <- mkDepsWithProvider tmp
                 (SomeProvider (CountingProvider (scriptRef, countRef)))
        let deps = deps0 { dwdMaxModelRetries = 1, dwdRetryBaseDelayMs = 1 }
            worker = mkDelegateWorker deps
            task = ChildTask "a1" "go" Nothing Nothing False Nothing Nothing
            childSid = mkSystemSessionId "child"
        hooks <- mkHooks
        _ <- worker sampleAgentDef childSid task hooks
        -- 1 initial call + 1 retry. The `repeat` script means a run that
        -- honoured the old literal 3 would make 4 calls instead.
        readIORef countRef `shouldReturn` 2

    it "the child retry delay follows the configured base delay" $
      withSystemTempDirectory "seal-worker-delay" $ \tmp -> do
        -- One degenerate response, then a real answer: exactly one retry, so
        -- the wall time is one backoff — base * 2^0, i.e. the base itself.
        -- The assertion is bounded on BOTH sides so it pins the configured
        -- value rather than merely "waited at all": 40ms sits far below the
        -- old literal (1000ms) and far above the ~2ms the rest of the turn
        -- costs. A one-sided "> 0.25s" would pass under the literal 1000 and
        -- prove nothing, which is exactly what the mutation check catches.
        countRef <- newIORef 0
        scriptRef <- newIORef [degenerateResponse, CompletionResponse [CbText "ok"] StopEnd (Usage 0 0)]
        deps0 <- mkDepsWithProvider tmp
                 (SomeProvider (CountingProvider (scriptRef, countRef)))
        let deps = deps0 { dwdMaxModelRetries = 3, dwdRetryBaseDelayMs = 40 }
            worker = mkDelegateWorker deps
            task = ChildTask "a1" "go" Nothing Nothing False Nothing Nothing
            childSid = mkSystemSessionId "child"
        hooks <- mkHooks
        start <- getCurrentTime
        _ <- worker sampleAgentDef childSid task hooks
        end <- getCurrentTime
        readIORef countRef `shouldReturn` 2
        let elapsed = realToFrac (diffUTCTime end start) :: Double
        elapsed `shouldSatisfy` (> 0.030)
        elapsed `shouldSatisfy` (< 0.500)

    it "a child with the default deps still gets the compiled-in budget (no behaviour change when unconfigured)" $
      withSystemTempDirectory "seal-worker-defaults" $ \tmp -> do
        -- 'sampleWorkerDeps' carries the compiled-in defaults, which is what a
        -- worker resolves an absent config.toml to. This pins that the plumbing
        -- did not change the unconfigured behaviour.
        deps <- sampleWorkerDeps tmp
        dwdMaxTurns deps `shouldBe` defaultMaxTurns
        dwdMaxModelRetries deps `shouldBe` defaultMaxModelRetries
        dwdRetryBaseDelayMs deps `shouldBe` defaultModelRetryBaseDelayMs

  describe "mkDelegateWorker exit reason (WU-2 behavioral)" $ do
    it "normal completion reports CerCompleted with the final answer as summary" $ do
      withSystemTempDirectory "seal-worker-exit" $ \tmp -> do
        anchorRef <- newIORef Nothing
        lineageRef <- newIORef Nothing
        deps <- mkWorkerDepsIO tmp anchorRef lineageRef
        let worker = mkDelegateWorker deps
            task = ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing
            childSid = mkSystemSessionId "child"
        hooks <- mkHooks
        outcome <- worker sampleAgentDef childSid task hooks
        cwoExitReason outcome `shouldBe` CerCompleted
        cwoSummary outcome `shouldBe` Just "ollama/llama3> done"
        -- ^ deliverFinal is called with the channel-prefixed text
        --   (Loop.hs: "deliverFinal alreadySentText (prefix <> ...)");
        --   the fan-out hook (aeOnStop) captures it verbatim.
    it "a synchronously crashing runTurn yields CerError with NO summary (the reason is structural, not textual)" $ do
      withSystemTempDirectory "seal-worker-crash" $ \tmp -> do
        deps <- mkCrashingWorkerDepsIO tmp
        let worker = mkDelegateWorker deps
            task = ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing
            childSid = mkSystemSessionId "child"
        hooks <- mkHooks
        outcome <- worker sampleAgentDef childSid task hooks
        cwoExitReason outcome `shouldBe` CerError
        cwoSummary outcome `shouldBe` Nothing

  describe "intersectAllowList (def tools ∧ base ops)" $ do
    it "AllowOnly keeps only ops that exist in the base set" $ do
      let base = Set.fromList [agentStart, OpName "FILE_READ"]
      intersectAllowList (AllowOnly (Set.fromList [agentStart, OpName "GHOST_OP"]))
                         (`Set.member` base)
        `shouldBe` AllowOnly (Set.fromList [agentStart])

    it "unknown tool names silently drop (no error)" $ do
      let base = Set.fromList [OpName "FILE_READ"]
      intersectAllowList (AllowOnly (Set.fromList [OpName "GHOST_OP"]))
                         (`Set.member` base)
        `shouldBe` AllowOnly Set.empty

    it "AllowAll stays AllowAll" $
      intersectAllowList AllowAll (`Set.member` Set.empty) `shouldBe` AllowAll

    it "intersection is always a subset of base ops (property)" $
      property $ \allowList ->
        case intersectAllowList allowList (`Set.member` baseSet) of
          AllowOnly xs -> Set.isSubsetOf xs baseSet
          AllowAll     -> True

  describe "childCcPrompt (children cannot prompt — truthful gate denial)" $ do
    it "a gate prompt returns the no-prompt sentinel (the loop maps it to a policy denial)" $
      childCcPrompt (AskPrompt "Allow SHELL_EXEC {}? [y/N] " [] AkGate)
        `shouldReturn` noPromptReply

    it "an ASK_HUMAN prompt returns no reply (today's behavior)" $
      childCcPrompt (AskPrompt "what next?" [] AkAskHuman) `shouldReturn` ""

  describe "mkDelegateWorker workdir anchoring (WU-4)" $ do
    it "calls dwdMkUIOEnv with Just parentWorkdir when ctIsolateWorkdir=False" $ do
      withSystemTempDirectory "seal-worker-anchor" $ \tmp -> do
        anchorRef <- newIORef (Nothing :: Maybe (Maybe FilePath))
        deps <- mkWorkerDepsIO tmp anchorRef =<< newIORef Nothing
        let worker = mkDelegateWorker deps
            task = ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing
            childSid = mkSystemSessionId "child"
        hooks <- mkHooks
        -- The worker may fail (no real provider round-trip is wired),
        -- but dwdMkUIOEnv is called BEFORE runTurn, so the anchor is
        -- captured regardless.
        _ <- worker sampleAgentDef childSid task hooks
          `catch` \(_e :: SomeException) -> pure (ChildWorkerOutcome Nothing CerError 0 0 (Just childSid))
        captured <- readIORef anchorRef
        captured `shouldSatisfy` isJust
        captured `shouldBe` Just (Just "/fake/parent/workdir")

    it "calls dwdMkUIOEnv with Nothing when ctIsolateWorkdir=True" $ do
      withSystemTempDirectory "seal-worker-anchor" $ \tmp -> do
        anchorRef <- newIORef (Nothing :: Maybe (Maybe FilePath))
        deps <- mkWorkerDepsIO tmp anchorRef =<< newIORef Nothing
        let worker = mkDelegateWorker deps
            task = ChildTask "a1" "do the thing" Nothing Nothing True Nothing Nothing
            childSid = mkSystemSessionId "child"
        hooks <- mkHooks
        _ <- worker sampleAgentDef childSid task hooks
          `catch` \(_e :: SomeException) -> pure (ChildWorkerOutcome Nothing CerError 0 0 (Just childSid))
        captured <- readIORef anchorRef
        captured `shouldSatisfy` isJust
        captured `shouldBe` Just Nothing

  describe "mkDelegateWorker child meta persistence (WU3)" $ do
    it "writes session.json with smParent = parent into the child dir" $ do
      withSystemTempDirectory "seal-worker-meta" $ \tmp -> do
        let paths = samplePaths tmp
        -- Seed a parent session.json so the child meta inherits its
        -- provider/model.
        now <- getCurrentTime
        let parentMeta = SessionMeta
              { smId = sampleSession, smProvider = "anthropic"
              , smModel = "claude-opus-4", smChannel = "web"
              , smParent = Nothing
              , smAgent = Nothing, smSystemOverride = Nothing, smAgentName = Nothing
              , smDescription = Nothing
              , smSealFrontMatter = True
              , smRepoUrl = Nothing
              ,smMachine    = Nothing
              , smRepoBranch = Nothing
              , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
              , smCreatedAt = now, smLastActive = now }
        saveSessionMeta paths parentMeta
        anchorRef <- newIORef (Nothing :: Maybe (Maybe FilePath))
        deps <- mkWorkerDepsIO tmp anchorRef =<< newIORef Nothing
        let worker = mkDelegateWorker deps
            task = ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing
            childSid = mkSystemSessionId "child"
        hooks <- mkHooks
        _ <- worker sampleAgentDef childSid task hooks
          `catch` \(_e :: SomeException) -> pure (ChildWorkerOutcome Nothing CerError 0 0 (Just childSid))
        let childMetaPath = agentSessionDir paths sampleSession childSid </> "session.json"
        exists <- doesFileExist childMetaPath
        exists `shouldBe` True
        mMeta <- decodeFileStrict childMetaPath
        fmap smParent mMeta `shouldBe` Just (Just sampleSession)
        fmap smId mMeta `shouldBe` Just childSid
        fmap smChannel mMeta `shouldBe` Just "agent"
        fmap smProvider mMeta `shouldBe` Just "anthropic"
        fmap smModel mMeta `shouldBe` Just "claude-opus-4"

  describe "nested child placement (nested-session-meta WU-1)" $ do
    -- The defect: a child's directory was derived from
    -- @agentSessionDir paths parentSid childSid@, which is correct only when
    -- the PARENT is top-level. For a nested parent the formula invents a
    -- phantom @state/sessions/<parent-sid>/@ that no session owns. Observed in
    -- session 20261213-194258-599: three explorers were mkdir'd under
    -- @sessions/20261214-113836-230-abad/agents/@, a directory belonging to no
    -- session, and then abandoned when provider resolution failed.
    --
    -- These tests pin the corrected placement: a nested child lands under its
    -- grandparent's tree, and no phantom directory is created.

    it "places a level-2 child under its grandparent's tree, with no phantom" $
      withSystemTempDirectory "seal-worker-nested-placement" $ \tmp -> do
        let paths = samplePaths tmp
        -- L0: a top-level session with real files, at state/sessions/<L0>/
        let l0 = sampleSession
        now <- getCurrentTime
        saveSessionMeta paths
          (nestedMeta l0 Nothing "anthropic" "claude-opus-4" now True)
        -- L1: a nested child of L0, at state/sessions/<L0>/agents/<L1>/
        let l1 = mkSystemSessionId "20260701-120001-l1"
            l1Dir = agentSessionDir paths l0 l1
        createDirectoryIfMissing True l1Dir
        saveChildSessionMeta paths (sessionDir paths l0) l1
          (nestedMeta l1 (Just l0) "anthropic" "claude-opus-4" now True)
        -- Spawn L2 from L1. The fixture's default is dwdTopLevel = False.
        anchorRef <- newIORef (Nothing :: Maybe (Maybe FilePath))
        deps0 <- mkWorkerDepsIO tmp anchorRef =<< newIORef Nothing
        let deps = deps0 { dwdParentSid = l1, dwdParentLineage = [l1, l0] }
            worker = mkDelegateWorker deps
            task = ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing
            l2 = mkSystemSessionId "20260701-120002-l2"
        hooks <- mkHooks
        _ <- worker sampleAgentDef l2 task hooks
          `catch` \(_e :: SomeException) ->
            pure (ChildWorkerOutcome Nothing CerError 0 0 (Just l2))
        -- The child's files are under L0's tree, two agents/ levels down.
        let expectedDir = l1Dir </> "agents" </> T.unpack (sessionIdText l2)
        doesFileExist (expectedDir </> "session.json") `shouldReturn` True
        doesFileExist (expectedDir </> "conversation.jsonl") `shouldReturn` True
        -- 'seal.log' is WU-4's job (aeLogPath), not the placement fix; it is
        -- asserted in that work unit's test instead.
        -- And no phantom sibling exists for L1's id.
        doesDirectoryExist (sessionDir paths l1) `shouldReturn` False

    it "gives a nested child its own seal.log (WU-4, #398)" $
      -- Children had 'aeLogPath = Nothing', so 'appendSessionLog' was a no-op
      -- and no child session ever wrote a log. A child that died of a provider
      -- error therefore left nothing an operator could read.
      withSystemTempDirectory "seal-worker-childlog" $ \tmp -> do
        let paths = samplePaths tmp
            l0 = sampleSession
            l1 = mkSystemSessionId "20260701-120001-l1"
            l1Dir = agentSessionDir paths l0 l1
        now <- getCurrentTime
        saveSessionMeta paths (nestedMeta l0 Nothing "anthropic" "claude-opus-4" now True)
        createDirectoryIfMissing True l1Dir
        saveChildSessionMeta paths (sessionDir paths l0) l1
          (nestedMeta l1 (Just l0) "anthropic" "claude-opus-4" now True)
        anchorRef <- newIORef (Nothing :: Maybe (Maybe FilePath))
        deps0 <- mkWorkerDepsIO tmp anchorRef =<< newIORef Nothing
        let deps = deps0 { dwdParentSid = l1, dwdParentLineage = [l1, l0] }
            worker = mkDelegateWorker deps
            task = ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing
            l2 = mkSystemSessionId "20260701-120002-l2"
        hooks <- mkHooks
        _ <- worker sampleAgentDef l2 task hooks
          `catch` \(_e :: SomeException) ->
            pure (ChildWorkerOutcome Nothing CerError 0 0 (Just l2))
        -- The child ran a turn, so its log exists and has content.
        doesFileExist (l1Dir </> "agents" </> T.unpack (sessionIdText l2) </> "seal.log")
          `shouldReturn` True

    it "readSessionMeta finds a nested child's meta (defect A's real fix, WU-3)" $
      -- 'resolveChild' reads the parent's meta through 'readSessionMeta' to
      -- inherit its provider. For a nested parent that function looked only at
      -- 'sessions/<sid>/session.json', which holds nothing, so provider
      -- resolution failed and every depth-3 spawn died before its first turn.
      withSystemTempDirectory "seal-meta-nested" $ \tmp -> do
        let paths = samplePaths tmp
            l0 = sampleSession
            l1 = mkSystemSessionId "20260701-120001-l1"
            l1Dir = agentSessionDir paths l0 l1
        now <- getCurrentTime
        saveSessionMeta paths (nestedMeta l0 Nothing "anthropic" "claude-opus-4" now True)
        createDirectoryIfMissing True l1Dir
        saveChildSessionMeta paths (sessionDir paths l0) l1
          (nestedMeta l1 (Just l0) "anthropic" "claude-opus-4" now True)
        -- The nested child's meta must be readable through the id alone.
        mMeta <- readSessionMeta paths l1
        fmap smId mMeta `shouldBe` Just l1
        fmap smProvider mMeta `shouldBe` Just "anthropic"

    it "readSessionMeta returns Nothing for a directory with no session" $
      -- The phantom holds no session.json. A bare directory must not be
      -- mistaken for a session, or a stale phantom would shadow a real one.
      withSystemTempDirectory "seal-meta-phantom" $ \tmp -> do
        let paths = samplePaths tmp
            ghost = mkSystemSessionId "20260701-120003-ghost"
        createDirectoryIfMissing True (sessionDir paths ghost)
        mMeta <- readSessionMeta paths ghost
        mMeta `shouldBe` (Nothing :: Maybe SessionMeta)

    it "does not create a phantom when re-saving a nested session's meta" $
      -- 'saveSessionMeta' is called on every wake-up turn and on every opcode
      -- dispatch. It used to write to 'sessionMetaPath' (a 'sessionDir'
      -- formula) and 'writeMetaFileAtomic' mkdir'd that path, so a nested
      -- session's wake-up and its tool calls each recreated the phantom. This
      -- pins the locate-first behaviour.
      withSystemTempDirectory "seal-worker-nested-resave" $ \tmp -> do
        let paths = samplePaths tmp
            l0 = sampleSession
            l1 = mkSystemSessionId "20260701-120001-l1"
            l1Dir = agentSessionDir paths l0 l1
        now <- getCurrentTime
        saveSessionMeta paths (nestedMeta l0 Nothing "anthropic" "claude-opus-4" now True)
        createDirectoryIfMissing True l1Dir
        saveChildSessionMeta paths (sessionDir paths l0) l1
          (nestedMeta l1 (Just l0) "anthropic" "claude-opus-4" now True)
        -- Re-saving L1's meta must land in L1's REAL dir, not the phantom.
        saveSessionMeta paths (nestedMeta l1 (Just l0) "anthropic" "claude-opus-4" now True)
        doesFileExist (l1Dir </> "session.json") `shouldReturn` True
        doesDirectoryExist (sessionDir paths l1) `shouldReturn` False
        -- Diagnostic: today the child lands in the PHANTOM instead. This
        -- assertion documents the defect and must keep failing until the
        -- placement is fixed; it is not part of the corrected contract.
        doesDirectoryExist (sessionDir paths l1 </> "agents")
          `shouldReturn` False

  describe "mkDelegateWorker lineage threading (WU3)" $ do
    it "passes childSid : dwdParentLineage to the child-registry seam" $ do
      withSystemTempDirectory "seal-worker-lineage" $ \tmp -> do
        lineageRef <- newIORef (Nothing :: Maybe [SessionId])
        anchorRef <- newIORef (Nothing :: Maybe (Maybe FilePath))
        deps <- mkWorkerDepsIO tmp anchorRef lineageRef
        let worker = mkDelegateWorker deps
            task = ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing
            childSid = mkSystemSessionId "child"
        hooks <- mkHooks
        _ <- worker sampleAgentDef childSid task hooks
          `catch` \(_e :: SomeException) -> pure (ChildWorkerOutcome Nothing CerError 0 0 (Just childSid))
        captured <- readIORef lineageRef
        -- The seam must receive the CHILD's full lineage: the child's own
        -- id prepended to the parent's baked chain (self first).
        captured `shouldBe` Just [childSid, sampleSession, grandparentSid]

  describe "handoffMachine (where a handoff session runs)" $ do
    let named t = either (error "bad machine name") id (mkMachineName t)
        parentOn m = Just ((callerMeta Nothing Nothing) { smMachine = m })

    it "runs where the calling session runs" $
      handoffMachine (parentOn (Just (named "builder"))) (Just localMachineName)
        `shouldBe` Just (named "builder")

    it "takes the default as it is now when the caller recorded no machine" $ do
      handoffMachine (parentOn Nothing) (Just (named "builder")) `shouldBe` Just (named "builder")
      handoffMachine Nothing (Just localMachineName) `shouldBe` Just localMachineName

    it "records none only when there is no default either" $
      handoffMachine (parentOn Nothing) Nothing `shouldBe` Nothing

  describe "handoffRepo (the one handoff repo rule)" $ do
    let parent r b = Just (callerMeta r b)
        urlOf = fmap rsUrl
        branchOf = fmap rsBranch

    it "inherits both the repo and the branch when nothing is supplied" $ do
      let r = handoffRepo Nothing Nothing (parent (Just "https://a/b.git") (Just "main"))
      urlOf r `shouldBe` Just "https://a/b.git"
      branchOf r `shouldBe` Just (Just "main")

    it "an explicit repo stands alone (no branch carried from another repo)" $ do
      let r = handoffRepo (Just "https://x/y.git") Nothing
                        (parent (Just "https://a/b.git") (Just "main"))
      urlOf r `shouldBe` Just "https://x/y.git"
      branchOf r `shouldBe` Just Nothing

    it "an explicit branch overrides the inherited one (same repo)" $
      branchOf (handoffRepo Nothing (Just "release/1.2")
                  (parent (Just "https://a/b.git") (Just "main")))
        `shouldBe` Just (Just "release/1.2")

    it "an explicit repo + branch is used as given" $
      handoffRepo (Just "https://x/y.git") (Just "dev") Nothing
        `shouldBe` Just (RepoSpec "https://x/y.git" (Just "dev"))

    it "treats blank values on either side as absent" $
      handoffRepo (Just "  ") (Just " ")
        (parent (Just "https://a/b.git") (Just "main"))
        `shouldBe` Just (RepoSpec "https://a/b.git" (Just "main"))

    it "is Nothing when the caller has no repo" $ do
      handoffRepo Nothing Nothing Nothing `shouldBe` Nothing
      handoffRepo Nothing Nothing (parent Nothing (Just "main")) `shouldBe` Nothing

    it "drops an inherited branch that no longer validates" $
      handoffRepo Nothing Nothing (parent (Just "https://a/b.git") (Just "bad branch"))
        `shouldBe` Just (RepoSpec "https://a/b.git" Nothing)

    it "trims the values it carries" $
      handoffRepo (Just "  https://x/y.git  ") (Just "  dev  ") Nothing
        `shouldBe` Just (RepoSpec "https://x/y.git" (Just "dev"))

    it "is idempotent (feeding the result back as explicit changes nothing)" $ do
      let meta = parent (Just "https://a/b.git") (Just "main")
          r = handoffRepo Nothing Nothing meta
      handoffRepo (urlOf r) (join (branchOf r)) meta `shouldBe` r

  describe "readSessionMeta (the single session.json reader)" $ do
    it "round-trips a session meta" $ withSystemTempDirectory "seal-meta-read" $ \tmp -> do
      let paths = samplePaths tmp
      saveSessionMeta paths (sampleMetaWithRepo (Just "https://a/b.git"))
      mMeta <- readSessionMeta paths sampleSession
      fmap smRepoUrl mMeta `shouldBe` Just (Just "https://a/b.git")
      fmap smId mMeta `shouldBe` Just sampleSession

    it "returns Nothing when session.json is missing" $
      withSystemTempDirectory "seal-meta-missing" $ \tmp -> do
        mMeta <- readSessionMeta (samplePaths tmp) (mkSystemSessionId "nope")
        mMeta `shouldBe` (Nothing :: Maybe SessionMeta)

    it "returns Nothing when session.json is undecodable (no throw)" $
      withSystemTempDirectory "seal-meta-bad" $ \tmp -> do
        let paths = samplePaths tmp
        createDirectoryIfMissing True (sessionDir paths sampleSession)
        writeFile (sessionMetaPath paths sampleSession) "not json"
        mMeta <- readSessionMeta paths sampleSession
        mMeta `shouldBe` (Nothing :: Maybe SessionMeta)

  describe "writeHandoffMeta (handoff session meta)" $ do
    it "inherits the caller's repo, binds the def, and has no parent" $
      withSystemTempDirectory "seal-handoff-meta" $ \tmp -> do
        let paths = samplePaths tmp
            childSid = mkSystemSessionId "handoff"
        saveSessionMeta paths (callerMeta (Just "https://a/b.git") (Just "main"))
        runHandoffWorker tmp childSid Nothing
        mMeta <- readSessionMeta paths childSid
        fmap smRepoUrl mMeta `shouldBe` Just (Just "https://a/b.git")
        -- the *branch* is inherited too: same repo, same checkout
        fmap smRepoBranch mMeta `shouldBe` Just (Just "main")
        fmap smParent mMeta `shouldBe` Just Nothing
        fmap smAgent mMeta `shouldBe` Just (Just (adId sampleAgentDef))
        fmap smAgentName mMeta `shouldBe` Just (Just "test-agent")

    it "an explicit repo takes over, with its own branch" $
      withSystemTempDirectory "seal-handoff-meta-explicit" $ \tmp -> do
        let paths = samplePaths tmp
            childSid = mkSystemSessionId "handoff"
        saveSessionMeta paths (callerMeta (Just "https://a/b.git") (Just "main"))
        runHandoffWorker tmp childSid (Just (RepoSpec "https://explicit/x.git" (Just "dev")))
        mMeta <- readSessionMeta paths childSid
        fmap smRepoUrl mMeta `shouldBe` Just (Just "https://explicit/x.git")
        fmap smRepoBranch mMeta `shouldBe` Just (Just "dev")

    it "a blank def name leaves smAgentName Nothing" $
      withSystemTempDirectory "seal-handoff-meta-noname" $ \tmp -> do
        let paths = samplePaths tmp
            childSid = mkSystemSessionId "handoff"
        runHandoffWorkerWith (sampleAgentDef { adName = "   " }) tmp childSid Nothing Nothing
        mMeta <- readSessionMeta paths childSid
        fmap smAgentName mMeta `shouldBe` Just Nothing

  describe "the handoff session's title (#160)" $ do
    -- The caller is the only party that knows what the session is for, so
    -- AGENT_MANAGE action=handoff takes an optional `description` and uses it
    -- as the new session's title (smDescription). Absent, the session keeps
    -- its previous name — the agent's. Titles must be 3-5 words and never name
    -- the repository (the sidebar already shows the repo).

    it "names the session from the task's description" $
      withSystemTempDirectory "seal-handoff-title" $ \tmp -> do
        let paths = samplePaths tmp
            childSid = mkSystemSessionId "handoff"
        saveSessionMeta paths (callerMeta (Just "https://a/b.git") (Just "main"))
        runHandoffWorkerWith sampleAgentDef tmp childSid Nothing (Just "Setup repo step")
        mMeta <- readSessionMeta paths childSid
        fmap smDescription mMeta `shouldBe` Just (Just "Setup repo step")

    it "leaves the session named after its agent when no description was given" $
      withSystemTempDirectory "seal-handoff-notitle" $ \tmp -> do
        let paths = samplePaths tmp
            childSid = mkSystemSessionId "handoff"
        saveSessionMeta paths (callerMeta (Just "https://a/b.git") (Just "main"))
        runHandoffWorkerWith sampleAgentDef tmp childSid Nothing Nothing
        mMeta <- readSessionMeta paths childSid
        -- Today's behaviour: no title, so the UI falls back to the agent's
        -- name (the agent is still bound and named).
        fmap smDescription mMeta `shouldBe` Just Nothing
        fmap smAgentName mMeta `shouldBe` Just (Just "test-agent")

  describe "handoffRepoRegistry" $ do
    it "always contains SETUP_REPO (a def allow-list cannot drop it)" $
      case lookupOp (handoffRepoRegistry stubCloneDeps Full []) (OpName "SETUP_REPO") of
        Just _  -> pure ()
        Nothing -> expectationFailure "SETUP_REPO missing from the handoff repo registry"

  describe "dispatchHandoffRepo (audited SETUP_REPO for the new session)" $ do
    it "dispatches the url and records invocation + result in the transcript" $
      withSystemTempDirectory "seal-handoff-clone" $ \tmp -> do
        let paths = samplePaths tmp
            sid = mkSystemSessionId "handoff"
        createDirectoryIfMissing True (sessionDir paths sid)
        seen <- newIORef []
        runDispatch paths sid seen (OpResult [TrpText "fake cloned"] False (object []))
        readIORef seen `shouldReturn` [("https://a/b.git", Just "main")]
        entries <- readEntries (sessionEntriesPath paths sid)
        let setupEntries = filter isSetupRepoEntry entries
        length setupEntries `shouldBe` 2
        length (filter (Map.member "result" . erMeta) setupEntries) `shouldBe` 1

    it "records an error result and returns normally (no throw)" $
      withSystemTempDirectory "seal-handoff-clone-fail" $ \tmp -> do
        let paths = samplePaths tmp
            sid = mkSystemSessionId "handoff"
        createDirectoryIfMissing True (sessionDir paths sid)
        seen <- newIORef []
        runDispatch paths sid seen (OpResult [TrpText "clone exploded"] True (object []))
        entries <- readEntries (sessionEntriesPath paths sid)
        let setupEntries = filter isSetupRepoEntry entries
        length (filter (Map.member "result" . erMeta) setupEntries) `shouldBe` 1

    it "returns normally when the registry has no SETUP_REPO" $
      withSystemTempDirectory "seal-handoff-clone-missing" $ \tmp -> do
        let paths = samplePaths tmp
            sid = mkSystemSessionId "handoff"
        createDirectoryIfMissing True (sessionDir paths sid)
        logger <- testSealLogger
        appEnv <- mkEnv logger defaultConfig
        abortFlag <- newAbortFlag
        withIndexedTranscript (sessionDir paths sid) $ \h ->
          runApp appEnv (dispatchHandoffRepo h (mkRegistry [])
                          (mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps)
                          defaultToolTimeoutConfig abortFlag
                          (RepoSpec "https://a/b.git" Nothing) Nothing)
        entries <- readEntries (sessionEntriesPath paths sid)
        entries `shouldBe` []

  describe "a child transcript redacts SECRET_MANAGE like the parent's does" $ do
    -- The bug this pins: the transcript writer redacts a secret opcode's
    -- result only when the handle's secret-op set is non-empty, and that set
    -- starts empty ('Transcript.hs':546). The parent turn populates it with
    -- 'itwSetSecretOps'; the delegation worker never did. So for every
    -- sub-agent the redaction was a NO-OP and a 'SECRET_MANAGE get' wrote the
    -- vault plaintext into the CHILD's conversation.jsonl in cleartext.
    --
    -- This drives a whole child turn through the real worker and the real
    -- on-disk writer, so the assertion is about bytes on disk, not a mock.
    let -- Drive one whole child turn through the real worker and the real
        -- on-disk writer, then hand the child's session paths to the
        -- assertion. The opcode under the name SECRET_MANAGE is supplied by
        -- the caller, so one helper covers the get (result) and put
        -- (argument) directions.
        withChildTurn
          :: Opcode
          -> Value
          -> (SealPaths -> SessionId -> IO ())
          -> IO ()
        withChildTurn op input assertion =
          withSystemTempDirectory "seal-child-secret" $ \tmp -> do
            let paths = samplePaths tmp
                childSid = mkSystemSessionId "child"
            anchorRef <- newIORef Nothing
            lineageRef <- newIORef Nothing
            deps0 <- mkWorkerDepsIO tmp anchorRef lineageRef
            providerRef <- newIORef
              [ CompletionResponse
                  [ CbToolUse (ToolCallId "tc1") (OpName "SECRET_MANAGE") input ]
                  StopToolUse
                  (Usage 0 0)
              , CompletionResponse [CbText "done"] StopEnd (Usage 0 0)
              ]
            let deps = deps0
                  { dwdResolveProvider = \_def ->
                      pure (Right ( SomeProvider (ScriptProvider providerRef)
                                 , ModelId "llama3"
                                 , ChildProviderInfo "test" Nothing Nothing ))
                  , dwdChildRegistry = \_lineage _def _depth _role _sid
                                        (_caps :: ChannelCaps) ->
                      pure (mkRegistry [op])
                  }
                task = ChildTask "a1" "use the secret"
                                Nothing Nothing False Nothing Nothing
            hooks <- mkHooks
            _ <- mkDelegateWorker deps sampleAgentDef childSid task hooks
                   `catch` \(_e :: SomeException) ->
                     pure (ChildWorkerOutcome Nothing CerError 0 0 (Just childSid))
            assertion paths childSid

        -- Same turn, but with a caller-chosen final answer, and the worker's
        -- outcome handed back. The final answer is what the loop delivers to
        -- the parent as the child's summary, so it is the value under test.
        withChildTurnEchoing :: Opcode -> Value -> Text -> IO ChildWorkerOutcome
        withChildTurnEchoing op input finalText =
          withSystemTempDirectory "seal-child-secret" $ \tmp -> do
            let childSid = mkSystemSessionId "child"
            anchorRef <- newIORef Nothing
            lineageRef <- newIORef Nothing
            deps0 <- mkWorkerDepsIO tmp anchorRef lineageRef
            providerRef <- newIORef
              [ CompletionResponse
                  [ CbToolUse (ToolCallId "tc1") (OpName "SECRET_MANAGE") input ]
                  StopToolUse
                  (Usage 0 0)
              , CompletionResponse [CbText finalText] StopEnd (Usage 0 0)
              ]
            let deps = deps0
                  { dwdResolveProvider = \_def ->
                      pure (Right ( SomeProvider (ScriptProvider providerRef)
                                 , ModelId "llama3"
                                 , ChildProviderInfo "test" Nothing Nothing ))
                  , dwdChildRegistry = \_lineage _def _depth _role _sid
                                        (_caps :: ChannelCaps) ->
                      pure (mkRegistry [op])
                  }
                task = ChildTask "a1" "use the secret"
                                Nothing Nothing False Nothing Nothing
            hooks <- mkHooks
            mkDelegateWorker deps sampleAgentDef childSid task hooks
              `catch` \(_e :: SomeException) ->
                pure (ChildWorkerOutcome Nothing CerError 0 0 (Just childSid))

        -- The child's conversation.jsonl as text.
        childConv :: SealPaths -> SessionId -> IO String
        childConv paths childSid =
          BS8.unpack <$> BS8.readFile
            (agentSessionDir paths sampleSession childSid </> "conversation.jsonl")

    it "does not write the vault value of a SECRET_MANAGE get to the child's conversation.jsonl" $ do
      -- A stand-in for SECRET_MANAGE: same opcode name (so the production
      -- @secretOpcodes@ set matches it) and a @get@ whose result carries a
      -- canary string. If the child handle's secret-op set is never set, the
      -- canary lands on disk verbatim.
      let canary = "CANARYvaultplaintextDONOTPERSIST"
          secretOp = UntrustedOpcode
            { uoName = OpName "SECRET_MANAGE"
            , uoDesc = "test stand-in for SECRET_MANAGE get"
            , uoInSchema = object []
            , uoOutSchema = object []
            , uoAuthorize = const (Right ())
            , uoRun = \_ -> pure (OpResult [TrpText canary] False (object []))
            }
          getInput = object [ "action" .= ("get" :: Text)
                            , "name"   .= ("GH_TOKEN" :: Text) ]
      withChildTurn secretOp getInput $ \paths childSid -> do
        conv <- childConv paths childSid
        conv `shouldNotContain` T.unpack canary
        conv `shouldContain` "<redacted:secret>"

    it "does not write the argument of a SECRET_MANAGE put to the child's conversation.jsonl" $ do
      -- The other direction, and the same root cause: the argument block of a
      -- secret opcode must be redacted on the child's write path too. The
      -- child never set the secret-op set, so this leaked independently of
      -- whether the result arm was redacted.
      let canary = "CANARYargumentplaintext"
          secretOp = UntrustedOpcode
            { uoName = OpName "SECRET_MANAGE"
            , uoDesc = "test stand-in for SECRET_MANAGE put"
            , uoInSchema = object []
            , uoOutSchema = object []
            , uoAuthorize = const (Right ())
            , uoRun = \_ -> pure (OpResult [TrpText "stored"] False (object []))
            }
          putInput = object [ "action" .= ("put" :: Text)
                            , "name"   .= ("GH_TOKEN" :: Text)
                            , "value"  .= (canary :: Text) ]
      withChildTurn secretOp putInput $ \paths childSid -> do
        conv <- childConv paths childSid
        conv `shouldNotContain` T.unpack canary
        -- The audit trail survives: which action, which key.
        conv `shouldContain` "GH_TOKEN"

    it "does not carry the vault value into the child's SUMMARY when the model echoes it" $ do
      -- The leak the transcript redaction does not reach. The writer scrubs
      -- conversation.jsonl, but the child's final answer is captured for the
      -- parent from the loop's delivery hook, which sees the model's RAW
      -- text. A child that reads a secret and writes it into its reply puts
      -- the plaintext in 'cwoSummary' -- and that summary is what the parent
      -- is told: it goes into the caller's agent-completions.jsonl and then
      -- into the caller's conversation.jsonl.
      let canary = "CANARYchildsummary1234567"
          secretOp = UntrustedOpcode
            { uoName = OpName "SECRET_MANAGE"
            , uoDesc = "test stand-in for SECRET_MANAGE get"
            , uoInSchema = object []
            , uoOutSchema = object []
            , uoAuthorize = const (Right ())
            , uoRun = \_ -> pure (OpResult [TrpText canary] False (object []))
            }
          getInput = object [ "action" .= ("get" :: Text)
                            , "name"   .= ("GH_TOKEN" :: Text) ]
      outcome <- withChildTurnEchoing secretOp getInput ("the token is " <> canary)
      case cwoSummary outcome of
        Nothing -> pure ()
        Just s  -> T.unpack s `shouldNotContain` T.unpack canary

    it "keeps the value out of the caller's sidecar AND the injected parent message" $ do
      -- The second-order half. The summary the worker reports becomes the
      -- parent's copy of the child's answer: 'completionMessage' embeds it,
      -- 'appendCompletionToSidecar' writes it to the caller's
      -- agent-completions.jsonl, and the turn engine reads that file back and
      -- injects it into the caller's conversation. Neither the sidecar nor the
      -- parent's conversation has the child's raw values to harvest from --
      -- the child's own disk copy was already scrubbed -- so the value can
      -- only be stopped before it leaves the loop.
      let canary = "CANARYparentchain1234567"
          secretOp = UntrustedOpcode
            { uoName = OpName "SECRET_MANAGE"
            , uoDesc = "test stand-in for SECRET_MANAGE get"
            , uoInSchema = object []
            , uoOutSchema = object []
            , uoAuthorize = const (Right ())
            , uoRun = \_ -> pure (OpResult [TrpText canary] False (object []))
            }
          getInput = object [ "action" .= ("get" :: Text)
                            , "name"   .= ("GH_TOKEN" :: Text) ]
      outcome <- withChildTurnEchoing secretOp getInput ("the token is " <> canary)
      withSystemTempDirectory "seal-parent-chain" $ \tmp -> do
        let paths = samplePaths tmp
            result = ChildResult
              { crTaskIndex = 0
              , crStatus = CsCompleted
              , crSummary = cwoSummary outcome
              , crExitReason = CerCompleted
              , crDurationSeconds = 0.1
              , crSubagentId = SubagentId "sa-a1-00000001"
              , crTokensInput = 0
              , crTokensOutput = 0
              , crToolTrace = []
              , crError = Nothing
              , crFilesRead = []
              , crFilesWritten = []
              , crChildSession = Just (mkSystemSessionId "child")
              , crProvider = Nothing
              }
        -- The caller's session dir exists in production (its transcript
        -- lives there); create it so the sidecar write lands.
        createDirectoryIfMissing True (sessionDir paths sampleSession)
        -- 1. The sidecar the parent is told through.
        appendCompletionToSidecar paths sampleSession (completionMessage result)
        sidecar <- BS8.unpack <$> BS8.readFile
          (sessionDir paths sampleSession </> "agent-completions.jsonl")
        sidecar `shouldNotContain` T.unpack canary

        -- 2. The read-back, and the message the turn engine injects into the
        --    parent's conversation.jsonl.
        completions <- readAndClearCompletions paths sampleSession
        length completions `shouldBe` 1
        now <- getCurrentTime
        withIndexedTranscript (sessionDir paths sampleSession) $ \h ->
          itwRecordAndAck h (IndexedTranscriptWrite completions
            EntryRecord
              { erId = ""
              , erTimestamp = now
              , erKind = EKHarness
              , erConvLen = length completions
              , erEnvelope = Nothing
              , erUsage = Nothing
              , erStop = Nothing
              , erDurationMs = Nothing
              , erHarness = Nothing
              , erCorrelation = Nothing
              , erMeta = Map.empty
              })
        parentConv <- BS8.unpack <$> BS8.readFile
          (sessionDir paths sampleSession </> "conversation.jsonl")
        parentConv `shouldNotContain` T.unpack canary

  describe "mkDelegateWorker handoff repo checkout ordering" $ do
    it "the SETUP_REPO invocation precedes the first request entry" $
      withSystemTempDirectory "seal-handoff-order" $ \tmp -> do
        let paths = samplePaths tmp
            childSid = mkSystemSessionId "handoff"
        saveSessionMeta paths (callerMeta (Just "https://a/b.git") (Just "main"))
        runHandoffWorker tmp childSid Nothing
        entries <- readEntries (sessionEntriesPath paths childSid)
        let idxSetup = findIndex isSetupRepoEntry entries
            idxFirstReq = findIndex ((== EKRequest) . erKind) entries
        idxSetup `shouldSatisfy` isJust
        idxFirstReq `shouldSatisfy` isJust
        (idxSetup, idxFirstReq) `shouldSatisfy` uncurry (<)

  where
    roleText :: Text -> Text
    roleText t = case T.strip t of
      "" -> "leaf"
      r  -> r

-- Placeholder base set for the intersection property (the real base ops
-- list lives in buildChildRegistry; the property only needs SOME universe).
baseSet :: Set.Set OpName
baseSet = Set.fromList
  [ agentStart, OpName "FILE_READ", OpName "FILE_WRITE", OpName "MEMORY_READ" ]

-- | Like 'mkWorkerDepsIO', but 'dwdOnEntry' throws synchronously. The
-- on-entry hook fires inside 'runTurn' (after each transcript-entry
-- write), i.e. INSIDE the guarded region — the sync exception reaches
-- the 'catchChildSync' guard rather than escaping the worker. This is
-- the production crash shape (any sync exception inside the child's
-- turn): WU-2 must report the reason structurally, never as a fake
-- summary in the outcome.
mkCrashingWorkerDepsIO :: FilePath -> IO DelegationWorkerDeps
mkCrashingWorkerDepsIO tmp = do
  anchorRef <- newIORef Nothing
  lineageRef <- newIORef Nothing
  deps <- mkWorkerDepsIO tmp anchorRef lineageRef
  pure deps
    { dwdOnEntry = \_ -> throwIO (userError "crash: on-entry hook blew up")
    }

-- ---------------------------------------------------------------------------
-- WU-4 workdir anchoring + WU3 lineage test helpers
-- ---------------------------------------------------------------------------

sampleSession :: SessionId
sampleSession = mkSystemSessionId "parent"

-- | A fixed ancestor of 'sampleSession' so the lineage chain in the
-- worker-deps tests is more than one entry long.
grandparentSid :: SessionId
grandparentSid = mkSystemSessionId "grandparent"

sampleAgentDef :: AgentDef
sampleAgentDef = AgentDef
  { adId = AgentDefId "a1"
  , adName = "test-agent"
  , adProvider = "ollama"
  , adModel = ModelId "llama3"
  , adSystem = Nothing
  , adTools = AllowAll
  , adGroup = Nothing
  , adRole = Nothing
  , adDescription = Nothing
, adAllowSpawn = Nothing
  , adCreatedAt = read "1970-01-01 00:00:00 UTC"
  , adUpdatedAt = read "1970-01-01 00:00:00 UTC"
  , adSession = sampleSession
  }

-- | Build the 'DelegationWorkerDeps' for the anchoring + lineage tests.
-- The 'dwdMkUIOEnv' records the anchor arg and the 'dwdChildRegistry'
-- records its lineage argument (both to their IORefs) and return stubs.
-- The provider resolver returns a 'ScriptProvider' that immediately
-- yields @\"done\"@ so runTurn completes (or at least reaches the
-- dwdMkUIOEnv call before any failure).
-- | Build a 'SessionMeta' for the nested-placement tests without repeating the
-- fifteen fields at every call site. 'sealFrontMatter' is a parameter because
-- one test exercises the non-front-matter path.
nestedMeta :: SessionId -> Maybe SessionId -> Text -> Text -> UTCTime -> Bool
           -> SessionMeta
nestedMeta sid mParent prov mdl now frontMatter = SessionMeta
  { smId = sid, smProvider = prov, smModel = mdl, smChannel = "agent"
  , smParent = mParent
  , smAgent = Nothing, smSystemOverride = Nothing, smAgentName = Nothing
  , smDescription = Nothing
  , smSealFrontMatter = frontMatter
  , smRepoUrl = Nothing, smMachine = Nothing, smRepoBranch = Nothing
  , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
  , smCreatedAt = now, smLastActive = now }

mkWorkerDepsIO
  :: FilePath -> IORef (Maybe (Maybe FilePath)) -> IORef (Maybe [SessionId])
  -> IO DelegationWorkerDeps
mkWorkerDepsIO tmp anchorRef lineageRef = do
  logger <- testSealLogger
  appEnv <- mkEnv logger defaultConfig
  approvals <- newApprovalCache
  repeatReg <- newSessionRepeatRegistry
  -- A nested child is now placed under its PARENT's real directory, which the
  -- worker resolves with 'locateSession'. Seed the parent so the lookup
  -- succeeds: a fixture whose parent has no directory would (correctly) refuse
  -- to place the child at all.
  let paths' = samplePaths tmp
  -- Seed the parent ONLY when nothing is there yet: several tests write their
  -- own parent meta (repo, provider) before building deps, and must win.
  parentExists <- doesFileExist (sessionDir paths' sampleSession </> "session.json")
  now <- getCurrentTime
  if parentExists
    then pure ()
    else saveSessionMeta paths'
           (nestedMeta sampleSession Nothing "test" "llama3" now True)
  pure DelegationWorkerDeps
    { dwdPaths = paths'
    , dwdParentSid = sampleSession
    , dwdParentLineage = [sampleSession, grandparentSid]
    , dwdAppEnv = appEnv
    , dwdMkUIOEnv = \anchor _childSid -> do
        writeIORef anchorRef (Just anchor)
        pure (mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps)
    , dwdParentWorkdir = Just "/fake/parent/workdir"
    , dwdAutonomy = Full
    , dwdApprovals = approvals
    , dwdOnDemand = False
    , dwdParentDepth = 0
    , dwdResolveProvider = \_def -> do
        ref <- newIORef []
        pure (Right (SomeProvider (ScriptProvider ref), ModelId "llama3", ChildProviderInfo "test" Nothing Nothing))
    , dwdResolveProviderOverride = Nothing
    , dwdUnionDefBackend = error "dwdUnionDefBackend: unused (no nested AGENT_START in this test)"
    , dwdChildRegistry = \lineage _def _depth _role _sid (_caps :: ChannelCaps) -> do
        writeIORef lineageRef (Just lineage)
        pure (mkRegistry [])
    , dwdChildSystemPrompt = \_ _ -> pure Nothing
    , dwdOnEntry = \_ -> pure ()
    , dwdChannel = "test"
    , dwdAbortFlag = const newAbortFlag
    , dwdRepeatTrack = lookupOrCreateRepeatTrack repeatReg
      -- ^ Mirrors the production wiring (TurnEngine.buildWorker): the
      -- registry is created once per test deps-build, the worker resolves
      -- the CHILD's own track from the minted child sid at spawn time
      -- (session-read hardening WU4).
    , dwdToolTimeout = defaultToolTimeoutConfig
    , dwdStreamTimeout = defaultStreamTimeoutConfig
    -- The loop limits: the fixture uses the compiled-in defaults (a real
    -- config.toml is not on this path), which is also what a worker given an
    -- absent config resolves to. The config-plumbing tests override these.
    , dwdMaxTurns = defaultMaxTurns
    , dwdMaxModelRetries = defaultMaxModelRetries
    , dwdRetryBaseDelayMs = defaultModelRetryBaseDelayMs
    , dwdTopLevel = False
    , dwdRunStarted = \_ -> pure (const (pure ()))
    }

-- | Worker deps whose child provider is the caller's — for the loop-limit
-- tests, where what the child DOES (how many attempts it makes, what budget
-- stops it) is the assertion. Everything else is the standard fixture.
mkDepsWithProvider :: FilePath -> SomeProvider -> IO DelegationWorkerDeps
mkDepsWithProvider tmp prov = do
  deps <- sampleWorkerDeps tmp
  pure deps
    { dwdResolveProvider = \_def ->
        pure (Right (prov, ModelId "llama3", ChildProviderInfo "test" Nothing Nothing))
    }

-- | A minimal 'SealPaths' fixture rooted at @tmp@.
-- | Worker deps for the broadcast tests: the standard fixture with the
-- on-entry hook overridden by the caller and a Nothing-refs setup.
sampleWorkerDeps :: FilePath -> IO DelegationWorkerDeps
sampleWorkerDeps tmp = do
  anchorRef <- newIORef Nothing
  lineageRef <- newIORef Nothing
  mkWorkerDepsIO tmp anchorRef lineageRef

samplePaths :: FilePath -> SealPaths
samplePaths tmp = SealPaths
  { spHome = tmp
  , spConfig = tmp </> "config"
  , spState = tmp </> "state"
  , spKeys = tmp </> "keys"
  , spCache = tmp </> "cache"
  }

-- | Construct the 'ChildRunHooks' accumulators (all empty/fresh).
mkHooks :: IO ChildRunHooks
mkHooks = do
  traceRef <- newIORef []
  readRef <- newIORef []
  writtenRef <- newIORef []
  interruptedRef <- newIORef False
  providerRef <- newIORef Nothing
  pure (ChildRunHooks traceRef readRef writtenRef interruptedRef providerRef)

-- | A minimal 'SessionMeta' for @parent@ carrying the given repo.
sampleMetaWithRepo :: Maybe Text -> SessionMeta
sampleMetaWithRepo mRepo = SessionMeta
  { smId = sampleSession
  , smProvider = "anthropic"
  , smModel = "claude-opus-4"
  , smChannel = "cli"
  , smParent = Nothing
  , smAgent = Nothing
  , smSystemOverride = Nothing
  , smAgentName = Nothing
  , smDescription = Nothing
  , smSealFrontMatter = True
  , smRepoUrl = mRepo
  ,smMachine    = Nothing
  , smRepoBranch = Nothing
  , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
  , smCreatedAt = t
  , smLastActive = t
  }
  where
    t = read "1970-01-01 00:00:00 UTC"

-- | A caller session meta with a repo *and* a branch.
callerMeta :: Maybe Text -> Maybe Text -> SessionMeta
callerMeta mRepo mBranch = (sampleMetaWithRepo mRepo) { smRepoBranch = mBranch }

-- | A fake SETUP_REPO that records the URL it was handed and returns a
-- canned result (no clone): lets 'dispatchHandoffRepo' be tested without a
-- real git binary or credentials.
fakeSetupRepoOp :: IORef [(Text, Maybe Text)] -> OpResult -> Opcode
fakeSetupRepoOp seen result = UntrustedOpcode
  { uoName = OpName "SETUP_REPO"
  , uoDesc = "test fake SETUP_REPO"
  , uoInSchema = object []
  , uoOutSchema = object []
  , uoAuthorize = const (Right ())
  , uoRun = \v -> do
      uioLiftIO $ case parseMaybe (withObject "in" (\o -> (,) <$> o .: "url" <*> o .:? "branch")) v of
        Just arg -> modifyIORef' seen (<> [arg])
        Nothing  -> pure ()
      pure result
  }

-- | Is this transcript entry a SETUP_REPO invocation/result record?
isSetupRepoEntry :: EntryRecord -> Bool
isSetupRepoEntry e = case Map.lookup "op" (erMeta e) of
  Nothing -> False
  Just v  -> (parseMaybe (withObject "op" (.: "name")) v :: Maybe Text) == Just "SETUP_REPO"

-- | Dispatch a fake SETUP_REPO through 'dispatchHandoffRepo' against a real
-- (temporary) transcript.
runDispatch :: SealPaths -> SessionId -> IORef [(Text, Maybe Text)] -> OpResult -> IO ()
runDispatch paths sid seen result = do
  logger <- testSealLogger
  appEnv <- mkEnv logger defaultConfig
  abortFlag <- newAbortFlag
  withIndexedTranscript (sessionDir paths sid) $ \h ->
    runApp appEnv (dispatchHandoffRepo h
                    (mkRegistry [fakeSetupRepoOp seen result])
                    (mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps)
                    defaultToolTimeoutConfig abortFlag
                    (RepoSpec "https://a/b.git" (Just "main")) (Just "web"))

-- | Run the delegation worker in TOP-LEVEL (handoff) mode: own workdir
-- (@ctIsolateWorkdir@) and the given explicit repo.
runHandoffWorker :: FilePath -> SessionId -> Maybe RepoSpec -> IO ()
runHandoffWorker tmp childSid mRepo =
  runHandoffWorkerWith sampleAgentDef tmp childSid mRepo Nothing

runHandoffWorkerWith :: AgentDef -> FilePath -> SessionId -> Maybe RepoSpec -> Maybe Text -> IO ()
runHandoffWorkerWith agentDef tmp childSid mRepo mTitle = do
  anchorRef <- newIORef (Nothing :: Maybe (Maybe FilePath))
  deps0 <- mkWorkerDepsIO tmp anchorRef =<< newIORef Nothing
  let deps = deps0 { dwdTopLevel = True }
      worker = mkDelegateWorker deps
      task = ChildTask (agentDefIdText (adId agentDef)) "continue the work"
                       Nothing Nothing True mRepo mTitle
  hooks <- mkHooks
  _ <- worker agentDef childSid task hooks
         `catch` \(_e :: SomeException) ->
           pure (ChildWorkerOutcome Nothing CerError 0 0 (Just childSid))
  pure ()
