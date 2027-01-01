{-# LANGUAGE OverloadedStrings #-}
module Seal.Command.Analyze
  ( runAnalyze
  , runAnalyzeWith
  , Outputs (..)
  , defaultOutputs
  , buildReportInput
  , readConversationFile
  ) where

import Data.Aeson (decode)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Either (fromRight)
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.ByteString.Builder (Builder)
import Data.Text.IO qualified as TIO
import Data.Time (diffUTCTime)
import Control.Exception (IOException, try)
import Control.Monad (filterM)
import System.Directory (doesDirectoryExist, doesFileExist)
import System.Exit (ExitCode (..))
import System.FilePath (takeBaseName, (</>))
import System.IO (stderr)

import Seal.Config.Paths (SealPaths (..), getSealPaths)
import Seal.Core.Types (sessionIdText)
import Seal.Analyze.Analyse
  ( Source (..), analyseSourceWith, decodeEntries, sanitizeRepo )
import Seal.Analyze.Context (ContextResult (ctxAbsentConv), analyseContext)
import Seal.Analyze.Render
  ( Quality (..), ReportInput (..), SourceSummary (..), emptyQuality
  , renderCsvBuilder, renderReport )
import Seal.Analyze.Types (Category (..), ProfileRow (..), sanitizeFieldNamed)
import Seal.Transcript.Conv (readConversation)
import Seal.Providers.Class (Message)
import Seal.Transcript.Entries (EntryRecord (..))
import Seal.Types.Command (AnalyzeOptions (..))
import Seal.Analyze.Write
  ( WriteError (..), checkNotInput, isInsideDir, renderWriteError, writeCsvFile
  , writeCsvStdout )
import Seal.Session.Meta (SessionMeta (..))
import Seal.Util.StrictIO (readFileStrict, readFileTextStrict)

readConversationFile :: FilePath -> IO (Either Text [Message], Int)
readConversationFile path = do
  exists <- doesFileExist path
  if not exists
    then pure (Left "absent", 0)
    else do
      eBody <- try (readFileStrict path) :: IO (Either IOException BL.ByteString)
      case eBody of
        Left _ -> pure (Left "unreadable", 0)
        Right body ->
          let bs = BL.toStrict body
              ls = filter (not . BS.null) (BS.split 0x0a bs)
              msgs = readConversation bs
          in pure (Right msgs, max 0 (length ls - length msgs))

data Outputs = Outputs
  { outText  :: Text -> IO ()
  , outErr   :: Text -> IO ()
  , outCsv   :: Builder -> IO ()
  } deriving stock ()

defaultOutputs :: Outputs
defaultOutputs = Outputs
  { outText = TIO.putStr
  , outErr = TIO.hPutStr stderr
  , outCsv = writeCsvStdout
  }

runAnalyze :: AnalyzeOptions -> IO ExitCode
runAnalyze = runAnalyzeWith defaultOutputs Nothing

runAnalyzeWith :: Outputs -> Maybe SealPaths -> AnalyzeOptions -> IO ExitCode
runAnalyzeWith outs mPaths opts
  | null (aoSessionDir opts) =
      usage "seal analyze: at least one --session-dir DIR is required"
  | aoTop opts < 0 = usage "seal analyze: --top must be >= 0"
  | otherwise = resolveDirs (aoSessionDir opts)
  where
    usage msg = outErr outs (msg <> "\n") >> pure (ExitFailure 2)

    resolveDirs dirs = do
      bad <- filterM (fmap not . doesDirectoryExist) dirs
      case bad of
        (p : _) -> usage ("seal analyze: cannot read " <> T.pack p
                            <> ": no such directory")
        [] -> do
          missing <- filterM (fmap not . doesFileExist . (</> "entries.jsonl")) dirs
          case missing of
            (d : _) -> usage ("seal analyze: " <> T.pack d
                                <> " is not a session directory (no entries.jsonl)")
            [] -> checkCsvThenGo dirs

    inputFiles dirs =
      [ dir </> f | dir <- dirs, f <- ["entries.jsonl", "conversation.jsonl", "session.json"] ]

    checkCsvThenGo dirs =
      case aoCsv opts of
        Just csvPath | csvPath /= "-" -> do
          home <- maybe getSealPaths pure mPaths
          insideHome <- isInsideDir (spHome home) csvPath
          if insideHome
            then do
              outErr outs (renderWriteError (WriteInsideHome csvPath (spHome home)) <> "\n")
              pure (ExitFailure 2)
            else do
              guard <- checkNotInput csvPath (inputFiles dirs)
              case guard of
                Left err -> do
                  outErr outs (renderWriteError err <> "\n")
                  pure (ExitFailure 2)
                Right () -> go dirs
        _ -> go dirs

    go dirs = do
      sources <- mapM loadSource dirs
      if all (null . srcEntries) sources
        then do
          outErr outs "seal analyze: no parseable events in the given files\n"
          pure ExitSuccess
        else do
          loaded <- mapM attachConversation sources
          let ctxs = [ (srcPath s, (ctxOf s) { ctxAbsentConv = srcAbsentConv s })
                     | s <- loaded ]
              rows = concatMap (\s -> analyseSourceWith (ctxOf s) s) loaded
              input = (buildReportInput (aoTop opts) loaded rows)
                        { riContexts = ctxs }
              csvB = renderCsvBuilder input
          case aoCsv opts of
            Just "-" -> do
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

    providerOf s = fromMaybe "" (srcProvider s)
    ctxOf s = analyseContext (providerOf s) (srcEntries s) (srcMessages s)

    qualityBlock input =
      let srcCount = length (riSources input)
      in "sources read: " <> T.pack (show srcCount) <> "\n"

    loadSource dir = do
      body <- readFileTextStrict (dir </> "entries.jsonl")
      let (es, bad) = decodeEntries body
      sess <- readSessionJson (dir </> "session.json")
      pure Source
        { srcPath = T.pack dir
        , srcSessionId = maybe (Just (T.pack (takeBaseName dir)))
                               (Just . sessionIdText . smId) sess
        , srcParent = do m <- sess
                         sessionIdText <$> smParent m
        , srcProvider = smProvider <$> sess
        , srcModel = smModel <$> sess
        , srcChannel = smChannel <$> sess
        , srcRepo = sess >>= smRepoUrl
        , srcEntries = es
        , srcBadLines = bad
        , srcMessages = []
        , srcAbsentConv = False
        , srcConvBadLines = Nothing
        }

    readSessionJson p = do
      exists <- doesFileExist p
      if not exists then pure Nothing else do
        body <- readFileTextStrict p
        pure (decode (BL.fromStrict (TE.encodeUtf8 body)))

    attachConversation s = do
      (msgs, bad) <- readConversationFile
        (T.unpack (srcPath s) </> "conversation.jsonl")
      pure s { srcMessages = fromRight [] msgs
             , srcAbsentConv = case msgs of Left "absent" -> True; _ -> False
             , srcConvBadLines = if rightMsgs msgs then Just bad else Nothing }
    rightMsgs (Right _) = True
    rightMsgs _ = False

buildReportInput :: Int -> [Source] -> [ProfileRow] -> ReportInput
buildReportInput top sources rows = ReportInput
  { riSources = map summarise sources
  , riRows = rows
  , riQuality = quality
  , riTop = top
  , riContexts = []
  }
  where
    summarise s = SourceSummary
      { ssPath = sanitizeFieldNamed "ssPath" (srcPath s)
      , ssSessionId = sanitizeFieldNamed "ssSessionId" <$> srcSessionId s
      , ssParent = sanitizeFieldNamed "ssParent" <$> srcParent s
      , ssProvider = sanitizeFieldNamed "ssProvider" <$> srcProvider s
      , ssModel = sanitizeFieldNamed "ssModel" <$> srcModel s
      , ssChannel = sanitizeFieldNamed "ssChannel" <$> srcChannel s
      , ssRepo = sanitizeRepo <$> srcRepo s
      , ssSpanMs = spanOf s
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
          + sum [ n | s <- sources, Just n <- [srcConvBadLines s] ]
      , qConvAbsent = length [ () | s <- sources, srcAbsentConv s ]
      , qSubAgentSources = length [ () | s <- sources, isJust (srcParent s) ]
      , qHadSession = any ((/= Nothing) . srcSessionId) sources
      }


distinctOf :: Ord a => [a] -> [a]
distinctOf = foldr (\x acc -> if x `elem` acc then acc else x : acc) []