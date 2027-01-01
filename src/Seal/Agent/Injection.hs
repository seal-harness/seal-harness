{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}
-- | The single owner of every /harness-injected/ user-role message marker.
--
-- The harness writes several synthetic messages with 'Role' @User@ so the
-- model sees them in the conversation: the @StopMaxTokens@ continuation
-- prompt, the context-truncation notice, subagent-completion notices, the
-- @/skill load@ follow-up prompt, and the idle-wake message. None of them
-- is text a human typed, yet all of them are indistinguishable from human
-- text by role alone — and 'Seal.Providers.Class.msgOrigin' cannot help,
-- because a CLI turn carries no origin at all.
--
-- Before this module those literals lived as ad-hoc constants in four
-- modules ('Seal.Agent.Loop', 'Seal.Agent.ContextUsage',
-- 'Seal.ISA.Ops.Agent', 'Seal.Command.Skill') plus one inline string in
-- 'Seal.Gateway.Send', with no shared recogniser. Editing a prompt in one
-- place would therefore silently break anything that classified messages
-- by matching on that text.
--
-- This module closes that structurally: 'injectionMarker' is the ONLY
-- definition, the constants are defined in terms of it, and
-- 'classifyInjected' recognises the same values. Editing a prompt edits
-- the recogniser, and the two cannot drift.
--
-- The markers are deliberately machine-shaped prefixes a person does not
-- type. The one residual case — a human reproducing a marker verbatim —
-- costs a missed hit, never a leak.
module Seal.Agent.Injection
  ( Injection (..)
  , injectionMarker
  , classifyInjected
  , isHarnessAuthored
  , idleWakeText
  , checkpointOpenLine
  , checkpointCloseLine
    -- * Authorship
  , Author (..)
  , MessageContext (..)
  , classifyMessage
    -- * Internal
  , injectionMarkers
  ) where

import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.Text (Text)
import Data.Maybe (isJust)
import Data.Text qualified as T
import GHC.Generics (Generic)

import Seal.Providers.Class
  ( ContentBlock (..), Message (..), Role (..) )

-- ---------------------------------------------------------------------------
-- The markers
-- ---------------------------------------------------------------------------

-- | A synthetic user-role message the harness wrote.
data Injection
  = InContinuation
    -- ^ @StopMaxTokens@ auto-continuation prompt
    -- ('Seal.Agent.Loop.continuationPrompt').
  | InCompactionCheckpoint
    -- ^ Conversation-checkpoint summary inserted when older history is
    -- compacted ('Seal.Agent.ContextCompaction.checkpointMessage').
  | InCompletion
    -- ^ Subagent-completion notice ('Seal.ISA.Ops.Agent.completionMessage').
    -- Only the fixed prefix is matched; the rest of the header varies.
  | InSkillFollowUp
    -- ^ @/skill load@ follow-up prompt
    -- ('Seal.Command.Skill.skillLoadFollowUpText').
  | InIdleWake
    -- ^ The synthetic wake-up message ('Seal.Gateway.Send').
  | InPeerNotice
    -- ^ A handoff peer's status notice ('Seal.Agent.PeerNotice'): the
    -- originator is told its peer stopped thinking. Recognised by the whole
    -- first-line grammar, not a prefix — see 'classifyInjected'.
  deriving stock (Eq, Show, Generic)

-- | Every 'Injection', in a stable order. Exhaustive by construction: a new
-- constructor is a compile error here, which is the point — the round-trip
-- property cannot silently miss a case.
injectionMarkers :: [Injection]
injectionMarkers =
  [ InContinuation, InCompactionCheckpoint, InCompletion
  , InSkillFollowUp, InIdleWake, InPeerNotice ]

-- | The literal text the harness writes for each injection. This is the
-- single source of truth: the constants in the calling modules are defined
-- in terms of it, and 'classifyInjected' recognises it.
injectionMarker :: Injection -> Text
injectionMarker InContinuation =
  "[System: Your previous response was truncated by the output length \
  \limit. Continue exactly where you left off. Do not restart or repeat \
  \prior text. Finish the answer directly.]"
