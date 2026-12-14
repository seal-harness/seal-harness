{-# LANGUAGE OverloadedStrings #-}
-- | The on-disk session metadata record ('session.json'): the session's
-- selected provider label + model id (never a key), its channel of origin, the
-- bound agent definition (if any — set at init from @default_agent@), its
-- cloned repo, and timestamps. The 'FromJSON' is tolerant (missing 'channel'
-- defaults to @\"cli\"@, missing 'agent' defaults to 'Nothing') so
-- older/partial files still load.
--
-- Also home to the single reader for that file ('readSessionMeta') — a leaf
-- module, so every layer (the turn engine, the gateway, the delegation
-- worker, the opcodes) and the tests can load a session without import
-- cycles.
module Seal.Session.Meta
  ( SessionMeta (..)
  , MetaLookup (..)
  , readSessionMeta
  , readSessionMetaDetailed
  ) where

import Data.Aeson
  ( FromJSON (..), ToJSON (..), object, withObject, (.:), (.:?), (.!=), (.=) )
import Data.Aeson.Types (Parser)
import Data.Text (Text)
import Data.Time (UTCTime)
import System.Directory (doesFileExist)

import Seal.Agent.Def.Types (AgentDefId (..))
import Seal.Config.Machines (MachineName, localMachineName, machineNameText, mkMachineName)
import System.FilePath ((</>))

import Data.Text qualified as T

import Seal.Config.Paths
  ( SealPaths, SessionLocation (..), locateSession, sessionDir, sessionMetaPath )
import Seal.Core.Types (SessionId)
import Seal.Util.StrictIO (decodeFileStrict)

-- | The outcome of looking up a session's metadata.
--
-- 'MetaUnreadable' is distinct from 'MetaMissing' because the operator action
-- differs: a missing session means the spawn cannot be placed, whereas an
-- unreadable one means the file is corrupt and wants fixing. Collapsing both
-- into 'Nothing' is what made a corrupt @session.json@ indistinguishable from a
-- nonexistent session.
data MetaLookup
  = MetaFound SessionMeta
  | MetaMissing
    -- ^ No readable directory for this id, or one without a @session.json@
    -- (a phantom: a @mkdir@'d directory holding no session).
  | MetaUnreadable Text
    -- ^ A @session.json@ exists and did not decode.
  deriving stock (Eq, Show)

-- | Load a session's 'SessionMeta', locating its directory first.
--
-- 'sessionDir' is correct only for a top-level session; a nested child lives
-- under an ancestor's @agents/@ tree, so the meta is resolved with
-- 'locateSession'. Without this, @TurnEngine.resolveChild@ read @Nothing@ for
-- every nested parent and provider inheritance failed — the defect behind
-- session 20261213-194258-599.
--
-- The existence check is required: 'decodeFileStrict' reads with @sourceFile@,
-- which throws on a missing path.
readSessionMetaDetailed :: SealPaths -> SessionId -> IO MetaLookup
readSessionMetaDetailed paths sid = do
  let top = sessionMetaPath paths sid
  topExists <- doesFileExist top
  mDir <- if topExists
            then pure (Just (sessionDir paths sid))
            else do
              loc <- locateSession paths sid
              pure $ case loc of
                Located d      -> Just d
                NotFound       -> Nothing
                LookupFailed _ -> Nothing
  case mDir of
    Nothing -> pure MetaMissing
    Just d  -> do
      let mp = d </> "session.json"
      exists <- doesFileExist mp
      if not exists
        then pure MetaMissing              -- a directory, but no session in it
        else do
          m <- decodeFileStrict mp
          pure $ case m of
            Just meta -> MetaFound meta
            Nothing   -> MetaUnreadable (T.pack ("could not decode " <> mp))

-- | Load a session's 'SessionMeta'. 'Nothing' when the session does not exist
-- or its meta will not decode; use 'readSessionMetaDetailed' where the
-- distinction matters. Signature unchanged, so every existing caller works.
readSessionMeta :: SealPaths -> SessionId -> IO (Maybe SessionMeta)
readSessionMeta paths sid = do
  r <- readSessionMetaDetailed paths sid
  pure $ case r of
    MetaFound m -> Just m
    _           -> Nothing

data SessionMeta = SessionMeta
  { smId         :: SessionId
  , smProvider   :: Text      -- ^ Provider label, e.g. @\"anthropic\"@.
  , smModel      :: Text      -- ^ Model id, e.g. @\"claude-opus-4-8\"@.
  , smChannel    :: Text      -- ^ Channel that created the session, e.g. @\"cli\"@.
  , smParent     :: !(Maybe SessionId)
    -- ^ The session that spawned this session ('Nothing' for top-level
    -- sessions). Written by the delegation worker when a child transcript
    -- is created. Audit metadata only — the lineage guard uses the
    -- baked chain threaded through the spawn path, not this field.
  , smAgent      :: Maybe AgentDefId
    -- ^ The agent definition bound to this session at init (from
    -- @default_agent@ in @config.toml@). 'Nothing' means no agent is bound.
  , smSystemOverride :: Maybe Text
    -- ^ An ad-hoc system prompt supplied via the Session setup screen's
    -- \"Use a one-off agent file\" upload. When 'Just', 'plainTurn' prefers
    -- this over the bound agent's 'adSystem'. 'Nothing' means no override
    -- (the agent's prompt, if any, is used).
  , smAgentName :: Maybe Text
    -- ^ Display label for the session's active agent (shown in the
    -- sidebar / chat header as the @agent@ field of 'SessionInfo').
    -- Populated whenever the session has an effective agent — either the
    -- bound 'smAgent' (set to the agent def's id) or a one-off uploaded
    -- file (set to the file's frontmatter @id@, or the filename when the
    -- file has no frontmatter). 'Nothing' when no agent is active.
  , smDescription :: Maybe Text
    -- ^ A user-set display title for the session (the chat-header pencil).
    -- 'Nothing' means no explicit title; the UI then falls back to the
    -- auto-summary, first-message snippet, or agent name. Persisted to
    -- @session.json@ so it survives restarts and propagates to the
    -- sidebar (which reads the live session list, not a client-side
    -- override).
  , smSealFrontMatter :: Bool
    -- ^ Whether the harness injects its own front matter into the session's
    -- system prompt (the static behavioral guidance blocks, the auto-loaded
    -- @seal-usage@ skill, the codegraph skill, and the available-skills /
    -- available-agents catalogs). 'True' (the default) injects it;
    -- 'False' means the system prompt is the selected agent's prompt and
    -- nothing else. Set by the session-setup form's "Add Seal Harness
    -- front matter" toggle.
  , smRepoUrl :: Maybe Text
    -- ^ The URL of the repository cloned into the session's workdir via
    -- @SETUP_REPO@ (either agent-invoked or the web setup-repo endpoint).
    -- 'Nothing' when no repo has been cloned. Persisted to @session.json@
    -- so the sidebar can show the repo name without scanning the workdir.
  , smMachine :: Maybe MachineName
    -- ^ The execution machine this session runs on. 'Nothing' for a session
    -- created before this field existed, and for one that never chose — both
    -- resolve through @machines.toml@'s default at call time, which is why the
    -- decode is tolerant. Recorded so a resumed session keeps running where its
    -- work already is: a session whose machine has been deleted fails rather than
    -- silently moving (design §5.1).
  , smRepoBranch :: Maybe Text
    -- ^ The branch or tag requested for 'smRepoUrl' through @SETUP_REPO@'s
    -- optional @branch@ argument. 'Nothing' means the remote's default
    -- branch (the *request*, not a resolved ref -- no git query is made).
    -- Recorded so a later clone can repeat the same checkout: an
    -- @AGENT_MANAGE action=handoff@ session inherits both the repo and
    -- this branch from the session that handed off.
  , smBranchedFrom :: Maybe SessionId
    -- ^ The session this one was forked from: it started with a copy of
    -- that session's first messages. 'Nothing' for a session that was not
    -- forked. Only a link back; the original is never changed.
  , smCreatedAt  :: UTCTime
  , smLastActive :: UTCTime
  , smAgentChosen :: Bool
    -- ^ Whether the person chose this session's agent themselves: an agent,
    -- none at all, or a one-off agent file. A chosen agent is never replaced
    -- by a cloned repository's own @.agents\/agents.md@. 'False' for a session
    -- that still runs the agent it was given at creation (and for sessions
    -- written before this field existed).
  , smModelChosen :: Bool
    -- ^ Whether the person chose this session's provider and model
    -- themselves (when starting it, or later with @/model@). A model nobody
    -- chose follows the agent a cloned repository brings, when that agent
    -- names one Seal can use. 'False' for sessions written before this
    -- field existed.
  } deriving stock (Eq, Show)

instance ToJSON SessionMeta where
  toJSON m = object
    [ "id"          .= smId m
    , "provider"    .= smProvider m
    , "model"       .= smModel m
    , "channel"     .= smChannel m
    , "parent"      .= smParent m
    , "agent"       .= smAgent m
    , "system_override" .= smSystemOverride m
    , "agent_name"  .= smAgentName m
    , "description" .= smDescription m
    , "seal_front_matter" .= smSealFrontMatter m
    , "repo_url"    .= smRepoUrl m
    , "machine"     .= (machineNameText <$> smMachine m)
    , "repo_branch" .= smRepoBranch m
    , "branched_from" .= smBranchedFrom m
    , "created_at"  .= smCreatedAt m
    , "last_active" .= smLastActive m
    , "agent_chosen" .= smAgentChosen m
    , "model_chosen" .= smModelChosen m
    ]

instance FromJSON SessionMeta where
  parseJSON = withObject "SessionMeta" $ \o -> SessionMeta
    <$> o .:  "id"
    <*> o .:  "provider"
    <*> o .:  "model"
    <*> o .:? "channel" .!= "cli"
    <*> o .:? "parent"
    <*> o .:? "agent"
    <*> o .:? "system_override"
    <*> o .:? "agent_name"
    <*> o .:? "description"
    <*> o .:? "seal_front_matter" .!= True
    <*> o .:? "repo_url"
    -- Tolerant: pre-existing sessions have no machine, and unknown keys are
    -- ignored in both directions, so this is a pure addition to the format.
    -- `local` is reserved, so 'mkMachineName' refuses it; it is the
    -- registry's own constant instead, or a session recorded on local would
    -- read back as having no machine and follow the default.
    <*> fmap (>>= machineOf) (o .:? "machine" :: Parser (Maybe Text))
    <*> o .:? "repo_branch"
    <*> o .:? "branched_from"
    <*> o .:  "created_at"
    <*> o .:  "last_active"
    <*> o .:? "agent_chosen" .!= False
    <*> o .:? "model_chosen" .!= False
    where
      machineOf t
        | t == machineNameText localMachineName = Just localMachineName
        | otherwise = either (const Nothing) Just (mkMachineName t)
