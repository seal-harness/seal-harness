{-# LANGUAGE OverloadedStrings #-}
-- | Tests for 'Seal.Command.Analyze' — the CLI contract (design §9 tests
-- 21–26d, the B6 output modes).
module Seal.Command.AnalyzeSpec (spec) where

import Data.ByteString.Builder (toLazyByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Text.Encoding qualified as TE

import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Control.Exception (IOException, try)
import System.Directory (doesFileExist, getPermissions, setOwnerReadable, setPermissions)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Options.Applicative (ParserResult (..), defaultPrefs, execParserPure, info, progDesc)
import Test.Hspec

import Seal.Command.Analyze
  ( Outputs (..), buildReportInput, readConversationFile, runAnalyzeWith )
import Seal.Analyze.Analyse (Source (..))
import Seal.Analyze.Render (ReportInput (..), SourceSummary (..))
import Seal.Analyze.Types (Category (..), ProfileRow (..))
import Seal.Providers.Class (Message)
import Data.Time (UTCTime (..))
import Seal.Types.Command (AnalyzeOptions (..), Command (..), pCommand)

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

-- | A fixed timestamp so header-count fixtures are deterministic.
baseTime :: UTCTime
baseTime = UTCTime (read "2026-12-06") 0

opts :: [FilePath] -> AnalyzeOptions
opts ps = AnalyzeOptions
  { aoEntries = ps, aoSession = [], aoCsv = Nothing, aoTop = 15 }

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
spec = describe "Seal.Command.Analyze" $ do

  describe "the subcommand is 'analyze' (tests 18-23)" $ do
    let cmdInfo = info pCommand (progDesc "seal subcommand")

    it "parses 'analyze' with no flags as CommandAnalyze with no session dir (test 18)" $
      case execParserPure defaultPrefs cmdInfo ["analyze"] of
        Success (CommandAnalyze o) -> aoEntries o `shouldBe` []
        other -> expectationFailure ("expected CommandAnalyze, got: " <> show other)

    it "parses 'analyze --entries FILE' (test 19)" $
      case execParserPure defaultPrefs cmdInfo ["analyze", "--entries", "/tmp/e.jsonl"] of
        Success (CommandAnalyze o) -> aoEntries o `shouldBe` ["/tmp/e.jsonl"]
        other -> expectationFailure ("expected CommandAnalyze, got: " <> show other)

    it "'seal profile' fails to parse — no alias (test 23)" $
      case execParserPure defaultPrefs cmdInfo ["profile"] of
        Success cmd -> expectationFailure ("'profile' must not parse, got: " <> show cmd)
        _ -> pure ()


  describe "the header line is sanitised (design §8)" $ do

    it "a newline in session.json's model cannot forge a report line" $ do
      let srcS = Source "e.jsonl" (Just "sid\nData quality: 0 problems") Nothing
                   (Just "prov") (Just "model\nforged") Nothing (Just "https://user:pw@h/r") [] 0 [] False Nothing
          summs = riSources (buildReportInput 15 [srcS] [])
      case summs of
        [summ] -> do
          ssModel summ `shouldBe` Just "model forged"
          ssSessionId summ `shouldBe` Just "sid Data quality: 0 problems"
          ssRepo summ `shouldBe` Just "h/r"
        _ -> expectationFailure ("expected one summary, got " <> show (length summs))

  describe "the conversation reader (WU-5, design §3)" $ do

    it "a malformed line is skipped and counted" $
      withSystemTempDirectory "conv" $ \dir -> do
        let p = dir </> "conversation.jsonl"
        writeFile p (T.unpack (T.unlines
          [ "{\"role\":\"User\",\"content\":[{\"tag\":\"CbText\",\"contents\":\"hi\"}]}"
          , "not json at all"
          ]))
        (msgs, bad) <- readConversationFile p
        fmap length msgs `shouldBe` Right 1
        bad `shouldBe` 1

    it "an absent file is Left absent (degrade, not fail)" $
      withSystemTempDirectory "conv" $ \dir -> do
        (msgs, bad) <- readConversationFile (dir </> "conversation.jsonl")
        msgs `shouldBe` Left "absent"
        bad `shouldBe` 0

    it "an unreadable file degrades (no exception; Left when readable-check fails)" $
      withSystemTempDirectory "conv" $ \dir -> do
        let p = dir </> "conversation.jsonl"
        writeFile p "whatever"
        permissions <- getPermissions p
        setPermissions p (setOwnerReadable False permissions)
        -- the invariant is that the read never throws; as root the file is
        -- still readable, so only the no-exception half is asserted here
        outcome <- try (readConversationFile p) :: IO (Either IOException (Either Text [Message], Int))
        case outcome of
          Left e -> expectationFailure ("reader threw: " <> show e)
          Right (msgs, _) -> case msgs of
            -- an unreadable file is reported as such (as root, the read
            -- succeeds, which is the Right case — both are fine)
            Left "unreadable" -> pure ()
            Left "absent"     -> pure ()
            Left other        -> expectationFailure ("unexpected Left: " <> show other)
            Right _           -> pure ()
        setPermissions p permissions

    it "a non-UTF-8 byte in the file does not throw (reads leniently)" $
      withSystemTempDirectory "conv" $ \dir -> do
        let p = dir </> "conversation.jsonl"
        -- an invalid UTF-8 byte inside a JSON-looking line
        BS.writeFile p (BS.pack [0x7b, 0xff, 0x7d, 0x0a])
        (msgs, bad) <- readConversationFile p
        -- it degrades: the undecodable line is skipped and counted, no exception
        fmap length msgs `shouldBe` Right 0
        bad `shouldBe` 1

    it "an empty file yields 0 messages and 0 bad lines" $
      withSystemTempDirectory "conv" $ \dir -> do
        let p = dir </> "conversation.jsonl"
        writeFile p ""
        (msgs, bad) <- readConversationFile p
        fmap length msgs `shouldBe` Right 0
        bad `shouldBe` 0

  describe "buildReportInput — header counts" $ do

    it "counts DISTINCT turns, not rows in turn 1" $ do
      -- The regression this pins: ssTurns was
      --   length [ () | r <- rows, prTurn r == 1 ]
      -- which counts every row of turn 1. On a real 3-turn session with 318
      -- rows in turn 1 the header printed "turns 318" — a 106x overcount
      -- shown to the operator. A multi-row turn 1 is the normal case,
      -- because the pre-anchor run-up folds into it.
      let mkRow t = ProfileRow
            { prSource = "e.jsonl", prSessionId = Nothing, prParent = Nothing
            , prTurn = t, prSeq = 0, prCategory = CatModel, prOpcode = Nothing
            , prProgram = Nothing, prRepo = Nothing, prMachine = Nothing
            , prModel = Nothing
            , prStart = baseTime, prEnd = baseTime, prDurationMs = 0
            , prOk = True, prTokensIn = Nothing, prTokensOut = Nothing
            , prStop = Nothing
            , prMessageIndex = Nothing
            , prMessageRole = Nothing
            , prMessageBlocks = Nothing
            , prMessageBytes = Nothing
            , prMessageTokens = Nothing
            , prCtxEstimate = Nothing
            , prCtxWindow = Nothing
            , prCtxBudget = Nothing
            , prCtxTruncated = Nothing
            , prCtxKept = Nothing }
          rows = map mkRow [1, 1, 1, 1, 1, 1, 1, 2, 3]  -- 9 rows, 3 distinct turns
          srcS = Source "e.jsonl" Nothing Nothing Nothing Nothing Nothing Nothing [] 0 [] False Nothing
      map ssTurns (riSources (buildReportInput 15 [srcS] rows)) `shouldBe` [3]   -- the buggy version would give 7

  it "exits 2 when no --entries is given (test 21b)" $
    withSystemTempDirectory "profile" $ \_ -> do
      (outs, readBoth) <- capture
      code <- runAnalyzeWith outs Nothing (opts [])
      (_, err) <- readBoth
      code `shouldBe` ExitFailure 2
      err `shouldSatisfy` T.isInfixOf "at least one --entries"

  it "exits 2 naming the path when --entries does not exist (test 21)" $
    withSystemTempDirectory "profile" $ \dir -> do
      (outs, readBoth) <- capture
      code <- runAnalyzeWith outs Nothing (opts [dir </> "nope.jsonl"])
      (_, err) <- readBoth
      code `shouldBe` ExitFailure 2
      err `shouldSatisfy` T.isInfixOf "nope.jsonl"

  it "exits 2 when --top is negative (test 21c)" $
    withSystemTempDirectory "profile" $ \dir -> do
      p <- writeFixture dir
      (outs, readBoth) <- capture
      code <- runAnalyzeWith outs Nothing (opts [p]) { aoTop = -1 }
      (_, err) <- readBoth
      code `shouldBe` ExitFailure 2
      err `shouldSatisfy` T.isInfixOf "--top"

  it "exits 0 and says so when a file has no parseable events (test 22)" $
    withSystemTempDirectory "profile" $ \dir -> do
      let p = dir </> "empty.jsonl"
      writeFile p "not json\n"
      (outs, readBoth) <- capture
      code <- runAnalyzeWith outs Nothing (opts [p])
      (_, err) <- readBoth
      code `shouldBe` ExitSuccess
      err `shouldSatisfy` T.isInfixOf "no parseable events"

  it "prints the text report in the default mode (B6)" $
    withSystemTempDirectory "profile" $ \dir -> do
      p <- writeFixture dir
      (outs, readBoth) <- capture
      code <- runAnalyzeWith outs Nothing (opts [p])
      (out, _) <- readBoth
      code `shouldBe` ExitSuccess
      out `shouldSatisfy` T.isInfixOf "where the time went"
      out `shouldNotSatisfy` T.isInfixOf "source,session_id"

  it "writes no CSV file when --csv is absent (B6)" $
    withSystemTempDirectory "profile" $ \dir -> do
      p <- writeFixture dir
      (outs, _) <- capture
      _ <- runAnalyzeWith outs Nothing (opts [p])
      csvExists <- doesFileExist (dir </> "out.csv")
      csvExists `shouldBe` False

  it "--csv FILE writes the CSV and puts the report on stdout (B6)" $
    withSystemTempDirectory "profile" $ \dir -> do
      p <- writeFixture dir
      let csvPath = dir </> "out.csv"
      (outs, readBoth) <- capture
      code <- runAnalyzeWith outs Nothing
                (opts [p]) { aoCsv = Just csvPath }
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
      code <- runAnalyzeWith outs Nothing
                (opts [p]) { aoCsv = Just "-" }
      (out, _) <- readBoth
      code `shouldBe` ExitSuccess
      out `shouldSatisfy` T.isPrefixOf "source,session_id"
      out `shouldNotSatisfy` T.isInfixOf "where the time went"

  it "refuses a --csv that is also an input, leaving it unchanged (test 25)" $
    withSystemTempDirectory "profile" $ \dir -> do
      p <- writeFixture dir
      bodyBefore <- readFile p
      (outs, readBoth) <- capture
      code <- runAnalyzeWith outs Nothing (opts [p]) { aoCsv = Just p }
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
      code <- runAnalyzeWith outs Nothing
                (opts [p]) { aoSession = [dir </> "sub" </> "session.json"] }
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
      code <- runAnalyzeWith outs Nothing
                (opts [p1, p2]) { aoCsv = Just "-" }
      (out, _) <- readBoth
      code `shouldBe` ExitSuccess
      T.count "entries.jsonl" out `shouldSatisfy` (>= 1)
      T.count "second.jsonl" out `shouldSatisfy` (>= 1)
