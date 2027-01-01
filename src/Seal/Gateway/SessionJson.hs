{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.SessionJson
  ( tabToJson
  , tabKindWire
  , statusWire
  , sessionWire
  , SessionExtras (..)
  , sessionInfoJson
  , sessionInfoJsonWithSnippet
  , resolveFallbackMachine
  ) where

import Data.Aeson (Value, object, (.=))
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Agent.Def.Types (agentDefIdText)
import Seal.Config.Machines
  ( MachineName, MachineRegistry (..), localMachineName, machineNameText
  , resolveRegistryForSecurity )
import Seal.Config.Paths (SealPaths, securityFilePath)
import Seal.Config.Security (loadSecurityConfig)
import Seal.Core.Types (sessionIdText)
import Seal.Gateway.Transcript
  (firstUserMessageSnippetFast, sessionEntryFactsFast, SessionEntryFacts (..), showIso)
import Seal.Handles.Tab (TabKind (..), tabIndexToInt)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Mark (SessionMark, markWire, readSessionMark)
import Seal.Session.Title (readOwnTitle)
import Seal.Tabs.Types (Tab (..), TabRef (..), TabStatus (..))

import Control.Applicative ((<|>))

data SessionExtras = SessionExtras
  { seMark     :: SessionMark
  , seOwnTitle :: Maybe Text
  } deriving stock (Eq, Show)

tabToJson :: Tab -> Value
tabToJson t = object
  [ "index" .= tabIndexToInt (tIndex t)
  , "kind" .= tabKindWire (tKind t)
  , "label" .= tLabel t
  , "status" .= statusWire (tKind t) (tStatus t)
  , "session_id" .= sessionWire (tRef t)
  , "ext_modified" .= False
  , "stale" .= False
  , "origin" .= (Nothing :: Maybe Text)
  , "attach_command" .= (Nothing :: Maybe Text)
  ]

tabKindWire :: TabKind -> Text
tabKindWire k = case k of
  KindHarness  -> "harness"
  KindProvider -> "session:provider"
  KindAi       -> "session:ai"
  KindShell    -> "shell"
  KindSsh      -> "shell:ssh"
  KindTmux     -> "tmux"

statusWire :: TabKind -> TabStatus -> Text
statusWire _ Dead = "exited"
statusWire KindHarness Live = "running"
statusWire _ Live = "idle"

sessionWire :: TabRef -> Maybe Text
sessionWire (BoundSession sid) = Just (sessionIdText sid)
sessionWire (BoundHarness _)   = Nothing

sessionInfoJson :: Maybe MachineName -> Maybe Text -> SessionEntryFacts -> SessionExtras -> SessionMeta -> Value
sessionInfoJson mFallback mSnippet facts ex m = object
  -- The machine is NEVER null (design §5.6): a legacy session that recorded
  -- none reports the machine it RESOLVES to. 'smMachine' is the raw record;
  -- when it is absent the caller-supplied fallback (the registry's default,
  -- else the implicit local) supplies the resolved name. Without a fallback
  -- (a caller with no registry, e.g. a unit test) "local" is the documented
  -- legacy value rather than a blank.
  [ "machine" .= maybe (maybe "local" machineNameText mFallback)
                       machineNameText (smMachine m)
  , "id" .= sessionIdText (smId m)
  , "agent" .= ( smAgentName m <|> (agentDefIdText <$> smAgent m) )
  , "runtime" .= ("session:" <> smProvider m)
  , "model" .= smModel m
  , "repoUrl" .= smRepoUrl m
  , "lastActive" .= maybe (smLastActive m) (max (smLastActive m)) (sefLastEntryAt facts)
  , "createdAt" .= smCreatedAt m
  , "description" .= smDescription m
  , "autoSummary" .= seOwnTitle ex
  , "firstMessageSnippet" .= mSnippet
  , "channel" .= smChannel m
  , "channelUserId" .= (Nothing :: Maybe Text)
  , "lastUserMessageAt" .= sefLastUserMessageAt facts
  , "lastEntryId" .= (fst <$> sefNewestEntry facts)
  , "lastEntryAt" .= (T.pack . showIso . snd <$> sefNewestEntry facts)
  -- Context occupancy of the most recent completed response (input+output),
  -- derived server-side from the whole session's entries.jsonl. Null when no
  -- response has reported usage. This is what the web status bar shows, so it
  -- must never be derived from a client's loaded chunk window.
  , "tokensUsed" .= sefTokensUsed facts
  , "tokensTotal" .= sefTokensTotal facts
  , "toolCalls" .= sefToolCalls facts
  , "sealFrontMatter" .= smSealFrontMatter m
  , "agentFile" .= (agentFileName <$ smSystemOverride m)
  , "branchedFrom" .= (sessionIdText <$> smBranchedFrom m)
  , "mark" .= markWire (seMark ex)
  ]
  where
    agentFileName = fromMaybe "agent file" (smAgentName m)

sessionInfoJsonWithSnippet :: Maybe MachineName -> SealPaths -> SessionMeta -> IO Value
sessionInfoJsonWithSnippet mFallback paths m = do
  mSnippet <- firstUserMessageSnippetFast paths (smId m)
  facts <- sessionEntryFactsFast paths (smId m)
  mark <- readSessionMark paths (smId m)
  mOwnTitle <- readOwnTitle paths (smId m)
  pure (sessionInfoJson mFallback mSnippet facts
          (SessionExtras mark mOwnTitle) m)

defaultMachineName :: MachineRegistry -> Maybe MachineName
defaultMachineName reg = case regDefault reg of
  Just d | Map.member d (regMachines reg) -> Just d
  _ -> if Map.member localMachineName (regMachines reg)
         then Just localMachineName
         else Nothing

-- | Resolve the display fallback ONCE per snapshot/request (never per
-- session). A missing or malformed config degrades to 'Nothing' — the sidebar
-- must never fail because the machine display could not be resolved.
resolveFallbackMachine :: SealPaths -> IO (Maybe MachineName)
resolveFallbackMachine paths = do
  eSec <- loadSecurityConfig (securityFilePath paths)
  case eSec of
    Left _ -> pure Nothing
    Right sec -> do
      eReg <- resolveRegistryForSecurity paths sec
      pure (either (const Nothing) defaultMachineName eReg)
