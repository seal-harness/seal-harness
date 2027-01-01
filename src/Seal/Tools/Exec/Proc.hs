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
  ) where

import Control.Concurrent (threadDelay)
import Control.Exception (IOException, bracket, catch, try)
import Data.ByteString qualified as BS
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error qualified as TEE
import System.IO (Handle, hClose, hIsEOF)
import System.Process
  ( CreateProcess (..), ProcessHandle, createProcess, getProcessExitCode )
import System.Process.Internals (ProcessHandle__ (..), withProcessHandle)
import qualified System.Posix.Signals as Posix
import qualified System.Posix.Types as Posix

import Katip (Severity (..), ls)

import Seal.Logging.Global (globalLogIO)
import Seal.Tools.OutputLog (OutputSink (..))

defaultKillGraceMicros :: Int
defaultKillGraceMicros = 5_000_000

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
      withProcessHandle ph $ \case
        OpenHandle pid -> writeIORef pidRef (Just (fromIntegral pid :: Int))
        _              -> pure ()
      mPid <- readIORef pidRef
      pure (ph, mIn, mOut, mErr, mPid)
    cleanup (ph, mIn, mOut, mErr, mPid) = do
      mec <- getProcessExitCode ph
      case mec of
        Just _  -> pure ()
        Nothing -> case mPid of
          Nothing   -> pure ()
          Just pid  -> killProcessGroup ph pid defaultKillGraceMicros
      let closeIfOpen :: Maybe Handle -> IO ()
          closeIfOpen Nothing  = pure ()
          closeIfOpen (Just h) = hClose h `catch` \(_ :: IOException) -> pure ()
      closeIfOpen mIn
      closeIfOpen mOut
      closeIfOpen mErr
      reapBounded ph
    runAction (ph, mIn, mOut, mErr, _) = action ph mIn mOut mErr

reapBounded :: ProcessHandle -> IO ()
reapBounded ph = go (100 :: Int)
  where
    go :: Int -> IO ()
    go 0 = pure ()
    go n = do
      mec <- getProcessExitCode ph
      case mec of
        Just _  -> pure ()
        Nothing -> do
          threadDelay 10_000
          go (n - 1)

killProcessGroup :: ProcessHandle -> Int -> Int -> IO ()
killProcessGroup ph pid graceMicros = do
  let pgid = fromIntegral pid :: Posix.ProcessGroupID
  globalLogIO DebugS (ls ("[proc] killProcessGroup pgid=" <> T.pack (show pid)))
  _ <- try @IOException (Posix.signalProcessGroup Posix.sigTERM pgid)
  _ <- pollExitBounded ph graceMicros
  _ <- try @IOException (Posix.signalProcessGroup Posix.sigKILL pgid)
  pure ()

pollExitBounded :: ProcessHandle -> Int -> IO Bool
pollExitBounded ph budgetMicros = go (budgetMicros `div` 10_000)
  where
    go :: Int -> IO Bool
    go 0 = pure False
    go n = do
      mec <- getProcessExitCode ph
      case mec of
        Just _  -> pure True
        Nothing -> do
          threadDelay 10_000
          go (n - 1)

readBounded :: Handle -> Int -> IO Text
readBounded h maxBytes = do
  bs <- BS.hGet h maxBytes
  eof <- hIsEOF h
  let content = TE.decodeUtf8With TEE.lenientDecode bs
  if eof
    then pure content
    else do
      hClose h
      pure (content <> "\n[output truncated at " <> T.pack (show maxBytes)
                     <> " bytes — redirect to a file and FILE_READ with pagination for full output]")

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

readBoundedBytesMaybe :: Maybe Handle -> Int -> IO (BS.ByteString, Bool)
readBoundedBytesMaybe Nothing _          = pure (BS.empty, False)
readBoundedBytesMaybe (Just h) maxBytes  = readBoundedBytes h maxBytes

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
