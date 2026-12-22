{-# LANGUAGE OverloadedStrings #-}
-- | Session lifecycle over the @\<state\>\/sessions@ tree: id minting, creation,
-- atomic persistence (dir 0700, session.json 0600), and listing (newest first,
-- corrupt files skipped). No manifest file — the list is derived by enumerating
-- the directory. 'SessionRuntime' bundles the mutable active-session ref shared
-- between the /session and /model commands and the chat handler.
module Seal.Session.Store
  ( formatSessionId
  , writeJsonFileAtomic
  , newSession
  , newSessionMeta
  , saveSessionMeta
  , saveSessionMetaAt
  , saveChildSessionMeta
  , listSessions
  , listArchivedSessions
  , listChildSessions
  , updateSessionArchived
  , updateSessionMark
  , claimContextTruncationPrompt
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

import Control.Exception (IOException, bracket, try)
import Control.Monad (filterM, forM, forM_, unless, when)
import Data.Aeson (ToJSON, encode)
import Data.Either (fromRight)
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
  , listDirectory, removeFile, renameFile )
import System.FilePath ((</>), takeBaseName, takeDirectory)
import System.IO
  ( hClose, openBinaryTempFile )
import System.Posix.Files (setFileMode)
import System.Posix.IO
  ( OpenFileFlags (creat, exclusive, nofollow), OpenMode (WriteOnly)
  , closeFd, defaultFileFlags, openFd )

import Seal.Agent.Def.Backend (AgentDefBackend (..), workdirAgentDefBackend)
import Seal.Agent.Def.Types (AgentDef (..), AgentDefId (..), agentDefIdText, mkAgentDefId)
import Seal.Config.File (RuntimeConfig (..))
import Seal.Config.Paths
  ( SealPaths, SessionLocation (..), contextTruncationPromptedMarkerIn
  , locateSession, sessionArchivedMarkerPath, sessionDir, sessionMetaPath
  , sessionsRoot )
import Seal.Session.Mark (SessionMark (..), readSessionMark, writeSessionMark)
import Seal.Core.Types (ModelId (..), SessionId, mkSessionId, sessionIdText)
import Seal.Providers.Registry (resolveDefaultModelForName)
import Seal.Config.Machines (MachineName)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Store.Markdown (decodeDoc, fmLookup)
import Seal.Tools.Exec.WorkdirFs (WorkdirFs)
import Seal.Util.StrictIO (decodeFileStrict)

-- | The mutable active-session ref plus the paths the commands need.
data SessionRuntime = SessionRuntime
  { srPaths      :: SealPaths
  , srConfigPath :: FilePath
  , srActive     :: IORef SessionMeta
  }

-- | @YYYYMMDD-HHMMSS-mmm@. Timestamp-leading so a lexicographic sort of ids is
-- chronological; only digits and dashes, so it is a valid 'SessionId'.
formatSessionId :: UTCTime -> Text
formatSessionId t =
  let base   = formatTime defaultTimeLocale "%Y%m%d-%H%M%S" t
      millis = (diffTimeToPicoseconds (utctDayTime t) `div` 1000000000) `mod` 1000
      s      = show millis
      mmm    = replicate (3 - length s) '0' <> s
  in T.pack (base <> "-" <> mmm)

-- | Mint a fresh 'SessionMeta' (id + timestamps) for the given selection,
-- without writing anything to disk. Used by channels that want an
-- in-memory active session without polluting the sessions list — the
-- session is only persisted when the user actually sends a message.
-- | Create a fresh 'SessionMeta'.
--
-- @mMachine@ is the execution machine chosen at session start, recorded here so
-- a resumed session keeps running where its work already is (design §5.1). It is
-- 'Nothing' when the caller has no opinion — in which case @machines.toml@'s
-- default decides at call time, and a session started on a machine whose config
-- later changes is not silently moved: 'Seal.Session.Machine.machineForSession'
-- reports the machine as gone instead.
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

-- | Create a fresh session directory + session.json for the given selection.
newSession
  :: SealPaths -> Text -> Text -> Text -> Maybe AgentDefId -> Maybe MachineName
  -> IO SessionMeta
newSession paths provider model channel mAgent mMachine = do
  meta <- newSessionMeta paths provider model channel mAgent mMachine
  saveSessionMeta paths meta
  pure meta

-- | Persist @session.json@ atomically: dir 0700, write a unique temp file,
-- chmod 0600, rename. The temp file is unique per call (via 'openBinaryTempFile')
-- so concurrent saves from multiple threads (channel loop + gateway API +
-- /model command) don't collide on a shared @.tmp@ path ("resource busy"
-- / "does not exist" rename race). The rename is atomic on POSIX.
-- | Persist a session's @session.json@ to a directory the CALLER resolved.
--
-- Use this when the directory is already known (e.g. a nested session's real
-- home, from 'locateSession'). 'writeMetaFileAtomic' does
-- @createDirectoryIfMissing True dir@ on whatever path it is handed, so passing
-- a path derived from a bare 'SessionId' creates a phantom directory — which is
-- exactly how @state/sessions/<nested-sid>/@ came to exist behind session
-- 20261213-194258-599.
saveSessionMetaAt :: FilePath -> SessionMeta -> IO ()
saveSessionMetaAt dir = writeMetaFileAtomic (dir </> "session.json")

