{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TemplateHaskell #-}
module Seal.VersionSpec (spec) where

import Data.Char (isHexDigit)
import Data.FileEmbed (embedStringFile, makeRelativeToProject)
import Data.Text (Text)
import Data.Text qualified as T
import Test.Hspec
import Test.QuickCheck

import Seal.Version

-- | The package description, read when the tests are compiled (the suite
-- may run from another directory).
cabalFile :: Text
cabalFile = $(makeRelativeToProject "seal-harness.cabal" >>= embedStringFile)

spec :: Spec
spec = describe "Seal.Version" $ do
  it "reports the package's version" $ do
    let versions = [ T.strip v | l <- T.lines cabalFile, Just v <- [T.stripPrefix "version:" l] ]
    versions `shouldBe` [sealVersion]

  it "takes a commit id from the build, and nothing else" $ do
    commitFrom (Just "1BBBA01") `shouldBe` "1bbba01"
    commitFrom (Just "abc") `shouldBe` "unknown"
    commitFrom (Just "main; rm -rf") `shouldBe` "unknown"
    commitFrom Nothing `shouldBe` "unknown"

  it "never reports anything but a hex id or unknown" $ property $
    forAll (resize 50 arbitrary) $ \s ->
      let c = commitFrom (Just s)
      in c == "unknown" || (T.all isHexDigit c && T.length c <= 40)
