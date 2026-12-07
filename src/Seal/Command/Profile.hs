{-# LANGUAGE OverloadedStrings #-}
-- | @seal profile@ — read transcript files the operator names and report where
-- the time went.
--
-- Deliberately generic: no default paths, no @~/.seal@ discovery, no
-- session-id resolution. Given the same file contents in a different directory
-- it produces the same output, which is what lets it profile a transcript
-- copied off another machine and what keeps the analysis testable without a
-- filesystem layout.
--
-- It is a human-driven CLI subcommand, **not an opcode**, and it writes only
-- the @--csv@ path. The operator ruled on this explicitly (requirements,
-- "Operator ruling 2026-12-06"); a source-grep test fails in CI if any module
-- under @src/Seal/ISA/@, @src/Seal/Gateway/@ or @src/Seal/Agent/@ ever imports
-- it.
--
-- @runProfile@ *returns* an 'ExitCode' rather than exiting, mirroring
-- 'Seal.Command.AccessControl.runAccessControl', so every code is assertable
-- in-process.
module Seal.Command.Profile
  ( runProfile
  , runProfileWith
  , Outputs (..)
  , defaultOutputs
  , buildReportInput
  ) where

import Data.Aeson (decode)
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.ByteString.Builder (Builder)
import Data.Text.IO qualified as TIO
import Data.Time (diffUTCTime)
import System.Directory (doesFileExist)
import System.Exit (ExitCode (..))
import System.FilePath (takeBaseName, takeDirectory)
import System.IO (stderr)

import Seal.Config.Paths (SealPaths)
import Seal.Core.Types (sessionIdText)
import Seal.Profile.Analyse
  ( Source (..), analyseSource, decodeEntries )
import Seal.Profile.Render
  ( Quality (..), ReportInput (..), SourceSummary (..), emptyQuality
  , renderCsvBuilder, renderReport )
import Seal.Profile.Types (Category (..), ProfileRow (..), sanitizeField)
import Seal.Transcript.Entries (EntryRecord (..))
import Seal.Types.Command (ProfileOptions (..))
import Seal.Profile.Write
  ( checkNotInput, renderWriteError, writeCsvFile, writeCsvStdout )
import Seal.Session.Meta (SessionMeta (..))
import Seal.Util.StrictIO (readFileTextStrict)

-- | Where the text report and diagnostics go, so a test can capture them.
data Outputs = Outputs
  { outText  :: Text -> IO ()
  , outErr   :: Text -> IO ()
  , outCsv   :: Builder -> IO ()
    -- ^ The @--csv -@ sink. Separate from 'outText' so the two can never be
    -- confused, and injectable: 'writeCsvStdout' writes real stdout, which
    -- would make the @--csv -@ contract untestable in-process.
  } deriving stock ()

-- | The real process outputs.
defaultOutputs :: Outputs
defaultOutputs = Outputs
  { outText = TIO.putStr
  , outErr = TIO.hPutStr stderr
  , outCsv = writeCsvStdout
  }

-- | Run the command, returning its exit code.
runProfile :: ProfileOptions -> IO ExitCode
runProfile = runProfileWith defaultOutputs Nothing

-- | The testable form: injectable outputs and an optional 'SealPaths' for
-- reading @session.json@. 'Nothing' means "no @--session@ support was
-- supplied" — the analysis still runs, reporting provider/model/channel as
-- unknown and detecting no sub-agents.
runProfileWith :: Outputs -> Maybe SealPaths -> ProfileOptions -> IO ExitCode
runProfileWith outs _mPaths opts = do
  if null (poEntries opts)
    then usage "seal profile: at least one --entries FILE is required"
    else if poTop opts < 0
      then usage "seal profile: --top must be >= 0"
      else go
  where
    usage msg = outErr outs (msg <> "\n") >> pure (ExitFailure 2)

    go = do
      entriesExist <- mapM doesFileExist (poEntries opts)
      case [ p | (p, ok) <- zip (poEntries opts) entriesExist, not ok ] of
        (bad : _) -> usage ("seal profile: cannot read " <> T.pack bad
                              <> ": no such file")
        [] -> do
          -- Self-overwrite guard before anything is written.
          case poCsv opts of
            Just csvPath | csvPath /= "-" -> do
              guard <- checkNotInput csvPath (poEntries opts <> poSession opts)
              case guard of
                Left err -> do
                  outErr outs (renderWriteError err <> "\n")
                  pure (ExitFailure 2)
                Right () -> proceed
            _ -> proceed

    proceed = do
      sources <- mapM loadSource (poEntries opts)
      case sources of
        [] -> do
          outText outs "seal profile: no events to analyse\n"
          pure ExitSuccess
        _ | all (null . srcEntries) sources -> do
              outErr outs "seal profile: no parseable events in the given files\n"
              pure ExitSuccess
        _ -> do
          let rows  = concatMap analyseSource sources
              input = buildReportInput (poTop opts) sources rows
              csvB   = renderCsvBuilder input
          case poCsv opts of
            Just "-" -> do
              -- Stdout carries the CSV and nothing else (Done-when 3); the
              -- data-quality block goes to stderr so constraint 6 still holds.
              outCsv outs csvB
              outErr outs (qualityBlock input)
              pure ExitSuccess
            Just path -> do
              written <- writeCsvFile path csvB
              case written of
                Left err -> do
                  outErr outs (renderWriteError err <> "\n")
                  pure (ExitFailure 1)
                Right () -> do
                  outText outs (renderReport input)
                  pure ExitSuccess
            Nothing -> do
              outText outs (renderReport input)
              pure ExitSuccess

    qualityBlock input =
      let srcCount = length (riSources input)
      in "sources read: " <> T.pack (show srcCount) <> "\n"

    loadSource path = do
      body <- readFileTextStrict path
      let (es, bad) = decodeEntries body
      sess <- loadSessionFor path
      pure Source
        { srcPath = T.pack path
        , srcSessionId = maybe (Just (T.pack (takeBaseName (takeDirectory path))))
                               (Just . sessionIdText . smId) sess
        , srcParent = do m <- sess
                         sessionIdText <$> smParent m
        , srcProvider = smProvider <$> sess
        , srcModel = smModel <$> sess
        , srcChannel = smChannel <$> sess
        , srcRepo = sess >>= smRepoUrl
        , srcEntries = es
        , srcBadLines = bad
        }

    -- A --session file supplies a source when it lives in the same directory
    -- as that --entries file.
    loadSessionFor entriesPath = do
      let dir = takeDirectory entriesPath
      case [ p | p <- poSession opts, takeDirectory p == dir ] of
        (p : _) -> readSessionJson p
        [] -> pure Nothing

    readSessionJson p = do
      exists <- doesFileExist p
      if not exists then pure Nothing else do
        body <- readFileTextStrict p
        pure (decode (BL.fromStrict (TE.encodeUtf8 body)))

-- | Assemble the render input from the analysed sources.
buildReportInput :: Int -> [Source] -> [ProfileRow] -> ReportInput
buildReportInput top sources rows = ReportInput
  { riSources = map summarise sources
  , riRows = rows
  , riQuality = quality
  , riTop = top
  }
  where
    summarise s = SourceSummary
      { ssPath = sanitizeField 512 (srcPath s)
      , ssSessionId = srcSessionId s
      , ssParent = srcParent s
      , ssProvider = srcProvider s
      , ssModel = srcModel s
      , ssChannel = srcChannel s
      , ssRepo = srcRepo s
      , ssSpanMs = spanOf s
      -- Count DISTINCT turn numbers, not rows in turn 1. The old expression
      -- counted every row of turn 1, which printed 318 turns for a 3-turn
      -- session: a 106x overcount shown to the operator.
      , ssTurns = length (distinctOf [ prTurn r | r <- rows, prSource r == srcPath s ])
      , ssModelCalls = length [ () | r <- rows, prSource r == srcPath s
                                    , prCategory r == CatModel ]
      , ssToolCalls = length [ () | r <- rows, prSource r == srcPath s
                                   , prCategory r == CatTool ]
      , ssHumanWaits = length [ () | r <- rows, prSource r == srcPath s
                                    , prCategory r == CatHumanWait ]
      , ssSubAgents = 0
      }
    spanOf s = case map erTimestamp (srcEntries s) of
      [] -> 0
      ts -> msBetween (minimum ts) (maximum ts)

    msBetween a b = max 0 (round (realToFrac (diffUTCTime b a) * 1000 :: Double))

    quality = emptyQuality
      { qBadLines = sum (map srcBadLines sources)
      , qSubAgentSources = length [ () | s <- sources, isJust (srcParent s) ]
      , qHadSession = any ((/= Nothing) . srcSessionId) sources
      }


-- | Distinct values, preserving first-seen order.
distinctOf :: Ord a => [a] -> [a]
distinctOf = foldr (\x acc -> if x `elem` acc then acc else x : acc) []