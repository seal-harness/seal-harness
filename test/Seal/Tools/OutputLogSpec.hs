{-# LANGUAGE OverloadedStrings #-}
module Seal.Tools.OutputLogSpec (spec) where

import Control.Monad (forM_)
import Data.Aeson (Value, object, (.=))
import Data.ByteString qualified as BS
import Data.Text qualified as T
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (createSymbolicLink, fileMode, getFileStatus, intersectFileModes)
import Test.Hspec

import Seal.Core.Types (OpName (..))
import Seal.Tools.OutputLog

spec :: Spec
spec = describe "Seal.Tools.OutputLog" $ do

  describe "callLogName" $ do
    it "zero-pads to six digits" $ do
      callLogName 1 `shouldBe` "000001.log"
      callLogName 7 `shouldBe` "000007.log"
      callLogName 123456 `shouldBe` "123456.log"

  describe "isLogFileName" $ do
    it "accepts only six digits followed by .log" $ do
      forM_ ["000001.log", "999999.log", "123456.log"] $ \n ->
        isLogFileName n `shouldBe` True
      forM_ ["1.log", "00001.log", "0000001.log", "00000a.log", "000001.txt", "000001.log.bak", ""] $ \n ->
        isLogFileName n `shouldBe` False

  describe "referenceLine" $ do
    it "renders the reference line format" $
      referenceLine "000007.log" 212 `shouldBe` "[output \x2192 000007.log, 212 bytes]"
    it "renders zero bytes" $
      referenceLine "000001.log" 0 `shouldBe` "[output \x2192 000001.log, 0 bytes]"

  describe "loggedOpcode" $ do
    let empty = object [] :: Value
        action a = object ["action" .= a] :: Value
    it "excludes the secret and human opcodes" $
      forM_ ["SECRET_MANAGE", "ASK_HUMAN", "SHOW_HUMAN", "SKILL_LOAD"] $ \n ->
        loggedOpcode (OpName n) empty `shouldBe` False
    it "excludes SKILL_MANAGE only when action is load" $ do
      loggedOpcode (OpName "SKILL_MANAGE") (action ("load" :: T.Text)) `shouldBe` False
      loggedOpcode (OpName "SKILL_MANAGE") (action ("save" :: T.Text)) `shouldBe` True
      loggedOpcode (OpName "SKILL_MANAGE") empty `shouldBe` True
    it "includes ordinary tool opcodes" $
      forM_ ["SHELL", "FILE_READ", "BIN_EXEC", "SEARCH"] $ \n ->
        loggedOpcode (OpName n) empty `shouldBe` True

  describe "allocateCallLog" $ do
    it "creates a 0700 directory, a 0600 file, and writes bytes" $
      withSystemTempDirectory "output-log" $ \tmp -> do
        let dir = tmp </> "tool-output"
        res <- allocateCallLog (OutputLogDir dir)
        case res of
          Left err -> expectationFailure (T.unpack err)
          Right callLog -> do
            clName callLog `shouldBe` "000001.log"
            clPath callLog `shouldBe` dir </> "000001.log"
            clWrite callLog "hello "
            clWrite callLog "world"
            n <- clFinish callLog
            n `shouldBe` 11
            BS.readFile (clPath callLog) `shouldReturn` "hello world"
            dSt <- getFileStatus dir
            fSt <- getFileStatus (clPath callLog)
            intersectFileModes (fileMode dSt) 0o777 `shouldBe` 0o700
            intersectFileModes (fileMode fSt) 0o777 `shouldBe` 0o600

    it "allocates increasing names and skips existing files" $
      withSystemTempDirectory "output-log" $ \tmp -> do
        let dir = tmp </> "tool-output"
        createDirectoryIfMissing True dir
        BS.writeFile (dir </> "000001.log") "old"
        res <- allocateCallLog (OutputLogDir dir)
        case res of
          Left err -> expectationFailure (T.unpack err)
          Right callLog -> do
            clName callLog `shouldBe` "000002.log"
            _ <- clFinish callLog
            BS.readFile (dir </> "000001.log") `shouldReturn` "old"

    it "refuses a symlinked output directory" $
      withSystemTempDirectory "output-log" $ \tmp -> do
        let real = tmp </> "real"
            link = tmp </> "link"
        createDirectoryIfMissing True real
        createSymbolicLink real link
        res <- allocateCallLog (OutputLogDir link)
        case res of
          Left _ -> pure ()
          Right _ -> expectationFailure "expected symlink directory to be refused"
        doesFileExist (real </> "000001.log") `shouldReturn` False
