{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE TemplateHaskell #-}
-- | Where the test suite can find the package source tree at run time.
--
-- A few specs compare a compile-time @file-embed@ded copy of a file against
-- the same file on disk, to catch a stale embed (cabal does not always rerun
-- the compiler for an @extra-source-files@ input, so the binary can silently
-- ship an old template or skill). Those specs need the *source tree* during
-- the run, and they deliberately do not use the process CWD for it: other
-- specs call 'setCurrentDirectory' into a temporary directory, so whether a
-- relative path resolves depends on test order.
--
-- The obvious fix — bake in the CWD at compile time — works under @cabal test@,
-- where it is the repository root, and breaks under @nix build@, where it is
-- @/nix/var/nix/builds/nix-NNN/seal-harness-src@: a directory that is deleted
-- as soon as the build that produced the test binary finishes. The specs then
-- walked an empty directory and their own anti-vacuity guards failed with
-- @predicate failed on: 0@ — which is the failure they were written to make
-- loud, so this is a latent fragility in the suite that the nix runner
-- exposed rather than a problem with the runner.
--
-- So: prefer the baked compile-time path when it still exists (@cabal test@,
-- an incremental local build), and otherwise fall back to
-- 'SEAL_TEST_SOURCE_ROOT', which the nix check derivation sets to the
-- unpacked source. 'sourceRootStatus' reports the third case — neither is
-- usable — so a spec can fail with a message naming the fix instead of
-- reporting a vacuous pass.
module Seal.TestHelpers.SourceTree
  ( sourceRoot
  , sourceRootFor
  , sourceRootStatus
  , SourceRootStatus (..)
  ) where

import Control.Exception (IOException, try)
import Language.Haskell.TH (litE, stringL, runIO)
import System.Directory (doesDirectoryExist, getCurrentDirectory)
import System.Environment (lookupEnv)

-- | The package root as it was when the tests were compiled.
--
-- Baked in via Template Haskell for the reason in the module header: a
-- relative path cannot be trusted in this suite.
compileTimeRoot :: FilePath
compileTimeRoot = $((litE . stringL) =<< runIO getCurrentDirectory)

-- | The name of the environment variable a runner can use to point the suite
-- at the source tree, for a build layout where 'compileTimeRoot' no longer
-- exists.
sourceRootVar :: String
sourceRootVar = "SEAL_TEST_SOURCE_ROOT"

-- | How the source tree was (or was not) located.
data SourceRootStatus
  = -- | The compile-time path is still on disk. The @cabal test@ case.
    RootAtCompilePath FilePath
  | -- | The compile-time path is gone; 'sourceRootVar' named a directory.
    RootFromEnv FilePath
  | -- | Neither is usable. A spec should fail and say so, not pass vacuously.
    RootUnavailable FilePath (Maybe FilePath)
      -- ^ the dead compile-time path, and the environment value if it was set
  deriving stock (Eq, Show)

-- | Resolve the package source tree, or report why it could not be resolved.
sourceRootStatus :: IO SourceRootStatus
sourceRootStatus = do
  atCompilePath <- doesDirectoryExist compileTimeRoot
  if atCompilePath
    then pure (RootAtCompilePath compileTimeRoot)
    else do
      mEnv <- lookupEnv sourceRootVar
      usable <- case mEnv of
        Nothing -> pure False
        Just p  -> doesDirectoryExist p `catchIO` const (pure False)
      pure $ case mEnv of
        Just p | usable -> RootFromEnv p
        _               -> RootUnavailable compileTimeRoot mEnv
  where
    catchIO action handler = do
      result <- try @IOException action
      either handler pure result

-- | The source root, or @\"\"@ when it cannot be found.
--
-- Empty rather than a thrown exception so a caller that already treats a
-- missing tree as "file absent" keeps its behaviour; use 'sourceRootStatus'
-- when the caller needs to distinguish that from a real absence.
sourceRoot :: IO FilePath
sourceRoot = do
  status <- sourceRootStatus
  pure $ case status of
    RootAtCompilePath p -> p
    RootFromEnv p       -> p
    RootUnavailable _ _ -> ""

-- | The source root for a spec that cannot proceed without it.
--
-- Fails the test with a message naming the variable to set rather than
-- returning @\"\"@: a spec that then reads @\"\" </> \"config/templates/x.toml\"@
-- fails with a bare @openFile: does not exist@ that says nothing about the
-- cause, and one that walks the tree passes vacuously.
sourceRootFor :: String -> IO FilePath
sourceRootFor who = do
  status <- sourceRootStatus
  case status of
    RootAtCompilePath p -> pure p
    RootFromEnv p       -> pure p
    RootUnavailable baked mEnv ->
      fail $
        who <> ": cannot find the package source tree at run time.\n"
          <> "  the compile-time working directory " <> show baked
          <> " no longer exists (a build directory that was cleaned up)\n"
          <> "  and " <> sourceRootVar <> " is "
          <> maybe "unset" (\p -> "set to " <> show p <> ", which is not a directory") mEnv
          <> ".\n  Set " <> sourceRootVar <> " to the package root to run this check,"
          <> " or run under `cabal test`."
