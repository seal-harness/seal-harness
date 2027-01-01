module Seal.Tools.Exec.UIOGit
  ( uioCdRepoRegList
  , uioResolveClone
  , uioWithClone
  , uioCdCloneDeps
  ) where

import Control.Monad.IO.Class (liftIO)
import Control.Monad.Reader (ask, asks, runReaderT)
import Data.Text (Text)

import Seal.SourceControl.Clone
  ( CloneDeps (..), CloneEnv, CloneError, CloneTarget, resolveCloneTarget
  , withCloneTarget )
import Seal.SourceControl.Repo (SourceRepo)
import Seal.SourceControl.Registry (RepoRegistryHandle (rrhList))
import Seal.Tools.Exec.UIO.Internal (UIO (..), UIOEnv (..))

uioCdRepoRegList :: UIO (Either Text [SourceRepo])
uioCdRepoRegList = UIO $ do
  env <- ask
  liftIO (rrhList (cdRepoReg (uieCloneDeps env)))

uioResolveClone :: SourceRepo -> UIO (Either CloneError CloneTarget)
uioResolveClone repo = UIO $ do
  env <- ask
  liftIO (resolveCloneTarget (uieCloneDeps env) repo)

uioWithClone :: CloneTarget -> (CloneEnv -> UIO a) -> UIO a
uioWithClone target k = UIO $ do
  env <- ask
  let runInner cloneEnv = runReaderT (unUIO (k cloneEnv)) env
  liftIO (withCloneTarget target runInner)

uioCdCloneDeps :: UIO CloneDeps
uioCdCloneDeps = UIO $ asks uieCloneDeps