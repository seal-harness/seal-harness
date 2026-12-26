{-# LANGUAGE OverloadedStrings #-}
-- | Tests for 'Seal.Agent.Injection' — the single owner of every
-- harness-injected user-message marker.
--
-- The important property is the ROUND TRIP: recognising a message the
-- harness wrote must never rely on the caller remembering the literal.
-- Equally important is the NEGATIVE: ordinary prose must not be
-- classified, even when it merely contains a marker mid-string.
--
-- 'WU1 literal pinning' below asserts each of the five markers VERBATIM.
-- That test is the regression guard for the constants: it is written
-- before the constants are redefined in terms of 'injectionMarker', so a
-- later edit to a prompt cannot silently change what the harness writes
-- while the suite stays green.
module Seal.Agent.InjectionSpec (spec) where

import Data.Text (Text)
import Data.Text qualified as T
import Test.Hspec
import Test.QuickCheck
  ( Arbitrary (..), elements, property )

import Seal.Agent.Injection

spec :: Spec
spec = describe "Seal.Agent.Injection" $ do

  describe "round trip" $ do
    it "classifies every marker back to its constructor" $
      mapM_ (\i -> classifyInjected (injectionMarker i) `shouldBe` Just i)
            allInjections

    it "classifies every marker back under QuickCheck" $
      property $ \(AnyInjection i) ->
        classifyInjected (injectionMarker i) == Just i

    it "every marker is harness-authored" $
      mapM_ (\i -> isHarnessAuthored (injectionMarker i) `shouldBe` True)
            allInjections

  describe "ordinary prose is NOT harness-authored" $ do
    it "rejects a plain sentence" $
      isHarnessAuthored "please fix the failing test" `shouldBe` False

    it "rejects a sentence merely CONTAINING a marker mid-string" $
      isHarnessAuthored "I saw [System: truncated] in the output"
        `shouldBe` False

    it "rejects the empty string" $
      isHarnessAuthored "" `shouldBe` False

    it "rejects prose spanning several generated words" $
      property $ \(ws :: [Int]) ->
        let prose = T.unwords [ vocab !! (n `mod` length vocab) | n <- ws ]
        in T.null prose || not (isHarnessAuthored prose)

  describe "WU1 literal pinning — each marker VERBATIM" $ do
    -- These five assertions are the regression guard. If a prompt is
    -- edited, this fails and the author must consciously update the
    -- recogniser too.
    it "pins the continuation prompt" $
      injectionMarker InContinuation `shouldBe`
        "[System: Your previous response was truncated by the output length \
        \limit. Continue exactly where you left off. Do not restart or \
        \repeat prior text. Finish the answer directly.]"

    it "pins the conversation checkpoint opener and closer" $ do
      checkpointOpenLine `shouldBe` "[harness: conversation checkpoint \8212 "
      checkpointCloseLine `shouldBe`
        "[harness: end conversation checkpoint \8212 continue from it above; \
        \do not repeat work it records as done.]"

    it "pins the subagent-completion prefix" $
      injectionMarker InCompletion `shouldBe` "[subagent "

    it "pins the /skill load follow-up prompt" $
      injectionMarker InSkillFollowUp `shouldBe`
        "Skill loaded. Follow the instructions in the skill above."

    it "pins the idle-wake marker" $
      injectionMarker InIdleWake `shouldBe` "[harness: idle wake]"

  describe "idle wake" $ do
    it "idleWakeText is the InIdleWake marker" $
      idleWakeText `shouldBe` injectionMarker InIdleWake

    it "a human typing a bare dot is NOT harness-authored" $
      isHarnessAuthored "." `shouldBe` False

  describe "completion messages" $ do
    it "recognises a real completion header" $
      isHarnessAuthored
        "[subagent abc123 completed] status=Completed exit=Completed"
        `shouldBe` True

allInjections :: [Injection]
allInjections =
  [ InContinuation, InCompactionCheckpoint, InCompletion
  , InSkillFollowUp, InIdleWake ]

-- A newtype wrapper keeps the 'Arbitrary' instance non-orphan and local to
-- this spec (the repo rejects orphan instances under -Werror).
newtype AnyInjection = AnyInjection Injection
  deriving stock (Show)

instance Arbitrary AnyInjection where
  arbitrary = AnyInjection <$> elements allInjections

-- A fixed vocabulary for the prose property: realistic words, none of which
-- begins with an injected marker.
vocab :: [Text]
vocab = [ "please", "fix", "the", "failing", "test", "and", "then", "ship" ]
