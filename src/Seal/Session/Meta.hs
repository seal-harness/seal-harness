{-# LANGUAGE OverloadedStrings #-}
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
import System.FilePath ((</>))

import Seal.Agent.Def.Types (AgentDefId (..))
import Seal.Config.Machines (MachineName, localMachineName, machineNameText, mkMachineName)

import Data.Text qualified as T

import Seal.Config.Paths
  ( SealPaths, SessionLocation (..), locateSession, sessionDir, sessionMetaPath )
import Seal.Core.Types (SessionId)
import Seal.Util.StrictIO (decodeFileStrict)

data MetaLookup
  = MetaFound SessionMeta
  | MetaMissing
  | MetaUnreadable Text
  deriving stock (Eq, Show)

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
        then pure MetaMissing
        else do
          m <- decodeFileStrict mp
          pure $ case m of
            Just meta -> MetaFound meta
            Nothing   -> MetaUnreadable (T.pack ("could not decode " <> mp))

readSessionMeta :: SealPaths -> SessionId -> IO (Maybe SessionMeta)
readSessionMeta paths sid = do
  r <- readSessionMetaDetailed paths sid
  pure $ case r of
    MetaFound m -> Just m
    _           -> Nothing

data SessionMeta = SessionMeta
  { smId         :: SessionId
  , smProvider   :: Text
  , smModel      :: Text
  , smChannel    :: Text
  , smParent     :: !(Maybe SessionId)
  , smAgent      :: Maybe AgentDefId
  , smSystemOverride :: Maybe Text
  , smAgentName :: Maybe Text
  , smDescription :: Maybe Text
  , smSealFrontMatter :: Bool
  , smRepoUrl :: Maybe Text
  , smMachine :: Maybe MachineName
  , smRepoBranch :: Maybe Text
  , smBranchedFrom :: Maybe SessionId
  , smCreatedAt  :: UTCTime
  , smLastActive :: UTCTime
  , smAgentChosen :: Bool
  , smModelChosen :: Bool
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
