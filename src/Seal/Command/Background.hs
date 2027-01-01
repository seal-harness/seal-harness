{-# LANGUAGE OverloadedStrings #-}
module Seal.Command.Background
  ( BgRunner(..)
  , backgroundCommandSpec
  , runBackground
  ) where

import Data.Text (Text)
import Data.Text qualified as T
import Options.Applicative
  ( Parser, ParserInfo, (<**>), header, help, helper, info, many, metavar
  , progDesc, strArgument )

import Seal.Channel.Caps (ChannelCaps (..))
import Seal.Command.Spec
  ( Availability (..), CommandAction (..), CommandGroup (..), commandAction
  , CommandName (..), CommandSpec (..) )

newtype BgRunner = BgRunner { runBg :: Text -> IO () }

backgroundCommandSpec :: BgRunner -> CommandSpec
backgroundCommandSpec runner = CommandSpec
  { csName         = CommandName "bg"
  , csAliases      = []
  , csGroup        = GroupGeneral
  , csSynopsis     = "Run a prompt in a fresh session and reply with the result"
  , csParserInfo   = bgParserInfo runner
  , csAvailability = AlwaysAvailable
  }

bgParserInfo :: BgRunner -> ParserInfo CommandAction
bgParserInfo runner =
  info (bgParser runner <**> helper)
    (  progDesc "Run a prompt in a fresh session and reply with the result"
    <> header "bg — run a prompt in a fresh background session"
    )

bgParser :: BgRunner -> Parser CommandAction
bgParser runner =
  runBackground runner . T.intercalate " " <$> many wordArg
  where
    wordArg = strArgument (metavar "PROMPT..." <> help "The prompt to run")

runBackground :: BgRunner -> Text -> CommandAction
runBackground runner prompt = commandAction $ \caps ->
  if T.null (T.strip prompt)
    then ccSend caps "usage: /bg <prompt>"
    else runBg runner prompt
