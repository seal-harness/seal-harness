module Seal.Security.Path
  ( SafePath
  , getSafePath
  , WorkspaceRoot (..)
  , PathError (..)
  , mkSafePath
  , mkSafePathForWrite
  , mkSafePathRemote
  , mkSafePathAllowAbs
  , mkSafePathForWriteAllowAbs
  , mkSafePathRemoteAllowAbs
  , KeysRoot (..)
  , ensureKeysRoot
  , lexicalCollapse
  , blockedNames
  , blockedSegment
  , SafeKeyPath
  , getSafeKeyPath
  , mkSafeKeyPath
  ) where

import Control.Exception (IOException, try)
import Data.List (isPrefixOf)
import Data.Text (Text)
import qualified Data.Text as T
import System.Directory (canonicalizePath, createDirectoryIfMissing, doesPathExist)
import System.FilePath (isAbsolute, joinPath, splitDirectories, (</>))
import System.Posix.Files
  ( fileMode
  , fileOwner
  , getFileStatus
  , intersectFileModes
  , setFileMode
  )
import System.Posix.User (getEffectiveUserID)

newtype SafePath = SafePath FilePath
  deriving stock (Show)

getSafePath :: SafePath -> FilePath
getSafePath (SafePath p) = p

newtype WorkspaceRoot = WorkspaceRoot FilePath
  deriving stock (Eq, Show)

data PathError
  = PathEscapesWorkspace FilePath
  | PathIsBlocked Text
  | PathDoesNotExist FilePath
  | PathInsecureMode FilePath
  deriving stock (Eq, Show)

blockedNames :: [FilePath]
blockedNames = [".env", ".ssh", ".gnupg", ".netrc", ".seal"]

blockedSegment :: FilePath -> Maybe PathError
blockedSegment resolved
  | any (`elem` blockedNames) (splitDirectories resolved) =
      Just (PathIsBlocked (T.pack ("path resolves to a blocked location: " <> resolved)))
  | otherwise = Nothing

lexicalCollapse :: [FilePath] -> [FilePath]
lexicalCollapse = reverse . foldl' step []
  where
    step acc "." = acc
    step (x : xs) ".." | x /= ".." = xs
    step acc seg = seg : acc

mkSafePath :: WorkspaceRoot -> FilePath -> IO (Either PathError SafePath)
mkSafePath (WorkspaceRoot root) requested = do
  canonRoot <- canonicalizePath root
  if any (`elem` blockedNames) (splitDirectories requested)
    then pure $ Left $ PathIsBlocked $ T.pack $ "path touches a blocked location: " <> requested
    else do
      let joined = if isAbsolute requested then requested else canonRoot </> requested
          rootDirs = splitDirectories canonRoot
          lexicalDirs = lexicalCollapse (splitDirectories joined)
      if not (rootDirs `isPrefixOf` lexicalDirs)
        then pure $ Left $ PathEscapesWorkspace (joinPath lexicalDirs)
        else resolveAndCheck rootDirs joined (joinPath lexicalDirs)

  where
    resolveAndCheck rootDirs joined lexical = do
      canonResult <- try (canonicalizePath joined) :: IO (Either IOException FilePath)
      case canonResult of
        Left _ -> pure $ Left $ PathDoesNotExist lexical
        Right canon ->
          if not (rootDirs `isPrefixOf` splitDirectories canon)
            then pure $ Left $ PathEscapesWorkspace canon
            else do
              exists <- doesPathExist canon
              if not exists
                then pure $ Left $ PathDoesNotExist canon
                else pure $ Right $ SafePath canon

mkSafePathForWrite :: WorkspaceRoot -> FilePath -> IO (Either PathError SafePath)
mkSafePathForWrite (WorkspaceRoot root) requested = do
  canonRoot <- canonicalizePath root
  if any (`elem` blockedNames) (splitDirectories requested)
    then pure $ Left $ PathIsBlocked $ T.pack $ "path touches a blocked location: " <> requested
    else do
      let joined = if isAbsolute requested then requested else canonRoot </> requested
          rootDirs = splitDirectories canonRoot
          lexicalDirs = lexicalCollapse (splitDirectories joined)
      if not (rootDirs `isPrefixOf` lexicalDirs)
        then pure $ Left $ PathEscapesWorkspace (joinPath lexicalDirs)
        else do
          let lexicalPath = joinPath lexicalDirs
          case splitDirectories lexicalPath of
            [] -> pure $ Left $ PathEscapesWorkspace lexicalPath
            [_] ->
              resolveParentAndCheck rootDirs lexicalPath canonRoot
            segments ->
              let parentLex = joinPath (init segments)
              in resolveParentAndCheck rootDirs lexicalPath
                   =<< canonicalizePath parentLex
  where
    resolveParentAndCheck rootDirs lexicalPath canonParent = do
      if not (rootDirs `isPrefixOf` splitDirectories canonParent)
        then pure $ Left $ PathEscapesWorkspace canonParent
        else do
          parentExists <- doesPathExist canonParent
          if not parentExists
            then pure $ Left $ PathDoesNotExist canonParent
            else pure $ Right $ SafePath lexicalPath

