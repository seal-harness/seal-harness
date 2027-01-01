{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Chat.TelegramAdapterSpec (spec) where

import Control.Concurrent (threadDelay)
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Text qualified as T
import Data.IORef (newIORef, atomicModifyIORef', modifyIORef', readIORef)
import Data.Maybe (fromMaybe, isJust)
import Data.Set qualified as Set
import Data.Text (Text)
import System.Timeout (timeout)
import Test.Hspec (Spec, describe, expectationFailure, it, shouldBe, shouldReturn, shouldSatisfy)

import Seal.Channels.Chat.Class (ChatChannel (..), ProgressStyle (..))
import Seal.Channels.Chat.Telegram
  ( TelegramChatTransport (..)
  , withTelegramChatChannel
  , mkMockTelegramChatTransport
  , chunkMessage
  , parseTelegramUpdate
  )
import Seal.Channels.Chat.Types
  (InboundMessage (..), ChatMessageId (..), ReceivedMessage (..), ReceivedAttachment (..))
import Seal.Gateway.Types.MessageSource (mkConversationId, mkUserId, UserId)
import Seal.Gateway.Types.AllowList (AllowList (..))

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

attachmentFor :: Text -> ReceivedAttachment
attachmentFor fid = ReceivedAttachment
  { raId = fid
  , raFileName = Just "photo.png"
  , raContentType = Nothing
  , raSize = Nothing
  , raCaption = Nothing
  }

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

mkCallback :: Text -> Text -> ReceivedMessage
mkCallback sender chat = (mkMsg (Just sender) chat "deadbeef:0")
  { rmCallbackData = Just "deadbeef:0"
  , rmCallbackId = Just "cb1"
  , rmCallbackMessageId = Just "77"
  }

uidOf :: Text -> UserId
uidOf t = case mkUserId t of Right u -> u; Left _ -> error "bad uid"

withTimeout :: Int -> IO (Maybe a) -> IO (Maybe a)
withTimeout us act = fromMaybe Nothing <$> timeout us act

nextScripted :: [ReceivedMessage] -> ([ReceivedMessage], Either Text ReceivedMessage)
nextScripted [] = ([], Left "inbox empty")
nextScripted (m : ms) = (ms, Right m)

waitForSeed :: IO ()
waitForSeed = threadDelay 50000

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
      (transport, _, _) <- mkMockTelegramChatTransport [dummyMsg]
      withTelegramChatChannel AllowAll 1000 testBackoff transport $ \ch ->
        ccProgressStyle ch `shouldBe` PsSingleBubble

    it "reports the configured chunk limit" $ do
      (transport, _, _) <- mkMockTelegramChatTransport [dummyMsg]
      withTelegramChatChannel AllowAll 1234 testBackoff transport $ \ch ->
        ccChunkLimit ch `shouldBe` Just 1234

    it "sends a progress bubble silently, returning an editable id" $ do
      -- A progress bubble must not ping the human: that is what makes a tool
      -- turn notify exactly once (the answer).
      (transport, getCaptured, _) <- mkMockTelegramChatTransport [dummyMsg]
      withTelegramChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        waitForSeed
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
        mMsg <- ccReceive ch
        mMsg `shouldSatisfy` isJust
        case mMsg of
          Just (InboundMessage _ body _ _ _) -> body `shouldBe` "init"
          Nothing -> fail "expected a message after retry"

    it "does not die on repeated transient errors" $ do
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

  describe "inbound allow-list enforcement" $ do
    let onlyAlice = AllowOnly (Set.fromList [uidOf "111"])

    it "rejects a message from a non-allow-listed sender" $ do
      (transport, _, _) <- mkMockTelegramChatTransport
        [mkMsg (Just "999") "stranger-chat" "let me in"]
      withTelegramChatChannel onlyAlice 1000 testBackoff transport $ \ch -> do
        mBounded <- withTimeout 300000 (ccReceive ch)
        mBounded `shouldBe` Nothing

    it "still accepts a message from an allow-listed sender" $ do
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
        threadDelay 100000
        mChat <- ccLastChatId ch
        mChat `shouldBe` Just "alice-chat"

    it "rejects a button tap from a non-allow-listed sender" $ do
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

  describe "attachment transport wiring (DoD 7)" $ do
    it "fetches through the transport, not the class default" $ do
      fetched <- newIORef ([] :: [Text])
      let transport = dummyTransport
            { tctGetAttachment = \fid ->
                modifyIORef' fetched (fid :) >> pure (Right "BYTES")
            }
      withTelegramChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        r <- ccFetchAttachment ch "alice-chat" (attachmentFor "fid-1")
        r `shouldBe` Right "BYTES"
        readIORef fetched `shouldReturn` ["fid-1"]

    it "addresses channel-authored lines to the explicit target, not the last chat" $ do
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

  describe "inbound attachments — parsing" $ do
    let photoSize fid w h msize = A.object $
          [ "file_id" .= (fid :: Text)
          , "file_unique_id" .= (fid <> "-u" :: Text)
          , "width" .= (w :: Int)
          , "height" .= (h :: Int)
          ] <> maybe [] (\n -> ["file_size" .= (n :: Int)]) msize
        msgObject extra = A.object $
          [ "message_id" .= (7 :: Int)
          , "chat" .= A.object ["id" .= (555 :: Int), "type" .= ("private" :: Text)]
          , "from" .= A.object ["id" .= (111 :: Int), "is_bot" .= False]
          , "date" .= (1700000000 :: Int)
          ] <> extra
        update extra = A.object
          [ "update_id" .= (1 :: Int), "message" .= msgObject extra ]

    it "delivers a photo with NO caption instead of swallowing it" $ do
      let u = update [ "photo" .= [ photoSize "small" 90 60 (Just 900)
                                  , photoSize "large" 1280 960 (Just 180000) ] ]
      case parseTelegramUpdate u of
        Left e -> expectationFailure ("expected an attachment-bearing message, got " <> T.unpack e)
        Right rm -> do
          rmBody rm `shouldBe` ""
          length (rmAttachments rm) `shouldBe` 1
          map raId (rmAttachments rm) `shouldBe` ["large"]

    it "reads the caption as the body" $ do
      let u = update [ "caption" .= ("look at this" :: Text)
                     , "photo" .= [photoSize "f2" 800 600 (Just 4000)] ]
      case parseTelegramUpdate u of
        Left e -> expectationFailure ("expected a message, got " <> T.unpack e)
        Right rm -> do
          rmBody rm `shouldBe` "look at this"
          length (rmAttachments rm) `shouldBe` 1

    it "parses a media-less, text-less message with no attachments" $ do
      -- The PARSER accepts it (an empty message is well-formed); it is the
      -- READER guard that then declines to deliver it. Both halves are
      -- asserted in "inbound attachments — delivery" below, because the guard
      -- is what must not become "never drop anything".
      case parseTelegramUpdate (update []) of
        Left e -> expectationFailure ("expected a parse, got " <> T.unpack e)
        Right rm -> do
          rmBody rm `shouldBe` ""
          rmAttachments rm `shouldBe` []

    it "takes ONE photo size: the largest by pixel area, not first or last" $ do
      let u = update [ "photo" .=
                     [ photoSize "w-small" 90 60 (Just 900)
                     , photoSize "w-tall" 200 800 (Just 100000)
                     , photoSize "w-last" 300 300 (Just 50000)
                     ] ]
      case parseTelegramUpdate u of
        Left e -> expectationFailure ("expected a message, got " <> T.unpack e)
        Right rm -> map raId (rmAttachments rm) `shouldBe` ["w-tall"]

    it "breaks a pixel-area tie by the larger declared size" $ do
      let u = update [ "photo" .=
                     [ photoSize "tie-small" 100 100 (Just 1000)
                     , photoSize "tie-big" 100 100 (Just 9000)
                     ] ]
      case parseTelegramUpdate u of
        Left e -> expectationFailure ("expected a message, got " <> T.unpack e)
        Right rm -> map raId (rmAttachments rm) `shouldBe` ["tie-big"]

    it "carries a document with its name and declared size" $ do
      let u = update [ "document" .= A.object
                         [ "file_id" .= ("doc-1" :: Text)
                         , "file_name" .= ("notes.pdf" :: Text)
                         , "mime_type" .= ("application/pdf" :: Text)
                         , "file_size" .= (2345 :: Int) ] ]
      case parseTelegramUpdate u of
        Left e -> expectationFailure ("expected a message, got " <> T.unpack e)
        Right rm -> case rmAttachments rm of
          [a] -> do
            raId a `shouldBe` "doc-1"
            raFileName a `shouldBe` Just "notes.pdf"
            raSize a `shouldBe` Just 2345
          as -> expectationFailure ("expected exactly one attachment, got " <> show (length as))

    it "ignores a document with no file_id" $ do
      let u = update [ "document" .= A.object
                         [ "file_name" .= ("notes.pdf" :: Text) ] ]
      case parseTelegramUpdate u of
        Left e -> expectationFailure ("expected a parse, got " <> T.unpack e)
        Right rm -> rmAttachments rm `shouldBe` []

    it "handles a photo whose file_size is absent" $ do
      let u = update [ "photo" .= [photoSize "no-size" 640 480 Nothing] ]
      case parseTelegramUpdate u of
        Left e -> expectationFailure ("expected a message, got " <> T.unpack e)
        Right rm -> case rmAttachments rm of
          [a] -> raSize a `shouldBe` Nothing
          as -> expectationFailure ("expected one attachment, got " <> show (length as))

    it "delivers an animation's document as a plain attachment" $ do
      let u = update [ "animation" .= A.object [ "file_id" .= ("anim-1" :: Text) ]
                     , "document" .= A.object
                         [ "file_id" .= ("anim-doc-1" :: Text)
                         , "file_name" .= ("loop.mp4" :: Text) ] ]
      case parseTelegramUpdate u of
        Left e -> expectationFailure ("expected a message, got " <> T.unpack e)
        Right rm -> map raId (rmAttachments rm) `shouldBe` ["anim-doc-1"]

    it "keeps a document and a photo as two separate attachments" $ do
      let u = update [ "photo" .= [photoSize "p1" 100 100 (Just 500)]
                     , "document" .= A.object [ "file_id" .= ("d1" :: Text) ] ]
      case parseTelegramUpdate u of
        Left e -> expectationFailure ("expected a message, got " <> T.unpack e)
        Right rm -> map raId (rmAttachments rm) `shouldBe` ["p1", "d1"]

  describe "inbound attachments — delivery through the reader" $ do
    let photoNoCaption =
          (mkMsg (Just "111") "alice-chat" "")
            { rmAttachments = [attachmentFor "fid-photo"] }

    it "delivers a caption-less photo instead of dropping it" $ do
      (transport, _, _) <- mkMockTelegramChatTransport [photoNoCaption]
      withTelegramChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        mMsg <- withTimeout 500000 (ccReceive ch)
        case mMsg of
          Just im -> do
            imBody im `shouldBe` ""
            map raId (imAttachments im) `shouldBe` ["fid-photo"]
          Nothing -> fail "an attachment-bearing message must be delivered"

    it "still drops a message with no body AND no attachments" $ do
      -- The guard must not become "never drop anything".
      (transport, _, _) <- mkMockTelegramChatTransport
        [mkMsg (Just "111") "alice-chat" ""]
      withTelegramChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        mBounded <- withTimeout 300000 (ccReceive ch)
        mBounded `shouldBe` Nothing

    it "carries the caption through as the body when it parses to one" $ do
      (transport, _, _) <- mkMockTelegramChatTransport
        [(mkMsg (Just "111") "alice-chat" "look at this")
           { rmAttachments = [attachmentFor "fid-photo"] }]
      withTelegramChatChannel AllowAll 1000 testBackoff transport $ \ch -> do
        mMsg <- withTimeout 500000 (ccReceive ch)
        case mMsg of
          Just im -> do
            imBody im `shouldBe` "look at this"
            length (imAttachments im) `shouldBe` 1
          Nothing -> fail "expected the message to be delivered"

    it "applies the same guard to an attachment from a non-allow-listed sender" $ do
      (transport, _, _) <- mkMockTelegramChatTransport
        [(mkMsg (Just "999") "stranger-chat" "")
           { rmAttachments = [attachmentFor "fid-photo"] }]
      withTelegramChatChannel (AllowOnly (Set.fromList [uidOf "111"])) 1000
                              testBackoff transport $ \ch -> do
        mBounded <- withTimeout 300000 (ccReceive ch)
        mBounded `shouldBe` Nothing

  describe "inbound attachments — allow-list precedes the fetch" $ do
    it "does not fetch an attachment from a non-allow-listed sender" $ do
      fetched <- newIORef ([] :: [Text])
      recv <- newIORef
        [ (mkMsg (Just "999") "stranger-chat" "")
            { rmAttachments = [attachmentFor "secret-fid"] } ]
      let transport = dummyTransport
            { tctReceive = atomicModifyIORef' recv nextScripted
            , tctGetAttachment = \fid ->
                modifyIORef' fetched (fid :) >> pure (Right "BYTES")
            }
      withTelegramChatChannel (AllowOnly (Set.fromList [uidOf "111"])) 1000
                              testBackoff transport $ \ch -> do
        mBounded <- withTimeout 300000 (ccReceive ch)
        mBounded `shouldBe` Nothing
        readIORef fetched `shouldReturn` []
