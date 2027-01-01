{-# LANGUAGE OverloadedStrings #-}
-- | Tests for 'Seal.Agent.Injection' — the single owner of every
-- harness-injected user-message marker.
--
-- The important property is the ROUND TRIP: recognising a message the
-- harness wrote must never rely on the caller remembering the literal.
-- Equally important is the NEGATIVE: ordinary prose must not be
-- classified, even when it merely contains a marker mid-string.
--
-- 'WU1 literal pinning' below asserts each marker VERBATIM.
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
    -- These assertions are the regression guard. If a prompt is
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

    it "pins the peer-notice marker (a complete synthetic header)" $
      injectionMarker InPeerNotice `shouldBe` "[session x is waiting for input]"

  describe "idle wake" $ do
    it "idleWakeText is the InIdleWake marker" $
      idleWakeText `shouldBe` injectionMarker InIdleWake

    it "a human typing a bare dot is NOT harness-authored" $
      isHarnessAuthored "." `shouldBe` False

  describe "peer notices" $ do
    it "recognises the three header shapes" $ do
      classifyInjected "[session 20261230-142233-901-a1b2 \"Setup repo step\" is waiting for input]"
        `shouldBe` Just InPeerNotice
      classifyInjected "[session 20261230-142233-901-a1b2 \"Setup repo step\" is waiting for an answer]"
        `shouldBe` Just InPeerNotice
      classifyInjected "[session 20261230-142233-901-a1b2 \"Setup repo step\" failed]"
        `shouldBe` Just InPeerNotice

    it "recognises the no-title and no-agent forms" $ do
      classifyInjected "[session 20261230-142233-901-a1b2 seal-coder is waiting for input]"
        `shouldBe` Just InPeerNotice
      classifyInjected "[session 20261230-142233-901-a1b2 is waiting for input]"
        `shouldBe` Just InPeerNotice

    it "recognises a real notice with a body" $
      classifyInjected
        "[session 20261230-142233-901-a1b2 \"Setup repo step\" is waiting for input]\nagent=seal-coder child_session=20261230-142233-901-a1b2\nIt finished its turn."
        `shouldBe` Just InPeerNotice

    it "a human message that merely starts with [session  is NOT harness-authored" $ do
      isHarnessAuthored "[session notes from the meeting]" `shouldBe` False
      isHarnessAuthored "[session ] is waiting for input]" `shouldBe` False
      isHarnessAuthored "[session abc is doing something else]" `shouldBe` False
      -- a non-id character in the id position
      isHarnessAuthored "[session a!b is waiting for input]" `shouldBe` False
      -- an id with no space after it, so no state word can follow
      isHarnessAuthored "[session abc" `shouldBe` False

    it "accepts a real header whose agent name has spaces (no title form)" $ do
      -- the no-title header names the agent, and adName may be free text
      isHarnessAuthored "[session 20261230-142233-901-a1b2 Project (agents.md) is waiting for input]"
        `shouldBe` True
      isHarnessAuthored "[session 20261230-142233-901-a1b2 User Agent failed]"
        `shouldBe` True

    it "a notice header must end its line, not appear mid-text" $
      isHarnessAuthored "I read [session abc is waiting for input] earlier" `shouldBe` False

    it "the peer-notice marker is not matched by the generic prefix path alone" $ do
      -- "[session " alone must not classify, nor a prefix with an id but no
      -- state word — the actual regression shape if InPeerNotice were matched
      -- by the generic prefix comprehension
      classifyInjected "[session " `shouldBe` Nothing
      classifyInjected "[session abc" `shouldBe` Nothing
      classifyInjected "[session abc is" `shouldBe` Nothing

    it "pins the accepted residual: a human who types a whole grammatical header" $ do
      -- design §3: the recogniser matches the whole first-line grammar; a
      -- human reproducing one exactly is the same accepted residual as
      -- quoting any other marker verbatim.
      classifyInjected "[session abc failed]" `shouldBe` Just InPeerNotice

    it "an agent name with a repo prefix or a hyphen is accepted as the middle" $ do
      classifyInjected "[session abc vtag--coder is waiting for input]"
        `shouldBe` Just InPeerNotice
      classifyInjected "[session abc seal-coder is waiting for input]"
        `shouldBe` Just InPeerNotice

  describe "completion messages" $ do
    it "recognises a real completion header" $
      isHarnessAuthored
        "[subagent abc123 completed] status=Completed exit=Completed"
        `shouldBe` True

allInjections :: [Injection]
allInjections =
  [ InContinuation, InCompactionCheckpoint, InCompletion
  , InSkillFollowUp, InIdleWake, InPeerNotice ]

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
