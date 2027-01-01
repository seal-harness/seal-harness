{-# LANGUAGE OverloadedStrings #-}
module Seal.Tools.Exec.WorkdirFs
  ( WorkdirFs (..)
  , WorkdirFsErr (..)
  , SnapshotEntry (..)
  , WorkspaceSnapshot (..)
  , mkLocalWorkdirFs
  , mkRemoteWorkdirFs
  , mkInMemWorkdirFs
  , mkWorkdirFsStub
  , StubEntry (..)
  , snapshotMaxDepth
  , maxSnapshotEntries
  , snapIsDirectoryAt
  , snapIsFileAt
  , snapTopDirs
  , snapChildDirsAt
  , snapChildFilesAt
  ) where

import Control.Exception (IOException, try)
import Data.Char (isDigit, isSpace)
import Data.Char qualified as Char
import Data.Either (fromRight)
import Data.List (sort, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time (UTCTime (..))
import Data.Time.Calendar (fromGregorian)
import Data.Time.Clock (secondsToDiffTime)
import Data.Time.Clock.POSIX (posixSecondsToUTCTime)
import System.Directory
  ( doesDirectoryExist, doesFileExist, getFileSize, getModificationTime
  , listDirectory, pathIsSymbolicLink
  )
import System.FilePath ((</>))

import Seal.Security.Path
  ( PathError (..), WorkspaceRoot (..), getSafePath, mkSafePath
  , mkSafePathRemote
  )
import Seal.Tools.Args (mkShellCommand)
import Seal.Tools.Exec.Types (RemotePath, SshConfig, getRemotePath, mkRemotePath)
import Seal.Tools.Exec.UIO (runUIOWithEnv, uioShellExec)
import Seal.Tools.Exec.UIO.Internal (UIOEnv)
import Seal.Tools.Exec.UntrustedIO (UntrustedErr (..), shellQuote)

data WorkdirFs = WorkdirFs
  { wfsReadFile            :: RemotePath -> IO (Either WorkdirFsErr Text)
  , wfsDoesFileExist       :: RemotePath -> IO Bool
  , wfsDoesDirectoryExist  :: RemotePath -> IO Bool
  , wfsListDirectory       :: RemotePath -> IO (Either WorkdirFsErr [Text])
  , wfsFileSize            :: RemotePath -> IO (Either WorkdirFsErr Integer)
  , wfsModificationTime    :: RemotePath -> IO (Either WorkdirFsErr UTCTime)
  , wfsSnapshot            :: IO (Either WorkdirFsErr WorkspaceSnapshot)
  }

data SnapshotEntry = SnapshotEntry
  { snapRelPath :: !Text
  , snapIsDir   :: !Bool
  } deriving stock (Eq, Ord, Show)

newtype WorkspaceSnapshot = WorkspaceSnapshot
  { snapEntries :: [SnapshotEntry]
  } deriving stock (Eq, Show)

snapshotMaxDepth :: Int
snapshotMaxDepth = 4

-- | The maximum number of entries a snapshot may carry before it is
-- rejected with 'WfsOversize' (a runaway tree must not be silently
-- truncated into wrong discovery results).
maxSnapshotEntries :: Int
maxSnapshotEntries = 8192

snapshotFilesMarker :: Text
snapshotFilesMarker = "__SEAL_FILES__"

data WorkdirFsErr
  = WfsPath !PathError
  | WfsNotFound
  | WfsOversize
  | WfsIo !Text
  | WfsExec !Text
  | WfsStub
  deriving stock (Eq, Show)

data StubEntry
  = FileContent Text
  | SymlinkTarget RemotePath
  | Directory [Text]
  | Missing
  deriving stock (Eq, Show)

defaultSectionCharLimit :: Int
defaultSectionCharLimit = 65536

truncateSection :: Int -> Text -> Text
truncateSection limit txt
  | T.length txt <= limit = txt
  | otherwise =
      T.take limit txt
        <> "\n[...truncated at " <> T.pack (show limit) <> " chars...]"

mkLocalWorkdirFs :: WorkspaceRoot -> Int -> WorkdirFs
mkLocalWorkdirFs wsRoot ceilingBytes = WorkdirFs
  { wfsReadFile = \rp -> do
      let rel = T.unpack (getRemotePath rp)
      eSafe <- mkSafePath wsRoot rel
      case eSafe of
        Left (PathDoesNotExist _) -> pure (Left WfsNotFound)
        Left pe -> pure (Left (WfsPath pe))
        Right sp -> readLocalBounded (getSafePath sp) ceilingBytes
  , wfsDoesFileExist = \rp -> do
      let rel = T.unpack (getRemotePath rp)
      eSafe <- mkSafePath wsRoot rel
      case eSafe of
        Left _  -> pure False
        Right sp -> doesFileExist (getSafePath sp)
  , wfsDoesDirectoryExist = \rp -> do
      let rel = T.unpack (getRemotePath rp)
      eSafe <- mkSafePath wsRoot rel
      case eSafe of
        Left _  -> pure False
        Right sp -> doesDirectoryExist (getSafePath sp)
  , wfsListDirectory = \rp -> do
      let rel = T.unpack (getRemotePath rp)
      eSafe <- mkSafePath wsRoot rel
      case eSafe of
        Left (PathDoesNotExist _) -> pure (Right [])
        Left pe -> pure (Left (WfsPath pe))
        Right sp -> do
          exists <- doesDirectoryExist (getSafePath sp)
          if not exists
            then pure (Right [])
            else do
              eNames <- try (listDirectory (getSafePath sp))
                        :: IO (Either IOException [FilePath])
              pure $ case eNames of
                Left ioErr -> Left (WfsIo (T.pack (show ioErr)))
                Right names -> Right (map T.pack names)
  , wfsFileSize = \rp -> do
      let rel = T.unpack (getRemotePath rp)
      eSafe <- mkSafePath wsRoot rel
      case eSafe of
        Left (PathDoesNotExist _) -> pure (Left WfsNotFound)
        Left pe -> pure (Left (WfsPath pe))
        Right sp -> do
          eSize <- try (getFileSize (getSafePath sp))
                    :: IO (Either IOException Integer)
          pure $ case eSize of
            Left _ -> Left WfsNotFound
            Right size -> Right size
  , wfsModificationTime = \rp -> do
      let rel = T.unpack (getRemotePath rp)
      eSafe <- mkSafePath wsRoot rel
      case eSafe of
        Left (PathDoesNotExist _) -> pure (Left WfsNotFound)
        Left pe -> pure (Left (WfsPath pe))
        Right sp -> do
          eMtime <- try (getModificationTime (getSafePath sp))
                     :: IO (Either IOException UTCTime)
          pure $ case eMtime of
            Left _ -> Left WfsNotFound
            Right mtime -> Right mtime
  , wfsSnapshot = localSnapshot wsRoot
  }

localSnapshot :: WorkspaceRoot -> IO (Either WorkdirFsErr WorkspaceSnapshot)
localSnapshot wsRoot = do
  entries <- walkDir root "" snapshotMaxDepth
  pure $!
    if length entries > maxSnapshotEntries
      then Left WfsOversize
      else Right (WorkspaceSnapshot (sortOn snapRelPath entries))
  where
    root = case wsRoot of WorkspaceRoot p -> p
    walkDir :: FilePath -> Text -> Int -> IO [SnapshotEntry]
    walkDir dir relPrefix remaining
      | remaining <= 0 = pure []
      | otherwise = do
          eNames <- try (listDirectory dir) :: IO (Either IOException [FilePath])
          case eNames of
            Left _     -> pure []
            Right names -> concat <$> mapM step (sort names)
      where
        step name = do
          let childRel = if T.null relPrefix
                           then T.pack name
                           else relPrefix <> "/" <> T.pack name
              fsPath = dir </> name
          eLink <- try (pathIsSymbolicLink fsPath)
                     :: IO (Either IOException Bool)
          if fromRight True eLink
            then pure []
            else do
              isDir <- doesDirectoryExist fsPath
              if isDir
                then do
                  sub <- walkDir fsPath childRel (remaining - 1)
                  pure (SnapshotEntry childRel True : sub)
                else do
                  isFile <- doesFileExist fsPath
                  pure [SnapshotEntry childRel False | isFile]

readLocalBounded :: FilePath -> Int -> IO (Either WorkdirFsErr Text)
readLocalBounded path ceilingBytes = do
  eSize <- try (getFileSize path) :: IO (Either IOException Integer)
  case eSize of
    Left _ -> pure (Left WfsNotFound)
    Right size
      | size > fromIntegral ceilingBytes -> pure (Left WfsOversize)
      | otherwise -> do
          eTxt <- try (TIO.readFile path) :: IO (Either IOException Text)
          pure $ case eTxt of
            Left ioErr -> Left (WfsIo (T.pack (show ioErr)))
            Right txt ->
              let trimmed = T.dropWhileEnd Char.isSpace txt
              in if T.null (T.strip trimmed)
                   then Left WfsNotFound
                   else Right (truncateSection defaultSectionCharLimit trimmed)

mkRemoteWorkdirFs :: UIOEnv -> SshConfig -> WorkspaceRoot -> Int -> WorkdirFs
mkRemoteWorkdirFs uioEnv sshCfg wsRoot ceilingBytes = WorkdirFs
  { wfsReadFile = \rp -> do
      let rel = T.unpack (getRemotePath rp)
      case mkSafePathRemote wsRoot rel of
        Left pe -> pure (Left (WfsPath pe))
        Right sp -> remoteReadFile uioEnv sshCfg wsRoot ceilingBytes (getSafePath sp)
  , wfsDoesFileExist = \rp -> do
      let rel = T.unpack (getRemotePath rp)
      case mkSafePathRemote wsRoot rel of
        Left _  -> pure False
        Right sp -> remoteTestFlag uioEnv sshCfg "-f" (getSafePath sp)
  , wfsDoesDirectoryExist = \rp -> do
      let rel = T.unpack (getRemotePath rp)
      case mkSafePathRemote wsRoot rel of
        Left _  -> pure False
        Right sp -> remoteTestFlag uioEnv sshCfg "-d" (getSafePath sp)
  , wfsListDirectory = \rp -> do
      let rel = T.unpack (getRemotePath rp)
      case mkSafePathRemote wsRoot rel of
        Left pe -> pure (Left (WfsPath pe))
        Right sp -> remoteListDirectory uioEnv sshCfg wsRoot (getSafePath sp)
  , wfsFileSize = \rp -> do
      let rel = T.unpack (getRemotePath rp)
      case mkSafePathRemote wsRoot rel of
        Left pe -> pure (Left (WfsPath pe))
        Right sp ->
          remoteStatRechecked uioEnv sshCfg wsRoot "%s" "%z" (getSafePath sp) >>= \case
            Left e -> pure (Left e)
            Right txt -> case parseInteger txt of
              Nothing -> pure (Left (WfsIo "stat size: non-numeric stdout"))
              Just n  -> pure (Right n)
  , wfsModificationTime = \rp -> do
      let rel = T.unpack (getRemotePath rp)
      case mkSafePathRemote wsRoot rel of
        Left pe -> pure (Left (WfsPath pe))
        Right sp ->
          remoteStatRechecked uioEnv sshCfg wsRoot "%Y" "%m" (getSafePath sp) >>= \case
            Left e -> pure (Left e)
            Right txt -> case parseInteger txt of
              Nothing -> pure (Left (WfsIo "stat mtime: non-numeric stdout"))
              Just n  -> pure (Right (posixSecondsToUTCTime (fromIntegral n)))
  , wfsSnapshot = remoteSnapshot uioEnv ceilingBytes
  }

remoteSnapshot :: UIOEnv -> Int -> IO (Either WorkdirFsErr WorkspaceSnapshot)
remoteSnapshot uioEnv ceilingBytes = do
  let cmd = T.pack $
        "{ find . -maxdepth " <> show snapshotMaxDepth <> " -type d -print;"
          <> " printf '\\n" <> T.unpack snapshotFilesMarker <> "\\n';"
          <> " find . -maxdepth " <> show snapshotMaxDepth <> " -type f -print; }"
          <> " 2>/dev/null | head -c " <> show ceilingBytes
  res <- remoteExecText uioEnv cmd
  pure $ case res of
    Left e  -> Left e
    Right out -> fmap WorkspaceSnapshot (parseSnapshotOutput ceilingBytes out)

parseSnapshotOutput :: Int -> Text -> Either WorkdirFsErr [SnapshotEntry]
parseSnapshotOutput ceilingBytes out
  | T.length out >= ceilingBytes = Left WfsOversize
  | otherwise = case break (== snapshotFilesMarker) (T.lines out) of
      (dirLines, _marker : fileLines) -> do
        let entries =
              mapMaybe pathEntry dirLines
                <>
              [ SnapshotEntry p False | Just p <- map pathLine fileLines ]
        if length entries > maxSnapshotEntries
          then Left WfsOversize
          else Right (sortOn snapRelPath entries)
      _ -> Left (WfsIo "snapshot output missing files marker")
  where
    pathLine :: Text -> Maybe Text
    pathLine ln =
      case T.stripPrefix "./" ln of
        Just rest | not (T.null rest) -> Just rest
        _ -> Nothing
    pathEntry :: Text -> Maybe SnapshotEntry
    pathEntry ln = SnapshotEntry <$> pathLine ln <*> pure True

remoteExecText :: UIOEnv -> Text -> IO (Either WorkdirFsErr Text)
remoteExecText uioEnv cmdText =
  case mkShellCommand cmdText of
    Left e -> pure (Left (WfsIo e))
    Right cmd ->
      runUIOWithEnv uioEnv (uioShellExec cmd Nothing) >>= \case
        Left (UePath pe) -> pure (Left (WfsPath pe))
        Left (UeExec _)  -> pure (Left (WfsExec "remote shell exec failed"))
        Left (UeIo msg)  -> pure (Left (WfsIo msg))
        Left (UeBounded n) -> pure (Left (WfsIo ("bounded: " <> T.pack (show n))))
        Right out -> pure (Right out)

remoteRealpathRecheck
  :: UIOEnv -> SshConfig -> WorkspaceRoot -> FilePath
  -> IO (Either WorkdirFsErr (Maybe FilePath))
remoteRealpathRecheck uioEnv _sshCfg wsRoot absPath = do
  let cmd = T.pack ("readlink -f -- " <> shellQuote absPath)
  remoteExecText uioEnv cmd >>= \case
    Left e -> pure (Left e)
    Right out
      | T.null (T.strip out) -> pure (Right Nothing)
      | otherwise ->
          let resolved = T.unpack (T.strip out)
          in case mkSafePathRemote wsRoot resolved of
               Left pe -> pure (Left (WfsPath pe))
               Right _ -> pure (Right (Just resolved))

remoteReadFile
  :: UIOEnv -> SshConfig -> WorkspaceRoot -> Int -> FilePath
  -> IO (Either WorkdirFsErr Text)
remoteReadFile uioEnv sshCfg wsRoot ceilingBytes absPath =
  remoteRealpathRecheck uioEnv sshCfg wsRoot absPath >>= \case
    Left e -> pure (Left e)
    Right Nothing -> pure (Left WfsNotFound)
    Right (Just resolved) -> do
      readRes <- remoteExecText uioEnv
        (T.pack ( "head -c " <> show ceilingBytes <> " -- "
               <> shellQuote resolved))
      case readRes of
        Left e -> pure (Left e)
        Right raw ->
          let trimmed = T.dropWhileEnd Char.isSpace raw
          in if T.null (T.strip trimmed)
               then pure (Left WfsNotFound)
               else pure (Right (truncateSection defaultSectionCharLimit trimmed))

remoteTestFlag :: UIOEnv -> SshConfig -> String -> FilePath -> IO Bool
remoteTestFlag uioEnv _sshCfg flag absPath = do
  let cmd = T.pack ("test " <> flag <> " " <> shellQuote absPath
                    <> " && echo y")
  remoteExecText uioEnv cmd >>= \case
    Right out -> pure (T.strip out == "y")
    Left _ -> pure False

remoteListDirectory
  :: UIOEnv -> SshConfig -> WorkspaceRoot -> FilePath
  -> IO (Either WorkdirFsErr [Text])
remoteListDirectory uioEnv sshCfg wsRoot absPath =
  remoteRealpathRecheck uioEnv sshCfg wsRoot absPath >>= \case
    Left e -> pure (Left e)
    Right Nothing -> pure (Right [])
    Right (Just resolved) -> do
      lsRes <- remoteExecText uioEnv
                 (T.pack ("ls -1 -- " <> shellQuote resolved))
      case lsRes of
        Left e -> pure (Left e)
        Right out -> pure (Right (filter (not . T.null) (T.lines out)))

remoteStatRechecked
  :: UIOEnv -> SshConfig -> WorkspaceRoot -> String -> String -> FilePath
  -> IO (Either WorkdirFsErr Text)
remoteStatRechecked uioEnv sshCfg wsRoot gnuFmt bsdFmt absPath =
  remoteRealpathRecheck uioEnv sshCfg wsRoot absPath >>= \case
    Left e -> pure (Left e)
    Right Nothing -> pure (Left WfsNotFound)
    Right (Just resolved) -> do
      gnuRes <- remoteExecText uioEnv
                  (T.pack ("stat -c " <> gnuFmt <> " -- " <> shellQuote resolved))
      case gnuRes of
        Right out
          | not (T.null (T.strip out))
          , T.all isDigit (T.strip (T.dropWhile isSpace out)) -> pure (Right out)
        _ -> do
          bsdRes <- remoteExecText uioEnv
                      (T.pack ("stat -f" <> bsdFmt <> " " <> shellQuote resolved))
          case bsdRes of
            Left e -> pure (Left e)
            Right out -> pure (Right out)

parseInteger :: Text -> Maybe Integer
parseInteger txt =
  let t = T.dropWhile isSpace (T.strip txt)
  in if not (T.null t) && T.all isDigit t
       then Just (read (T.unpack t))
       else Nothing

maxSymlinkDepth :: Int
maxSymlinkDepth = 16

mkInMemWorkdirFs :: Map RemotePath StubEntry -> WorkdirFs
mkInMemWorkdirFs seed = WorkdirFs
  { wfsReadFile = pure . stubReadFile seed
  , wfsDoesFileExist = pure . stubDoesFileExist seed
  , wfsDoesDirectoryExist = pure . stubDoesDirectoryExist seed
  , wfsListDirectory = pure . stubListDirectory seed
  , wfsFileSize = pure . stubFileSize seed
  , wfsModificationTime = \_ -> pure (Right epochZero)
  , wfsSnapshot = pure (stubSnapshot seed)
  }

stubSnapshot :: Map RemotePath StubEntry -> Either WorkdirFsErr WorkspaceSnapshot
stubSnapshot seed =
  let rootNames = case Map.lookup (stubKey ".") seed of
        Just (Directory ns) -> sort ns
        _ -> let comps = sort [ firstComp (getRemotePath k)
                              | k <- Map.keys seed, getRemotePath k /= "." ]
             in Set.toAscList (Set.fromList comps)
      walk prefix names remaining
        | remaining <= 0 = []
        | otherwise = concatMap (step prefix remaining) names
      step prefix remaining name =
        let childRel = joinRel prefix name
        in case Map.lookup (stubKey childRel) seed of
             Just (Directory ns) ->
               SnapshotEntry childRel True : walk childRel (sort ns) (remaining - 1)
             Just Missing -> []
             Just (SymlinkTarget _) -> []
             Just (FileContent _) -> [SnapshotEntry childRel False]
             Nothing -> [SnapshotEntry childRel False]
      entries = walk "" rootNames snapshotMaxDepth
  in if length entries > maxSnapshotEntries
       then Left WfsOversize
       else Right (WorkspaceSnapshot (sortOn snapRelPath entries))
  where
    stubKey t = case mkRemotePath t of
      Right k  -> k
      Left err -> error ("stubSnapshot: invalid seeded path: " <> T.unpack err
                         <> ": " <> T.unpack t)
    firstComp = T.takeWhile (/= '/')
    joinRel prefix name
      | T.null prefix = name
      | otherwise     = prefix <> "/" <> name

resolveSymlinkChain
  :: Map RemotePath StubEntry
  -> RemotePath
  -> Either WorkdirFsErr StubEntry
resolveSymlinkChain seed = go 0
  where
    go depth rp
      | depth > maxSymlinkDepth = Left (WfsIo "symlink chain too deep")
      | otherwise = case Map.lookup rp seed of
          Nothing -> Left WfsNotFound
          Just Missing -> Left WfsNotFound
          Just (SymlinkTarget target) ->
            case checkContainment target of
              Left pe -> Left (WfsPath pe)
              Right _ -> go (depth + 1) target
          Just entry -> Right entry

checkContainment :: RemotePath -> Either PathError ()
checkContainment rp =
  case mkSafePathRemote stubWorkspaceRoot (T.unpack (getRemotePath rp)) of
    Left pe -> Left pe
    Right _ -> Right ()

stubWorkspaceRoot :: WorkspaceRoot
stubWorkspaceRoot = WorkspaceRoot "/workspace"

stubReadFile :: Map RemotePath StubEntry -> RemotePath -> Either WorkdirFsErr Text
stubReadFile seed rp = case checkContainment rp of
  Left pe -> Left (WfsPath pe)
  Right _ -> case resolveSymlinkChain seed rp of
      Left e -> Left e
      Right (FileContent txt) ->
        let trimmed = T.dropWhileEnd Char.isSpace txt
        in if T.null (T.strip trimmed)
             then Left WfsNotFound
             else Right (truncateSection defaultSectionCharLimit trimmed)
      Right (Directory _) -> Left (WfsIo "is a directory")
      Right Missing -> Left WfsNotFound
      Right (SymlinkTarget _) -> Left (WfsIo "unresolved symlink")

stubDoesFileExist :: Map RemotePath StubEntry -> RemotePath -> Bool
stubDoesFileExist seed rp = case checkContainment rp of
  Left _ -> False
  Right _ -> case resolveSymlinkChain seed rp of
      Right (FileContent _) -> True
      _ -> False

stubDoesDirectoryExist :: Map RemotePath StubEntry -> RemotePath -> Bool
stubDoesDirectoryExist seed rp = case checkContainment rp of
  Left _ -> False
  Right _ -> case Map.lookup rp seed of
      Just (Directory _) -> True
      _ -> False

stubListDirectory :: Map RemotePath StubEntry -> RemotePath -> Either WorkdirFsErr [Text]
stubListDirectory seed rp = case checkContainment rp of
  Left pe -> Left (WfsPath pe)
  Right _ -> case Map.lookup rp seed of
      Nothing -> Right []
      Just Missing -> Right []
      Just (Directory names) -> Right names
      Just (FileContent _) -> Left (WfsIo "not a directory")
      Just (SymlinkTarget _) -> Left (WfsIo "not a directory")

stubFileSize :: Map RemotePath StubEntry -> RemotePath -> Either WorkdirFsErr Integer
stubFileSize seed rp = case checkContainment rp of
  Left pe -> Left (WfsPath pe)
  Right _ -> case resolveSymlinkChain seed rp of
      Left e -> Left e
      Right (FileContent txt) -> Right (fromIntegral (T.length txt))
      Right (Directory _) -> Left (WfsIo "is a directory")
      Right Missing -> Left WfsNotFound
      Right (SymlinkTarget _) -> Left (WfsIo "unresolved symlink")

mkWorkdirFsStub :: WorkdirFs
mkWorkdirFsStub = WorkdirFs
  { wfsReadFile = \_ -> pure (Left WfsStub)
  , wfsDoesFileExist = \_ -> pure False
  , wfsDoesDirectoryExist = \_ -> pure False
  , wfsListDirectory = \_ -> pure (Right [])
  , wfsFileSize = \_ -> pure (Left WfsStub)
  , wfsModificationTime = \_ -> pure (Left WfsStub)
  , wfsSnapshot = pure (Left WfsStub)
  }

snapJoin :: Text -> Text -> Text
snapJoin base name
  | T.null base = name
  | otherwise   = base <> "/" <> name

snapIsDirectoryAt :: WorkspaceSnapshot -> Text -> Bool
snapIsDirectoryAt snap path =
  any (\e -> snapRelPath e == path && snapIsDir e) (snapEntries snap)

snapIsFileAt :: WorkspaceSnapshot -> Text -> Bool
snapIsFileAt snap path =
  any (\e -> snapRelPath e == path && not (snapIsDir e)) (snapEntries snap)

snapChildNamesAt :: WorkspaceSnapshot -> Text -> [Text]
snapChildNamesAt snap base =
  sort
    [ name
    | e <- snapEntries snap
    , let rel = snapRelPath e
    , T.isPrefixOf prefix rel
    , T.length rel > T.length prefix
    , let name = T.drop (T.length prefix) rel
    , not (T.isInfixOf "/" name)
    , not ("." `T.isPrefixOf` name)
    ]
  where
    prefix = if T.null base then "" else base <> "/"

snapChildDirsAt :: WorkspaceSnapshot -> Text -> [Text]
snapChildDirsAt snap base =
  [ snapJoin base n | n <- snapChildNamesAt snap base, snapIsDirectoryAt snap (snapJoin base n) ]

snapChildFilesAt :: WorkspaceSnapshot -> Text -> [Text]
snapChildFilesAt snap base =
  [ snapJoin base n | n <- snapChildNamesAt snap base, snapIsFileAt snap (snapJoin base n) ]

snapTopDirs :: WorkspaceSnapshot -> [Text]
snapTopDirs snap = snapChildDirsAt snap ""

epochZero :: UTCTime
epochZero = UTCTime (fromGregorian 1970 1 1) (secondsToDiffTime 0)