injectionMarker InCompactionCheckpoint =
  "[harness: conversation checkpoint \8212 0 messages summarized]\n"
    <> "(summary)\n"
    <> checkpointCloseLine
injectionMarker InCompletion = "[subagent "
injectionMarker InSkillFollowUp =
  "Skill loaded. Follow the instructions in the skill above."
injectionMarker InIdleWake = "[harness: idle wake]"
-- A complete synthetic header, not a bare prefix: the notice's header is
-- parameterised (session id, title, state), and the round-trip property
-- requires this literal to classify back to 'InPeerNotice'.
injectionMarker InPeerNotice = "[session x is waiting for input]"

-- | The closing line of a conversation checkpoint message. The message is
-- recognised only when it both starts with the opening marker and ends with
-- this line, so a human line that merely begins with the opening marker stays
-- human-authored.
checkpointCloseLine :: Text
checkpointCloseLine =
  "[harness: end conversation checkpoint \8212 continue from it above; \
  \do not repeat work it records as done.]"

checkpointOpenLine :: Text
checkpointOpenLine = "[harness: conversation checkpoint \8212 "

-- | Recognise an injected message by its marker.
--
-- Most markers are matched as prefixes ('InCompletion''s header has a
-- variable tail: @\"[subagent \" <> sid <> \" completed] status=…\"@).
-- 'InIdleWake''s marker is the entire message, so it is matched exactly —
-- which is why the wake text had to change from a bare @\".\"@: matching
-- @\".\"@ exactly would also hide a human who typed a single dot. A
-- checkpoint is recognised by its bracket at both ends.
classifyInjected :: Text -> Maybe Injection
classifyInjected t
  | t == injectionMarker InIdleWake = Just InIdleWake
  | checkpointOpenLine `T.isPrefixOf` t
  , checkpointCloseLine `T.isSuffixOf` t = Just InCompactionCheckpoint
  | peerNoticeHeader (firstLine t) = Just InPeerNotice
  | otherwise = case [ i | i <- injectionMarkers, matches i ] of
      (i : _) -> Just i
      []      -> Nothing
  where
    matches InIdleWake = False  -- exact-match only, handled above
    matches InCompactionCheckpoint = False  -- handled above
    matches InPeerNotice = False  -- whole-first-line grammar, handled above
    matches i          = injectionMarker i `T.isPrefixOf` t

-- | The first line of a message.
firstLine :: Text -> Text
firstLine = T.takeWhile (/= '\n')

-- | Does this line look like a handoff-peer notice header?
--
-- The grammar is @[session \<id\> \<rest\>\<state-word\>]@ where the state
-- word is one of the three the peer notice writes. A bare @[session @ prefix
-- would reclassify a human who pasted a notice back, so the whole line has to
-- match (the checkpoint's bracket-at-both-ends precedent).
peerNoticeHeader :: Text -> Bool
peerNoticeHeader line =
  case T.stripPrefix "[session " line of
    Nothing   -> False
    Just rest -> case T.breakOn " " rest of
      (sid, afterSid)
        | not (validSid sid) -> False
        -- per design §3: a valid id, then `"` (the quoted title) or a space
        -- (the agent name, or nothing), and the line ends with a state suffix
        | not (T.null afterSid) -> any (`T.isSuffixOf` line) stateSuffixes
        | otherwise -> False
  where
    stateSuffixes =
      [ " is waiting for input]"
      , " is waiting for an answer]"
      , " failed]"
      ]

-- | A session id's charset: non-empty, and all in @[A-Za-z0-9_-]@. A valid
-- 'Seal.Core.Types.SessionId' starts with a letter or digit (never a dot), so
-- this accepts every id the harness can write.
validSid :: Text -> Bool
validSid t = not (T.null t)
  && T.all (\c -> isAsciiUpper c || isAsciiLower c || isDigit c || c == '_' || c == '-') t

-- | Is this text one the harness wrote?
isHarnessAuthored :: Text -> Bool
isHarnessAuthored = isJust . classifyInjected

-- | The idle-wake message text. Named so 'Seal.Gateway.Send' stops using an
-- inline literal, and so it stays recognisable ('classifyInjected' matches
-- it exactly).
idleWakeText :: Text
idleWakeText = injectionMarker InIdleWake

-- ---------------------------------------------------------------------------
-- Authorship
-- ---------------------------------------------------------------------------

-- | Who authored a content block.
--
-- 'AuthorTool' and 'AuthorThinking' are unreachable by any 'from' filter
-- value: no caller can ask for "only tool output". They exist so a hit can
-- be rendered truthfully when a broad search matches tool or reasoning
-- content — without them every tool hit would have to be labelled @user@,
-- which would report a tool's output as the operator's own words.
data Author
  = AuthorUser
    -- ^ Text a human typed.
  | AuthorAssistant
    -- ^ The assistant's own prose.
  | AuthorHarness
    -- ^ A user-role message the harness injected. Display-only.
  | AuthorTool
    -- ^ A tool call or tool result block.
  | AuthorThinking
    -- ^ A model reasoning block.
  deriving stock (Eq, Show, Generic)

-- | Per-transcript context the classifier needs.
newtype MessageContext = MessageContext
  { mcFirstMessageHarness :: Bool
    -- ^ The transcript's first @User@-role message was authored by a
    -- /model/, not a person. True for a child (delegated) transcript, and
    -- for any session created by a channel that supplies the prompt
    -- itself: @AGENT_START action=handoff@ creates a top-level session
    -- (@smParent = Nothing@, @smChannel = "agent"@), and @CRON_MANAGE@
    -- runs a model-supplied prompt on @smChannel = "cron"@. Both would
    -- otherwise classify as human text.
  } deriving stock (Eq, Show)

-- | Classify a message's blocks.
--
-- Classification is /per block/, not per message: a user-role message can
-- carry both human text and a tool result, and treating it as a unit would
-- silently drop the human's words.
--
-- 'mcFirstMessageHarness' applies to the transcript's first user-role
-- message only; callers pass a context with 'mcFirstMessageHarness'
-- 'False' for every other message.
--
-- The flag exists because three kinds of prompt are chosen by a /model/
-- yet arrive as a bare 'CbText' on a 'User' message, with no marker to
-- recognise: a delegated child's goal ('ChildTask.ctGoal'), an
-- @AGENT_START action=handoff@ goal (a TOP-LEVEL session, so directory
-- nesting cannot identify it), and a @CRON_MANAGE@ prompt. Without this
-- flag they classify 'AuthorUser' and a search reports the model's
-- delegation wording as the operator's own words — the requirements'
-- DoD 2 failing outright.
classifyMessage :: MessageContext -> Message -> [(Author, ContentBlock)]
classifyMessage ctx msg =
  [ classifyBlock ctx (msgRole msg) b | b <- msgContent msg ]

-- | Classify one block given its message's role and context.
classifyBlock :: MessageContext -> Role -> ContentBlock -> (Author, ContentBlock)
classifyBlock ctx role block = (author, block)
  where
    author = case block of
      CbText t
        | role == Assistant            -> AuthorAssistant
        -- A model-authored first prompt is harness text, but only when it
        -- really is user-role text: an assistant reply is still the
        -- assistant's, and a tool block is still a tool block.
        | role == User
        , mcFirstMessageHarness ctx    -> AuthorHarness
        | isHarnessAuthored t          -> AuthorHarness
        | otherwise                    -> AuthorUser
      CbThinking _                     -> AuthorThinking
      CbToolUse{}                      -> AuthorTool
      CbToolResult{}                   -> AuthorTool
      -- An attachment is a block the person attached, so it follows its
      -- message's role: human-typed on a user message, the assistant's on a
      -- reply. It is NOT tool output — there is no tool call behind it — and
      -- it is not harness text: the file itself is user data. Classifying it
      -- as anything but the message's own author would either hide it from
      -- from=user or claim the model produced it.
      CbAttachment{} | role == Assistant -> AuthorAssistant
                     | otherwise         -> AuthorUser