mkSafePathRemote :: WorkspaceRoot -> FilePath -> Either PathError SafePath
mkSafePathRemote (WorkspaceRoot root) requested =
  if any (`elem` blockedNames) (splitDirectories requested)
    then Left $ PathIsBlocked $ T.pack $ "path touches a blocked location: " <> requested
    else
      let joined      = if isAbsolute requested then requested else root </> requested
          rootDirs    = splitDirectories root
          lexicalDirs = lexicalCollapse (splitDirectories joined)
      in if not (rootDirs `isPrefixOf` lexicalDirs)
           then Left $ PathEscapesWorkspace (joinPath lexicalDirs)
           else Right $ SafePath (joinPath lexicalDirs)

mkSafePathAllowAbs :: WorkspaceRoot -> FilePath -> IO (Either PathError SafePath)
mkSafePathAllowAbs (WorkspaceRoot root) requested = do
  canonRoot <- canonicalizePath root
  if any (`elem` blockedNames) (splitDirectories requested)
    then pure $ Left $ PathIsBlocked $ T.pack $ "path touches a blocked location: " <> requested
    else if isAbsolute requested
      then resolveAbs
      else do
        let joined = canonRoot </> requested
            rootDirs = splitDirectories canonRoot
            lexicalDirs = lexicalCollapse (splitDirectories joined)
        if not (rootDirs `isPrefixOf` lexicalDirs)
          then pure $ Left $ PathEscapesWorkspace (joinPath lexicalDirs)
          else resolveAndCheck rootDirs joined (joinPath lexicalDirs)
  where
    resolveAbs = do
      canonResult <- try (canonicalizePath requested) :: IO (Either IOException FilePath)
      case canonResult of
        Left _ -> pure $ Left $ PathDoesNotExist requested
        Right canon -> case blockedSegment canon of
          Just err -> pure (Left err)
          Nothing -> do
            exists <- doesPathExist canon
            if not exists
              then pure $ Left $ PathDoesNotExist canon
              else pure $ Right $ SafePath canon
    resolveAndCheck rootDirs joined lexical = do
      canonResult <- try (canonicalizePath joined) :: IO (Either IOException FilePath)
      case canonResult of
        Left _ -> pure $ Left $ PathDoesNotExist lexical
        Right canon ->
          if not (rootDirs `isPrefixOf` splitDirectories canon)
            then pure $ Left $ PathEscapesWorkspace canon
            else do
              exists <- doesPathExist canon
              if not exists
                then pure $ Left $ PathDoesNotExist canon
                else pure $ Right $ SafePath canon

