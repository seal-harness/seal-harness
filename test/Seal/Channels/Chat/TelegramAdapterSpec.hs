{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
-- | Tests for 'Seal.Channels.Chat.Telegram' — the Telegram chat-channel adapter.
module Seal.Channels.Chat.TelegramAdapterSpec (spec) where

import Control.Concurrent (threadDelay)
import Data.IORef (newIORef, atomicModifyIORef', modifyIORef', readIORef)
import Data.Maybe (fromMaybe, isJust)
import Data.Set qualified as Set
import Data.Text (Text)
import System.Timeout (timeout)
import Test.Hspec (Spec, describe, it, shouldBe, shouldReturn, shouldSatisfy)

import Seal.Channels.Chat.Class (ChatChannel (..), ProgressStyle (..))
import Seal.Channels.Chat.Telegram
  ( TelegramChatTransport (..)
  , withTelegramChatChannel
  , mkMockTelegramChatTransport
  , chunkMessage
  )
import Seal.Channels.Chat.Types
  (InboundMessage (..), ChatMessageId (..), ReceivedMessage (..), ReceivedAttachment (..))
import Seal.Gateway.Types.MessageSource (mkConversationId, mkUserId, UserId)
import Seal.Gateway.Types.AllowList (AllowList (..))

-- | A transport with every field stubbed, so a test overrides only the one or
-- two it cares about. Also the single place this module writes the record's
-- full field list: adding a field means editing this construction instead of
-- every inline one.
dummyTransport :: TelegramChatTransport
dummyTransport = TelegramChatTransport
  { tctReceive = pure (Left "inbox empty")
  , tctSend = \_ _ -> pure ()
  , tctSendWithId = \_ _ -> pure (Just "1")
  , tctSendWithIdSilently = \_ _ -> pure (Just "1")
  , tctSendWithKeyboard = \_ _ _ -> pure (Just "1")
  , tctAnswerCallback = \_ -> pure ()
  , tctEditReplyMarkup = \_ _ -> pure ()
  , tctEditMessage = \_ _ _ -> pure True
  , tctGetAttachment = \_ -> pure (Left "no attachment transport in this mock")
  , tctClose = pure ()
  }

-- | A metadata-only attachment with the given id: the shape the parser
-- produces for a Telegram photo (no name, no declared type).
attachmentFor :: Text -> ReceivedAttachment
attachmentFor fid = ReceivedAttachment
  { raId = fid
  , raFileName = Just "photo.png"
  , raContentType = Nothing
  , raSize = Nothing
  , raCaption = Nothing
  }

-- | A dummy received message for seeding the last-chat id in tests.
dummyMsg :: ReceivedMessage
dummyMsg = ReceivedMessage
  { rmConversationId = case mkConversationId "tg:test" of Right c -> c; Left _ -> error "bad cid"
  , rmSender = Just "123"
  , rmReplyTo = "test-chat"
  , rmBody = "init"
  , rmCallbackData = Nothing
  , rmCallbackId = Nothing
  , rmCallbackMessageId = Nothing
  , rmAttachments = []
  }

-- | A received message from a chosen sender, replying to a chosen chat.
-- The sender is @from.id@ and the reply target is @chat.id@ — they differ in
-- a group chat, which is what makes an unauthorised retarget observable.
mkMsg :: Maybe Text -> Text -> Text -> ReceivedMessage
mkMsg sender chat body = ReceivedMessage
  { rmConversationId = case mkConversationId ("tg:" <> chat) of Right c -> c; Left _ -> error "bad cid"
  , rmSender = sender
  , rmReplyTo = chat
  , rmBody = body
  , rmCallbackData = Nothing
  , rmCallbackId = Nothing
  , rmCallbackMessageId = Nothing
  , rmAttachments = []
  }

-- | A button tap (@callback_query@) from a chosen sender. A tap can resolve
-- a pending confirmation gate, so it is the most consequential inbound path.
mkCallback :: Text -> Text -> ReceivedMessage
mkCallback sender chat = (mkMsg (Just sender) chat "deadbeef:0")
  { rmCallbackData = Just "deadbeef:0"
  , rmCallbackId = Just "cb1"
  , rmCallbackMessageId = Just "77"
  }

uidOf :: Text -> UserId
uidOf t = case mkUserId t of Right u -> u; Left _ -> error "bad uid"

-- | Run an action with a bound, defaulting to 'Nothing' on timeout.
-- 'ccReceive' blocks (polling while the reader is alive), so an assertion
-- that nothing is delivered needs a ceiling rather than a direct call.
withTimeout :: Int -> IO (Maybe a) -> IO (Maybe a)
withTimeout us act = fromMaybe Nothing <$> timeout us act

-- | Wait briefly for the reader thread to process the seed message.
waitForSeed :: IO ()
waitForSeed = threadDelay 50000  -- 50ms

-- | Test backoff: 1ms — keeps the retry test sub-second.
testBackoff :: Int
testBackoff = 1000

spec :: Spec
spec = do
  describe "chunkMessage" $ do
    it "returns the message as-is when under the limit" $
      chunkMessage 100 "hello" `shouldBe` ["hello"]

    it "splits a long message at the limit" $
      chunkMessage 5 "abcdefghij" `shouldBe` ["abcde", "fghij"]

    it "handles empty string" $
      chunkMessage 5 "" `shouldBe` [""]

  describe "ChatChannel TelegramChatChannel" $ do
    it "has label 'telegram'" $ do
      (transport, _, _) <- mkMockTelegramChatTransport [dummyMsg]
      withTelegramChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        ccLabel ch `shouldBe` "telegram"

    it "opts into the single-edited-bubble style" $ do
      -- One message per turn, edited in place. On Telegram an edit does not
      -- notify, so this is what turns a 5-tool turn from ~6 pushes into one.
      (transport, _, _) <- mkMockTelegramChatTransport [dummyMsg]
      withTelegramChatChannel AllowAll 1000 testBackoff transport $ \ch ->
        ccProgressStyle ch `shouldBe` PsSingleBubble

    it "reports the configured chunk limit" $ do
      -- Without this the single-bubble path cannot tell when its body has
      -- outgrown one message, and keeps editing until the platform rejects it.
      (transport, _, _) <- mkMockTelegramChatTransport [dummyMsg]
      withTelegramChatChannel AllowAll 1234 testBackoff transport $ \ch ->
        ccChunkLimit ch `shouldBe` Just 1234

    it "sends a progress bubble silently, returning an editable id" $ do
      -- A progress bubble must not ping the human: that is what makes a tool
      -- turn notify exactly once (the answer).
      (transport, getCaptured, _) <- mkMockTelegramChatTransport [dummyMsg]
      withTelegramChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        waitForSeed
        -- Seed the last chat id via a normal send first.
        _ <- ccSendWithId ch "seed"
        sent <- getCaptured
        sent `shouldSatisfy` const True
        mId <- ccSendWithIdSilently ch "progress"
        case mId of
          Just (ChatMessageId _) -> pure ()
          Nothing -> fail "expected the silent send to return an id"

    it "sends messages via the transport" $ do
      (transport, getCaptured, _) <- mkMockTelegramChatTransport [dummyMsg]
      withTelegramChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        waitForSeed
        ccSend ch "hello world"
        captured <- getCaptured
        captured `shouldBe` ["hello world"]

    it "sends with id and returns a ChatMessageId" $ do
      (transport, _, _) <- mkMockTelegramChatTransport [dummyMsg]
      withTelegramChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        waitForSeed
        mId <- ccSendWithId ch "test"
        case mId of
          Just (ChatMessageId _) -> pure ()
          Nothing -> fail "expected a message id"

    it "edits messages via the transport" $ do
      (transport, _, _) <- mkMockTelegramChatTransport [dummyMsg]
      withTelegramChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        waitForSeed
        ok <- ccEditMessage ch (ChatMessageId "123") "new content"
        ok `shouldBe` True

    it "chunks long sends" $ do
      (transport, getCaptured, _) <- mkMockTelegramChatTransport [dummyMsg]
      withTelegramChatChannel AllowAll 5 testBackoff transport $ \ch -> do
        waitForSeed
        ccSend ch "abcdefghij"
        captured <- getCaptured
        captured `shouldBe` ["abcde", "fghij"]

  describe "reader loop retry" $ do
    it "retries after a transient error and delivers subsequent messages" $ do
      -- The reader loop must NOT die on a transient error (Left from
      -- tctReceive).  It should log, back off, and retry — eventually
      -- delivering messages that arrive after the error.
      callCount <- newIORef (0 :: Int)
      let transport = dummyTransport
            { tctReceive = do
                n <- readIORef callCount
                modifyIORef' callCount (+1)
                case n of
                  0 -> pure (Left "transient network error")
                  1 -> pure (Right dummyMsg)
                  _ -> pure (Left "inbox empty")
            }
      withTelegramChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        -- ccReceive blocks until a message arrives or the reader dies.
        -- With the fix, the reader retries after the transient error
        -- and pushes dummyMsg to the inbox.  Without the fix, the reader
        -- would set alive=False and ccReceive would return Nothing.
        mMsg <- ccReceive ch
        mMsg `shouldSatisfy` isJust
        case mMsg of
          Just (InboundMessage _ body _ _ _) -> body `shouldBe` "init"
          Nothing -> fail "expected a message after retry"

    it "does not die on repeated transient errors" $ do
      -- Even after multiple consecutive errors, the reader should still
      -- be alive and deliver a message once one becomes available.
      callCount <- newIORef (0 :: Int)
      let transport = dummyTransport
            { tctReceive = do
                n <- readIORef callCount
                modifyIORef' callCount (+1)
                if n < 3
                  then pure (Left "transient error")
                  else if n == 3 then pure (Right dummyMsg) else pure (Left "inbox empty")
            }
      withTelegramChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        mMsg <- ccReceive ch
        mMsg `shouldSatisfy` isJust
        case mMsg of
          Just (InboundMessage _ body _ _ _) -> body `shouldBe` "init"
          Nothing -> fail "expected a message after repeated retries"

  -- The inbound allow-list (issue #332). Before this, tccAllowList was
  -- assigned in withTelegramChatChannel and never read: any party who could
  -- message the bot was processed exactly like an allow-listed operator, and
  -- one message permanently retargeted every reply into their own chat.
  describe "inbound allow-list enforcement" $ do
    let onlyAlice = AllowOnly (Set.fromList [uidOf "111"])

    it "rejects a message from a non-allow-listed sender" $ do
      -- DoD 1: no InboundMessage reaches the consumer.
      (transport, _, _) <- mkMockTelegramChatTransport
        [mkMsg (Just "999") "stranger-chat" "let me in"]
      withTelegramChatChannel onlyAlice 1000 testBackoff transport $ \ch -> do
        mBounded <- withTimeout 300000 (ccReceive ch)
        mBounded `shouldBe` Nothing

    it "still accepts a message from an allow-listed sender" $ do
      -- DoD 3: the operator's path is untouched.
      (transport, _, _) <- mkMockTelegramChatTransport
        [mkMsg (Just "111") "alice-chat" "hello"]
      withTelegramChatChannel onlyAlice 1000 testBackoff transport $ \ch -> do
        mMsg <- withTimeout 500000 (ccReceive ch)
        case mMsg of
          Just (InboundMessage _ body _ _ _) -> body `shouldBe` "hello"
          Nothing -> fail "an allow-listed sender's message must be delivered"

    it "does not let a non-allow-listed sender retarget replies" $ do
      -- DoD 2, and why the check must precede the writeIORef: a stranger's
      -- message must not become the reply target. Alice's chat is seeded
      -- first; the stranger's message arrives second and must be ignored.
      (transport, _, _) <- mkMockTelegramChatTransport
        [ mkMsg (Just "111") "alice-chat" "hi"
        , mkMsg (Just "999") "stranger-chat" "spoof"
        ]
      withTelegramChatChannel onlyAlice 1000 testBackoff transport $ \ch -> do
        mFirst <- withTimeout 500000 (ccReceive ch)
        mFirst `shouldSatisfy` isJust
        threadDelay 100000   -- let the stranger's message be processed
        mChat <- ccLastChatId ch
        mChat `shouldBe` Just "alice-chat"

    it "rejects a button tap from a non-allow-listed sender" $ do
      -- Default 4: a tap can resolve a pending confirmation gate, so it must
      -- pass the same admission check as text.
      (transport, _, _) <- mkMockTelegramChatTransport
        [mkCallback "999" "stranger-chat"]
      withTelegramChatChannel onlyAlice 1000 testBackoff transport $ \ch -> do
        mBounded <- withTimeout 300000 (ccReceive ch)
        mBounded `shouldBe` Nothing

    it "accepts a button tap from an allow-listed sender" $ do
      (transport, _, _) <- mkMockTelegramChatTransport
        [mkCallback "111" "alice-chat"]
      withTelegramChatChannel onlyAlice 1000 testBackoff transport $ \ch -> do
        mMsg <- withTimeout 500000 (ccReceive ch)
        case mMsg of
          Just (InboundMessage _ _ mCb _ _) -> mCb `shouldBe` Just "deadbeef:0"
          Nothing -> fail "an allow-listed sender's tap must be delivered"

    it "rejects when the transport reports no sender id" $ do
      -- Constraint: fail closed. An unidentifiable sender is not an
      -- allow-listed sender.
      (transport, _, _) <- mkMockTelegramChatTransport
        [mkMsg Nothing "alice-chat" "who am i"]
      withTelegramChatChannel onlyAlice 1000 testBackoff transport $ \ch -> do
        mBounded <- withTimeout 300000 (ccReceive ch)
        mBounded `shouldBe` Nothing

    it "accepts any sender when allow_from is absent (AllowAll)" $ do
      -- DoD 4: this change must not turn silence into a lockout.
      (transport, _, _) <- mkMockTelegramChatTransport
        [mkMsg (Just "999") "stranger-chat" "hi"]
      withTelegramChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        mMsg <- withTimeout 500000 (ccReceive ch)
        case mMsg of
          Just (InboundMessage _ body _ _ _) -> body `shouldBe` "hi"
          Nothing -> fail "AllowAll must admit every sender"

  -- The transport seam must be wired to the channel. This is DoD 7, and it
  -- exists because PR #446 shipped the exact opposite for Signal: the
  -- transport implemented sctGetAttachment but SignalChatChannel never
  -- overrode ccFetchAttachment, so the class default answered every fetch
  -- ("attachments are not supported on this channel") and nothing was ever
  -- downloaded. Its tests all stubbed the LOOP seam and so never touched the
  -- channel-to-transport wiring. This test enters at 'ChatChannel' for that
  -- reason, and must be seen failing against the class default before the
  -- instance exists.
  describe "attachment transport wiring (DoD 7)" $ do
    it "fetches through the transport, not the class default" $ do
      fetched <- newIORef ([] :: [Text])
      let transport = dummyTransport
            { tctGetAttachment = \fid ->
                modifyIORef' fetched (fid :) >> pure (Right "BYTES")
            }
      withTelegramChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        r <- ccFetchAttachment ch "alice-chat" (attachmentFor "fid-1")
        -- The class default is 'Left "attachments are not supported on this
        -- channel"'. Asserting 'Right' alone would pass for any override that
        -- returned bytes; asserting the recorded id proves the transport was
        -- consulted and that the attachment's id was what reached it.
        r `shouldBe` Right "BYTES"
        readIORef fetched `shouldReturn` ["fid-1"]

    it "addresses channel-authored lines to the explicit target, not the last chat" $ do
      -- Seed a DIFFERENT chat first. An implementation that reads
      -- tccLastChat sends to "alice-chat" and fails the exact-list assertion
      -- below, which is what makes this a test of ccSendTo rather than of
      -- ccSend.
      targets <- newIORef ([] :: [Text])
      recvOnce <- newIORef [mkMsg (Just "111") "alice-chat" "seed"]
      let transport = dummyTransport
            { tctReceive = atomicModifyIORef' recvOnce $ \case
                []     -> ([], Left "inbox empty")
                (m:ms) -> (ms, Right m)
            , tctSend = \chat _ -> modifyIORef' targets (chat :)
            }
      withTelegramChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        _ <- ccReceive ch
        waitForSeed
        ccSendTo ch "other-chat" "a refusal"
        readIORef targets `shouldReturn` ["other-chat"]
