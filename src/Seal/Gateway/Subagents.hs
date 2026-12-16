{-# LANGUAGE OverloadedStrings #-}
-- | The sub-agents a session started, as the panel reads them.
--
-- A parent's children are discovered from disk — each child's @agent.json@
-- lives beside its own transcript — rather than from the in-memory registry.
-- The registry is empty after a gateway restart, and a run that finished
-- yesterday must still be listed.
--
-- The walk is deliberately bounded. It is driven by a GET a client can repeat,
-- so neither depth nor count may be unbounded: a pathological tree must not
-- turn one request into an arbitrarily large read. Both bounds are constants
-- here rather than @max_spawn_depth@ — that is a spawn-time check, and the tree
-- on disk may already exceed it (the cap changed, or a config was edited).
module Seal.Gateway.Subagents
  ( SubagentRow (..)
  , SubagentList (..)
  , subagentRows
  , subagentListing
  , subagentDepthCap
  , subagentCountCap
  ) where

import Control.Exception (SomeException, try)
import Control.Monad (filterM, forM)
import Data.List (sortOn)
import Data.Either (fromRight)
import Data.Maybe (catMaybes, mapMaybe)
import Data.Ord (Down (..))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime)
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory)
import System.FilePath ((</>))

import Katip (Severity (..), ls)

import Seal.Agent.Runtime.AgentRecord
  ( Activity (..), AgentRecord (..), AgentState (..), readAgentRecord )
import Seal.Config.Paths (SealPaths, SessionLocation (..), locateSession)
import Seal.Core.Types (SessionId, mkSessionId, sessionIdText)
import Seal.Logging.Global (globalLogIO)

-- | How deep the walk goes below the session it was asked about: a child is
-- depth 1, a grandchild depth 2. Three is where delegation stops spawning, but
-- this bounds the READ, which is a separate question from what spawning allows.
subagentDepthCap :: Int
subagentDepthCap = 3

-- | How many rows one response may carry.
subagentCountCap :: Int
subagentCountCap = 200

-- | One row of the panel.
--
-- Every field is one the requirements list for a row, or one the frontend needs
-- to address it. @steps@ and per-row token counts are absent on purpose:
-- nothing persists a step count, and the requirements ask for those only on the
-- child's own page, which computes them on load from the child's
-- @entries.jsonl@.
data SubagentRow = SubagentRow
  { srRunAgent      :: !Text
    -- ^ the agent-def id this run was spawned from
  , srRunChild      :: !SessionId
  , srRunParent     :: !SessionId
  , srRunDepth      :: !Int
  , srRunState      :: !AgentState
  , srRunStartedAt  :: !UTCTime
  , srRunEndedAt    :: !(Maybe UTCTime)
  , srRunCause      :: !(Maybe Text)
  , srRunProvider   :: !(Maybe Text)
    -- ^ what it ran on: known from spawn onward, and what a failed row must
    -- name so a person can act on it
  , srRunModel      :: !(Maybe Text)
  , srRunActivity   :: !(Maybe Activity)
  , srRunTranscript :: !Bool
    -- ^ whether the child's transcript is still on disk. A row whose transcript
    -- is gone is still listed: it ran, and its absence is information.
  } deriving stock (Eq, Show)

-- | The rows plus whether the walk hit a bound. A client must be told when it
-- is seeing a truncated list, or a missing agent looks like an agent that never
-- ran.
data SubagentList = SubagentList
  { slRows      :: ![SubagentRow]
  , slTruncated :: !Bool
    -- ^ a bound stopped the walk before the tree was exhausted
  } deriving stock (Eq, Show)

-- | Every descendant of @sid@, grouped by depth (shallowest first) and, within
-- a depth, most recently started first.
--
-- The shape is depth-grouped because the panel nests a child under the agent
-- that started it, and a parent always sorts before its own children. Use
-- 'subagentRows' when the truncation flag is not needed.
subagentRows :: SealPaths -> SessionId -> IO [SubagentRow]
subagentRows paths root = slRows <$> subagentListing paths root

