{-# LANGUAGE OverloadedStrings #-}
-- | The pure context-window choice module: the prompt text, the answer
-- parser, the six durable notices, the "still context-blocked?" derivation,
-- and the who-may-be-asked predicates.
module Seal.Agent.ContextChoiceSpec (spec) where

import Data.Aeson (Value (..))
import Data.Either (fromRight)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Time (UTCTime (..), fromGregorian, secondsToDiffTime)
import Test.Hspec

import Seal.Agent.ContextChoice
import Seal.Agent.Injection (idleWakeText)
import Seal.Core.MessageSource (MessageSource, mkConversationId, mkMessageSource)
import Seal.Core.Types (mkSystemSessionId)
import Seal.Gateway.Types.ChannelKind (ChannelKind (..))
import Seal.Handles.AskReply
  ( QuestionOption (..), noPromptReply, sentinelCancelled, sentinelTimedOut
  , validateOptions )
import Seal.Session.Meta (SessionMeta (..))
import Seal.Transcript.Entries (EntryKind (..), EntryRecord (..))

baseTime :: UTCTime
baseTime = UTCTime (fromGregorian 2026 12 27) (secondsToDiffTime 0)

-- | A minimal SessionMeta for the channel/parent predicates.
mkMeta :: Text -> Maybe Text -> SessionMeta
mkMeta chan mParent =
  SessionMeta
    { smId = mkSystemSessionId "s1"
    , smProvider = "p", smModel = "m", smChannel = chan
    , smParent = mkSystemSessionId <$> mParent
    , smAgent = Nothing, smSystemOverride = Nothing, smAgentName = Nothing
    , smDescription = Nothing, smSealFrontMatter = True, smRepoUrl = Nothing
    , smMachine = Nothing, smRepoBranch = Nothing, smBranchedFrom = Nothing
    , smCreatedAt = baseTime, smLastActive = baseTime
    , smAgentChosen = False, smModelChosen = False
    }

mkSource :: ChannelKind -> MessageSource
mkSource kind =
  fromRight (error "mkSource: bad literals")
    (mkMessageSource (fromRight (error "cid") (mkConversationId "c1"))
                     kind Nothing Map.empty)

-- | One harness entry carrying a sessionNotice sentence.
noticeEntry :: Text -> EntryRecord
noticeEntry sentence =
  EntryRecord
    { erId = "e", erTimestamp = baseTime, erKind = EKHarness, erConvLen = 0
    , erEnvelope = Nothing, erUsage = Nothing, erStop = Nothing
    , erDurationMs = Nothing, erHarness = Just "session-notice"
    , erCorrelation = Nothing
    , erMeta = Map.fromList [("sessionNotice", String sentence)]
    }

otherEntry :: EntryRecord
otherEntry =
  (noticeEntry "x")
    { erHarness = Just "turn-failure"
    , erMeta = Map.fromList [("failure", String "boom")]
    }

spec :: Spec
spec = describe "Seal.Agent.ContextChoice" $ do

  describe "parseChoice" $ do
    it "maps each exact label to its outcome (case-insensitive, trimmed)" $ do
      parseChoice "Compact" `shouldBe` OutcomeCompact
      parseChoice "  compact " `shouldBe` OutcomeCompact
      parseChoice "automatic handoff" `shouldBe` OutcomeAutoHandoff
      parseChoice "Automatic Handoff" `shouldBe` OutcomeAutoHandoff
      parseChoice "manual handoff" `shouldBe` OutcomeManualHandoff

    it "maps 1/2/3 to Compact / Auto handoff / Manual handoff" $ do
      parseChoice "1" `shouldBe` OutcomeCompact
      parseChoice "2" `shouldBe` OutcomeAutoHandoff
      parseChoice "3" `shouldBe` OutcomeManualHandoff

    it "treats empty, junk, sentinels and no-answer sentinels as no choice" $ do
      parseChoice "" `shouldBe` OutcomeNoChoice
      parseChoice "   " `shouldBe` OutcomeNoChoice
      parseChoice "4" `shouldBe` OutcomeNoChoice
      parseChoice "0" `shouldBe` OutcomeNoChoice
      parseChoice "truncate" `shouldBe` OutcomeNoChoice
      parseChoice "yes" `shouldBe` OutcomeNoChoice
      parseChoice sentinelTimedOut `shouldBe` OutcomeNoChoice
      parseChoice sentinelCancelled `shouldBe` OutcomeNoChoice
      parseChoice noPromptReply `shouldBe` OutcomeNoChoice
      parseChoice "(cancelled — no answer given)" `shouldBe` OutcomeNoChoice
      parseChoice "(timed out — no answer given)" `shouldBe` OutcomeNoChoice

  describe "outcomeOf" $ do
    it "maps ChoiceReply through parseChoice" $ do
      outcomeOf (ChoiceReply "Compact") `shouldBe` OutcomeCompact
      outcomeOf (ChoiceReply "") `shouldBe` OutcomeNoChoice
    it "maps ChoiceNoPerson to OutcomeNoChoice (callers branch on it first)" $
      outcomeOf ChoiceNoPerson `shouldBe` OutcomeNoChoice

  describe "choicePromptOptions" $ do
    it "offers exactly three labels that pass validateOptions" $ do
      map qoLabel choicePromptOptions
        `shouldBe` ["Compact", "Automatic handoff", "Manual handoff"]
      validateOptions choicePromptOptions `shouldSatisfy` either (const False) (const True)

    it "pins the question verbatim" $
      choicePromptQuestion `shouldBe`
        "This conversation is too large for the model's context window. What would \
        \you like to do? Nothing is sent until you choose."

  describe "the fixed notices" $ do
    -- Exact sentences: the text is session-recorded verbatim (design §2.2), so
    -- a reworded sentence must fail the test, not slip past a substring check.
    it "pins the compact notice verbatim" $
      noticeCompact `shouldBe`
        "Older messages were summarised for the request just sent. The full \
        \conversation is still in this session's history."
    it "pins the auto-handoff notice verbatim, with the session id" $
      noticeAutoHandoff "s-123" `shouldBe`
        "Handed off to a new session: s-123. This turn ends here."
    it "pins the manual handoff notice verbatim" $
      noticeManualHandoff `shouldBe`
        "Turn ended. Write and commit the handoff document, then start a new session."
    it "pins the no-choice notice verbatim" $
      noticeNoChoice `shouldBe`
        "Request not sent: this conversation is too large for the model's context \
        \window, and no choice was made. Compact, hand off, or start a new session."
    it "pins the unattended notice verbatim" $
      noticeUnattended `shouldBe`
        "Request not sent: the context window is full and no person is available to \
        \choose what to do."
    it "pins the handoff-failed notice verbatim" $
      noticeHandoffFailed `shouldBe`
        "Request not sent: a new session could not be started. Compact, hand off \
        \manually, or start a new session."
    it "pins the every-turn warning verbatim" $
      contextTooLargeWarning `shouldBe`
        "This session is over the model's context window. The next turn will ask again."

  describe "contextBlocked" $ do
    it "is False for an empty entry list" $
      contextBlocked [] `shouldBe` False
    it "is True when the newest choice notice is the no-choice sentence" $
      contextBlocked [noticeEntry noticeNoChoice] `shouldBe` True
    it "stays True when a later warning entry was written" $
      contextBlocked [noticeEntry noticeNoChoice, noticeEntry contextTooLargeWarning]
        `shouldBe` True
    it "is False once a compact notice supersedes it" $
      contextBlocked [noticeEntry noticeNoChoice, noticeEntry noticeCompact]
        `shouldBe` False
    it "is False once an auto-handoff notice supersedes it" $
      contextBlocked [noticeEntry noticeNoChoice, noticeEntry (noticeAutoHandoff "s2")]
        `shouldBe` False
    it "is False once a manual-handoff notice supersedes it" $
      contextBlocked [noticeEntry noticeNoChoice, noticeEntry contextTooLargeWarning,
                      noticeEntry noticeManualHandoff]
        `shouldBe` False
    it "ignores entries that are not session notices" $
      contextBlocked [noticeEntry noticeNoChoice, otherEntry] `shouldBe` True

  describe "qualifiesForContextChoice" $ do
    it "qualifies the interactive channels" $
      map (\c -> qualifiesForContextChoice (mkMeta c Nothing))
          ["web", "cli", "signal", "telegram"]
        `shouldBe` replicate 4 True
    it "does not qualify bg, cron, agent, or a child" $ do
      qualifiesForContextChoice (mkMeta "bg" Nothing) `shouldBe` False
      qualifiesForContextChoice (mkMeta "cron" Nothing) `shouldBe` False
      qualifiesForContextChoice (mkMeta "agent" Nothing) `shouldBe` False
      qualifiesForContextChoice (mkMeta "web" (Just "parent")) `shouldBe` False

  describe "noPersonTurn" $ do
    it "is True for the synthetic idle-wake text" $
      noPersonTurn (mkMeta "web" Nothing) Nothing idleWakeText `shouldBe` True
    it "is True for an Agent- or Background-kind source, False for Web" $ do
      noPersonTurn (mkMeta "web" Nothing) (Just (mkSource Agent)) "hi" `shouldBe` True
      noPersonTurn (mkMeta "web" Nothing) (Just (mkSource Background)) "hi" `shouldBe` True
      noPersonTurn (mkMeta "web" Nothing) (Just (mkSource Web)) "hi" `shouldBe` False
    it "is True when the session does not qualify" $
      noPersonTurn (mkMeta "bg" Nothing) Nothing "hi" `shouldBe` True
    it "a Nothing source on a qualifying session with ordinary text is a person" $
      noPersonTurn (mkMeta "web" Nothing) Nothing "hi" `shouldBe` False
    it "a Cli source on a cli session is a person" $
      noPersonTurn (mkMeta "cli" Nothing) (Just (mkSource Cli)) "hi" `shouldBe` False
