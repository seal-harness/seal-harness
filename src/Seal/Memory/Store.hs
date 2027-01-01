{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE BlockArguments #-}
module Seal.Memory.Store
  ( MemoryStore (..)
  , fileMemoryStore
  , noneMemoryStore
  ) where

import Control.Monad (forM)
import Data.IORef
import Data.List (sortOn, isInfixOf)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe, catMaybes)
import Data.Either (rights)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time (UTCTime)
import Data.Time.Clock (getCurrentTime)
import Data.Time.Format (defaultTimeLocale, formatTime)
import System.Directory
  ( createDirectoryIfMissing
  , doesFileExist
  , doesDirectoryExist
  , listDirectory
  , renameFile
  )
import System.FilePath
  ( (</>)
  , (<.>)
  , takeDirectory
  , takeFileName
  )

import Seal.Memory.Path

data MemoryStore = MemoryStore
  { msWrite   :: MemoryPath -> Text -> IO (Either Text ())
  , msRead    :: MemoryPath -> IO (Either Text (Text, Bool))
  , msList    :: Text -> Bool -> IO [MemoryPath]
  , msArchive :: MemoryPath -> IO (Either Text MemoryPath)
  , msSearch :: Text -> Bool -> IO [(MemoryPath, Text)]
  }

mdExt :: FilePath
mdExt = ".md"

pathToFile :: MemoryPath -> FilePath
pathToFile mp =
  T.unpack (T.intercalate "/" (memoryPathSegments mp)) <.> mdExt

formatTimestamp :: UTCTime -> String
formatTimestamp = formatTime defaultTimeLocale "%Y%m%dT%H%M%SZ"

fileMemoryStore :: FilePath -> IO MemoryStore
fileMemoryStore root = do
  let activeDir   = root </> "active"
      archivedDir = root </> "archived"
  createDirectoryIfMissing True activeDir
  createDirectoryIfMissing True archivedDir
  pure MemoryStore
    { msWrite = \mp content -> do
        let relPath = pathToFile mp
            absPath = activeDir </> relPath
        exists <- doesFileExist absPath
        if exists
          then pure (Left ("memory already exists: " <> memoryPathText mp))
          else do
            let dir = takeDirectory absPath
            createDirectoryIfMissing True dir
            let tmp = absPath <.> "tmp"
            TIO.writeFile tmp content
            renameFile tmp absPath
            pure (Right ())
    , msRead = \mp -> do
        let relPath = pathToFile mp
            activePath = activeDir </> relPath
        activeExists <- doesFileExist activePath
        if activeExists
          then do
            content <- TIO.readFile activePath
            pure (Right (content, False))
          else do
            mArchived <- findArchived archivedDir mp
            case mArchived of
              Just archivedPath -> do
                content <- TIO.readFile archivedPath
                pure (Right (content, True))
              Nothing -> pure (Left ("memory not found: " <> memoryPathText mp))
    , msList = \prefix includeArchived -> do
        activeEntries <- listTree activeDir
        archivedEntries <-
          if includeArchived
            then listTree archivedDir
            else pure []
        let activePaths = mapMaybe (relPathToMemoryPath activeDir) activeEntries
            archivedPaths = mapMaybe (archivedRelPathToMemoryPath archivedDir) archivedEntries
            allPaths = activePaths <> archivedPaths
            filtered = filter (matchesPrefix prefix) allPaths
        pure (sortOn memoryPathText filtered)
    , msArchive = \mp -> do
        let relPath = pathToFile mp
            activePath = activeDir </> relPath
        exists <- doesFileExist activePath
        if not exists
          then pure (Left ("memory not found: " <> memoryPathText mp))
          else do
            now <- getCurrentTime
            let ts = formatTimestamp now
                filename = takeFileName relPath
                archivedFilename = ts <> "-" <> filename
                dirPart = takeDirectory relPath
                archivedRelPath =
                  if dirPart == "."
                    then archivedFilename
                    else dirPart </> archivedFilename
                archivedAbsPath = archivedDir </> archivedRelPath
            createDirectoryIfMissing True (takeDirectory archivedAbsPath)
            renameFile activePath archivedAbsPath
            let archivedMP = case mkMemoryPath (T.pack archivedRelPath) of
                  Right p  -> p
                  Left _   -> mp
            pure (Right archivedMP)
    , msSearch = \query includeArchived -> do
        activeEntries <- listTree activeDir
        archivedEntries <-
          if includeArchived
            then listTree archivedDir
            else pure []
        let activePaths = mapMaybe (relPathToMemoryPath activeDir) activeEntries
            archivedPaths = mapMaybe (archivedRelPathToMemoryPath archivedDir) archivedEntries
        activeResults <- mapM (readAndFilter activeDir query) activePaths
        archivedResults <-
          if includeArchived
            then mapM (readAndFilterArchived query) (zip (map (archivedDir </>) archivedEntries) archivedPaths)
            else pure []
        pure (catMaybes activeResults <> catMaybes archivedResults)
    }
  where
    listTree :: FilePath -> IO [FilePath]
    listTree dir = do
      entries <- listDirectory dir
      concat <$> forM entries \entry -> do
        let absEntry = dir </> entry
        isFile <- doesFileExist absEntry
        if isFile
          then pure [entry]
          else do
            subEntries <- listTree absEntry
            pure (map (entry </>) subEntries)

    relPathToMemoryPath :: FilePath -> FilePath -> Maybe MemoryPath
    relPathToMemoryPath _baseDir relPath = do
      let withoutExt = if mdExt `isInfixOf` relPath
                         then take (length relPath - length mdExt) relPath
                         else relPath
      either (const Nothing) Just (mkMemoryPath (T.pack withoutExt))

    archivedRelPathToMemoryPath :: FilePath -> FilePath -> Maybe MemoryPath
    archivedRelPathToMemoryPath _baseDir relPath = do
      let filename = takeFileName relPath
          dirPart = takeDirectory relPath
          strippedFilename = case dropWhile (/= '-') filename of
            ""       -> filename
            (_:rest)  -> rest
          withoutExt = if mdExt `isInfixOf` strippedFilename
                         then take (length strippedFilename - length mdExt) strippedFilename
                         else strippedFilename
          newPath = if dirPart == "."
                      then withoutExt
                      else dirPart </> withoutExt
      either (const Nothing) Just (mkMemoryPath (T.pack newPath))

    matchesPrefix :: Text -> MemoryPath -> Bool
    matchesPrefix prefix mp =
      T.null prefix || prefix `T.isPrefixOf` memoryPathText mp

    readAndFilter :: FilePath -> Text -> MemoryPath -> IO (Maybe (MemoryPath, Text))
    readAndFilter baseDir query mp = do
      let relPath = pathToFile mp
          absPath = baseDir </> relPath
      exists <- doesFileExist absPath
      if not exists
        then pure Nothing
        else do
          content <- TIO.readFile absPath
          if query `T.isInfixOf` T.toCaseFold content
            then pure (Just (mp, content))
            else pure Nothing

    readAndFilterArchived :: Text -> (FilePath, MemoryPath) -> IO (Maybe (MemoryPath, Text))
    readAndFilterArchived query (absPath, mp) = do
      exists <- doesFileExist absPath
      if not exists
        then pure Nothing
        else do
          content <- TIO.readFile absPath
          if query `T.isInfixOf` T.toCaseFold content
            then pure (Just (mp, content))
            else pure Nothing

