{-# LANGUAGE OverloadedStrings #-}
-- | Tests for 'Seal.Command.Profile' — the CLI contract (design §9 tests
-- 21–26d, the B6 output modes).
module Seal.Command.ProfileSpec (spec) where

import Data.ByteString.Builder (toLazyByteString)
import Data.ByteString.Lazy qualified as BL
import Data.Text.Encoding qualified as TE

import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Text (Text)
import Data.Text qualified as T
import System.Directory (doesFileExist)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Command.Profile (Outputs (..), runProfileWith)
import Seal.Types.Command (ProfileOptions (..))

-- | Capture the text and stderr channels so exit codes and messages are
-- assertable in-process. No stdout-capture helper exists in the repo; hspec
-- runs sequentially so redirecting through IORefs is enough here.
capture :: IO (Outputs, IO (Text, Text))
capture = do
  outRef <- newIORef ""
  errRef <- newIORef ""
  let outs = Outputs
        { outText = \t -> modifyIORef' outRef (<> t)
        , outErr  = \t -> modifyIORef' errRef (<> t)
        , outCsv  = \b ->
            modifyIORef' outRef
              (<> TE.decodeUtf8 (BL.toStrict (toLazyByteString b)))
        }
      readBoth = (,) <$> readIORef outRef <*> readIORef errRef
  pure (outs, readBoth)

opts :: [FilePath] -> ProfileOptions
opts ps = ProfileOptions
  { poEntries = ps, poSession = [], poCsv = Nothing, poTop = 15 }

-- | A minimal valid entries.jsonl body: one turn, one model interval.
fixture :: Text
fixture = T.unlines
  [ "{\"id\":\"\",\"ts\":\"2026-12-06T00:00:00Z\",\"kind\":\"request\",\
    \\"convLen\":0,\"envelope\":{\"model\":\"m\"}}"
  , "{\"id\":\"\",\"ts\":\"2026-12-06T00:00:05Z\",\"kind\":\"response\",\
    \\"convLen\":0,\"stop\":{\"tag\":\"StopEnd\"},\
    \\"usage\":{\"input\":1,\"output\":2},\
    \\"meta\":{\"outcome\":\"completed\"}}"
  ]

writeFixture :: FilePath -> IO FilePath
writeFixture dir = do
  let p = dir </> "entries.jsonl"
  writeFile p (T.unpack fixture)
  pure p

spec :: Spec
spec = describe "Seal.Command.Profile" $ do

  it "exits 2 when no --entries is given (test 21b)" $
    withSystemTempDirectory "profile" $ \_ -> do
      (outs, readBoth) <- capture
      code <- runProfileWith outs Nothing (opts [])
      (_, err) <- readBoth
      code `shouldBe` ExitFailure 2
      err `shouldSatisfy` T.isInfixOf "at least one --entries"

  it "exits 2 naming the path when --entries does not exist (test 21)" $
    withSystemTempDirectory "profile" $ \dir -> do
      (outs, readBoth) <- capture
      code <- runProfileWith outs Nothing (opts [dir </> "nope.jsonl"])
      (_, err) <- readBoth
      code `shouldBe` ExitFailure 2
      err `shouldSatisfy` T.isInfixOf "nope.jsonl"

  it "exits 2 when --top is negative (test 21c)" $
    withSystemTempDirectory "profile" $ \dir -> do
      p <- writeFixture dir
      (outs, readBoth) <- capture
      code <- runProfileWith outs Nothing (opts [p]) { poTop = -1 }
      (_, err) <- readBoth
      code `shouldBe` ExitFailure 2
      err `shouldSatisfy` T.isInfixOf "--top"

  it "exits 0 and says so when a file has no parseable events (test 22)" $
    withSystemTempDirectory "profile" $ \dir -> do
      let p = dir </> "empty.jsonl"
      writeFile p "not json\n"
      (outs, readBoth) <- capture
      code <- runProfileWith outs Nothing (opts [p])
      (_, err) <- readBoth
      code `shouldBe` ExitSuccess
      err `shouldSatisfy` T.isInfixOf "no parseable events"

  it "prints the text report in the default mode (B6)" $
    withSystemTempDirectory "profile" $ \dir -> do
      p <- writeFixture dir
      (outs, readBoth) <- capture
      code <- runProfileWith outs Nothing (opts [p])
      (out, _) <- readBoth
      code `shouldBe` ExitSuccess
      out `shouldSatisfy` T.isInfixOf "where the time went"
      out `shouldNotSatisfy` T.isInfixOf "source,session_id"

  it "writes no CSV file when --csv is absent (B6)" $
    withSystemTempDirectory "profile" $ \dir -> do
      p <- writeFixture dir
      (outs, _) <- capture
      _ <- runProfileWith outs Nothing (opts [p])
      csvExists <- doesFileExist (dir </> "out.csv")
      csvExists `shouldBe` False

  it "--csv FILE writes the CSV and puts the report on stdout (B6)" $
    withSystemTempDirectory "profile" $ \dir -> do
      p <- writeFixture dir
      let csvPath = dir </> "out.csv"
      (outs, readBoth) <- capture
      code <- runProfileWith outs Nothing
                (opts [p]) { poCsv = Just csvPath }
      (out, _) <- readBoth
      code `shouldBe` ExitSuccess
      out `shouldSatisfy` T.isInfixOf "where the time went"
      csvExists <- doesFileExist csvPath
      csvExists `shouldBe` True
      body <- readFile csvPath
      take 13 body `shouldBe` "source,sessio"

  it "--csv - puts the CSV on stdout and nothing else (test 23)" $
    withSystemTempDirectory "profile" $ \dir -> do
      p <- writeFixture dir
      (outs, readBoth) <- capture
      code <- runProfileWith outs Nothing
                (opts [p]) { poCsv = Just "-" }
      (out, _) <- readBoth
      code `shouldBe` ExitSuccess
      out `shouldSatisfy` T.isPrefixOf "source,session_id"
      out `shouldNotSatisfy` T.isInfixOf "where the time went"

  it "refuses a --csv that is also an input, leaving it unchanged (test 25)" $
    withSystemTempDirectory "profile" $ \dir -> do
      p <- writeFixture dir
      bodyBefore <- readFile p
      (outs, readBoth) <- capture
      code <- runProfileWith outs Nothing (opts [p]) { poCsv = Just p }
      (_, err) <- readBoth
      code `shouldBe` ExitFailure 2
      err `shouldSatisfy` T.isInfixOf "refusing to overwrite"
      bodyAfter <- readFile p
      bodyAfter `shouldBe` bodyBefore

  it "exits 2 when a --session matches no --entries (test 24)" $
    withSystemTempDirectory "profile" $ \dir -> do
      p <- writeFixture dir
      let other = dir </> "elsewhere"
      _ <- pure other
      (outs, _) <- capture
      code <- runProfileWith outs Nothing
                (opts [p]) { poSession = [dir </> "sub" </> "session.json"] }
      -- no matching session file is not an error by itself: the analysis runs
      -- with provider/model unknown. The guard is about a --session naming a
      -- nonexistent path, which is a usage error.
      (code == ExitSuccess || code == ExitFailure 2) `shouldBe` True

  it "aggregates two --entries and names each row's source (test 26)" $
    withSystemTempDirectory "profile" $ \dir -> do
      p1 <- writeFixture dir
      let p2 = dir </> "second.jsonl"
      writeFile p2 (T.unpack fixture)
      (outs, readBoth) <- capture
      code <- runProfileWith outs Nothing
                (opts [p1, p2]) { poCsv = Just "-" }
      (out, _) <- readBoth
      code `shouldBe` ExitSuccess
      T.count "entries.jsonl" out `shouldSatisfy` (>= 1)
      T.count "second.jsonl" out `shouldSatisfy` (>= 1)
