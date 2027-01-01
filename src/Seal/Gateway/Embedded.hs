{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TemplateHaskell #-}
module Seal.Gateway.Embedded
  ( embeddedAssets
  , embeddedAssetCount
  , distManifest
  ) where

import Data.ByteString (ByteString)
import Data.FileEmbed (embedDir, embedOneStringFileOf)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Language.Haskell.TH.Syntax (runIO)
import System.Directory (doesDirectoryExist)

embeddedAssets :: Map FilePath ByteString
embeddedAssets = Map.fromList
  $(do exists <- runIO (doesDirectoryExist "frontend/dist")
       if exists
         then embedDir "frontend/dist"
         else [| [] |]
  )

distManifest :: String
distManifest = $(embedOneStringFileOf
  [ "frontend/dist/.seal-manifest"
  , "config/frontend-dist-absent.txt"
  ])

embeddedAssetCount :: Int
embeddedAssetCount = Map.size embeddedAssets
