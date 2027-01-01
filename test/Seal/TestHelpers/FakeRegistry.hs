module Seal.TestHelpers.FakeRegistry
  ( fakeRepoRegistryHandle
  ) where

import Seal.SourceControl.Registry (RepoRegistryHandle (..))

fakeRepoRegistryHandle :: RepoRegistryHandle
fakeRepoRegistryHandle = RepoRegistryHandle
  { rrhList   = pure (Right [])
  , rrhMutate = \_ -> pure (Right ())
  }