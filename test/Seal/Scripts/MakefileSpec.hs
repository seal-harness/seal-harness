{-# LANGUAGE OverloadedStrings #-}
-- | Textual pins on the developer-path entry points that cannot be imported.
--
-- The non-Nix developer path rests on a few files that are not Haskell and are
-- not type-checked: the e2e launcher (@frontend/e2e/global-setup.ts@ — the
-- frontend's @tsconfig.json@ includes only @src/@), the Makefile, and the
-- walkthrough shell script. None of them can be exercised from the test suite
-- cheaply, so each is pinned by the source text it must still contain. That is
-- the technique 'Seal.Scripts.InstallScriptSpec' and
-- 'Seal.Tools.Exec.HardenedBuildSpec' already use, and it is what turns a
-- silently re-introduced Nix dependency into a red test.
--
-- The files are read from the package source tree resolved by
-- 'Seal.TestHelpers.SourceTree.sourceRootFor', never from the process CWD:
-- another spec in this suite leaves the CWD in a temporary directory that it
-- then deletes, and the fallback for a build layout with no tree names the fix
-- instead of returning @\"\"@ and letting a "must not contain" pin pass
-- vacuously.
--
-- Sections: the e2e launcher's cabal probe, and the walkthrough's cabal
-- preference.
module Seal.Scripts.MakefileSpec (spec) where

import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import System.FilePath ((</>))
import Test.Hspec

import Seal.TestHelpers.SourceTree qualified as SourceTree

spec :: Spec
spec = describe "Seal.Scripts.MakefileSpec" $ do
  root <- runIO (SourceTree.sourceRootFor "Seal.Scripts.MakefileSpec")

  describe "the e2e launcher is not tied to the Nix shell" $ do
    -- `IN_NIX_SHELL` is set only inside `nix develop`, so consulting it made
    -- the launcher Nix-only: a developer with cabal installed but no Nix got
    -- `nix: command not found`. The replacement probes `cabal` on PATH and
    -- falls back to `nix develop` (design §5), which needs `spawnSync`.
    launcher <- runIO (readTreeFile root "frontend/e2e/global-setup.ts")

    it "the launcher was actually read (anti-vacuity)" $
      T.length launcher `shouldSatisfy` (> 500)

    it "no longer consults IN_NIX_SHELL" $
      "IN_NIX_SHELL" `T.isInfixOf` launcher `shouldBe` False

    it "its node:child_process import line names spawnSync" $ do
      -- Pinned because nothing type-checks this file: a missing import would
      -- otherwise pass a textual check on `IN_NIX_SHELL` alone.
      let importLines =
            [ ln | ln <- T.lines launcher, "node:child_process" `T.isInfixOf` ln ]
      any ("spawnSync" `T.isInfixOf`) importLines `shouldBe` True

  describe "the setup walkthrough prefers cabal on PATH" $ do
    -- WU-1's switch: the walkthrough used to shell out through `nix develop`
    -- unconditionally. `$CABAL` is intentionally unquoted at the call site so
    -- the two-word fallback splits; the value is a constant in the script.
    walkthrough <- runIO (readTreeFile root "scripts/setup-walkthrough.sh")

    it "the walkthrough was actually read (anti-vacuity)" $
      T.length walkthrough `shouldSatisfy` (> 1000)

    it "probes for cabal on PATH" $
      "command -v cabal" `T.isInfixOf` walkthrough `shouldBe` True

    it "keeps the nix develop --command cabal fallback" $
      "nix develop --command cabal" `T.isInfixOf` walkthrough `shouldBe` True

    it "never invokes nix develop --command cabal run directly" $
      -- The invocation goes through `$CABAL`, which is `cabal` when there is
      -- one on PATH. A literal `nix develop --command cabal run` line would
      -- put the Nix-only path back without touching the probe above.
      [ ln | ln <- T.lines walkthrough, "nix develop --command cabal run" `T.isInfixOf` ln ]
        `shouldBe` []

-- | Read a file from the package source tree.
--
-- Deliberately not the fail-soft @readSrc@ the other script specs use: a
-- missing tree must fail this spec loudly rather than hand back @\"\"@ and let
-- the "must not contain" pins pass vacuously.
readTreeFile :: FilePath -> FilePath -> IO Text
readTreeFile root rel = TIO.readFile (root </> rel)
