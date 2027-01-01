{-# LANGUAGE OverloadedStrings #-}
-- | The workdir-scoped agent-definition discovery backend.
--
-- This module scans a session workdir (the workspace root, via the
-- 'WorkdirFs' handle) for agent definitions shipped by cloned
-- repositories. It is the single home for ALL workspace-derived agent-def
-- discovery; the user store lives in "Seal.Agent.Def.Backend" (§3.9).
--
-- **No direct filesystem access.** This module deliberately does NOT
-- import @System.Directory@ or @Data.Text.IO@ — every workspace read goes
-- through the 'WorkdirFs' handle (single SafePath-confined chokepoint,
-- §3.6). The compile-fail fixture
-- @Seal.Agent.Def.BackendNoDirectFsFailSpec@ asserts this invariant by
-- grepping this module's source for those import lines.
--
-- Two on-disk schemes are discovered (mirroring the user store):
--
-- 1. **FlatScheme** — one Markdown file per def at @agents\/\<id\>.md@,
--    frontmatter + body = system prompt.
-- 2. **DirScheme** (PureClaw-compatible) — a subdirectory per agent at
--    @agents\/\<id\>\/@, with optional TOML frontmatter on @AGENTS.md@
--    and the system prompt composed by reading bootstrap files
--    (@SOUL.md@, @USER.md@, @AGENTS.md@ body, @MEMORY.md@,
--    @IDENTITY.md@, @TOOLS.md@, @BOOTSTRAP.md@) in fixed order with
--    @--- SOUL ---@-style section markers.
--
-- For @.agents\/@, the [.agents Protocol](https://dotagentsprotocol.com) is
-- recognized: when @.agents\/@ contains @agents.md@ OR an @agents\/@
-- subdirectory, it is treated as a **protocol root** — the project-level
-- @.agents\/agents.md@ is loaded as an agent def (id @agents-md@), and each
-- @.agents\/agents\/\<id\>\/agent.md@ sub-agent is loaded. Otherwise
-- @.agents\/@ falls back to the legacy hybrid flat + DirScheme discovery.
--
-- @.seal\/agents@ and @agents@ always use the legacy discovery.
--
-- The re-exports from "Seal.Agent.Def.Backend" keep the public API
-- stable ('workdirAgentDefBackend', 'composeDirSystemPrompt',
-- 'encodeAgentDef', 'decodeAgentDef', etc.).
module Seal.Agent.Def.Workdir
  (
    AgentDefBackend (..)
  , ResolveResult (..)
  , resolveAgentDefEntry
  , workdirAgentDefBackend
  , listWorkdirAgentDefs
  , listWorkdirAgentDefsSnap
  , staticAgentDefBackend
  , composeDirSystemPrompt
  , readSection
  , loadDirAgentDef
  , loadDirAgentConfig
  , dirMTime
  , loadProjectAgentDef
  , loadProtocolSubAgent
  , encodeAgentDef
  , decodeAgentDef
  , DirAgentConfig (..)
  , defaultDirAgentConfig
  , dirAgentConfigCodec
  , parseDirAgentConfig
  , SectionKind (..)
  , sectionFileName
  , sectionMarker
  , truncateSection
  , defaultSectionCharLimit
  , decodeDirTools
  , decodeTools
  , renderTools
  , isoTime
  , parseTime
  , epochZero
  , deriveAgentsMdId
  ) where

import Control.Monad (forM, (<=<))
import Data.Aeson (Value (..), encode)
import Data.ByteString.Lazy qualified as BL
import Data.Char qualified as Char
import Data.Either (fromRight)
import Data.List (sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, mapMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime (..))
import Data.Time.Calendar (fromGregorian)
import Data.Time.Clock (secondsToDiffTime)
import Data.Time.Format (defaultTimeLocale, formatTime, parseTimeM)
import Data.Vector qualified as V

import Toml ((.=))
import Toml qualified

import Seal.Agent.Def.Types
  ( AgentDef (..), AgentDefId (..), mkAgentDefId, agentDefIdText
  , bareAgentDefIdText, isValidAgentDefId, sanitizeAgentDefFields
  )
import Seal.Core.Types (ModelId (..), OpName (..), mkSessionId, mkSystemSessionId, sessionIdText)
import Seal.Security.Policy (AllowList (..))
import Seal.Store.Markdown
  ( decodeDoc, encodeDoc, fmLookup, fmLookupList, splitFrontmatterRaw
  )
import Seal.Tools.Exec.Types (RemotePath, mkRemotePath, getRemotePath)
import Seal.Tools.Exec.WorkdirFs
  ( WorkdirFs (..)
  , WorkspaceSnapshot
  , snapChildDirsAt, snapChildFilesAt, snapIsDirectoryAt, snapIsFileAt
  , snapTopDirs
  , wfsSnapshot
  )

data ResolveResult a
  = ResolveFound a
  | ResolveAmbiguous [Text]
  | ResolveNotFound
  deriving stock (Eq, Show)

resolveAgentDefEntry :: AgentDefBackend -> AgentDefId -> IO (ResolveResult AgentDef)
resolveAgentDefEntry backend aid = do
  mDef <- adbRead backend aid
  case mDef of
    Just d  -> pure (ResolveFound d)
    Nothing -> do
      allDefs <- adbList backend
      let matches = [d | d <- allDefs, bareAgentDefIdText (adId d) == agentDefIdText aid]
      case matches of
        []  -> pure ResolveNotFound
        [d] -> pure (ResolveFound d)
        ds  -> pure (ResolveAmbiguous (map (agentDefIdText . adId) ds))

data AgentDefBackend = AgentDefBackend
  { adbRead   :: AgentDefId -> IO (Maybe AgentDef)
  , adbUpdate :: AgentDef -> IO ()
  , adbList   :: IO [AgentDef]
  , adbDelete :: AgentDefId -> IO ()
  }

workdirAgentDefConventions :: [FilePath]
workdirAgentDefConventions = [ ".agents", ".seal/agents", "agents" ]

-- | The synthetic 'AgentDefId' text for the project-level @.agents/agents.md@
-- (the @.agents Protocol@ project instructions file). The @-md@ suffix makes
-- accidental collision with a subdir name unlikely; the existing
-- flat-wins-on-conflict rule is the real guard. The suffix is the invariant
-- pinned by the QuickCheck property (§3.1).
deriveAgentsMdId :: Text
deriveAgentsMdId = "agents-md"

projectAgentsMdDisplayName :: Text
projectAgentsMdDisplayName = "Project (agents.md)"

data DirAgentConfig = DirAgentConfig
  { dacModel    :: Maybe Text
  , dacProvider :: Maybe Text
  , dacTools    :: Maybe [Text]
  } deriving stock (Eq, Show)

defaultDirAgentConfig :: DirAgentConfig
defaultDirAgentConfig = DirAgentConfig Nothing Nothing Nothing

dirAgentConfigCodec :: Toml.TomlCodec DirAgentConfig
dirAgentConfigCodec = DirAgentConfig
  <$> Toml.dioptional (Toml.text "model")              .= dacModel
  <*> Toml.dioptional (Toml.text "provider")           .= dacProvider
  <*> Toml.dioptional (Toml.arrayOf Toml._Text "tools") .= dacTools

parseDirAgentConfig :: Text -> DirAgentConfig
parseDirAgentConfig input =
  case splitFrontmatterRaw input of
    (Nothing, _)   -> defaultDirAgentConfig
    (Just "", _)   -> defaultDirAgentConfig
    (Just toml, _) ->
      case Toml.decode dirAgentConfigCodec toml of
        Left _   -> defaultDirAgentConfig
        Right cfg -> cfg

data SectionKind = SoulK | UserK | AgentsK | MemoryK | IdentityK | ToolsK | BootstrapK
  deriving stock (Eq, Show)

sectionFileName :: SectionKind -> FilePath
sectionFileName SoulK      = "SOUL.md"
sectionFileName UserK      = "USER.md"
sectionFileName AgentsK    = "AGENTS.md"
sectionFileName MemoryK    = "MEMORY.md"
sectionFileName IdentityK  = "IDENTITY.md"
sectionFileName ToolsK     = "TOOLS.md"
sectionFileName BootstrapK = "BOOTSTRAP.md"

sectionMarker :: SectionKind -> Text
sectionMarker SoulK      = "--- SOUL ---"
sectionMarker UserK      = "--- USER ---"
sectionMarker AgentsK    = "--- AGENTS ---"
sectionMarker MemoryK    = "--- MEMORY ---"
sectionMarker IdentityK  = "--- IDENTITY ---"
sectionMarker ToolsK     = "--- TOOLS ---"
sectionMarker BootstrapK = "--- BOOTSTRAP ---"

defaultSectionCharLimit :: Int
defaultSectionCharLimit = 65536

truncateSection :: Int -> Text -> Text
truncateSection limit txt
  | T.length txt <= limit = txt
  | otherwise =
      T.take limit txt
        <> "\n[...truncated at " <> T.pack (show limit) <> " chars...]"

encodeAgentDef :: AgentDef -> Text
encodeAgentDef d = encodeDoc fm body
  where
    ModelId modelName = adModel d
    body = fromMaybe "" (adSystem d)
    fm = Map.fromList $
      [ ("id", agentDefIdText (adId d))
      , ("name", adName d)
      , ("provider", adProvider d)
      , ("model", modelName)
      , ("tools", renderTools (adTools d))
      , ("created_at", isoTime (adCreatedAt d))
      , ("updated_at", isoTime (adUpdatedAt d))
      , ("session", sessionIdText (adSession d))
      ] ++ maybe [] (\g -> [("group", g)]) (adGroup d)
        ++ maybe [] (\r -> [("role", r)]) (adRole d)
        ++ maybe [] (\desc -> [("description", desc)]) (adDescription d)
        ++ maybe [] (\b -> [("allow_spawn", if b then "true" else "false")]) (adAllowSpawn d)

decodeAgentDef :: Text -> Maybe AgentDef
decodeAgentDef content =
  case decodeDoc content of
    (fm, body) -> do
      aidT <- fmLookup "id" fm
      aid  <- either (const Nothing) Just (mkAgentDefId aidT)
      Just (sanitizeAgentDefFields AgentDef
        { adId = aid
        , adName = fromMaybe "" (fmLookup "name" fm)
        , adProvider = fromMaybe "" (fmLookup "provider" fm)
        , adModel = ModelId (fromMaybe "" (fmLookup "model" fm))
        , adSystem = if T.null body then Nothing else Just body
        , adTools = decodeTools fm
        , adGroup = fmLookup "group" fm
        , adRole = fmLookup "role" fm
        , adDescription = fmLookup "description" fm
        , adAllowSpawn = parseBoolField (fmLookup "allow_spawn" fm)
        , adCreatedAt = parseTime (fmLookup "created_at" fm)
        , adUpdatedAt = parseTime (fmLookup "updated_at" fm)
        , adSession = fromRight (mkSystemSessionId "unknown") (mkSessionId (fromMaybe "unknown" (fmLookup "session" fm)))
        })

decodeDirTools :: Maybe [Text] -> AllowList OpName
decodeDirTools Nothing     = AllowAll
decodeDirTools (Just [])   = AllowAll
decodeDirTools (Just ts)   = AllowOnly (Set.fromList (map OpName ts))

renderTools :: AllowList OpName -> Text
renderTools AllowAll       = "all"
renderTools (AllowOnly xs) =
  TE.decodeUtf8 (BL.toStrict (encode (V.fromList [ String t | OpName t <- Set.toList xs ])))

decodeTools :: Map Text Text -> AllowList OpName
decodeTools fm = case Map.lookup "tools" fm of
  Nothing    -> AllowAll
  Just "all" -> AllowAll
  Just _     -> case fmLookupList "tools" fm of
    Just ts -> AllowOnly (Set.fromList (map OpName ts))
    Nothing -> AllowAll

isoTime :: UTCTime -> Text
isoTime = T.pack . formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%SZ"

parseTime :: Maybe Text -> UTCTime
parseTime Nothing    = epochZero
parseTime (Just raw) = fromMaybe epochZero (parseTimeM True defaultTimeLocale "%Y-%m-%dT%H:%M:%SZ" (T.unpack raw))

parseBoolField :: Maybe Text -> Maybe Bool
parseBoolField Nothing  = Nothing
parseBoolField (Just raw) =
  case T.toLower (T.strip raw) of
    "true"  -> Just True
    "yes"   -> Just True
    "1"     -> Just True
    "false" -> Just False
    "no"    -> Just False
    "0"     -> Just False
    _       -> Nothing

epochZero :: UTCTime
epochZero = UTCTime (fromGregorian 1970 1 1) (secondsToDiffTime 0)

readSection :: WorkdirFs -> SectionKind -> Int -> IO (Maybe Text)
readSection fs kind limit = do
  let rel = T.pack (sectionFileName kind)
  eTxt <- wfsReadFile fs =<< rpOrDie rel
  case eTxt of
    Left _ -> pure Nothing
    Right txt ->
      let contents = case kind of
            AgentsK -> case splitFrontmatterRaw txt of
              (_, body) -> body
            _ -> txt
          trimmed = T.dropWhileEnd Char.isSpace contents
      in if T.null (T.strip trimmed)
           then pure Nothing
           else pure (Just (truncateSection limit trimmed))

composeDirSystemPrompt :: WorkdirFs -> Int -> IO Text
composeDirSystemPrompt fs limit = do
  let kinds = [SoulK, UserK, AgentsK, MemoryK, IdentityK, ToolsK, BootstrapK]
  sections <- mapM (\k -> readSection fs k limit) kinds
  let rendered = [ sectionMarker k <> "\n" <> body
                 | (k, Just body) <- zip kinds sections
                 ]
  pure (T.intercalate "\n\n" rendered)

loadDirAgentDef :: WorkdirFs -> AgentDefId -> IO (Maybe AgentDef)
loadDirAgentDef fs aid = do
  let dirRp = agentDefIdText aid
  exists <- wfsDoesDirectoryExist fs =<< rpOrDie dirRp
  if not exists
    then pure Nothing
    else do
      let subFs = reanchorFs fs dirRp
      cfg  <- loadDirAgentConfig subFs
      body <- composeDirSystemPrompt subFs defaultSectionCharLimit
      mtime <- dirMTime subFs
      pure (Just AgentDef
        { adId = aid
        , adName = agentDefIdText aid
        , adProvider = fromMaybe "" (dacProvider cfg)
        , adModel = ModelId (fromMaybe "" (dacModel cfg))
        , adSystem = if T.null body then Nothing else Just body
        , adTools = decodeDirTools (dacTools cfg)
        , adGroup = Nothing
        , adRole = Nothing
        , adDescription = Nothing
    , adAllowSpawn = Nothing
        , adCreatedAt = mtime
        , adUpdatedAt = mtime
        , adSession = mkSystemSessionId "manual"
        })

loadDirAgentConfig :: WorkdirFs -> IO DirAgentConfig
loadDirAgentConfig fs = do
  eTxt <- wfsReadFile fs =<< rpOrDie "AGENTS.md"
  case eTxt of
    Left _   -> pure defaultDirAgentConfig
    Right txt -> pure (parseDirAgentConfig txt)

dirMTime :: WorkdirFs -> IO UTCTime
dirMTime fs = go ["AGENTS.md", "SOUL.md"]
  where
    go [] = pure epochZero
    go (p:ps) = do
      eMt <- wfsModificationTime fs =<< rpOrDie (T.pack p)
      case eMt of
        Left _  -> go ps
        Right t -> pure t

decodeProjectAgentsMd :: Text -> Maybe AgentDef
decodeProjectAgentsMd content =
  case decodeDoc content of
    (fm, body) ->
      case mkAgentDefId deriveAgentsMdId of
        Left _ -> Nothing
        Right aid -> Just (sanitizeAgentDefFields AgentDef
          { adId = aid
          , adName = fromMaybe projectAgentsMdDisplayName (fmLookup "name" fm)
          , adProvider = fromMaybe "" (fmLookup "provider" fm)
          , adModel = ModelId (fromMaybe "" (fmLookup "model" fm))
          , adSystem = if T.null body then Nothing else Just body
          , adTools = decodeTools fm
          , adGroup = Nothing
          , adRole = Nothing
          , adDescription = Nothing
    , adAllowSpawn = Nothing
          , adCreatedAt = epochZero
          , adUpdatedAt = epochZero
          , adSession = mkSystemSessionId "manual"
          })

decodeProtocolAgentMd :: Text -> Text -> Maybe AgentDef
decodeProtocolAgentMd subDirName content =
  case decodeDoc content of
    (fm, body) ->
      case fmLookup "enabled" fm of
        Just v | T.strip v == "false" -> Nothing
        _ ->
          let idText = fromMaybe subDirName (fmLookup "id" fm >>= validId)
          in case mkAgentDefId idText of
               Left _ -> Nothing
               Right aid -> Just (sanitizeAgentDefFields AgentDef
                 { adId = aid
                 , adName = fromMaybe idText (fmLookup "name" fm)
                 , adProvider = fromMaybe "" (fmLookup "provider" fm)
                 , adModel = ModelId (fromMaybe "" (fmLookup "model" fm))
                 , adSystem = if T.null body then Nothing else Just body
                 , adTools = decodeTools fm
                 , adGroup = Nothing
                 , adRole = fmLookup "role" fm
                 , adDescription = fmLookup "description" fm
    , adAllowSpawn = Nothing
                 , adCreatedAt = epochZero
                 , adUpdatedAt = epochZero
                 , adSession = mkSystemSessionId "manual"
                 })
  where
    validId t = if isValidAgentDefId t then Just t else Nothing

loadProjectAgentDef :: WorkdirFs -> IO (Maybe AgentDef)
loadProjectAgentDef fs = do
  eContent <- wfsReadFile fs =<< rpOrDie "agents.md"
  case eContent of
    Left _        -> pure Nothing
    Right content -> pure (decodeProjectAgentsMd content)

loadProtocolSubAgent :: WorkdirFs -> Text -> IO (Maybe AgentDef)
loadProtocolSubAgent fs subDirName = do
  let rel = "agents/" <> subDirName <> "/agent.md"
  eContent <- wfsReadFile fs =<< rpOrDie rel
  case eContent of
    Left _        -> pure Nothing
    Right content -> pure (decodeProtocolAgentMd subDirName content)

workdirAgentDefBackend :: WorkdirFs -> IO AgentDefBackend
workdirAgentDefBackend fs = pure AgentDefBackend
    { adbRead   = \aid -> do
        defs <- listWorkdirAgentDefs fs
        pure (resolveAgentDefId aid (Map.fromList [(adId d, d) | d <- defs]))
    , adbUpdate = \_ -> pure ()
    , adbList   = listWorkdirAgentDefs fs
    , adbDelete = \_ -> pure ()
    }

resolveAgentDefId :: AgentDefId -> Map.Map AgentDefId AgentDef -> Maybe AgentDef
resolveAgentDefId aid m =
  case Map.lookup aid m of
    Just d  -> Just d
    Nothing ->
      case [ d | (aid', d) <- Map.toList m, bareAgentDefIdText aid' == agentDefIdText aid ] of
        [d] -> Just d
        _   -> Nothing

listWorkdirAgentDefs :: WorkdirFs -> IO [AgentDef]
listWorkdirAgentDefs fs = do
  eSnap <- wfsSnapshot fs
  case eSnap of
    Left _  -> pure []
    Right snap -> listWorkdirAgentDefsSnap snap fs

listWorkdirAgentDefsSnap :: WorkspaceSnapshot -> WorkdirFs -> IO [AgentDef]
listWorkdirAgentDefsSnap snap fs = do
  let repos = snapTopDirs snap
  perRepo <- forM repos $ \repo -> do
    defs <- concat <$> forM workdirAgentDefConventions (\conv -> do
      let convRp = repo <> "/" <> T.pack conv
      if not (snapIsDirectoryAt snap convRp)
        then pure []
        else
          if conv == ".agents"
            then listAgentsDotAgentsSnap snap fs convRp
            else listAgentDefsFsSnap snap fs convRp)
    pure (mapMaybe (prefixWorkdirDef repo) defs)
  let merge m [] = m
      merge m (d:ds) = merge (Map.insertWith (\_new old -> old) (adId d) d m) ds
      merged = merge Map.empty (concat perRepo)
  pure (Map.elems merged)

snapBasename :: Text -> Text
snapBasename = snd . T.breakOnEnd "/"

staticAgentDefBackend :: [AgentDef] -> IO AgentDefBackend
staticAgentDefBackend defs = pure AgentDefBackend
  { adbRead   = \aid -> pure (resolveAgentDefId aid (Map.fromList [(adId d, d) | d <- defs]))
  , adbUpdate = \_ -> pure ()
  , adbList   = pure defs
  , adbDelete = \_ -> pure ()
  }

listAgentsDotAgentsSnap :: WorkspaceSnapshot -> WorkdirFs -> Text -> IO [AgentDef]
listAgentsDotAgentsSnap snap fs anchor
  | snapIsFileAt snap (anchor <> "/agents.md")
      || snapIsDirectoryAt snap (anchor <> "/agents")
  = listProtocolAgentDefsSnap snap fs anchor
  | otherwise = listAgentDefsFsSnap snap fs anchor

listProtocolAgentDefsSnap :: WorkspaceSnapshot -> WorkdirFs -> Text -> IO [AgentDef]
listProtocolAgentDefsSnap snap fs anchor = do
  let anchored = reanchorFs fs anchor
      agentsPath = anchor <> "/agents"
  mProject <- loadProjectAgentDef anchored
  subDefs <-
    if not (snapIsDirectoryAt snap agentsPath)
      then pure []
      else do
        let candidates =
              filter isValidAgentDefId (map snapBasename (snapChildDirsAt snap agentsPath))
        catMaybes <$> mapM (loadProtocolSubAgent anchored) candidates
  pure (sortOn (agentDefIdText . adId) (catMaybes [mProject] <> subDefs))

listAgentDefsFsSnap :: WorkspaceSnapshot -> WorkdirFs -> Text -> IO [AgentDef]
listAgentDefsFsSnap snap fs anchor = do
  let mdFiles = [p | p <- snapChildFilesAt snap anchor, ".md" `T.isSuffixOf` p]
  flatDefs <- forM mdFiles $ \rel -> do
    eContent <- wfsReadFile fs =<< rpOrDie rel
    pure $ case eContent of
      Left _    -> Nothing
      Right txt -> decodeAgentDef txt
  let flatIds = Set.fromList (map (agentDefIdText . adId) (catMaybes flatDefs))
      dirNames =
        [ n | n <- map snapBasename (snapChildDirsAt snap anchor)
            , isValidAgentDefId n, not (Set.member n flatIds) ]
  dirDefs <- forM dirNames $ \n ->
    case mkAgentDefId n of
      Left _   -> pure Nothing
      Right aid -> loadDirAgentDef (reanchorFs fs anchor) aid
  pure (sortOn (agentDefIdText . adId) (catMaybes flatDefs <> catMaybes dirDefs))

prefixWorkdirDef :: Text -> AgentDef -> Maybe AgentDef
prefixWorkdirDef repo d =
  let prefixedIdText = repo <> "--" <> agentDefIdText (adId d)
  in case mkAgentDefId prefixedIdText of
       Left _ -> Nothing
       Right aid ->
         Just (sanitizeAgentDefFields d
           { adId = aid
           , adName = repo <> "/" <> adName d
           })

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
