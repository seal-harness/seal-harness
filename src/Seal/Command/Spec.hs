module Seal.Command.Spec
  ( CommandName(..)
  , CommandGroup(..)
  , Availability(..)
  , CommandAction(..)
  , CommandSpec(..)
  , Registry(..)
  , mkRegistry
  , lookupSpec
  , runCommandActionMaybe
  , commandAction
  ) where

import Control.Monad (void)
import Data.List (find)
import Data.Text (Text)
import qualified Data.Text as T
import Options.Applicative (ParserInfo)

import Seal.Channel.Caps (ChannelCaps)

newtype CommandName = CommandName Text
  deriving stock (Eq, Ord, Show)

data CommandGroup
  = GroupGeneral
  | GroupProvider
  | GroupSession
  | GroupModel
  | GroupVault
  | GroupSkills
  | GroupAgent
  | GroupTools
  | GroupRepos
  deriving stock (Eq, Ord, Show, Enum, Bounded)

data Availability
  = AlwaysAvailable
  | InteractiveOnly
  deriving stock (Eq, Show)

-- | The runnable action a successfully-parsed command performs on its channel.
-- Returns an optional follow-up turn text: 'Nothing' for commands that do not
-- trigger a turn (the vast majority); @'Just' t@ when the command wants the
-- agent loop to run a turn with text @t@ immediately after the command
-- completes (e.g. @\/skill load@ after writing the skill body to
-- @conversation.jsonl@). The follow-up turn is forked by each channel's
-- dispatch site so the channel loop continues reading input while the LLM
-- runs.
newtype CommandAction = CommandAction { runCommandAction :: ChannelCaps -> IO (Maybe Text) }

commandAction :: (ChannelCaps -> IO ()) -> CommandAction
commandAction act = CommandAction (\caps -> void (act caps) >> pure Nothing)

runCommandActionMaybe :: CommandAction -> ChannelCaps -> IO (Maybe Text)
runCommandActionMaybe = runCommandAction

data CommandSpec = CommandSpec
  { csName :: CommandName
  , csAliases :: [CommandName]
  , csGroup :: CommandGroup
  , csSynopsis :: Text
  , csParserInfo :: ParserInfo CommandAction
  , csAvailability :: Availability
  }

newtype Registry = Registry { registrySpecs :: [CommandSpec] }

mkRegistry :: [CommandSpec] -> Registry
mkRegistry = Registry

lookupSpec :: Registry -> CommandName -> Maybe CommandSpec
lookupSpec (Registry specs) (CommandName needle) =
  find matchesAny specs
  where
    lower = T.toCaseFold needle
    nameEq (CommandName n) = T.toCaseFold n == lower
    matchesAny spec = nameEq (csName spec) || any nameEq (csAliases spec)