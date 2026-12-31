{-# LANGUAGE LambdaCase        #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
-- | Subprocess primitives shared by __both__ execution arms.
--
-- This module exists because of the hardened build. @-f remote-only-untrusted@
-- removes 'Seal.Tools.Exec.Local' from the library's @exposed-modules@, so
-- anything that imports that module disappears from the hardened artifact — and
-- the whole library fails to link. Three modules imported it for these
-- primitives alone:
--
--   * 'Seal.Tools.Exec.Remote' — @withManagedProcess@ / @readBounded@ to drive
--     the local @ssh@ child process.
--   * 'Seal.Tools.Exec.UntrustedIO' — the same, for the remote arm's local
--     subprocesses.
--   * 'Seal.Session.AgentMetaCache' — @withManagedProcess@ for @rsync@.
--
-- None of those is local execution. @ssh@ and @rsync@ are ordinary child
-- processes on the control plane, and process-group killing and bounded reads
-- are what makes cancelling them safe. So the primitives live here instead,
-- and 'Seal.Tools.Exec.Local' re-exports them for its existing callers. What
-- stays in that module is the thing the flag actually means to remove: the
-- local executor handle, 'mkLocalExecHandle'.
--
-- __The invariant, asserted by @HardenedBuildSpec@:__ this module must not
-- import 'Seal.Tools.Exec.Local'. Adding such an import puts the link failure
-- straight back.
module Seal.Tools.Exec.Proc
  ( withManagedProcess
  , killProcessGroup
  , readBounded
  , readBoundedBytes
  , readBoundedMaybe
  , readBoundedBytesMaybe
  , readToSink
  , drainCharsBounded
  , drainCharsBoundedTo
  ) where

import Control.Concurrent (threadDelay)
import Control.Exception (IOException, bracket, catch, try)
import Data.ByteString qualified as BS
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error qualified as TEE
import Data.Char (isSpace)
import System.IO (Handle, hClose, hIsEOF)
import System.Process
  ( CreateProcess (..), ProcessHandle, createProcess, getProcessExitCode )
import System.Process.Internals (ProcessHandle__ (..), withProcessHandle)
import qualified System.Posix.Signals as Posix
import qualified System.Posix.Types as Posix

import Katip (Severity (..), ls)

import Seal.Logging.Global (globalLogIO)
import Seal.Tools.OutputLog (OutputSink (..))

-- | The default SIGTERM→SIGKILL grace period (5s). Matches
-- 'Seal.Tools.Timeout.ttcKillGraceMicros'.
defaultKillGraceMicros :: Int
defaultKillGraceMicros = 5_000_000

-- | Spawn a process in its own process group (@create_group = True@) and run
-- an action with the process handle + stdin/stdout/stderr handles. On cleanup
-- (normal exit OR async-exception cancellation), kill the whole process
-- group: SIGTERM → grace period → SIGKILL. Then close handles and reap the
-- zombie with a BOUNDED wait (non-blocking 'getProcessExitCode' poll with a
-- 1s deadline) so cleanup never hangs.
--
-- When the dispatch wrapper
-- ('Seal.Tools.Exec.Timeout.runWithTimeoutAbortRetry') cancels the Haskell
-- worker thread via 'async'\'s 'cancel', the bracket cleanup runs (bracket
-- is mask-on-cleanup) and kills the OS process group — no orphans. This is
-- the key mechanism: killing the Haskell thread cascades to killing the OS
-- process group.
--
-- The stdin handle is 'Maybe Handle' — 'Nothing' if @std_in = NoStream@,
-- 'Just' if @std_in = CreatePipe@. The caller is responsible for writing
-- the payload and closing the stdin handle (so the child sees EOF).
--
-- Stdout and stderr are 'Maybe Handle' too. 'Nothing' means the caller supplied
-- that stream itself with @UseHandle@ — combined capture hands the child one
-- shared stream so both fds write through a single offset, the only way to
-- preserve the child's own interleaving — or discarded it with @NoStream@.
-- Cleanup closes only the handles it received.
withManagedProcess
  :: CreateProcess
  -> (ProcessHandle -> Maybe Handle -> Maybe Handle -> Maybe Handle -> IO a)
  -> IO a
