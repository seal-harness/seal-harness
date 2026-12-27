{-# LANGUAGE OverloadedStrings #-}
module Seal.Channel.Caps
  ( ChannelCaps(..)
  , AskPrompt(..)
  , opcodeCaps
  ) where

import Data.Aeson (Value)
import Data.Default (Default (..))
import Data.Map.Strict (Map)
import Data.Text (Text)

import Seal.Agent.ContextChoice (ChoiceAnswer (..))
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
  , ccResponseRestart :: IO ()
  -- ^ Called by the agent loop when a failed model call is retried and the
  -- new attempt starts. A channel that previews the reply being written
  -- (the web stream) drops the text the failed attempt streamed, so the
  -- person sees one answer rather than the dead attempt's text followed by
  -- the retry's. The response stays the same response (the transcript
  -- records one entry for the call, under the id 'ccResponseStart' gave).
  , ccContextChoice :: AskPrompt -> IO ChoiceAnswer
  -- ^ Ask the person what to do when a request would not fit the model's
  -- context window. 'ChoiceNoPerson' when nobody is present; 'ChoiceReply'
  -- with the person's raw answer otherwise ('' = no answer). The default
  -- answers 'ChoiceNoPerson' — fail closed: the loop's unattended branch
  -- FAILS THE TURN visibly, so a caps value that forgot to wire this can
  -- never quietly compact.
  , ccContextNotice :: Text -> IO ()
  -- ^ Persist one durable, session-visible sentence (the outcome of a
  -- context-window choice, or the every-turn warning). Default: no-op.
  , ccContextHandoff :: Text -> IO (Maybe Text)
  -- ^ Perform the automatic handoff for the candidate goal text. 'Just' the
  -- new session id on success, 'Nothing' on any failure. Default (fail
  -- closed): 'Nothing'.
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
    , ccResponseRestart = pure ()
    , ccContextChoice = \_ -> pure ChoiceNoPerson
    , ccContextNotice = \_ -> pure ()
    , ccContextHandoff = \_ -> pure Nothing
    }

-- | Neutralise the context-window capabilities on a caps value handed to an
-- opcode registry (or any non-loop caller): no opcode can ask the
-- context-window choice, write its notice, or perform its handoff.
opcodeCaps :: ChannelCaps -> ChannelCaps
opcodeCaps caps = caps
  { ccContextChoice = \_ -> pure ChoiceNoPerson
  , ccContextNotice = \_ -> pure ()
  , ccContextHandoff = \_ -> pure Nothing
  }
