{-# LANGUAGE OverloadedStrings #-}
module Seal.Util.AppendLog
  ( appendLogLine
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

readLogLines :: FilePath -> IO [ByteString]
readLogLines path = do
  exists <- doesFileExist path
  if not exists
    then pure []
    else do
      bytes <- BS.readFile path
      let parts = BC.split '\n' bytes
      pure (filter (not . BS.null) (dropLast parts))
  where
    dropLast xs = take (length xs - 1) xs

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

writeAll :: Fd -> ByteString -> IO ()
writeAll fd bs =
  BSU.unsafeUseAsCStringLen bs $ \(ptr, len) -> go (castPtr ptr) len
  where
    go :: Ptr Word8 -> Int -> IO ()
    go _ 0 = pure ()
    go ptr remaining = do
      written <- fromIntegral <$> fdWriteBuf fd ptr (fromIntegral remaining)
      go (ptr `plusPtr` written) (remaining - written)
