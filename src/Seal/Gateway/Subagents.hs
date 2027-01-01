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

subagentDepthCap :: Int
subagentDepthCap = 3

subagentCountCap :: Int
subagentCountCap = 200

data SubagentRow = SubagentRow
  { srRunAgent      :: !Text
  , srRunChild      :: !SessionId
  , srRunParent     :: !SessionId
  , srRunDepth      :: !Int
  , srRunState      :: !AgentState
  , srRunStartedAt  :: !UTCTime
  , srRunEndedAt    :: !(Maybe UTCTime)
  , srRunCause      :: !(Maybe Text)
  , srRunProvider   :: !(Maybe Text)
  , srRunModel      :: !(Maybe Text)
  , srRunActivity   :: !(Maybe Activity)
  , srRunTranscript :: !Bool
  } deriving stock (Eq, Show)

data SubagentList = SubagentList
  { slRows      :: ![SubagentRow]
  , slTruncated :: !Bool
  } deriving stock (Eq, Show)

subagentRows :: SealPaths -> SessionId -> IO [SubagentRow]
subagentRows paths root = slRows <$> subagentListing paths root

subagentListing :: SealPaths -> SessionId -> IO SubagentList
subagentListing paths root = go 1 [root] []
  where
    go depth frontier acc
      | length acc >= subagentCountCap = pure (cut True acc)
      | depth > subagentDepthCap       = pure (cut (not (null frontier)) acc)
      | null frontier                  = pure (cut False acc)
      | otherwise = do
          level <- concat <$> mapM (childRows depth) frontier
          if null level
            then pure (cut False acc)
            else go (depth + 1) (map srRunChild level) (reverse level ++ acc)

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
  pure (fromRight Nothing e)

childDirUnder :: FilePath -> SessionId -> FilePath
childDirUnder parentDir child =
  parentDir </> "agents" </> T.unpack (sessionIdText child)

anyTranscriptIn :: FilePath -> IO Bool
anyTranscriptIn dir = do
  conv <- doesFileExist (dir </> "conversation.jsonl")
  legacy <- doesFileExist (dir </> "transcript.jsonl")
  pure (conv || legacy)