-- | Persist a session's @session.json@, LOCATING its directory first.
--
-- 'sessionDir' is correct only for a top-level session; a nested one lives
-- under an ancestor's @agents/@ tree. This resolves the real directory, so the
-- ~20 existing call sites become correct without changing.
saveSessionMeta :: SealPaths -> SessionMeta -> IO ()
saveSessionMeta paths meta = do
  loc <- locateSession paths (smId meta)
  let dir = case loc of
        Located d -> d
        -- A brand-new session has no directory yet: the formula is right.
        _         -> sessionDir paths (smId meta)
  saveSessionMetaAt dir meta

-- | Persist a child (sub-agent) session's @session.json@ under
-- @sessions\/\<parent\>\/agents\/\<child\>@ atomically. The same
-- durability guarantees as 'saveSessionMeta' (dir 0700, unique temp
-- file, chmod 0600, rename). The child meta is nested one level below
-- the top-level dirs that 'listSessions' scans, so it never appears in
-- the SESSION_MANAGE list.
-- | Persist a child session's @session.json@ given its PARENT's real
-- directory, at @<parentDir>/agents/<child>/session.json@.
--
-- Takes the parent's directory rather than its id deliberately: a
-- 'SessionId' does not determine a session's directory (a nested parent lives
-- under ITS parent's @agents/@ tree, not at @sessions/<parent-sid>/@), so the
-- caller must supply the located path. Passing an id here is what created the
-- phantom directories behind session 20261213-194258-599.
saveChildSessionMeta :: SealPaths -> FilePath -> SessionId -> SessionMeta -> IO ()
saveChildSessionMeta _paths parentDir childSid =
  writeMetaFileAtomic (parentDir </> "agents" </> T.unpack (sessionIdText childSid)
                        </> "session.json")

-- | The shared temp-write-chmod-rename body of 'saveSessionMeta' and
-- 'saveChildSessionMeta': create the containing dir (0700), write a
-- unique temp file, chmod 0600, rename over the destination. The temp
-- file is unique per call (via 'openBinaryTempFile') so concurrent
-- saves don't collide; the rename is atomic on POSIX.
writeMetaFileAtomic :: FilePath -> SessionMeta -> IO ()
writeMetaFileAtomic = writeJsonFileAtomic

-- | Write any JSON value to @path@ with the durability @session.json@ gets:
-- the containing directory created 0700, a unique temp file (never a fixed
-- @path.tmp@, which a hostile writer could pre-plant as a symlink), chmod 0600
-- before the rename, then an atomic rename over the destination.
--
-- Parameterised rather than copied so a new record cannot silently lose one of
-- those three guarantees, which are not visible in the shape of the code.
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

