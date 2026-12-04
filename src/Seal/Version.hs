{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TemplateHaskell #-}
-- | The version of this build, for the Copy report: the package version, the
-- commit it was built from, and the system it runs on.
--
-- The commit comes from @SEAL_GIT_COMMIT@ when the build is compiled. A
-- value that isn't a plain hex commit id (or no value) reads as @unknown@,
-- so nothing but an id can reach the report.
--
-- The version comes from Cabal's @CURRENT_PACKAGE_VERSION@ macro rather than
-- from an @import Paths_seal_harness@, and that is deliberate. The @Paths_@
-- module exists to expose the build's install prefix (@getBinDir@,
-- @getLibDir@, @getDataDir@, ...), and it hard-codes that prefix as string
-- literals. Importing it for @version@ alone links the whole module, so the
-- prefix lands in the binary — on x86_64-linux @-split-sections@ drops the
-- unused objects again, but GHC reports "Object splitting supported: NO" on
-- aarch64-darwin, so a macOS release artifact ended up carrying five
-- @\/nix\/store@ paths and failed @scripts\/check-portability.sh@. Nothing here
-- wants the prefix; the macro has the version and no paths.
--
-- Do not "simplify" this back to the @Paths_@ import. It compiles, and it
-- silently reintroduces the store paths on macOS only. 'Seal.VersionSpec'
-- holds the guard.
module Seal.Version
  ( sealVersion
  , sealCommit
  , sealSystem
  , commitFrom
  ) where

import Data.Char (isHexDigit)
import Data.Text (Text)
import Data.Text qualified as T
import Language.Haskell.TH.Syntax (lift, runIO)
import System.Environment (lookupEnv)
import System.Info (arch, os)

-- | The package version, e.g. @0.1.0.0@.
--
-- Cabal passes @-DCURRENT_PACKAGE_VERSION="0.1.0.0"@ to every component it
-- builds, so this tracks the @version:@ field with no second copy of it.
sealVersion :: Text
sealVersion = T.pack CURRENT_PACKAGE_VERSION

-- | The commit this build was made from, or @unknown@.
sealCommit :: Text
sealCommit = commitFrom $(runIO (lookupEnv "SEAL_GIT_COMMIT") >>= lift)

-- | The operating system and processor, e.g. @linux-x86_64@.
sealSystem :: Text
sealSystem = T.pack (os <> "-" <> arch)

-- | A commit id from the build's value: 7 to 40 hex digits, else @unknown@.
commitFrom :: Maybe String -> Text
commitFrom (Just c)
  | n >= 7 && n <= 40 && all isHexDigit c = T.toLower (T.pack c)
  where n = length c
commitFrom _ = "unknown"
