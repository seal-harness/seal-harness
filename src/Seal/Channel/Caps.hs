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

data AskPrompt = AskPrompt
  { apQuestion :: !Text
  , apOptions  :: ![QuestionOption]
  , apKind     :: !AskKind
  }

data ChannelCaps = ChannelCaps
  { ccSend         :: Text -> IO ()
  , ccPrompt       :: AskPrompt -> IO Text
  , ccPromptSecret :: Text -> IO Text
  , ccStreaming    :: Bool
  , ccShowHuman    :: Text -> IO ()
  , ccResponseStart :: IO (Map Text Value)
  , ccResponseRestart :: IO ()
  , ccContextChoice :: AskPrompt -> IO ChoiceAnswer
  , ccContextNotice :: Text -> IO ()
  , ccContextHandoff :: Text -> IO (Maybe Text)
  }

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

opcodeCaps :: ChannelCaps -> ChannelCaps
opcodeCaps caps = caps
  { ccContextChoice = \_ -> pure ChoiceNoPerson
  , ccContextNotice = \_ -> pure ()
  , ccContextHandoff = \_ -> pure Nothing
  }
