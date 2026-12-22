{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
-- | Which build this is, for the setup wizard: a @-f remote-only-untrusted@
-- binary has no local untrusted executor, and the wizard must not offer local
-- execution. The test suite is compiled with the same CPP flag as the library
-- (seal-harness.cabal), so the assertion is the build's own answer.
module Seal.Gateway.BuildSpec (spec) where

import Test.Hspec

import Seal.Gateway.Setup.Build (hardenBuild)

spec :: Spec
spec = describe "Seal.Gateway.Setup.Build" $ do
#if defined(REMOTE_ONLY_UNTRUSTED)
  it "hardenBuild is True in a remote-only-untrusted build" $
    hardenBuild `shouldBe` True
#else
  it "hardenBuild is False in the default build" $
    hardenBuild `shouldBe` False
#endif