-- | The walk, reporting whether a bound stopped it.
subagentListing :: SealPaths -> SessionId -> IO SubagentList
subagentListing paths root = go 1 [root] []
  where
    -- Bounded twice: by depth (the loop cannot run deeper than the cap) and by
    -- count (once enough rows are gathered, the walk stops rather than reading
    -- the rest of the tree). The count check is on the accumulated total, not
    -- per level, so a wide tree cannot overshoot.
    go depth frontier acc
      | length acc >= subagentCountCap = pure (cut True acc)
      | depth > subagentDepthCap       = pure (cut (not (null frontier)) acc)
      | null frontier                  = pure (cut False acc)
      | otherwise = do
          level <- concat <$> mapM (childRows depth) frontier
          if null level
            then pure (cut False acc)
            else go (depth + 1) (map srRunChild level) (reverse level ++ acc)

    -- The walk stops as soon as it HAS enough; this is the belt-and-braces cut
    -- for the level that took it past the cap. Either way the flag records that
    -- the client is not seeing the whole tree.
    cut stopped acc = SubagentList
      { slRows      = take subagentCountCap (reverse acc)
      , slTruncated = stopped || length acc > subagentCountCap
      }

    childRows depth parent = do
      mParentDir <- parentDirOf parent
      case mParentDir of
        Nothing -> pure []
        Just pdir -> do
          childSids <- childSessionsIn pdir
          rows <- forM childSids $ \childSid -> do
            mRec <- readAgentRecordSafe pdir childSid
            case mRec of
              Nothing -> pure Nothing
              Just rec -> do
                -- The child dir is directly under the parent's, so it is
                -- derived, not re-located: locating per child would scan the
                -- whole sessions tree once per row.
                hasTranscript <- anyTranscriptIn (childDirUnder pdir childSid)
                pure (Just SubagentRow
                  { srRunAgent      = arAgent rec
                  , srRunChild      = childSid
                  , srRunParent     = parent
                  , srRunDepth      = depth
                  , srRunState      = arState rec
                  , srRunStartedAt  = arStartedAt rec
                  , srRunEndedAt    = arEndedAt rec
                  , srRunCause      = arCause rec
                  , srRunProvider   = arProvider rec
                  , srRunModel      = arModel rec
                  , srRunActivity   = arActivity rec
                  , srRunTranscript = hasTranscript
                  })
          pure (sortOn (Down . srRunStartedAt) (catMaybes rows))

    parentDirOf sid = do
      loc <- locateSession paths sid
      pure $ case loc of
        Located d -> Just d
        _         -> Nothing

-- | The child session ids directly under a parent's @agents\/@ dir.
--
-- The parent's directory is resolved ONCE by 'locateSession' in the caller and
-- passed in, so this is one @listDirectory@ per parent rather than one tree
-- scan per child. Directory names are re-validated with 'mkSessionId', so no raw
-- text from the filesystem reaches a path.
childSessionsIn :: FilePath -> IO [SessionId]
childSessionsIn parentDir = do
  let agentsDir = parentDir </> "agents"
  exists <- doesDirectoryExist agentsDir
  if not exists
    then pure []
    else do
      eEntries <- try (listDirectory agentsDir) :: IO (Either SomeException [FilePath])
      case eEntries of
        Left e -> do
          globalLogIO WarningS (ls ("[subagents] listing " <> T.pack agentsDir <> " failed: " <> T.pack (show e)))
          pure []
        Right entries -> do
          let kids = mapMaybe (either (const Nothing) Just . mkSessionId . T.pack) entries
          filterM (doesDirectoryExist . childDirUnder parentDir) kids

-- | Read a child's @agent.json@, tolerating a missing or corrupt one.
--
-- A corrupt record must not fail the whole list, and the @agents\/@ dir may hold
-- a directory from a spawn that never reached the point of writing one — the
-- provider-resolution failure path creates the dir first. Neither is an error
-- worth surfacing per row.
readAgentRecordSafe :: FilePath -> SessionId -> IO (Maybe AgentRecord)
readAgentRecordSafe parentDir child = do
  e <- try (readAgentRecord (childDirUnder parentDir child))
         :: IO (Either SomeException (Maybe AgentRecord))
  -- A throw and an absent record both mean no row.
  pure (fromRight Nothing e)

-- | A child's directory, given its parent's REAL directory.
childDirUnder :: FilePath -> SessionId -> FilePath
childDirUnder parentDir child =
  parentDir </> "agents" </> T.unpack (sessionIdText child)

-- | Either transcript file counts: a child running the current writer has
-- @conversation.jsonl@, an older one may have only the legacy file.
anyTranscriptIn :: FilePath -> IO Bool
anyTranscriptIn dir = do
  conv <- doesFileExist (dir </> "conversation.jsonl")
  legacy <- doesFileExist (dir </> "transcript.jsonl")
  pure (conv || legacy)
