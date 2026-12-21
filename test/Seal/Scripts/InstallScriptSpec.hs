{-# LANGUAGE OverloadedStrings #-}
-- | Guards the installer's release-tag logic.
--
-- There is no rolling @latest@ channel any more: releases are cut by pushing a
-- tag, and @scripts/install.sh@ discovers the newest one through the GitHub
-- API when the caller does not pass @--version@. Two ways that can go wrong
-- silently, both pinned here:
--
--   * the retired @latest@ tag is still present on the repo and the API lists
--     it newest-first, so a naive "take the first tag" resolves to @vlatest@ —
--     a URL that 404s for every new user;
--   * pre-release tags (@beta-0@, @rc-0.1.0@) publish under their bare name
--     while stable ones publish under @v\<version\>@, so one URL shape cannot
--     serve both.
--
-- The checks are textual: the script is bash and cannot be imported, so the
-- assertion is that the shipped source still contains the filter and the two
-- URL shapes. That is the same technique 'Seal.Tools.Exec.HardenedBuildSpec'
-- uses for the CI gate, and it catches deletion of the guard.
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
      -- The filter, not just a mention of the word: `grep -vx latest`.
      T.isInfixOf "grep -vx 'latest'" script `shouldBe` True

    it "still documents why (`latest` is not a version)" $
      T.isInfixOf "must never be" script `shouldBe` True

  describe "URL shapes for the two release kinds" $ do
    it "a pre-release tag publishes under its bare name" $
      T.isInfixOf "releases/download/${tag}" script `shouldBe` True

    it "a stable tag publishes under v<version>" $
      T.isInfixOf "releases/download/v${tag}" script `shouldBe` True

  describe "no-release paths do not require the network" $ do
    -- `--from-tarball` is the offline/CI path; resolving a release URL there
    -- made it die when no release existed yet. That regression is pinned.
    it "skips release resolution entirely for --from-tarball" $
      T.isInfixOf "if [ -n \"$LOCAL_TARBALL\" ]" script `shouldBe` True

  describe "the rolling channel is gone, not merely unreferenced" $ do
    it "no longer hard-codes a rolling-latest download URL" $
      T.isInfixOf "releases/download/latest" script `shouldBe` False

-- | Read the script as Text, fail-soft to @\"\"@ when absent so the spec
-- reports a real assertion failure rather than an IO error when run outside
-- the package root.
readSrc :: IO Text
readSrc = do
  let path = "scripts/install.sh"
  exists <- doesFileExist path
  if not exists
    then pure ""
    else TIO.readFile path `catch` \(_ :: IOException) -> pure ""
