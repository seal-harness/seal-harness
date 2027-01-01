{-# LANGUAGE OverloadedStrings #-}
module Seal.TestHelpers.TimingFormatter
  ( timingFormatter
  , TimingEntry (..)
  ) where

import Control.Concurrent (forkIO, killThread, threadDelay)
import Control.Concurrent.STM
import Control.Exception (SomeException, try)
import Control.Monad (forM_, unless, void, when)
import Data.IORef
import Data.List (sortBy)
import Data.Ord (Down (..), comparing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import GHC.Clock (getMonotonicTime)
import System.Directory (getCurrentDirectory)
import System.Environment (lookupEnv)
import System.IO (hFlush, hPutStrLn, stderr)
import System.FilePath ((</>))
import Text.Printf (printf)
import Text.Read (readMaybe)

import Test.Hspec.Core.Format
  ( Event (..)
  , Format
  , FormatConfig (..)
  , Item (..)
  , Result (..)
  , Seconds (..)
  )
import Test.Hspec.Core.Formatters.V2 (formatterToFormat, specdoc)

data TimingEntry = TimingEntry
  { tePath :: !Text
  , teDuration :: !Double
  , teResult :: !Char
  }

data TimingState = TimingState
  { tsEntries :: !(TVar [TimingEntry])
  , tsTimingFile :: !FilePath
  , tsRunningFile :: !FilePath
  , tsCurrent :: !(TVar (Maybe Text))
  , tsCurrentStart :: !(TVar Double)
  , tsRunStart :: !(IORef Double)
  , tsCount :: !(TVar Int)
  , tsExpectedTotal :: !(TVar Int)
  }

resolveOutputPaths :: IO (FilePath, FilePath)
resolveOutputPaths = do
  cwd <- try @SomeException getCurrentDirectory
  pure $ case cwd of
    Right d -> (d </> "test-timings.txt", d </> "currently-running.txt")
    Left _ -> ("test-timings.txt", "currently-running.txt")

timingFormat :: TimingState -> Int -> Int -> FormatConfig -> IO Format
timingFormat st slowCount heartbeatSecs cfg = do
  baseFormat <- formatterToFormat specdoc cfg
  hbTid <- forkIO (heartbeat st heartbeatSecs)
  _ <- try @SomeException $ TIO.writeFile (tsTimingFile st)
    "duration_secs\tresult\ttest_path\n"
  pure $ \event -> do
    baseFormat event
    case event of
      Started ->
        atomically $ writeTVar (tsExpectedTotal st)
          (formatConfigExpectedTotalCount cfg)
      ItemStarted path -> do
        let p = formatPath path
        now <- getMonotonicSeconds st
        atomically $ do
          writeTVar (tsCurrent st) (Just p)
          writeTVar (tsCurrentStart st) now
        _ <- try @SomeException $ TIO.writeFile (tsRunningFile st) p
        pure ()
      ItemDone path item -> do
        let dur = case itemDuration item of Seconds d -> d
            result = case itemResult item of
              Success -> '.'
              Pending{} -> 'p'
              Failure{} -> 'F'
            entry = TimingEntry
              { tePath = formatPath path
              , teDuration = dur
              , teResult = result
              }
        atomically $ do
          modifyTVar' (tsEntries st) (entry :)
          modifyTVar' (tsCount st) (+ 1)
          writeTVar (tsCurrent st) Nothing
        appendTimingFile (tsTimingFile st) entry
        _ <- try @SomeException $ TIO.writeFile (tsRunningFile st) ""
        when (dur >= 1.0) $
          hPutStrLn stderr $ "  [slow] " <> formatDuration dur <> "  ["
            <> [result] <> "]  " <> T.unpack (tePath entry)
      Done _allItems -> do
        killThread hbTid
        _ <- try @SomeException $ TIO.writeFile (tsRunningFile st) ""
        entries <- readTVarIO (tsEntries st)
        let sorted = sortBy (comparing (Down . teDuration)) entries
            topN = take slowCount sorted
        unless (null topN) $ do
          hPutStrLn stderr ""
          hPutStrLn stderr "=== Slowest test cases ==="
          forM_ (zip [1 :: Int ..] topN) $ \(i, e) ->
            hPutStrLn stderr (formatTimingLine i e)
          hPutStrLn stderr ""
      _ -> pure ()

heartbeat :: TimingState -> Int -> IO ()
heartbeat st interval = loop
  where
    loop = do
      threadDelay (interval * 1_000_000)
      mPath <- readTVarIO (tsCurrent st)
      case mPath of
        Nothing -> pure ()
        Just p -> do
          start <- readTVarIO (tsCurrentStart st)
          now <- getMonotonicSeconds st
          let elapsed = now - start
          count <- readTVarIO (tsCount st)
          total <- readTVarIO (tsExpectedTotal st)
          let progress = if total > 0
                then printf " (%d/%d)" count total
                else printf " (%d)" count
          hPutStrLn stderr $ "  [heartbeat] " <> formatDuration elapsed
            <> " running" <> progress <> "  "
            <> T.unpack p
          hFlush stderr
      loop

appendTimingFile :: FilePath -> TimingEntry -> IO ()
appendTimingFile dest entry =
  void $ try @SomeException $ TIO.appendFile dest line
  where
    line = T.pack (show (teDuration entry)) <> "\t"
      <> T.singleton (teResult entry) <> "\t"
      <> tePath entry <> "\n"

getMonotonicSeconds :: TimingState -> IO Double
getMonotonicSeconds st = do
  start <- readIORef (tsRunStart st)
  now <- getMonotonicTime
  pure (now - start)

timingFormatter :: IO (FormatConfig -> IO Format)
timingFormatter = do
  (timingFile, runningFile) <- resolveOutputPaths
  entries <- newTVarIO []
  current <- newTVarIO Nothing
  currentStart <- newTVarIO 0
  runStart <- getMonotonicTime >>= newIORef
  count <- newTVarIO 0
  expectedTotal <- newTVarIO 0
  let st = TimingState
        { tsEntries = entries
        , tsTimingFile = timingFile
        , tsRunningFile = runningFile
        , tsCurrent = current
        , tsCurrentStart = currentStart
        , tsRunStart = runStart
        , tsCount = count
        , tsExpectedTotal = expectedTotal
        }
  slowCount <- getSlowCount
  timingFormat st slowCount <$> getHeartbeatSecs

getSlowCount :: IO Int
getSlowCount = do
  mVal <- lookupEnv "SEAL_TEST_SLOW_COUNT"
  case mVal of
    Nothing -> pure 20
    Just s -> case readMaybe s of
      Just n | n > 0 -> pure n
      _ -> pure 20

getHeartbeatSecs :: IO Int
getHeartbeatSecs = do
  mVal <- lookupEnv "SEAL_TEST_HEARTBEAT_SECS"
  case mVal of
    Nothing -> pure 10
    Just s -> case readMaybe s of
      Just n | n > 0 -> pure n
      _ -> pure 10

formatPath :: ([String], String) -> Text
formatPath (groups, name) =
  T.intercalate " > " (map T.pack groups <> [T.pack name])

formatTimingLine :: Int -> TimingEntry -> String
formatTimingLine rank entry =
  T.unpack $ T.pack (show rank) <> ". "
    <> T.pack (formatDuration (teDuration entry))
    <> "  ["
    <> T.singleton (teResult entry)
    <> "]  "
    <> tePath entry

formatDuration :: Double -> String
formatDuration secs
  | secs < 60 = printf "%.3fs" secs
  | secs < 3600 =
      let mins = floor (secs / 60) :: Int
          rest = secs - fromIntegral mins * 60
      in printf "%dm%05.2fs" mins rest
  | otherwise =
      let hrs = floor (secs / 3600) :: Int
          rest = secs - fromIntegral hrs * 3600
          mins = floor (rest / 60) :: Int
          secs' = rest - fromIntegral mins * 60
      in printf "%dh%02dm%05.2fs" hrs mins secs'
