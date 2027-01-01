{-# LANGUAGE ForeignFunctionInterface #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Command.Shutdown
  ( handleServeInterrupt
  , handleServeTerminate
  , installSigtermReporter
  , decodeSigtermSender
  , sigtermMarker
  , shutdownHeadline
  , isLiveSubagent
  , renderLiveSubagents
  , shutdownExitCode
  ) where

import Control.Concurrent (forkIO)
import Control.Exception (AsyncException (..), SomeException, throwIO, try)
import Data.Bits ((.|.), shiftL)
import Data.ByteString qualified as BS
import Data.IORef (IORef, readIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Foreign.C.Types (CInt (..))
import System.Exit (ExitCode (..), exitWith)
import System.IO (hSetBinaryMode)
import System.Posix.IO (createPipe, fdToHandle)
import System.Posix.Signals
  ( Handler (..), installHandler, raiseSignal, sigTERM )

import Katip (Severity (..), ls)

import Seal.Agent.Runtime.Delegation (subagentIdText)
import Seal.Agent.Runtime.Registry
  ( AgentInstance (..), AgentRuntime, AgentStatus (..), listAgents )
import Seal.Core.Types (sessionIdText)
import Seal.Logging.Logger (SealLogger, closeSealLogger, logIO)

shutdownExitCode :: ExitCode
shutdownExitCode = ExitFailure 130

handleServeInterrupt :: SealLogger -> IORef (Maybe AgentRuntime) -> AsyncException -> IO ()
handleServeInterrupt logger runtimeRef = \case
  UserInterrupt -> do
    logShutdown logger runtimeRef
    exitWith shutdownExitCode
  other -> throwIO other

logShutdown :: SealLogger -> IORef (Maybe AgentRuntime) -> IO ()
logShutdown = logShutdownWith "SIGINT received (Ctrl-C)"

logShutdownWith :: Text -> SealLogger -> IORef (Maybe AgentRuntime) -> IO ()
logShutdownWith marker logger runtimeRef = do
  mRuntime <- readIORef runtimeRef
  case mRuntime of
    Nothing ->
      logIO logger InfoS
        (ls (marker <> "; shutting down during startup"
             <> " (the sub-agent runtime was not created yet)"))
    Just runtime -> do
      instances <- listAgents runtime
      let live = filter isLiveSubagent instances
      logIO logger InfoS (ls (shutdownHeadline marker (length live)))
      mapM_ (logIO logger InfoS . ls) (renderLiveSubagents live)

shutdownHeadline :: Text -> Int -> Text
shutdownHeadline marker n = case n of
  0 -> marker <> "; shutting down: no live sub-agents"
  1 -> marker <> "; shutting down: 1 live sub-agent\
       \ will be killed with this process"
  _ -> marker <> "; shutting down: " <> T.pack (show n)
       <> " live sub-agents will be killed with this process"

handleServeTerminate :: SealLogger -> IORef (Maybe AgentRuntime) -> IO ()
handleServeTerminate logger runtimeRef = do
  logShutdownWith "SIGTERM received (signal 15)" logger runtimeRef
  _ <- try (closeSealLogger logger) :: IO (Either SomeException ())
  _ <- installHandler sigTERM Default Nothing
  raiseSignal sigTERM

installSigtermReporter :: SealLogger -> IORef (Maybe AgentRuntime) -> IO ()
installSigtermReporter logger runtimeRef = do
  (readFd, writeFd) <- createPipe
  rc <- c_installSigtermReporter (fromIntegral writeFd)
  if rc /= 0
    then do
      logIO logger WarningS
        (ls (T.pack "SIGTERM sender reporter could not be installed; falling back to handler without sender"))
      _ <- installHandler sigTERM (Catch (handleServeTerminate logger runtimeRef)) Nothing
      pure ()
    else do
      readH <- fdToHandle readFd
      hSetBinaryMode readH True
      _ <- forkIO $ do
        raw <- BS.hGet readH 12
        let (senderPid, senderUid) = case decodeSigtermSender raw of
              Just (_, p, u) -> (p, u)
              Nothing -> (-1, -1)
        logShutdownWith (sigtermMarker senderPid senderUid) logger runtimeRef
        _ <- try (closeSealLogger logger) :: IO (Either SomeException ())
        _ <- c_resetSigtermDefault
        raiseSignal sigTERM
      pure ()

sigtermMarker :: Int -> Int -> Text
sigtermMarker senderPid senderUid =
  "SIGTERM received (signal 15) from pid=" <> T.pack (show senderPid)
    <> " uid=" <> T.pack (show senderUid)

decodeSigtermSender :: BS.ByteString -> Maybe (Int, Int, Int)
decodeSigtermSender bs
  | BS.length bs < 12 = Nothing
  | otherwise = Just (get32 0, get32 4, get32 8)
  where
    get32 off =
      let byte i = fromIntegral (BS.index bs (off + i)) :: Int
      in byte 0
           .|. (byte 1 `shiftL` 8)
           .|. (byte 2 `shiftL` 16)
           .|. (byte 3 `shiftL` 24)

foreign import ccall unsafe "seal_install_sigterm_reporter"
  c_installSigtermReporter :: CInt -> IO CInt

foreign import ccall unsafe "seal_reset_sigterm_default"
  c_resetSigtermDefault :: IO CInt

isLiveSubagent :: AgentInstance -> Bool
isLiveSubagent inst = case aiStatus inst of
  Starting -> True
  Running  -> True
  _        -> False

renderLiveSubagents :: [AgentInstance] -> [Text]
renderLiveSubagents = map render . filter isLiveSubagent
  where
    render inst =
      "  sub-agent " <> subagentIdText (aiSubagentId inst)
        <> " parent=" <> sessionIdText (aiParentSession inst)
        <> " child=" <> sessionIdText (aiSession inst)
        <> " depth=" <> T.pack (show (aiDepth inst))
        <> " status=" <> statusText (aiStatus inst)
    statusText = \case
      Starting    -> "starting"
      Running     -> "running"
      Idle        -> "idle"
      Stopped     -> "stopped"
      Interrupted -> "interrupted"
      Crashed err -> "crashed: " <> err
