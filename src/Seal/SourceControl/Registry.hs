{-# LANGUAGE OverloadedStrings #-}
module Seal.SourceControl.Registry
  ( RepoRegistry(..)
  , loadRepoRegistry, saveRepoRegistry, updateRepoRegistry
  , upsertRepo, removeRepo, lookupRepo
  , RepoRegistryHandle(..), mkRepoRegistryHandle
  ) where

import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Data.Functor ((<&>))
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text.IO qualified as TIO
import System.Directory (doesFileExist, renameFile)
import System.IO.Unsafe (unsafePerformIO)
import Validation (Validation (..))

import Toml qualified

import Seal.SourceControl.Repo
  ( RepoId, SourceRepo (..), RepoRegistry (..), normalizeReposTable, repoRegistryCodec )

loadRepoRegistry :: FilePath -> IO (Either Text RepoRegistry)
loadRepoRegistry path = do
  exists <- doesFileExist path
  if not exists
    then pure (Right (RepoRegistry Map.empty))
    else do
      contents <- TIO.readFile path
      pure $ case Toml.parse contents of
        Left err   -> Left (Toml.unTomlParseError err)
        Right toml -> case Toml.runTomlCodec repoRegistryCodec (normalizeReposTable toml) of
          Success m   -> Right (RepoRegistry m)
          Failure errs -> Left (Toml.prettyTomlDecodeErrors errs)

saveRepoRegistry :: FilePath -> RepoRegistry -> IO ()
saveRepoRegistry path rr = do
  let encoded = Toml.encode repoRegistryCodec (rrRepos rr)
      tmp     = path <> ".tmp"
  TIO.writeFile tmp encoded
  renameFile tmp path

{-# NOINLINE repoRegistryWriteLock #-}
repoRegistryWriteLock :: MVar ()
repoRegistryWriteLock = unsafePerformIO (newMVar ())

updateRepoRegistry :: FilePath -> (RepoRegistry -> RepoRegistry) -> IO (Either Text ())
updateRepoRegistry path f = withMVar repoRegistryWriteLock $ \_ -> do
  result <- loadRepoRegistry path
  case result of
    Left err  -> pure (Left err)
    Right rr  -> saveRepoRegistry path (f rr) >> pure (Right ())

upsertRepo :: SourceRepo -> RepoRegistry -> RepoRegistry
upsertRepo r (RepoRegistry m) = RepoRegistry (Map.insert (srId r) r m)

removeRepo :: RepoId -> RepoRegistry -> RepoRegistry
removeRepo k (RepoRegistry m) = RepoRegistry (Map.delete k m)

lookupRepo :: RepoId -> RepoRegistry -> Maybe SourceRepo
lookupRepo k (RepoRegistry m) = Map.lookup k m

data RepoRegistryHandle = RepoRegistryHandle
  { rrhList   :: IO (Either Text [SourceRepo])
  , rrhMutate :: (RepoRegistry -> RepoRegistry) -> IO (Either Text ())
  }

mkRepoRegistryHandle :: FilePath -> IO RepoRegistryHandle
mkRepoRegistryHandle path = pure RepoRegistryHandle
  { rrhList   = loadRepoRegistry path <&> fmap (Map.elems . rrRepos)
  , rrhMutate = updateRepoRegistry path
  }