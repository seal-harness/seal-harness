{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Chat.SignalAdapterSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.STM (atomically, newTQueueIO, newTVarIO, tryReadTQueue, writeTQueue)
import Control.Exception (bracket)
import Data.Aeson qualified as A
import Data.Aeson ((.=))
import Data.IORef (newIORef, modifyIORef', readIORef)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Maybe (fromMaybe, isJust)
import Data.Text qualified as T
import Data.Text.Read qualified as TR
import Data.Vector qualified as V
import Network.HTTP.Client (defaultManagerSettings, newManager)
import System.Directory
  ( doesFileExist, findExecutable, getPermissions, setOwnerExecutable
  , setPermissions )
import System.Environment (lookupEnv, setEnv)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Timeout (timeout)
import Test.Hspec (Spec, describe, expectationFailure, it, pendingWith, shouldBe, shouldReturn, shouldSatisfy)

import Seal.Channels.Chat.Class (ChatChannel (..))
import Seal.Channels.Chat.Loop
  ( ChatChannelConfig (..)
  , defaultChatChannelConfig
  , newWatchState
  , newThinkingTabs
  , newBgSessions
  , newPendingAsks
  , handleServerEvent
  )
import Seal.Channels.Chat.RateLimit (defaultStreamProgressConfig)
import Seal.Channels.Chat.Signal
  ( SignalChatTransport (..)
  , withSignalChatChannel
  , mkMockSignalChatTransport
  , mkMockSignalChatTransportWith
  , mkRealSignalChatTransport
  , chunkMessage
  , parseSignalEnvelope
  , maxParsedAttachments
  , SignalAttachmentTarget (..)
  , extractAttachmentData
  )
import Seal.Channels.Chat.Types
  ( InboundMessage (..)
  , defaultGatewayConfig, convKeyFromSource, newStreamingState
  , ChatMessageId (..), ReceivedMessage (..), ReceivedAttachment (..) )
import Seal.Channels.Chat.WsClient (WsClient (..))
import Seal.Gateway.Types.AllowList (AllowList (..))
import Seal.Gateway.Types.ChannelKind (ChannelKind (..))
import Seal.Gateway.Types.Core (mkSessionId, SessionId)
import Seal.Gateway.Types.MessageSource
  ( mkConversationId, mkMessageSource, mkUserId, MessageSource, UserId )
import Seal.Gateway.Types.Stream (ServerEvent (..))

mkMessageSourceFor :: T.Text -> MessageSource
mkMessageSourceFor cid =
  case mkConversationId cid of
    Left _   -> error "bad cid"
    Right c  -> case mkMessageSource c Signal Nothing mempty of
      Right ms -> ms
      Left _   -> error "MessageSource construction failed"

mkSid :: T.Text -> SessionId
mkSid t = case mkSessionId t of Right s -> s; Left _ -> error "bad sid"

dummyMsg :: ReceivedMessage
dummyMsg = ReceivedMessage
  { rmConversationId = case mkConversationId "sig:+15551234567" of Right c -> c; Left _ -> error "bad cid"
  , rmSender = Just "+15551234567"
  , rmReplyTo = "+15551234567"
  , rmBody = "init"
  , rmCallbackData = Nothing
  , rmCallbackId = Nothing
  , rmCallbackMessageId = Nothing
  , rmAttachments = []
  }

waitForSeed :: IO ()
waitForSeed = threadDelay 50000

testBackoff :: Int
testBackoff = 1000

mkMsg :: Maybe T.Text -> T.Text -> T.Text -> ReceivedMessage
mkMsg sender peer body = ReceivedMessage
  { rmConversationId = case mkConversationId peer of Right c -> c; Left _ -> error "bad cid"
  , rmSender = sender
  , rmReplyTo = peer
  , rmBody = body
  , rmCallbackData = Nothing
  , rmCallbackId = Nothing
  , rmCallbackMessageId = Nothing
  , rmAttachments = []
  }

seedQueue :: [ReceivedMessage] -> IO (IO (Either T.Text ReceivedMessage))
seedQueue msgs = do
  q <- newTQueueIO
  mapM_ (atomically . writeTQueue q) msgs
  pure $ do
    m <- atomically (tryReadTQueue q)
    pure (maybe (Left "inbox empty") Right m)

attachmentFor :: T.Text -> ReceivedAttachment
attachmentFor aid = ReceivedAttachment
  { raId = aid, raFileName = Just "x.png", raContentType = Just "image/png"
  , raSize = Nothing, raCaption = Nothing }

uidOf :: T.Text -> UserId
uidOf t = case mkUserId t of Right u -> u; Left _ -> error "bad uid"

withTimeout :: Int -> IO (Maybe a) -> IO (Maybe a)
withTimeout us act = fromMaybe Nothing <$> timeout us act

spec :: Spec
spec = do
  describe "chunkMessage" $ do
    it "returns the message as-is when under the limit" $
      chunkMessage 100 "hello" `shouldBe` ["hello"]

    it "splits a long message at the limit" $
      chunkMessage 5 "abcdefghij" `shouldBe` ["abcde", "fghij"]

    it "handles empty string" $
      chunkMessage 5 "" `shouldBe` [""]

    it "handles exactly the limit" $
      chunkMessage 5 "abcde" `shouldBe` ["abcde"]

  describe "ChatChannel SignalChatChannel" $ do
    it "has label 'signal'" $ do
      (transport, _, _) <- mkMockSignalChatTransport [dummyMsg]
      withSignalChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        ccLabel ch `shouldBe` "signal"

    it "sends messages via the transport" $ do
      (transport, getCaptured, _) <- mkMockSignalChatTransport [dummyMsg]
      withSignalChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        waitForSeed
        ccSend ch "hello world"
        captured <- getCaptured
        captured `shouldBe` ["hello world"]

    it "sends with id and returns a ChatMessageId" $ do
      (transport, _, _) <- mkMockSignalChatTransport [dummyMsg]
      withSignalChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        waitForSeed
        mId <- ccSendWithId ch "test"
        case mId of
          Just (ChatMessageId _) -> pure ()
          Nothing -> fail "expected a message id"

    it "edits messages via the transport" $ do
      (transport, _, _) <- mkMockSignalChatTransport [dummyMsg]
      withSignalChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        waitForSeed
        ok <- ccEditMessage ch (ChatMessageId "123") "new content"
        ok `shouldBe` True

    it "chunks long sends" $ do
      (transport, getCaptured, _) <- mkMockSignalChatTransport [dummyMsg]
      withSignalChatChannel AllowAll 5 testBackoff transport $ \ch -> do
        waitForSeed
        ccSend ch "abcdefghij"
        captured <- getCaptured
        captured `shouldBe` ["abcde", "fghij"]

  describe "chunkMessage word awareness" $ do
    it "keeps a numbered option line whole instead of cutting mid-word" $ do
      let q = "Which branch?\n\n1) main \8212 the default branch\n2) develop \8212 integration\n\nReply with a number or type your own answer."
          chunks = chunkMessage 60 q
      T.concat chunks `shouldBe` q
      chunks `shouldSatisfy` all (\c -> T.length c <= 60)

    it "hard-splits only a token longer than the limit" $ do
      chunkMessage 10 "abcdefghijklmno" `shouldBe` ["abcdefghij", "klmno"]

  describe "edit timestamp parsing" $ do
    it "returns False for a non-numeric timestamp instead of throwing" $ do
      let transport = SignalChatTransport
            { sctReceive = pure (Left "inbox empty")
            , sctSend = \_c _b -> pure ()
            , sctSendWithId = \_c _b -> pure (Just "1")
            , sctEditMessage = \_c ts _content ->
                case TR.decimal ts of
                  Right (n, rest) | T.null rest, n >= (0 :: Int) -> pure True
                  _ -> pure False
            , sctGetAttachment = \_aid _t -> pure (Left "not used")
            , sctClose = pure ()
            }
      withSignalChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        waitForSeed
        ok <- ccEditMessage ch (ChatMessageId "not-a-number") "x"
        ok `shouldBe` False

  describe "reader loop retry" $ do
    it "retries after a transient error and delivers subsequent messages" $ do
      -- The reader loop must NOT die on a transient error (Left from
      -- sctReceive).  It should log, back off, and retry — eventually
      -- delivering messages that arrive after the error.
      callCount <- newIORef (0 :: Int)
      let transport = SignalChatTransport
            { sctReceive = do
                n <- readIORef callCount
                modifyIORef' callCount (+1)
                case n of
                  0 -> pure (Left "transient network error")
                  1 -> pure (Right dummyMsg)
                  _ -> pure (Left "inbox empty")
            , sctSend = \_c _b -> pure ()
            , sctSendWithId = \_c _b -> pure (Just "1")
            , sctEditMessage = \_c _ts _content -> pure True
            , sctGetAttachment = \_aid _t -> pure (Left "not used")
            , sctClose = pure ()
            }
      withSignalChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        mMsg <- ccReceive ch
        mMsg `shouldSatisfy` isJust
        case mMsg of
          Just (InboundMessage _ body _ _ _) -> body `shouldBe` "init"
          Nothing -> fail "expected a message after retry"

    it "does not die on repeated transient errors" $ do
      callCount <- newIORef (0 :: Int)
      let transport = SignalChatTransport
            { sctReceive = do
                n <- readIORef callCount
                modifyIORef' callCount (+1)
                if n < 3
                  then pure (Left "transient error")
                  else if n == 3 then pure (Right dummyMsg) else pure (Left "inbox empty")
            , sctSend = \_c _b -> pure ()
            , sctSendWithId = \_c _b -> pure (Just "1")
            , sctEditMessage = \_c _ts _content -> pure True
            , sctGetAttachment = \_aid _t -> pure (Left "not used")
            , sctClose = pure ()
            }
      withSignalChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        mMsg <- ccReceive ch
        mMsg `shouldSatisfy` isJust
        case mMsg of
          Just (InboundMessage _ body _ _ _) -> body `shouldBe` "init"
          Nothing -> fail "expected a message after repeated retries"

  describe "single-edited-bubble progress (Signal)" $ do
    it "sends a pure-text turn once, with no edits" $ do
      (transport, getCaptured, getEdits) <- mkMockSignalChatTransport [dummyMsg]
      withSignalChatChannel AllowAll 4000 testBackoff transport $ \ch -> do
        waitForSeed
        let key = convKeyFromSource (mkMessageSourceFor "sig:+15551234567")
            stubWs = WsClient
              { wcFocus = \_ -> pure ()
              , wcFocusSince = \_ _ -> pure ()
              , wcClose = pure ()
              }
        ss <- newStreamingState
        conns <- newTVarIO (Map.singleton key (mkSid "stream", stubWs, ss))
        mgr <- newManager defaultManagerSettings
        let cfg = (defaultChatChannelConfig mgr defaultGatewayConfig)
                      { cccStreamCfg = defaultStreamProgressConfig }
            sid = mkSid "stream"
            frameLen i = 79 + 5 * (i - 1)
            frame i = streamingJsonFor (T.replicate (frameLen i) "x")
        pendingAsks <- newPendingAsks
        tabTracker <- newTVarIO Map.empty
        watchState <- newWatchState
        thinkingTabs <- newThinkingTabs
        bg <- newBgSessions
        let fire = handleServerEvent cfg ch key conns pendingAsks bg
                     tabTracker watchState thinkingTabs sid
        fire (SeActivity sid (A.object
          ["kind" .= ("harness-status" :: T.Text), "status" .= ("thinking" :: T.Text)]))
        mapM_ (fire . SeEntryUpdate sid . frame) [1 .. 40]
        fire (SeEntry sid (A.object
          [ "id" .= ("e1" :: T.Text)
          , "direction" .= ("response" :: T.Text)
          , "payload" .= A.object
              [ "content" .= A.Array
                  (V.fromList [A.object ["text" .= T.replicate 274 "x", "type" .= ("text" :: T.Text)]])
              ]
          ]))
        fire (SeActivity sid (A.object
          ["kind" .= ("harness-status" :: T.Text), "status" .= ("idle" :: T.Text)]))
        edits <- getEdits
        sends <- getCaptured
        length edits `shouldBe` 0
        length sends `shouldBe` 1
        case reverse sends of
          (final : _) -> final `shouldBe` T.replicate 274 "x"
          [] -> expectationFailure "expected the answer to be delivered"

  describe "inbound allow-list enforcement" $ do
    let onlyAlice = AllowOnly (Set.fromList [uidOf "+15550000001"])

    it "rejects a message from a non-allow-listed sender" $ do
      (transport, _, _) <- mkMockSignalChatTransport
        [mkMsg (Just "+15559999999") "+15559999999" "let me in"]
      withSignalChatChannel onlyAlice 1000 testBackoff transport $ \ch -> do
        mBounded <- withTimeout 300000 (ccReceive ch)
        mBounded `shouldBe` Nothing

    it "still accepts a message from an allow-listed sender" $ do
      (transport, _, _) <- mkMockSignalChatTransport
        [mkMsg (Just "+15550000001") "+15550000001" "hello"]
      withSignalChatChannel onlyAlice 1000 testBackoff transport $ \ch -> do
        mMsg <- withTimeout 500000 (ccReceive ch)
        case mMsg of
          Just (InboundMessage _ body _ _ _) -> body `shouldBe` "hello"
          Nothing -> fail "an allow-listed sender's message must be delivered"

    it "does not let a non-allow-listed sender retarget replies" $ do
      targets <- newIORef ([] :: [T.Text])
      q <- newTQueueIO
      mapM_ (atomically . writeTQueue q)
        [ mkMsg (Just "+15550000001") "+15550000001" "hi"
        , mkMsg (Just "+15559999999") "+15559999999" "spoof"
        ]
      let transport = SignalChatTransport
            { sctReceive = do
                m <- atomically (tryReadTQueue q)
                pure $ maybe (Left "inbox empty") Right m
            , sctSend = \recipient _ -> modifyIORef' targets (recipient :)
            , sctSendWithId = \recipient _ -> do
                modifyIORef' targets (recipient :)
                pure (Just "1")
            , sctEditMessage = \_ _ _ -> pure True
            , sctGetAttachment = \_aid _t -> pure (Left "not used")
            , sctClose = pure ()
            }
      withSignalChatChannel onlyAlice 1000 testBackoff transport $ \ch -> do
        mFirst <- withTimeout 500000 (ccReceive ch)
        mFirst `shouldSatisfy` isJust
        threadDelay 100000
        ccSend ch "reply"
        sent <- readIORef targets
        sent `shouldBe` ["+15550000001"]

    it "rejects when the transport reports no sender id" $ do
      (transport, _, _) <- mkMockSignalChatTransport
        [mkMsg Nothing "+15550000001" "who am i"]
      withSignalChatChannel onlyAlice 1000 testBackoff transport $ \ch -> do
        mBounded <- withTimeout 300000 (ccReceive ch)
        mBounded `shouldBe` Nothing

    it "accepts any sender when allow_from is absent (AllowAll)" $ do
      (transport, _, _) <- mkMockSignalChatTransport
        [mkMsg (Just "+15559999999") "+15559999999" "hi"]
      withSignalChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        mMsg <- withTimeout 500000 (ccReceive ch)
        case mMsg of
          Just (InboundMessage _ body _ _ _) -> body `shouldBe` "hi"
          Nothing -> fail "AllowAll must admit every sender"

  spec_chunkOrdering

streamingJsonFor :: T.Text -> A.Value
streamingJsonFor t = A.object
  [ "id" .= ("streaming" :: T.Text)
  , "direction" .= ("response" :: T.Text)
  , "payload" .= A.object
      [ "content" .= A.Array
          (V.fromList [A.object ["text" .= t, "type" .= ("text" :: T.Text)]])
      ]
  ]

signalCliShim :: FilePath -> String
signalCliShim logPath = unlines
  [ "#!/bin/sh"
  , "case \"$1\" in"
  , "  --version) echo 'signal-cli 0.14.7'; exit 0 ;;"
  , "esac"
  , "lock='" <> logPath <> ".lock'"
  , "log='" <> logPath <> "'"
  , ""
  , "handle_send() {"
  , "  if mkdir \"$lock\" 2>/dev/null; then"
  , "    echo START >> \"$log\""
  , "  else"
  , "    echo OVERLAP >> \"$log\""
  , "  fi"
  , "  # Widen the window so a client that does not await reliably overlaps."
  , "  sleep 0.05"
  , "  echo END >> \"$log\""
  , "  rmdir \"$lock\" 2>/dev/null"
  , "  id=$(printf '%s' \"$1\" | sed -n 's/.*\"id\":[ ]*\\([0-9][0-9]*\\).*/\\1/p')"
  , "  printf '{\"jsonrpc\":\"2.0\",\"result\":{\"timestamp\":%s},\"id\":%s}\\n' \\"
  , "         \"$((1000 + ${id:-0}))\" \"${id:-0}\""
  , "}"
  , ""
  , "# Emit one inbound message so the channel records a reply target;"
  , "# 'sctSend' is addressed to the last sender and is a no-op without one."
  , "# Run it in a subshell: a pipe's stdout is block-buffered, so a bare"
  , "# printf in the main shell would not reach the client until this"
  , "# process exits. A subshell flushes on exit."
  , "( printf '{\"jsonrpc\":\"2.0\",\"method\":\"receive\",\"params\":{\"envelope\":{\"source\":\"+15551234567\",\"dataMessage\":{\"message\":\"init\"}}}}\\n' )"
  , ""
  , "# Dispatch each send on its own thread, exactly like signal-cli."
  , "while IFS= read -r line; do"
  , "  case \"$line\" in"
  , "    *'\"method\"'*'\"send\"'*) handle_send \"$line\" & ;;"
  , "  esac"
  , "done"
  , "wait"
  ]

waitForSends :: FilePath -> Int -> Int -> IO [String]
waitForSends logPath n attemptsLeft = do
  present <- doesFileExist logPath
  entries <- if present
    then filter (not . null) . lines <$> readFile logPath
    else pure []
  if length (filter (== "END") entries) >= n || attemptsLeft <= 0
    then pure entries
    else threadDelay 5000 >> waitForSends logPath n (attemptsLeft - 1)

withSignalCliShim :: (FilePath -> IO a) -> IO a
withSignalCliShim action = withSystemTempDirectory "seal-sig-shim" $ \dir -> do
  let shimPath = dir </> "signal-cli"
      logPath  = dir </> "calls.log"
  writeFile shimPath (signalCliShim logPath)
  perms <- getPermissions shimPath
  setPermissions shimPath (setOwnerExecutable True perms)
  origPath <- lookupEnv "PATH"
  bracket
    (setEnv "PATH" (maybe dir (\p -> dir <> ":" <> p) origPath) >> pure origPath)
    (setEnv "PATH" . fromMaybe "/usr/bin:/bin")
    (\_ -> action logPath)

spec_chunkOrdering :: Spec
spec_chunkOrdering = describe "chunked send ordering (real transport)" $ do
  it "sends chunks strictly sequentially, never overlapping" $ do
    mSh <- findExecutable "sh"
    case mSh of
      Nothing -> pendingWith "sh not on PATH"
      Just _ -> withSignalCliShim $ \logPath -> do
        eTransport <- mkRealSignalChatTransport "+15551234567"
        case eTransport of
          Left e -> expectationFailure ("transport failed: " <> T.unpack e)
          Right transport ->
            withSignalChatChannel AllowAll 5 testBackoff transport $ \ch -> do
              waitForSeed
              ccSend ch "abcdefghijklmno"
              entries <- waitForSends logPath 3 (200 :: Int)
              length (filter (`elem` ["START", "OVERLAP"]) entries) `shouldBe` 3
              filter (== "OVERLAP") entries `shouldBe` []

  describe "getAttachment error reporting" $ do
    it "surfaces signal-cli's error message" $ do
      recvOnce <- seedQueue [mkMsg (Just "+15550000001") "+15550000001" "photo"]
      let transport = SignalChatTransport
            { sctReceive = recvOnce
            , sctSend = \_ _ -> pure ()
            , sctSendWithId = \_ _ -> pure (Just "1")
            , sctEditMessage = \_ _ _ -> pure True
            , sctGetAttachment = \_ _ -> pure (Left "getAttachment failed: Could not find attachment with ID: abc")
            , sctClose = pure ()
            }
      withSignalChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        r <- ccFetchAttachment ch "+15550000001" (attachmentFor "abc")
        r `shouldBe` Left "getAttachment failed: Could not find attachment with ID: abc"

    it "decodes a JSON-RPC error reply into its message, not 'no result object'" $ do
      let reply = A.object [ "jsonrpc" A..= ("2.0" :: T.Text)
                           , "error" A..= A.object
                               [ "code" A..= (-32602 :: Int)
                               , "message" A..= ("Method requires valid account parameter" :: T.Text) ]
                           , "id" A..= (1 :: Int) ]
      extractAttachmentData reply
        `shouldBe` Left "getAttachment failed: Method requires valid account parameter"

    it "decodes result.data on success" $ do
      let reply = A.object [ "jsonrpc" A..= ("2.0" :: T.Text)
                           , "result" A..= A.object [ "data" A..= ("aGk=" :: T.Text) ]
                           , "id" A..= (1 :: Int) ]
      extractAttachmentData reply `shouldBe` Right "aGk="

  describe "attachment transport wiring" $ do
    it "fetches through the transport, not the class default" $ do
      fetched <- newIORef ([] :: [(T.Text, SignalAttachmentTarget)])
      recvOnce <- seedQueue [mkMsg (Just "+15550000001") "+15550000001" "photo"]
      let transportOf f = SignalChatTransport
            { sctReceive = recvOnce
            , sctSend = \_ _ -> pure ()
            , sctSendWithId = \_ _ -> pure (Just "1")
            , sctEditMessage = \_ _ _ -> pure True
            , sctGetAttachment = f
            , sctClose = pure ()
            }
      withSignalChatChannel AllowAll 1000 testBackoff
        (transportOf (\aid t -> modifyIORef' fetched ((aid, t) :) >> pure (Right "BYTES")))
        $ \ch -> do
          r <- ccFetchAttachment ch "+15550000001" (attachmentFor "att-1")
          r `shouldBe` Right "BYTES"
          readIORef fetched `shouldReturn` [("att-1", AttToRecipient "+15550000001")]

    it "maps a group reply target to the groupId parameter" $ do
      fetched <- newIORef ([] :: [(T.Text, SignalAttachmentTarget)])
      recvOnce <- seedQueue [mkMsg (Just "+15550000001") "+15550000001" "photo"]
      let transport = SignalChatTransport
            { sctReceive = recvOnce
            , sctSend = \_ _ -> pure ()
            , sctSendWithId = \_ _ -> pure (Just "1")
            , sctEditMessage = \_ _ _ -> pure True
            , sctGetAttachment = \aid t -> modifyIORef' fetched ((aid, t) :) >> pure (Right "B")
            , sctClose = pure ()
            }
      withSignalChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        _ <- ccFetchAttachment ch "group:abc123" (attachmentFor "att-1")
        readIORef fetched `shouldReturn` [("att-1", AttToGroup "abc123")]

    it "sends channel-authored lines to the explicit target, not the last sender" $ do
      -- 'ccSendTo' must not read 'sccLastSender': that is how a refusal for
      -- one conversation could be delivered to another.
      targets <- newIORef ([] :: [T.Text])
      recvOnce <- seedQueue [mkMsg (Just "+15550000009") "+15550000009" "seed"]
      let transport = SignalChatTransport
            { sctReceive = recvOnce
            , sctSend = \r _ -> modifyIORef' targets (r :)
            , sctSendWithId = \_ _ -> pure (Just "1")
            , sctEditMessage = \_ _ _ -> pure True
            , sctGetAttachment = \_ _ -> pure (Left "unused")
            , sctClose = pure ()
            }
      withSignalChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        _ <- ccReceive ch
        waitForSeed
        ccSendTo ch "+15550000001" "a refusal"
        readIORef targets `shouldReturn` ["+15550000001"]

  describe "inbound attachments" $ do
    it "delivers a photo with no caption instead of swallowing it" $ do
      let env = A.object
            [ "envelope" A..= A.object
                [ "source" A..= ("+15550000001" :: T.Text)
                , "sourceUuid" A..= ("uuid-a" :: T.Text)
                , "dataMessage" A..= A.object
                    [ "message" A..= A.Null
                    , "attachments" A..= [ A.object
                        [ "id" A..= ("att-1" :: T.Text)
                        , "filename" A..= ("photo.png" :: T.Text)
                        , "contentType" A..= ("image/png" :: T.Text)
                        , "size" A..= (1234 :: Int)
                        ] ]
                    ]
                ]
            ]
      case parseSignalEnvelope env of
        Left e -> expectationFailure ("parse failed: " <> T.unpack e)
        Right rm -> do
          rmBody rm `shouldBe` ""
          map raId (rmAttachments rm) `shouldBe` ["att-1"]
          case rmAttachments rm of
            (a : _) -> do
              raFileName a `shouldBe` Just "photo.png"
              raSize a `shouldBe` Just 1234
            [] -> expectationFailure "expected one attachment"

    it "still drops a message with neither text nor attachments" $ do
      let env = A.object
            [ "envelope" A..= A.object
                [ "source" A..= ("+15550000001" :: T.Text)
                , "dataMessage" A..= A.object
                    [ "message" A..= A.Null ]
                ]
            ]
      case parseSignalEnvelope env of
        Left e -> expectationFailure ("parse failed: " <> T.unpack e)
        Right rm -> do
          rmBody rm `shouldBe` ""
          rmAttachments rm `shouldBe` []

    it "uses the message body as the text when the photo has a caption" $ do
      let env = A.object
            [ "envelope" A..= A.object
                [ "source" A..= ("+15550000001" :: T.Text)
                , "dataMessage" A..= A.object
                    [ "message" A..= ("look at this" :: T.Text)
                    , "attachments" A..= [ A.object
                        [ "id" A..= ("att-1" :: T.Text)
                        , "caption" A..= ("on the photo" :: T.Text) ] ]
                    ]
                ]
            ]
      case parseSignalEnvelope env of
        Left e -> expectationFailure ("parse failed: " <> T.unpack e)
        Right rm -> rmBody rm `shouldBe` "look at this"

    it "falls back to an attachment's own caption when the body is absent" $ do
      let env = A.object
            [ "envelope" A..= A.object
                [ "source" A..= ("+15550000001" :: T.Text)
                , "dataMessage" A..= A.object
                    [ "attachments" A..= [ A.object
                        [ "id" A..= ("att-1" :: T.Text)
                        , "caption" A..= ("a sunset" :: T.Text) ] ]
                    ]
                ]
            ]
      case parseSignalEnvelope env of
        Left e -> expectationFailure ("parse failed: " <> T.unpack e)
        Right rm -> rmBody rm `shouldBe` "a sunset"

    it "drops an attachment with no id and keeps the rest" $ do
      let env = A.object
            [ "envelope" A..= A.object
                [ "source" A..= ("+15550000001" :: T.Text)
                , "dataMessage" A..= A.object
                    [ "attachments" A..= [ A.object [ "filename" A..= ("no-id" :: T.Text) ]
                                         , A.object [ "id" A..= ("att-2" :: T.Text) ] ]
                    ]
                ]
            ]
      case parseSignalEnvelope env of
        Left e -> expectationFailure ("parse failed: " <> T.unpack e)
        Right rm -> map raId (rmAttachments rm) `shouldBe` ["att-2"]

    it "caps how many attachments one envelope can materialise" $ do
      -- A single frame must not be able to produce unbounded records.
      let many = replicate (maxParsedAttachments + 20)
                   (A.object [ "id" A..= ("att" :: T.Text) ])
          env = A.object
            [ "envelope" A..= A.object
                [ "source" A..= ("+15550000001" :: T.Text)
                , "dataMessage" A..= A.object [ "attachments" A..= many ]
                ]
            ]
      case parseSignalEnvelope env of
        Left e -> expectationFailure ("parse failed: " <> T.unpack e)
        Right rm -> length (rmAttachments rm) `shouldBe` maxParsedAttachments

    it "carries the per-message reply target onto the InboundMessage" $ do
      (transport, _, _) <- mkMockSignalChatTransport
        [mkMsg (Just "+15550000001") "+15550000001" "hello"]
      withSignalChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        mMsg <- withTimeout 500000 (ccReceive ch)
        case mMsg of
          Just im -> imReplyTo im `shouldBe` "+15550000001"
          Nothing -> expectationFailure "expected the message"

    it "does not fetch an attachment from a non-allow-listed sender" $ do
      let att = ReceivedAttachment
            { raId = "att-1", raFileName = Just "x.png", raContentType = Nothing
            , raSize = Nothing, raCaption = Nothing }
          msg = (mkMsg (Just "+15559999999") "+15559999999" "") { rmAttachments = [att] }
      (transport, _, _, getFetches) <- mkMockSignalChatTransportWith [msg] $ \_ _ ->
        pure (Right "BYTES")
      withSignalChatChannel (AllowOnly (Set.fromList [uidOf "+15550000001"]))
                            1000 testBackoff transport $ \ch -> do
        mBounded <- withTimeout 300000 (ccReceive ch)
        mBounded `shouldBe` Nothing
        fetches <- getFetches
        fetches `shouldBe` []
