{-# LANGUAGE OverloadedStrings #-}
module Seal.Skills.Backend
  ( SkillBackend (..)
  , ResolveResult (..)
  , resolveSkillEntry
  , noneBackend
  , markdownSkillBackend
  , unionSkillBackend
  , workdirSkillBackend
  , listWorkdirSkills
  , listWorkdirSkillsSnap
  , staticSkillBackend
  , workdirSkillConventions
  , tripleUnionSkillBackend
  , encodeSkill
  , decodeSkill
  , decodeAgentSkill
  , prefixWorkdirSkill
  , skillPath
  ) where
import Control.Monad (forM, forM_, (<=<))
import Data.Either (fromRight)
import Data.IORef
import Data.List (sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isJust, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time (UTCTime (..))
import Data.Time.Calendar (fromGregorian)
import Data.Time.Clock (secondsToDiffTime)
import System.Directory
  ( createDirectoryIfMissing, doesFileExist
  , removeFile, renameFile )
import System.FilePath (takeDirectory, (</>), (<.>))
import System.Posix.Files (setFileMode)

import Seal.Core.GroupName (checkGroupName)
import Seal.Core.Types (mkSystemSessionId)
import Seal.Git.Repo (ConfigRepo, gitCommitAll)
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Skills.Codec (decodeSkill, encodeSkill)
import Seal.Skills.Builtins (builtinSkillMap)
import Seal.Skills.Types (Skill (..), SkillId (..), mkSkillId, skillIdText, bareSkillIdText, qualifiedSkillId, skillIdGroup)
import Seal.Store.Markdown (decodeDoc, fmLookup)
import Seal.Text.LineFile (maxScanBytes)
import Seal.Tools.Exec.Types (RemotePath, mkRemotePath, getRemotePath)
import Seal.Tools.Exec.WorkdirFs
  ( WorkdirFs (..)
  , WorkspaceSnapshot
  , mkLocalWorkdirFs
  , snapChildDirsAt, snapChildFilesAt, snapIsDirectoryAt, snapTopDirs
  , wfsSnapshot
  )
data ResolveResult a
  = ResolveFound a
  | ResolveAmbiguous [Text]
  | ResolveNotFound
  deriving stock (Eq, Show)

resolveSkillEntry :: SkillBackend -> SkillId -> IO (ResolveResult Skill)
resolveSkillEntry backend sid = do
  mSkill <- sbRead backend sid
  case mSkill of
    Just s  -> pure (ResolveFound s)
    Nothing -> do
      allSkills <- sbList backend
      let matches = [s | s <- allSkills, bareSkillIdText (skId s) == bareSkillIdText sid]
      case matches of
        []  -> pure ResolveNotFound
        [s] -> pure (ResolveFound s)
        ss  -> pure (ResolveAmbiguous (map (skillIdText . skId) ss))

data SkillBackend = SkillBackend
  { sbCreate :: Skill -> IO ()
  , sbRead   :: SkillId -> IO (Maybe Skill)
  , sbList   :: IO [Skill]
  , sbUpdate :: Skill -> IO ()
  , sbDelete :: SkillId -> IO ()
  }

resolveSkillId :: SkillId -> Map.Map SkillId Skill -> Maybe Skill
resolveSkillId sid m =
  case Map.lookup sid m of
    Just s  -> Just s
    Nothing -> case Map.lookup (stripUserPrefix sid) m of
      Just s  -> Just s
      Nothing ->
        case [ s | (sId, s) <- Map.toList m, bareSkillIdText sId == bareSkillIdText sid ] of
          [s] -> Just s
          _   -> Nothing

noneBackend :: IO SkillBackend
noneBackend = do
  ref <- newIORef (Map.empty :: Map SkillId Skill)
  pure SkillBackend
    { sbCreate = \s -> modifyIORef' ref (Map.insert (skId s) s)
    , sbRead   = \sid -> do
        m <- readIORef ref
        pure (resolveSkillId sid m)
    , sbList   = Map.elems <$> readIORef ref
    , sbUpdate = \s -> modifyIORef' ref (Map.insert (skId s) s)
    , sbDelete = modifyIORef' ref . Map.delete
    }

markdownSkillBackend :: FilePath -> ConfigRepo -> IO SkillBackend
markdownSkillBackend dir repo = pure SkillBackend
    { sbCreate = writeSkill dir repo
    , sbRead   = readSkillDisambig dir
    , sbList   = listSkills dir
    , sbUpdate = writeSkill dir repo
    , sbDelete = deleteSkill dir repo
    }

unionSkillBackend :: SkillBackend -> SkillBackend
unionSkillBackend user = SkillBackend
    { sbCreate = sbCreate user
    , sbRead   = \sid -> do
        mUser <- sbRead user sid
        case mUser of
          Just s  -> pure (Just s)
          Nothing -> pure (resolveSkillId sid builtinSkillMap)
    , sbList   = do
        userSkills <- sbList user
        let userMap = Map.fromList [(skId s, s) | s <- userSkills]
            merged = Map.union userMap builtinSkillMap
        pure (Map.elems merged)
    , sbUpdate = sbUpdate user
    , sbDelete = sbDelete user
    }

workdirSkillConventions :: [FilePath]
workdirSkillConventions = [ ".skills", ".agents/skills", ".seal/skills", ".claude/skills", "agents/skills" ]

userDirFs :: FilePath -> WorkdirFs
userDirFs dir = mkLocalWorkdirFs (WorkspaceRoot dir) maxScanBytes

workdirSkillBackend :: WorkdirFs -> IO SkillBackend
workdirSkillBackend fs = pure SkillBackend
    { sbCreate = \_ -> pure ()
    , sbRead   = \sid -> do
        skills <- listWorkdirSkills fs
        pure (resolveSkillId sid (Map.fromList [(skId s, s) | s <- skills]))
    , sbList   = listWorkdirSkills fs
    , sbUpdate = \_ -> pure ()
    , sbDelete = \_ -> pure ()
    }

listWorkdirSkills :: WorkdirFs -> IO [Skill]
listWorkdirSkills fs = do
  eSnap <- wfsSnapshot fs
  case eSnap of
    Left _  -> pure []
    Right snap -> listWorkdirSkillsSnap snap fs

listWorkdirSkillsSnap :: WorkspaceSnapshot -> WorkdirFs -> IO [Skill]
listWorkdirSkillsSnap snap fs = do
  let repos = snapTopDirs snap
  perRepo <- forM repos $ \repo -> do
    raw <- concat <$> forM workdirSkillConventions (\conv -> do
      let convRp = repo <> "/" <> T.pack conv
      if not (snapIsDirectoryAt snap convRp)
        then pure []
        else if conv `elem` [".skills", ".agents/skills"]
               then do
                 catMaybes <$> mapM (readAgentSkillDirect fs Nothing)
                                    (snapChildDirsAt snap convRp)
               else do
                 let flatMd =
                       [p | p <- snapChildFilesAt snap convRp
                          , ".md" `T.isSuffixOf` p]
                     groups = snapChildDirsAt snap convRp
                 flat <- mapM (\rel -> readAndStampGroup fs rel Nothing) flatMd
                 grouped <- forM groups $ \g ->
                   let gBase = snd (T.breakOnEnd "/" g)
                   in mapM (\rel -> readAndStampGroup fs rel (Just gBase))
                           [p | p <- snapChildFilesAt snap g
                              , ".md" `T.isSuffixOf` p]
                 pure (catMaybes (flat <> concat grouped)))
    pure (mapMaybe (prefixWorkdirSkill repo . stampProjectGroup repo) raw)
  let merge m [] = m
      merge m (s:ss) = merge (Map.insertWith (\_new old -> old) (skId s) s m) ss
      merged = merge Map.empty (concat perRepo)
  pure (Map.elems merged)

staticSkillBackend :: [Skill] -> IO SkillBackend
staticSkillBackend skills = pure SkillBackend
  { sbCreate = \_ -> pure ()
  , sbRead   = \sid -> pure (resolveSkillId sid (Map.fromList [(skId s, s) | s <- skills]))
  , sbList   = pure skills
  , sbUpdate = \_ -> pure ()
  , sbDelete = \_ -> pure ()
  }

readAgentSkillDirect :: WorkdirFs -> Maybe Text -> Text -> IO (Maybe Skill)
readAgentSkillDirect fs mGroup dirRel = do
  eContent <- wfsReadFile fs =<< rpOrDie (dirRel <> "/SKILL.md")
  case eContent of
    Left _   -> pure Nothing
    Right c -> pure (stampGroupDirect (decodeAgentSkillWithGroup mGroup c))
  where
    stampGroupDirect (Just s) =
      let s' = case skGroup s of
            Just _  -> s
            Nothing -> s { skGroup = mGroup }
      in Just s' { skId = qualifiedSkillId (skGroup s') (skId s') }
    stampGroupDirect Nothing = Nothing

stampProjectGroup :: Text -> Skill -> Skill
stampProjectGroup repo s = case skGroup s of
  Just g | not (T.null (T.strip g)) -> s
  _ -> s { skGroup = Just ("proj/" <> repo) }

prefixWorkdirSkill :: Text -> Skill -> Maybe Skill
prefixWorkdirSkill repo s =
  let prefixedIdText = "proj/" <> repo <> "/" <> skillIdText (skId s)
  in case mkSkillId prefixedIdText of
       Left _ -> Nothing
       Right sid -> Just s { skId = sid }

tripleUnionSkillBackend :: SkillBackend -> SkillBackend -> SkillBackend
tripleUnionSkillBackend workdir user = SkillBackend
    { sbCreate = sbCreate user
    , sbRead   = \sid -> do
        mWd <- sbRead workdir sid
        case mWd of
          Just s  -> pure (Just s)
          Nothing -> do
            mUser <- sbRead user sid
            case mUser of
              Just s  -> pure (Just s)
              Nothing -> pure (resolveSkillId sid builtinSkillMap)
    , sbList   = do
        wdSkills <- sbList workdir
        userSkills <- sbList user
        let wdMap   = Map.fromList [(skId s, s) | s <- wdSkills]
            userMap = Map.fromList [(skId s, s) | s <- userSkills]
            merged = Map.union wdMap (Map.union userMap builtinSkillMap)
        pure (Map.elems merged)
    , sbUpdate = sbUpdate user
    , sbDelete = sbDelete user
    }

skillFile :: FilePath -> SkillId -> FilePath
skillFile dir sid = dir </> T.unpack (bareSkillIdText sid) <.> "md"

skillPath :: FilePath -> Skill -> Either Text FilePath
skillPath root skill = fmap (root </>) (skillRelPath skill)

skillRelPath :: Skill -> Either Text FilePath
skillRelPath skill =
  case T.strip <$> skGroup skill of
    Just g | not (T.null g) -> (T.unpack g </> base) <$ checkGroupName g
    _ -> Right base
  where
    base = T.unpack (bareSkillIdText (skId skill)) <.> "md"

writeSkill :: FilePath -> ConfigRepo -> Skill -> IO ()
writeSkill root repo s = do
  relPath <- either (ioError . userError . T.unpack) pure (skillRelPath s)
  let path = root </> relPath
      tmp  = path <.> "tmp"
      parent = takeDirectory path
  createDirectoryIfMissing True parent
  TIO.writeFile tmp (encodeSkill s)
  setFileMode tmp 0o600
  renameFile tmp path
  let rel = "skills" </> relPath
  _ <- gitCommitAll repo rel ("seal: SKILL write " <> skillIdText (skId s))
  pure ()

stripUserPrefix :: SkillId -> SkillId
stripUserPrefix sid =
  let t = skillIdText sid
  in case T.stripPrefix "user/" t of
       Just rest | not (T.null rest) ->
         case mkSkillId rest of
           Right s  -> s
           Left _   -> sid
       _ -> sid

readSkill :: FilePath -> SkillId -> IO (Maybe Skill)
readSkill root sid0 = do
  let fs = userDirFs root
      sid = stripUserPrefix sid0
      base = bareSkillIdText sid <> ".md"
      dir = bareSkillIdText sid
  groups <- listSubdirs fs
  let mFqGroup = skillIdGroup sid
      searchGroups = case mFqGroup of
        Just g  -> [g]
        Nothing -> groups
      nativeGrouped   = [ readAndStampGroup fs (g <> "/" <> base) (Just g) | g <- searchGroups ]
      agentGrouped    = [ readAgentSkillAt fs (g <> "/" <> dir) (Just g) | g <- searchGroups ]
      nativeFlat      = readAndStampGroup fs base Nothing
      agentTop        = readAgentSkillAt fs dir Nothing
  firstMatchM (nativeGrouped ++ agentGrouped ++ [nativeFlat, agentTop])

readSkillDisambig :: FilePath -> SkillId -> IO (Maybe Skill)
readSkillDisambig root sid
  | isJust (skillIdGroup sid) = readSkill root sid
  | otherwise = do
      allSkills <- listSkills root
      pure (resolveSkillId sid (Map.fromList [(skId s, s) | s <- allSkills]))

readAndStampGroup :: WorkdirFs -> Text -> Maybe Text -> IO (Maybe Skill)
readAndStampGroup fs rel mGroup = do
  eContent <- wfsReadFile fs =<< rpOrDie rel
  case eContent of
    Left _ -> pure Nothing
    Right content -> case decodeSkill content of
      Nothing -> pure Nothing
      Just s  -> pure (Just (qualifyAndStamp s))
  where
    qualifyAndStamp s =
      let s' = case skGroup s of
            Just _  -> s
            Nothing -> s { skGroup = mGroup }
      in s' { skId = qualifiedSkillId (Just "user") (qualifiedSkillId (skGroup s') (skId s')) }

listSubdirs :: WorkdirFs -> IO [Text]
listSubdirs fs = do
  eEntries <- wfsListDirectory fs =<< rpOrDie "."
  let entries = fromRight [] eEntries
      visible = [e | e <- entries, not (T.isPrefixOf "." e)]
  filterM' (wfsDoesDirectoryExist fs <=< rpOrDie) (sortOn id visible)

filterM' :: (a -> IO Bool) -> [a] -> IO [a]
filterM' _ []     = pure []
filterM' f (x:xs) = do
  ok <- f x
  rest <- filterM' f xs
  pure (if ok then x : rest else rest)

firstMatchM :: [IO (Maybe a)] -> IO (Maybe a)
firstMatchM []       = pure Nothing
firstMatchM (a:as)   = do
  m <- a
  case m of
    Just x  -> pure (Just x)
    Nothing -> firstMatchM as

listSkills :: FilePath -> IO [Skill]
listSkills dir = do
  let fs = userDirFs dir
  topNative   <- listTopLevelSkills fs
  grouped     <- listGroupedSkills fs
  agentTop    <- listTopLevelAgentSkills fs
  agentGrouped <- listGroupedAgentSkills fs
  pure (sortOn (skillIdText . skId) (catMaybes (topNative ++ grouped ++ agentTop ++ agentGrouped)))

listTopLevelSkills :: WorkdirFs -> IO [Maybe Skill]
listTopLevelSkills fs = do
  eEntries <- wfsListDirectory fs =<< rpOrDie "."
  let entries = fromRight [] eEntries
      mdFiles = [e | e <- entries, ".md" `T.isSuffixOf` e]
  forM mdFiles $ \e -> readAndStampGroup fs e Nothing

listGroupedSkills :: WorkdirFs -> IO [Maybe Skill]
listGroupedSkills fs = do
  groups <- listSubdirs fs
  results <- forM groups $ \g -> do
    let subFs = reanchorFs fs g
    eEntries <- wfsListDirectory subFs =<< rpOrDie "."
    let entries = fromRight [] eEntries
        mdFiles = [e | e <- entries, ".md" `T.isSuffixOf` e]
    forM mdFiles $ \e -> readAndStampGroup fs (g <> "/" <> e) (Just g)
  pure (concat results)

listTopLevelAgentSkills :: WorkdirFs -> IO [Maybe Skill]
listTopLevelAgentSkills fs = do
  subdirs <- listSubdirs fs
  forM subdirs $ \subdir -> readAgentSkillAt fs subdir Nothing

listGroupedAgentSkills :: WorkdirFs -> IO [Maybe Skill]
listGroupedAgentSkills fs = do
  groups <- listSubdirs fs
  results <- forM groups $ \g -> do
    let subFs = reanchorFs fs g
    subdirs <- listSubdirs subFs
    forM subdirs $ \subdir -> readAgentSkillAt fs (g <> "/" <> subdir) (Just g)
  pure (concat results)

deleteSkill :: FilePath -> ConfigRepo -> SkillId -> IO ()
deleteSkill dir repo sid0 = do
  let fs = userDirFs dir
      sid = stripUserPrefix sid0
      base = T.unpack (bareSkillIdText sid) <.> "md"
      flatPath = skillFile dir sid
      groupedPath g = dir </> T.unpack g </> base
  groups <- listSubdirs fs
  candidates <- case skillIdGroup sid of
    Just g -> filterM' doesFileExist [ groupedPath g | g `elem` groups ]
    Nothing
      | sid /= sid0 -> filterM' doesFileExist [flatPath]
      | otherwise -> do
          found <- filterM' doesFileExist (map groupedPath groups ++ [flatPath])
          pure (case found of
                  [one] -> [one]
                  _     -> [])
  forM_ candidates $ \path -> do
    removeFile path
    let rel = "skills" </> fromMaybe base (stripRoot dir path)
    _ <- gitCommitAll repo rel ("seal: SKILL delete " <> skillIdText sid)
    pure ()
  where
    stripRoot r p =
      let r' = dropTrailingSlash r
          p' = dropTrailingSlash p
      in if r' `isPrefixPath` p'
           then Just (drop (length r' + 1) p')
           else Nothing
    dropTrailingSlash = reverse . dropWhile (== '/') . reverse
    isPrefixPath pre s = take (length pre) s == pre

readAgentSkillAt :: WorkdirFs -> Text -> Maybe Text -> IO (Maybe Skill)
readAgentSkillAt fs dir mGroup = do
  let subFs = reanchorFs fs dir
  mdExists <- wfsDoesFileExist subFs =<< rpOrDie "SKILL.md"
  if not mdExists
    then pure Nothing
    else do
      eContent <- wfsReadFile subFs =<< rpOrDie "SKILL.md"
      case eContent of
        Left _   -> pure Nothing
        Right c -> pure (stampGroup (decodeAgentSkillWithGroup mGroup c))
  where
    stampGroup (Just s) =
      let s' = case skGroup s of
            Just _  -> s
            Nothing -> s { skGroup = mGroup }
      in Just s' { skId = qualifiedSkillId (Just "user") (qualifiedSkillId (skGroup s') (skId s')) }
    stampGroup Nothing = Nothing

decodeAgentSkill :: Text -> Maybe Skill
decodeAgentSkill = decodeAgentSkillWithGroup Nothing

decodeAgentSkillWithGroup :: Maybe Text -> Text -> Maybe Skill
decodeAgentSkillWithGroup mGroup content =
  case decodeDoc content of
    (fm, body) -> do
      nameT <- fmLookup "name" fm
      sid  <- either (const Nothing) Just (mkSkillId nameT)
      Just Skill
        { skId = sid
        , skDescription = fromMaybe "" (fmLookup "description" fm)
        , skBody = body
        , skGroup = mGroup
        , skCreatedAt = agentSkillEpoch
        , skUpdatedAt = agentSkillEpoch
        , skSession = mkSystemSessionId "manual"
        }
  where
    agentSkillEpoch = UTCTime (fromGregorian 1970 1 1) (secondsToDiffTime 0)

reanchorFs :: WorkdirFs -> Text -> WorkdirFs
reanchorFs fs prefix = WorkdirFs
  { wfsReadFile            = wfsReadFile fs           <=< joinRp prefix
  , wfsDoesFileExist       = wfsDoesFileExist fs      <=< joinRp prefix
  , wfsDoesDirectoryExist  = wfsDoesDirectoryExist fs <=< joinRp prefix
  , wfsListDirectory       = wfsListDirectory fs      <=< joinRp prefix
  , wfsFileSize            = wfsFileSize fs           <=< joinRp prefix
  , wfsModificationTime    = wfsModificationTime fs   <=< joinRp prefix
  , wfsSnapshot            = wfsSnapshot fs
  }

joinRp :: Text -> RemotePath -> IO RemotePath
joinRp prefix rp' =
  let suffix = getRemotePath rp'
      joined
        | T.null prefix            = suffix
        | suffix == "."            = prefix
        | T.isPrefixOf "./" suffix = prefix <> "/" <> T.drop 2 suffix
        | otherwise                = prefix <> "/" <> suffix
  in case mkRemotePath joined of
       Right r  -> pure r
       Left err -> error ("joinRp: invalid remote path: " <> T.unpack err
                          <> ": " <> T.unpack joined)

rpOrDie :: Text -> IO RemotePath
rpOrDie t = case mkRemotePath t of
  Right r  -> pure r
  Left err -> error ("rpOrDie: invalid remote path: " <> T.unpack err
                     <> ": " <> T.unpack t)