-- | All non-archived sessions, newest 'smLastActive' first. Corrupt/undecodable
-- session.json files are silently skipped (a partial write never breaks the
-- list). A session is archived when an @archived@ marker file exists in its
-- session directory (see 'sessionArchivedMarkerPath'); archived sessions are
-- returned by 'listArchivedSessions' instead.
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
            marker = root </> e </> "archived"
        ok <- doesFileExist mp
        archived <- doesFileExist marker
        if not ok || archived then pure Nothing else decodeFileStrict mp
      pure (sortOn (Down . smLastActive) (catMaybes metas))

-- | All archived sessions (those with an @archived@ marker file), newest
-- 'smLastActive' first. Corrupt/undecodable session.json files are silently
-- skipped. The marker file's presence is the source of truth; a missing
-- session.json with a marker is also skipped (defensive against a stale
-- marker left by an out-of-band delete).
listArchivedSessions :: SealPaths -> IO [SessionMeta]
listArchivedSessions paths = do
  let root = sessionsRoot paths
  exists <- doesDirectoryExist root
  if not exists
    then pure []
    else do
      entries <- listDirectory root
      dirs    <- filterM (doesDirectoryExist . (root </>)) entries
      metas   <- forM dirs $ \e -> do
        let mp = root </> e </> "session.json"
            marker = root </> e </> "archived"
        ok <- doesFileExist mp
        archived <- doesFileExist marker
        if not ok || not archived then pure Nothing else decodeFileStrict mp
      pure (sortOn (Down . smLastActive) (catMaybes metas))

-- | Enumerate all child (sub-agent) sessions across every parent session:
-- @sessions\/\<parent\>\/agents\/\<child\>@. Returns @[(parentSid, childSid)]@
-- for each @agents\/@ subdir whose name parses as a 'SessionId'. Parent dirs
-- without an @agents\/@ subdir are skipped. Order is unspecified (callers
-- sort as needed). A corrupt/invalid child dir name is silently skipped.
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

-- | Set or clear the archived flag on a session by creating/removing the
-- @archived@ marker file. Returns 'False' when the session's @session.json@
-- can't be found (the caller surfaces a 404); 'True' on success. The
-- transcript and session.json are never touched — archiving is a pure UI
-- hint. Idempotent: archiving an already-archived session (or unarchiving a
-- non-archived one) is a no-op success.
updateSessionArchived :: SealPaths -> SessionId -> Bool -> IO Bool
updateSessionArchived paths sid archived = do
  let mp = sessionMetaPath paths sid
      marker = sessionArchivedMarkerPath paths sid
  exists <- doesFileExist mp
  if not exists
    then pure False
    else do
      markerExists <- doesFileExist marker
      if archived
        then unless markerExists (writeFile marker "")
        else when markerExists (removeFile marker)
      pure True

-- | Set or clear a session's mark by writing/removing the @mark@ marker file
-- (see 'Seal.Session.Mark'). Returns 'False' when the session's
-- @session.json@ is not on disk (the caller surfaces a 404); 'True' on
-- success.
--
-- /The meta is never decoded/, so a corrupt @session.json@ cannot block a
-- mark change — the same property 'updateSessionArchived' has. The transcript
-- and @session.json@ are never touched: the mark is a filing hint.
--
-- No lock, and none is needed: this is the only writer of the marker file, so
-- there is no snapshot that could carry a stale value.
updateSessionMark :: SealPaths -> SessionId -> SessionMark -> IO Bool
updateSessionMark paths sid mark = do
  exists <- doesFileExist (sessionMetaPath paths sid)
  if not exists
    then pure False
    else do
      writeSessionMark paths sid mark
      pure True

-- | Claim the once-per-session truncation prompt by creating its marker
-- exclusively. 'True' only for the caller that created it; 'False' when the
-- marker already exists, the session cannot be located (or has no
-- @session.json@), or a synchronous filesystem error occurs. Async exceptions
-- are not caught.
claimContextTruncationPrompt :: SealPaths -> SessionId -> IO Bool
claimContextTruncationPrompt paths sid = do
  mLoc <- locateSession paths sid
  case mLoc of
    Located dir -> do
      let metaPath = dir </> "session.json"
          marker = contextTruncationPromptedMarkerIn dir
      hasMeta <- doesFileExist metaPath
      if not hasMeta
        then pure False
        else do
          r <- try @IOException $
            bracket
              (openFd marker WriteOnly defaultFileFlags
                 { exclusive = True
                 , creat = Just 0o600
                 , nofollow = True
                 })
              closeFd
              (\_ -> pure True)
          pure (fromRight False r)
    _ -> pure False

