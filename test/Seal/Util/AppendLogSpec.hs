{-# LANGUAGE OverloadedStrings #-}
module Seal.Util.AppendLogSpec (spec) where

import Data.ByteString qualified as BS
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (fileMode, getFileStatus, intersectFileModes)
import Test.Hspec

import Seal.Util.AppendLog (appendLogLine, readLogLines, repairLogTail)

spec :: Spec
spec = describe "Seal.Util.AppendLog" $ do
  it "reads back the lines appended, oldest first, from a private file" $
    withSystemTempDirectory "appendlog" $ \dir -> do
      let path = dir </> "sub" </> "log.jsonl"
      appendLogLine path "one" `shouldReturn` Right ()
      appendLogLine path "two" `shouldReturn` Right ()
      readLogLines path `shouldReturn` ["one", "two"]
      st <- getFileStatus path
      (fileMode st `intersectFileModes` 0o077) `shouldBe` 0

  it "reads a missing file as an empty log" $
    withSystemTempDirectory "appendlog" $ \dir ->
      readLogLines (dir </> "none.jsonl") `shouldReturn` []

  it "refuses a line with a newline in it and writes nothing" $
    withSystemTempDirectory "appendlog" $ \dir -> do
      let path = dir </> "log.jsonl"
      r <- appendLogLine path "a\nb"
      either (const True) (const False) r `shouldBe` True
      readLogLines path `shouldReturn` []

  it "leaves out a torn last line, and appends after it on a fresh line" $
    withSystemTempDirectory "appendlog" $ \dir -> do
      let path = dir </> "log.jsonl"
      BS.writeFile path "good\n{\"torn"
      readLogLines path `shouldReturn` ["good"]
      repairLogTail path
      appendLogLine path "next" `shouldReturn` Right ()
      readLogLines path `shouldReturn` ["good", "{\"torn", "next"]
