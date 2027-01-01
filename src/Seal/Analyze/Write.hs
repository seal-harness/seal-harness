{-# LANGUAGE OverloadedStrings #-}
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

data WriteError
  = WriteOverInput FilePath
  | WriteInsideHome FilePath FilePath
  | WriteFailed FilePath Text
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

canonicalise :: FilePath -> IO FilePath
canonicalise = canonicalizePath

isInsideDir :: FilePath -> FilePath -> IO Bool
isInsideDir dir path = do
  resolved <- canonicalise path
  parentCanon <- canonicalise (takeDirectory path)
  dirCanon <- canonicalise dir
  pure (dirCanon == parentCanon || isUnder dirCanon resolved || isUnder dirCanon parentCanon)
  where
    isUnder d p = d == p || (d <> "/") `isPrefix` p
    isPrefix [] _ = True
    isPrefix _ [] = False
    isPrefix (x : xs) (y : ys) = x == y && isPrefix xs ys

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

writeCsvStdout :: Builder -> IO ()
writeCsvStdout = hPutBuilder stdout
