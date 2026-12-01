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
  ) where

import Data.Aeson (Value, object, (.=))
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Agent.Def.Types (agentDefIdText)
import Seal.Config.Paths (SealPaths)
import Seal.Core.Types (sessionIdText)
import Seal.Gateway.Transcript
  (firstUserMessageSnippetFast, sessionEntryFactsFast, SessionEntryFacts (..), showIso)
import Seal.Handles.Tab (TabKind (..), tabIndexToInt)
import Seal.Session.Meta (SessionMeta (..))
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
sessionInfoJson :: Maybe Text -> SessionEntryFacts -> SessionMeta -> Value
sessionInfoJson mSnippet facts m = object
  [ "id" .= sessionIdText (smId m)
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
  , "sealFrontMatter" .= smSealFrontMatter m
  -- The session this one was forked from; null when it wasn't forked.
  , "branchedFrom" .= (sessionIdText <$> smBranchedFrom m)
  ]

-- | Build the 'SessionInfo' JSON for a session, reading the first user
-- message snippet, the last user-message timestamp, and the session's token
-- usage from the transcript. The timestamp gives the session a default title /
-- sidebar sort order before the user sets an explicit description; the token
-- usage backs the web status bar.
--
-- The timestamp and token usage come from a SINGLE parse of @entries.jsonl@
-- ('sessionEntryFactsFast'), so adding the token count does not add a read of
-- that file to this per-session hot path.
sessionInfoJsonWithSnippet :: SealPaths -> SessionMeta -> IO Value
sessionInfoJsonWithSnippet paths m = do
  mSnippet <- firstUserMessageSnippetFast paths (smId m)
  facts <- sessionEntryFactsFast paths (smId m)
  pure (sessionInfoJson mSnippet facts m)
