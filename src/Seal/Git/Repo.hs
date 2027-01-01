{-# LANGUAGE OverloadedStrings #-}
module Seal.Git.Repo
  ( ConfigRepo (..)
  , openConfigRepo
  , ensureConfigRepo
  , gitAdd
  , gitCommit
  , gitCommitAll
  , gitHasCommits
  , gitShortHead
  , readProcessBinaryCwdEnv
  ) where

import Control.Exception (try, SomeException)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Directory (createDirectoryIfMissing, doesDirectoryExist)
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO (hClose, hFlush)
import System.Process
  ( CreateProcess (..), StdStream (..), proc, waitForProcess, withCreateProcess )

newtype ConfigRepo = ConfigRepo
  { crRoot :: FilePath
  }

openConfigRepo :: FilePath -> ConfigRepo
openConfigRepo = ConfigRepo

ensureConfigRepo :: FilePath -> IO ()
ensureConfigRepo root = do
  createDirectoryIfMissing True root
  let gitDir = root </> ".git"
  exists <- doesDirectoryExist gitDir
  if exists
    then ensureInitialCommit root
    else do
      _ <- runGit root ["init"]
      _ <- runGit root ["config", "user.name", "seal"]
      _ <- runGit root ["config", "user.email", "seal@localhost"]
      ensureInitialCommit root
  mapM_ (createDirectoryIfMissing True . (root </>)) ["skills", "agents", "memory"]

ensureInitialCommit :: FilePath -> IO ()
ensureInitialCommit root = do
  has <- gitHasCommits' root
  if has
    then pure ()
    else do
      _ <- runGit root ["commit", "--allow-empty", "-m", "seal: initialize config repo"]
      pure ()

gitHasCommits :: ConfigRepo -> IO Bool
gitHasCommits = gitHasCommits' . crRoot

gitHasCommits' :: FilePath -> IO Bool
gitHasCommits' root = do
  (ec, _out, _err) <- runGit root ["rev-parse", "--verify", "HEAD"]
  pure (ec == ExitSuccess)

gitShortHead :: ConfigRepo -> IO (Maybe Text)
gitShortHead repo = do
  (ec, out, _err) <- runGit (crRoot repo) ["rev-parse", "--short", "HEAD"]
  case ec of
    ExitSuccess -> pure (Just (T.strip out))
    ExitFailure _ -> pure Nothing

gitAdd :: ConfigRepo -> FilePath -> IO ()
gitAdd repo path = do
  (ec, _out, err) <- runGit (crRoot repo) ["add", "--", path]
  case ec of
    ExitSuccess -> pure ()
    ExitFailure n -> ioError (userError ("git add failed (" <> show n <> "): " <> T.unpack err))

gitCommit :: ConfigRepo -> Text -> IO Bool
gitCommit repo msg = do
  (ec, _out, err) <- runGit (crRoot repo) ["commit", "-m", T.unpack msg]
  case ec of
    ExitSuccess   -> pure True
    ExitFailure 1 -> pure False
    ExitFailure n -> ioError (userError ("git commit failed (" <> show n <> "): " <> T.unpack err))

gitCommitAll :: ConfigRepo -> FilePath -> Text -> IO Bool
gitCommitAll repo path msg = do
  gitAdd repo path
  gitCommit repo msg

runGit :: FilePath -> [String] -> IO (ExitCode, Text, Text)
runGit root args = do
  res <- try @SomeException (readProcessBinaryCwd (Just root) "git" args BS.empty)
  case res of
    Right (ec, out, err) ->
      pure (ec, TE.decodeUtf8Lenient out, TE.decodeUtf8Lenient err)
    Left e ->
      pure (ExitFailure 127, "", T.pack (show e))

readProcessBinaryCwd :: Maybe FilePath -> FilePath -> [String] -> ByteString
                     -> IO (ExitCode, ByteString, ByteString)
readProcessBinaryCwd mCwd cmdPath args input =
  withCreateProcess
    ( (proc cmdPath args)
        { cwd = mCwd
        , std_in = CreatePipe, std_out = CreatePipe, std_err = CreatePipe
        }
    ) $ \mIn mOut mErr ph -> do
      (hIn, hOut, hErr) <- case (mIn, mOut, mErr) of
        (Just a, Just b, Just c) -> pure (a, b, c)
        _ -> error "readProcessBinaryCwd: pipe creation failed (unreachable)"
      BS.hPutStr hIn input
      hFlush hIn
      hClose hIn
      out <- BS.hGetContents hOut
      err <- BS.hGetContents hErr
      ec  <- waitForProcess ph
      let !_ = BS.length out
          !_ = BS.length err
      pure (ec, out, err)

-- | Like 'readProcessBinaryCwd' but with an explicit environment override.
-- The given @[(String,String)]@ is MERGED over the current process
-- environment ('System.Environment.getEnvironment'), so the child still
-- inherits @PATH@, @HOME@, etc. Used by the clone seam
-- ('Seal.SourceControl.Clone') to inject @GIT_ASKPASS@ / @GIT_SSH_COMMAND@ /
-- @GIT_TERMINAL_PROMPT@ without re-implementing 'withCreateProcess'.
--
-- Security invariant: the @extras@ MUST carry only non-secret values (paths
-- + flags) — the clone seam ensures the secret bytes live only in the temp
-- files referenced by those paths, never in the env values themselves.
readProcessBinaryCwdEnv
  :: Maybe FilePath
  -> [(String, String)]
  -> FilePath
  -> [String]
  -> ByteString
  -> IO (ExitCode, ByteString, ByteString)
readProcessBinaryCwdEnv mCwd extras cmdPath args input = do
  inherited <- getEnvironment
  let mergedEnv = Map.toList (Map.union (Map.fromList extras) (Map.fromList inherited))
  withCreateProcess
    ( (proc cmdPath args)
        { cwd = mCwd
        , env = Just mergedEnv
        , std_in = CreatePipe, std_out = CreatePipe, std_err = CreatePipe
        }
    ) $ \mIn mOut mErr ph -> do
      (hIn, hOut, hErr) <- case (mIn, mOut, mErr) of
        (Just a, Just b, Just c) -> pure (a, b, c)
        _ -> error "readProcessBinaryCwdEnv: pipe creation failed (unreachable)"
      BS.hPutStr hIn input
      hFlush hIn
      hClose hIn
      out <- BS.hGetContents hOut
      err <- BS.hGetContents hErr
      ec  <- waitForProcess ph
      let !_ = BS.length out
          !_ = BS.length err
      pure (ec, out, err)
