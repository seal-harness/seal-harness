{-# LANGUAGE OverloadedStrings #-}
-- | The context-window choice: what Seal asks the person when a request
-- would not fit the model's context window, how the answer is classified,
-- the durable notices every outcome leaves, and the predicates that decide
-- who may be asked.
--
-- Pure: no IO, no 'AgentEnv'. A leaf module — it imports only other leaves
-- ('Seal.Handles.AskReply', 'Seal.Session.Meta', 'Seal.Transcript.Entries',
-- 'Seal.Core.MessageSource', 'Seal.Agent.Injection',
-- 'Seal.Gateway.Types.ChannelKind'), so 'Seal.Agent.Loop',
-- 'Seal.Core.TurnEngine', the delegation worker and the tests can all name
-- these values without an import cycle.
module Seal.Agent.ContextChoice
  ( -- * The answer
    ChoiceAnswer (..)
  , ChoiceOutcome (..)
  , parseChoice
  , outcomeOf
    -- * The question
  , choicePromptQuestion
  , choicePromptOptions
    -- * The durable notices
  , noticeCompact
  , noticeAutoHandoff
  , noticeManualHandoff
  , noticeNoChoice
  , noticeUnattended
  , noticeHandoffFailed
  , contextTooLargeWarning
  , contextBlocked
    -- * Who may be asked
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

-- ---------------------------------------------------------------------------
-- The answer
-- ---------------------------------------------------------------------------

-- | What the loop got back when it asked. 'ChoiceNoPerson' is a
-- capability-level answer (a headless turn: nobody to ask); 'ChoiceReply'
-- carries a person's raw reply, which may be empty (no answer, timeout,
-- cancel).
data ChoiceAnswer
  = ChoiceNoPerson
  | ChoiceReply Text
  deriving stock (Eq, Show)

-- | What the loop does after asking.
data ChoiceOutcome
  = OutcomeCompact
  | OutcomeAutoHandoff
  | OutcomeManualHandoff
  | OutcomeNoChoice
    -- ^ no answer, cancel, timeout, or an unrecognised reply
  deriving stock (Eq, Show)

-- | Classify a person's reply. The three labels (case-insensitive, trimmed)
-- and the 1-based numbers the numbered rendering offers select their
-- outcome; everything else — the empty string, the channel sentinels, free
-- text — is 'OutcomeNoChoice'.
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

-- | Total: every 'ChoiceAnswer' maps to exactly one outcome. A caller that
-- must distinguish the unattended branch checks 'ChoiceNoPerson' first (the
-- loop does: unattended fails the turn, a person's no-answer ends it).
outcomeOf :: ChoiceAnswer -> ChoiceOutcome
outcomeOf ChoiceNoPerson  = OutcomeNoChoice
outcomeOf (ChoiceReply t) = parseChoice t

-- ---------------------------------------------------------------------------
-- The question
-- ---------------------------------------------------------------------------

compactLabel, autoLabel, manualLabel :: Text
compactLabel = "Compact"
autoLabel = "Automatic handoff"
manualLabel = "Manual handoff"

-- | The question the person is asked when a request would not fit.
choicePromptQuestion :: Text
choicePromptQuestion =
  "This conversation is too large for the model's context window. What would \
  \you like to do? Nothing is sent until you choose."

-- | The three choices offered. Labels are exactly the values 'parseChoice'
-- accepts (and the numbered rendering's 1/2/3).
choicePromptOptions :: [QuestionOption]
choicePromptOptions =
  [ QuestionOption compactLabel
      "Summarise older messages for this request. The full history stays on disk."
  , QuestionOption autoLabel
      "Start a new session to continue this work, and end this turn."
  , QuestionOption manualLabel
      "End this turn so you can write and commit the handoff yourself."
  ]

-- ---------------------------------------------------------------------------
-- The durable notices
-- ---------------------------------------------------------------------------

-- | Written into the session on every outcome. No runtime text is ever
-- interpolated except the new session id ('noticeAutoHandoff'), so nothing a
-- provider or a tool said can reach these sentences.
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

-- | The every-turn reminder after a no-choice.
contextTooLargeWarning :: Text
contextTooLargeWarning =
  "This session is over the model's context window. The next turn will ask again."

-- | Is the session in the "a no-choice was recorded and no choice has
-- superseded it" state?
--
-- True iff the newest @sessionNotice@ entry — ignoring
-- 'contextTooLargeWarning', which the loop itself writes on every turn while
-- this is True — is 'noticeNoChoice'. A later compact / auto-handoff /
-- manual-handoff notice clears it.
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

-- ---------------------------------------------------------------------------
-- Who may be asked
-- ---------------------------------------------------------------------------

-- | Sessions a person is present in: a top-level session whose origin
-- channel is interactive. A child ('smParent'), @bg@, @cron@ and @agent@
-- (handoff) session is not asked.
qualifiesForContextChoice :: SessionMeta -> Bool
qualifiesForContextChoice meta =
  case smParent meta of
    Just _  -> False
    Nothing -> smChannel meta `elem` ["web", "cli", "signal", "telegram"]

-- | A turn with nobody in front of it: the synthetic idle wake, a turn a
-- session sent to another ('SESSION_SEND' stamps an 'Agent' source), a
-- background wake, or a session that does not qualify at all.
noPersonTurn :: SessionMeta -> Maybe MessageSource -> Text -> Bool
noPersonTurn meta mSrc userText =
  userText == idleWakeText
    || maybe False isNonHumanKind mSrc
    || not (qualifiesForContextChoice meta)
  where
    isNonHumanKind ms = msChannelKind ms `elem` [Agent, Background]
