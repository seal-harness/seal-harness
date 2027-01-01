{-# LANGUAGE OverloadedStrings #-}
module Seal.Tools.Exec.FileExplorer
  ( FileExplorerHandle (..)
  , FileExplorerErr (..)
  , FileEntry (..)
  , FileStat (..)
  , FileListing (..)
  , FileContent (..)
  , mkLocalFileExplorer
  , mkRemoteFileExplorer
  , mkFailClosedFileExplorer
  , listingEntryLimit
  ) where

import Control.Exception (IOException, try)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Char (isDigit, isSpace)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.List (sortBy)
import Data.Maybe (mapMaybe)
import Data.Ord (comparing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime)
import Data.Time.Clock.POSIX (posixSecondsToUTCTime, utcTimeToPOSIXSeconds)
import System.Directory
  ( doesDirectoryExist, doesFileExist, getHomeDirectory, getFileSize
  , getModificationTime, listDirectory, pathIsSymbolicLink
  , canonicalizePath
  )
import System.FilePath (joinPath, splitDirectories, (</>))
import System.IO (IOMode (..), SeekMode (..), hFileSize, hSeek, withBinaryFile)
import System.IO.Error (isDoesNotExistError, isPermissionError)
import Text.Read (readMaybe)

import Seal.Security.Path (blockedNames, lexicalCollapse)
import Seal.Tools.Args (mkShellCommand)
import Seal.Tools.Exec.Remote (RemoteRunner, runRemoteShell, runRemoteBytes, runRemoteStream, sshExecArgv)
import Seal.Tools.Exec.Types (ExecError (..), SshConfig (..), getSshHost)
import Seal.Tools.Exec.UntrustedIO (shellQuote)

data FileExplorerErr
  = FeNotFound
  | FeIsDirectory
  | FeNotADirectory
  | FePermissionDenied
  | FeIo !Text
  | FeExec !Text
  | FeTruncated
  | FeTooLarge
  | FeDisabled
  deriving stock (Eq, Show)

data FileEntry = FileEntry
  { feName :: !Text
  , feIsDir :: !Bool
  , feIsSymlink :: !Bool
  , feSize :: !(Maybe Integer)
  , feMtime :: !(Maybe UTCTime)
  } deriving stock (Eq, Show)

data FileListing = FileListing
  { flPath :: !Text
  , flEntries :: ![FileEntry]
  , flTruncated :: !Bool
  , flWarning :: !(Maybe Text)
  } deriving stock (Eq, Show)

data FileContent = FileContent
  { fcPath :: !Text
  , fcContent :: !Text
  , fcTruncated :: !Bool
  , fcLinesRead :: !Int
  , fcIsBinary :: !Bool
  } deriving stock (Eq, Show)

data FileStat = FileStat
  { fsPath :: !Text
  , fsSize :: !Integer
  , fsMtimeEpoch :: !(Maybe Integer)
  } deriving stock (Eq, Show)

data FileExplorerHandle = FileExplorerHandle
  { feListDirectory :: FilePath -> IO (Either FileExplorerErr FileListing)
  , feListDirectories :: [FilePath] -> IO (Either FileExplorerErr [FileListing])
  , feReadFile :: FilePath -> IO (Either FileExplorerErr FileContent)
  , feReadFileBytes :: FilePath -> IO (Either FileExplorerErr (ByteString, Bool))
  , feStatFile :: FilePath -> IO (Either FileExplorerErr FileStat)
  , feReadRange :: FilePath -> Integer -> Int -> IO (Either FileExplorerErr ByteString)
  , feCanonicalize :: FilePath -> IO (Either FileExplorerErr FilePath)
  , feResolveHome :: IO (Either FileExplorerErr FilePath)
  }

listingEntryLimit :: Int
listingEntryLimit = 10000

notFoundMarker :: Text
notFoundMarker = "___SEAL_NOTFOUND___"

notDirMarker :: Text
notDirMarker = "___SEAL_NOTDIR___"

isDirMarker :: Text
isDirMarker = "___SEAL_ISDIR___"

truncationMarker :: Text
truncationMarker = "[output truncated at"

sensitiveWarning :: Text
sensitiveWarning = "This directory contains sensitive files"

collapsePath :: FilePath -> FilePath
collapsePath = joinPath . lexicalCollapse . splitDirectories

checkBlocked :: FilePath -> Maybe Text
checkBlocked path =
  if any (`elem` blockedNames) (splitDirectories path)
    then Just sensitiveWarning
    else Nothing

mapRemoteExecError :: SshConfig -> ExecError -> FileExplorerErr
mapRemoteExecError sshCfg = \case
  ExecHostKeyUnknown -> FeExec
    ("remote host key not in known_hosts (TOFU adoption not available from the file explorer). "
     <> "Add the key manually with: ssh-keyscan -H "
     <> getSshHost (scHost sshCfg)
     <> " >> " <> T.pack (scKnownHosts sshCfg))
  e -> FeExec (T.pack (show e))

mkFailClosedFileExplorer :: FileExplorerHandle
mkFailClosedFileExplorer = FileExplorerHandle
  { feListDirectory = \_ -> pure (Left FeDisabled)
  , feListDirectories = \_ -> pure (Left FeDisabled)
  , feReadFile = \_ -> pure (Left FeDisabled)
  , feReadFileBytes = \_ -> pure (Left FeDisabled)
  , feStatFile = \_ -> pure (Left FeDisabled)
  , feReadRange = \_ _ _ -> pure (Left FeDisabled)
  , feCanonicalize = \_ -> pure (Left FeDisabled)
  , feResolveHome = pure (Left FeDisabled)
  }

mkLocalFileExplorer :: Int -> Int -> FileExplorerHandle
mkLocalFileExplorer readCeiling downloadChunkBytes = FileExplorerHandle
  { feListDirectory = localListDirectory readCeiling
  , feListDirectories = localListDirectories readCeiling
  , feReadFile = localReadFile readCeiling
  , feReadFileBytes = localReadFileBytes readCeiling
  , feStatFile = localStatFile
  , feReadRange = localReadRange downloadChunkBytes
  , feCanonicalize = localCanonicalize
  , feResolveHome = localResolveHome
  }

readBoundedFile :: FilePath -> Int -> IO (BS.ByteString, Bool)
readBoundedFile path maxBytes = withBinaryFile path ReadMode $ \h -> do
  total <- hFileSize h
  let toRead = fromIntegral (min (fromIntegral maxBytes) total)
  bs <- BS.hGet h toRead
  pure (bs, total > fromIntegral maxBytes)

localListDirectory :: Int -> FilePath -> IO (Either FileExplorerErr FileListing)
localListDirectory _ origPath = do
  let path = collapsePath origPath
      warning = checkBlocked path
  exists <- try (doesDirectoryExist path) :: IO (Either IOException Bool)
  case exists of
    Left ioErr
      | isDoesNotExistError ioErr -> pure (Left FeNotFound)
      | isPermissionError ioErr -> pure (Left FePermissionDenied)
      | otherwise -> pure (Left (FeIo (T.pack (show ioErr))))
    Right False -> do
      isFile <- try (doesFileExist path) :: IO (Either IOException Bool)
      case isFile of
        Right True -> pure (Left FeNotADirectory)
        Right False -> pure (Left FeNotFound)
        Left ioErr
          | isPermissionError ioErr -> pure (Left FePermissionDenied)
          | otherwise -> pure (Left FeNotFound)
    Right True -> do
      eNames <- try (listDirectory path) :: IO (Either IOException [FilePath])
      case eNames of
        Left ioErr
          | isPermissionError ioErr -> pure (Left FePermissionDenied)
          | otherwise -> pure (Left (FeIo (T.pack (show ioErr))))
        Right names -> do
          entries <- mapM (localEntry path) names
          let sorted = sortBy (comparing (\e -> (not (feIsDir e), feName e))) entries
              (kept, truncated) =
                if length sorted > listingEntryLimit
                  then (take listingEntryLimit sorted, True)
                  else (sorted, False)
          pure (Right FileListing
            { flPath = T.pack path
            , flEntries = kept
            , flTruncated = truncated
            , flWarning = warning
            })

localListDirectories :: Int -> [FilePath] -> IO (Either FileExplorerErr [FileListing])
localListDirectories ceilingBytes = go []
  where
    go acc [] = pure (Right (reverse acc))
    go acc (p : ps) = do
      r <- localListDirectory ceilingBytes p
      case r of
        Left e -> pure (Left e)
        Right l -> go (l : acc) ps

localEntry :: FilePath -> FilePath -> IO FileEntry
localEntry parent name = do
  let full = parent </> name
  eLink <- try (pathIsSymbolicLink full) :: IO (Either IOException Bool)
  case eLink of
    Right True -> pure FileEntry
      { feName = T.pack name
      , feIsDir = False
      , feIsSymlink = True
      , feSize = Nothing
      , feMtime = Nothing
      }
    _ -> do
      isDir <- try (doesDirectoryExist full) :: IO (Either IOException Bool)
      case isDir of
        Right True -> do
          eMtime <- try (getModificationTime full) :: IO (Either IOException UTCTime)
          pure FileEntry
            { feName = T.pack name
            , feIsDir = True
            , feIsSymlink = False
            , feSize = Nothing
            , feMtime = either (const Nothing) Just eMtime
            }
        _ -> do
          isFile <- try (doesFileExist full) :: IO (Either IOException Bool)
          case isFile of
            Right True -> do
              eSize <- try (getFileSize full) :: IO (Either IOException Integer)
              eMtime <- try (getModificationTime full) :: IO (Either IOException UTCTime)
              pure FileEntry
                { feName = T.pack name
                , feIsDir = False
                , feIsSymlink = False
                , feSize = either (const Nothing) Just eSize
                , feMtime = either (const Nothing) Just eMtime
                }
            _ -> pure FileEntry
              { feName = T.pack name
              , feIsDir = False
              , feIsSymlink = False
              , feSize = Nothing
              , feMtime = Nothing
              }

localReadFile :: Int -> FilePath -> IO (Either FileExplorerErr FileContent)
localReadFile ceilingBytes origPath = do
  let path = collapsePath origPath
  eRes <- checkReadable path
  case eRes of
    Left err -> pure (Left err)
    Right () -> do
      eBs <- try (readBoundedFile path ceilingBytes)
                :: IO (Either IOException (BS.ByteString, Bool))
      case eBs of
        Left ioErr
          | isPermissionError ioErr -> pure (Left FePermissionDenied)
          | isDoesNotExistError ioErr -> pure (Left FeNotFound)
          | otherwise -> pure (Left (FeIo (T.pack (show ioErr))))
        Right (bs, truncated) -> do
          let isBinary = BS.elem 0 bs
              content = if isBinary then "" else TE.decodeUtf8Lenient bs
              linesRead = if isBinary then 0 else length (T.lines content)
          pure (Right FileContent
            { fcPath = T.pack path
            , fcContent = content
            , fcTruncated = truncated
            , fcLinesRead = linesRead
            , fcIsBinary = isBinary
            })

localReadFileBytes :: Int -> FilePath -> IO (Either FileExplorerErr (ByteString, Bool))
localReadFileBytes ceilingBytes origPath = do
  let path = collapsePath origPath
  eRes <- checkReadable path
  case eRes of
    Left err -> pure (Left err)
    Right () -> do
      eBs <- try (readBoundedFile path ceilingBytes)
                :: IO (Either IOException (BS.ByteString, Bool))
      case eBs of
        Left ioErr
          | isPermissionError ioErr -> pure (Left FePermissionDenied)
          | isDoesNotExistError ioErr -> pure (Left FeNotFound)
          | otherwise -> pure (Left (FeIo (T.pack (show ioErr))))
        Right (bs, truncated) -> pure (Right (bs, truncated))

localStatFile :: FilePath -> IO (Either FileExplorerErr FileStat)
localStatFile origPath = do
  let path = collapsePath origPath
  eRes <- checkReadable path
  case eRes of
    Left err -> pure (Left err)
    Right () -> do
      eSize <- try (getFileSize path) :: IO (Either IOException Integer)
      case eSize of
        Left ioErr
          | isPermissionError ioErr -> pure (Left FePermissionDenied)
          | isDoesNotExistError ioErr -> pure (Left FeNotFound)
          | otherwise -> pure (Left (FeIo (T.pack (show ioErr))))
        Right size -> do
          eMtime <- try (getModificationTime path) :: IO (Either IOException UTCTime)
          let mtimeEpoch = case eMtime of
                Right t -> Just (floor (utcTimeToPOSIXSeconds t))
                Left _  -> Nothing
          pure (Right FileStat
            { fsPath = T.pack path
            , fsSize = size
            , fsMtimeEpoch = mtimeEpoch
            })

localReadRange :: Int -> FilePath -> Integer -> Int
              -> IO (Either FileExplorerErr ByteString)
localReadRange _chunkCap origPath offset len = do
  let path = collapsePath origPath
  eRes <- checkReadable path
  case eRes of
    Left err -> pure (Left err)
    Right () -> do
      eBs <- try (withBinaryFile path ReadMode $ \h -> do
                    total <- hFileSize h
                    if offset >= total
                      then pure Nothing
                      else do
                        hSeek h AbsoluteSeek offset
                        Just <$> BS.hGetSome h len)
                :: IO (Either IOException (Maybe ByteString))
      case eBs of
        Left ioErr
          | isPermissionError ioErr -> pure (Left FePermissionDenied)
          | isDoesNotExistError ioErr -> pure (Left FeNotFound)
          | otherwise -> pure (Left (FeIo (T.pack (show ioErr))))
        Right Nothing -> pure (Left (FeIo "read past EOF"))
        Right (Just bs) -> pure (Right bs)

checkReadable :: FilePath -> IO (Either FileExplorerErr ())
checkReadable path = do
  eDir <- try (doesDirectoryExist path) :: IO (Either IOException Bool)
  case eDir of
    Left ioErr
      | isDoesNotExistError ioErr -> pure (Left FeNotFound)
      | isPermissionError ioErr -> pure (Left FePermissionDenied)
      | otherwise -> pure (Left (FeIo (T.pack (show ioErr))))
    Right True -> pure (Left FeIsDirectory)
    Right False -> do
      eFile <- try (doesFileExist path) :: IO (Either IOException Bool)
      case eFile of
        Right True -> pure (Right ())
        Right False -> pure (Left FeNotFound)
        Left ioErr
          | isPermissionError ioErr -> pure (Left FePermissionDenied)
          | otherwise -> pure (Left FeNotFound)

localResolveHome :: IO (Either FileExplorerErr FilePath)
localResolveHome = do
  eHome <- try getHomeDirectory :: IO (Either IOException FilePath)
  pure $ case eHome of
    Left ioErr -> Left (FeIo (T.pack (show ioErr)))
    Right home -> Right home

localCanonicalize :: FilePath -> IO (Either FileExplorerErr FilePath)
localCanonicalize origPath = do
  let path = collapsePath origPath
  eCanon <- try (canonicalizePath path) :: IO (Either IOException FilePath)
  pure $ case eCanon of
    Left ioErr -> Left (FeIo (T.pack (show ioErr)))
    Right canon -> Right canon

mkRemoteFileExplorer :: SshConfig -> RemoteRunner -> Int -> Int -> IO FileExplorerHandle
mkRemoteFileExplorer sshCfg runner readCeiling downloadChunkBytes = do
  homeCache <- newIORef Nothing
  pure $ FileExplorerHandle
    { feListDirectory = remoteListDirectory sshCfg runner readCeiling
    , feListDirectories = remoteListDirectories sshCfg runner readCeiling
    , feReadFile = remoteReadFile sshCfg runner readCeiling
    , feReadFileBytes = remoteReadFileBytes sshCfg runner readCeiling
    , feStatFile = remoteStatFile sshCfg runner
    , feReadRange = remoteReadRange sshCfg runner downloadChunkBytes
    , feCanonicalize = remoteCanonicalize sshCfg runner
    , feResolveHome = remoteResolveHome sshCfg runner homeCache
    }

remoteListDirectory
  :: SshConfig -> RemoteRunner -> Int -> FilePath
  -> IO (Either FileExplorerErr FileListing)
remoteListDirectory sshCfg runner _ origPath = do
  let path = collapsePath origPath
      warning = checkBlocked path
      cmdText = remoteListCmd path
  case mkShellCommand cmdText of
    Left _ -> pure (Left (FeExec "invalid command (NUL in path?)"))
    Right cmd -> do
      res <- runRemoteShell Nothing runner sshCfg cmd
      case res of
        Left e -> pure (Left (mapRemoteExecError sshCfg e))
        Right out -> do
          let (cleanOut, runnerTruncated) = stripTruncationMarker out
          if notFoundMarker `T.isPrefixOf` cleanOut
            then pure (Left FeNotFound)
            else if notDirMarker `T.isPrefixOf` cleanOut
              then pure (Left FeNotADirectory)
              else do
                let entries = sortBy
                      (comparing (\e -> (not (feIsDir e), feName e)))
                      (parseRemoteListing cleanOut)
                    (kept, listTruncated) =
                      if length entries > listingEntryLimit
                        then (take listingEntryLimit entries, True)
                        else (entries, False)
                pure (Right FileListing
                  { flPath = T.pack path
                  , flEntries = kept
                  , flTruncated = runnerTruncated || listTruncated
                  , flWarning = warning
                  })

remoteReadFile
  :: SshConfig -> RemoteRunner -> Int -> FilePath
  -> IO (Either FileExplorerErr FileContent)
remoteReadFile sshCfg runner ceilingBytes origPath = do
  let path = collapsePath origPath
      cmdText = remoteReadCmd path ceilingBytes
  case mkShellCommand cmdText of
    Left _ -> pure (Left (FeExec "invalid command (NUL in path?)"))
    Right cmd -> do
      res <- runRemoteShell Nothing runner sshCfg cmd
      case res of
        Left e -> pure (Left (mapRemoteExecError sshCfg e))
        Right out -> do
          let (cleanOut, runnerTruncated) = stripTruncationMarker out
          if notFoundMarker `T.isPrefixOf` cleanOut
            then pure (Left FeNotFound)
            else if isDirMarker `T.isPrefixOf` cleanOut
              then pure (Left FeIsDirectory)
              else do
                let bs = TE.encodeUtf8 cleanOut
                    truncated = runnerTruncated || BS.length bs >= ceilingBytes
                    isBinary = BS.elem 0 bs
                    content = if isBinary then "" else cleanOut
                    linesRead = if isBinary then 0 else length (T.lines content)
                pure (Right FileContent
                  { fcPath = T.pack path
                  , fcContent = content
                  , fcTruncated = truncated
                  , fcLinesRead = linesRead
                  , fcIsBinary = isBinary
                  })

remoteReadFileBytes
  :: SshConfig -> RemoteRunner -> Int -> FilePath
  -> IO (Either FileExplorerErr (ByteString, Bool))
remoteReadFileBytes sshCfg runner ceilingBytes origPath = do
  let path = collapsePath origPath
      cmdText = remoteReadCmd path ceilingBytes
      notFoundBs = TE.encodeUtf8 (notFoundMarker <> "\n")
      isDirBs = TE.encodeUtf8 (isDirMarker <> "\n")
  case mkShellCommand cmdText of
    Left _ -> pure (Left (FeExec "invalid command (NUL in path?)"))
    Right _ -> do
      res <- runRemoteBytes runner (sshExecArgv sshCfg cmdText)
      case res of
        Left e -> pure (Left (mapRemoteExecError sshCfg e))
        Right (bs, transportTruncated) -> do
          let truncated = transportTruncated || BS.length bs >= ceilingBytes
          if notFoundBs `BS.isPrefixOf` bs
            then pure (Left FeNotFound)
            else if isDirBs `BS.isPrefixOf` bs
              then pure (Left FeIsDirectory)
              else pure (Right (bs, truncated))

remoteStatFile
  :: SshConfig -> RemoteRunner -> FilePath
  -> IO (Either FileExplorerErr FileStat)
remoteStatFile sshCfg runner origPath = do
  let path = collapsePath origPath
      cmdText = remoteStatCmd path
  case mkShellCommand cmdText of
    Left _ -> pure (Left (FeExec "invalid command (NUL in path?)"))
    Right cmd -> do
      res <- runRemoteShell Nothing runner sshCfg cmd
      case res of
        Left e -> pure (Left (mapRemoteExecError sshCfg e))
        Right out ->
          if notFoundMarker `T.isPrefixOf` out
            then pure (Left FeNotFound)
            else if isDirMarker `T.isPrefixOf` out
              then pure (Left FeIsDirectory)
              else case parseStatOutput out of
                Left e -> pure (Left e)
                Right (size, mtime) -> pure (Right FileStat
                  { fsPath = T.pack path
                  , fsSize = size
                  , fsMtimeEpoch = mtime
                  })

-- | Read a range of bytes from a remote file via SSH @dd bs=$chunkSize
-- skip=$index count=1 if="$p" 2>/dev/null@. Uses 'runRemoteStream'
-- (NOT 'runRemoteBytes') so chunks larger than 50K are not truncated by
-- the transport cap. The path is 'shellQuote'-d.
--
-- The block size is ALWAYS @chunkCap@, never the caller's @len@: @dd@'s
-- @skip=@ is in blocks of @bs=@, so a short final request must not shrink
-- @bs@ or the start offset (index * bs) would move. The requested @len@ is
-- sliced from the block the offset lands in; every caller's offset is a
-- multiple of @chunkCap@ (the downloader's chunk size).
--
-- The stdout handle is drained with 'BS.hGet', not 'BS.hGetSome': a pipe
-- delivers at most one buffer's worth per read (~64 KiB here), so a single
-- @hGetSome@ silently drops the rest of a 4 MiB chunk. That corruption
-- surfaced as partially decoded images (the decoder sees a valid header but
-- only a fraction of the pixel data).
remoteReadRange
  :: SshConfig -> RemoteRunner -> Int -> FilePath -> Integer -> Int
  -> IO (Either FileExplorerErr ByteString)
remoteReadRange sshCfg runner chunkCap origPath offset len = do
  let path = collapsePath origPath
      blockSize = max 1 chunkCap
      index = offset `div` fromIntegral blockSize
      want = min len blockSize
      cmdText = remoteReadRangeCmd path blockSize (fromIntegral index)
  case mkShellCommand cmdText of
    Left _ -> pure (Left (FeExec "invalid command (NUL in path?)"))
    Right _ -> do
      let argv = sshExecArgv sshCfg cmdText
      res <- runRemoteStream runner argv $ \h ->
               BS.hGet h blockSize
      case res of
        Left e -> pure (Left (mapRemoteExecError sshCfg e))
        Right bs
          | BS.null bs -> pure (Left (FeIo "read past EOF"))
          | otherwise -> pure (Right (BS.take want bs))

remoteResolveHome
  :: SshConfig -> RemoteRunner -> IORef (Maybe FilePath)
  -> IO (Either FileExplorerErr FilePath)
remoteResolveHome sshCfg runner ref = do
  cached <- readIORef ref
  case cached of
    Just h -> pure (Right h)
    Nothing -> case mkShellCommand "echo $HOME" of
      Left _ -> pure (Left (FeExec "invalid command"))
      Right cmd -> do
        res <- runRemoteShell Nothing runner sshCfg cmd
        case res of
          Left e -> pure (Left (mapRemoteExecError sshCfg e))
          Right out -> do
            let home = T.unpack (T.strip out)
            if T.null (T.strip out)
              then pure (Left (FeIo "empty home directory"))
              else do
                writeIORef ref (Just home)
                pure (Right home)

remoteCanonicalize
  :: SshConfig -> RemoteRunner -> FilePath
  -> IO (Either FileExplorerErr FilePath)
remoteCanonicalize sshCfg runner origPath = do
  let path = collapsePath origPath
      cmdText = T.pack $ unwords
        [ "readlink -f -- " <> shellQuote path ]
  case mkShellCommand cmdText of
    Left _ -> pure (Left (FeExec "invalid command (NUL in path?)"))
    Right cmd -> do
      res <- runRemoteShell Nothing runner sshCfg cmd
      case res of
        Left e -> pure (Left (mapRemoteExecError sshCfg e))
        Right out ->
          let canon = T.unpack (T.strip out)
          in if T.null (T.strip out)
               then pure (Left (FeIo "readlink returned empty"))
               else pure (Right canon)

remoteListCmd :: FilePath -> Text
remoteListCmd path =
  T.pack $ unwords
    [ "p=" <> shellQuote path <> ";"
    , "if [ ! -e \"$p\" ]; then echo \"" <> T.unpack notFoundMarker <> "\";"
    , "elif [ ! -d \"$p\" ]; then echo \"" <> T.unpack notDirMarker <> "\";"
    , "else ls -1A -- \"$p\" 2>/dev/null | while IFS= read -r name; do"
    , "full=\"$p/$name\";"
    , "if [ -L \"$full\" ]; then echo \"S|$name\";"
    , "elif [ -d \"$full\" ]; then echo \"D|$name\";"
    , "elif [ -f \"$full\" ]; then"
    , "sz=$(stat -c %s -- \"$full\" 2>/dev/null || stat -f%z \"$full\" 2>/dev/null || echo 0);"
    , "mt=$(stat -c %Y -- \"$full\" 2>/dev/null || stat -f%m \"$full\" 2>/dev/null || echo 0);"
    , "echo \"F|$name|$sz|$mt\";"
    , "else echo \"O|$name\"; fi;"
    , "done;"
    , "fi"
    ]

remoteReadCmd :: FilePath -> Int -> Text
remoteReadCmd path ceilingBytes =
  T.pack $ unwords
    [ "p=" <> shellQuote path <> ";"
    , "if [ ! -e \"$p\" ]; then echo \"" <> T.unpack notFoundMarker <> "\";"
    , "elif [ -d \"$p\" ]; then echo \"" <> T.unpack isDirMarker <> "\";"
    , "else head -c " <> show ceilingBytes <> " -- \"$p\";"
    , "fi"
    ]

remoteStatCmd :: FilePath -> Text
remoteStatCmd path =
  T.pack $ unwords
    [ "p=" <> shellQuote path <> ";"
    , "if [ ! -e \"$p\" ]; then echo \"" <> T.unpack notFoundMarker <> "\";"
    , "elif [ -d \"$p\" ]; then echo \"" <> T.unpack isDirMarker <> "\";"
    , "else stat -c '%s %Y' -- \"$p\" 2>/dev/null || stat -f '%z %m' -- \"$p\" 2>/dev/null;"
    , "fi"
    ]

remoteReadRangeCmd :: FilePath -> Int -> Int -> Text
remoteReadRangeCmd path chunkSize index =
  T.pack $ unwords
    [ "dd bs=" <> show chunkSize
    , "skip=" <> show index
    , "count=1"
    , "if=" <> shellQuote path
    , "2>/dev/null"
    ]

dirHeaderTag :: Text
dirHeaderTag = "%%D|"

remoteListDirsCmd :: [FilePath] -> Text
remoteListDirsCmd paths = T.intercalate "; " (map one paths)
  where
    one :: FilePath -> Text
    one path = T.pack $ unwords
      [ "p=" <> shellQuote path <> ";"
      , "echo " <> shellQuote (T.unpack dirHeaderTag <> path) <> ";"
      , "if [ ! -e \"$p\" ]; then echo \"" <> T.unpack notFoundMarker <> "\";"
      , "elif [ ! -d \"$p\" ]; then echo \"" <> T.unpack notDirMarker <> "\";"
      , "else ls -1A -- \"$p\" 2>/dev/null | while IFS= read -r name; do"
      , "full=\"$p/$name\";"
      , "if [ -L \"$full\" ]; then echo \"S|$name\";"
      , "elif [ -d \"$full\" ]; then echo \"D|$name\";"
      , "elif [ -f \"$full\" ]; then"
      , "sz=$(stat -c %s -- \"$full\" 2>/dev/null || stat -f%z \"$full\" 2>/dev/null || echo 0);"
      , "mt=$(stat -c %Y -- \"$full\" 2>/dev/null || stat -f%m \"$full\" 2>/dev/null || echo 0);"
      , "echo \"F|$name|$sz|$mt\";"
      , "else echo \"O|$name\"; fi;"
      , "done;"
      , "fi"
      ]

parseBatchedListing :: Text -> [(Text, Text)]
parseBatchedListing raw =
  let (clean, _truncated) = stripTruncationMarker raw
  in go clean
  where
    go txt =
      let ls = T.lines txt
          (blocks, curPath, curLines) = foldl step ([], Nothing, []) ls
          finish mpath mlines acc =
            case mpath of
              Nothing -> acc
              Just p  -> acc ++ [(p, T.unlines (reverse mlines))]
      in finish curPath curLines blocks

    step (acc, mpath, mlines) line =
      case T.stripPrefix dirHeaderTag line of
        Just p ->
          let acc' = case mpath of
                Nothing -> acc
                Just cur -> acc ++ [(cur, T.unlines (reverse mlines))]
          in (acc', Just p, [])
        Nothing -> (acc, mpath, line : mlines)

remoteListDirectories
  :: SshConfig -> RemoteRunner -> Int -> [FilePath]
  -> IO (Either FileExplorerErr [FileListing])
remoteListDirectories _sshCfg _runner _ceiling [] = pure (Right [])
remoteListDirectories sshCfg runner _ceiling paths = do
  let collapsed = map collapsePath paths
      cmdText = remoteListDirsCmd collapsed
  case mkShellCommand cmdText of
    Left _ -> pure (Left (FeExec "invalid command (NUL in path?)"))
    Right cmd -> do
      res <- runRemoteShell Nothing runner sshCfg cmd
      case res of
        Left e -> pure (Left (mapRemoteExecError sshCfg e))
        Right out -> do
          let pairs = parseBatchedListing out
              toListing (p, body) =
                let entries = sortBy
                      (comparing (\e -> (not (feIsDir e), feName e)))
                      (parseRemoteListing body)
                in FileListing
                     { flPath = p
                     , flEntries = entries
                     , flTruncated = False
                     , flWarning = checkBlocked (T.unpack p)
                     }
          pure (Right (map toListing pairs))

parseRemoteListing :: Text -> [FileEntry]
parseRemoteListing output =
  mapMaybe parseEntry (T.lines output)
  where
    parseEntry :: Text -> Maybe FileEntry
    parseEntry line
      | T.null line = Nothing
      | otherwise = case T.splitOn "|" line of
          ["S", name] -> Just FileEntry
            { feName = name
            , feIsDir = False
            , feIsSymlink = True
            , feSize = Nothing
            , feMtime = Nothing
            }
          ["D", name] -> Just FileEntry
            { feName = name
            , feIsDir = True
            , feIsSymlink = False
            , feSize = Nothing
            , feMtime = Nothing
            }
          ["F", name, sz, mt] -> Just FileEntry
            { feName = name
            , feIsDir = False
            , feIsSymlink = False
            , feSize = parseInteger sz
            , feMtime = parseMtime mt
            }
          ["O", name] -> Just FileEntry
            { feName = name
            , feIsDir = False
            , feIsSymlink = False
            , feSize = Nothing
            , feMtime = Nothing
            }
          _ -> Nothing

stripTruncationMarker :: Text -> (Text, Bool)
stripTruncationMarker txt =
  case T.breakOn truncationMarker txt of
    (content, rest)
      | T.null rest -> (txt, False)
      | otherwise -> (T.stripEnd content, True)

parseInteger :: Text -> Maybe Integer
parseInteger txt =
  let t = T.dropWhile isSpace (T.strip txt)
  in if not (T.null t) && T.all isDigit t
       then readMaybe (T.unpack t)
       else Nothing

parseMtime :: Text -> Maybe UTCTime
parseMtime txt =
  case parseInteger txt of
    Just n | n > 0 -> Just (posixSecondsToUTCTime (fromIntegral n))
    _ -> Nothing

parseStatOutput :: Text -> Either FileExplorerErr (Integer, Maybe Integer)
parseStatOutput out =
  case T.words (T.strip out) of
    [sizeTxt, mtimeTxt] ->
      case (parseInteger sizeTxt, parseInteger mtimeTxt) of
        (Just sz, Just mt) ->
          Right (sz, if mt > 0 then Just mt else Nothing)
        _ -> Left (FeIo ("malformed stat output: " <> out))
    _ -> Left (FeIo ("malformed stat output: " <> out))
