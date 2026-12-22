{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
module Seal.Gateway.BroadcastSpec (spec) where

import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Concurrent.STM (TVar, newTVarIO)
import Control.Exception (catch, SomeException, ErrorCall (..), throwIO, try)
import Control.Monad (void)
import Data.List (sort)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock (addUTCTime)
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Data.Default (def)
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Seal.Channel.Caps (AskPrompt (..), ChannelCaps (..))
import Seal.Handles.AskReply (AskKind (..))
import Seal.Core.Types (mkSessionId, OpName (..), SessionId, sessionIdText)
import Seal.Config.Paths (SealPaths (..))
import Seal.Gateway.Broadcast (announceAgentDefWrites, announceAudited, announceCronWrites, announceSkillWrites, broadcastSubagentChanged, broadcastSubagentSettled, broadcastToolCall, contextTruncationChoiceNotice, ensureTabAndAnnounce, wrapCapsForAskStatus)
import Seal.Gateway.Types.Stream (ChangedArea (..))
import Seal.Handles.Tab (TabKind (..))
import Seal.Tabs (newTabsHandle, snapshotTabs)
import Seal.Tabs.Types (Tab (..), TabRef (..), tlTabs)
import Seal.Skills.Backend qualified as Skill
import Seal.Skills.Types (mkSkillId)
import Seal.Agent.Def.Backend qualified as Def
import Seal.Agent.Def.Workdir (AgentDefBackend (..))
import Seal.Agent.Def.Types (mkAgentDefId)
import Seal.Cron.Store (CronStore (..), memoryCronStore)
import Seal.Cron.Types (CronJob (..), mkCronJobId)
import Seal.Cron.Operations (createJob)
import Seal.Cron.Scheduler (CronScheduler (..), tick)
import Seal.Gateway.StreamBroker
  (BrokerEvent (..), StreamBroker, newStreamBroker, subscribe, thinkingSessions)

mkSid :: Text -> SessionId
mkSid t = case mkSessionId t of Right s -> s; Left _ -> error "bad sid"

-- | Seal paths rooted in a temp dir, so the snapshot builder's session
-- scans read an empty tree instead of the operator's real state.
tmpPaths :: FilePath -> SealPaths
tmpPaths root = SealPaths
  { spHome = root
  , spConfig = root <> "/config"
  , spState = root <> "/state"
  , spKeys = root <> "/keys"
  , spCache = root <> "/cache"
  }

-- | The session ids a @lists@ frame names as bound to a tab, in tab order.
listsTabSids :: BrokerEvent -> Maybe [Text]
listsTabSids (BeListsSnapshot payload) =
  case payload of
    A.Object o -> case KM.lookup "tabs" o of
      Just (A.Array tabs) -> Just [ sid | t <- foldr (:) [] tabs, Just sid <- [boundSid t] ]
      _ -> Nothing
    _ -> Nothing
  where
    boundSid (A.Object t) = case KM.lookup "session_id" t of
      Just (A.String s) -> Just s
      _ -> Nothing
    boundSid _ = Nothing
listsTabSids _ = Nothing

-- | Every @lists@ frame's bound session ids, oldest first.
listsAt :: [BrokerEvent] -> [[Text]]
listsAt = foldr (\e acc -> maybe acc (: acc) (listsTabSids e)) []

-- | Subscribe with a no-op close action and collect events into an IORef.
collectEvents :: StreamBroker -> SessionId -> IO (TVar SessionId, IORef [BrokerEvent])
collectEvents broker sid = do
  ref <- newIORef ([] :: [BrokerEvent])
  tv <- subscribe broker sid (\e -> modifyIORef' ref (e :)) (pure ())
  pure (tv, ref)

-- | Extract the kind string from a BeActivity event payload.
activityKind :: BrokerEvent -> Maybe Text
activityKind (BeActivity _ payload) =
  case payload of
    A.Object o -> case KM.lookup "kind" o of
      Just (A.String s) -> Just s
      _ -> Nothing
    _ -> Nothing
activityKind _ = Nothing

-- | The session id a BeActivity event is keyed on.
eventSession :: BrokerEvent -> Maybe SessionId
eventSession (BeActivity sid _) = Just sid
eventSession _ = Nothing

-- | The keys of an object payload, sorted.
keysOf :: A.Value -> [T.Text]
keysOf (A.Object o) = sort (map Key.toText (KM.keys o))
keysOf _ = []

-- | Extract the tool name from a BeActivity tool-call event payload.
activityToolName :: BrokerEvent -> Maybe Text
activityToolName (BeActivity _ payload) =
  case payload of
    A.Object o -> case KM.lookup "tool" o of
      Just (A.String s) -> Just s
      _ -> Nothing
    _ -> Nothing
activityToolName _ = Nothing

-- | Extract the tool input from a BeActivity tool-call event payload.
activityToolInput :: BrokerEvent -> Maybe Text
activityToolInput (BeActivity _ payload) =
  case payload of
    A.Object o -> case KM.lookup "input" o of
      Just (A.String s) -> Just s
      _ -> Nothing
    _ -> Nothing
activityToolInput _ = Nothing

-- | Extract the status string from a BeActivity harness-status event.
harnessStatusVal :: BrokerEvent -> Maybe Text
harnessStatusVal (BeActivity _ payload) =
  case payload of
    A.Object o -> case KM.lookup "status" o of
      Just (A.String s) -> Just s
      _ -> Nothing
    _ -> Nothing
harnessStatusVal _ = Nothing

-- | Check whether any collected event carries the given harness status.
hasStatus :: Text -> [BrokerEvent] -> Bool
hasStatus expected = any (\e -> harnessStatusVal e == Just expected)

-- | Poll an IORef until the predicate holds, or timeout after the given
-- number of microseconds (retrying every 10ms). Avoids flaky timing-based
-- assertions on loaded CI runners.
waitFor :: Int -> IO a -> (a -> Bool) -> IO Bool
waitFor totalWaitUs readAction predicate = go totalWaitUs
  where
    stepUs = 10000  -- 10ms per poll
    go remaining
      | remaining <= 0 = pure False
      | otherwise = do
          val <- readAction
          if predicate val
            then pure True
            else do
              threadDelay stepUs
              go (remaining - stepUs)

spec :: Spec
spec = describe "Seal.Gateway.Broadcast" $ do
  describe "stores agent turns write through" $ do
    let changes = do
          broker <- newStreamBroker 10
          (_, ref) <- collectEvents broker (mkSid "changes")
          let seen = reverse . filter isChange <$> readIORef ref
              isChange = \case
                BeSkillsChanged -> True
                BeAgentDefsChanged -> True
                BeChanged _ -> True
                _ -> False
          pure (Just broker, seen)
        failing :: IO ()
        failing = throwIO (ErrorCall "write failed")
        swallow :: IO () -> IO ()
        swallow act = void (try act :: IO (Either ErrorCall ()))

    it "a saved skill write announces skills; a read or a failed write does not" $ do
      (mBroker, seen) <- changes
      sb <- announceSkillWrites mBroker <$> Skill.noneBackend
      sid <- either (fail . T.unpack) pure (mkSkillId "greet")
      _ <- Skill.sbList sb
      _ <- Skill.sbRead sb sid
      swallow (Skill.sbDelete (announceSkillWrites mBroker (sb { Skill.sbDelete = const failing })) sid)
      seen `shouldReturn` []
      Skill.sbDelete sb sid
      seen `shouldReturn` [BeSkillsChanged]

    it "a saved agent-definition write announces agent defs; a failed one does not" $ do
      (mBroker, seen) <- changes
      base <- Def.noneBackend
      aid <- either (fail . T.unpack) pure (mkAgentDefId "helper")
      swallow (adbDelete (announceAgentDefWrites mBroker (base { adbDelete = const failing })) aid)
      _ <- adbList (announceAgentDefWrites mBroker base)
      seen `shouldReturn` []
      adbDelete (announceAgentDefWrites mBroker base) aid
      seen `shouldReturn` [BeAgentDefsChanged]

    it "an audited secret write announces secrets; audited skill and agent writes are left to their stores" $ do
      (mBroker, seen) <- changes
      announceAudited mBroker (OpName "SKILL_MANAGE") (Just "write")
      announceAudited mBroker (OpName "AGENT_DEF_MANAGE") (Just "delete")
      announceAudited mBroker (OpName "MEMORY_MANAGE") (Just "write")
      seen `shouldReturn` []
      announceAudited mBroker (OpName "SECRET_MANAGE") (Just "put")
      seen `shouldReturn` [BeChanged ChangedSecrets]

    it "a saved schedule change announces schedules; a failed one does not" $ do
      (mBroker, seen) <- changes
      base <- memoryCronStore
      jid <- either (fail . T.unpack) pure (mkCronJobId "daily")
      swallow (csDelete (announceCronWrites mBroker (base { csDelete = const failing })) jid)
      _ <- csList (announceCronWrites mBroker base) False
      seen `shouldReturn` []
      csDelete (announceCronWrites mBroker base) jid
      seen `shouldReturn` [BeChanged ChangedSchedules]

    it "a change Seal makes to a stored schedule after a run announces schedules; one to a missing schedule does not" $ do
      (mBroker, seen) <- changes
      base <- memoryCronStore
      missing <- either (fail . T.unpack) pure (mkCronJobId "gone")
      _ <- csModify (announceCronWrites mBroker base) missing id
      seen `shouldReturn` []
      job <- either (fail . T.unpack) pure =<< createJob base "Daily" "0 8 * * *" Nothing "hello" Nothing Nothing Nothing True False
      _ <- csModify (announceCronWrites mBroker base) (cjId job) id
      seen `shouldReturn` [BeChanged ChangedSchedules]

    it "a scheduled run through the schedule store open pages follow announces schedules" $ do
      (mBroker, seen) <- changes
      base <- memoryCronStore
      job <- either (fail . T.unpack) pure =<< createJob base "Every minute" "* * * * *" Nothing "hello" Nothing Nothing Nothing True False
      stop <- newTVarIO False
      let store = announceCronWrites mBroker base
          scheduler = CronScheduler
            { csStore = store
            , csFireDelegate = \_ -> pure (Right (mkSid "cron-run"))
            , csClock = pure (addUTCTime 600 (cjCreatedAt job))
            , csTickInterval = 60
            , csStopSignal = stop
            , csMaxConcurrent = 5
            , csNotifyHuman = \_ -> pure ()
            }
      tick scheduler
      ran <- csRead base (cjId job)
      fmap cjRunCount ran `shouldBe` Just 1
      seen `shouldReturn` [BeChanged ChangedSchedules]

  describe "broadcastToolCall" $ do

    it "broadcasts a BeActivity tool-call event with tool name and input" $ do
      broker <- newStreamBroker 10
      let sid = mkSid "tool1"
      (_, ref) <- collectEvents broker sid
      let secretOps = Set.empty :: Set OpName
      broadcastToolCall (Just broker) sid (OpName "SHELL_EXEC") "ls -la" secretOps
      events <- readIORef ref
      let toolEvents = filter (\e -> activityKind e == Just "tool-call") events
      length toolEvents `shouldBe` 1
      case toolEvents of
        (e : _) -> do
          activityToolName e `shouldBe` Just "SHELL_EXEC"
          activityToolInput e `shouldBe` Just "ls -la"
        [] -> fail "expected at least one tool-call event"

    it "redacts input for secret opcodes" $ do
      broker <- newStreamBroker 10
      let sid = mkSid "tool2"
      (_, ref) <- collectEvents broker sid
      let secretOps = Set.fromList [OpName "SECRET_MANAGE"] :: Set OpName
      broadcastToolCall (Just broker) sid (OpName "SECRET_MANAGE") "{\"name\":\"vault-key\"}" secretOps
      events <- readIORef ref
      let toolEvents = filter (\e -> activityKind e == Just "tool-call") events
      length toolEvents `shouldBe` 1
      case toolEvents of
        (e : _) -> do
          activityToolName e `shouldBe` Just "SECRET_MANAGE"
          activityToolInput e `shouldBe` Just "<redacted>"
        [] -> fail "expected at least one tool-call event"

    it "truncates long input to 120 characters" $ do
      broker <- newStreamBroker 10
      let sid = mkSid "tool3"
      (_, ref) <- collectEvents broker sid
      let secretOps = Set.empty :: Set OpName
          longInput = T.replicate 200 "x"
      broadcastToolCall (Just broker) sid (OpName "FILE_WRITE") longInput secretOps
      events <- readIORef ref
      let toolEvents = filter (\e -> activityKind e == Just "tool-call") events
      case toolEvents of
        (e : _) -> case activityToolInput e of
          Just inp -> do
            T.length inp `shouldBe` 123  -- 120 + "..."
            "..." `T.isSuffixOf` inp `shouldBe` True
          Nothing -> fail "expected tool input"
        [] -> fail "expected at least one tool-call event"

    it "is a no-op when broker is Nothing" $ do
      let sid = mkSid "tool4"
          secretOps = Set.empty :: Set OpName
      -- Should not throw; just a no-op.
      broadcastToolCall Nothing sid (OpName "SHELL_EXEC") "ls" secretOps

  describe "wrapCapsForAskStatus" $ do

    it "broadcasts idle before ccPrompt blocks and thinking after it returns" $ do
      broker <- newStreamBroker 10
      let sid = mkSid "s1"
      (_, ref) <- collectEvents broker sid
      -- An MVar to control when the inner ccPrompt unblocks: the wrapped
      -- prompt calls the inner prompt, which blocks on the MVar until the
      -- test fills it. This lets us observe the idle broadcast BEFORE the
      -- answer arrives.
      unblockMVar <- newEmptyMVar
      let innerCaps = def
            { ccPrompt = \_AskPrompt -> do
                _ <- takeMVar unblockMVar
                pure "the answer"
            }
          wrapped = wrapCapsForAskStatus (Just broker) sid innerCaps
      -- Fork the wrapped ccPrompt so we can observe events before + after
      resultMVar <- newEmptyMVar
      _ <- forkIO $ do
        ans <- ccPrompt wrapped (AskPrompt "what?" [] AkAskHuman)
        putMVar resultMVar ans
      -- Wait for the idle broadcast to fire (poll up to 5 seconds to
      -- avoid flakiness on loaded CI runners).
      idleSeen <- waitFor 5000000 (readIORef ref) (hasStatus "idle")
      idleSeen `shouldBe` True
      -- The session should NOT be in the thinking set (it's idle now)
      thinkingBefore <- thinkingSessions broker
      Set.notMember sid thinkingBefore `shouldBe` True
      -- Now "the human answers" — unblock the inner prompt
      putMVar unblockMVar ()
      ans <- takeMVar resultMVar
      ans `shouldBe` "the answer"
      -- After ccPrompt returns, the thinking broadcast should have fired
      eventsAfter <- readIORef ref
      hasStatus "thinking" eventsAfter `shouldBe` True
      -- The session should be back in the thinking set
      thinkingAfter <- thinkingSessions broker
      Set.member sid thinkingAfter `shouldBe` True

    it "preserves the ccPrompt return value (passes through the answer)" $ do
      broker <- newStreamBroker 10
      let sid = mkSid "s2"
          innerCaps = def
            { ccPrompt = \_AskPrompt -> pure "hello world"
            }
          wrapped = wrapCapsForAskStatus (Just broker) sid innerCaps
      ans <- ccPrompt wrapped (AskPrompt "q?" [] AkAskHuman)
      ans `shouldBe` "hello world"

    it "preserves other ChannelCaps fields (ccSend, ccShowHuman, ccStreaming, ccPromptSecret)" $ do
      broker <- newStreamBroker 10
      let sid = mkSid "s3"
      sendRef <- newIORef ([] :: [Text])
      let innerCaps = def
            { ccSend = \t -> modifyIORef' sendRef (t :)
            , ccPrompt = \_ -> pure "ans"
            , ccPromptSecret = \_ -> pure "secret"
            , ccStreaming = False
            , ccShowHuman = \t -> modifyIORef' sendRef (("SHOW:" <> t) :)
            }
          wrapped = wrapCapsForAskStatus (Just broker) sid innerCaps
      -- ccSend works
      ccSend wrapped "hi"
      sends <- readIORef sendRef
      "hi" `elem` sends `shouldBe` True
      -- ccShowHuman works
      ccShowHuman wrapped "msg"
      sends2 <- readIORef sendRef
      "SHOW:msg" `elem` sends2 `shouldBe` True
      -- ccPromptSecret works
      secret <- ccPromptSecret wrapped "prompt"
      secret `shouldBe` "secret"
      -- ccStreaming preserved
      ccStreaming wrapped `shouldBe` False

    it "is a no-op when broker is Nothing (no broadcast, passthrough)" $ do
      let sid = mkSid "s4"
          innerCaps = def { ccPrompt = \_AskPrompt -> pure "passthrough" }
          wrapped = wrapCapsForAskStatus Nothing sid innerCaps
      ans <- ccPrompt wrapped (AskPrompt "q?" [] AkAskHuman)
      ans `shouldBe` "passthrough"

    it "broadcasts thinking even when the inner ccPrompt throws" $ do
      broker <- newStreamBroker 10
      let sid = mkSid "s5"
      (_, ref) <- collectEvents broker sid
      let innerCaps = def
            { ccPrompt = \_AskPrompt -> error "boom"
            }
          wrapped = wrapCapsForAskStatus (Just broker) sid innerCaps
      -- The exception should propagate (the wrapper doesn't swallow it),
      -- but the thinking broadcast should still fire so the session is
      -- not stuck in idle after the error.
      _ <- ccPrompt wrapped (AskPrompt "q?" [] AkAskHuman)
        `catch` \(_e :: SomeException) -> pure "caught"
      events <- readIORef ref
      hasStatus "idle" events `shouldBe` True
      hasStatus "thinking" events `shouldBe` True

  describe "ensureTabAndAnnounce" $ do
    -- A handoff (AGENT_MANAGE action=handoff) inserts a tab for the new
    -- top-level session but used to announce nothing, so an open page kept
    -- the session invisible until some unrelated state change happened to
    -- broadcast a `lists` frame. These pin the announce.

    it "tells every connection about the new tab, with the session it binds" $
      withSystemTempDirectory "seal-tab-announce" $ \tmp -> do
        broker <- newStreamBroker 10
        (_, ref) <- collectEvents broker (mkSid "watcher")
        tabsH <- newTabsHandle
        let sid = mkSid "20261206-205047-786-b0bb"
        ensureTabAndAnnounce (Just broker) (tmpPaths tmp) tabsH KindAi sid
        announced <- waitFor 5000000 (readIORef ref) (not . null . listsAt)
        announced `shouldBe` True
        events <- readIORef ref
        listsAt events `shouldBe` [[sessionIdText sid]]

    it "still inserts the tab when there is no broker (CLI, tests)" $
      withSystemTempDirectory "seal-tab-nobroker" $ \tmp -> do
        tabsH <- newTabsHandle
        let sid = mkSid "s-cli"
        ensureTabAndAnnounce Nothing (tmpPaths tmp) tabsH KindAi sid
        tl <- snapshotTabs tabsH
        map tRef (tlTabs tl) `shouldBe` [BoundSession sid]

    it "does not announce when the tab was already there" $
      withSystemTempDirectory "seal-tab-idempotent" $ \tmp -> do
        broker <- newStreamBroker 10
        (_, ref) <- collectEvents broker (mkSid "watcher")
        tabsH <- newTabsHandle
        let sid = mkSid "s-dup"
        ensureTabAndAnnounce (Just broker) (tmpPaths tmp) tabsH KindAi sid
        -- Drop the first frame so only a second announce could be seen.
        _ <- waitFor 5000000 (readIORef ref) (not . null)
        modifyIORef' ref (const [])
        ensureTabAndAnnounce (Just broker) (tmpPaths tmp) tabsH KindAi sid
        threadDelay 200000
        events <- readIORef ref
        filter (\case BeListsSnapshot _ -> True; _ -> False) events `shouldBe` []

    it "announces only once for the same session (a second call is a no-op)" $
      withSystemTempDirectory "seal-tab-once" $ \tmp -> do
        broker <- newStreamBroker 10
        (_, ref) <- collectEvents broker (mkSid "watcher")
        tabsH <- newTabsHandle
        let sid = mkSid "s-once"
        ensureTabAndAnnounce (Just broker) (tmpPaths tmp) tabsH KindAi sid
        ensureTabAndAnnounce (Just broker) (tmpPaths tmp) tabsH KindAi sid
        threadDelay 200000
        events <- readIORef ref
        length (filter (\case BeListsSnapshot _ -> True; _ -> False) events) `shouldBe` 1

    it "leaves the tab list unchanged when the session is already bound" $
      withSystemTempDirectory "seal-tab-bound" $ \tmp -> do
        tabsH <- newTabsHandle
        let sid = mkSid "s-bound"
        ensureTabAndAnnounce Nothing (tmpPaths tmp) tabsH KindAi sid
        ensureTabAndAnnounce Nothing (tmpPaths tmp) tabsH KindProvider sid
        tl <- snapshotTabs tabsH
        length (tlTabs tl) `shouldBe` 1
        map tKind (tlTabs tl) `shouldBe` [KindAi]

-- ---------------------------------------------------------------------------
-- Sub-agent frames
-- ---------------------------------------------------------------------------

  describe "broadcastSubagentChanged / broadcastSubagentSettled" $ do
    it "sends a subagent-changed frame keyed on the CHILD, to a parent-focused subscriber" $ do
      -- The property the panel depends on: a person watching session A must
      -- receive a frame about A's child. 'BeActivity' is the one frame the
      -- broker does not filter by focus, so this is the frame these use.
      broker <- newStreamBroker 10
      let parent = mkSid "parent-1"
          childSid = mkSid "child-1"
      (_, ref) <- collectEvents broker parent
      broadcastSubagentChanged (Just broker) childSid
      threadDelay 100000
      events <- readIORef ref
      map activityKind events `shouldBe` [Just "subagent-changed"]
      -- And the envelope names the CHILD, not the subscriber's focus.
      map eventSession events `shouldBe` [Just childSid]

    it "sends a subagent-settled frame, distinguishable from the spawn frame" $ do
      broker <- newStreamBroker 10
      let parent = mkSid "parent-2"
          childSid = mkSid "child-2"
      (_, ref) <- collectEvents broker parent
      broadcastSubagentSettled (Just broker) childSid
      threadDelay 100000
      events <- readIORef ref
      map activityKind events `shouldBe` [Just "subagent-settled"]

    it "is a no-op with no broker" $ do
      -- Test wirings pass Nothing; the emitters must not throw.
      broadcastSubagentChanged Nothing (mkSid "child-3")
      broadcastSubagentSettled Nothing (mkSid "child-3")
      True `shouldBe` True

    it "carries no state, only the kind" $ do
      -- A frame that carried the state would be a second source of truth for
      -- it; the record is the one that survives a restart. The client re-reads.
      broker <- newStreamBroker 10
      let parent = mkSid "parent-4"
      (_, ref) <- collectEvents broker parent
      broadcastSubagentSettled (Just broker) (mkSid "child-4")
      threadDelay 100000
      events <- readIORef ref
      [ keysOf payload | BeActivity _ payload <- events ] `shouldSatisfy` all (== ["kind"])

  describe "contextTruncationChoiceNotice" $ do
    it "broadcasts a no-direction assistant notice with the session id in the id" $ do
      broker <- newStreamBroker 10
      let sid = mkSid "sid-notice-1"
      (_, ref) <- collectEvents broker sid
      contextTruncationChoiceNotice (Just broker) sid "Compaction is not available yet; continuing with the shortened context."
      threadDelay 100000
      events <- readIORef ref
      case [ e | e@(BeEntryRecorded _ _) <- events ] of
        [BeEntryRecorded gotSid payload] -> do
          gotSid `shouldBe` sid
          case payload of
            A.Object o -> do
              KM.lookup "id" o `shouldBe` Just (A.String "context-truncation-choice-sid-notice-1")
              KM.lookup "role" o `shouldBe` Just (A.String "assistant")
              KM.lookup "content" o `shouldBe` Just (A.String "Compaction is not available yet; continuing with the shortened context.")
              KM.lookup "direction" o `shouldBe` Nothing
            _ -> expectationFailure "expected a JSON object notice"
        _ -> expectationFailure ("expected exactly one notice event, got " <> show (length events))

    it "is a no-op with no broker" $
      contextTruncationChoiceNotice Nothing (mkSid "sid-notice-2") "line"
