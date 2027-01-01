{-# LANGUAGE OverloadedStrings #-}
module Seal.Tools.Exec.Local
  ( mkLocalExecHandle
  , LocalExecHandle (..)
  , withManagedProcess
  , killProcessGroup
  , readBoundedMaybe
  , readBoundedBytesMaybe
  ) where

import Control.Exception (try)
import Data.Text (Text)
import Data.Text qualified as T
import System.Exit (ExitCode (..))
import System.Process
  ( CreateProcess (..), StdStream (..), proc, waitForProcess )

import Seal.Security.Path (WorkspaceRoot (..), mkSafePath, getSafePath)
import Seal.Tools.Args
  (textBinName, textBinArg, textShellCommand)
import Seal.Tools.Exec.Types
import Seal.Tools.Exec.Proc
  ( killProcessGroup, readBoundedMaybe, readBoundedBytesMaybe, withManagedProcess )

defaultMaxOutputBytes :: Int
defaultMaxOutputBytes = 50_000

mkLocalExecHandle :: WorkspaceRoot -> LocalExecHandle
mkLocalExecHandle wsRoot = LocalExecHandle
  { lehExecShell = \cmd mCwd -> do
      let argv = ["/bin/sh", "-c", T.unpack (textShellCommand cmd)]
      case mCwd of
        Nothing -> runShell argv Nothing
        Just rp -> do
          e <- mkSafePath wsRoot (T.unpack (getRemotePath rp))
          case e of
            Left _err -> pure (Left ExecNotImplemented)
            Right sp  -> runShell argv (Just (getSafePath sp))
  , lehExecBin = \bin bargs mCwd ->
      let binName  = T.unpack (textBinName bin)
          argTexts = map (T.unpack . textBinArg) bargs
          argv     = binName : argTexts
      in case mCwd of
           Nothing  -> runProgram argv Nothing
           Just rp  -> do
             e <- mkSafePath wsRoot (T.unpack (getRemotePath rp))
             case e of
               Left _err -> pure (Left ExecNotImplemented)
               Right sp  -> runProgram argv (Just (getSafePath sp))
  }

runShell :: [String] -> Maybe String -> IO (Either ExecError Text)
runShell = runFixedArgv False

runProgram :: [String] -> Maybe String -> IO (Either ExecError Text)
runProgram = runFixedArgv True

runFixedArgv :: Bool -> [String] -> Maybe String -> IO (Either ExecError Text)
runFixedArgv treat127AsMissing argv mCwd = do
  let (program, args) = case argv of
        (p : as) -> (p, as)
        []       -> error "runFixedArgv: empty argv (unreachable)"
      cp = (proc program args)
             { std_in = NoStream, std_out = CreatePipe, std_err = CreatePipe
             , cwd = mCwd
             , create_group = True
             }
  res <- try @IOError
         (withManagedProcess cp $ \ph _mIn mOut mErr -> do
            out <- readBoundedMaybe mOut defaultMaxOutputBytes
            err <- readBoundedMaybe mErr defaultMaxOutputBytes
            ec  <- waitForProcess ph
            pure (ec, out, err))
  case res of
    Left _ioErr                     -> pure (Left ExecNotImplemented)
    Right (ExitSuccess, out, _)     -> pure (Right out)
    Right (ExitFailure 127, _, _)
      | treat127AsMissing            -> pure (Left ExecNotImplemented)
    Right (ExitFailure n, out, err)  -> pure (Right (formatExitResult n out err))