-- | Bring a session back to @active@ because a person sent it a message.
-- Returns whether anything changed ('True' only when a non-active mark was
-- cleared), so the caller knows whether to open a tab and broadcast.
--
-- The gateway owns the tab and the broadcast: this stays a leaf in the store,
-- with no dependency on 'Seal.Tabs' or the stream broker.
reactivateForMessage :: SealPaths -> SessionId -> IO Bool
reactivateForMessage paths sid = do
  mark <- readSessionMark paths sid
  case mark of
    MarkActive -> pure False
    _ -> do
      writeSessionMark paths sid MarkActive
      pure True

-- | The provider label + model a new session should start with: the configured
-- defaults, falling back to the configured provider's own default model (or
-- Anthropic when no provider is configured).
defaultSessionSelection :: RuntimeConfig -> (Text, Text)
defaultSessionSelection cfg =
  ( provLabel
  , fromMaybe fallbackModel (rcDefaultModel cfg) )
  where
    provLabel = fromMaybe "anthropic" (rcDefaultProvider cfg)
    ModelId fallbackModel = resolveDefaultModelForName cfg provLabel

-- | Resolve the default agent for a new session. Returns 'Nothing' if
-- @default_agent@ is unset, the id fails validation, or the def is not on
-- disk (a warning is emitted in the latter case). Otherwise returns the
-- bound 'AgentDefId' and the def's provider/model overrides (non-empty
-- values that should replace the config defaults).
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

-- | Create a new session from the config defaults, on the @cli@ channel.
-- If @default_agent@ is set and the def exists, its id is persisted in
-- 'smAgent' and its non-empty provider/model override the config defaults
-- (PureClaw @resolveOverride@ precedence: frontmatter > config > default).
initSession
  :: SealPaths -> RuntimeConfig -> AgentDefBackend -> Maybe MachineName
  -> IO SessionMeta
initSession paths cfg backend mMachine = do
  (mAgent, mProv, mModel) <- resolveDefaultAgent backend cfg
  let (cfgProv, cfgModel) = defaultSessionSelection cfg
      provider = fromMaybe cfgProv mProv
      model    = fromMaybe cfgModel mModel
  newSession paths provider model "cli" mAgent mMachine

-- | Build an in-memory 'SessionMeta' from the config defaults, on the @web@
-- channel, WITHOUT persisting to disk. The web gateway uses this so the
-- active-session ref has a valid meta (provider/model fallbacks) without
-- polluting the sessions list. The session is persisted only when the user
-- actually sends the first message (which writes the transcript).
initSessionMeta
  :: SealPaths -> RuntimeConfig -> AgentDefBackend -> Maybe MachineName
  -> IO SessionMeta
initSessionMeta paths cfg backend mMachine = do
  (mAgent, mProv, mModel) <- resolveDefaultAgent backend cfg
  let (cfgProv, cfgModel) = defaultSessionSelection cfg
      provider = fromMaybe cfgProv mProv
      model    = fromMaybe cfgModel mModel
  newSessionMeta paths provider model "web" mAgent mMachine

-- | Update the bound agent for an existing session. Loads the current
-- 'SessionMeta' from disk, replaces 'smAgent' (Nothing when the supplied id
-- is empty/invalid), and persists atomically. Returns 'False' when the
-- session's @session.json@ can't be found or parsed (the caller surfaces a
-- 404/400); 'True' on a successful write.
--
-- /Mutual exclusion/: binding an agent clears any 'smSystemOverride'
-- (one-off uploaded file) — the two are alternative sources of the system
-- prompt, and the backend enforces they never coexist so the UI never
-- shows a stale \"agent X\" label while an uploaded file is actually
-- driving the prompt. The frontend only needs to fire this single PUT.
-- 'smAgentName' is set to the agent's id so the sidebar has a stable
-- display label.
--
-- This is the person's choice, so it marks 'smAgentChosen': a repository
-- cloned later keeps out of it.
updateSessionAgent :: SealPaths -> SessionId -> Maybe AgentDefId -> IO Bool
updateSessionAgent = bindSessionAgent True

