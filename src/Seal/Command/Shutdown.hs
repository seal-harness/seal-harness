{-# LANGUAGE ForeignFunctionInterface #-}
{-# LANGUAGE OverloadedStrings #-}
-- | Shutdown logging for @seal serve@.
--
-- Ctrl-C is the normal way to stop the server, and it is also the moment when
-- every in-process sub-agent dies: children run as forked threads in this
-- process ('Seal.Agent.Runtime.Registry'), so terminating the server
-- terminates them. Nothing marks that in the log today, which makes
-- "my sub-agents died and never came back" hard to correlate with "I stopped
-- the server". This module closes that gap:
--
-- * On 'UserInterrupt' (what the GHC RTS raises on the main thread for SIGINT)
--   it logs a shutdown marker plus an inventory of the live sub-agents — id,
--   parent session, child session, depth, status — and then exits with
--   'shutdownExitCode' (130, the conventional @128 + SIGINT@).
-- * Every other async exception is re-raised untouched: this handler must
--   never swallow 'ThreadKilled' or a timeout.
--
-- No POSIX handler is installed for SIGINT: the RTS already converts SIGINT
-- into 'UserInterrupt' and restores the default SIGINT disposition first, so
-- a second Ctrl-C still hard-kills a wedged process. SIGTERM is handled by
-- 'handleServeTerminate' (installed in 'Seal.Command.Serve'), which logs the
-- same marker + inventory and then re-raises SIGTERM under its default
-- disposition so the process still dies by signal 15.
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

-- | What a SIGINT-killed server exits with: 128 + 2 (SIGINT). Scripts and
-- @make serve@ then see an interrupted server rather than a clean exit 0.
shutdownExitCode :: ExitCode
shutdownExitCode = ExitFailure 130

-- | Handle an async exception raised on the @seal serve@ main thread.
--
-- 'UserInterrupt' (Ctrl-C) logs the shutdown marker + the live sub-agent
-- inventory and exits with 'shutdownExitCode'. The inventory comes from the
-- @IORef@ the serve wiring fills in once 'Seal.Core.Backends.newBackends' has
-- run; 'Nothing' means the interrupt landed during startup, before there was
-- a runtime to report on.
--
-- Any other async exception is re-raised as-is.
handleServeInterrupt :: SealLogger -> IORef (Maybe AgentRuntime) -> AsyncException -> IO ()
handleServeInterrupt logger runtimeRef = \case
  UserInterrupt -> do
    logShutdown logger runtimeRef
    exitWith shutdownExitCode
  other -> throwIO other

-- | Emit the shutdown marker followed by one line per live sub-agent.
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

-- | Headline for a shutdown marker with @n@ live sub-agents.
shutdownHeadline :: Text -> Int -> Text
shutdownHeadline marker n = case n of
  0 -> marker <> "; shutting down: no live sub-agents"
  1 -> marker <> "; shutting down: 1 live sub-agent\
       \ will be killed with this process"
  _ -> marker <> "; shutting down: " <> T.pack (show n)
       <> " live sub-agents will be killed with this process"

-- | Log a SIGTERM shutdown, then die by SIGTERM under its default disposition
-- so @make serve@ still reports @Terminated: 15@ while @seal.log@ records
-- that the process received SIGTERM (as opposed to crashing or exiting).
handleServeTerminate :: SealLogger -> IORef (Maybe AgentRuntime) -> IO ()
handleServeTerminate logger runtimeRef = do
  logShutdownWith "SIGTERM received (signal 15)" logger runtimeRef
  -- Flush the scribe before the default SIGTERM disposition kills the process:
  -- katip's push is asynchronous, so without closing the logger the shutdown
  -- line would be dropped when the process dies.
  _ <- try (closeSealLogger logger) :: IO (Either SomeException ())
  _ <- installHandler sigTERM Default Nothing
  raiseSignal sigTERM

-- | Install a SIGTERM reporter that records the sender's PID and UID.
--
-- The POSIX handler must stay async-signal-safe, so the C shim writes a
-- fixed 12-byte record to a pipe and a Haskell thread logs it before
-- resetting SIGTERM to its default disposition and re-raising it.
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

-- | The marker written to seal.log for a SIGTERM, including the sender PID
-- and UID captured by the SA_SIGINFO handler.
sigtermMarker :: Int -> Int -> Text
sigtermMarker senderPid senderUid =
  "SIGTERM received (signal 15) from pid=" <> T.pack (show senderPid)
    <> " uid=" <> T.pack (show senderUid)

-- | Decode the 12-byte fixed message written by the C SIGTERM handler:
-- @(signal number, sender pid, sender uid)@, little-endian.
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

-- | A sub-agent whose worker thread is still alive in this process, and so
-- dies with it. 'Starting' and 'Running' are the statuses that carry a live
-- forked worker; the rest ('Stopped', 'Crashed', 'Interrupted') linger in the
-- registry as history.
isLiveSubagent :: AgentInstance -> Bool
isLiveSubagent inst = case aiStatus inst of
  Starting -> True
  Running  -> True
  _        -> False

-- | Render one line per live sub-agent: id, parent session, child session,
-- depth, status. Non-live entries are dropped. The id already embeds the
-- agent def id (see 'Seal.Agent.Runtime.Delegation.mkSubagentId'), so the def
-- is not repeated here.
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
