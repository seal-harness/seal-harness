module Seal.AppMainSpec (spec) where

import Test.Hspec

import System.Posix.Resource
  ( ResourceLimit (..), ResourceLimits (..) )

import Seal.AppMain (raisedOpenFileLimits, reorderGlobalArgs, withDefaultArgs)

spec :: Spec
spec = describe "Seal.AppMain" $ do
  describe "withDefaultArgs" $ do
    it "rewrites an empty argument list to --help" $
      withDefaultArgs [] `shouldBe` ["--help"]

    it "passes a non-empty argument list through unchanged" $
      withDefaultArgs ["tui"] `shouldBe` ["tui"]

    it "leaves an explicit --help unchanged" $
      withDefaultArgs ["--help"] `shouldBe` ["--help"]

  describe "reorderGlobalArgs" $ do
    it "hoists --log-level before the subcommand keyword" $
      reorderGlobalArgs ["serve", "--yolo", "--log-level", "debug", "--no-enrollment-token"]
        `shouldBe` ["--log-level", "debug", "serve", "--yolo", "--no-enrollment-token"]

    it "leaves args unchanged when no subcommand is present" $
      reorderGlobalArgs ["--log-level", "debug"] `shouldBe` ["--log-level", "debug"]

    it "leaves args unchanged when globals are already before the subcommand" $
      reorderGlobalArgs ["--log-level", "debug", "serve", "--yolo"]
        `shouldBe` ["--log-level", "debug", "serve", "--yolo"]

    it "does not hoist a removed --server-host flag" $
      reorderGlobalArgs ["serve", "--yolo", "--log-level", "debug", "--server-host", "0.0.0.0", "--no-enrollment-token"]
        `shouldBe` ["--log-level", "debug", "serve", "--yolo", "--server-host", "0.0.0.0", "--no-enrollment-token"]

  describe "raisedOpenFileLimits" $ do
    it "raises a finite soft limit to a finite hard limit" $
      raisedOpenFileLimits
        (ResourceLimits (ResourceLimit 256) (ResourceLimit 4096))
        `shouldBe` Just (ResourceLimits (ResourceLimit 4096) (ResourceLimit 4096))

    it "raises the soft limit when the hard limit is unlimited (macOS)" $
      raisedOpenFileLimits
        (ResourceLimits (ResourceLimit 256) ResourceLimitInfinity)
        `shouldBe` Just (ResourceLimits ResourceLimitInfinity ResourceLimitInfinity)

    it "does nothing when the finite soft and hard limits already match" $
      raisedOpenFileLimits
        (ResourceLimits (ResourceLimit 4096) (ResourceLimit 4096))
        `shouldBe` Nothing

    it "does nothing when both limits are already unlimited" $
      raisedOpenFileLimits
        (ResourceLimits ResourceLimitInfinity ResourceLimitInfinity)
        `shouldBe` Nothing
