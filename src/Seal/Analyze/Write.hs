{-# LANGUAGE OverloadedStrings #-}
-- | The only module in the analyze command that writes anything.
--
-- It exists as a separate module for one reason: an import-grep test cannot
-- both forbid @renameFile@ in the command's module *and* require it for atomic
-- writes. Isolating the writer makes "exactly one module can write" checkable
-- rather than asserted (design §1, tests 29/29b).
--
-- Its two responsibilities are both about not damaging transcripts:
--
--   * the **self-overwrite guard** — refuse to write output over one of the
--     command's own inputs, catching symlinked parents and hardlinks as well as
--     plain path equality;
--   * the **atomic CSV write** — @openTempFile@ in the destination's own
--     directory then @renameFile@, so a failure mid-write leaves any previous
--     file intact instead of truncated.
module Seal.Analyze.Write
  ( WriteError (..)
  , renderWriteError
  , checkNotInput
  , isInsideDir
  , writeCsvFile
  , writeCsvStdout
  ) where

import Control.Exception (IOException, bracketOnError, try)
import Data.ByteString.Builder (Builder, hPutBuilder)
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import System.Directory
  ( canonicalizePath, doesFileExist, removeFile, renameFile )
import System.FilePath (takeDirectory, takeFileName)
import System.IO (hClose, openBinaryTempFile, stdout)
import System.Posix.Files (FileStatus, deviceID, fileID, getFileStatus)

-- | Why a write was refused or failed.
data WriteError
  = WriteOverInput FilePath
    -- ^ the @--csv@ path is also an input; writing would truncate a transcript
  | WriteInsideHome FilePath FilePath
    -- ^ the @--csv@ path is inside the seal home (path, home); "input" means
    -- any file under the seal home, not three filenames (finding 93)
  | WriteFailed FilePath Text
    -- ^ an I/O failure, naming the path that failed
  deriving stock (Eq, Show)

renderWriteError :: WriteError -> Text
renderWriteError = \case
  WriteOverInput p ->
    "seal analyze: refusing to overwrite an input transcript: --csv "
      <> T.pack p <> " is one of the session directory's input files"
  WriteInsideHome p home ->
    "seal analyze: refusing to write --csv " <> T.pack p
      <> " inside the seal home (" <> T.pack home <> ")"
  WriteFailed p why ->
    "seal analyze: cannot write " <> T.pack p <> ": " <> why

-- | Canonicalise a path that may not exist yet, and that may be a symlink
-- whose target does not exist: @canonicalizePath@ resolves every existing
-- component (including a dangling link's target) and leaves the rest lexical.
canonicalise :: FilePath -> IO FilePath
canonicalise = canonicalizePath

-- | Is @path@ inside @dir@, after resolving both with @realpath@?
--
-- The parent of @path@ is resolved so a not-yet-existing leaf, a @../@ escape
-- and a symlinked parent are all judged by where the write would really land
-- (finding 127). @dir@ is canonicalised the same way.
isInsideDir :: FilePath -> FilePath -> IO Bool
isInsideDir dir path = do
  -- canonicalise the whole path (follows a symlinked leaf when it exists) and
  -- the parent (a not-yet-existing leaf still resolves its directory)
  resolved <- canonicalise path
  parentCanon <- canonicalise (takeDirectory path)
  dirCanon <- canonicalise dir
  pure (dirCanon == parentCanon || isUnder dirCanon resolved || isUnder dirCanon parentCanon)
  where
    isUnder d p = d == p || (d <> "/") `isPrefix` p
    isPrefix [] _ = True
    isPrefix _ [] = False
    isPrefix (x : xs) (y : ys) = x == y && isPrefix xs ys

-- | Refuse a @--csv@ path that names one of the inputs.
--
-- Three ways two paths can be the same file, all covered: equality after
-- canonicalisation; a symlinked parent directory (canonicalising the parent
-- resolves it even when the leaf does not exist yet); and a hardlink, which has
-- a different path but the same device and inode.
checkNotInput :: FilePath -> [FilePath] -> IO (Either WriteError ())
checkNotInput csvPath inputs = do
  csvCanon <- canonicalise csvPath
  csvId    <- identity csvPath
  checked  <- mapM (\p -> (,) <$> canonicalise p <*> identity p) inputs
  pure $ if any (same csvCanon csvId) checked
           then Left (WriteOverInput csvPath)
           else Right ()
  where
    same csvCanon csvId (pCanon, pId) =
      csvCanon == pCanon || (isJust csvId && csvId == pId)

    identity p = do
      exists <- doesFileExist p
      if not exists
        then pure Nothing
        else do
          r <- try (getFileStatus p) :: IO (Either IOException FileStatus)
          pure (either (const Nothing) (Just . pair) r)

    pair st = (show (deviceID st), show (fileID st))

-- | Write the CSV atomically: a uniquely-named temp file in the destination's
-- own directory, then rename into place.
--
-- Consequences stated rather than discovered (design §6): a @--csv@ that is a
-- symlink is *replaced*, not written through; a @SIGKILL@ leaves the temp file
-- behind; and a failure leaves any previous file intact.
writeCsvFile :: FilePath -> Builder -> IO (Either WriteError ())
writeCsvFile path builder = do
  let dir = takeDirectory path
  result <- try (bracketOnError
    (openBinaryTempFile dir (takeFileName path))
    cleanupTemp
    (\(tmp, h) -> do
        hPutBuilder h builder
        hClose h
        renameFile tmp path))
  pure $ case result of
    Right ()                -> Right ()
    Left (e :: IOException) -> Left (WriteFailed path (T.pack (show e)))
  where
    cleanupTemp (tmp, h) = do
      _ <- try (hClose h) :: IO (Either IOException ())
      _ <- try (removeFile tmp) :: IO (Either IOException ())
      pure ()

-- | Stream the CSV to stdout for @--csv -@.
writeCsvStdout :: Builder -> IO ()
writeCsvStdout = hPutBuilder stdout
