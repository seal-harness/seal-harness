{-# LANGUAGE OverloadedStrings #-}
-- | The JSON encoders for tabs and sessions, shared between
-- 'Seal.Gateway.API' (the REST endpoints) and 'Seal.Gateway.ListsSnapshot'
-- (the WS @lists@ frame + the @GET /api/lists@ body). Lives one level below
-- 'Seal.Gateway.API' so 'Seal.Gateway.ListsSnapshot' can import these
-- without creating a source-level module cycle with 'Seal.Gateway.API'
-- (which imports 'Seal.Gateway.ListsSnapshot' for the /api/lists route).
module Seal.Gateway.SessionJson
  ( tabToJson
  , tabKindWire
  , statusWire
  , sessionWire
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
import Seal.Tabs.Types (Tab (..), TabRef (..), TabStatus (..))

import Control.Applicative ((<|>))

-- | One tab as JSON (the widened TabInfoWire shape the frontend expects).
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

-- | Map a 'TabKind' to the frontend's wire vocab.
tabKindWire :: TabKind -> Text
tabKindWire k = case k of
  KindHarness  -> "harness"
  KindProvider -> "session:provider"
  KindAi       -> "session:ai"
  KindShell    -> "shell"
  KindSsh      -> "shell:ssh"
  KindTmux     -> "tmux"

-- | Map ('TabKind', 'TabStatus') to the frontend's status vocab.
statusWire :: TabKind -> TabStatus -> Text
statusWire _ Dead = "exited"
statusWire KindHarness Live = "running"
statusWire _ Live = "idle"

-- | Derive the @session_id@ wire field from a 'TabRef'.
sessionWire :: TabRef -> Maybe Text
sessionWire (BoundSession sid) = Just (sessionIdText sid)
sessionWire (BoundHarness _)   = Nothing

-- | Map a 'SessionMeta' to the frontend's 'SessionInfo' JSON shape
-- (camelCase). The on-disk 'SessionMeta' uses snake_case; the gateway maps
-- to the frontend's shape without changing 'SessionMeta's instance.
-- @description@ is the user-set title (persisted via @PUT
-- /api/sessions/:id/description@); @autoSummary@ and @channelUserId@ are
-- fields the backend doesn't track yet and are returned as @null@.
-- @firstMessageSnippet@ is derived from the session's transcript (the
-- first user message), so a session has a readable title before the user
-- sets an explicit description.
--
-- @agent@ is the display label for the session's active agent (used by
-- the sidebar / chat header). It prefers 'smAgentName' (set whenever an
-- agent is effective — either a bound 'smAgent' or a one-off uploaded
-- file's frontmatter id), falling back to 'smAgent'\'s id for
-- backwards-compat with old session.json files that predate smAgentName.
sessionInfoJson :: Maybe MachineName -> Maybe Text -> SessionEntryFacts -> SessionMark -> SessionMeta -> Value
sessionInfoJson mFallback mSnippet facts mark m = object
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
  -- When the session last did something: its newest entry, or the
  -- session.json time when that is later (a session with no entries yet).
  , "lastActive" .= maybe (smLastActive m) (max (smLastActive m)) (sefLastEntryAt facts)
  , "createdAt" .= smCreatedAt m
  , "description" .= smDescription m
  , "autoSummary" .= (Nothing :: Maybe Text)
  , "firstMessageSnippet" .= mSnippet
  , "channel" .= smChannel m
  , "channelUserId" .= (Nothing :: Maybe Text)
  , "lastUserMessageAt" .= sefLastUserMessageAt facts
  -- The newest message entry (request, response or turn failure): its id as
  -- the transcript names it, and its time. Null for a session with none.
  , "lastEntryId" .= (fst <$> sefNewestEntry facts)
  , "lastEntryAt" .= (T.pack . showIso . snd <$> sefNewestEntry facts)
  -- Context occupancy of the most recent completed response (input+output),
  -- derived server-side from the whole session's entries.jsonl. Null when no
  -- response has reported usage. This is what the web status bar shows, so it
  -- must never be derived from a client's loaded chunk window.
  , "tokensUsed" .= sefTokensUsed facts
  -- Every response's input+output summed over the whole session; null when
  -- no response reported usage.
  , "tokensTotal" .= sefTokensTotal facts
  -- The session's tool calls: how many succeeded and how many failed, summed
  -- over the whole session. Null when no entry recorded a tally (a session
  -- from before the tally existed, or one that has run no tool).
  , "toolCalls" .= sefToolCalls facts
  , "sealFrontMatter" .= smSealFrontMatter m
  -- The name of the one-off agent file the session uses instead of an
  -- agent; null when it uses none. (The file's text stays on the server.)
  , "agentFile" .= (agentFileName <$ smSystemOverride m)
  -- The session this one was forked from; null when it wasn't forked.
  , "branchedFrom" .= (sessionIdText <$> smBranchedFrom m)
  -- The session's mark: `active`, `on_hold`, `done` or `abandoned`. Rides on
  -- each session object, so it reaches `lists`, GET /api/lists and
  -- GET /api/sessions with no new snapshot key. Passed in rather than read
  -- here so this JSON builder stays pure and directly testable.
  , "mark" .= markWire mark
  ]
  where
    agentFileName = fromMaybe "agent file" (smAgentName m)

-- | Build the 'SessionInfo' JSON for a session, reading the first user
-- message snippet, the last user-message timestamp, and the session's token
-- usage from the transcript. The timestamp gives the session a default title /
-- sidebar sort order before the user sets an explicit description; the token
-- usage backs the web status bar.
--
-- The timestamp and token usage come from a SINGLE parse of @entries.jsonl@
-- ('sessionEntryFactsFast'), so adding the token count does not add a read of
-- that file to this per-session hot path.
sessionInfoJsonWithSnippet :: Maybe MachineName -> SealPaths -> SessionMeta -> IO Value
sessionInfoJsonWithSnippet mFallback paths m = do
  mSnippet <- firstUserMessageSnippetFast paths (smId m)
  facts <- sessionEntryFactsFast paths (smId m)
  -- One extra small read per session, on a path that already reads
  -- conversation.jsonl and entries.jsonl (design §1a).
  mark <- readSessionMark paths (smId m)
  pure (sessionInfoJson mFallback mSnippet facts mark m)

-- | The machine a session that recorded none resolves to: the registry's
-- default, else the implicit @local@ when permitted. 'Nothing' when the
-- install has no selectable machine at all.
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
