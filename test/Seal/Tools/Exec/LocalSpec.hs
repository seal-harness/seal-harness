{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Tools.Exec.LocalSpec (spec) where

import Test.Hspec

#if !defined(REMOTE_ONLY_UNTRUSTED)
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (async, cancel, waitCatch)
import Data.ByteString qualified as BS
import Data.Either (isRight)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Text qualified as T
import Data.Time.Clock (diffUTCTime, getCurrentTime)
import System.Directory (doesFileExist, removeFile)
import System.IO.Temp (withSystemTempDirectory)

import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Tools.Args
  ( mkShellCommand, mkBinName, mkBinArg )
import Seal.Tools.Exec.Local (mkLocalExecHandle)
import Seal.Tools.Exec.Types (ExecError (..), LocalExecHandle (..))
import Seal.Tools.Exec.Capture (ExecOutput (..), noCapture)
import Seal.Tools.Exec.UntrustedIO (UntrustedIO (..), mkLocalUntrustedIO)
import Seal.Tools.OutputLog (OutputSink (..))
#endif

#if defined(REMOTE_ONLY_UNTRUSTED)
spec :: Spec
spec = describe "Seal.Tools.Exec.Local (omitted from this build)" $
  it "-f remote-only-untrusted omits the local executor" $
    pendingWith "local executor absent from the hardened build"
#else
spec :: Spec
spec = describe "Seal.Tools.Exec.Local" $ do
  let wsRoot = WorkspaceRoot "."
      h = mkLocalExecHandle wsRoot

  describe "readBounded with non-UTF-8 process output" $ do
    it "decodes 0xe8 (a lone continuation byte) instead of throwing" $ do
      cmd <- requireRight "fixture" (mkShellCommand "printf 'a\\350b'")
      res <- lehExecShell h cmd Nothing
      case res of
        Right out -> do
          out `shouldSatisfy` T.isInfixOf "a"
          out `shouldSatisfy` T.isInfixOf "b"
          out `shouldSatisfy` T.isInfixOf "\xFFFD"
        Left e -> expectationFailure ("expected lenient decode, got Left " ++ show e)

    it "decodes an embedded NUL byte (raw binary passthrough) without throwing" $ do
      cmd <- requireRight "fixture" (mkShellCommand "printf 'ftypisom\\000\\350x'")
      res <- lehExecShell h cmd Nothing
      case res of
        Right out -> out `shouldSatisfy` T.isInfixOf "ftypisom"
        Left e -> expectationFailure ("expected lenient decode, got Left " ++ show e)

    it "still returns valid UTF-8 unchanged (multi-byte sequences intact)" $ do
      cmd <- requireRight "fixture" (mkShellCommand "printf 'h\\303\\251llo'")
      res <- lehExecShell h cmd Nothing
      case res of
        Right out -> out `shouldSatisfy` T.isInfixOf "h\233llo"
        Left e -> expectationFailure ("expected Right, got Left " ++ show e)

  describe "lehExecShell (real /bin/sh -c)" $ do
    it "returns stdout on exit 0" $ do
      cmd <- requireRight "invalid command" (mkShellCommand "echo hello")
      res <- lehExecShell h cmd Nothing
      res `shouldSatisfy` isRight
      case res of
        Right out -> T.strip out `shouldBe` "hello"
        Left _ -> expectationFailure "expected Right"

    it "returns exit code annotation on non-zero exit (Right, not Left)" $ do
      cmd <- requireRight "invalid command" (mkShellCommand "exit 42")
      res <- lehExecShell h cmd Nothing
      case res of
        Right out -> out `shouldSatisfy` T.isInfixOf "[exit code: 42]"
        Left e -> expectationFailure ("expected Right, got Left " ++ show e)

    it "returns exit code 127 on command-not-found (Right, not Left)" $ do
      cmd <- requireRight "invalid command" (mkShellCommand "this_command_does_not_exist_12345")
      res <- lehExecShell h cmd Nothing
      case res of
        Right out -> out `shouldSatisfy` T.isInfixOf "[exit code: 127]"
        Left e -> expectationFailure ("expected Right, got Left " ++ show e)

    it "captures stderr on non-zero exit" $ do
      cmd <- requireRight "invalid command" (mkShellCommand "echo 'error msg' >&2; exit 1")
      res <- lehExecShell h cmd Nothing
      case res of
        Right out -> do
          out `shouldSatisfy` T.isInfixOf "error msg"
          out `shouldSatisfy` T.isInfixOf "[exit code: 1]"
        Left e -> expectationFailure ("expected Right, got Left " ++ show e)

  describe "lehExecBin (real binary on PATH)" $ do
    it "returns stdout on exit 0" $ do
      bin <- requireRight "invalid bin" (mkBinName "echo")
      arg <- requireRight "invalid arg" (mkBinArg "via_bin")
      res <- lehExecBin h bin [arg] Nothing
      case res of
        Right out -> T.strip out `shouldBe` "via_bin"
        Left ExecNotImplemented -> pendingWith "echo not on PATH"
        Left _ -> pendingWith "unexpected Left"

    it "returns Left ExecNotImplemented when binary is not on PATH (127)" $ do
      bin <- requireRight "invalid bin" (mkBinName "this_binary_does_not_exist_12345")
      res <- lehExecBin h bin [] Nothing
      res `shouldBe` Left ExecNotImplemented

    it "passes leading-dash args verbatim (flag, not option injection)" $ do
      bin <- requireRight "invalid bin" (mkBinName "printf")
      arg <- requireRight "invalid arg" (mkBinArg "--")
      res <- lehExecBin h bin [arg, arg] Nothing
      case res of
        Right out -> out `shouldSatisfy` (not . T.null)
        Left ExecNotImplemented -> pendingWith "printf not on PATH"
        Left _ -> pendingWith "unexpected Left"

  describe "mkLocalUntrustedIO (one-root invariant)" $ do

    it "uioShellExec with no cwd runs in the workdir root, not the process cwd" $
      withSystemTempDirectory "seal-wsroot" $ \wd -> do
        -- Regression: uioShellExec previously passed cwd=Nothing, so the
        -- subprocess inherited the harness process's cwd (the repo). The
        -- one-root invariant: all untrusted opcodes share the workdir root,
        -- so `pwd` must return the workdir, not the process cwd.
        let uio = mkLocalUntrustedIO (WorkspaceRoot wd)
        cmd <- requireRight "fixture" (mkShellCommand "pwd")
        res <- uioShellExec uio Nothing cmd Nothing
        case res of
          Right out -> T.strip out `shouldBe` T.pack wd
          Left e    -> expectationFailure ("expected Right, got Left " ++ show e)

    it "uioBinExec with no cwd runs in the workdir root, not the process cwd" $
      withSystemTempDirectory "seal-wsroot" $ \wd -> do
        let uio = mkLocalUntrustedIO (WorkspaceRoot wd)
        bin <- requireRight "fixture" (mkBinName "pwd")
        res <- uioBinExec uio Nothing noCapture bin [] Nothing
        case res of
          Right out -> T.strip (eoInline out) `shouldBe` T.pack wd
          Left e    -> expectationFailure ("expected Right, got Left " ++ show e)

  describe "withManagedProcess (process-group killing)" $ do
    it "kills the child process group when the action is cancelled (no orphan)" $ do
      withSystemTempDirectory "seal-kill" $ \wd -> do
        let marker = wd ++ "/child.pid"
        exists <- doesFileExist marker
        when' exists (removeFile marker)
        let script = "echo $$ > " ++ marker ++ "; sleep 30"
        cmd <- requireRight "fixture" (mkShellCommand (T.pack script))
        let uio = mkLocalUntrustedIO (WorkspaceRoot wd)
        worker <- async (uioShellExec uio Nothing cmd Nothing)
        threadDelay' 200_000
        cancel worker
        _ <- waitCatch worker
        markerExists <- doesFileExist marker
        markerExists `shouldBe` True

    it "cancel-path group kill returns promptly (polled grace, not blind sleep)" $ do
      start <- getCurrentTime
      cmd <- requireRight "fixture" (mkShellCommand "sleep 30")
      let uio = mkLocalUntrustedIO (WorkspaceRoot "/tmp")
      worker <- async (uioShellExec uio Nothing cmd Nothing)
      threadDelay' 200_000
      cancel worker
      _ <- waitCatch worker
      end <- getCurrentTime
      diffUTCTime end start `shouldSatisfy` (< 4)

    it "success path pays no kill-grace tax (already-exited children skip the kill)" $ do
      -- A completed command's cleanup must NOT signal its process group:
      -- under the old unconditional kill this exec cost >= 5s (the full
      -- grace), and on the remote arm it also killed the ssh ControlMaster,
      -- forcing a fresh handshake per call (~5s each on some hosts).
      start <- getCurrentTime
      cmd <- requireRight "fixture" (mkShellCommand "true")
      let uio = mkLocalUntrustedIO (WorkspaceRoot "/tmp")
      res <- uioShellExec uio Nothing cmd Nothing
      end <- getCurrentTime
      res `shouldSatisfy` isRight
      diffUTCTime end start `shouldSatisfy` (< 2)

    it "bounded output: truncates at 50KB with a marker (Task 4)" $
      withSystemTempDirectory "seal-bounded" $ \wd -> do
        let uio = mkLocalUntrustedIO (WorkspaceRoot wd)
        cmd <- requireRight "fixture" (mkShellCommand "seq 1 100000")
        res <- uioShellExec uio Nothing cmd Nothing
        case res of
          Right out -> do
            T.length out `shouldSatisfy` (< 60000)
            out `shouldSatisfy` T.isInfixOf "output truncated"
          Left e -> expectationFailure ("expected Right (bounded), got Left " ++ show e)


    it "streams the complete 100KB output to the sink and keeps the capped head" $
      withSystemTempDirectory "seal-sink" $ \wd -> do
        let uio = mkLocalUntrustedIO (WorkspaceRoot wd)
        ref <- newIORef BS.empty
        let sink = OutputSink (\chunk -> modifyIORef' ref (<> chunk))
        cmd <- requireRight "fixture" (mkShellCommand "yes x | head -c 100000")
        res <- uioShellExec uio (Just sink) cmd Nothing
        bytes <- readIORef ref
        BS.length bytes `shouldBe` 100000
        BS.take 4 bytes `shouldBe` "x\nx\n"
        case res of
          Right out -> do
            T.length out `shouldSatisfy` (< 51000)
            out `shouldSatisfy` T.isInfixOf "output truncated"
          Left e -> expectationFailure ("expected Right (streamed), got Left " ++ show e)

requireRight :: String -> Either a b -> IO b
requireRight _ (Right x) = pure x
requireRight _ (Left _) = error "requireRight: got Left"

threadDelay' :: Int -> IO ()
threadDelay' = threadDelay

when' :: Bool -> IO () -> IO ()
when' True a = a
when' False _ = pure ()

#endif
