{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.ContextChoice
  (
    ChoiceAnswer (..)
  , ChoiceOutcome (..)
  , parseChoice
  , outcomeOf
  , choicePromptQuestion
  , choicePromptOptions
  , noticeCompact
  , noticeAutoHandoff
  , noticeManualHandoff
  , noticeNoChoice
  , noticeUnattended
  , noticeHandoffFailed
  , contextTooLargeWarning
  , contextBlocked
  , qualifiesForContextChoice
  , noPersonTurn
  ) where

import Data.Aeson (Value (..))
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Agent.Injection (idleWakeText)
import Seal.Core.MessageSource (MessageSource (..))
import Seal.Gateway.Types.ChannelKind (ChannelKind (..))
import Seal.Handles.AskReply (QuestionOption (..))
import Seal.Session.Meta (SessionMeta (..))
import Seal.Transcript.Entries (EntryKind (..), EntryRecord (..))

data ChoiceAnswer
  = ChoiceNoPerson
  | ChoiceReply Text
  deriving stock (Eq, Show)

data ChoiceOutcome
  = OutcomeCompact
  | OutcomeAutoHandoff
  | OutcomeManualHandoff
  | OutcomeNoChoice
  deriving stock (Eq, Show)

parseChoice :: Text -> ChoiceOutcome
parseChoice raw
  | key == "1" || key == compactKey = OutcomeCompact
  | key == "2" || key == autoKey    = OutcomeAutoHandoff
  | key == "3" || key == manualKey  = OutcomeManualHandoff
  | otherwise                       = OutcomeNoChoice
  where
    key = T.toLower (T.strip raw)
    compactKey = T.toLower compactLabel
    autoKey = T.toLower autoLabel
    manualKey = T.toLower manualLabel

outcomeOf :: ChoiceAnswer -> ChoiceOutcome
outcomeOf ChoiceNoPerson  = OutcomeNoChoice
outcomeOf (ChoiceReply t) = parseChoice t

compactLabel, autoLabel, manualLabel :: Text
compactLabel = "Compact"
autoLabel = "Automatic handoff"
manualLabel = "Manual handoff"

choicePromptQuestion :: Text
choicePromptQuestion =
  "This conversation is too large for the model's context window. What would \
  \you like to do? Nothing is sent until you choose."

choicePromptOptions :: [QuestionOption]
choicePromptOptions =
  [ QuestionOption compactLabel
      "Summarise older messages for this request. The full history stays on disk."
  , QuestionOption autoLabel
      "Start a new session to continue this work, and end this turn."
  , QuestionOption manualLabel
      "End this turn so you can write and commit the handoff yourself."
  ]

noticeCompact :: Text
noticeCompact =
  "Older messages were summarised for the request just sent. The full \
  \conversation is still in this session's history."

noticeAutoHandoff :: Text -> Text
noticeAutoHandoff newSid =
  "Handed off to a new session: " <> newSid <> ". This turn ends here."

noticeManualHandoff :: Text
noticeManualHandoff =
  "Turn ended. Write and commit the handoff document, then start a new session."

noticeNoChoice :: Text
noticeNoChoice =
  "Request not sent: this conversation is too large for the model's context \
  \window, and no choice was made. Compact, hand off, or start a new session."

noticeUnattended :: Text
noticeUnattended =
  "Request not sent: the context window is full and no person is available to \
  \choose what to do."

noticeHandoffFailed :: Text
noticeHandoffFailed =
  "Request not sent: a new session could not be started. Compact, hand off \
  \manually, or start a new session."

contextTooLargeWarning :: Text
contextTooLargeWarning =
  "This session is over the model's context window. The next turn will ask again."

contextBlocked :: [EntryRecord] -> Bool
contextBlocked entries =
  case [ sentence
       | e <- reverse entries
       , erKind e == EKHarness
       , Just (String sentence) <- [Map.lookup "sessionNotice" (erMeta e)]
       , sentence /= contextTooLargeWarning
       ] of
    (newest : _) -> newest == noticeNoChoice
    []           -> False

qualifiesForContextChoice :: SessionMeta -> Bool
qualifiesForContextChoice meta =
  case smParent meta of
    Just _  -> False
    Nothing -> smChannel meta `elem` ["web", "cli", "signal", "telegram"]

noPersonTurn :: SessionMeta -> Maybe MessageSource -> Text -> Bool
noPersonTurn meta mSrc userText =
  userText == idleWakeText
    || maybe False isNonHumanKind mSrc
    || not (qualifiesForContextChoice meta)
  where
    isNonHumanKind ms = msChannelKind ms `elem` [Agent, Background]