findArchived :: FilePath -> MemoryPath -> IO (Maybe FilePath)
findArchived archivedDir mp = do
  let relPath = pathToFile mp
      dirPart = takeDirectory relPath
      filename = takeFileName relPath
      searchDir = if dirPart == "."
                    then archivedDir
                    else archivedDir </> dirPart
  dirExists <- doesDirectoryExist searchDir
  if not dirExists
    then pure Nothing
    else do
      entries <- listDirectory searchDir
      let candidates = [e | e <- entries, e /= takeFileName relPath, matchArchived filename e]
      case candidates of
        (match:_) -> pure (Just (searchDir </> match))
        []        -> pure Nothing
  where
    matchArchived original archived =
      let stripped = case dropWhile (/= '-') archived of
            ""       -> archived
            (_:rest)  -> rest
      in stripped == original

noneMemoryStore :: IO MemoryStore
noneMemoryStore = do
  activeRef   <- newIORef (Map.empty :: Map Text Text)
  archivedRef <- newIORef (Map.empty :: Map Text Text)
  pure MemoryStore
    { msWrite = \mp content -> do
        let key = memoryPathText mp
        active <- readIORef activeRef
        if Map.member key active
          then pure (Left ("memory already exists: " <> key))
          else do
            modifyIORef' activeRef (Map.insert key content)
            pure (Right ())
    , msRead = \mp -> do
        let key = memoryPathText mp
        active <- readIORef activeRef
        case Map.lookup key active of
          Just content -> pure (Right (content, False))
          Nothing -> do
            archived <- readIORef archivedRef
            case Map.lookup key archived of
              Just content -> pure (Right (content, True))
              Nothing      -> pure (Left ("memory not found: " <> key))
    , msList = \prefix includeArchived -> do
        active <- readIORef activeRef
        archived <- readIORef archivedRef
        let activePaths = map fst (Map.toAscList active)
            archivedPaths = map fst (Map.toAscList archived)
            allPaths = activePaths <> (if includeArchived then archivedPaths else [])
            filtered = filter (prefix `T.isPrefixOf`) allPaths
        pure (rights (map mkMemoryPath filtered))
    , msArchive = \mp -> do
        let key = memoryPathText mp
        active <- readIORef activeRef
        case Map.lookup key active of
          Nothing -> pure (Left ("memory not found: " <> key))
          Just content -> do
            modifyIORef' activeRef (Map.delete key)
            modifyIORef' archivedRef (Map.insert key content)
            pure (Right mp)
    , msSearch = \query includeArchived -> do
        active <- readIORef activeRef
        archived <- readIORef archivedRef
        let activeResults = [ (mp, c)
                            | (k, c) <- Map.toAscList active
                            , query `T.isInfixOf` T.toCaseFold c
                            , Right mp <- [mkMemoryPath k] ]
            archivedResults = [ (mp, c)
                              | includeArchived
                              , (k, c) <- Map.toAscList archived
                              , query `T.isInfixOf` T.toCaseFold c
                              , Right mp <- [mkMemoryPath k] ]
        pure (activeResults <> archivedResults)
    }
