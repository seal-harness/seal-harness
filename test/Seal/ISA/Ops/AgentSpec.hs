{-# LANGUAGE OverloadedStrings #-}
module Seal.ISA.Ops.AgentSpec (spec) where

import Data.Time (UTCTime (..), fromGregorian, secondsToDiffTime)
import Control.Concurrent (myThreadId, threadDelay)
import Control.Concurrent.MVar
  ( MVar, newMVar, modifyMVar, withMVar, newEmptyMVar, takeMVar, putMVar )
import Control.Exception (bracket)
import Data.Aeson (encode, object, (.=))
import Data.ByteString.Lazy qualified as BL
import Data.IORef
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Test.Hspec

import Seal.Agent.Def.Backend
import Seal.Agent.Def.Types (AgentDef (..), AgentDefId (..), mkAgentDefId)
import Seal.Agent.Runtime.Delegation qualified as Del
import Seal.Agent.Runtime.Delegation
  ( ChildExitReason (..), ChildResult (..), ChildStatus (..)
  , ChildWorkerOutcome (..)
  , SubagentId (..)
  , DelegateInput (..)
  , runDelegate
  , SpawnInfo (..)
  , defaultDelegationConfig, dcChildTimeoutSeconds
  , newSpawnPauseFlag, setSpawnPaused
  , runDelegateAsync
  )
import Seal.Agent.Runtime.Registry
import Seal.Config.Paths (SealPaths (..), sessionDir)
import Seal.Core.Types (SessionId, mkSystemSessionId, ModelId (..), OpName (..))
import Seal.ISA.Opcode
  ( OpResult (..), localBackend, opAuthorize, opRun )
import Seal.ISA.Ops.Agent
import Seal.Providers.Class (ToolResultPart (..))
import Seal.Security.Policy (AllowList (..))
import Seal.Types.App (App, runApp)
import Seal.Types.Config (defaultConfig)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Seal.Types.Env (mkEnv)
import Seal.Logging.Logger (testSealLogger)

runTestApp :: App a -> IO a
runTestApp act = do logger <- testSealLogger; env <- mkEnv logger defaultConfig; runApp env act

sampleSession :: SessionId
sampleSession = mkSystemSessionId "s1"

sampleDefId :: AgentDefId
sampleDefId = case mkAgentDefId "a1" of
  Right aid -> aid
  Left _    -> AgentDefId "fallback"

-- | A minimal SealPaths fixture for tests that need it (the async
-- completion callback uses it for appendConversationMessage — IO errors
-- are swallowed so the paths don't need to point to real directories).
samplePaths :: SealPaths
samplePaths = SealPaths
  { spHome = "/tmp/seal-test"
  , spConfig = "/tmp/seal-test/config"
  , spState = "/tmp/seal-test/state"
  , spKeys = "/tmp/seal-test/keys"
  , spCache = "/tmp/seal-test/cache"
  }

-- | A worker that records it ran, returns a fixed summary, and completes
-- (synchronous semantics). The new AGENT_START blocks until the worker
-- returns, so this is the test analog of a child that runs to completion.
recordingWorker :: IORef Int -> Del.AgentWorkerBuilder
recordingWorker ref _ _ _ _ = do
  modifyIORef' ref (+1)
  pure (ChildWorkerOutcome (Just "done") CerCompleted 0 0 (Just (mkSystemSessionId "child")))

-- | A worker that returns a fixed summary string and completes. Used by
-- foreground mode tests where we want a specific summary text.
recordingWorker' :: Text -> Del.AgentWorkerBuilder
recordingWorker' summary _ _ _ _ =
  pure (ChildWorkerOutcome (Just summary) CerCompleted 0 0 (Just (mkSystemSessionId "child")))

-- | A worker that tracks the maximum number of concurrent executions.
-- Each child increments a counter on entry, sleeps briefly so overlaps are
-- observable, then decrements on exit. The max-concurrent value is tracked
-- in the MVar alongside the current count.
concurrencyTrackingWorker :: MVar (Int, Int) -> Del.AgentWorkerBuilder
concurrencyTrackingWorker state _ _ _ _ =
  bracket enter exit (\_ -> do
    threadDelay 50000  -- 50ms so concurrent workers overlap
    pure (ChildWorkerOutcome (Just "done") CerCompleted 0 0 (Just (mkSystemSessionId "child"))))
  where
    enter = modifyMVar state $ \(current, maxSeen) -> do
      let !newCurrent = current + 1
          !newMax = max maxSeen newCurrent
      pure ((newCurrent, newMax), ())
    exit _ = modifyMVar state $ \(current, maxSeen) ->
      pure ((current - 1, maxSeen), ())

-- | Read the max-concurrent value from the tracking state.
maxConcurrent :: MVar (Int, Int) -> IO Int
maxConcurrent state = withMVar state (\(_, m) -> pure m)

-- | A worker that simulates a def-not-found resolution error (returns an
-- error outcome).
errorWorker :: Del.AgentWorkerBuilder
errorWorker _ _ _ _ = pure (ChildWorkerOutcome (Just "fail") CerError 0 0 Nothing)

-- | A worker that captures the 'ChildTask' it received (so tests can assert
-- on parsed fields like 'ctIsolateWorkdir'). Returns a completed outcome.
taskCapturingWorker :: IORef (Maybe Del.ChildTask) -> Del.AgentWorkerBuilder
taskCapturingWorker ref _ _ task _ = do
  writeIORef ref (Just task)
  pure (ChildWorkerOutcome (Just "done") CerCompleted 0 0 (Just (mkSystemSessionId "child")))

spec :: Spec
spec = describe "Seal.ISA.Ops.Agent" $ do
  describe "AGENT_DEF_WRITE" $ do
    it "creates a def and returns 'defined'" $ do
      backend <- noneBackend
      let op = agentDefWriteOp backend sampleSession
      r <- runTestApp (opRun op localBackend (object ["id" .= ("a1" :: Text), "name" .= ("greeter" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      orIsError r `shouldBe` False
      orParts r `shouldBe` [TrpText "defined"]
      m <- adbRead backend sampleDefId
      case m of
        Just d  -> adName d `shouldBe` "greeter"
        Nothing -> expectationFailure "def not stored"

    it "rejects an invalid id" $ do
      backend <- noneBackend
      let op = agentDefWriteOp backend sampleSession
      r <- runTestApp (opRun op localBackend (object ["id" .= ("bad/id" :: Text), "name" .= ("x" :: Text), "provider" .= ("p" :: Text), "model" .= ("m" :: Text)]))
      orIsError r `shouldBe` True

    it "accepts an optional system prompt and tools=all" $ do
      backend <- noneBackend
      let op = agentDefWriteOp backend sampleSession
      r <- runTestApp (opRun op localBackend (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text), "system" .= ("be nice" :: Text), "tools" .= ("all" :: Text)]))
      orIsError r `shouldBe` False
      m <- adbRead backend sampleDefId
      case m of
        Just d  -> adSystem d `shouldBe` Just "be nice"
        Nothing -> expectationFailure "def not stored"

    it "accepts an optional group and records it" $ do
      backend <- noneBackend
      let op = agentDefWriteOp backend sampleSession
      r <- runTestApp (opRun op localBackend (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text), "group" .= ("core" :: Text)]))
      orIsError r `shouldBe` False
      m <- adbRead backend sampleDefId
      case m of
        Just d  -> adGroup d `shouldBe` Just "core"
        Nothing -> expectationFailure "def not stored"
      let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
      T.isInfixOf "\"core\"" recorded `shouldBe` True

    it "preserves the existing group on update when the field is omitted" $ do
      backend <- noneBackend
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text), "group" .= ("core" :: Text)]))
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g2" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      m <- adbRead backend sampleDefId
      case m of
        Just d  -> adGroup d `shouldBe` Just "core"
        Nothing -> expectationFailure "def not found after update"

  describe "AGENT_DEF_WRITE group names" $ do
    let defFields g = ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text), "group" .= (g :: Text)]
        defWith = object . defFields
        withAction g = object (("action" .= ("write" :: Text)) : defFields g)
        notPlain = ["..", "../x", "../../x", "/abs", "a/b", "a\\b", ".hidden", T.replicate 65 "a"]
    it "the write and manage authorize steps refuse a group that is not a plain name" $ do
      backend <- noneBackend
      let writeOp = agentDefWriteOp backend sampleSession
          manageOp = agentDefManageOp backend sampleSession
      mapM_ (\g -> do
               case opAuthorize writeOp (defWith g) of
                 Left msg -> msg `shouldSatisfy` T.isInfixOf "plain name"
                 Right () -> expectationFailure ("accepted group " <> show g)
               case opAuthorize manageOp (withAction g) of
                 Left msg -> msg `shouldSatisfy` T.isInfixOf "plain name"
                 Right () -> expectationFailure ("manage accepted group " <> show g))
        notPlain

    it "the authorize steps accept a plain group, an empty group and no group" $ do
      backend <- noneBackend
      let writeOp = agentDefWriteOp backend sampleSession
      opAuthorize writeOp (defWith "core-1") `shouldBe` Right ()
      opAuthorize writeOp (defWith "") `shouldBe` Right ()
      opAuthorize writeOp (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]) `shouldBe` Right ()

    it "the write handler refuses such a group and stores nothing" $ do
      backend <- noneBackend
      r <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend (defWith "../x"))
      orIsError r `shouldBe` True
      adbRead backend sampleDefId `shouldReturn` Nothing

  -- Issue #372: the array form of `tools` must honour the schema's promise
  -- that "all" means every opcode. Before this, ["all"] became the allow-list
  -- {"all"}, which matches no opcode — every child call was OpNotFound.
  describe "AGENT_DEF_WRITE tools shapes (#372)" $ do
    let writeTools backend ts =
          runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                            (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("m" :: Text), "tools" .= ts]))
        storedTools backend = do
          m <- adbRead backend sampleDefId
          case m of
            Nothing -> expectationFailure "def not stored" >> pure AllowAll
            Just d  -> pure (adTools d)

    it "treats tools: [\"all\"] as AllowAll (not a zero-tool allow-list)" $ do
      backend <- noneBackend
      r <- writeTools backend (["all"] :: [Text])
      orIsError r `shouldBe` False
      storedTools backend `shouldReturn` AllowAll

    it "treats tools: [\"FILE_READ\",\"all\"] as AllowAll" $ do
      backend <- noneBackend
      r <- writeTools backend (["FILE_READ", "all"] :: [Text])
      orIsError r `shouldBe` False
      storedTools backend `shouldReturn` AllowAll

    it "treats tools: [\"FILE_READ\",\"SHELL_EXEC\"] as AllowOnly those two" $ do
      backend <- noneBackend
      r <- writeTools backend (["FILE_READ", "SHELL_EXEC"] :: [Text])
      orIsError r `shouldBe` False
      storedTools backend
        `shouldReturn` AllowOnly (Set.fromList [OpName "FILE_READ", OpName "SHELL_EXEC"])

    it "leaves the scalar tools: \"all\" as AllowAll" $ do
      backend <- noneBackend
      r <- writeTools backend ("all" :: Text)
      orIsError r `shouldBe` False
      storedTools backend `shouldReturn` AllowAll

    it "defaults an omitted tools field to AllowAll" $ do
      backend <- noneBackend
      r <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                            (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("m" :: Text)]))
      orIsError r `shouldBe` False
      storedTools backend `shouldReturn` AllowAll

    -- The acceptance criterion is "no input shape can silently produce a
    -- zero-tool def". An empty array (or one with no string elements) yields
    -- AllowOnly {} — the same unusable allow-list as the #372 array bug.
    it "rejects tools: [] instead of storing an empty allow-list" $ do
      backend <- noneBackend
      r <- writeTools backend ([] :: [Text])
      orIsError r `shouldBe` True
      case orParts r of
        [TrpText msg] -> T.isInfixOf "NO opcode" msg `shouldBe` True
        other -> expectationFailure ("expected one text part, got: " <> show other)
      adbRead backend sampleDefId `shouldReturn` Nothing

    it "rejects tools: [1,2] (no string elements) instead of storing one" $ do
      backend <- noneBackend
      r <- writeTools backend ([1, 2] :: [Int])
      orIsError r `shouldBe` True
      adbRead backend sampleDefId `shouldReturn` Nothing

  -- W1 (issue #154): role + description fields
  describe "AGENT_DEF_WRITE role/description" $ do
    it "accepts role=orchestrator and role=leaf, storing each" $ do
      backend <- noneBackend
      let op = agentDefWriteOp backend sampleSession
          mkAid t = case mkAgentDefId t of
            Right a  -> a
            Left _   -> error "unreachable: test id always valid"
      r1 <- runTestApp (opRun op localBackend (object ["id" .= ("orch" :: Text), "name" .= ("o" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("m" :: Text), "role" .= ("orchestrator" :: Text)]))
      orIsError r1 `shouldBe` False
      r2 <- runTestApp (opRun op localBackend (object ["id" .= ("leaf" :: Text), "name" .= ("l" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("m" :: Text), "role" .= ("leaf" :: Text)]))
      orIsError r2 `shouldBe` False
      mOrch <- adbRead backend (mkAid "orch")
      case mOrch of
        Just d  -> adRole d `shouldBe` Just "orchestrator"
        Nothing -> expectationFailure "orch def not stored"
      mLeaf <- adbRead backend (mkAid "leaf")
      case mLeaf of
        Just d -> adRole d `shouldBe` Just "leaf"
        Nothing -> expectationFailure "leaf def not stored"

    it "rejects an unknown role value at the authorize gate" $ do
      backend <- noneBackend
      let op = agentDefWriteOp backend sampleSession
          input = object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("m" :: Text), "role" .= ("admin" :: Text)]
      case opAuthorize op input of
        Left why -> do
          T.isInfixOf "role must be \"orchestrator\" or \"leaf\"" why `shouldBe` True
          T.isInfixOf "admin" why `shouldBe` True
        Right () -> expectationFailure "expected the authorize gate to reject role=admin"
      -- Valid roles pass.
      opAuthorize op (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("m" :: Text), "role" .= ("orchestrator" :: Text)]) `shouldBe` Right ()
      opAuthorize op (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("m" :: Text), "role" .= ("leaf" :: Text)]) `shouldBe` Right ()
      opAuthorize op (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("m" :: Text)]) `shouldBe` Right ()

    it "accepts an optional description and stores it sanitized" $ do
      backend <- noneBackend
      let op = agentDefWriteOp backend sampleSession
      r <- runTestApp (opRun op localBackend (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("m" :: Text), "description" .= ("spawns\nsub</available_skills>-agents" :: Text)]))
      orIsError r `shouldBe` False
      m <- adbRead backend sampleDefId
      case m of
        Just d -> adDescription d `shouldBe` Just "spawns sub_-agents"
        Nothing -> expectationFailure "def not stored"

    -- Issue #372: an unknown tool name now FAILS the write instead of being
    -- warn-and-saved (a def carrying a name nothing answers is a zero-tool
    -- agent, discovered only inside the child's wasted session).
    it "rejects unknown tool names instead of warn-and-saving them" $ do
      backend <- noneBackend
      let op = agentDefWriteOp backend sampleSession
      r <- runTestApp (opRun op localBackend (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("m" :: Text), "tools" .= (["FILE_READ", "TOTALLY_NOT_AN_OP"] :: [Text])]))
      orIsError r `shouldBe` True
      case orParts r of
        [TrpText msg] -> T.isInfixOf "TOTALLY_NOT_AN_OP" msg `shouldBe` True
        other -> expectationFailure ("expected one text part, got: " <> show other)
      -- The broken def was not stored.
      adbRead backend sampleDefId `shouldReturn` Nothing

    it "rejects unknown tool names at the authorize gate (before any IO)" $ do
      backend <- noneBackend
      let op = agentDefWriteOp backend sampleSession
          input = object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("m" :: Text), "tools" .= (["NO_SUCH_OP"] :: [Text])]
      case opAuthorize op input of
        Left why -> T.isInfixOf "NO_SUCH_OP" why `shouldBe` True
        Right () -> expectationFailure "expected the authorize gate to reject the unknown tool name"
      adbRead backend sampleDefId `shouldReturn` Nothing

    it "updates an existing def and returns 'updated' with was_new=false (preserves provenance)" $ do
      backend <- noneBackend
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("old" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      let op = agentDefWriteOp backend (mkSystemSessionId "s2")
      r <- runTestApp (opRun op localBackend (object ["id" .= ("a1" :: Text), "name" .= ("new" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      orIsError r `shouldBe` False
      orParts r `shouldBe` [TrpText "updated"]
      m <- adbRead backend sampleDefId
      case m of
        Just d  -> do
          adName d `shouldBe` "new"
          -- provenance (original session) is preserved on update
          adSession d `shouldBe` sampleSession
        Nothing -> expectationFailure "def not found after update"

  describe "AGENT_DEF_READ" $ do
    it "returns the def fields" $ do
      backend <- noneBackend
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("greeter" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      let read' = agentDefReadOp backend
      r <- runTestApp (opRun read' localBackend (object ["id" .= ("a1" :: Text)]))
      orIsError r `shouldBe` False
      case orParts r of
        [TrpText t] -> T.isInfixOf "greeter" t `shouldBe` True
        _           -> expectationFailure "expected a single text part"

    it "errors when the def does not exist" $ do
      backend <- noneBackend
      let read' = agentDefReadOp backend
      r <- runTestApp (opRun read' localBackend (object ["id" .= ("nope" :: Text)]))
      orIsError r `shouldBe` True

  describe "AGENT_DEF_MANAGE read (ambiguous bare id)" $ do
    it "surfaces an ambiguity message with matching ids" $ do
      let mkAid t = case mkAgentDefId t of Right a -> a; Left _ -> AgentDefId "fallback"
          mkD t = AgentDef
            { adId = mkAid t, adName = t, adProvider = "ollama"
            , adModel = ModelId "llama3", adSystem = Just "be nice"
            , adTools = AllowAll, adGroup = Nothing, adRole = Nothing
            , adDescription = Nothing
    , adAllowSpawn = Nothing
            , adCreatedAt = UTCTime (fromGregorian 2026 7 5) (secondsToDiffTime 0)
            , adUpdatedAt = UTCTime (fromGregorian 2026 7 5) (secondsToDiffTime 0)
            , adSession = sampleSession
            }
      backend <- staticAgentDefBackend [mkD "repo1--foo", mkD "repo2--foo"]
      let op = agentDefManageOp backend sampleSession
      r <- runTestApp (opRun op localBackend (object ["action" .= ("read" :: Text), "id" .= ("foo" :: Text)]))
      orIsError r `shouldBe` True
      case orParts r of
        [TrpText t] -> do
          "ambiguous" `T.isInfixOf` t `shouldBe` True
          "repo1--foo" `T.isInfixOf` t `shouldBe` True
          "repo2--foo" `T.isInfixOf` t `shouldBe` True
        _ -> expectationFailure "expected a single text part"

  describe "AGENT_DEF_LIST" $ do
    it "returns an empty message when no defs" $ do
      backend <- noneBackend
      let list' = agentDefListOp backend
      r <- runTestApp (opRun list' localBackend (object []))
      orIsError r `shouldBe` False
      case orParts r of
        [TrpText t] -> t `shouldBe` "(no agent definitions)"
        _           -> expectationFailure "expected a single text part"

    it "lists defined defs with id, name, and provider/model" $ do
      backend <- noneBackend
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("greeter" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      let list' = agentDefListOp backend
      r <- runTestApp (opRun list' localBackend (object []))
      case orParts r of
        [TrpText t] -> do
          T.isInfixOf "a1: greeter" t `shouldBe` True
          T.isInfixOf "ollama/llama3" t `shouldBe` True
        _           -> expectationFailure "expected a single text part"

    it "shows the [role] suffix for a role-carrying def" $ do
      backend <- noneBackend
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("greeter" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text), "role" .= ("orchestrator" :: Text)]))
      let list' = agentDefListOp backend
      r <- runTestApp (opRun list' localBackend (object []))
      case orParts r of
        [TrpText t] -> T.isInfixOf "[orchestrator]" t `shouldBe` True
        _           -> expectationFailure "expected a single text part"

  describe "AGENT_DEF_DELETE" $ do
    it "deletes an existing def" $ do
      backend <- noneBackend
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("p" :: Text), "model" .= ("m" :: Text)]))
      let delete = agentDefDeleteOp backend
      r <- runTestApp (opRun delete localBackend (object ["id" .= ("a1" :: Text)]))
      orIsError r `shouldBe` False
      adbRead backend sampleDefId `shouldReturn` Nothing

    it "is idempotent on a missing id" $ do
      backend <- noneBackend
      let delete = agentDefDeleteOp backend
      r <- runTestApp (opRun delete localBackend (object ["id" .= ("nope" :: Text)]))
      orIsError r `shouldBe` False
      case orParts r of
        [TrpText t] -> T.isInfixOf "not present" t `shouldBe` True
        _           -> expectationFailure "expected a single text part"

  describe "AGENT_START (async, goal-driven)" $ do
    it "returns immediately with SpawnInfo (status=running)" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      ran <- newIORef (0 :: Int)
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      let wiring = AgentStartWiring
            { aswDefBackend = backend
            , aswRuntime = rt
            , aswConfig = pure defaultDelegationConfig
            , aswPauseFlag = pauseFlag
            , aswParentActivity = Nothing
            , aswMintSession = pure (mkSystemSessionId "fresh")
            , aswParentDepth = 0
            , aswWorker = recordingWorker ran
            , aswGate = gateOpen
            , aswPaths = samplePaths
            , aswParentSession = sampleSession
            , aswRunRecords = Nothing
            , aswOnIdleCompletion = Nothing
            , aswOnSubagentSpawn = Nothing
            , aswOnSubagentSettle = Nothing
            , aswDefaultAgent = pure Nothing
            }
      r <- runTestApp (opRun (agentStartOp wiring) localBackend
                            (object ["id" .= ("a1" :: Text), "goal" .= ("do the thing" :: Text)]))
      orIsError r `shouldBe` False
      -- The result text contains "running" (async return — not the summary).
      case orParts r of
        [TrpText t] -> T.isInfixOf "running" t `shouldBe` True
        _           -> expectationFailure "expected a single text part"
      -- Wait for the async worker to finish.
      threadDelay 100000  -- 100ms
      readIORef ran `shouldReturn` 1

    it "calls the spawn and settle callbacks with the CHILD's session id" $ do
      -- The panel's live frames come from these two callbacks. If the opcode
      -- never fires them, the panel only updates on a refetch, which the
      -- requirements forbid (no polling).
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      ran <- newIORef (0 :: Int)
      spawned <- newIORef ([] :: [SessionId])
      settled <- newIORef ([] :: [SessionId])
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      let childSid = mkSystemSessionId "kid-cb"
          wiring = AgentStartWiring
            { aswDefBackend = backend
            , aswRuntime = rt
            , aswConfig = pure defaultDelegationConfig
            , aswPauseFlag = pauseFlag
            , aswParentActivity = Nothing
            , aswMintSession = pure childSid
            , aswParentDepth = 0
            , aswWorker = recordingWorker ran
            , aswGate = gateOpen
            , aswPaths = samplePaths
            , aswParentSession = sampleSession
            , aswRunRecords = Nothing
            , aswOnIdleCompletion = Nothing
            , aswOnSubagentSpawn = Just (\sid -> modifyIORef' spawned (sid :))
            , aswOnSubagentSettle = Just (\sid -> modifyIORef' settled (sid :))
            , aswDefaultAgent = pure Nothing
            }
      r <- runTestApp (opRun (agentStartOp wiring) localBackend
                            (object ["id" .= ("a1" :: Text), "goal" .= ("do the thing" :: Text)]))
      orIsError r `shouldBe` False
      threadDelay 200000
      -- The SPAWN callback gets the id the registry just registered, which is
      -- the minted child session.
      readIORef spawned `shouldReturn` [childSid]
      -- The SETTLE callback gets the child session named by the finished
      -- 'ChildResult' — the authoritative one, since a worker may report a
      -- different session than the one minted for it. (This stub worker
      -- reports a fixed "child".) That is the id the panel re-reads, so it
      -- must be the result's, not a guess.
      readIORef settled `shouldReturn` [mkSystemSessionId "child"]
      readIORef ran `shouldReturn` 1

    it "AGENT_START does not truncate long summaries (verified via AGENT_STATUS)" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      ran <- newIORef (0 :: Int)
      let longSummary = T.replicate 500 "x"
          longSummaryWorker :: IORef Int -> Del.AgentWorkerBuilder
          longSummaryWorker ref _ _ _ _ = do
            modifyIORef' ref (+1)
            pure (ChildWorkerOutcome (Just longSummary) CerCompleted 0 0 (Just (mkSystemSessionId "child")))
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      let wiring = AgentStartWiring
            { aswDefBackend = backend
            , aswRuntime = rt
            , aswConfig = pure defaultDelegationConfig
            , aswPauseFlag = pauseFlag
            , aswParentActivity = Nothing
            , aswMintSession = pure (mkSystemSessionId "fresh")
            , aswParentDepth = 0
            , aswWorker = longSummaryWorker ran
            , aswGate = gateOpen
            , aswPaths = samplePaths
            , aswParentSession = sampleSession
            , aswRunRecords = Nothing
            , aswOnIdleCompletion = Nothing
            , aswOnSubagentSpawn = Nothing
            , aswOnSubagentSettle = Nothing
            , aswDefaultAgent = pure Nothing
            }
      r <- runTestApp (opRun (agentStartOp wiring) localBackend
                            (object ["id" .= ("a1" :: Text), "goal" .= ("do the thing" :: Text)]))
      orIsError r `shouldBe` False
      -- Wait for the async worker to finish.
      threadDelay 100000  -- 100ms
      readIORef ran `shouldReturn` 1
      -- The full 500-char summary is stored in the registry via
      -- registerCompletedAgentResult; AGENT_STATUS returns it.
      insts <- listAgents rt
      case insts of
        (inst : _) -> case aiResult inst of
          Just result -> crSummary result `shouldBe` Just longSummary
          Nothing     -> expectationFailure "expected aiResult to be populated"
        [] -> expectationFailure "expected at least one agent in registry"

    it "AGENT_START resolve error surfaces via callback (def not found)" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      let wiring = AgentStartWiring
            { aswDefBackend = backend
            , aswRuntime = rt
            , aswConfig = pure defaultDelegationConfig
            , aswPauseFlag = pauseFlag
            , aswParentActivity = Nothing
            , aswMintSession = pure (mkSystemSessionId "fresh")
            , aswParentDepth = 0
            , aswWorker = errorWorker
            , aswGate = gateOpen
            , aswPaths = samplePaths
            , aswParentSession = sampleSession
            , aswRunRecords = Nothing
            , aswOnIdleCompletion = Nothing
            , aswOnSubagentSpawn = Nothing
            , aswOnSubagentSettle = Nothing
            , aswDefaultAgent = pure Nothing
            }
      r <- runTestApp (opRun (agentStartOp wiring) localBackend
                            (object ["id" .= ("nope" :: Text), "goal" .= ("x" :: Text)]))
      -- The opcode returns SpawnInfo (not an error — the resolve error
      -- is async, delivered via the callback).
      orIsError r `shouldBe` False
      -- Wait for the async resolve error to propagate.
      threadDelay 100000  -- 100ms
      -- The error child won't be in the registry (resolve errors don't
      -- register). But the SpawnInfo was returned.
      case orParts r of
        [TrpText t] -> T.isInfixOf "running" t `shouldBe` True
        _           -> expectationFailure "expected a single text part"

    it "AGENT_START requires a goal (single-task mode)" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      let wiring = AgentStartWiring
            { aswDefBackend = backend
            , aswRuntime = rt
            , aswConfig = pure defaultDelegationConfig
            , aswPauseFlag = pauseFlag
            , aswParentActivity = Nothing
            , aswMintSession = pure (mkSystemSessionId "fresh")
            , aswParentDepth = 0
            , aswWorker = errorWorker
            , aswGate = gateOpen
            , aswPaths = samplePaths
            , aswParentSession = sampleSession
            , aswRunRecords = Nothing
            , aswOnIdleCompletion = Nothing
            , aswOnSubagentSpawn = Nothing
            , aswOnSubagentSettle = Nothing
            , aswDefaultAgent = pure Nothing
            }
      r <- runTestApp (opRun (agentStartOp wiring) localBackend (object ["id" .= ("a1" :: Text)]))
      orIsError r `shouldBe` True

    it "AGENT_START supports batch mode (tasks array)" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      ran <- newIORef (0 :: Int)
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      let wiring = AgentStartWiring
            { aswDefBackend = backend
            , aswRuntime = rt
            , aswConfig = pure defaultDelegationConfig { dcChildTimeoutSeconds = Just 30 }
            , aswPauseFlag = pauseFlag
            , aswParentActivity = Nothing
            , aswMintSession = pure (mkSystemSessionId "fresh")
            , aswParentDepth = 0
            , aswWorker = recordingWorker ran
            , aswGate = gateOpen
            , aswPaths = samplePaths
            , aswParentSession = sampleSession
            , aswRunRecords = Nothing
            , aswOnIdleCompletion = Nothing
            , aswOnSubagentSpawn = Nothing
            , aswOnSubagentSettle = Nothing
            , aswDefaultAgent = pure Nothing
            }
      r <- runTestApp (opRun (agentStartOp wiring) localBackend
                            (object ["tasks" .= [ object ["id" .= ("a1" :: Text), "goal" .= ("task one" :: Text)]
                                                , object ["id" .= ("a1" :: Text), "goal" .= ("task two" :: Text)] ]]))
      orIsError r `shouldBe` False
      -- Both tasks spawned (batch mode fans out — 2 SpawnInfo returned).
      threadDelay 100000  -- 100ms for async workers
      readIORef ran `shouldReturn` 2

    it "AGENT_START batch mode runs children concurrently (not serialized)" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      concurrencyState <- newMVar (0 :: Int, 0 :: Int)
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      let wiring = AgentStartWiring
            { aswDefBackend = backend
            , aswRuntime = rt
            , aswConfig = pure defaultDelegationConfig { dcChildTimeoutSeconds = Just 30 }
            , aswPauseFlag = pauseFlag
            , aswParentActivity = Nothing
            , aswMintSession = pure (mkSystemSessionId "fresh")
            , aswParentDepth = 0
            , aswWorker = concurrencyTrackingWorker concurrencyState
            , aswGate = gateOpen
            , aswPaths = samplePaths
            , aswParentSession = sampleSession
            , aswRunRecords = Nothing
            , aswOnIdleCompletion = Nothing
            , aswOnSubagentSpawn = Nothing
            , aswOnSubagentSettle = Nothing
            , aswDefaultAgent = pure Nothing
            }
      r <- runTestApp (opRun (agentStartOp wiring) localBackend
                            (object ["tasks" .= [ object ["id" .= ("a1" :: Text), "goal" .= ("t1" :: Text)]
                                                , object ["id" .= ("a1" :: Text), "goal" .= ("t2" :: Text)]
                                                , object ["id" .= ("a1" :: Text), "goal" .= ("t3" :: Text)]
                                                , object ["id" .= ("a1" :: Text), "goal" .= ("t4" :: Text)]
                                                , object ["id" .= ("a1" :: Text), "goal" .= ("t5" :: Text)] ]]))
      orIsError r `shouldBe` False
      -- Wait for the async workers to finish (each sleeps 50ms, 5 tasks
      -- with max_concurrent=3 → ~100ms total).
      threadDelay 300000  -- 300ms
      -- With default max_concurrent_children=3, at least 2 children should
      -- overlap (the old broken semaphore serialized everything to 1 at a
      -- time, so maxConcurrent would be 1).
      mc <- maxConcurrent concurrencyState
      mc `shouldSatisfy` (>= 2)

    it "AGENT_START rejects when spawn is paused" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      _ <- setSpawnPaused pauseFlag True
      ran <- newIORef (0 :: Int)
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      let wiring = AgentStartWiring
            { aswDefBackend = backend
            , aswRuntime = rt
            , aswConfig = pure defaultDelegationConfig
            , aswPauseFlag = pauseFlag
            , aswParentActivity = Nothing
            , aswMintSession = pure (mkSystemSessionId "fresh")
            , aswParentDepth = 0
            , aswWorker = recordingWorker ran
            , aswGate = gateOpen
            , aswPaths = samplePaths
            , aswParentSession = sampleSession
            , aswRunRecords = Nothing
            , aswOnIdleCompletion = Nothing
            , aswOnSubagentSpawn = Nothing
            , aswOnSubagentSettle = Nothing
            , aswDefaultAgent = pure Nothing
            }
      r <- runTestApp (opRun (agentStartOp wiring) localBackend
                            (object ["id" .= ("a1" :: Text), "goal" .= ("x" :: Text)]))
      orIsError r `shouldBe` True
      readIORef ran `shouldReturn` 0
      _ <- setSpawnPaused pauseFlag False
      pure ()

    it "AGENT_START parses isolate_workdir=true (single-task mode)" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      taskRef <- newIORef (Nothing :: Maybe Del.ChildTask)
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      let wiring = AgentStartWiring
            { aswDefBackend = backend
            , aswRuntime = rt
            , aswConfig = pure defaultDelegationConfig
            , aswPauseFlag = pauseFlag
            , aswParentActivity = Nothing
            , aswMintSession = pure (mkSystemSessionId "fresh")
            , aswParentDepth = 0
            , aswWorker = taskCapturingWorker taskRef
            , aswGate = gateOpen
            , aswPaths = samplePaths
            , aswParentSession = sampleSession
            , aswRunRecords = Nothing
            , aswOnIdleCompletion = Nothing
            , aswOnSubagentSpawn = Nothing
            , aswOnSubagentSettle = Nothing
            , aswDefaultAgent = pure Nothing
            }
      r <- runTestApp (opRun (agentStartOp wiring) localBackend
                            (object ["id" .= ("a1" :: Text), "goal" .= ("x" :: Text), "isolate_workdir" .= True]))
      orIsError r `shouldBe` False
      threadDelay 100000  -- 100ms for the async worker
      mt <- readIORef taskRef
      case mt of
        Just t  -> Del.ctIsolateWorkdir t `shouldBe` True
        Nothing -> expectationFailure "worker did not receive a ChildTask"

    it "AGENT_START defaults isolate_workdir to false when omitted (single-task mode)" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      taskRef <- newIORef (Nothing :: Maybe Del.ChildTask)
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      let wiring = AgentStartWiring
            { aswDefBackend = backend
            , aswRuntime = rt
            , aswConfig = pure defaultDelegationConfig
            , aswPauseFlag = pauseFlag
            , aswParentActivity = Nothing
            , aswMintSession = pure (mkSystemSessionId "fresh")
            , aswParentDepth = 0
            , aswWorker = taskCapturingWorker taskRef
            , aswGate = gateOpen
            , aswPaths = samplePaths
            , aswParentSession = sampleSession
            , aswRunRecords = Nothing
            , aswOnIdleCompletion = Nothing
            , aswOnSubagentSpawn = Nothing
            , aswOnSubagentSettle = Nothing
            , aswDefaultAgent = pure Nothing
            }
      r <- runTestApp (opRun (agentStartOp wiring) localBackend
                            (object ["id" .= ("a1" :: Text), "goal" .= ("x" :: Text)]))
      orIsError r `shouldBe` False
      threadDelay 100000  -- 100ms for the async worker
      mt <- readIORef taskRef
      case mt of
        Just t  -> Del.ctIsolateWorkdir t `shouldBe` False
        Nothing -> expectationFailure "worker did not receive a ChildTask"

    it "AGENT_START parses isolate_workdir=true in batch mode (tasks array)" $ do
      backend <- noneBackend
      rt <- newAgentRuntime
      pauseFlag <- newSpawnPauseFlag
      taskRef <- newIORef (Nothing :: Maybe Del.ChildTask)
      _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                             (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
      let wiring = AgentStartWiring
            { aswDefBackend = backend
            , aswRuntime = rt
            , aswConfig = pure defaultDelegationConfig
            , aswPauseFlag = pauseFlag
            , aswParentActivity = Nothing
            , aswMintSession = pure (mkSystemSessionId "fresh")
            , aswParentDepth = 0
            , aswWorker = taskCapturingWorker taskRef
            , aswGate = gateOpen
            , aswPaths = samplePaths
            , aswParentSession = sampleSession
            , aswRunRecords = Nothing
            , aswOnIdleCompletion = Nothing
            , aswOnSubagentSpawn = Nothing
            , aswOnSubagentSettle = Nothing
            , aswDefaultAgent = pure Nothing
            }
      r <- runTestApp (opRun (agentStartOp wiring) localBackend
                            (object ["tasks" .= [ object ["id" .= ("a1" :: Text), "goal" .= ("x" :: Text), "isolate_workdir" .= True] ]]))
      orIsError r `shouldBe` False
      threadDelay 100000  -- 100ms for the async worker
      mt <- readIORef taskRef
      case mt of
        Just t  -> Del.ctIsolateWorkdir t `shouldBe` True
        Nothing -> expectationFailure "worker did not receive a ChildTask"

  describe "AGENT_INSTANCES / STATUS / STOP / INTERRUPT (subagent-id keyed)" $ do
    it "AGENT_INSTANCES shows a completed child's exit reason (WU-3: truthful status)" $ do
      rt <- newAgentRuntime
      let sid = SubagentId "sa-a1-slow-0001"
      registerRunningAgent rt (AgentDefId "a1") sid (mkSystemSessionId "parent") (mkSystemSessionId "child") 0 =<< myThreadId
      let result = ChildResult
            { crTaskIndex = 0
            , crStatus = CsTimeout
            , crSummary = Just "done"
            , crExitReason = CerTimeout
            , crDurationSeconds = 600.0
            , crSubagentId = sid
            , crTokensInput = 0
            , crTokensOutput = 0
            , crToolTrace = []
            , crError = Just "Subagent timed out after 600.0s."
            , crFilesRead = []
            , crFilesWritten = []
            , crChildSession = Just (mkSystemSessionId "child")
            , crProvider = Nothing
            }
      registerCompletedAgentResult rt sid result
      r <- runTestApp (opRun (agentInstancesOp rt) localBackend (object []))
      orIsError r `shouldBe` False
      case orParts r of
        -- The truthful line: the registry maps CsTimeout to Interrupted
        -- (not Stopped — that was the defect), and the reason suffix
        -- names the timeout.
        [TrpText t] -> do
          "interrupted" `T.isInfixOf` t `shouldBe` True
          "(timeout)" `T.isInfixOf` t `shouldBe` True
          "stopped" `T.isInfixOf` t `shouldBe` False
        _ -> expectationFailure "expected a single text part"
    it "AGENT_INSTANCES shows a normally-completed child without a reason suffix" $ do
      rt <- newAgentRuntime
      let sid = SubagentId "sa-a1-done-0001"
      registerRunningAgent rt (AgentDefId "a1") sid (mkSystemSessionId "parent") (mkSystemSessionId "child") 0 =<< myThreadId
      let result = ChildResult
            { crTaskIndex = 0
            , crStatus = CsCompleted
            , crSummary = Just "done"
            , crExitReason = CerCompleted
            , crDurationSeconds = 1.0
            , crSubagentId = sid
            , crTokensInput = 0
            , crTokensOutput = 0
            , crToolTrace = []
            , crError = Nothing
            , crFilesRead = []
            , crFilesWritten = []
            , crChildSession = Just (mkSystemSessionId "child")
            , crProvider = Nothing
            }
      registerCompletedAgentResult rt sid result
      r <- runTestApp (opRun (agentInstancesOp rt) localBackend (object []))
      orIsError r `shouldBe` False
      case orParts r of
        [TrpText t] -> do
          -- The completed child shows a plain "stopped" line with NO
          -- non-completion reason suffix (timeout/error/etc.).
          "stopped" `T.isInfixOf` t `shouldBe` True
          "timeout" `T.isInfixOf` t `shouldBe` False
          "error" `T.isInfixOf` t `shouldBe` False
        _ -> expectationFailure "expected a single text part"

    it "AGENT_INSTANCES reports (no agents running) when the synchronous model has finished" $ do
      rt <- newAgentRuntime
      r <- runTestApp (opRun (agentInstancesOp rt) localBackend (object []))
      orIsError r `shouldBe` False
      case orParts r of
        [TrpText t] -> t `shouldBe` "(no agents running)"
        _           -> expectationFailure "expected a single text part"

    it "AGENT_STATUS reports not running when absent" $ do
      rt <- newAgentRuntime
      r <- runTestApp (opRun (agentStatusOp rt) localBackend (object ["subagent_id" .= ("sa-x-00000001" :: Text)]))
      orIsError r `shouldBe` False
      case orParts r of
        [TrpText t] -> t `shouldBe` "not running"
        _           -> expectationFailure "expected a single text part"

    it "AGENT_STOP is idempotent on a non-running subagent id" $ do
      rt <- newAgentRuntime
      r <- runTestApp (opRun (agentStopOp rt) localBackend (object ["subagent_id" .= ("sa-x-00000001" :: Text)]))
      orIsError r `shouldBe` False
      case orParts r of
        [TrpText t] -> t `shouldBe` "stopped"
        _           -> expectationFailure "expected a single text part"

    it "AGENT_INTERRUPT returns 'subagent not running' when no match" $ do
      rt <- newAgentRuntime
      r <- runTestApp (opRun (agentInterruptOp rt) localBackend (object ["subagent_id" .= ("sa-x-00000001" :: Text)]))
      orIsError r `shouldBe` False
      case orParts r of
        [TrpText t] -> t `shouldBe` "subagent not running"
        _           -> expectationFailure "expected a single text part"

  describe "runDelegateAsync (async core)" $ do
    it "returns immediately with SpawnInfo (does not block on worker completion)" $ do
      pauseFlag <- newSpawnPauseFlag
      ran <- newIORef (0 :: Int)
      resultMVar <- newEmptyMVar :: IO (MVar ChildResult)
      let cfg = defaultDelegationConfig
          callback = putMVar resultMVar
          resolver _task = pure (Right ( undefined
                                        , recordingWorker ran))
          input = DiSingle (Del.ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing True)
      eResult <- runDelegateAsync cfg pauseFlag Nothing 0 input resolver callback (\_ _ _ _ -> pure ()) (pure (mkSystemSessionId "child")) (const (pure ()))
      case eResult of
        Left err -> expectationFailure ("expected Right but got Left: " <> T.unpack err)
        Right [info] -> do
          siTaskIndex info `shouldBe` 0
          siChildSession info `shouldBe` mkSystemSessionId "child"
        Right _ -> expectationFailure "expected exactly one SpawnInfo"
      -- The worker hasn't necessarily run yet — we just verify we got
      -- SpawnInfo back without blocking. Wait for the callback to verify
      -- the worker did eventually run.
      _result <- takeMVar resultMVar
      readIORef ran `shouldReturn` 1

    it "completion callback fires with ChildResult after worker finishes" $ do
      pauseFlag <- newSpawnPauseFlag
      resultMVar <- newEmptyMVar :: IO (MVar ChildResult)
      ran <- newIORef (0 :: Int)
      let cfg = defaultDelegationConfig
          callback = putMVar resultMVar
          resolver _task = pure (Right ( undefined
                                        , recordingWorker ran))
          input = DiSingle (Del.ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing True)
      _ <- runDelegateAsync cfg pauseFlag Nothing 0 input resolver callback (\_ _ _ _ -> pure ()) (pure (mkSystemSessionId "child")) (const (pure ()))
      result <- takeMVar resultMVar
      crStatus result `shouldBe` CsCompleted
      crSummary result `shouldBe` Just "done"
      crChildSession result `shouldBe` Just (mkSystemSessionId "child")

    it "resolve error calls callback with CsError" $ do
      pauseFlag <- newSpawnPauseFlag
      resultMVar <- newEmptyMVar :: IO (MVar ChildResult)
      let cfg = defaultDelegationConfig
          callback = putMVar resultMVar
          resolver _task = pure (Left "agent def not found: nope")
          input = DiSingle (Del.ChildTask "nope" "do the thing" Nothing Nothing False Nothing Nothing True)
      _ <- runDelegateAsync cfg pauseFlag Nothing 0 input resolver callback (\_ _ _ _ -> pure ()) (pure (mkSystemSessionId "child")) (const (pure ()))
      result <- takeMVar resultMVar
      crStatus result `shouldBe` CsError
      crError result `shouldBe` Just "agent def not found: nope"

    it "worker exception results in CsError" $ do
      pauseFlag <- newSpawnPauseFlag
      resultMVar <- newEmptyMVar :: IO (MVar ChildResult)
      let cfg = defaultDelegationConfig
          callback = putMVar resultMVar
          crashingWorker :: Del.AgentWorkerBuilder
          crashingWorker _ _ _ _ = ioError (userError "boom")
          resolver _task = pure (Right (undefined, crashingWorker))
          input = DiSingle (Del.ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing True)
      _ <- runDelegateAsync cfg pauseFlag Nothing 0 input resolver callback (\_ _ _ _ -> pure ()) (pure (mkSystemSessionId "child")) (const (pure ()))
      result <- takeMVar resultMVar
      crStatus result `shouldBe` CsError
      crExitReason result `shouldBe` CerError

    it "worker timeout results in CsTimeout" $ do
      pendingWith "minChildTimeoutSeconds=30 makes a real timeout test take >30s; \
                  \needs a test seam to lower the floor"
      pauseFlag <- newSpawnPauseFlag
      resultMVar <- newEmptyMVar :: IO (MVar ChildResult)
      let cfg = defaultDelegationConfig { dcChildTimeoutSeconds = Just 30 }
          callback = putMVar resultMVar
          slowWorker :: Del.AgentWorkerBuilder
          slowWorker _ _ _ _ = do
            threadDelay 31000000  -- 31s, just over the 30s timeout
            pure (ChildWorkerOutcome (Just "done") CerCompleted 0 0 (Just (mkSystemSessionId "child")))
          resolver _task = pure (Right (undefined, slowWorker))
          input = DiSingle (Del.ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing True)
      _ <- runDelegateAsync cfg pauseFlag Nothing 0 input resolver callback (\_ _ _ _ -> pure ()) (pure (mkSystemSessionId "child")) (const (pure ()))
      result <- takeMVar resultMVar
      crStatus result `shouldBe` CsTimeout
      crExitReason result `shouldBe` CerTimeout

    it "spawn paused returns Left immediately" $ do
      pauseFlag <- newSpawnPauseFlag
      _ <- setSpawnPaused pauseFlag True
      let cfg = defaultDelegationConfig
          callback = const (pure ())
          dummyWorker :: Del.AgentWorkerBuilder
          dummyWorker _ _ _ _ = pure (ChildWorkerOutcome (Just "done") CerCompleted 0 0 (Just (mkSystemSessionId "child")))
          resolver _task = pure (Right (undefined, dummyWorker))
          input = DiSingle (Del.ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing True)
      eResult <- runDelegateAsync cfg pauseFlag Nothing 0 input resolver callback (\_ _ _ _ -> pure ()) (pure (mkSystemSessionId "child")) (const (pure ()))
      case eResult of
        Left err -> T.isInfixOf "paused" err `shouldBe` True
        Right _  -> expectationFailure "expected Left (paused)"
      _ <- setSpawnPaused pauseFlag False
      pure ()

    it "batch mode runs children concurrently (max_concurrent_children respected)" $ do
      pauseFlag <- newSpawnPauseFlag
      concurrencyState <- newMVar (0 :: Int, 0 :: Int)
      let cfg = defaultDelegationConfig { dcChildTimeoutSeconds = Just 30 }
          callback = const (pure ())
          mkTask i = Del.ChildTask "a1" ("task " <> T.pack (show i)) Nothing Nothing False Nothing Nothing True
          tasks = [mkTask i | i <- [1..5 :: Int]]
          input = DiBatch tasks
          resolver _task = pure (Right (undefined, concurrencyTrackingWorker concurrencyState))
      _ <- runDelegateAsync cfg pauseFlag Nothing 0 input resolver callback (\_ _ _ _ -> pure ()) (pure (mkSystemSessionId "child")) (const (pure ()))
      -- Wait a bit for all workers to finish
      threadDelay 500000  -- 500ms
      mc <- maxConcurrent concurrencyState
      mc `shouldSatisfy` (<= 3)  -- max_concurrent_children=3

    it "registerCompletedAgentResult stores the ChildResult in the registry" $ do
      rt <- newAgentRuntime
      let sid = Del.SubagentId "test-12345678"
          childSid = mkSystemSessionId "child"
          result = ChildResult
            { crTaskIndex = 0
            , crStatus = CsCompleted
            , crSummary = Just "done"
            , crExitReason = CerCompleted
            , crDurationSeconds = 1.0
            , crSubagentId = sid
            , crTokensInput = 0
            , crTokensOutput = 0
            , crToolTrace = []
            , crError = Nothing
            , crFilesRead = []
            , crFilesWritten = []
            , crChildSession = Just childSid
            , crProvider = Nothing
            }
      -- First register a running instance (simulates startAgent)
      _ <- startAgent rt sampleDefId sid (mkSystemSessionId "parent") childSid 0 (pure ())
      -- Then register the completed result
      registerCompletedAgentResult rt sid result
      mInst <- agentInstanceBySubagentId rt sid
      case mInst of
        Just inst -> do
          aiStatus inst `shouldBe` Stopped
          aiResult inst `shouldBe` Just result
        Nothing -> expectationFailure "instance not found in registry"

  describe "runDelegate (foreground/sync core)" $ do
    it "returns ChildResult with completed status for a successful worker" $ do
      pauseFlag <- newSpawnPauseFlag
      let cfg = defaultDelegationConfig
          resolver _task = pure (Right ( undefined
                                        , recordingWorker' "foreground done"
                                        , mkSystemSessionId "child"))
          input = DiSingle (Del.ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing True)
      eResult <- runDelegate cfg pauseFlag Nothing 0 input resolver
      case eResult of
        Left err -> expectationFailure ("expected Right but got Left: " <> T.unpack err)
        Right [result] -> do
          crStatus result `shouldBe` CsCompleted
          crSummary result `shouldBe` Just "foreground done"
          crExitReason result `shouldBe` CerCompleted
        Right _ -> expectationFailure "expected exactly one result"

    it "returns ChildResult with error status for a crashing worker" $ do
      pauseFlag <- newSpawnPauseFlag
      let cfg = defaultDelegationConfig
          crashingWorker :: Del.AgentWorkerBuilder
          crashingWorker _ _ _ _ = pure (ChildWorkerOutcome (Just "fail") CerError 0 0 Nothing)
          resolver _task = pure (Right (undefined, crashingWorker, mkSystemSessionId "child"))
          input = DiSingle (Del.ChildTask "a1" "do the thing" Nothing Nothing False Nothing Nothing True)
      eResult <- runDelegate cfg pauseFlag Nothing 0 input resolver
      case eResult of
        Right [result] -> crStatus result `shouldBe` CsError
        _ -> expectationFailure "expected Right with one error result"

    it "batch foreground mode returns results for all children" $ do
      pauseFlag <- newSpawnPauseFlag
      let cfg = defaultDelegationConfig { dcChildTimeoutSeconds = Just 30 }
          mkTask i = Del.ChildTask "a1" ("task " <> T.pack (show i)) Nothing Nothing False Nothing Nothing True
          tasks = [mkTask i | i <- [1..3 :: Int]]
          input = DiBatch tasks
          resolver _task = pure (Right ( undefined
                                        , recordingWorker' "done"
                                        , mkSystemSessionId "child"))
      eResult <- runDelegate cfg pauseFlag Nothing 0 input resolver
      case eResult of
        Right results -> length results `shouldBe` 3
        Left err -> expectationFailure ("expected Right but got Left: " <> T.unpack err)

    it "resolve error returns CsError" $ do
      pauseFlag <- newSpawnPauseFlag
      let cfg = defaultDelegationConfig
          resolver _task = pure (Left "agent def not found: nope")
          input = DiSingle (Del.ChildTask "nope" "do the thing" Nothing Nothing False Nothing Nothing True)
      eResult <- runDelegate cfg pauseFlag Nothing 0 input resolver
      case eResult of
        Right [result] -> do
          crStatus result `shouldBe` CsError
          crError result `shouldBe` Just "agent def not found: nope"
        _ -> expectationFailure "expected Right with one error result"

  describe "parseSpawnMode" $ do
    it "defaults to background when mode field is absent" $ do
      parseSpawnMode (object ["action" .= ("start" :: Text)])
        `shouldBe` SpawnModeBackground
    it "parses foreground mode" $ do
      parseSpawnMode (object ["action" .= ("start" :: Text), "mode" .= ("foreground" :: Text)])
        `shouldBe` SpawnModeForeground
    it "parses background mode explicitly" $ do
      parseSpawnMode (object ["action" .= ("start" :: Text), "mode" .= ("background" :: Text)])
        `shouldBe` SpawnModeBackground
    it "defaults to background for unrecognized mode" $ do
      parseSpawnMode (object ["action" .= ("start" :: Text), "mode" .= ("bogus" :: Text)])
        `shouldBe` SpawnModeBackground

  describe "encodeForegroundResults" $ do
    it "renders a completed result with status and summary" $ do
      let result = ChildResult
            { crTaskIndex = 0
            , crStatus = CsCompleted
            , crSummary = Just "task completed successfully"
            , crExitReason = CerCompleted
            , crDurationSeconds = 1.5
            , crSubagentId = Del.SubagentId "sa-a1-00000001"
            , crTokensInput = 100
            , crTokensOutput = 50
            , crToolTrace = []
            , crError = Nothing
            , crFilesRead = []
            , crFilesWritten = []
            , crChildSession = Just (mkSystemSessionId "child")
            , crProvider = Nothing
            }
          text = encodeForegroundResults [result]
      T.isInfixOf "sa-a1-00000001" text `shouldBe` True
      T.isInfixOf "CsCompleted" text `shouldBe` True
      T.isInfixOf "task completed successfully" text `shouldBe` True
    it "renders empty list as no children" $ do
      encodeForegroundResults [] `shouldBe` "(no children spawned)"

  describe "adAllowSpawn enforcement (authorizeStart gate)" $ do
    let mkGate role orchEnabled allow = AgentStartGate
          { gEffectiveRole = role
          , gOrchEnabled = orchEnabled
          , gAllowSpawn = allow
          }
        mkWiring gate = AgentStartWiring
          { aswDefBackend = error "unused by authorize"
          , aswRuntime = error "unused by authorize"
          , aswConfig = error "unused by authorize"
          , aswPauseFlag = error "unused by authorize"
          , aswParentActivity = Nothing
          , aswMintSession = error "unused by authorize"
          , aswParentDepth = 0
          , aswWorker = error "unused by authorize"
          , aswGate = gate
          , aswPaths = samplePaths
          , aswParentSession = sampleSession
            , aswRunRecords = Nothing
            , aswOnIdleCompletion = Nothing
            , aswOnSubagentSpawn = Nothing
            , aswOnSubagentSettle = Nothing
            , aswDefaultAgent = pure Nothing
          }
        validInput = object ["id" .= ("a1" :: Text), "goal" .= ("g" :: Text)]
        auth gate = authorizeStart (mkWiring gate) validInput

    it "Nothing + orchestrator role + switch on ⇒ allowed" $
      auth (mkGate (Just "orchestrator") True Nothing) `shouldBe` Right ()
    it "Nothing + leaf role ⇒ leafMsg" $
      auth (mkGate (Just "leaf") True Nothing) `shouldBe` Left leafMsg
    it "Nothing + orchestrator role + switch off ⇒ killSwitchMsg" $
      auth (mkGate (Just "orchestrator") False Nothing) `shouldBe` Left killSwitchMsg
    it "Just False blocks an orchestrator even with switch on ⇒ allowSpawnBlockedMsg" $
      auth (mkGate (Just "orchestrator") True (Just False)) `shouldBe` Left allowSpawnBlockedMsg
    it "Just True allows a leaf role (escape hatch) ⇒ allowed" $
      auth (mkGate (Just "leaf") True (Just True)) `shouldBe` Right ()
    it "Just False takes precedence over switch-off (most-specific message)" $
      auth (mkGate (Just "orchestrator") False (Just False)) `shouldBe` Left allowSpawnBlockedMsg
    it "Just True takes precedence over switch-off (override wins) ⇒ allowed" $
      auth (mkGate (Just "orchestrator") False (Just True)) `shouldBe` Right ()
    it "Just True takes precedence over leaf role ⇒ allowed" $
      auth (mkGate (Just "leaf") False (Just True)) `shouldBe` Right ()

  describe "encodeSpawnInfos — anti-polling text" $ do
    it "includes the anti-polling instruction for background spawns" $ do
      let si = Del.SpawnInfo
            { Del.siSubagentId = Del.SubagentId "sa-a1-00000001"
            , Del.siChildSession = mkSystemSessionId "child"
            , Del.siTaskIndex = 0
            }
          text = encodeSpawnInfos [si]
      ("do NOT call AGENT_MANAGE status" `T.isInfixOf` text) `shouldBe` True
      ("NO_REPLY" `T.isInfixOf` text) `shouldBe` True
      ("ALL expected completions" `T.isInfixOf` text) `shouldBe` True
    it "renders the empty list without the anti-polling block" $ do
      encodeSpawnInfos [] `shouldBe` "(no children spawned)"

  describe "AGENT_START child completion is unchanged (DoD 12)" $ do
    it "an AGENT_START child still appends completionMessage, not a peer notice" $ do
      withSystemTempDirectory "seal-agentstart-completion" $ \tmp -> do
        let paths = samplePaths { spState = tmp </> "state" }
        backend <- noneBackend
        rt <- newAgentRuntime
        pauseFlag <- newSpawnPauseFlag
        _ <- runTestApp (opRun (agentDefWriteOp backend sampleSession) localBackend
                               (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text)
                                       , "provider" .= ("ollama" :: Text), "model" .= ("llama3" :: Text)]))
        createDirectoryIfMissing True (sessionDir paths sampleSession)
        ran <- newIORef (0 :: Int)
        let wiring = AgentStartWiring
              { aswDefBackend = backend
              , aswRuntime = rt
              , aswConfig = pure defaultDelegationConfig
              , aswPauseFlag = pauseFlag
              , aswParentActivity = Nothing
              , aswMintSession = pure (mkSystemSessionId "agentstart-child")
              , aswParentDepth = 0
              , aswWorker = recordingWorker ran
              , aswGate = gateOpen
              , aswPaths = paths
              , aswParentSession = sampleSession
              , aswRunRecords = Nothing
              , aswOnIdleCompletion = Nothing
              , aswOnSubagentSpawn = Nothing
              , aswOnSubagentSettle = Nothing
              , aswDefaultAgent = pure Nothing
              }
        r <- runTestApp (opRun (agentStartOp wiring) localBackend
                              (object ["id" .= ("a1" :: Text), "goal" .= ("do the thing" :: Text)]))
        orIsError r `shouldBe` False
        threadDelay 200000
        sidecar <- readFile (sessionDir paths sampleSession </> "agent-completions.jsonl")
        let txt = T.pack sidecar
        T.isInfixOf "[subagent " txt `shouldBe` True
        T.isInfixOf "[session " txt `shouldBe` False

  describe "completionMessage — anti-polling text" $ do
    let mkResult = ChildResult
          { crTaskIndex = 0
          , crStatus = CsCompleted
          , crSummary = Just "done"
          , crExitReason = CerCompleted
          , crDurationSeconds = 1.0
          , crSubagentId = Del.SubagentId "sa-a1-00000001"
          , crTokensInput = 0
          , crTokensOutput = 0
          , crToolTrace = []
          , crError = Nothing
          , crFilesRead = []
          , crFilesWritten = []
          , crChildSession = Just (mkSystemSessionId "child")
          , crProvider = Nothing
          }
    it "includes the NO_REPLY instruction for late completions" $ do
      let text = completionMessage mkResult
      ("NO_REPLY" `T.isInfixOf` text) `shouldBe` True
      ("final answer" `T.isInfixOf` text) `shouldBe` True
    it "includes the subagent id and status" $ do
      let text = completionMessage mkResult
      ("sa-a1-00000001" `T.isInfixOf` text) `shouldBe` True
      ("CsCompleted" `T.isInfixOf` text) `shouldBe` True

  describe "secret discipline" $
    it "orRecorded carries the def fields (agent-visible data, recorded in full, not a vault secret)" $ do
      backend <- noneBackend
      let op = agentDefWriteOp backend sampleSession
      r <- runTestApp (opRun op localBackend (object ["id" .= ("a1" :: Text), "name" .= ("g" :: Text), "provider" .= ("p" :: Text), "model" .= ("m" :: Text), "system" .= ("not-a-secret" :: Text)]))
      let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
      T.isInfixOf "not-a-secret" recorded `shouldBe` True

