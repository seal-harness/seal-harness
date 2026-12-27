{-# LANGUAGE OverloadedStrings #-}
-- | @Seal.Core.TurnEngine@'s context-window caps wiring: 'wireChoiceCaps'
-- (design §5), 'childSessionOf' (the handoff result's session id) and
-- 'choicePromptTimeoutUs'.
module Seal.Core.TurnEngineChoiceSpec (spec) where

import Control.Concurrent (forkIO)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (ErrorCall (..), throwIO)
import Control.Monad (void)
import System.Timeout (timeout)
import Data.Aeson (Value (..), object, (.=))
import Data.IORef (newIORef, readIORef, modifyIORef')
import Data.Text (Text)
import Data.Default (Default (def))
import Test.Hspec

import Seal.Agent.ContextChoice (ChoiceAnswer (..))
import Seal.Channel.Caps
import Seal.Core.TurnEngine (childSessionOf, choicePromptTimeoutUs, wireChoiceCaps)
import Seal.Core.Types (mkSessionId)
import Seal.Handles.AskReply (AskKind (..), askHumanWithOptions, newAskReplyStore, pendingForSession)

spec :: Spec
spec = describe "Seal.Core.TurnEngineContextChoice" $ do

  describe "wireChoiceCaps" $ do
    it "answers ChoiceNoPerson when nobody is present, without prompting" $ do
      prompts <- newIORef (0 :: Int)
      let base = def { ccPrompt = \_ -> modifyIORef' prompts (+ 1) >> pure "Compact" }
      let caps = wireChoiceCaps base True (const (pure ())) (const (pure Nothing))
      ans <- ccContextChoice caps (AskPrompt "q" [] AkAskHuman)
      ans `shouldBe` ChoiceNoPerson
      readIORef prompts `shouldReturn` 0

    it "asks when a person is present and returns the reply" $ do
      let base = def { ccPrompt = \_ -> pure "Automatic handoff" }
      let caps = wireChoiceCaps base False (const (pure ())) (const (pure Nothing))
      ans <- ccContextChoice caps (AskPrompt "q" [] AkAskHuman)
      ans `shouldBe` ChoiceReply "Automatic handoff"

    it "a throwing prompt is a no-answer, not a crash" $ do
      let base = def { ccPrompt = \_ -> throwIO (ErrorCall "boom") }
      let caps = wireChoiceCaps base False (const (pure ())) (const (pure Nothing))
      ans <- ccContextChoice caps (AskPrompt "q" [] AkAskHuman)
      ans `shouldBe` ChoiceReply ""

    it "routes the notice and the handoff to the given writers" $ do
      seen <- newIORef ([] :: [Text])
      let caps = wireChoiceCaps def False
                   (\s -> modifyIORef' seen (++ ["notice:" <> s]))
                   (\g -> modifyIORef' seen (++ ["handoff:" <> g]) >> pure (Just "sid"))
      ccContextNotice caps "hi"
      got <- ccContextHandoff caps "goal"
      got `shouldBe` Just "sid"
      readIORef seen `shouldReturn` ["notice:hi", "handoff:goal"]

    it "has a positive prompt timeout" $
      choicePromptTimeoutUs `shouldSatisfy` (> 0)

  describe "a timed-out prompt leaves no pending ask" $ do
    -- wireChoiceCaps runs ccPrompt under System.timeout; the async exception
    -- unwinds askHumanCore's wait, whose onException reaps the pending entry.
    -- A lingering ask would stay on the web AskCard after the turn ended.
    it "the ask is reaped when the timeout fires" $ do
      store <- newAskReplyStore 0
      let sid = either (error "sid") id (mkSessionId "s1")
      registered <- newEmptyMVar
      _ <- forkIO $ void $ askHumanWithOptions store sid "kept" [] (\_ -> putMVar registered ())
      _ <- takeMVar registered
      nBefore <- length <$> pendingForSession store sid
      nBefore `shouldBe` 1
      _ <- timeout 20000 (askHumanWithOptions store sid "timed out" [] (\_ -> pure ()))
      nAfter <- length <$> pendingForSession store sid
      nAfter `shouldBe` 1   -- only the kept ask; the timed-out one was reaped

  describe "childSessionOf" $ do
    it "reads the child_session from the recorded handoff result" $
      childSessionOf (object ["results" .= [object ["child_session" .= ("new-sid" :: Text)]]])
        `shouldBe` Just "new-sid"
    it "is Nothing on a result with no entries or no field" $ do
      childSessionOf (object ["results" .= ([] :: [Value])]) `shouldBe` Nothing
      childSessionOf (object ["results" .= [object ["subagent_id" .= ("x" :: Text)]]])
        `shouldBe` Nothing
      childSessionOf Null `shouldBe` Nothing
    it "rejects an invalid session id" $
      childSessionOf (object ["results" .= [object ["child_session" .= (".bad id" :: Text)]]])
        `shouldBe` Nothing
