{-# LANGUAGE OverloadedStrings #-}
module Seal.Core.Backends
  ( Backends (..)
  , newBackends
  ) where

import System.FilePath ((</>))

import Seal.Agent.Def.Backend qualified as Def
import Seal.Agent.Runtime.Delegation
  ( DelegationConfig, defaultDelegationConfig
  , SpawnPauseFlag, newSpawnPauseFlag
  , ParentActivity, newParentActivity )
import Seal.Agent.Runtime.Registry (AgentRuntime, newAgentRuntime)
import Seal.Agent.Runtime.RunRecord qualified as RunRecord
  ( RunRecordRegistry, newRunRecordRegistry )
import Seal.Config.Paths (SealPaths (..))
import Seal.Git.Repo (ConfigRepo)
import Seal.Memory.Embedding qualified as Emb
import Seal.Memory.Store qualified as Mem
import Seal.Skills.Backend qualified as Skill
import Seal.Cron.Store qualified as Cron
import Seal.ISA.Ops.Cron (CronFireDelegate)
import Seal.Session.Search qualified as Search
import System.Directory (findExecutable)

data Backends = Backends
  { bMemory    :: Mem.MemoryStore
  , bEmbedding :: Emb.EmbeddingBackend
  , bSessionSearch :: Search.SessionSearchBackend
  , bSkills    :: Skill.SkillBackend
  , bAgentDefs :: Def.AgentDefBackend
  , bRuntime   :: AgentRuntime
  , bRunRecords :: RunRecord.RunRecordRegistry
  , bDelegationConfig :: IO DelegationConfig
  , bSpawnPauseFlag :: SpawnPauseFlag
  , bParentActivity :: ParentActivity
  , bCronStore :: Cron.CronStore
  , bCronFire :: Maybe CronFireDelegate
  }

newBackends :: SealPaths -> ConfigRepo -> Emb.EmbeddingBackend -> IO Backends
newBackends paths repo embedding = do
  let skillsDir    = spConfig paths </> "skills"
      agentsDir    = spConfig paths </> "agents"
      memoryDir    = spHome paths </> "memory"
  rt          <- newAgentRuntime
  runRecords  <- RunRecord.newRunRecordRegistry
  pauseFlag   <- newSpawnPauseFlag
  parentAct   <- newParentActivity
  memStore    <- Mem.fileMemoryStore memoryDir
  skills      <- Skill.unionSkillBackend <$> Skill.markdownSkillBackend skillsDir repo
  agentDefs   <- Def.markdownAgentDefBackend agentsDir repo
  sessionSearch <- Search.resolveSessionSearchBackend embedding paths findExecutable
  cronStore   <- Cron.fileCronStore (spConfig paths </> "cron") repo
  pure (Backends
    { bMemory = memStore
    , bEmbedding = embedding
    , bSessionSearch = sessionSearch
    , bSkills = skills
    , bAgentDefs = agentDefs
    , bRuntime = rt
    , bRunRecords = runRecords
    , bDelegationConfig = pure defaultDelegationConfig
    , bSpawnPauseFlag = pauseFlag
    , bParentActivity = parentAct
    , bCronStore = cronStore
    , bCronFire = Nothing
    })
