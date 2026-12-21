{-# LANGUAGE OverloadedStrings #-}
module Seal.Tools.OutputTransformSpec (spec) where

import Control.Exception (finally)
import Data.ByteString qualified as BS
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import System.Environment (lookupEnv, setEnv, unsetEnv)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (setFileMode)
import Test.Hspec

import Seal.Config.File
  ( defaultRuntimeConfig, loadRuntimeConfig, outputTransform, saveRuntimeConfig )
import Seal.Tools.OutputTransform

spec :: Spec
spec = describe "Seal.Tools.OutputTransform" $ do

  describe "config decoding" $ do
    it "decodes a heterogeneous transform array and round-trips it" $
      withSystemTempDirectory "tool-output-cfg" $ \tmp -> do
        let p = tmp </> "config.toml"
            expected = TransformConfig [PAgr, PCommand ["head", "-n", "200"]]
        TIO.writeFile p "[tool_output]\ntransform = [\"agr\", [\"head\", \"-n\", \"200\"]]\n"
        Right cfg <- loadRuntimeConfig p
        outputTransform cfg `shouldBe` expected
        saveRuntimeConfig p cfg
        saved <- TIO.readFile p
        saved `shouldSatisfy` T.isInfixOf "[\"head\", \"-n\", \"200\"]"
        Right cfg2 <- loadRuntimeConfig p
        outputTransform cfg2 `shouldBe` expected

    it "defaults to truncate when the section is absent" $ do
      outputTransform defaultRuntimeConfig `shouldBe` defaultTransform

    it "decodes an unknown built-in as an always-skipped processor" $
      withSystemTempDirectory "tool-output-cfg" $ \tmp -> do
        let p = tmp </> "config.toml"
        TIO.writeFile p "[tool_output]\ntransform = [\"bogus\"]\n"
        Right cfg <- loadRuntimeConfig p
        outputTransform cfg `shouldBe` TransformConfig [PUnknown "bogus"]

  describe "capText" $ do
    it "leaves text at or under the cap unchanged" $ do
      capText 10 "0123456789" `shouldBe` "0123456789"
      capText 10 "short" `shouldBe` "short"

    it "cuts over-cap text at the cap and appends the marker" $ do
      let out = capText 5 "abcdefghij"
      out `shouldBe` "abcde" <> transformMarker 5
      out `shouldSatisfy` T.isInfixOf "output truncated at 5 bytes"

    it "is idempotent on an already-marked result" $
      capText 5 (capText 5 "abcdefghij") `shouldBe` capText 5 "abcdefghij"

  describe "applyTransform" $ do
    it "truncate leaves a small file unchanged" $
      withTempLog "hello\n" $ \path size -> do
        out <- applyTransform defaultTransform 100 path size
        out `shouldBe` "hello\n"

    it "truncate caps an over-cap file and marks it" $
      withTempLog "abcdefghij" $ \path size -> do
        out <- applyTransform defaultTransform 5 path size
        out `shouldBe` "abcde" <> transformMarker 5

    it "skips an unknown built-in" $
      withTempLog "hello" $ \path size -> do
        out <- applyTransform (TransformConfig [PUnknown "bogus"]) 100 path size
        out `shouldBe` "hello"

    it "skips a missing executable" $
      withTempLog "hello" $ \path size -> do
        let cfg = TransformConfig [PCommand ["definitely-not-a-real-binary-seal-test"]]
        out <- applyTransform cfg 100 path size
        out `shouldBe` "hello"

    it "skips a non-zero exit even when it wrote output" $
      withTempLog "hello" $ \path size -> do
        let cfg = TransformConfig [PCommand ["sh", "-c", "echo replaced; exit 3"]]
        out <- applyTransform cfg 100 path size
        out `shouldBe` "hello"

    it "skips an empty stdout" $
      withTempLog "hello" $ \path size -> do
        out <- applyTransform (TransformConfig [PCommand ["true"]]) 100 path size
        out `shouldBe` "hello"

    it "skips a processor that exceeds its time limit" $
      withTempLog "hello" $ \path size -> do
        out <- applyTransformWithTimeout 50_000 (TransformConfig [PCommand ["sleep", "2"]]) 100 path size
        out `shouldBe` "hello"

    it "cuts a command's over-cap output at the cap" $
      withTempLog "abcdefghij" $ \path size -> do
        out <- applyTransform (TransformConfig [PCommand ["cat"]]) 5 path size
        out `shouldBe` "abcde" <> transformMarker 5

    it "streams the file's bytes to a command's stdin" $
      withTempLog "from-file" $ \path size -> do
        out <- applyTransform (TransformConfig [PCommand ["cat"]]) 100 path size
        out `shouldBe` "from-file"

    it "applies processors in order, each receiving the previous output" $
      withTempLog "abc" $ \path size -> do
        let cfg = TransformConfig [PCommand ["tr", "a", "b"], PCommand ["tr", "b", "c"]]
        out <- applyTransform cfg 100 path size
        out `shouldBe` "ccc"

    it "runs agr <file> for a large file and appends hints naming the log" $
      withTempLogNamed "000008.log" (T.replicate 1500 "a") $ \path size -> do
        withFakeAgr $ \_ -> do
          out <- applyTransform (TransformConfig [PAgr]) 1000 path size
          out `shouldSatisfy` T.isInfixOf ("agr-file:" <> T.pack path)
          out `shouldSatisfy` T.isInfixOf "Dig deeper: SESSION_MANAGE {action: \"summarize_output\", file: \"000008.log\""
          out `shouldSatisfy` T.isInfixOf "read_output"
          raw <- BS.readFile path
          raw `shouldBe` BS.replicate 1500 97

    it "runs agr - with text on stdin after a previous processor when over the cap" $
      withTempLogNamed "000008.log" (T.replicate 1500 "a") $ \path size -> do
        withFakeAgr $ \_ -> do
          let cfg = TransformConfig [PCommand ["cat"], PAgr]
          out <- applyTransform cfg 1000 path size
          out `shouldSatisfy` T.isInfixOf "agr-stdin:"
          out `shouldSatisfy` T.isInfixOf "Dig deeper:"

    it "does not run agr on a file at or under the cap" $
      withTempLog "small" $ \path size -> do
        withFakeAgr $ \_ -> do
          out <- applyTransform (TransformConfig [PAgr]) 100 path size
          out `shouldBe` "small"

    it "leaves a file exactly at the cap unchanged without running agr" $
      withTempLog (T.replicate 100 "a") $ \path size -> do
        withFakeAgr $ \_ -> do
          out <- applyTransform (TransformConfig [PAgr]) 100 path size
          out `shouldBe` T.replicate 100 "a"

    it "does not run agr - on text at or under the cap after a previous processor" $
      withTempLog "small" $ \path size -> do
        withFakeAgr $ \_ -> do
          let cfg = TransformConfig [PCommand ["cat"], PAgr]
          out <- applyTransform cfg 100 path size
          out `shouldBe` "small"

    it "does not add dig-deeper hints when agr passes a file through verbatim" $
      withTempLog (T.replicate 150 "a") $ \path size -> do
        withFakeAgrScript "#!/bin/sh\nhead -c 50 \"$1\"\n" $ \_ -> do
          out <- applyTransform (TransformConfig [PAgr]) 100 path size
          out `shouldBe` T.replicate 50 "a"

withTempLog :: Text -> (FilePath -> Integer -> IO a) -> IO a
withTempLog = withTempLogNamed "000001.log"

withTempLogNamed :: String -> Text -> (FilePath -> Integer -> IO a) -> IO a
withTempLogNamed name content k =
  withSystemTempDirectory "tool-output" $ \tmp -> do
    let path = tmp </> name
        bs = BS.pack (map (fromIntegral . fromEnum) (T.unpack content))
    BS.writeFile path bs
    k path (fromIntegral (BS.length bs))

withFakeAgr :: (FilePath -> IO a) -> IO a
withFakeAgr = withFakeAgrScript
  "#!/bin/sh\nif [ \"$1\" = \"-\" ]; then\n  printf 'agr-summary: v1\\nagr-stdin:%s\\n' \"$(head -c 20)\"\nelse\n  printf 'agr-summary: v1\\nagr-file:%s\\n' \"$1\"\nfi\n"

withFakeAgrScript :: String -> (FilePath -> IO a) -> IO a
withFakeAgrScript contents k =
  withSystemTempDirectory "fake-bin" $ \bin -> do
    let script = bin </> "agr"
    writeFile script contents
    setFileMode script 0o755
    oldPath <- lookupEnv "PATH"
    setEnv "PATH" (bin <> maybe "" (":" <>) oldPath)
    k script `finally` restorePath oldPath

restorePath :: Maybe String -> IO ()
restorePath Nothing = unsetEnv "PATH"
restorePath (Just p) = setEnv "PATH" p