withManagedProcess cp action = bracket create cleanup runAction
  where
    -- The cp MUST have create_group=True (we re-set it here too for safety).
    cp' = cp { create_group = True }
    create = do
      (mIn, mOut, mErr, ph) <- createProcess cp'
      pidRef <- newIORef Nothing
      -- Capture the PID while the process is open.
      withProcessHandle ph $ \case
        OpenHandle pid -> writeIORef pidRef (Just (fromIntegral pid :: Int))
        _              -> pure ()
      mPid <- readIORef pidRef
      pure (ph, mIn, mOut, mErr, mPid)
    cleanup (ph, mIn, mOut, mErr, mPid) = do
      -- Fast path: if the child ALREADY exited (the common success path),
      -- there is nothing to kill. Killing here would (a) tax every
      -- successful exec with the full SIGTERM→SIGKILL grace wait and
      -- (b) signal the backgrounded @ssh@ ControlMaster that shares the
      -- child's process group on the remote arm — destroying connection
      -- multiplexing (every subsequent remote op would pay a fresh
      -- TCP+key-exchange+auth handshake).
      mec <- getProcessExitCode ph
      case mec of
        Just _  -> pure ()
        Nothing -> case mPid of
          Nothing   -> pure ()
          Just pid  -> killProcessGroup ph pid defaultKillGraceMicros
      -- Close only the streams we own: a caller-supplied @UseHandle@ is
      -- already closed by 'createProcess', and double-closing it would throw.
      let closeIfOpen :: Maybe Handle -> IO ()
          closeIfOpen Nothing  = pure ()
          closeIfOpen (Just h) = hClose h `catch` \(_ :: IOException) -> pure ()
      closeIfOpen mIn
      closeIfOpen mOut
      closeIfOpen mErr
      -- Reap the zombie with a BOUNDED wait (non-blocking poll, 1s deadline).
      -- If the child is stuck in an uninterruptible state, don't hang
      -- cleanup forever — the OS init process reaps it eventually.
      reapBounded ph
    -- Run the action with (ph, mIn, mOut, mErr).
    runAction (ph, mIn, mOut, mErr, _) = action ph mIn mOut mErr

-- | Reap a zombie with a bounded wait. Polls 'getProcessExitCode' every
-- 10ms for up to 1s; if the child hasn't exited, gives up (the OS init
-- process reaps it eventually). Never hangs.
reapBounded :: ProcessHandle -> IO ()
reapBounded ph = go (100 :: Int)  -- 100 polls × 10ms = 1s deadline
  where
    go :: Int -> IO ()
    go 0 = pure ()  -- give up; zombie reaped by init eventually
    go n = do
      mec <- getProcessExitCode ph
      case mec of
        Just _  -> pure ()  -- reaped
        Nothing -> do
          threadDelay 10_000  -- 10ms
          go (n - 1)

-- | Kill a process group: SIGTERM → bounded grace → SIGKILL.
-- POSIX: 'signalProcessGroup' sends a signal to every process in the group.
-- The @graceMicros@ is the SIGTERM→SIGKILL grace period. Because the child
-- was spawned with @create_group = True@, its PGID equals its PID.
--
-- The grace period POLLS for the child's exit (every 10ms) instead of
-- sleeping the full duration: a child that dies on SIGTERM — the normal
-- case — lets cleanup return within ~10ms, and only a stubborn child pays
-- the full grace before SIGKILL. The trailing SIGKILL is unconditional
-- (idempotent on already-dead processes) so no group member can outlive
-- the kill on the cancel path.
killProcessGroup :: ProcessHandle -> Int -> Int -> IO ()
killProcessGroup ph pid graceMicros = do
  -- The child is in its own group (create_group=True), so its PGID == its PID.
  -- 'signalProcessGroup' takes a ProcessGroupID; a CPid and ProcessGroupID
  -- are both newtype'd Int, so we coerce via fromIntegral.
  let pgid = fromIntegral pid :: Posix.ProcessGroupID
  globalLogIO DebugS (ls ("[proc] killProcessGroup pgid=" <> T.pack (show pid)))
  -- SIGTERM the whole group.
  _ <- try @IOException (Posix.signalProcessGroup Posix.sigTERM pgid)
  -- Poll for exit within the grace budget (no blind sleep).
  _ <- pollExitBounded ph graceMicros
  -- SIGKILL the whole group (idempotent on already-dead processes).
  _ <- try @IOException (Posix.signalProcessGroup Posix.sigKILL pgid)
  pure ()

