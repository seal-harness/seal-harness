{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TemplateHaskell #-}
-- | The version of this build, for the Copy report: the package version, the
-- commit it was built from, and the system it runs on.
--
-- The commit comes from @SEAL_GIT_COMMIT@ when the build is compiled. A
-- value that isn't a plain hex commit id (or no value) reads as @unknown@,
-- so nothing but an id can reach the report.
module Seal.Version
  ( sealVersion
  , sealCommit
  , sealSystem
  , commitFrom
  ) where

import Data.Char (isHexDigit)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Version (showVersion)
import Language.Haskell.TH.Syntax (lift, runIO)
import System.Environment (lookupEnv)
import System.Info (arch, os)

import Paths_seal_harness (version)

-- | The package version, e.g. @0.1.0.0@.
sealVersion :: Text
sealVersion = T.pack (showVersion version)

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
