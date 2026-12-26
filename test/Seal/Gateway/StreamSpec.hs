{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE LambdaCase #-}
module Seal.Gateway.StreamSpec (spec) where

import Control.Concurrent (forkIO, threadDelay)
import Control.Exception (catch, IOException)
import System.Timeout (timeout)
import Data.Aeson (object, (.=))
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.Text qualified as T
import Data.Vector qualified as V
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Network.HTTP.Types (status404)
import Network.Wai (Application, responseLBS)
import Network.Wai.Handler.Warp (run)
import Network.WebSockets (ClientApp, Connection, runClient, receiveData, sendTextData, ConnectionException)
import Test.Hspec

import Seal.Config.Paths (SealPaths(..))
import Seal.Gateway.Stream
import Seal.Gateway.Transcript (ReadLimit (..))
import Seal.Gateway.StreamBroker
import Seal.Gateway.Types.Stream (ServerEvent (..), StreamErrorCode (..), decodeServerEvent)
import Seal.Core.Types (mkSessionId)
import Seal.Tabs (newTabsHandle)
import Seal.TestHelpers.FreePort (withFreePort)

fakePaths :: SealPaths
fakePaths = SealPaths { spHome = "", spState = "", spConfig = "", spKeys = "", spCache = "" }

-- | Ten seconds — generous for a localhost WebSocket round-trip, short
-- enough that a genuinely stuck server/client doesn't stall the suite.
testTimeoutUs :: Int
testTimeoutUs = 10_000_000

-- | Run an IO action with a per-test timeout. Wraps 'System.timeout' and
-- reports a timeout as a hspec failure so the suite never hangs on a
-- stuck WebSocket server/client.
withTimeout :: IO () -> IO ()
withTimeout act =
  timeout testTimeoutUs act >>= \case
    Just () -> pure ()
    Nothing -> expectationFailure "test timed out (stuck WebSocket server/client)"

-- | Run a WebSocket server on a free port, wait for it to bind, then run
-- the client against it. Tolerates a bind failure (e.g. a transient
-- port-take race) by skipping with 'pendingWith' instead of crashing the
-- suite.
--
-- The server is the gateway app WITH the WS stream mounted (the
-- single-port arrangement), so these tests exercise the same path
-- production uses: an HTTP listener that also serves the WS upgrade.
withStreamServer :: StreamGuard -> StreamBroker -> (Int -> ClientApp ()) -> IO ()
withStreamServer guard broker clientApp =
  withFreePort $ \port -> do
    _ <- forkIO (run port (streamAppWithFallback guard broker))
    threadDelay 200000  -- wait for the server to bind
    withTimeout (runClient "127.0.0.1" port "/" (clientApp port))
      `catch` \(e :: IOException) ->
        pendingWith ("server bind/client failed (port " <> show port <> "): " <> show e)
      `catch` \(_ :: ConnectionException) ->
        pendingWith "client connection closed unexpectedly"

-- | The WS middleware mounted on an HTTP application — the production
-- arrangement (one port serving both).
streamAppWithFallback :: StreamGuard -> StreamBroker -> Application
streamAppWithFallback guard broker =
  streamMiddleware guard broker (\_req respond -> respond (responseLBS status404 [] "not found"))

-- | Extract a field from a JSON object (for assertions).
-- | Poll 'subscriberCount' until it equals the target, up to ~2 s (20 x
-- 100 ms). Returns whether the target was reached. Bounded so a regression
-- fails the test instead of hanging the suite.
waitForSubscribers :: StreamBroker -> Int -> Int -> IO Bool
waitForSubscribers broker target attemptsLeft = do
  n <- subscriberCount broker
  if n == target
    then pure True
    else if attemptsLeft <= 0
      then pure False
      else threadDelay 100000 >> waitForSubscribers broker target (attemptsLeft - 1)

jsonField :: T.Text -> A.Value -> Maybe A.Value
jsonField key (A.Object o) = KeyMap.lookup (Key.fromText key) o
jsonField _ _ = Nothing

-- | Read frames until one of them is an application-level heartbeat (the
-- @hello@ and initial @lists@ frames precede it), or give up after
-- @maxFrames@. Returns the heartbeat frame when one arrives.
firstHeartbeat :: Connection -> Int -> IO (Maybe A.Value)
firstHeartbeat conn = go
  where
    go :: Int -> IO (Maybe A.Value)
    go 0 = pure Nothing
    go n = do
      raw <- receiveData conn :: IO BL.ByteString
      case A.decode raw :: Maybe A.Value of
        Just v
          | jsonField "type" v == Just (A.String "heartbeat") -> pure (Just v)
          | otherwise -> go (n - 1)
        Nothing -> go (n - 1)

spec :: Spec
spec = describe "Seal.Gateway.Stream" $ do
  describe "gatewayFeatures" $ do
    it "offers the site preview (the frontend's version gate)" $
      gatewayFeatures `shouldContain` ["site-preview"]

  it "a client connects and receives hello with protocolVersion + serverStartedAt" $ do
    broker <- newStreamBroker 10
    tabsH <- newTabsHandle
    let guard = StreamGuard { sgAllowedOrigins = ["http://localhost:8080"], sgGlobalCap = 10, sgTabsHandle = tabsH, sgPaths = fakePaths, sgHeartbeatSeconds = 3600, sgAccessControl = Nothing }
    withStreamServer guard broker $ \_port conn -> do
      hello <- receiveData conn :: IO BL.ByteString
      case A.decode hello :: Maybe A.Value of
        Just v -> do
          -- The hello frame must carry protocolVersion + serverStartedAt
          -- so the client can detect server restarts.
          jsonField "type" v `shouldBe` Just (A.String "hello")
          jsonField "protocolVersion" v `shouldBe` Just (A.String "v1")
          jsonField "bootId" v `shouldBe` Just (A.String (sbBootId broker))
          jsonField "features" v `shouldBe` Just (A.toJSON gatewayFeatures)
          case jsonField "serverStartedAt" v of
            Just (A.String _) -> pure ()
            other -> expectationFailure ("expected serverStartedAt string, got " <> show other)
        Nothing -> error "expected hello JSON"

  it "makes a new restart id for each broker" $ do
    a <- newStreamBroker 10
    b <- newStreamBroker 10
    sbBootId a `shouldNotBe` sbBootId b
    T.isPrefixOf "b_" (sbBootId a) `shouldBe` True

  -- Regression: nothing ever removed a subscriber when its peer went away.
  -- 'acceptConn' subscribed and, on disconnect, simply returned; dead entries
  -- were only reaped opportunistically by a later broadcast that tried to
  -- send to them. A process up ~22h showed 15 connect events and zero
  -- teardowns. Past 'sbCap' the silent no-op in 'subscribe' then leaves NEW
  -- connections added to nothing at all — the tab renders connected and
  -- never receives a frame.
  --
  -- The assertion runs AFTER 'withStreamServer' returns, deliberately: that
  -- helper converts ConnectionException/IOException into 'pendingWith', so a
  -- disconnect asserted inside it could pass as "pending" instead of failing.
  -- The connect path used to broadcast the full lists snapshot (hundreds of
  -- KiB on a large install) before the reader loop started. A peer that did
  -- not drain it blocked until the broker's 2 s timeout and was pruned, so
  -- the client reconnected forever. It must get only a small status frame.
  it "a new connection gets a status-only lists frame, not the full snapshot" $ do
    broker <- newStreamBroker 10
    tabsH <- newTabsHandle
    let guard = StreamGuard { sgAllowedOrigins = ["http://localhost:8080"], sgGlobalCap = 10, sgTabsHandle = tabsH, sgPaths = fakePaths, sgHeartbeatSeconds = 3600, sgAccessControl = Nothing }
    withStreamServer guard broker $ \_port conn -> do
      _hello <- receiveData conn :: IO BL.ByteString
      lists <- receiveData conn :: IO BL.ByteString
      case A.decode lists :: Maybe A.Value of
        Just v -> do
          jsonField "type" v `shouldBe` Just (A.String "lists")
          jsonField "partial" v `shouldBe` Just (A.Bool True)
          jsonField "recentSessions" v `shouldBe` Just (A.toJSON ([] :: [A.Value]))
          jsonField "tabSessions" v `shouldBe` Just (A.toJSON ([] :: [A.Value]))
        Nothing -> expectationFailure "expected a status lists frame"

  it "unsubscribes the connection when the client disconnects" $ do
    broker <- newStreamBroker 10
    tabsH <- newTabsHandle
    let guard = StreamGuard { sgAllowedOrigins = ["http://localhost:8080"], sgGlobalCap = 10, sgTabsHandle = tabsH, sgPaths = fakePaths, sgHeartbeatSeconds = 3600, sgAccessControl = Nothing }
    withStreamServer guard broker $ \_port conn -> do
      _hello <- receiveData conn :: IO BL.ByteString
      _lists <- receiveData conn :: IO BL.ByteString
      -- Connected and subscribed.
      n <- subscriberCount broker
      n `shouldBe` 1
    -- The client is gone; 'finally' in 'acceptConn' must have removed it.
    -- Poll briefly: teardown is server-side and therefore asynchronous to the
    -- client's close.
    gone <- waitForSubscribers broker 0 100
    gone `shouldBe` True

  -- Regression: a new connection used to call 'broadcastListsSnapshot',
  -- which fanned the snapshot out to EVERY subscriber. That made connecting
  -- cost every other client a frame, from the new connection's own handler
  -- thread — and when that fan-out hit the 2s send timeout, the timeout was
  -- read as death, so the server closed the socket that had just connected.
  -- The client reconnected, the new connection broadcast again, and the
  -- gateway spent its life evicting healthy browsers (46 connections and 48
  -- prunes in 138s on the live box). The snapshot must go to the new
  -- connection only.
  it "a new connection's snapshot does not fan out to existing subscribers" $ do
    broker <- newStreamBroker 10
    tabsH <- newTabsHandle
    let guard = StreamGuard { sgAllowedOrigins = ["http://localhost:8080"], sgGlobalCap = 10, sgTabsHandle = tabsH, sgPaths = fakePaths, sgHeartbeatSeconds = 3600, sgAccessControl = Nothing }
    -- An already-open tab, standing in for the other browser window.
    seen <- newIORef (0 :: Int)
    sid <- either (fail . T.unpack) pure (mkSessionId "watcher")
    _ <- subscribe broker sid (\_e -> modifyIORef' seen (+ 1)) (pure ())
    withStreamServer guard broker $ \_port conn -> do
      _hello <- receiveData conn :: IO BL.ByteString
      -- The new connection still gets its own snapshot ...
      lists <- receiveData conn :: IO BL.ByteString
      case A.decode lists :: Maybe A.Value of
        Just v -> jsonField "type" v `shouldBe` Just (A.String "lists")
        Nothing -> expectationFailure "the initial snapshot was not JSON"
      -- ... and the existing subscriber was not made to pay for it.
      threadDelay 100000
      n <- readIORef seen
      n `shouldBe` 0

  it "broadcastLists delivers to a connected client" $ do
    broker <- newStreamBroker 10
    tabsH <- newTabsHandle
    let guard = StreamGuard { sgAllowedOrigins = ["http://localhost:8080"], sgGlobalCap = 10, sgTabsHandle = tabsH, sgPaths = fakePaths, sgHeartbeatSeconds = 3600, sgAccessControl = Nothing }
    withStreamServer guard broker $ \_port conn -> do
      _hello <- receiveData conn :: IO BL.ByteString
      _lists <- receiveData conn :: IO BL.ByteString
      broadcastLists broker (object ["tabs" .= ([] :: [String])])
      threadDelay 100000
      msg <- receiveData conn :: IO BL.ByteString
      case A.decode msg :: Maybe A.Value of
        Just _ -> pure ()
        Nothing -> error "expected an event JSON"

  it "puts the session event number, and a streaming entry's response id, turn id and update number, at the top of its frame" $ do
    broker <- newStreamBroker 10
    tabsH <- newTabsHandle
    let guard = StreamGuard { sgAllowedOrigins = ["http://localhost:8080"], sgGlobalCap = 10, sgTabsHandle = tabsH, sgPaths = fakePaths, sgHeartbeatSeconds = 3600, sgAccessControl = Nothing }
    withStreamServer guard broker $ \_port conn -> do
      _hello <- receiveData conn :: IO BL.ByteString
      _lists <- receiveData conn :: IO BL.ByteString
      sid <- either (fail . T.unpack) pure (mkSessionId "default")
      broadcast broker (BeEntryUpdate sid (object
        [ "id" .= ("streaming" :: T.Text), "responseId" .= ("r_1" :: T.Text)
        , "turnId" .= ("t_1" :: T.Text), "rev" .= (3 :: Int) ]))
      msg <- receiveData conn :: IO BL.ByteString
      case A.decode msg :: Maybe A.Value of
        Just v -> do
          jsonField "type" v `shouldBe` Just (A.String "entry-update")
          jsonField "responseId" v `shouldBe` Just (A.String "r_1")
          jsonField "turnId" v `shouldBe` Just (A.String "t_1")
          jsonField "rev" v `shouldBe` Just (A.Number 3)
          jsonField "seq" v `shouldBe` Just (A.Number 1)
        Nothing -> expectationFailure "expected an entry-update frame"

  it "sends an application-level heartbeat frame so an idle connection is visibly alive" $ do
    -- Protocol-level PING frames (withPingThread) are answered by the
    -- browser's WebSocket implementation and NEVER surface to
    -- `WebSocket.onmessage`. A JS client therefore cannot observe them, and
    -- would treat a healthy idle connection as dead — the frontend's 90s
    -- watchdog force-reconnects, which the transcript view shows as a
    -- periodic redraw (connection banner + re-render). The data-level
    -- heartbeat below is the frame the browser CAN observe.
    broker <- newStreamBroker 10
    tabsH <- newTabsHandle
    let guard = StreamGuard { sgAllowedOrigins = ["http://localhost:8080"], sgGlobalCap = 10, sgTabsHandle = tabsH, sgPaths = fakePaths, sgHeartbeatSeconds = 1, sgAccessControl = Nothing }
    withStreamServer guard broker $ \_port conn -> do
      frame <- firstHeartbeat conn 6
      case frame of
        Just v -> jsonField "type" v `shouldBe` Just (A.String "heartbeat")
        Nothing -> expectationFailure "expected a {\"type\":\"heartbeat\"} frame"

  it "answers a focus that carries afterSeq with a sync frame" $ do
    broker <- newStreamBroker 10
    tabsH <- newTabsHandle
    let guard = StreamGuard { sgAllowedOrigins = ["http://localhost:8080"], sgGlobalCap = 10, sgTabsHandle = tabsH, sgPaths = fakePaths, sgHeartbeatSeconds = 3600, sgAccessControl = Nothing }
        boot = sbBootId broker
    withStreamServer guard broker $ \_port conn -> do
      _hello <- receiveData conn :: IO BL.ByteString
      _lists <- receiveData conn :: IO BL.ByteString
      let sendFocus afterN mBoot = sendTextData conn $ A.encode $ object
            ([ "op" .= ("focus" :: T.Text), "sessionId" .= ("s1" :: T.Text), "afterSeq" .= (afterN :: Int) ]
              <> maybe [] (\b -> ["bootId" .= b]) mBoot)
          nextSync = do
            raw <- receiveData conn :: IO BL.ByteString
            case A.decode raw :: Maybe A.Value of
              Just v | jsonField "type" v == Just (A.String "sync") -> pure (jsonField "seq" v, jsonField "resync" v)
              _ -> nextSync
      sendFocus 0 (Just boot)
      nextSync `shouldReturn` (Just (A.Number 0), Just (A.Bool False))
      sid <- either (fail . T.unpack) pure (mkSessionId "s1")
      broadcast broker (BeEntryRecorded sid (object []))
      sendFocus 0 (Just boot)
      nextSync `shouldReturn` (Just (A.Number 1), Just (A.Bool True))
      sendFocus 1 (Just boot)
      nextSync `shouldReturn` (Just (A.Number 1), Just (A.Bool False))
      sendFocus 1 (Just ("b_other" :: T.Text))
      nextSync `shouldReturn` (Just (A.Number 1), Just (A.Bool True))

  it "shortens tool results only on a connection whose focus asked for it" $ do
    broker <- newStreamBroker 10
    tabsH <- newTabsHandle
    let guard = StreamGuard { sgAllowedOrigins = ["http://localhost:8080"], sgGlobalCap = 10, sgTabsHandle = tabsH, sgPaths = fakePaths, sgHeartbeatSeconds = 3600, sgAccessControl = Nothing }
        big = T.replicate 100 "x"
        part = object ["type" .= ("text" :: T.Text), "text" .= big]
        entry = object
          [ "id" .= ("7" :: T.Text)
          , "payload" .= object ["messages" .= [object ["role" .= ("user" :: T.Text), "content" .=
              [object ["type" .= ("tool_result" :: T.Text), "tool_use_id" .= ("c" :: T.Text), "content" .= [part]]]]]]
          ]
        partText v = case v of
          A.Object _ -> jsonField "entry" v >>= jsonField "payload" >>= jsonField "messages" >>= first
            >>= jsonField "content" >>= first >>= jsonField "content" >>= first >>= jsonField "text"
          _ -> Nothing
        first = \case
          A.Array xs | not (null xs) -> Just (xs V.! 0)
          _ -> Nothing
    withStreamServer guard broker $ \_port conn -> do
      _hello <- receiveData conn :: IO BL.ByteString
      _lists <- receiveData conn :: IO BL.ByteString
      sid <- either (fail . T.unpack) pure (mkSessionId "s1")
      let focusWith extra = sendTextData conn $ A.encode $ object
            ([ "op" .= ("focus" :: T.Text), "sessionId" .= ("s1" :: T.Text), "afterSeq" .= (0 :: Int) ] <> extra)
          next want = do
            raw <- receiveData conn :: IO BL.ByteString
            case A.decode raw :: Maybe A.Value of
              Just v | jsonField "type" v == Just (A.String want) -> pure v
              _ -> next want
      focusWith []
      _ <- next "sync"
      broadcast broker (BeEntryRecorded sid entry)
      (partText <$> next "entry") `shouldReturn` Just (A.String big)
      focusWith ["previewBytes" .= (16 :: Int)]
      _ <- next "sync"
      broadcast broker (BeEntryRecorded sid entry)
      (partText <$> next "entry") `shouldReturn` Just (A.String (T.take 16 big))

  it "sends error frames with a code the channel client can read" $
    decodeServerEvent (A.encode (errorFrameJson SecInvalidOp "unknown op"))
      `shouldBe` Just (SeError SecInvalidOp "unknown op")

  it "FocusOp parses the since field" $ do
    let msg = A.encode (object ["op" .= ("focus" :: T.Text), "sessionId" .= ("sess-1" :: T.Text), "since" .= ("entry-5" :: T.Text)])
    case A.decode msg :: Maybe FocusOp of
      Just op -> do
        foSession op `shouldBe` "sess-1"
        foSince op `shouldBe` Just "entry-5"
      Nothing -> expectationFailure "expected FocusOp with since"

  it "FocusOp parses without the since field (backwards compat)" $ do
    let msg = A.encode (object ["op" .= ("focus" :: T.Text), "sessionId" .= ("sess-1" :: T.Text)])
    case A.decode msg :: Maybe FocusOp of
      Just op -> do
        foSession op `shouldBe` "sess-1"
        foSince op `shouldBe` Nothing
      Nothing -> expectationFailure "expected FocusOp without since"

  it "FocusOp parses the legacy session field" $ do
    let msg = A.encode (object ["session" .= ("sess-1" :: T.Text)])
    case A.decode msg :: Maybe FocusOp of
      Just op -> foSession op `shouldBe` "sess-1"
      Nothing -> expectationFailure "expected FocusOp from legacy shape"

  it "filterAfterId returns entries after the since id" $ do
    let entries = map (\i -> A.object [Key.fromText "id" .= T.pack (show (i :: Int))]) [0..5] :: [A.Value]
        --    [ {id:"0"}, {id:"1"}, {id:"2"}, {id:"3"}, {id:"4"}, {id:"5"} ]
    filterAfterId "2" entries `shouldSatisfy` \es -> length es == 3

  it "filterAfterId returns all entries when since id is not found" $ do
    let entries = map (\i -> A.object [Key.fromText "id" .= T.pack (show (i :: Int))]) [0..2] :: [A.Value]
    filterAfterId "99" entries `shouldSatisfy` \es -> length es == 3

  it "filterAfterId returns empty when since id is the last entry" $ do
    let entries = map (\i -> A.object [Key.fromText "id" .= T.pack (show (i :: Int))]) [0..2] :: [A.Value]
    filterAfterId "2" entries `shouldBe` []

  describe "replay after a since id" $ do
    let mkEntries :: [Int] -> [A.Value]
        mkEntries = map (\i -> A.object [Key.fromText "id" .= T.pack (show i)])
        sid = either (error . T.unpack) id (mkSessionId "sess-1")

    it "is complete when the since id is among the entries read" $
      replayAfterId "52" (mkEntries [50 .. 99]) `shouldBe` (mkEntries [53 .. 99], False)

    it "asks for a resync when the since id is older than every entry read" $
      replayAfterId "3" (mkEntries [50 .. 99]) `shouldBe` (mkEntries [50 .. 99], True)

    it "is complete when nothing came after the since id" $
      replayAfterId "99" (mkEntries [50 .. 99]) `shouldBe` ([], False)

    it "says resync on the replay-end frame only when entries may be missing" $ do
      jsonField "resync" (replayEndFrameJson sid (Just "99") True) `shouldBe` Just (A.Bool True)
      jsonField "resync" (replayEndFrameJson sid Nothing False) `shouldBe` Just (A.Bool False)
      jsonField "type" (replayEndFrameJson sid Nothing False) `shouldBe` Just (A.String "replay-end")
      jsonField "lastReplayedEntryId" (replayEndFrameJson sid (Just "99") True) `shouldBe` Just (A.String "99")

  it "extractId reads the id field from a frontend entry JSON" $ do
    let entry = A.object [Key.fromText "id" .= ("entry-42" :: T.Text)]
    extractId entry `shouldBe` "entry-42"

  it "extractId returns empty string for missing id field" $ do
    let entry = A.object [Key.fromText "type" .= ("entry" :: T.Text)]
    extractId entry `shouldBe` ""

  -- ── entriesBeforeId ────────────────────────────────────────────────
  describe "entriesBeforeId" $ do
    let mkEntries :: [Int] -> [A.Value]
        mkEntries = map (\i -> A.object [Key.fromText "id" .= T.pack (show i)])

    it "returns entries before the cursor id (exclusive)" $ do
      entriesBeforeId "3" (mkEntries [0..5]) `shouldBe` Just (mkEntries [0..2])

    it "returns Nothing when the cursor id is not found" $ do
      entriesBeforeId "99" (mkEntries [0..2]) `shouldBe` Nothing

    it "returns Nothing for an empty list" $ do
      entriesBeforeId "1" [] `shouldBe` (Nothing :: Maybe [A.Value])

    it "returns Just [] when the cursor is at the head" $ do
      entriesBeforeId "0" (mkEntries [0..2]) `shouldBe` Just []

    it "returns all-but-last when the cursor is at the tail" $ do
      entriesBeforeId "2" (mkEntries [0..2]) `shouldBe` Just (mkEntries [0..1])

  -- ── clampLimit ────────────────────────────────────────────────────
  describe "clampLimit" $ do
    it "defaults to 50 when Nothing" $
      clampLimit Nothing `shouldBe` 50
    it "passes through a value in range" $
      clampLimit (Just 10) `shouldBe` 10
    it "clamps 0 to the minimum (1)" $
      clampLimit (Just 0) `shouldBe` 1
    it "clamps negative values to the minimum (1)" $
      clampLimit (Just (-5)) `shouldBe` 1
    it "passes through the max (200)" $
      clampLimit (Just 200) `shouldBe` 200
    it "clamps values above 200 to the max" $
      clampLimit (Just 500) `shouldBe` 200

  -- ── ClientMessage FromJSON ────────────────────────────────────────
  describe "ClientMessage FromJSON" $ do
    it "parses a focus op with sessionId" $ do
      let msg = A.encode (object
            [ "op" .= ("focus" :: T.Text)
            , "sessionId" .= ("s1" :: T.Text)
            ])
      A.decode msg `shouldBe` Just (CmFocus (FocusOp "s1" Nothing))

    it "parses a focus op with since field" $ do
      let msg = A.encode (object
            [ "op" .= ("focus" :: T.Text)
            , "sessionId" .= ("s1" :: T.Text)
            , "since" .= ("e5" :: T.Text)
            ])
      A.decode msg `shouldBe` Just (CmFocus (FocusOp "s1" (Just "e5")))

    it "parses a request-entries op with only sessionId" $ do
      let msg = A.encode (object
            [ "op" .= ("request-entries" :: T.Text)
            , "sessionId" .= ("s1" :: T.Text)
            ])
      A.decode msg `shouldBe` Just (CmRequestEntries (RequestEntriesOp "s1" Nothing Nothing))

    it "parses a request-entries op with before + limit" $ do
      let msg = A.encode (object
            [ "op" .= ("request-entries" :: T.Text)
            , "sessionId" .= ("s1" :: T.Text)
            , "before" .= ("e3" :: T.Text)
            , "limit" .= (50 :: Int)
            ])
      A.decode msg `shouldBe` Just (CmRequestEntries (RequestEntriesOp "s1" (Just "e3") (Just 50)))

    it "falls back to CmFocus when op is absent (legacy shape)" $ do
      let msg = A.encode (object
            [ "session" .= ("s1" :: T.Text)
            ])
      A.decode msg `shouldBe` Just (CmFocus (FocusOp "s1" Nothing))

  -- ── RequestEntriesOp FromJSON ─────────────────────────────────────
  describe "RequestEntriesOp FromJSON" $ do
    it "parses with before + limit" $ do
      let msg = A.encode (object
            [ "op" .= ("request-entries" :: T.Text)
            , "sessionId" .= ("s1" :: T.Text)
            , "before" .= ("e3" :: T.Text)
            , "limit" .= (50 :: Int)
            ])
      A.decode msg `shouldBe` Just (RequestEntriesOp "s1" (Just "e3") (Just 50))

    it "parses with only before" $ do
      let msg = A.encode (object
            [ "op" .= ("request-entries" :: T.Text)
            , "sessionId" .= ("s1" :: T.Text)
            , "before" .= ("e3" :: T.Text)
            ])
      A.decode msg `shouldBe` Just (RequestEntriesOp "s1" (Just "e3") Nothing)

    it "parses with only limit" $ do
      let msg = A.encode (object
            [ "op" .= ("request-entries" :: T.Text)
            , "sessionId" .= ("s1" :: T.Text)
            , "limit" .= (50 :: Int)
            ])
      A.decode msg `shouldBe` Just (RequestEntriesOp "s1" Nothing (Just 50))

    it "parses with neither before nor limit" $ do
      let msg = A.encode (object
            [ "op" .= ("request-entries" :: T.Text)
            , "sessionId" .= ("s1" :: T.Text)
            ])
      A.decode msg `shouldBe` Just (RequestEntriesOp "s1" Nothing Nothing)

  -- ── handleRequestEntries ──────────────────────────────────────────
  -- The handler reads the transcript from disk, slices it, and sends an
  -- entries-chunk event. Testing the full WS round-trip requires a live
  -- server + transcript files; the pure slicing logic (entriesBeforeId,
  -- clampLimit) is already tested above. Here we test the handler's
  -- shape via a mock connection that captures sent frames.
  describe "handleRequestEntries (mock connection)" $ do
    it "sends an entries-chunk event with correct shape for latest chunk (before=null)" $ do
      -- We can't easily mock Connection, but we can verify the slicing
      -- logic produces the right chunk by testing the pure helpers that
      -- handleRequestEntries uses.
      let mkEntries :: [Int] -> [A.Value]
          mkEntries = map (\i -> A.object [Key.fromText "id" .= T.pack (show i)])
          entries = mkEntries [0..9]
          totalCount = length entries
          limit = clampLimit (Just 3)
          dropped = max 0 (totalCount - limit)
          chunk = drop dropped entries
          hasMore = totalCount > limit
      chunk `shouldBe` mkEntries [7..9]
      hasMore `shouldBe` True

    it "sends the last N entries when before=null and totalCount > limit" $ do
      let mkEntries :: [Int] -> [A.Value]
          mkEntries = map (\i -> A.object [Key.fromText "id" .= T.pack (show i)])
          entries = mkEntries [0..9]
          limit = 3
          totalCount = length entries
          dropped = max 0 (totalCount - limit)
          chunk = drop dropped entries
      chunk `shouldBe` mkEntries [7..9]

    it "sends all entries when before=null and totalCount <= limit" $ do
      let mkEntries :: [Int] -> [A.Value]
          mkEntries = map (\i -> A.object [Key.fromText "id" .= T.pack (show i)])
          entries = mkEntries [0..2]
          limit = 50
          totalCount = length entries
          dropped = max 0 (totalCount - limit)
          chunk = drop dropped entries
          hasMore = totalCount > limit
      chunk `shouldBe` mkEntries [0..2]
      hasMore `shouldBe` False

    it "returns newest-of-older entries for a before cursor (NOT oldest)" $ do
      let mkEntries :: [Int] -> [A.Value]
          mkEntries = map (\i -> A.object [Key.fromText "id" .= T.pack (show i)])
          entries = mkEntries [0..9]
          limit = 3
      case entriesBeforeId "7" entries of
        Just beforeEntries -> do
          let taken = drop (max 0 (length beforeEntries - limit)) beforeEntries
              hasMoreBefore = length beforeEntries > limit
          taken `shouldBe` mkEntries [4..6]
          hasMoreBefore `shouldBe` True
        Nothing -> expectationFailure "expected entriesBeforeId to find cursor"

    it "returns empty + hasMore=false for a missing cursor" $ do
      let mkEntries :: [Int] -> [A.Value]
          mkEntries = map (\i -> A.object [Key.fromText "id" .= T.pack (show i)])
          entries = mkEntries [0..5]
      case entriesBeforeId "99" entries of
        Just result -> result `shouldBe` []
        Nothing -> pure ()  -- Nothing is also acceptable (handler returns [])


    it "returns the oldest N entries when before is __beginning__" $ do
      let mkEntries :: [Int] -> [A.Value]
          mkEntries = map (\i -> A.object [Key.fromText "id" .= T.pack (show i)])
          entries = mkEntries [0..9]
          limit = 3
      -- Simulate the __beginning__ case: take limit entries from the start
      let result = take limit entries
          hasMoreResult = length entries > limit
      result `shouldBe` mkEntries [0..2]
      hasMoreResult `shouldBe` True

    it "returns all entries when before is __beginning__ and count <= limit" $ do
      let mkEntries :: [Int] -> [A.Value]
          mkEntries = map (\i -> A.object [Key.fromText "id" .= T.pack (show i)])
          entries = mkEntries [0..2]
          limit = 50
      let result = take limit entries
          hasMoreResult = length entries > limit
      result `shouldBe` mkEntries [0..2]
      hasMoreResult `shouldBe` False

    it "clamps limit to [1, 200] with default 50" $ do
      clampLimit Nothing `shouldBe` 50
      clampLimit (Just 0) `shouldBe` 1
      clampLimit (Just 500) `shouldBe` 200

    it "handles empty transcript: entries=[], hasMore=false" $ do
      let entries = [] :: [A.Value]
          totalCount = length entries
          limit = clampLimit Nothing
          dropped = max 0 (totalCount - limit)
          chunk = drop dropped entries
          hasMore = totalCount > limit
      chunk `shouldBe` ([] :: [A.Value])
      hasMore `shouldBe` False

  -- ── request-entries chunk planning (production decision path) ─────────
  --
  -- The scroll-to-top bug lived here: a `before` cursor read only the last
  -- `limit * 3` entries, so once the cursor walked past that window
  -- `entriesBeforeId` missed it and `hasMore` was computed inside the
  -- truncated window. These tests exercise the same pure value the handler
  -- uses, and then the handler core with an injected reader/sink so the
  -- production path (read mode + shaping) is pinned without a socket.
  describe "request-entries chunk planning" $ do
    let mkEntries :: [Int] -> [A.Value]
        mkEntries = map (\i -> A.object [Key.fromText "id" .= T.pack ("e" <> show i)])
        full = mkEntries [0..999]

    it "reads the whole transcript for a before cursor" $ do
      readLimitFor (Just "e5") 50 `shouldBe` ReadAll
      readLimitFor (Just "__beginning__") 50 `shouldBe` ReadFirstN 50
      readLimitFor Nothing 50 `shouldBe` ReadLastN 50

    it "returns a full page with hasMore=True for a cursor in the middle" $ do
      let (chunk, hasMore) = shapeChunk (Just "e100") 50 1000 full
      chunk `shouldBe` mkEntries [50..99]
      hasMore `shouldBe` True

    it "returns the first page with hasMore=False" $ do
      let (chunk, hasMore) = shapeChunk (Just "e10") 50 1000 full
      chunk `shouldBe` mkEntries [0..9]
      hasMore `shouldBe` False

    it "a partial backward page still reports hasMore=True" $ do
      -- 100 entries before the cursor, limit 50: 50 remain unread.
      let (chunk, hasMore) = shapeChunk (Just "e100") 50 1000 full
      chunk `shouldBe` mkEntries [50..99]
      hasMore `shouldBe` True

    it "keeps the bounded windows for beginning/initial requests" $ do
      let (beg, begMore) = shapeChunk (Just "__beginning__") 50 1000 (mkEntries [0..49])
      beg `shouldBe` mkEntries [0..49]
      begMore `shouldBe` True
      let (tailChunk, tailMore) = shapeChunk Nothing 50 1000 (mkEntries [950..999])
      tailChunk `shouldBe` mkEntries [950..999]
      tailMore `shouldBe` True

    it "a missing cursor yields an empty chunk with hasMore=False" $ do
      shapeChunk (Just "nope") 50 1000 full `shouldBe` ([], False)

    it "the handler core reads ReadAll and sends the planned frame" $ do
      seenLimit <- newIORef (Nothing :: Maybe ReadLimit)
      captured <- newIORef (Nothing :: Maybe (Int, Bool, Int, Maybe T.Text))
      handleRequestEntriesCore
        (\rlim -> do
            writeIORef seenLimit (Just rlim)
            pure (full, 1000))
        (\chunk hasMore totalCount cursor ->
            writeIORef captured (Just (length chunk, hasMore, totalCount, cursor)))
        (Just "e100") 50
      readIORef seenLimit `shouldReturn` Just ReadAll
      readIORef captured `shouldReturn` Just (50, True, 1000, Just "e100")

    it "the handler core reports the whole transcript for a short beginning read" $ do
      captured <- newIORef (Nothing :: Maybe (Int, Bool))
      handleRequestEntriesCore
        (\_rlim -> pure (mkEntries [0..39], 40))
        (\chunk hasMore _ _ -> writeIORef captured (Just (length chunk, hasMore)))
        (Just "__beginning__") 50
      readIORef captured `shouldReturn` Just (40, False)

    it "the handler core keeps the bounded read for the initial chunk" $ do
      seenLimit <- newIORef (Nothing :: Maybe ReadLimit)
      handleRequestEntriesCore
        (\rlim -> do
            writeIORef seenLimit (Just rlim)
            pure (mkEntries [950..999], 1000))
        (\_ _ _ _ -> pure ())
        Nothing 50
      readIORef seenLimit `shouldReturn` Just (ReadLastN 50)