-- | Poll 'getProcessExitCode' every 10ms up to @budgetMicros@. Returns
-- 'True' if the child exited within budget.
pollExitBounded :: ProcessHandle -> Int -> IO Bool
pollExitBounded ph budgetMicros = go (budgetMicros `div` 10_000)
  where
    go :: Int -> IO Bool
    go 0 = pure False  -- out of budget; caller escalates to SIGKILL
    go n = do
      mec <- getProcessExitCode ph
      case mec of
        Just _  -> pure True
        Nothing -> do
          threadDelay 10_000
          go (n - 1)

-- | Read at most N bytes from a handle, returning the content. If the
-- stream has more than N bytes remaining, a truncation marker is appended:
-- @[output truncated at N bytes — redirect to a file and FILE_READ with
-- pagination for full output]@. The marker hints at the recovery workflow
-- so the model learns the pattern.
--
-- After reading the bounded amount (and detecting non-EOF), the handle is
-- CLOSED — this prevents a deadlock where the child blocks on a full pipe
-- buffer while 'waitForProcess' waits for the child. Closing the handle
-- causes the child's writes to fail (SIGPIPE/EPIPE), the child exits, and
-- 'waitForProcess' returns. The truncation marker is the signal that output
-- was lost.
--
-- __The decode is LENIENT on purpose (carried from @main@'s \`7b892fb\`).__ Process
-- output is untrusted bytes: a command that cats a binary file, a log line in
-- Latin-1, or a multibyte sequence cut at the truncation boundary all produce
-- invalid UTF-8. A strict 'TE.decodeUtf8' here throws, and because the result is
-- a lazy 'Text' the throw is deferred past the tool dispatch (so the tool
-- reports "ok") and lands later, inside the transcript-writer daemon — killing
-- it for the rest of the turn bracket. Every subsequent turn on that session
-- then failed with "transcript writer daemon died during write" and the session
-- looked hung. Malformed bytes become U+FFFD instead; the output is a
-- diagnostic aid, so substitution is strictly better than a crash.
readBounded :: Handle -> Int -> IO Text
readBounded h maxBytes = do
  bs <- BS.hGet h maxBytes
  eof <- hIsEOF h
  let content = TE.decodeUtf8With TEE.lenientDecode bs
  if eof
    then pure content
    else do
      -- There's more output. Close the handle so the child's writes fail
      -- (SIGPIPE), the child exits, and waitForProcess doesn't deadlock.
      hClose h
      pure (content <> "\n[output truncated at " <> T.pack (show maxBytes)
                     <> " bytes — redirect to a file and FILE_READ with pagination for full output]")

-- | Like 'readBounded' but returns raw 'ByteString' (no UTF-8 decode).
-- Used by the file explorer's download endpoint via 'runRemoteBytes' so
-- binary files are served without UTF-8 corruption. Truncation is
-- indicated by appending a marker (same as 'readBounded') — callers
-- that need to detect truncation should check the byte count.
readBoundedBytes :: Handle -> Int -> IO (BS.ByteString, Bool)
readBoundedBytes h maxBytes = do
  bs <- BS.hGet h maxBytes
  eof <- hIsEOF h
  if eof
    then pure (bs, False)
    else do
      hClose h
      pure (BS.take maxBytes bs, True)

-- | 'readBounded' for a stream that may be absent.
--
-- 'Nothing' means the caller supplied that stream itself (combined capture)
-- or discarded it (@NoStream@), so there is nothing to read and the result is
-- empty. This exists so the six 'withManagedProcess' call sites do not each
-- spell the same @maybe (pure "")@ out.
readBoundedMaybe :: Maybe Handle -> Int -> IO Text
readBoundedMaybe Nothing _        = pure ""
readBoundedMaybe (Just h) maxBytes = readBounded h maxBytes

-- | 'readBoundedBytes' for a stream that may be absent.
readBoundedBytesMaybe :: Maybe Handle -> Int -> IO (BS.ByteString, Bool)
readBoundedBytesMaybe Nothing _          = pure (BS.empty, False)
readBoundedBytesMaybe (Just h) maxBytes  = readBoundedBytes h maxBytes

-- | Copy a stream to EOF into a sink (when present), keeping at most
-- @maxBytes@ in memory. Returns the head text and whether the sink was
-- written. The pipe is never closed at the cap, so the child does not get
-- EPIPE; the caller's timeout and process-group kill bound the work.
readToSink :: Maybe OutputSink -> Maybe Handle -> Int -> IO (Text, Bool)
readToSink Nothing mH maxBytes = do
  txt <- readBoundedMaybe mH maxBytes
  pure (txt, False)
readToSink (Just _sink) Nothing _ = pure ("", False)
readToSink (Just sink) (Just h) maxBytes = go [] 0 False
  where
    marker = "\n[output truncated at " <> T.pack (show maxBytes)
             <> " bytes — redirect to a file and FILE_READ with pagination for full output]"
    go chunks !total !wrote = do
      chunk <- BS.hGetSome h 32768
      if BS.null chunk
        then
          let bs = BS.concat (reverse chunks)
              content = TE.decodeUtf8With TEE.lenientDecode bs
          in if total > maxBytes
               then pure (content <> marker, wrote)
               else pure (content, wrote)
        else do
          sinkWrite sink chunk
          let room = maxBytes - total
              kept = [BS.take room chunk | room > 0]
          go (kept <> chunks) (total + BS.length chunk) True

-- | Drain a handle to end of file, keeping at most @maxChars@ code points
-- and counting every code point that was printed.
--
-- This is the cron program runner's stdout drain (design D3). What makes it
-- different from 'readBounded':
--
--   * It counts CODE POINTS, not bytes, and counts them correctly when a
--     multi-byte character straddles a chunk boundary (the streaming decoder
--     carries the partial sequence over to the next chunk).
--   * It NEVER closes the pipe: the child is not killed by its own output
--     (SIGPIPE), however much it prints. Memory is O(maxChars); time is
--     bounded by the caller's timeout.
--   * It drops leading whitespace before keeping anything, so a program
--     that prints a screen of spaces before its text still reports the text
--     — while the running total stays the true count (5,000 spaces then
--     @hi@ reports @hi@ and 5,002).
--   * It writes the kept prefix and the running count into the 'IORef' as it
--     goes, so the timeout arm can read the partial output after cancelling
--     the run instead of losing it.
drainCharsBounded :: IORef (Text, Int) -> Int -> Handle -> IO ()
drainCharsBounded = drainCharsBoundedTo Nothing

-- | 'drainCharsBounded' with an optional output sink: each raw chunk is also
-- handed to the sink (when one is given), so a cron program's output reaches
-- the call's output log like any other tool's, while the bounded prefix and
-- the count are still what the run record gets.
drainCharsBoundedTo :: Maybe OutputSink -> IORef (Text, Int) -> Int -> Handle -> IO ()
drainCharsBoundedTo mSink ref maxChars h =
    go (TE.streamDecodeUtf8With TEE.lenientDecode BS.empty) "" 0 True
  where
    go dec kept total leading = do
      chunk <- BS.hGetSome h 32768
      mapM_ (`sinkWrite` chunk) mSink
      let (txt, dec') = if BS.null chunk
                          then (fst (stepDecode dec BS.empty), dec)
                          else stepDecode dec chunk
          (kept', total', leading') = absorb kept total leading txt
      -- Write the running state AFTER the chunk is folded in, so a timeout
      -- cancelling this thread still leaves the last complete chunk visible.
      writeIORef ref (kept', total')
      if BS.null chunk
        then pure ()
        else go dec' kept' total' leading'
    absorb kept total leading txt = case leading of
      True ->
        let trimmed = T.dropWhile isSpace txt
            total' = total + T.length txt
        in if T.null trimmed
             then (kept, total', True)
             else (appendLimited kept trimmed, total', False)
      False -> (appendLimited kept txt, total + T.length txt, False)
    appendLimited kept txt =
      let room = maxChars - T.length kept
      in if room <= 0 then kept else kept <> T.take room txt

-- | One decode step: the text the streaming decoder can commit now, and the
-- decoder state to carry into the next chunk.
stepDecode :: TE.Decoding -> BS.ByteString -> (Text, TE.Decoding)
stepDecode d bs = case d of
  TE.Some _ _ k -> case k bs of
    d'@(TE.Some t' _ _) -> (t', d')
