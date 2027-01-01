module Seal.TestHelpers.SshAgentGuard
  ( withNoLeakedSshAgents
  , sshAgentProcesses
  , isLaunchdAgent
  , pidAlive
  , waitPidGone
  ) where

import Control.Concurrent (threadDelay)
import Control.Exception (finally, try)
import Control.Monad (unless)
import Data.Char (isSpace)
import Data.Maybe (mapMaybe)
import Data.Set qualified as Set
import System.Exit (ExitCode (..), exitFailure)
import System.FilePath (takeFileName)
import System.IO (hPutStrLn, stderr)
import System.Posix.Signals (sigKILL, sigTERM, signalProcess)
import System.Process (proc, readCreateProcessWithExitCode)
import Text.Read (readMaybe)

withNoLeakedSshAgents :: IO () -> IO ()
withNoLeakedSshAgents action = do
  before <- Set.fromList . map fst <$> sshAgentProcesses
  action `finally` do
    after <- sshAgentProcesses
    let leaked =
          [ entry
          | entry@(pid, cmd) <- after
          , not (pid `Set.member` before)
          , not (isLaunchdAgent cmd)
          ]
    unless (null leaked) $ do
      mapM_ terminate leaked
      hPutStrLn stderr (renderLeak leaked)
      exitFailure
  where
    terminate (pid, _) = do
      _ <- try @IOError (signalProcess sigTERM (fromIntegral pid))
      gone <- waitPidGone pid
      unless gone $ do
        _ <- try @IOError (signalProcess sigKILL (fromIntegral pid))
        _ <- waitPidGone pid
        pure ()

sshAgentProcesses :: IO [(Int, String)]
sshAgentProcesses = do
  eRes <- try @IOError
    (readCreateProcessWithExitCode (proc "ps" ["-axo", "pid=,command="]) "")
  pure $ case eRes of
    Left _ioErr -> []
    Right (ExitSuccess, out, _err) -> mapMaybe parseLine (lines out)
    Right _ -> []
  where
    parseLine l = case words l of
      (pidStr : argv@(_ : _))
        | Just pid <- readMaybe pidStr
        , cmd <- unwords argv
        , isAgentCmd cmd
        -> Just (pid, cmd)
      _ -> Nothing
    isAgentCmd cmd = case words cmd of
      (exe : _) -> takeFileName exe == "ssh-agent"
      _ -> False

isLaunchdAgent :: String -> Bool
isLaunchdAgent cmd = case words cmd of
  (exe : rest)
    | takeFileName exe == "ssh-agent"
    , rest == ["-l"]
    -> True
  _ -> False

pidAlive :: Int -> IO Bool
pidAlive pid = do
  eRes <- try @IOError
    (readCreateProcessWithExitCode (proc "ps" ["-p", show pid, "-o", "pid="]) "")
  pure $ case eRes of
    Left _ioErr -> False
    Right (_ec, out, _err) -> not (all isSpace out)

waitPidGone :: Int -> IO Bool
waitPidGone pid = go (20 :: Int)
  where
    go n
      | n <= 0 = not <$> pidAlive pid
      | otherwise = do
          alive <- pidAlive pid
          if not alive
            then pure True
            else do
              threadDelay 100_000
              go (n - 1)

renderLeak :: [(Int, String)] -> String
renderLeak leaked = unlines $
  ( "ssh-agent leak: " <> show (length leaked)
      <> " new ssh-agent process(es) were started by the test suite and are still running:"
  )
    : [ "  " <> show pid <> "  " <> cmd | (pid, cmd) <- leaked ]
    <> [ "The leaked processes were terminated (SIGTERM, escalating to SIGKILL)."
       , "The offending test must terminate its agent (SIGTERM on the parsed SSH_AGENT_PID)"
       , "and ASSERT the pid is gone (waitPidGone) — ssh-agent -k needs SSH_AUTH_SOCK and"
       , "SSH_AGENT_PID in the environment and silently no-ops without them (exit 0 on macOS)."
       , "The launchd-managed macOS user agent (ssh-agent -l) is exempt — it is OS-owned."
       ]