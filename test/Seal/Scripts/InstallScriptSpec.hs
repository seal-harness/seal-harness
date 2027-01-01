{-# LANGUAGE OverloadedStrings #-}
module Seal.Scripts.InstallScriptSpec (spec) where

import Control.Exception (IOException, catch)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import System.Directory (doesFileExist)
import Test.Hspec

spec :: Spec
spec = describe "scripts/install.sh" $ do
  script <- runIO readSrc

  describe "the retired rolling `latest` tag cannot be selected" $ do
    it "filters `latest` out of the API-derived tag list" $ do
      T.isInfixOf "grep -vx 'latest'" script `shouldBe` True

    it "still documents why (`latest` is not a version)" $
      T.isInfixOf "must never be" script `shouldBe` True

  describe "URL shapes for the two release kinds" $ do
    it "a pre-release tag publishes under its bare name" $
      T.isInfixOf "releases/download/${tag}" script `shouldBe` True

    it "a stable tag publishes under v<version>" $
      T.isInfixOf "releases/download/v${tag}" script `shouldBe` True

  describe "no-release paths do not require the network" $ do
    it "skips release resolution entirely for --from-tarball" $
      T.isInfixOf "if [ -n \"$LOCAL_TARBALL\" ]" script `shouldBe` True

  describe "the rolling channel is gone, not merely unreferenced" $ do
    it "no longer hard-codes a rolling-latest download URL" $
      T.isInfixOf "releases/download/latest" script `shouldBe` False

readSrc :: IO Text
readSrc = do
  let path = "scripts/install.sh"
  exists <- doesFileExist path
  if not exists
    then pure ""
    else TIO.readFile path `catch` \(_ :: IOException) -> pure ""