mkSafePathForWriteAllowAbs :: WorkspaceRoot -> FilePath -> IO (Either PathError SafePath)
mkSafePathForWriteAllowAbs (WorkspaceRoot root) requested = do
  canonRoot <- canonicalizePath root
  if any (`elem` blockedNames) (splitDirectories requested)
    then pure $ Left $ PathIsBlocked $ T.pack $ "path touches a blocked location: " <> requested
    else if isAbsolute requested
      then resolveAbsForWrite
      else do
        let joined = canonRoot </> requested
            rootDirs = splitDirectories canonRoot
            lexicalDirs = lexicalCollapse (splitDirectories joined)
        if not (rootDirs `isPrefixOf` lexicalDirs)
          then pure $ Left $ PathEscapesWorkspace (joinPath lexicalDirs)
          else do
            let lexicalPath = joinPath lexicalDirs
            case splitDirectories lexicalPath of
              [] -> pure $ Left $ PathEscapesWorkspace lexicalPath
              [_] -> resolveParentAndCheck rootDirs lexicalPath canonRoot
              segments ->
                let parentLex = joinPath (init segments)
                in resolveParentAndCheck rootDirs lexicalPath
                     =<< canonicalizePath parentLex
  where
    resolveAbsForWrite = do
      let lexicalDirs = lexicalCollapse (splitDirectories requested)
          lexicalPath = joinPath lexicalDirs
      case splitDirectories lexicalPath of
        [] -> pure $ Left $ PathEscapesWorkspace lexicalPath
        [_] -> pure $ Right $ SafePath lexicalPath
        segments -> do
          let parentLex = joinPath (init segments)
          canonParentResult <- try (canonicalizePath parentLex) :: IO (Either IOException FilePath)
          case canonParentResult of
            Left _ -> pure $ Left $ PathDoesNotExist lexicalPath
            Right canonParent -> do
              parentExists <- doesPathExist canonParent
              if not parentExists
                then pure $ Left $ PathDoesNotExist canonParent
                else case blockedSegment canonParent of
                  Just err -> pure (Left err)
                  Nothing -> do
                    -- Canonicalising the parent does not resolve a symlink that
                    -- is the final component, so resolve the whole path before
                    -- handing it back: a link into a blocked directory must not
                    -- be writable through.
                    canonFullResult <- try (canonicalizePath lexicalPath)
                                         :: IO (Either IOException FilePath)
                    case canonFullResult of
                      Right canonFull -> case blockedSegment canonFull of
                        Just err -> pure (Left err)
                        Nothing  -> pure (Right (SafePath canonFull))
                      Left _ -> pure $ Right $ SafePath lexicalPath
    resolveParentAndCheck rootDirs lexicalPath canonParent = do
      if not (rootDirs `isPrefixOf` splitDirectories canonParent)
        then pure $ Left $ PathEscapesWorkspace canonParent
        else do
          parentExists <- doesPathExist canonParent
          if not parentExists
            then pure $ Left $ PathDoesNotExist canonParent
            else pure $ Right $ SafePath lexicalPath

mkSafePathRemoteAllowAbs :: WorkspaceRoot -> FilePath -> Either PathError SafePath
mkSafePathRemoteAllowAbs (WorkspaceRoot root) requested
  | any (`elem` blockedNames) (splitDirectories requested)
  = Left $ PathIsBlocked $ T.pack $ "path touches a blocked location: " <> requested
  | isAbsolute requested
  = Right $ SafePath (joinPath (lexicalCollapse (splitDirectories requested)))
  | otherwise
  = let joined      = root </> requested
        rootDirs    = splitDirectories root
        lexicalDirs = lexicalCollapse (splitDirectories joined)
    in if not (rootDirs `isPrefixOf` lexicalDirs)
         then Left $ PathEscapesWorkspace (joinPath lexicalDirs)
         else Right $ SafePath (joinPath lexicalDirs)

newtype KeysRoot = KeysRoot FilePath
  deriving stock (Eq, Show)

ensureKeysRoot :: FilePath -> IO KeysRoot
ensureKeysRoot dir = do
  createDirectoryIfMissing True dir
  setFileMode dir 0o700
  pure (KeysRoot dir)

newtype SafeKeyPath = SafeKeyPath FilePath

instance Show SafeKeyPath where
  show _ = "SafeKeyPath <redacted>"

getSafeKeyPath :: SafeKeyPath -> FilePath
getSafeKeyPath (SafeKeyPath p) = p

mkSafeKeyPath :: KeysRoot -> FilePath -> IO (Either PathError SafeKeyPath)
mkSafeKeyPath (KeysRoot root) requested = do
  canonRoot <- canonicalizePath root
  let joined = if isAbsolute requested then requested else canonRoot </> requested
      rootDirs = splitDirectories canonRoot
      lexicalDirs = lexicalCollapse (splitDirectories joined)
  if not (rootDirs `isPrefixOf` lexicalDirs)
    then pure $ Left $ PathEscapesWorkspace (joinPath lexicalDirs)
    else do
      canonResult <- try (canonicalizePath joined) :: IO (Either IOException FilePath)
      case canonResult of
        Left _ ->
          pure $ Right $ SafeKeyPath (joinPath lexicalDirs)
        Right canon ->
          if not (rootDirs `isPrefixOf` splitDirectories canon)
            then pure $ Left $ PathEscapesWorkspace canon
            else do
              exists <- doesPathExist canon
              if not exists
                then pure $ Right $ SafeKeyPath canon
                else checkSecurity canon
  where
    checkSecurity canon = do
      status <- getFileStatus canon
      euid <- getEffectiveUserID
      let owner = fileOwner status
          mode = fileMode status `intersectFileModes` 0o777
      if (owner /= euid) || (mode `notElem` [0o600, 0o400])
        then pure $ Left $ PathInsecureMode canon
        else pure $ Right $ SafeKeyPath canon
