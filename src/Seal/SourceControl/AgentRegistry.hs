{-# LANGUAGE OverloadedStrings #-}
module Seal.SourceControl.AgentRegistry
  ( AgentRegistryHandle
  , mkAgentRegistryHandle
  , arUpsert
  , arRemove
  , arLoad
  , arIsLive
  , arProbeAndSweep
  , probeAgent
  , AgentStatus (..)
  , parseAgentEnv
  ) where

import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Exception (try)
import Data.Aeson (FromJSON (..), ToJSON (..), object, withObject, (.:), (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as AK
import Data.Aeson.KeyMap qualified as AKM
import Data.ByteString.Lazy qualified as BL
import Data.IORef
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import System.Directory (doesFileExist, renameFile)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.Posix.Files (setFileMode)
import System.Process (CreateProcess (..), StdStream (..), proc, readCreateProcessWithExitCode)

import Seal.Tools.Ssh.Agent (SshAgentEnv (..))

data AgentStatus = AgentAlive | AgentDead
  deriving stock (Eq, Show)

newtype AgentRegistry = AgentRegistry (Map Text SshAgentEnv)
  deriving stock (Eq, Show)

instance ToJSON AgentRegistry where
  toJSON (AgentRegistry m) =
    object [ AK.fromString (T.unpack k) .= object [ "auth_sock" .= saeAuthSock v
                                                  , "agent_pid" .= saeAgentPid v ]
           | (k, v) <- Map.toList m ]

instance FromJSON AgentRegistry where
  parseJSON = withObject "AgentRegistry" $ \o -> do
    let keys = AKM.keys o
    entries <- traverse (\k -> do
      v <- o .: k
      pure (AK.toText k, v)) keys
    pure (AgentRegistry (Map.fromList entries))

data AgentRegistryHandle = AgentRegistryHandle
  { arhDir    :: FilePath
  , arhLock   :: MVar ()
  , arhCache  :: IORef (Maybe AgentRegistry)
  , arhLive   :: IORef (Set Text)
  }

registryFileName :: FilePath
registryFileName = "registry.json"

mkAgentRegistryHandle :: FilePath -> IO AgentRegistryHandle
mkAgentRegistryHandle dir = do
  lock  <- newMVar ()
  cache <- newIORef Nothing
  live  <- newIORef Set.empty
  pure AgentRegistryHandle
    { arhDir = dir
    , arhLock = lock
    , arhCache = cache
    , arhLive = live
    }

arLoad :: AgentRegistryHandle -> IO (Map Text SshAgentEnv)
arLoad h = do
  mCached <- readIORef (arhCache h)
  case mCached of
    Just (AgentRegistry m) -> pure m
    Nothing -> do
      m <- loadFromDisk (arhDir h)
      writeIORef (arhCache h) (Just (AgentRegistry m))
      pure m

loadFromDisk :: FilePath -> IO (Map Text SshAgentEnv)
loadFromDisk dir = do
  let path = dir </> registryFileName
  exists <- doesFileExist path
  if not exists
    then pure Map.empty
    else do
      bytes <- BL.readFile path
      case A.decode bytes of
        Just (AgentRegistry m) -> pure m
        Nothing                -> pure Map.empty

saveToDisk :: FilePath -> Map Text SshAgentEnv -> IO ()
saveToDisk dir m = do
  let path = dir </> registryFileName
      tmp  = path <> ".tmp"
      encoded = A.encode (AgentRegistry m)
  BL.writeFile tmp encoded
  setFileMode tmp 0o600
  renameFile tmp path

arUpsert :: AgentRegistryHandle -> Text -> SshAgentEnv -> IO ()
arUpsert h key env = withMVar (arhLock h) $ \_ -> do
  m <- loadFromDisk (arhDir h)
  let m' = Map.insert key env m
  saveToDisk (arhDir h) m'
  writeIORef (arhCache h) (Just (AgentRegistry m'))
  modifyIORef' (arhLive h) (Set.insert key)

arRemove :: AgentRegistryHandle -> Text -> IO ()
arRemove h key = withMVar (arhLock h) $ \_ -> do
  m <- loadFromDisk (arhDir h)
  let m' = Map.delete key m
  saveToDisk (arhDir h) m'
  writeIORef (arhCache h) (Just (AgentRegistry m'))
  modifyIORef' (arhLive h) (Set.delete key)

arIsLive :: AgentRegistryHandle -> Text -> IO Bool
arIsLive h key = Set.member key <$> readIORef (arhLive h)

probeAgent :: SshAgentEnv -> IO AgentStatus
probeAgent env = do
  let cp = (proc "ssh-add" ["-l"])
        { close_fds = True
        , env = Just [("SSH_AUTH_SOCK", saeAuthSock env)]
        , std_out = CreatePipe
        , std_err = CreatePipe
        }
  eRes <- try @IOError (readCreateProcessWithExitCode cp "")
  case eRes of
    Left _ioErr -> pure AgentDead
    Right (ec, _out, _err) -> case ec of
      ExitSuccess     -> pure AgentAlive
      ExitFailure 1   -> pure AgentAlive
      ExitFailure _n  -> pure AgentDead

arProbeAndSweep :: AgentRegistryHandle -> IO ()
arProbeAndSweep h = withMVar (arhLock h) $ \_ -> do
  m <- loadFromDisk (arhDir h)
  aliveEntries <- traverse (\(k, env) -> do
    status <- probeAgent env
    pure (k, env, status)) (Map.toList m)
  let m' = Map.fromList [ (k, env) | (k, env, AgentAlive) <- aliveEntries ]
  if Map.size m /= Map.size m'
    then do
      saveToDisk (arhDir h) m'
      writeIORef (arhCache h) (Just (AgentRegistry m'))
    else writeIORef (arhCache h) (Just (AgentRegistry m))

parseAgentEnv :: String -> Maybe SshAgentEnv
parseAgentEnv out = do
  sock <- findAssign "SSH_AUTH_SOCK"
  pid  <- findAssign "SSH_AGENT_PID"
  Just SshAgentEnv { saeAuthSock = sock, saeAgentPid = pid }
  where
    ls = lines out
    findAssign name =
      let prefix = name <> "="
      in case filter (prefix `isPrefixOf'`) ls of
           (l : _) -> Just (takeWhile (/= ';') (drop (length prefix) l))
           []      -> Nothing
    isPrefixOf' p s = take (length p) s == p