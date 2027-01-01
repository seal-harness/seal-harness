{-# LANGUAGE OverloadedStrings #-}
module Seal.Command.Help
  ( renderHelpIndex
  , renderHelpFor
  ) where

import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Options.Applicative
  ( ParserResult(..)
  , defaultPrefs
  , execParserPure
  , renderFailure
  )

import Seal.Command.Spec
  ( CommandGroup(..)
  , CommandName(..)
  , CommandSpec(..)
  , Registry(..)
  , csGroup
  , csName
  , csParserInfo
  , csSynopsis
  , lookupSpec
  , registrySpecs
  )

renderHelpIndex :: Registry -> Text
renderHelpIndex reg =
  T.unlines $
    [ "Available commands:"
    , ""
    , syntheticHelpLine
    , ""
    ]
    ++ concatMap renderGroup (Map.toAscList grouped)
  where
    specs   = registrySpecs reg
    grouped :: Map CommandGroup [CommandSpec]
    grouped =
      Map.fromListWith (flip (++))
        [(csGroup s, [s]) | s <- specs]

    syntheticHelpLine :: Text
    syntheticHelpLine =
      "  " <> T.justifyLeft colWidth ' ' "/help [command]"
           <> "Show this help, or detailed help for a command"

    renderGroup :: (CommandGroup, [CommandSpec]) -> [Text]
    renderGroup (grp, grpSpecs) =
      [ groupHeader grp ]
      ++ map renderSpec grpSpecs
      ++ [ "" ]

    groupHeader :: CommandGroup -> Text
    groupHeader GroupGeneral  = "General"
    groupHeader GroupProvider = "Providers"
    groupHeader GroupSession  = "Sessions"
    groupHeader GroupModel    = "Model"
    groupHeader GroupVault    = "Vault"
    groupHeader GroupSkills   = "Skills"
    groupHeader GroupAgent    = "Agents"
    groupHeader GroupTools    = "Tools"
    groupHeader GroupRepos    = "Repos"

    renderSpec :: CommandSpec -> Text
    renderSpec s =
      let CommandName n = csName s
          label         = "/" <> n
      in "  " <> T.justifyLeft colWidth ' ' label <> csSynopsis s

    colWidth :: Int
    colWidth = 18

renderHelpFor :: Registry -> CommandName -> Text
renderHelpFor reg name@(CommandName n) =
  case lookupSpec reg name of
    Nothing   -> "No such command: " <> n <> "\n"
    Just spec ->
      case execParserPure defaultPrefs (csParserInfo spec) ["--help"] of
        Failure f ->
          let (msg, _exitCode) = renderFailure f ("/" <> T.unpack n)
          in T.pack msg
        Success _           -> ""
        CompletionInvoked _ -> ""
