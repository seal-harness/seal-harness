{-# LANGUAGE OverloadedStrings #-}
module Seal.Session.Store
  ( formatSessionId
  , writeJsonFileAtomic
  , newSession
  , newSessionMeta
  , saveSessionMeta
  , saveSessionMetaAt
  , saveChildSessionMeta
  , listSessions
  , listChildSessions
  , updateSessionMark
  , reactivateForMessage
  , defaultSessionSelection
  , resolveDefaultAgent
  , initSession
  , initSessionMeta
  , updateSessionAgent
  , updateSessionSystemOverride
  , updateSessionDescription
  , updateSessionRepo
  , updateSessionSealFrontMatter
  , autoBindRepoAgent
  , autoBindRepoAgentWith
  , SessionRuntime (..)
  ) where

import Control.Monad (filterM, forM, forM_, when)
import Data.Aeson (ToJSON, encode)
import Data.ByteString.Lazy qualified as BL
import Data.IORef (IORef)
import Data.List (sortOn)
import Control.Applicative ((<|>))
import Data.Maybe (catMaybes, fromMaybe)
import Data.Ord (Down (..))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time
  ( UTCTime (..), defaultTimeLocale, diffTimeToPicoseconds, formatTime, getCurrentTime )
import System.Directory
  ( createDirectoryIfMissing, doesDirectoryExist, doesFileExist
  , listDirectory, renameFile )
import System.FilePath ((</>), takeBaseName, takeDirectory)
import System.IO
  ( hClose, openBinaryTempFile )
import System.Posix.Files (setFileMode)

import Seal.Agent.Def.Backend (AgentDefBackend (..), workdirAgentDefBackend)
import Seal.Agent.Def.Types (AgentDef (..), AgentDefId (..), agentDefIdText, mkAgentDefId)
import Seal.Config.File (RuntimeConfig (..))
import Seal.Config.Paths
  ( SealPaths, SessionLocation (..)
  , locateSession, sessionDir, sessionMetaPath
  , sessionsRoot )
import Seal.Session.Mark (SessionMark (..), readSessionMark, writeSessionMark)
import Seal.Core.Types (ModelId (..), SessionId, mkSessionId, sessionIdText)
import Seal.Providers.Registry (resolveDefaultModelForName)
import Seal.Config.Machines (MachineName)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Store.Markdown (decodeDoc, fmLookup)
import Seal.Tools.Exec.WorkdirFs (WorkdirFs)
import Seal.Util.StrictIO (decodeFileStrict)

data SessionRuntime = SessionRuntime
  { srPaths      :: SealPaths
  , srConfigPath :: FilePath
  , srActive     :: IORef SessionMeta
  }

formatSessionId :: UTCTime -> Text
formatSessionId t =
  let base   = formatTime defaultTimeLocale "%Y%m%d-%H%M%S" t
      millis = (diffTimeToPicoseconds (utctDayTime t) `div` 1000000000) `mod` 1000
      s      = show millis
      mmm    = replicate (3 - length s) '0' <> s
  in T.pack (base <> "-" <> mmm)

newSessionMeta
  :: SealPaths -> Text -> Text -> Text -> Maybe AgentDefId -> Maybe MachineName
  -> IO SessionMeta
newSessionMeta _paths provider model channel mAgent mMachine = do
  now <- getCurrentTime
  sid <- case mkSessionId (formatSessionId now) of
    Right s -> pure s
    Left e  -> ioError (userError ("session id generation failed: " <> T.unpack e))
  pure SessionMeta
    { smId = sid, smProvider = provider, smModel = model
    , smChannel = channel, smParent = Nothing, smAgent = mAgent
    , smSystemOverride = Nothing, smAgentName = Nothing
    , smDescription = Nothing
    , smSealFrontMatter = True
    , smRepoUrl = Nothing
    , smMachine = mMachine
    , smRepoBranch = Nothing
    , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
    , smCreatedAt = now, smLastActive = now }

newSession
  :: SealPaths -> Text -> Text -> Text -> Maybe AgentDefId -> Maybe MachineName
  -> IO SessionMeta
newSession paths provider model channel mAgent mMachine = do
  meta <- newSessionMeta paths provider model channel mAgent mMachine
  saveSessionMeta paths meta
  pure meta

saveSessionMetaAt :: FilePath -> SessionMeta -> IO ()
saveSessionMetaAt dir = writeMetaFileAtomic (dir </> "session.json")

saveSessionMeta :: SealPaths -> SessionMeta -> IO ()
saveSessionMeta paths meta = do
  loc <- locateSession paths (smId meta)
  let dir = case loc of
        Located d -> d
        _         -> sessionDir paths (smId meta)
  saveSessionMetaAt dir meta

saveChildSessionMeta :: SealPaths -> FilePath -> SessionId -> SessionMeta -> IO ()
saveChildSessionMeta _paths parentDir childSid =
  writeMetaFileAtomic (parentDir </> "agents" </> T.unpack (sessionIdText childSid)
                        </> "session.json")

writeMetaFileAtomic :: FilePath -> SessionMeta -> IO ()
writeMetaFileAtomic = writeJsonFileAtomic

writeJsonFileAtomic :: ToJSON a => FilePath -> a -> IO ()
writeJsonFileAtomic path value = do
  let dir = takeDirectory path
  createDirectoryIfMissing True dir
  setFileMode dir 0o700
  (tmp, h) <- openBinaryTempFile dir (takeBaseName path <> ".tmp")
  BL.hPut h (encode value)
  hClose h
  setFileMode tmp 0o600
  renameFile tmp path

listSessions :: SealPaths -> IO [SessionMeta]
listSessions paths = do
  let root = sessionsRoot paths
  exists <- doesDirectoryExist root
  if not exists
    then pure []
    else do
      entries <- listDirectory root
      dirs    <- filterM (doesDirectoryExist . (root </>)) entries
      metas   <- forM dirs $ \e -> do
        let mp = root </> e </> "session.json"
        ok <- doesFileExist mp
        if not ok then pure Nothing else decodeFileStrict mp
      pure (sortOn (Down . smLastActive) (catMaybes metas))

listChildSessions :: SealPaths -> IO [(SessionId, SessionId)]
listChildSessions paths = do
  let root = sessionsRoot paths
  exists <- doesDirectoryExist root
  if not exists
    then pure []
    else do
      entries <- listDirectory root
      dirs <- filterM (doesDirectoryExist . (root </>)) entries
      children <- forM dirs $ \e -> do
        case mkSessionId (T.pack e) of
          Left _ -> pure []
          Right parentSid -> do
            let agentsDir = root </> e </> "agents"
            agentsOk <- doesDirectoryExist agentsDir
            if not agentsOk
              then pure []
              else do
                childEntries <- listDirectory agentsDir
                childDirs <- filterM (doesDirectoryExist . (agentsDir </>)) childEntries
                pure
                  [ (parentSid, childSid)
                  | ce <- childDirs
                  , Right childSid <- [mkSessionId (T.pack ce)]
                  ]
      pure (concat children)

updateSessionMark :: SealPaths -> SessionId -> SessionMark -> IO Bool
updateSessionMark paths sid mark = do
  exists <- doesFileExist (sessionMetaPath paths sid)
  if not exists
    then pure False
    else do
      writeSessionMark paths sid mark
      pure True

reactivateForMessage :: SealPaths -> SessionId -> IO Bool
reactivateForMessage paths sid = do
  mark <- readSessionMark paths sid
  case mark of
    MarkActive -> pure False
    _ -> do
      writeSessionMark paths sid MarkActive
      pure True

defaultSessionSelection :: RuntimeConfig -> (Text, Text)
defaultSessionSelection cfg =
  ( provLabel
  , fromMaybe fallbackModel (rcDefaultModel cfg) )
  where
    provLabel = fromMaybe "anthropic" (rcDefaultProvider cfg)
    ModelId fallbackModel = resolveDefaultModelForName cfg provLabel

resolveDefaultAgent
  :: AgentDefBackend -> RuntimeConfig -> IO (Maybe AgentDefId, Maybe Text, Maybe Text)
resolveDefaultAgent backend cfg =
  case rcDefaultAgent cfg of
    Nothing -> pure (Nothing, Nothing, Nothing)
    Just raw ->
      case mkAgentDefId raw of
        Left _ -> do
          putStrLn ("warning: default_agent " <> T.unpack raw <> " is not a valid id; proceeding without one")
          pure (Nothing, Nothing, Nothing)
        Right aid -> do
          mDef <- adbRead backend aid
          case mDef of
            Nothing -> do
              putStrLn ("warning: default agent " <> T.unpack raw <> " not found; proceeding without one")
              pure (Nothing, Nothing, Nothing)
            Just d  -> pure (Just aid, override (adProvider d), overrideModel (adModel d))
  where
    override t = if T.null t then Nothing else Just t
    overrideModel (ModelId m) = if T.null m then Nothing else Just m

initSession
  :: SealPaths -> RuntimeConfig -> AgentDefBackend -> Maybe MachineName
  -> IO SessionMeta
initSession paths cfg backend mMachine = do
  (mAgent, mProv, mModel) <- resolveDefaultAgent backend cfg
  let (cfgProv, cfgModel) = defaultSessionSelection cfg
      provider = fromMaybe cfgProv mProv
      model    = fromMaybe cfgModel mModel
  newSession paths provider model "cli" mAgent mMachine

initSessionMeta
  :: SealPaths -> RuntimeConfig -> AgentDefBackend -> Maybe MachineName
  -> IO SessionMeta
initSessionMeta paths cfg backend mMachine = do
  (mAgent, mProv, mModel) <- resolveDefaultAgent backend cfg
  let (cfgProv, cfgModel) = defaultSessionSelection cfg
      provider = fromMaybe cfgProv mProv
      model    = fromMaybe cfgModel mModel
  newSessionMeta paths provider model "web" mAgent mMachine

updateSessionAgent :: SealPaths -> SessionId -> Maybe AgentDefId -> IO Bool
updateSessionAgent = bindSessionAgent True

bindSessionAgent :: Bool -> SealPaths -> SessionId -> Maybe AgentDefId -> IO Bool
bindSessionAgent chosen paths sid mAgent = do
  let mp = sessionMetaPath paths sid
  exists <- doesFileExist mp
  if not exists
    then pure False
    else do
      mMeta <- decodeFileStrict mp :: IO (Maybe SessionMeta)
      case mMeta of
        Nothing  -> pure False
        Just meta -> do
          let bound = case mAgent of
                Just aid -> meta { smAgent = mAgent
                                 , smSystemOverride = Nothing
                                 , smAgentName = Just (agentDefIdText aid) }
                Nothing  -> meta { smAgent = Nothing, smAgentName = Nothing }
              next = bound { smAgentChosen = chosen || smAgentChosen meta }
          saveSessionMeta paths next
          pure True

updateSessionSystemOverride
  :: SealPaths
  -> SessionId
  -> Maybe Text
  -> Maybe Text
  -> IO Bool
updateSessionSystemOverride paths sid mOverride mFallbackName = do
  let mp = sessionMetaPath paths sid
  exists <- doesFileExist mp
  if not exists
    then pure False
    else do
      mMeta <- decodeFileStrict mp :: IO (Maybe SessionMeta)
      case mMeta of
        Nothing  -> pure False
        Just meta -> do
          let next = case mOverride of
                Just content ->
                  let label = parseAgentFileId content <|> mFallbackName
                  in meta { smSystemOverride = Just content
                          , smAgent = Nothing
                          , smAgentName = label
                          , smAgentChosen = True }
                Nothing ->
                  meta { smSystemOverride = Nothing }
          saveSessionMeta paths next
          pure True

updateSessionDescription :: SealPaths -> SessionId -> Maybe Text -> IO Bool
updateSessionDescription paths sid mDesc = do
  let mp = sessionMetaPath paths sid
  exists <- doesFileExist mp
  if not exists
    then pure False
    else do
      mMeta <- decodeFileStrict mp :: IO (Maybe SessionMeta)
      case mMeta of
        Nothing  -> pure False
        Just meta -> do
          let next = meta { smDescription = normalized }
          saveSessionMeta paths next
          pure True
  where
    normalized = case mDesc of
      Just t
        | not (T.null (T.strip t)) -> Just t
        | otherwise                -> Nothing
      Nothing                      -> Nothing

updateSessionRepo :: SealPaths -> SessionId -> Maybe Text -> Maybe Text -> IO Bool
updateSessionRepo paths sid mUrl mBranch = do
  let mp = sessionMetaPath paths sid
  exists <- doesFileExist mp
  if not exists
    then pure False
    else do
      mMeta <- decodeFileStrict mp :: IO (Maybe SessionMeta)
      case mMeta of
        Nothing  -> pure False
        Just meta -> do
          let next = meta { smRepoUrl = normalized mUrl
                          ,smMachine    = Nothing
                          , smRepoBranch = normalized mBranch }
          saveSessionMeta paths next
          pure True
  where
    normalized x = case x of
      Just t
        | not (T.null (T.strip t)) -> Just t
        | otherwise                -> Nothing
      Nothing                      -> Nothing

updateSessionSealFrontMatter :: SealPaths -> SessionId -> Bool -> IO Bool
updateSessionSealFrontMatter paths sid enabled = do
  let mp = sessionMetaPath paths sid
  exists <- doesFileExist mp
  if not exists
    then pure False
    else do
      mMeta <- decodeFileStrict mp :: IO (Maybe SessionMeta)
      case mMeta of
        Nothing  -> pure False
        Just meta -> do
          let next = meta { smSealFrontMatter = enabled }
          saveSessionMeta paths next
          pure True

parseAgentFileId :: Text -> Maybe Text
parseAgentFileId content =
  let (fm, _body) = decodeDoc content
  in case fmLookup "id" fm of
       Just t | not (T.null (T.strip t)) -> Just (T.strip t)
       _                                 -> Nothing

autoBindRepoAgent :: [Text] -> WorkdirFs -> SealPaths -> SessionId -> IO ()
autoBindRepoAgent usable wfs paths sid = do
  backend <- workdirAgentDefBackend wfs
  defs <- adbList backend
  autoBindRepoAgentWith usable defs paths sid

autoBindRepoAgentWith :: [Text] -> [AgentDef] -> SealPaths -> SessionId -> IO ()
autoBindRepoAgentWith usable defs paths sid =
  case agentsMdDef defs of
    Nothing      -> pure ()
    Just agentsMd -> do
      mMeta <- decodeFileStrict (sessionMetaPath paths sid) :: IO (Maybe SessionMeta)
      case mMeta of
        Nothing -> pure ()
        Just meta
          | smAgentChosen meta -> pure ()
          | alreadyRepoBound (smAgent meta) -> pure ()
          | otherwise -> do
              bound <- bindSessionAgent False paths sid (Just (adId agentsMd))
              when (bound && not (smModelChosen meta)) $
                case agentModel agentsMd of
                  Nothing -> pure ()
                  Just (prov, model) -> do
                    mAfter <- decodeFileStrict (sessionMetaPath paths sid) :: IO (Maybe SessionMeta)
                    forM_ mAfter $ \m ->
                      saveSessionMeta paths m { smProvider = prov, smModel = model }
  where
    agentsMdDef ds =
      case [ d | d <- ds, "--agents-md" `T.isSuffixOf` agentDefIdText (adId d) ] of
        (d:_) -> Just d
        []    -> Nothing
    agentModel d =
      let prov = T.strip (adProvider d)
          ModelId model = adModel d
      in if T.null prov || T.null (T.strip model) || prov `notElem` usable
           then Nothing
           else Just (prov, T.strip model)
    alreadyRepoBound Nothing = False
    alreadyRepoBound (Just aid) = "--" `T.isInfixOf` agentDefIdText aid
