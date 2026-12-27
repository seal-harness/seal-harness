{-# LANGUAGE OverloadedStrings #-}
-- | The context-window capability fields on 'ChannelCaps': the fail-closed
-- defaults and 'opcodeCaps' neutralising the three of them.
module Seal.Channel.CapsSpec (spec) where

import Data.IORef (newIORef, readIORef, modifyIORef', writeIORef)
import Data.Default (Default (def))
import Data.Text (Text)
import Test.Hspec

import Seal.Agent.ContextChoice (ChoiceAnswer (..))
import Seal.Channel.Caps
import Seal.Handles.AskReply (AskKind (..), QuestionOption (..))

spec :: Spec
spec = describe "Seal.Channel.Caps" $ do

  describe "def's context-window caps (fail closed)" $ do
    it "ccContextChoice answers ChoiceNoPerson" $ do
      ans <- ccContextChoice def (AskPrompt "q" [] AkAskHuman)
      ans `shouldBe` ChoiceNoPerson
    it "ccContextHandoff answers Nothing" $
      ccContextHandoff def "goal" `shouldReturn` Nothing
    it "ccContextNotice is a no-op" $
      ccContextNotice def "a sentence" `shouldReturn` ()

  describe "opcodeCaps" $ do
    it "neutralises the three context caps but keeps ccPrompt" $ do
      prompts <- newIORef (0 :: Int)
      let capped = opcodeCaps def
            { ccPrompt = \_ -> modifyIORef' prompts (+ 1) >> pure "ok" }
      ans <- ccContextChoice capped (AskPrompt "q" [] AkAskHuman)
      ans `shouldBe` ChoiceNoPerson
      ccContextHandoff capped "goal" `shouldReturn` Nothing
      ccContextNotice capped "sentence" `shouldReturn` ()
      ccPrompt capped (AskPrompt "q" [] AkAskHuman) `shouldReturn` "ok"
      readIORef prompts `shouldReturn` 1

    it "keeps ccSend, ccShowHuman and ccStreaming" $ do
      sent <- newIORef ([] :: [Text])
      shown <- newIORef ([] :: [Text])
      let capped = opcodeCaps def
            { ccSend = \t -> modifyIORef' sent (++ [t])
            , ccShowHuman = \t -> modifyIORef' shown (++ [t])
            , ccStreaming = False }
      ccSend capped "hi"
      ccShowHuman capped "shown"
      readIORef sent `shouldReturn` ["hi"]
      readIORef shown `shouldReturn` ["shown"]
      ccStreaming capped `shouldBe` False

  describe "a wired choice" $ do
    it "passes the question and options to the prompt and returns the reply" $ do
      seen <- newIORef (Nothing :: Maybe (Text, [QuestionOption]))
      let caps = def { ccContextChoice = \p -> do
                         writeIORef seen (Just (apQuestion p, apOptions p))
                         pure (ChoiceReply "Compact") }
      ans <- ccContextChoice caps (AskPrompt "q" [QuestionOption "Compact" "d"] AkAskHuman)
      ans `shouldBe` ChoiceReply "Compact"
      readIORef seen `shouldReturn` Just ("q", [QuestionOption "Compact" "d"])
