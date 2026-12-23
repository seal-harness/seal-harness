{-# LANGUAGE OverloadedStrings #-}
module Seal.Channel.Caps
  ( ChannelCaps(..)
  , AskPrompt(..)
  , TruncationDecision(..)
  , opcodeCaps
  ) where

import Data.Aeson (Value)
import Data.Default (Default (..))
import Data.Map.Strict (Map)
import Data.Text (Text)

import Seal.Handles.AskReply (AskKind (..), QuestionOption (..))

-- | A structured prompt for 'ccPrompt': the question text plus the offered
-- 'QuestionOption's (empty for open-ended questions and the confirmation
-- gate). Channels render the options in the richest way their transport
-- supports (web: buttons + "Other" textarea; Signal/CLI: numbered list;
-- Telegram: inline keyboard) and return the human's chosen text.
-- 'apKind' tells the channel implementation what it is prompting for: the
-- confirmation gate ('AkGate') or a human question ('AkAskHuman') — the
-- web routes gate prompts through the gate ask machinery (scope-word
-- answers, truthful cancel/timeout sentinels) and ASK_HUMAN prompts
-- through the plain ask store.
data AskPrompt = AskPrompt
  { apQuestion :: !Text
  , apOptions  :: ![QuestionOption]
  , apKind     :: !AskKind
  }

-- | What happened when the loop asked for approval to drop older messages.
data TruncationDecision
  = TruncationApproved
  | TruncationDeclined
  | TruncationUnattended
  deriving stock (Eq, Show)

-- | A channel's interaction capabilities as a record of IO functions
-- (house style: no type class; callers receive the handle and call fields
-- directly). Web deferral of prompts is a later phase; the CLI TUI
-- is always interactive.
data ChannelCaps = ChannelCaps
  { ccSend         :: Text -> IO ()   -- ^ Emit one line to the user
  , ccPrompt       :: AskPrompt -> IO Text -- ^ Visible prompt; returns typed line
  , ccPromptSecret :: Text -> IO Text -- ^ Hidden (no-echo) prompt
  , ccStreaming    :: Bool
  -- ^ Whether the channel wants per-delta sends during streaming (CLI,
  -- web). When 'False' (Telegram, Signal), the loop skips per-delta
  -- 'ccSend' and sends the accumulated text once at the end via the
  -- normal stop path — avoiding a flood of per-token messages.
  , ccShowHuman    :: Text -> IO ()
  -- ^ Display a message to the human operator, guaranteed to be shown
  -- regardless of channel-specific verbosity settings or streaming
  -- suppression. Unlike 'ccSend' (which may be subject to future
  -- verbosity / intermediate-output suppression in chat channels), this
  -- is the SHOW_HUMAN contract: the message WILL reach the user. Web
  -- channels can leave this as a no-op (the message surfaces via the
  -- transcript + ToolCallBlock rendering); chat channels wire it to
  -- their 'chSend'.
  , ccResponseStart :: IO (Map Text Value)
  -- ^ Called by the agent loop before each model call. A channel that
  -- previews the reply being written (the web stream) starts that preview
  -- afresh here, so a turn's second reply doesn't repeat the first. It
  -- returns the keys the loop records on that response's transcript entry
  -- (the web stream's response id and turn id), so the preview and the
  -- saved reply can be matched.
  , ccTruncationApproval :: AskPrompt -> IO TruncationDecision
  -- ^ Ask the person whether this request may drop older messages. Defaults
  -- to 'TruncationUnattended' (fail closed: never truncate without a person).
  , ccRecordTruncationOutcome :: TruncationDecision -> IO ()
  -- ^ Persist the fixed outcome line as a durable, session-visible notice.
  -- Default raises: an unwired recorder must not let a truncation happen
  -- without a visible record.
  , ccResponseRestart :: IO ()
  -- ^ Called by the agent loop when a failed model call is retried and the
  -- new attempt starts. A channel that previews the reply being written
  -- (the web stream) drops the text the failed attempt streamed, so the
  -- person sees one answer rather than the dead attempt's text followed by
  -- the retry's. The response stays the same response (the transcript
  -- records one entry for the call, under the id 'ccResponseStart' gave).
  }

-- | The default 'ChannelCaps': all IO actions are no-ops and streaming is
-- enabled. Production callers override at least @ccSend@, @ccPrompt@, and
-- @ccPromptSecret@; test callers often override only @ccSend@. The
-- @ccStreaming@ default is 'True' (matching the CLI and web channels, where
-- per-delta sends are desired or harmless).
instance Default ChannelCaps where
  def = ChannelCaps
    { ccSend         = \_ -> pure ()
    , ccPrompt       = \_ -> pure ""
    , ccPromptSecret = \_ -> pure ""
    , ccStreaming    = True
    , ccShowHuman    = \_ -> pure ()
    , ccResponseStart = pure mempty
    , ccTruncationApproval = \_ -> pure TruncationUnattended
    , ccRecordTruncationOutcome = \_ ->
        ioError (userError "ccRecordTruncationOutcome is not wired")
    , ccResponseRestart = pure ()
    }

-- | Neutralise the truncation capabilities on a caps value handed to an
-- opcode registry (or any non-loop caller): no opcode can prompt for
-- truncation or write a truncation notice.
opcodeCaps :: ChannelCaps -> ChannelCaps
opcodeCaps caps = caps
  { ccTruncationApproval = \_ -> pure TruncationUnattended
  , ccRecordTruncationOutcome = \_ -> pure ()
  }
