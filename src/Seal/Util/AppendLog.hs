{-# LANGUAGE OverloadedStrings #-}
-- | A small append-only log of JSON lines, written by one gateway thread at a
-- time.
--
-- Each 'appendLogLine' opens the file in append mode (created @0600@), writes
-- one line, @fsync@s and closes, so a line is durable before the caller goes
-- on. A crash part-way through a write can leave a torn last line with no
-- newline. 'readLogLines' returns only the complete lines, and
-- 'repairLogTail' ends a torn tail with a newline so the next append starts
-- on a line of its own; the torn bytes then read as one line that no decoder
-- accepts, and are skipped.
--
-- Callers serialise their own appends (one writer per file); this module has
-- no lock.
module Seal.Util.AppendLog
  ( appendLogLine
  , createLog
  , readLogLines
  , repairLogTail
  ) where

import Control.Exception (bracket)
import Control.Monad (when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Unsafe qualified as BSU
import Data.Word (Word8)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath (takeDirectory)
import System.Posix.IO
  ( OpenFileFlags (..), OpenMode (..), closeFd, defaultFileFlags, fdWriteBuf, openFd )
import System.Posix.Types (Fd, FileMode)
import System.Posix.Unistd (fileSynchronise)

-- | Append one line (a newline is added) and wait until it is on disk. The
-- line must not contain a newline itself; one that does is refused with
-- 'Left' and nothing is written.
appendLogLine :: FilePath -> ByteString -> IO (Either String ())
appendLogLine path line
  | BC.elem '\n' line = pure (Left "a log line must not contain a newline")
  | otherwise = do
      writeDurably path (line <> "\n")
      pure (Right ())

-- | The complete lines of the log, oldest first. A missing file is an empty
-- log; a last line without its newline is left out.
readLogLines :: FilePath -> IO [ByteString]
readLogLines path = do
  exists <- doesFileExist path
  if not exists
    then pure []
    else do
      bytes <- BS.readFile path
      let parts = BC.split '\n' bytes
      -- 'split' yields a final empty piece after a trailing newline and the
      -- torn tail otherwise; either way the last piece is not a whole line.
      pure (filter (not . BS.null) (dropLast parts))
  where
    dropLast xs = take (length xs - 1) xs

-- | Create the log, empty and private, if it isn't there yet.
createLog :: FilePath -> IO ()
createLog path = writeDurably path ""

-- | End a torn last line with a newline, so the next append is not glued to
-- it. A missing or empty file, or one that already ends in a newline, is
-- left alone.
repairLogTail :: FilePath -> IO ()
repairLogTail path = do
  exists <- doesFileExist path
  when exists $ do
    bytes <- BS.readFile path
    case BC.unsnoc bytes of
      Just (_, lastChar) | lastChar /= '\n' -> writeDurably path "\n"
      _ -> pure ()

writeDurably :: FilePath -> ByteString -> IO ()
writeDurably path bytes = do
  createDirectoryIfMissing True (takeDirectory path)
  let flags = defaultFileFlags { append = True, creat = Just (0o600 :: FileMode) }
  bracket (openFd path WriteOnly flags) closeFd $ \fd -> do
    writeAll fd bytes
    fileSynchronise fd

-- | Write the whole buffer, advancing past short writes.
writeAll :: Fd -> ByteString -> IO ()
writeAll fd bs =
  BSU.unsafeUseAsCStringLen bs $ \(ptr, len) -> go (castPtr ptr) len
  where
    go :: Ptr Word8 -> Int -> IO ()
    go _ 0 = pure ()
    go ptr remaining = do
      written <- fromIntegral <$> fdWriteBuf fd ptr (fromIntegral remaining)
      go (ptr `plusPtr` written) (remaining - written)
