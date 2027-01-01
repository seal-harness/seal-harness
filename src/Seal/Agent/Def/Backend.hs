{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.Def.Backend
  (
    AgentDefBackend (..)
  , ResolveResult (..)
  , resolveAgentDefEntry
  , noneBackend
  , unionAgentDefBackend
  , markdownAgentDefBackend
  , workdirAgentDefBackend
  , staticAgentDefBackend
  , encodeAgentDef
  , defPath
  , decodeAgentDef
  , composeDirSystemPrompt
  , defaultSectionCharLimit
  , DirAgentConfig (..)
  , defaultDirAgentConfig
  , dirAgentConfigCodec
  , parseDirAgentConfig
  , deriveAgentsMdId
  ) where

import Control.Monad (filterM, forM, forM_, when)
import Data.IORef
import Data.List (sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isJust)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import System.Directory
  ( createDirectoryIfMissing, doesDirectoryExist, doesFileExist, listDirectory
  , removeDirectory, removeFile, renameFile )
import System.FilePath (takeDirectory, (</>), (<.>))
import System.Posix.Files (setFileMode)

import Seal.Agent.Def.Types
  ( AgentDef (..), AgentDefId (..), mkAgentDefId, agentDefIdText
  , sanitizeAgentTextField, agentFieldCapSmall
  )
import Seal.Core.GroupName (checkGroupName)
import Seal.Git.Repo (ConfigRepo, gitCommitAll)
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Text.LineFile (maxScanBytes)
import Seal.Tools.Exec.WorkdirFs (WorkdirFs, mkLocalWorkdirFs)

import Seal.Agent.Def.Workdir

noneBackend :: IO AgentDefBackend
noneBackend = do
  ref <- newIORef (Map.empty :: Map AgentDefId AgentDef)
  pure AgentDefBackend
    { adbRead   = \aid -> Map.lookup aid <$> readIORef ref
    , adbUpdate = \d -> modifyIORef' ref (Map.insert (adId d) d)
    , adbList   = Map.elems <$> readIORef ref
    , adbDelete = modifyIORef' ref . Map.delete
    }

markdownAgentDefBackend :: FilePath -> ConfigRepo -> IO AgentDefBackend
markdownAgentDefBackend dir repo = pure AgentDefBackend
  { adbRead   = readAgentDef dir
  , adbUpdate = writeAgentDef dir repo
  , adbList   = listAgentDefs dir
  , adbDelete = deleteAgentDef dir repo
  }

defFile :: FilePath -> AgentDefId -> FilePath
defFile dir aid = dir </> T.unpack (agentDefIdText aid) <.> "md"

defDir :: FilePath -> AgentDefId -> FilePath
defDir dir aid = dir </> T.unpack (agentDefIdText aid)

defPath :: FilePath -> AgentDef -> Either Text FilePath
defPath root d = fmap (root </>) (defRelPath d)

defRelPath :: AgentDef -> Either Text FilePath
defRelPath d =
  case T.strip <$> adGroup d of
    Just g | not (T.null g) ->
      (T.unpack g </> base) <$ checkGroupName g
    _ -> Right base
  where
    base = T.unpack (agentDefIdText (adId d)) <.> "md"

writeAgentDef :: FilePath -> ConfigRepo -> AgentDef -> IO ()
writeAgentDef dir repo d = do
  relPath <- either (ioError . userError . T.unpack) pure (defRelPath d)
  let path = dir </> relPath
      tmp  = path <.> "tmp"
      parent = takeDirectory path
  createDirectoryIfMissing True parent
  TIO.writeFile tmp (encodeAgentDef d)
  setFileMode tmp 0o600
  renameFile tmp path
  let rel = "agents" </> relPath
  _ <- gitCommitAll repo rel ("seal: AGENT_DEF write " <> agentDefIdText (adId d))
  removeDefFiles dir repo (adId d) (Just path) ("seal: AGENT_DEF move " <> agentDefIdText (adId d))

deleteAgentDef :: FilePath -> ConfigRepo -> AgentDefId -> IO ()
deleteAgentDef dir repo aid =
  removeDefFiles dir repo aid Nothing ("seal: AGENT_DEF delete " <> agentDefIdText aid)

removeDefFiles :: FilePath -> ConfigRepo -> AgentDefId -> Maybe FilePath -> Text -> IO ()
removeDefFiles dir repo aid keep msg = do
  let base = T.unpack (agentDefIdText aid) <.> "md"
  groups <- listGroupSubdirs dir
  let groupedPaths = [ (Just (dir </> T.unpack g), dir </> T.unpack g </> base) | g <- groups ]
      flatPath     = (Nothing, defFile dir aid)
  candidates <- filterM (doesFileExist . snd) (filter ((/= keep) . Just . snd) (groupedPaths ++ [flatPath]))
  forM_ candidates $ \(mGroupDir, path) -> do
    removeFile path
    let rel = "agents" </> fromMaybe base (stripRoot dir path)
    _ <- gitCommitAll repo rel msg
    forM_ mGroupDir $ \gDir -> do
      left <- listDirectory gDir
      when (null left) (removeDirectory gDir)
  where
    stripRoot r p =
      let r' = dropTrailingSlash r
          p' = dropTrailingSlash p
      in if r' `isPrefixPath` p'
           then Just (drop (length r' + 1) p')
           else Nothing
    dropTrailingSlash = reverse . dropWhile (== '/') . reverse
    isPrefixPath pre s = take (length pre) s == pre

userDirFs :: FilePath -> WorkdirFs
userDirFs dir = mkLocalWorkdirFs (WorkspaceRoot dir) maxScanBytes

readAgentDef :: FilePath -> AgentDefId -> IO (Maybe AgentDef)
readAgentDef dir aid = do
  let flatPath = defFile dir aid
  groups <- listGroupSubdirs dir
  let base = T.unpack (agentDefIdText aid) <.> "md"
      groupedPaths = [ (g, dir </> T.unpack g </> base) | g <- groups ]
  mGrouped <- firstMatchGrouped groupedPaths
  case mGrouped of
    Just d  -> pure (Just d)
    Nothing -> do
      flatExists <- doesFileExist flatPath
      if flatExists
        then do
          let dirPath = defDir dir aid
          dirExists <- doesDirectoryExist dirPath
          when dirExists $
            putStrLn ("warning: agent def " <> T.unpack (agentDefIdText aid)
                      <> " has both a flat file and a directory; flat file takes precedence")
          content <- TIO.readFile flatPath
          pure (decodeAgentDef content)
        else loadDirAgentDef (userDirFs dir) aid

listAgentDefs :: FilePath -> IO [AgentDef]
listAgentDefs dir = do
  exists <- doesDirectoryExist dir
  if not exists
    then pure []
    else do
      entries <- listDirectory dir
      flatDefs <- collectFlat dir entries
      (groupDirs, dirSchemeDirs) <- classifySubdirs dir entries
      groupedDefs <- collectGrouped dir groupDirs
      let groupSet = Set.fromList groupDirs
      dirDefs  <- collectDirs dir dirSchemeDirs (map adId (flatDefs ++ groupedDefs)) groupSet
      pure (sortOn (agentDefIdText . adId) (flatDefs ++ groupedDefs ++ dirDefs))

classifySubdirs :: FilePath -> [FilePath] -> IO ([Text], [FilePath])
classifySubdirs dir entries = do
  let visible = [e | e <- entries, not (T.isPrefixOf "." (T.pack e))]
  isDirBools <- mapM (\e -> doesDirectoryExist (dir </> e)) visible
  let dirNames = [e | (e, b) <- zip visible isDirBools, b]
  go dirNames ([], [])
  where
    go [] acc = pure acc
    go (e:es) (gs, ds) = do
      let gDir = dir </> e
      subEntries <- listDirectory gDir
      let mdFiles = [f | f <- subEntries, ".md" `T.isSuffixOf` T.pack f]
      decoded <- mapM (\f -> decodeAgentDef <$> TIO.readFile (gDir </> f)) mdFiles
      if any isJust decoded
        then go es (T.pack e : gs, ds)
        else go es (gs, e : ds)

collectFlat :: FilePath -> [FilePath] -> IO [AgentDef]
collectFlat dir entries = do
  let mdFiles = [e | e <- entries, ".md" `T.isSuffixOf` T.pack e]
  defs <- forM mdFiles $ \e -> do
    content <- TIO.readFile (dir </> e)
    pure (decodeAgentDef content)
  pure (catMaybes defs)

collectGrouped :: FilePath -> [Text] -> IO [AgentDef]
collectGrouped dir groups = do
  results <- forM groups $ \g -> do
    let gDir = dir </> T.unpack g
    entries <- listDirectory gDir
    let mdFiles = [e | e <- entries, ".md" `T.isSuffixOf` T.pack e]
    forM mdFiles $ \e -> do
      content <- TIO.readFile (gDir </> e)
      pure (stampGroup g (decodeAgentDef content))
  pure (concatMap catMaybes results)

collectDirs :: FilePath -> [FilePath] -> [AgentDefId] -> Set.Set Text -> IO [AgentDef]
collectDirs dir dirSchemeDirs flatIds _groupSet = do
  let flatIdTexts = Set.fromList (map agentDefIdText flatIds)
  defs <- forM dirSchemeDirs $ \e -> do
    case mkAgentDefId (T.pack e) of
      Left _   -> pure Nothing
      Right aid -> do
        if agentDefIdText aid `Set.member` flatIdTexts
          then do
            putStrLn ("warning: agent def " <> e
                      <> " has both a flat file and a directory; flat file takes precedence")
            pure Nothing
          else loadDirAgentDef (userDirFs dir) aid
  pure (catMaybes defs)

listGroupSubdirs :: FilePath -> IO [Text]
listGroupSubdirs dir = do
  exists <- doesDirectoryExist dir
  if not exists
    then pure []
    else do
      entries <- listDirectory dir
      let visible = [e | e <- entries, not (T.isPrefixOf "." (T.pack e))]
      ds <- filterM (\e -> doesDirectoryExist (dir </> e)) (sortOn id visible)
      pure (map T.pack ds)

stampGroup :: Text -> Maybe AgentDef -> Maybe AgentDef
stampGroup g (Just d) = case adGroup d of
  Just _  -> Just d
  Nothing -> Just d { adGroup = Just (sanitizeAgentTextField agentFieldCapSmall g) }
stampGroup _ Nothing = Nothing

firstMatchGrouped :: [(Text, FilePath)] -> IO (Maybe AgentDef)
firstMatchGrouped []       = pure Nothing
firstMatchGrouped ((g, p):ps) = do
  exists <- doesFileExist p
  if not exists
    then firstMatchGrouped ps
    else do
      content <- TIO.readFile p
      case stampGroup g (decodeAgentDef content) of
        Just d  -> pure (Just d)
        Nothing -> firstMatchGrouped ps

unionAgentDefBackend :: AgentDefBackend -> AgentDefBackend -> AgentDefBackend
unionAgentDefBackend workdir user = AgentDefBackend
    { adbRead   = \aid -> do
        mWd <- adbRead workdir aid
        case mWd of
          Just d  -> pure (Just d)
          Nothing -> adbRead user aid
    , adbUpdate = adbUpdate user
    , adbList   = do
        wdDefs  <- adbList workdir
        userDefs <- adbList user
        let wdMap   = Map.fromList [(adId d, d) | d <- wdDefs]
            userMap = Map.fromList [(adId d, d) | d <- userDefs]
            merged  = Map.union wdMap userMap
        pure (Map.elems merged)
    , adbDelete = adbDelete user
    }
