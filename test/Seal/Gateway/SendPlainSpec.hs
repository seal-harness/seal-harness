{-# LANGUAGE OverloadedStrings #-}
-- | Provenance for a message an agent sent with @SESSION_SEND@.
--
-- A message one session sends another is not the operator's message: the
-- receiving turn must be able to record who wrote it, the model must be told,
-- and the transcript must not present it as the reader's own. These are the
-- properties of the 'MessageSource' the gateway mints for such a send; that
-- the gateway actually supplies it is pinned in
-- 'Seal.Gateway.SendSpec' (which can build real 'SendDeps').
module Seal.Gateway.SendPlainSpec (spec) where

import Data.Text qualified as T
import Test.Hspec

import Seal.Core.ChannelKind (ChannelKind (..))
import Seal.Core.MessageSource
  ( MessageSource (..), conversationIdText, maxConversationIdLen, userIdText )
import Seal.Core.Types (SessionId, mkSessionId, sessionIdText)
import Seal.Gateway.Send (mkAgentMessageSource)
import Seal.Transcript.Origin (originFromSource, renderOriginTag)

sid :: T.Text -> SessionId
sid t = case mkSessionId t of
  Right s -> s
  Left e  -> error ("test session id: " <> T.unpack e)

sender, receiver :: SessionId
sender   = sid "20261208-145743-609-86ff"
receiver = sid "20261208-150000-001"

-- | The source for @SESSION_SEND@ from 'sender', or a failure.
agentSource :: MessageSource
agentSource = case mkAgentMessageSource sender of
  Just ms -> ms
  Nothing -> error "mkAgentMessageSource: expected a source"

spec :: Spec
spec = describe "SESSION_SEND provenance" $ do

  describe "mkAgentMessageSource" $ do

    it "records the channel as agent, not as the operator's own" $
      case mkAgentMessageSource sender of
        Nothing -> expectationFailure "expected a source"
        Just ms -> msChannelKind ms `shouldBe` Agent

    it "keys the conversation by the sending session" $
      case mkAgentMessageSource sender of
        Nothing -> expectationFailure "expected a source"
        Just ms -> conversationIdText (msConversationId ms)
                     `shouldBe` "agent:" <> sessionIdText sender

    it "names the sending session as the user id" $
      case mkAgentMessageSource sender of
        Nothing -> expectationFailure "expected a source"
        Just ms -> userIdText <$> msUserId ms `shouldBe` Just (sessionIdText sender)

    it "carries no open metadata" $
      case mkAgentMessageSource sender of
        Nothing -> expectationFailure "expected a source"
        Just ms -> msOpen ms `shouldBe` mempty

    -- Delivery must not depend on provenance: a session id that cannot be a
    -- conversation id (the id has no length cap; a conversation id does) makes
    -- the source unavailable, and the caller sends the message unattributed
    -- rather than refusing it.
    it "yields no source for a session id too long to be a conversation id" $
      case mkSessionId (T.replicate (maxConversationIdLen + 1) "a") of
        Left e -> expectationFailure ("expected a valid session id: " <> T.unpack e)
        Right longSid -> mkAgentMessageSource longSid `shouldBe` Nothing

  describe "what the receiving model is told" $ do

    it "tags the message with the session that sent it" $
      renderOriginTag (originFromSource agentSource)
        `shouldBe` "[agent:" <> sessionIdText sender <> "]"

  describe "the sender is not the receiver" $ do

    -- The whole point of the change: a receiver must never see its own id in
    -- the provenance of a message it did not send.
    it "names the sender, whoever the receiver is" $ do
      sender `shouldNotBe` receiver
      case (mkAgentMessageSource sender, mkAgentMessageSource receiver) of
        (Just fromSender, Just fromReceiver) -> do
          conversationIdText (msConversationId fromSender)
            `shouldBe` "agent:" <> sessionIdText sender
          conversationIdText (msConversationId fromReceiver)
            `shouldBe` "agent:" <> sessionIdText receiver
        _ -> expectationFailure "expected a source for both sessions"
