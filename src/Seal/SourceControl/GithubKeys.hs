{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TemplateHaskell #-}
module Seal.SourceControl.GithubKeys
  ( pinnedGithubKnownHosts
  ) where

import Data.ByteString (ByteString)
import Data.FileEmbed (embedFile)

pinnedGithubKnownHosts :: ByteString
pinnedGithubKnownHosts = $(embedFile "src/Seal/SourceControl/data/github-known-hosts")