{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.StreamBrokerSpec (spec) where

import Data.Aeson (object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as KM
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Time (getCurrentTime, addUTCTime)
import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Concurrent.STM (TVar, atomically, modifyTVar')
import Control.Exception (Exception, throwIO)
import Katip (Severity (..), Scribe (..), permitItem, jsonFormat, Verbosity (V2))
import Seal.Logging.Global (setGlobalLogger, unsetGlobalLogger)
import Seal.Logging.Logger (closeSealLogger, newSealLoggerWithScribe)
import Control.Monad (void)
import Control.Concurrent.Async (concurrently)
import System.Timeout (timeout)
import Test.Hspec
import Test.QuickCheck (elements, forAll, ioProperty, listOf, property)

import Seal.Core.Types (mkSessionId, SessionId)
import Seal.Gateway.StreamBroker
import Seal.Gateway.Types.Stream (ChangedArea (..))

mkSid :: T.Text -> SessionId
mkSid t = case mkSessionId t of Right s -> s; Left _ -> error "bad sid"

-- | A controlled exception type so tests can simulate a dead connection
-- (mirrors 'Network.WebSockets.ConnectionClosed' without pulling in the
-- websockets dependency).
data DeadConnection = DeadConnection
  deriving stock (Show)

instance Exception DeadConnection

-- | A send action that throws, simulating a connection that dropped.
dieOnEvent :: BrokerEvent -> IO ()
dieOnEvent _ = throwIO DeadConnection

-- | Install a capture scribe as the global logger at the given permit
-- severity, run an action, then restore the no-op default. The permit is
-- the whole point: with 'permitItem InfoS' this mirrors the production
-- logger built from the default config level, so a Debug-severity line
-- would be dropped and a Warning would survive — which is exactly what
-- Unit 2b's DoD has to prove.
withCaptureLoggerAt :: Severity -> IO a -> IO (a, [T.Text])
withCaptureLoggerAt permit action = do
  ref <- newIORef []
  let scribe = Scribe
        { liPush = \item -> do
            let rendered = jsonFormat False V2 item
            modifyIORef' ref (T.pack (show rendered) :)
        , scribePermitItem = permitItem permit
        , scribeFinalizer = pure ()
        }
  logger <- newSealLoggerWithScribe scribe DebugS
  setGlobalLogger logger
  result <- action
  closeSealLogger logger
  captured <- readIORef ref
  unsetGlobalLogger
  pure (result, captured)

-- | Subscribe with a no-op close action (tests don't need real WS close).
subscribeTest :: StreamBroker -> SessionId -> (BrokerEvent -> IO ()) -> IO (TVar SessionId)
subscribeTest broker sid sendfn = subscribe broker sid sendfn (pure ())

spec :: Spec
spec = describe "Seal.Gateway.StreamBroker" $ do
  describe "session event numbers" $ do
    it "numbers one session's events 1..n in order, with two threads broadcasting" $ do
      broker <- newStreamBroker 10
      let sid = mkSid "seq-one"
      ref <- newIORef []
      _ <- subscribeSeq broker sid (\mSeq _ -> atomicModifyIORef' ref (\xs -> (mSeq : xs, ()))) (pure ())
      done <- newEmptyMVar
      let burst = do
            mapM_ (\i -> broadcast broker (BeEntryUpdate sid (object ["i" .= (i :: Int)]))) [1 .. 200]
            putMVar done ()
      _ <- forkIO burst
      _ <- forkIO burst
      takeMVar done >> takeMVar done
      reverse <$> readIORef ref `shouldReturn` map Just [1 .. 400]

    it "numbers each session separately, and leaves events of no session unnumbered" $
      property $ forAll (listOf (elements ["seq-a", "seq-b", "seq-c"])) $ \picks -> ioProperty $ do
        broker <- newStreamBroker 10
        ref <- newIORef []
        let capture mSeq ev = atomicModifyIORef' ref (\xs -> ((ev, mSeq) : xs, ()))
        _ <- subscribeSeq broker (mkSid "seq-a") capture (pure ())
        mapM_ (\t -> broadcast broker (BeActivity (mkSid t) (object []))) picks
        broadcast broker BeSkillsChanged
        seen <- reverse <$> readIORef ref
        let numbersFor t = [ n | (BeActivity s _, n) <- seen, s == mkSid t ]
            expected t = map Just [1 .. length (filter (== t) picks)]
        pure (all (\t -> numbersFor t == expected t) ["seq-a", "seq-b", "seq-c"]
              && [ n | (BeSkillsChanged, n) <- seen ] == [Nothing])

  it "broadcast fans events to subscribers filtered by session" $ do
    broker <- newStreamBroker 10
    refA <- newIORef ([] :: [BrokerEvent])
    refB <- newIORef ([] :: [BrokerEvent])
    void $ subscribeTest broker (mkSid "a") (\e -> modifyIORef' refA (e :))
    void $ subscribeTest broker (mkSid "b") (\e -> modifyIORef' refB (e :))
    let entry = object ["id" .= ("e1" :: T.Text)]
    broadcast broker (BeEntryRecorded (mkSid "a") entry)
    a <- readIORef refA
    b <- readIORef refB
    length a `shouldBe` 1  -- received (session a matches)
    length b `shouldBe` 0  -- filtered out (session b != a)

  it "BeEntryUpdate is session-filtered like BeEntryRecorded" $ do
    broker <- newStreamBroker 10
    refA <- newIORef ([] :: [BrokerEvent])
    refB <- newIORef ([] :: [BrokerEvent])
    void $ subscribeTest broker (mkSid "a") (\e -> modifyIORef' refA (e :))
    void $ subscribeTest broker (mkSid "b") (\e -> modifyIORef' refB (e :))
    let entry = object ["id" .= ("streaming" :: T.Text)]
    broadcast broker (BeEntryUpdate (mkSid "a") entry)
    a <- readIORef refA
    b <- readIORef refB
    length a `shouldBe` 1  -- received (session a matches)
    length b `shouldBe` 0  -- filtered out (session b != a)

  it "broadcastLists delivers to all subscribers" $ do
    broker <- newStreamBroker 10
    refA <- newIORef ([] :: [BrokerEvent])
    refB <- newIORef ([] :: [BrokerEvent])
    void $ subscribeTest broker (mkSid "a") (\e -> modifyIORef' refA (e :))
    void $ subscribeTest broker (mkSid "b") (\e -> modifyIORef' refB (e :))
    let snap = object ["tabs" .= ([] :: [T.Text])]
    broadcastLists broker snap
    a <- readIORef refA
    b <- readIORef refB
    length a `shouldBe` 1
    length b `shouldBe` 1

  it "subscribe over the global cap is rejected" $ do
    broker <- newStreamBroker 1
    refA <- newIORef ([] :: [BrokerEvent])
    refB <- newIORef ([] :: [BrokerEvent])
    void $ subscribeTest broker (mkSid "a") (\e -> modifyIORef' refA (e :))
    void $ subscribeTest broker (mkSid "b") (\e -> modifyIORef' refB (e :))  -- over cap
    -- the first subscriber still works
    let entry = object ["id" .= ("e1" :: T.Text)]
    broadcast broker (BeEntryRecorded (mkSid "a") entry)
    a <- readIORef refA
    b <- readIORef refB
    length a `shouldBe` 1
    length b `shouldBe` 0  -- the over-cap subscriber was never added

  it "BeListsSnapshot is the event the W6 broadcast triggers fire" $ do
    -- Smoke test: the broker delivers a BeListsSnapshot to all subscribers
    -- (the broadcastListsSnapshot helper in Seal.Gateway.Broadcast emits
    -- these after every state change). This pins the contract the W6 API
    -- triggers depend on.
    broker <- newStreamBroker 10
    ref <- newIORef ([] :: [BrokerEvent])
    void $ subscribeTest broker (mkSid "a") (\e -> modifyIORef' ref (e :))
    let snap = object ["type" .= ("lists" :: T.Text), "tabs" .= ([] :: [T.Text])]
    broadcastLists broker snap
    events <- readIORef ref
    case events of
      [BeListsSnapshot _] -> pure ()
      _                  -> expectationFailure ("expected exactly one BeListsSnapshot, got " <> show events)

  it "BeActivity is delivered to ALL subscribers (sidebar needs every tab's status, not just the focused session's)" $ do
    broker <- newStreamBroker 10
    refA <- newIORef ([] :: [BrokerEvent])
    refB <- newIORef ([] :: [BrokerEvent])
    void $ subscribeTest broker (mkSid "a") (\e -> modifyIORef' refA (e :))
    void $ subscribeTest broker (mkSid "b") (\e -> modifyIORef' refB (e :))
    let payload = object ["kind" .= ("harness-status" :: T.Text), "status" .= ("thinking" :: T.Text)]
    broadcast broker (BeActivity (mkSid "a") payload)
    a <- readIORef refA
    b <- readIORef refB
    -- Both subscribers receive the activity even though only one is
    -- focused on session "a" — the sidebar renders tab status for every
    -- open tab (e.g. a Telegram-originated turn must surface to a web
    -- client focused on a different session).
    length a `shouldBe` 1
    length b `shouldBe` 1

  -- Regression: a subscriber whose send throws (e.g. a closed WebSocket
  -- raising ConnectionClosed) must NOT propagate the exception to the
  -- caller. Before the fix, any slash command that triggered a lists
  -- broadcast 500ed the HTTP request once the single WS subscriber's
  -- connection had dropped.
  it "broadcast swallows a throwing subscriber and does not propagate" $ do
    broker <- newStreamBroker 10
    refHealthy <- newIORef ([] :: [BrokerEvent])
    void $ subscribeTest broker (mkSid "a") (\_e -> throwIO DeadConnection)
    void $ subscribeTest broker (mkSid "a") (\e -> modifyIORef' refHealthy (e :))
    let entry = object ["id" .= ("e1" :: T.Text)]
    broadcast broker (BeEntryRecorded (mkSid "a") entry)
    -- The healthy subscriber still received the event.
    h <- readIORef refHealthy
    length h `shouldBe` 1
    -- The dead subscriber was pruned (no longer in the subscriber list).
    count <- subscriberCount broker
    count `shouldBe` 1

  it "broadcast swallows a throwing subscriber for BeListsSnapshot (all-subscriber)" $ do
    broker <- newStreamBroker 10
    refHealthy <- newIORef ([] :: [BrokerEvent])
    void $ subscribeTest broker (mkSid "a") (\_e -> throwIO DeadConnection)
    void $ subscribeTest broker (mkSid "b") (\e -> modifyIORef' refHealthy (e :))
    let snap = object ["tabs" .= ([] :: [T.Text])]
    broadcastLists broker snap
    h <- readIORef refHealthy
    length h `shouldBe` 1
    count <- subscriberCount broker
    count `shouldBe` 1

  it "broadcast calls subClose when a subscriber's send throws" $ do
    -- When a subscriber is evicted (send threw), the broker should call
    -- its subClose action so the WS connection is actively closed and the
    -- client reconnects (rather than silently lingering as a zombie).
    broker <- newStreamBroker 10
    closedRef <- newIORef False
    void $ subscribe broker (mkSid "a") (\_e -> throwIO DeadConnection)
           (modifyIORef' closedRef (const True))
    let entry = object ["id" .= ("e1" :: T.Text)]
    broadcast broker (BeEntryRecorded (mkSid "a") entry)
    closed <- readIORef closedRef
    closed `shouldBe` True

  -- Regression: a subscriber whose send *blocks* (a zombie/half-open WS, or
  -- a backgrounded tab under TCP backpressure) must not hang the caller.
  -- HTTP handlers broadcast synchronously (e.g. handleTabNew ->
  -- triggerBroadcast); before the send timeout, a stuck WS made POST
  -- /api/tabs/new spin forever. The stuck subscriber is timed out, so the
  -- caller is never held; healthy subscribers still receive the event.
  --
  -- The stuck subscriber is NOT pruned or closed on the first miss. A single
  -- timeout only means "slow right now", and closing a live socket on it is
  -- what made healthy browsers reconnect in a loop (see the reconnect-storm
  -- guards below). It is retained and given more chances, so it survives
  -- this broadcast and a truly wedged one is dropped after
  -- 'maxSendStrikes' consecutive misses.
  it "broadcast does not block on a subscriber whose send hangs (times out, keeps it)" $ do
    broker <- newStreamBroker 10
    refHealthy <- newIORef ([] :: [BrokerEvent])
    void $ subscribeTest broker (mkSid "a") (\_e -> threadDelay maxBound)
    void $ subscribeTest broker (mkSid "a") (\e -> modifyIORef' refHealthy (e :))
    let entry = object ["id" .= ("e1" :: T.Text)]
    -- Outer guard (5s) is well above the broker's 2s send timeout: if the
    -- broker's timeout regresses, this fails fast instead of hanging the suite.
    timeout 5_000_000 (broadcast broker (BeEntryRecorded (mkSid "a") entry))
      >>= \case
        Nothing -> expectationFailure "broadcast blocked on a hung subscriber"
        Just () -> pure ()
    h <- readIORef refHealthy
    length h `shouldBe` 1
    count <- subscriberCount broker
    -- Both are still subscribed: the caller was released, but one slow send
    -- is not death, so the stuck subscriber keeps its slot for now.
    count `shouldBe` 2

  -- ── unsubscribe / remove-by-identity (Unit 1) ───────────────────────
  --
  -- Nothing ever removed a subscriber from 'sbSubs': 'acceptConn' subscribes
  -- and, when the peer goes away, simply returns. Dead entries were reaped
  -- only opportunistically by a later broadcast that tried to send to them —
  -- cheaply if the send raised, but the full per-send timeout if it blocked.
  -- Measured on a process that had been up ~22h: 15 connect events and zero
  -- teardowns. Past 'sbCap' the silent no-op in 'subscribe' means a new tab
  -- connects, receives nothing, and looks alive while being inert.
  describe "Seal.Gateway.StreamBroker.unsubscribe" $ do
    it "removes the subscriber, and a later broadcast does not reach it" $ do
      broker <- newStreamBroker 10
      ref <- newIORef ([] :: [BrokerEvent])
      subRef <- subscribeTest broker (mkSid "a") (\e -> modifyIORef' ref (e :))
      count <- subscriberCount broker
      count `shouldBe` 1
      unsubscribe broker subRef
      count' <- subscriberCount broker
      count' `shouldBe` 0
      broadcast broker (BeEntryRecorded (mkSid "a") (object ["id" .= ("e1" :: T.Text)]))
      events <- readIORef ref
      length events `shouldBe` 0

    it "is idempotent (a second call is a no-op)" $ do
      broker <- newStreamBroker 10
      subRef <- subscribeTest broker (mkSid "a") (\_ -> pure ())
      unsubscribe broker subRef
      unsubscribe broker subRef
      count <- subscriberCount broker
      count `shouldBe` 0

    -- The lost-update race. 'broadcast' snapshots the subscriber list at
    -- :168 and writes the WHOLE list back at :177, inside a guard that only
    -- fires when some send FAILED. So this test needs a throwing subscriber
    -- to arm that guard — with every send succeeding, no write happens and
    -- the test would pass vacuously on the buggy code.
    --
    -- Order: B (succeeds) first, then F (throws, arming the guard), then A
    -- (blocks, giving the main thread a deterministic window). Unsubscribing
    -- B while A is blocked leaves B in the stale snapshot, so the buggy
    -- write-back resurrects it.
    it "does not resurrect a subscriber unsubscribed during a fan-out" $ do
      broker <- newStreamBroker 10
      bHits <- newIORef (0 :: Int)
      subB <- subscribeTest broker (mkSid "a") (\_ -> modifyIORef' bHits (+ 1))
      void $ subscribeTest broker (mkSid "a") dieOnEvent
      entered <- newEmptyMVar
      release <- newEmptyMVar
      void $ subscribeTest broker (mkSid "a") $ \_ -> do
        putMVar entered ()
        takeMVar release
      let entry = object ["id" .= ("e1" :: T.Text)]
      void $ forkIO (broadcast broker (BeEntryRecorded (mkSid "a") entry))
      -- Wait until A's send has been entered: B and F have already run.
      takeMVar entered
      unsubscribe broker subB
      putMVar release ()
      -- Let the fan-out finish (F's throw + the write-back).
      threadDelay 200_000
      count <- subscriberCount broker
      count `shouldBe` 1  -- only A remains; B must stay gone
      hitsAfter <- readIORef bHits
      broadcast broker (BeEntryRecorded (mkSid "a") entry)
      threadDelay 200_000
      hitsFinal <- readIORef bHits
      hitsFinal `shouldBe` hitsAfter  -- no further delivery to B

    -- A concurrently-added subscriber must survive the write-back. This also
    -- needs the guard armed (F throws), otherwise no write happens and the
    -- test proves nothing on the buggy code.
    it "does not drop a subscriber added during a fan-out" $ do
      broker <- newStreamBroker 10
      void $ subscribeTest broker (mkSid "a") dieOnEvent
      entered <- newEmptyMVar
      release <- newEmptyMVar
      void $ subscribeTest broker (mkSid "a") $ \_ -> do
        putMVar entered ()
        takeMVar release
      let entry = object ["id" .= ("e1" :: T.Text)]
      void $ forkIO (broadcast broker (BeEntryRecorded (mkSid "a") entry))
      takeMVar entered
      void $ subscribeTest broker (mkSid "a") (\_ -> pure ())
      putMVar release ()
      threadDelay 200_000
      count <- subscriberCount broker
      count `shouldBe` 2  -- the blocked one + the one added mid-flight

  -- ── reconnect-storm regression (the eviction of healthy connections) ──
  --
  -- Observed on a live gateway: 46 connections and 48 prunes in 138s, a
  -- `fan-out took ~2.1s` line on almost every one, and the browser's console
  -- full of "Data frame received after close" / "Close received after close".
  --
  -- The cycle: a send that timed out (a slow peer) was treated as proof the
  -- subscriber was DEAD, so 'fanOut' closed the socket. The client's onclose
  -- reconnects, the new connection broadcasts a lists snapshot, that fan-out
  -- hits the same timeout, and the socket is closed again — so a healthy
  -- browser can never stay connected.
  --
  -- These tests pin the three properties that break the cycle.
  describe "Seal.Gateway.StreamBroker reconnect-storm guards" $ do
    -- (1) A slow send must not close a connection that is still alive.
    -- Marking it suspect and retrying later is fine; closing it is not,
    -- because the client cannot tell "slow" from "evicted" and reconnects.
    it "does not close a subscriber whose send merely timed out" $ do
      broker <- newStreamBroker 10
      closedRef <- newIORef (0 :: Int)
      void $ subscribe broker (mkSid "a") (\_e -> threadDelay maxBound)
             (modifyIORef' closedRef (+ 1))
      timeout 5_000_000 (broadcast broker (BeEntryRecorded (mkSid "a") (object ["id" .= ("e1" :: T.Text)])))
        >>= \case
          Nothing -> expectationFailure "broadcast blocked on a slow subscriber"
          Just () -> pure ()
      closed <- readIORef closedRef
      closed `shouldBe` 0

    -- (2) A timed-out subscriber is retained, so a later event still reaches
    -- it once it drains. Pruning it permanently would silently stop its
    -- updates while its socket stayed open — the zombie the timeout guards
    -- against must not become the outcome the timeout creates.
    it "keeps a timed-out subscriber so a later event still reaches it" $ do
      broker <- newStreamBroker 10
      slow <- newIORef True
      hits <- newIORef (0 :: Int)
      void $ subscribeTest broker (mkSid "a") $ \_e -> do
        isSlow <- readIORef slow
        if isSlow then threadDelay maxBound else modifyIORef' hits (+ 1)
      let entry = object ["id" .= ("e1" :: T.Text)]
      timeout 5_000_000 (broadcast broker (BeEntryRecorded (mkSid "a") entry))
        >>= \case
          Nothing -> expectationFailure "broadcast blocked"
          Just () -> pure ()
      -- The peer drains; the next event must be delivered.
      writeIORef slow False
      broadcast broker (BeEntryRecorded (mkSid "a") entry)
      n <- readIORef hits
      n `shouldBe` 1
      count <- subscriberCount broker
      count `shouldBe` 1

    -- (3) A subscriber whose send THROWS is still pruned and closed: that is
    -- a genuinely dead connection, and the close is what lets the client
    -- reconnect. The timeout must not be conflated with this case.
    it "still prunes and closes a subscriber whose send throws" $ do
      broker <- newStreamBroker 10
      closedRef <- newIORef (0 :: Int)
      void $ subscribe broker (mkSid "a") dieOnEvent (modifyIORef' closedRef (+ 1))
      broadcast broker (BeEntryRecorded (mkSid "a") (object ["id" .= ("e1" :: T.Text)]))
      closed <- readIORef closedRef
      closed `shouldBe` 1
      count <- subscriberCount broker
      count `shouldBe` 0

    -- (4) Two concurrent fan-outs that both find the same subscriber dead
    -- must close its socket exactly once. A second close frame on an
    -- already-closed socket is the browser's "Close received after close".
    it "closes a dead subscriber once, even when fan-outs race" $ do
      broker <- newStreamBroker 10
      closes <- newIORef (0 :: Int)
      void $ subscribe broker (mkSid "a") dieOnEvent
             (atomicModifyIORef' closes (\n -> (n + 1, ())))
      let entry = object ["id" .= ("e1" :: T.Text)]
      done <- newEmptyMVar
      void $ forkIO (broadcast broker (BeEntryRecorded (mkSid "a") entry) >> putMVar done ())
      broadcast broker (BeEntryRecorded (mkSid "a") entry)
      takeMVar done
      n <- readIORef closes
      n `shouldBe` 1

    -- (5) The escape hatch: a subscriber that misses EVERY send must still be
    -- dropped, or a permanently wedged socket would hold a slot forever
    -- (past 'sbCap', a new tab connects and receives nothing). This is the
    -- property the old single-timeout prune was reaching for; it now takes
    -- 'maxSendStrikes' consecutive misses, so a merely slow tab is safe.
    it "drops a subscriber that misses every send, after maxSendStrikes" $ do
      broker <- newStreamBroker 10
      closedRef <- newIORef (0 :: Int)
      void $ subscribe broker (mkSid "a") (\_e -> threadDelay maxBound)
             (modifyIORef' closedRef (+ 1))
      let entry = object ["id" .= ("e1" :: T.Text)]
      -- Enough broadcasts to pass the strike threshold. Each is bounded by
      -- the 2s send timeout, so this is a few seconds; the outer guard keeps
      -- a regression from hanging the suite.
      timeout 20_000_000
        (mapM_ (\_ -> broadcast broker (BeEntryRecorded (mkSid "a") entry)) [1 .. 4 :: Int])
        >>= \case
          Nothing -> expectationFailure "broadcasts blocked"
          Just () -> pure ()
      count <- subscriberCount broker
      count `shouldBe` 0
      closed <- readIORef closedRef
      closed `shouldBe` 1

    -- (6) The stale-snapshot race that produces "Data frame received after
    -- close". 'fanOut' snapshots the subscriber list, then delivers. A second
    -- fan-out can snapshot the same subscriber before the first closes it and
    -- deliver afterwards — writing a data frame onto a socket that has
    -- already been sent its close frame. The guarded send must refuse.
    --
    -- Determinism: the blocker is focused on a DIFFERENT session, so the
    -- session event that closes the throwing subscriber never waits on it,
    -- and runs to completion while the global fan-out is still parked inside
    -- the blocker holding its stale snapshot.
    it "never sends a frame after the subscriber was closed" $ do
      broker <- newStreamBroker 10
      entered <- newEmptyMVar
      release <- newEmptyMVar
      -- Focused on "b" and parked on its only send: holds the global fan-out
      -- open, and never sees the "a" session event at all.
      void $ subscribeTest broker (mkSid "b") $ \_ -> putMVar entered () >> takeMVar release
      -- Throws on every send that reaches it: this is the one that is closed.
      deadCalls <- newIORef (0 :: Int)
      void $ subscribe broker (mkSid "a")
        (\_ -> do
            modifyIORef' deadCalls (+ 1)
            throwIO DeadConnection)
        (pure ())
      -- A GLOBAL event, so this fan-out takes no session send lock: it
      -- snapshots both subscribers and then blocks on the blocker, holding a
      -- snapshot that still includes the throwing subscriber.
      done <- newEmptyMVar
      void $ forkIO (broadcast broker (BeChanged ChangedProviders) >> putMVar done ())
      takeMVar entered
      -- Now close the throwing subscriber with a session event, which uses
      -- that session's own lock and so is not stuck behind the global one.
      broadcast broker (BeEntryRecorded (mkSid "a") (object ["id" .= ("e1" :: T.Text)]))
      -- Let the global fan-out resume. Its stale snapshot still holds the
      -- now-closed subscriber; the guarded send must refuse to write to it
      putMVar release ()
      takeMVar done
      -- Exactly one call: the session fan-out's, which is what closed it.
      -- The global fan-out's later attempt must not reach it.
      calls <- readIORef deadCalls
      calls `shouldBe` 1

  -- ── broadcast diagnostics (Unit 2b) ─────────────────────────────────
  --
  -- A blocked handler used to leave NO trace: 'requestTimingMiddleware'
  -- logs only inside the 'respond' continuation, so a handler that never
  -- produced a Response logged nothing at all. The consequence was visible
  -- in the incident this work came from — a 42 MB log with no POST line for
  -- a session that HAD been created on disk. These lines are Warning (not
  -- Debug) so they survive the default Info filter.
  describe "Seal.Gateway.StreamBroker.broadcast diagnostics" $ do
    it "logs a Warning when it prunes a failed subscriber" $ do
      broker <- newStreamBroker 10
      void $ subscribeTest broker (mkSid "a") dieOnEvent
      (_, logs) <- withCaptureLoggerAt InfoS $
        broadcast broker (BeEntryRecorded (mkSid "a") (object ["id" .= ("e1" :: T.Text)]))
      let joined = T.intercalate "\n" logs
      joined `shouldSatisfy` T.isInfixOf "pruning"
      -- Severity check: the line survives a permitItem InfoS scribe, i.e. it
      -- is an Info-or-above item, not a Debug one.
      joined `shouldSatisfy` T.isInfixOf "Warning"

    it "stays silent for a fast fan-out with no failures" $ do
      broker <- newStreamBroker 10
      ref <- newIORef ([] :: [BrokerEvent])
      void $ subscribeTest broker (mkSid "a") (\e -> modifyIORef' ref (e :))
      (_, logs) <- withCaptureLoggerAt InfoS $
        broadcast broker (BeEntryRecorded (mkSid "a") (object ["id" .= ("e1" :: T.Text)]))
      let joined = T.intercalate "\n" logs
      -- A healthy fan-out must not warn. (The subscriber count is 1 and the
      -- send is instantaneous, so neither the prune branch nor the slow
      -- branch fires.)
      joined `shouldNotSatisfy` T.isInfixOf "[broadcast]"

    it "does not leak event content into the diagnostics" $ do
      broker <- newStreamBroker 10
      void $ subscribeTest broker (mkSid "a") dieOnEvent
      let secret = "SUPER-SECRET-PAYLOAD-xyzzy" :: T.Text
      (_, logs) <- withCaptureLoggerAt InfoS $
        broadcast broker (BeEntryRecorded (mkSid "a") (object ["id" .= secret]))
      let joined = T.intercalate "\n" logs
      joined `shouldSatisfy` T.isInfixOf "pruning"
      -- Ids and counts only — the event payload must never reach the log.
      joined `shouldNotSatisfy` T.isInfixOf secret

  describe "Seal.Gateway.StreamBroker.markContextWarned" $ do
    -- The once-per-session guarantee rests entirely on this primitive: the
    -- release action is NOT under the session lock, so two cleanups for one
    -- session genuinely can overlap. Two SEQUENTIAL calls would also pass a
    -- non-atomic check-then-act, so the concurrency case is the real test.
    it "claims a session once and refuses every later claim" $ do
      b <- newStreamBroker 10
      let sid = mkSid "ctx-once"
      first <- markContextWarned b sid
      second <- markContextWarned b sid
      first `shouldBe` True
      second `shouldBe` False

    it "gives the claim to exactly one of two concurrent callers" $ do
      b <- newStreamBroker 10
      let sid = mkSid "ctx-race"
      (a, c) <- concurrently (markContextWarned b sid) (markContextWarned b sid)
      [a, c] `shouldMatchList` [True, False]

    it "tracks sessions independently" $ do
      b <- newStreamBroker 10
      let a = mkSid "ctx-a"
          b2 = mkSid "ctx-b"
      one <- markContextWarned b a
      two <- markContextWarned b b2
      again <- markContextWarned b a
      one `shouldBe` True
      two `shouldBe` True
      again `shouldBe` False

  describe "Seal.Gateway.StreamBroker.workingSessions" $ do
    it "counts a session whose turn waits for a person as working" $ do
      broker <- newStreamBroker 10
      _ <- addLiveTurn broker (mkSid "asking") "t1"
      -- Waiting for an answer takes the session out of the thinking set.
      setThinking broker (mkSid "asking") True
      setThinking broker (mkSid "asking") False
      working <- workingSessions broker
      working `shouldBe` Set.fromList [mkSid "asking"]

    it "counts a thinking session without a recorded turn as working" $ do
      broker <- newStreamBroker 10
      setThinking broker (mkSid "woken") True
      working <- workingSessions broker
      working `shouldBe` Set.fromList [mkSid "woken"]

    it "drops a session once its turn ended and it stopped thinking" $ do
      broker <- newStreamBroker 10
      _ <- addLiveTurn broker (mkSid "done") "t1"
      setThinking broker (mkSid "done") True
      _ <- removeLiveTurn broker (mkSid "done") "t1"
      setThinking broker (mkSid "done") False
      working <- workingSessions broker
      Set.null working `shouldBe` True

  -- ── reconcileStaleThinking ──────────────────────────────────────────
  --
  -- The stale-thinking sweep must never clear a session that is still
  -- working: the web sidebar, the chat channels' /watch set, and the /bg
  -- connection all treat "harness-status: idle" as "the turn is over".
  -- (Regression: a 34-minute turn was cleared at the 30-minute mark while
  -- it was still streaming tool calls, so the tab jumped to the top of
  -- Active Tabs as idle-unread and sat there until the turn really ended.)
  describe "Seal.Gateway.StreamBroker.reconcileStaleThinking" $ do
    it "clears sessions that have been SILENT longer than the threshold" $ do
      broker <- newStreamBroker 10
      setThinking broker (mkSid "stale") True
      backdateThinking broker (mkSid "stale") 120
      cleared <- reconcileStaleThinking broker notBusy 60
      cleared `shouldBe` Set.fromList [mkSid "stale"]
      remaining <- thinkingSessions broker
      Set.null remaining `shouldBe` True

    it "does NOT clear sessions whose last activity is recent" $ do
      broker <- newStreamBroker 10
      setThinking broker (mkSid "fresh") True
      cleared <- reconcileStaleThinking broker notBusy 3600
      Set.null cleared `shouldBe` True
      remaining <- thinkingSessions broker
      remaining `shouldBe` Set.fromList [mkSid "fresh"]

    it "broadcasts an idle harness-status for each cleared session" $ do
      broker <- newStreamBroker 10
      ref <- newIORef ([] :: [BrokerEvent])
      void $ subscribeTest broker (mkSid "stale") (\e -> modifyIORef' ref (e :))
      setThinking broker (mkSid "stale") True
      backdateThinking broker (mkSid "stale") 120
      void $ reconcileStaleThinking broker notBusy 60
      events <- readIORef ref
      -- BeActivity is all-subscriber, so the subscriber focused on "stale"
      -- receives the idle event.
      any isIdleActivity events `shouldBe` True

    -- The reported bug: a long turn that keeps producing output must not be
    -- declared idle just because the turn itself is old. Every
    -- session-scoped broadcast refreshes the stamp, so the sweep measures
    -- silence, not turn duration.
    it "does NOT clear a silent-looking session that just produced activity" $ do
      broker <- newStreamBroker 10
      setThinking broker (mkSid "busy") True
      backdateThinking broker (mkSid "busy") 120
      -- A tool-call activity: what a running turn emits constantly.
      broadcast broker (BeActivity (mkSid "busy") (object
        [ "kind" .= ("tool-call" :: T.Text)
        , "tool" .= ("BASH" :: T.Text)
        ]))
      cleared <- reconcileStaleThinking broker notBusy 60
      Set.null cleared `shouldBe` True
      remaining <- thinkingSessions broker
      remaining `shouldBe` Set.fromList [mkSid "busy"]

    it "counts a recorded transcript entry as activity" $ do
      broker <- newStreamBroker 10
      setThinking broker (mkSid "busy") True
      backdateThinking broker (mkSid "busy") 120
      broadcast broker (BeEntryRecorded (mkSid "busy") (object ["id" .= ("e1" :: T.Text)]))
      cleared <- reconcileStaleThinking broker notBusy 60
      Set.null cleared `shouldBe` True

    -- Second guard: the caller's busy predicate (turn in flight, or
    -- background children still running). A session parked on a long silent
    -- sub-agent run is alive, not stale.
    it "does NOT clear a silent session the caller reports as busy" $ do
      broker <- newStreamBroker 10
      setThinking broker (mkSid "parked") True
      backdateThinking broker (mkSid "parked") 120
      cleared <- reconcileStaleThinking broker (\_ -> pure True) 60
      Set.null cleared `shouldBe` True
      remaining <- thinkingSessions broker
      remaining `shouldBe` Set.fromList [mkSid "parked"]

    it "restarts the clock of a busy session so a later sweep leaves it alone" $ do
      broker <- newStreamBroker 10
      setThinking broker (mkSid "parked") True
      backdateThinking broker (mkSid "parked") 120
      void (reconcileStaleThinking broker (\_ -> pure True) 60)
      cleared <- reconcileStaleThinking broker notBusy 60
      Set.null cleared `shouldBe` True

    -- An entry frame arriving after the idle broadcast must not resurrect
    -- the session in the thinking set (there is nothing to keep alive).
    it "does not re-add a session that already broadcast idle" $ do
      broker <- newStreamBroker 10
      setThinking broker (mkSid "done") True
      setThinking broker (mkSid "done") False
      broadcast broker (BeEntryRecorded (mkSid "done") (object ["id" .= ("e1" :: T.Text)]))
      remaining <- thinkingSessions broker
      Set.null remaining `shouldBe` True
    where
      notBusy :: SessionId -> IO Bool
      notBusy _ = pure False

      -- Backdate a thinking session's last-activity stamp so it looks
      -- silent to the sweep.
      backdateThinking :: StreamBroker -> SessionId -> Int -> IO ()
      backdateThinking broker sid secondsAgo = do
        now <- getCurrentTime
        atomically $ modifyTVar' (sbThinking broker)
          (Map.adjust (const (addUTCTime (negate (fromIntegral secondsAgo)) now)) sid)

      isIdleActivity :: BrokerEvent -> Bool
      isIdleActivity (BeActivity _ payload) =
        case payload of
          A.Object o -> case KM.lookup "status" o of
            Just (A.String "idle") -> True
            _                      -> False
          _ -> False
      isIdleActivity _ = False
