{-# LANGUAGE OverloadedStrings #-}
module Seal.Command.Session
  ( sessionCommandSpec
  , renderSessionLine
  , renderSessionInfo
  ) where

import Data.Text (Text)
import Data.Text qualified as T
import Options.Applicative

import Seal.Agent.Def.Types (agentDefIdText)
import Seal.Channel.Caps (ChannelCaps (..))
import Seal.Command.Spec
  ( Availability (..), CommandAction (..), CommandGroup (..), commandAction
  , CommandName (..), CommandSpec (..) )
import Seal.Core.Types (SessionId, sessionIdText)
import Seal.Gateway.Transcript (firstUserMessageSnippet)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (SessionRuntime (..), listSessions)
import Data.IORef (readIORef)

sessionCommandSpec :: SessionRuntime -> CommandSpec
sessionCommandSpec sr = CommandSpec
  { csName         = CommandName "session"
  , csAliases      = []
  , csGroup        = GroupSession
  , csSynopsis     = "List sessions and show the active one"
  , csParserInfo   = sessionParserInfo sr
  , csAvailability = InteractiveOnly
  }

sessionParserInfo :: SessionRuntime -> ParserInfo CommandAction
sessionParserInfo sr =
  info (sessionParser sr <**> helper)
    (  progDesc "Inspect chat sessions"
    <> header   "session — list sessions and show the active one"
    )

sessionParser :: SessionRuntime -> Parser CommandAction
sessionParser sr = hsubparser
  (  command "list"
       (info (pure (listCmd sr)) (progDesc "List all sessions (newest first)"))
  <> command "info"
       (info (pure (infoCmd sr)) (progDesc "Show the active session's details"))
  <> metavar "COMMAND"
  )

listCmd :: SessionRuntime -> CommandAction
listCmd sr = commandAction $ \caps -> do
  active <- readIORef (srActive sr)
  metas  <- listSessions (srPaths sr)
  if null metas
    then ccSend caps "no sessions yet"
    else do
      snippets <- mapM (firstUserMessageSnippet (srPaths sr) . smId) metas
      mapM_ (ccSend caps . uncurry (renderSessionLine (smId active)))
            (zip snippets metas)

infoCmd :: SessionRuntime -> CommandAction
infoCmd sr = commandAction $ \caps -> do
  active <- readIORef (srActive sr)
  mapM_ (ccSend caps) (renderSessionInfo active)

renderSessionLine :: SessionId -> Maybe Text -> SessionMeta -> Text
renderSessionLine active mSnippet m =
  let mark = if smId m == active then "  (active)" else ""
      agentLabel = case (smAgentName m, smAgent m) of
        (Just name, _)   -> name
        (Nothing, Just a) -> agentDefIdText a
        (Nothing, Nothing) -> ""
      agentPart = if T.null agentLabel then "" else "  " <> agentLabel
      snippetPart = case mSnippet of
        Just s  -> "  " <> s
        Nothing -> ""
  in sessionIdText (smId m)
       <> "  " <> smProvider m <> "/" <> smModel m
       <> agentPart
       <> snippetPart
       <> mark

renderSessionInfo :: SessionMeta -> [Text]
renderSessionInfo m =
  [ "id:          " <> sessionIdText (smId m)
  , "provider:    " <> smProvider m
  , "model:       " <> smModel m
  , "channel:     " <> smChannel m
  , "agent:       " <> maybe "(none)" agentDefIdText (smAgent m)
  , "created:     " <> T.pack (show (smCreatedAt m))
  , "last active: " <> T.pack (show (smLastActive m))
  ]