-- | Bind (or clear) the session's agent. The flag says whether this is the
-- person's own choice ('smAgentChosen'); a binding Seal makes by itself
-- (the cloned repository's agent) leaves the session's mark as it was.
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
          -- Clear the override + set the display name when binding an
          -- agent; clear both when clearing the agent.
          let bound = case mAgent of
                Just aid -> meta { smAgent = mAgent
                                 , smSystemOverride = Nothing
                                 , smAgentName = Just (agentDefIdText aid) }
                Nothing  -> meta { smAgent = Nothing, smAgentName = Nothing }
              next = bound { smAgentChosen = chosen || smAgentChosen meta }
          saveSessionMeta paths next
          pure True

-- | Update (or clear) the ad-hoc system prompt override for a session.
-- 'Nothing' clears the override (fall back to the bound agent's
-- 'adSystem'); 'Just t' sets it so 'plainTurn' uses @t@ verbatim as the
-- system prompt. Returns 'False' when the session's @session.json@ can't
-- be found or parsed; 'True' on a successful write.
--
-- The display label is resolved in this order:
-- 1. The @id@ field in the file's TOML frontmatter (when parseable).
-- 2. The caller-supplied @mFallbackName@ (e.g. the uploaded filename).
-- 3. 'Nothing' — no label.
--
-- /Mutual exclusion/: setting an override clears 'smAgent' so the session
-- doesn't display a stale agent label in the UI while an uploaded file is
-- actually driving the prompt. Clearing the override leaves 'smAgent'
-- untouched (the caller can re-bind an agent in a follow-up PUT if
-- desired). The frontend only needs to fire this single PUT.
updateSessionSystemOverride
  :: SealPaths
  -> SessionId
  -> Maybe Text          -- ^ the file content (Nothing = clear)
  -> Maybe Text          -- ^ fallback display label (e.g. filename) when no frontmatter id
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
                  -- Clearing: leave smAgentName untouched (the follow-up
                  -- updateSessionAgent from the Remove button will reset
                  -- it to the default agent's id).
                  meta { smSystemOverride = Nothing }
          saveSessionMeta paths next
          pure True

-- | Update (or clear) the user-set display description for a session.
-- 'Nothing' clears it (the UI then falls back to the auto-summary /
-- first-message snippet / agent name); 'Just t' sets it (a blank or
-- all-whitespace string is normalized to 'Nothing' so the caller can pass
-- the raw input). Returns 'False' when the session's @session.json@ can't
-- be found or parsed; 'True' on a successful write. Only touches
-- 'smDescription' — all other fields (agent binding, override, etc.) are
-- preserved.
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

-- | Record the repo URL cloned into a session's workdir via @SETUP_REPO@.
-- Called after a successful clone (both the agent-invoked opcode path and
-- the web @POST /api/sessions/:id/setup-repo@ endpoint, which dispatches
-- through the same 'callDispatcher'). 'Nothing' or an empty/whitespace
-- URL clears the field. Returns 'False' when the session's
-- @session.json@ cannot be found or parsed; 'True' on a successful write.
-- Only touches 'smRepoUrl' and 'smRepoBranch' — all other fields are
-- preserved. Written together (one read + one atomic save) so the pair can
-- never disagree: the branch is a property of *that* clone.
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

-- | Set (or clear) whether the harness injects its own front matter into
-- the session's system prompt. 'True' injects the static guidance blocks,
-- the auto-loaded @seal-usage@ skill, the codegraph skill, and the
-- available-skills / available-agents catalogs; 'False' leaves the system
-- prompt as the selected agent's prompt and nothing else. Returns 'False'
-- when the session's @session.json@ can't be found or parsed; 'True' on a
-- successful write. Only touches 'smSealFrontMatter' — all other fields
-- (agent binding, override, description) are preserved.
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

-- | Parse the @id@ field from an uploaded agent file's TOML frontmatter.
-- Returns 'Nothing' when the file has no frontmatter or no @id@ key.
parseAgentFileId :: Text -> Maybe Text
parseAgentFileId content =
  let (fm, _body) = decodeDoc content
  in case fmLookup "id" fm of
       Just t | not (T.null (T.strip t)) -> Just (T.strip t)
       _                                 -> Nothing

-- | After a successful SETUP_REPO, rebind the session's 'smAgent' to the
-- cloned repo's project-level @.agents\/agents.md@ def (id
-- @\<repo\>--agents-md@) when the repo ships one. This makes the repo's
-- project instructions the effective system prompt on the next turn,
-- superseding the @default_agent@ stamped at session creation.
--
-- The discovery runs over the 'WorkdirFs' handle (the single
-- 'mkSessionExec'-constructed chokepoint), so the behavior is identical
-- for @mode=local@ and @mode=remote@ — the workdir is scanned through the
-- same handle in both arms, never via direct filesystem access.
--
-- /The person's choice wins/: a session whose agent the person chose
-- ('smAgentChosen' — an agent, none at all, or a one-off agent file) is
-- never rebound. The bind itself does not count as a choice.
--
-- /Idempotence / non-clobber/: the bind is skipped when the session's
-- current 'smAgent' is already a repo-prefixed def (its id text contains
-- the @"--"@ repo-prefix separator). So a user who has explicitly picked a
-- repo agent (or another repo's agent) via the dropdown is left alone on a
-- re-clone / subsequent SETUP_REPO. A session still on its creation-time
-- @default_agent@ (e.g. @zoe@, which has no @"--"@) is rebound to the
-- repo's @agents-md@; a session with no bound agent ('Nothing') is also
-- rebound. Missing @session.json@, no @.agents\/agents.md@ in the workdir,
-- or a discovery error → no-op (fail-closed, never throws).
--
-- /The model follows the agent/: when the bind happens and the person did
-- not choose the session's model ('smModelChosen'), the session takes the
-- provider and model the agents.md names, provided it names both and the
-- provider is one of @usable@ (set up now). Otherwise the session keeps the
-- model it was started on.
autoBindRepoAgent :: [Text] -> WorkdirFs -> SealPaths -> SessionId -> IO ()
autoBindRepoAgent usable wfs paths sid = do
  backend <- workdirAgentDefBackend wfs
  defs <- adbList backend
  autoBindRepoAgentWith usable defs paths sid

-- | 'autoBindRepoAgent' over PRE-COMPUTED defs — the turn engine calls this
-- with the discovery cache's scan result so no extra scan is issued.
-- @usable@ names the providers that are set up.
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
    -- The repo default is the prefixed agents-md def (e.g.
    -- @my-repo--agents-md@). The prefix varies per repo, so match by the
    -- @"--agents-md"@ suffix (same rule as 'handleSessionAgents' in the
    -- gateway). Returns the first match (alphabetical repo order, matching
    -- 'listWorkdirAgentDefs' determinism).
    agentsMdDef ds =
      case [ d | d <- ds, "--agents-md" `T.isSuffixOf` agentDefIdText (adId d) ] of
        (d:_) -> Just d
        []    -> Nothing
    -- The provider and model the agent names, when it names both and the
    -- provider is set up.
    agentModel d =
      let prov = T.strip (adProvider d)
          ModelId model = adModel d
      in if T.null prov || T.null (T.strip model) || prov `notElem` usable
           then Nothing
           else Just (prov, T.strip model)
    -- A def is repo-prefixed when its id text contains the @"--"@ separator
    -- ('prefixWorkdirDef' uses @"--"@ between the repo dir name and the
    -- def id). User-store ids never contain @"--"@ (they're single-segment
    -- ids). This is a deliberate superset: any repo-prefixed binding counts
    -- as "user already chose a repo agent" so we don't clobber it.
    alreadyRepoBound Nothing = False
    alreadyRepoBound (Just aid) = "--" `T.isInfixOf` agentDefIdText aid
