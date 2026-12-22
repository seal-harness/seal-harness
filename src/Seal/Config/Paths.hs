{-# LANGUAGE DerivingStrategies #-}
module Seal.Config.Paths
  ( SealPaths (..)
  , resolveSealHome
  , getSealPaths
  , ensureSealDirs
  , configFilePath
  , vaultFilePath
  , securityFilePath
  , credentialsFilePath
  , auditDir
  , enrollmentGrantPath
  , enrollmentClaimPath
  , enrollmentTokenPath
  , serveLockPath
  , reposFilePath
  , repoCloneStateDir
  , repoKeysDir
  , sshAgentsDir
  , tlsCertPath
  , tlsKeyPath
  , sessionsRoot
  , sessionDir
  , sessionMetaPath
  , sessionArchivedMarkerPath
  , sessionMarkPath
  , contextTruncationPromptedMarkerIn
  , sessionContextTruncationPromptedPath
  , machinesFilePath
  , execKnownHostsPath
  , machineKeysDir
  , sessionTranscriptPath
  , sessionConversationPath
  , sessionConversationIndexPath
  , sessionEntriesPath
  , sessionRequestsPath
  , sessionResponsesPath
  , sessionLogPath
  , agentSessionDir
  , resolveChildSessionPath
  , sessionReadDir
  , SessionTranscriptFiles (..)
  , sessionTranscriptDir
  , SessionLocation (..)
  , locateSession
  , isUnderRoot
  , workdirsRoot
  , sessionWorkdir
  , tabListPath
  , watchMapPath
  , cursorMapPath
  ) where

import System.Directory
  ( canonicalizePath, createDirectoryIfMissing, doesDirectoryExist
  , doesFileExist, getHomeDirectory, listDirectory )
import System.Environment (lookupEnv)
import System.FilePath (splitDirectories, (</>), takeDirectory)
import System.Posix.Files (setFileMode)

import Control.Exception (try)
import Control.Monad (filterM, forM)
import Data.Either (fromRight)
import Data.List (isPrefixOf)
import Data.Maybe (catMaybes, listToMaybe)
import Data.Text (Text)

import Data.Text qualified as T

import Seal.Core.Types (SessionId, sessionIdText, isValidSessionId, mkSessionId)

-- | All paths derived from the seal home directory.
--
-- * 'spConfig' — version-controllable config tree; ordinary directory
-- * 'spState'  — mutable runtime state; ordinary directory
-- * 'spKeys'   — key material; created mode 0700, never version-controlled
data SealPaths = SealPaths
  { spHome   :: FilePath   -- ^ @SEAL_HOME@ env var or @~\/.seal@
  , spConfig :: FilePath   -- ^ @\<home\>\/config@
  , spState  :: FilePath   -- ^ @\<home\>\/state@
  , spKeys   :: FilePath   -- ^ @\<home\>\/keys@
  , spCache  :: FilePath   -- ^ @\<home\>\/cache@ (per-session workdirs)
  } deriving stock (Eq, Show)

-- | Resolve the seal home directory.
--
-- Returns the value of @SEAL_HOME@ when the variable is set; otherwise
-- returns @~\/.seal@ via 'getHomeDirectory'.
resolveSealHome :: IO FilePath
resolveSealHome = do
  mEnv <- lookupEnv "SEAL_HOME"
  case mEnv of
    Just h  -> pure h
    Nothing -> do
      home <- getHomeDirectory
      pure (home </> ".seal")

-- | Compute all sub-paths under the seal home directory without touching
-- the filesystem.
getSealPaths :: IO SealPaths
getSealPaths = do
  home <- resolveSealHome
  pure SealPaths
    { spHome   = home
    , spConfig = home </> "config"
    , spState  = home </> "state"
    , spKeys   = home </> "keys"
    , spCache  = home </> "cache"
    }

-- | Create the seal directory tree, setting restrictive permissions on the
-- keys directory.
--
-- * @config\/@ and @state\/@ are created with default (umask-governed) mode.
-- * @keys\/@ is created and then explicitly set to mode @0700@.
--
-- Calling this function when the directories already exist is safe
-- ('createDirectoryIfMissing' is idempotent; 'setFileMode' is idempotent).
ensureSealDirs :: SealPaths -> IO ()
ensureSealDirs paths = do
  createDirectoryIfMissing True (spConfig paths)
  createDirectoryIfMissing True (spState  paths)
  createDirectoryIfMissing True (spCache  paths)
  createDirectoryIfMissing True (auditDir  paths)
  createDirectoryIfMissing True (spKeys   paths)
  -- The vault lives in a subdirectory of config/ ('vaultFilePath'); create it
  -- so the atomic vault write has an existing parent for its .tmp file.
  createDirectoryIfMissing True (takeDirectory (vaultFilePath paths))
  -- The persistent ssh-agent registry lives in a subdirectory of state/repos;
  -- create it so the registry file has an existing parent (#88).
  createDirectoryIfMissing True (sshAgentsDir paths)
  setFileMode (spKeys paths) 0o700

-- | Absolute path to the TOML config file: @\<config\>\/config.toml@.
configFilePath :: SealPaths -> FilePath
configFilePath paths = spConfig paths </> "config.toml"

-- | Absolute path to the encrypted vault file:
-- @\<config\>\/vault\/vault.age@.
vaultFilePath :: SealPaths -> FilePath
vaultFilePath paths = spConfig paths </> "vault" </> "vault.age"

-- | Absolute path to the security config file: @\<home\>\/security.toml@.
-- This is a SIBLING of @config\/@ (NOT inside it) so the git-versioned config
-- repo cannot resurrect a lower-security version (design V8). The file holds
-- the boot-only, agent-immutable 'SecurityConfig' (untrusted_execution +
-- vault settings). Mode 0600, owned by the harness user.
securityFilePath :: SealPaths -> FilePath
securityFilePath paths = spHome paths </> "security.toml"

-- | Absolute path to the gateway-owned credential store:
-- @\<home\>\/credentials.toml@.
--
-- A sibling of @security.toml@ (not under @config\/@) for the same reason:
-- the git-versioned @config\/@ tree must not be able to resurrect a stale
-- credential or a stale credential count. The file is created @0600@ and is
-- written only by 'Seal.Config.Credentials'. No opcode may read or write it —
-- it is agent-immutable security state, like everything else in
-- @~\/.seal\/@.

-- | Absolute path to the execution-machine registry:
-- @\<home\>\/machines.toml@.
--
-- A sibling of @security.toml@ (NOT under @config\/@) for the same reason: the
-- git-versioned @config\/@ tree must not be able to resurrect a stale machine
-- list. Created @0600@ and written only by boot seeding, migration and the
-- human-driven @seal machine@ command. No opcode may read or write it.
machinesFilePath :: SealPaths -> FilePath
machinesFilePath paths = spHome paths </> "machines.toml"

-- | The single harness-owned SSH host-key pin file, shared by every execution
-- machine: @\<home\>\/exec-known-hosts@.
--
-- One file rather than one per machine. @ssh@ keys @known_hosts@ entries by
-- hostname (or @[host]:port@) and, with @StrictHostKeyChecking=yes@, consults
-- only the matching entry — so per-host isolation is enforced by ssh, not by
-- splitting files. Deriving the path here (rather than letting an operator
-- supply it) also removes a shell-interpolation surface: no config value can
-- point the pin file at a workspace path.
execKnownHostsPath :: SealPaths -> FilePath
execKnownHostsPath paths = spHome paths </> "exec-known-hosts"

-- | The directory holding machine keys Seal generated itself:
-- @\<home\>\/keys\/machines@.
--
-- Under 'spKeys' so it inherits the @0700@ that 'ensureSealDirs' sets, and under
-- Seal's own tree so that "may Seal delete this keyfile?" is a prefix test on a
-- path it owns rather than a judgement about a path the operator named. A
-- user-supplied key is never inside this directory, so machine deletion can
-- never remove one.
machineKeysDir :: SealPaths -> FilePath
machineKeysDir paths = spKeys paths </> "machines"

credentialsFilePath :: SealPaths -> FilePath
credentialsFilePath paths = spHome paths </> "credentials.toml"

-- | The audit log directory: @\<home\>\/audit@. Holds monthly-rotated,
-- append-only audit log files (@audit-YYYY-MM.log@) for trusted mutating
-- opcodes. A sibling of @config\/@ and @state\/@ (not under @config\/@ so
-- the config git repo cannot audit-log its own commits).
auditDir :: SealPaths -> FilePath
auditDir paths = spHome paths </> "audit"

-- | Path to the outstanding enrollment grant: @\<state\>\/enrollment-grant.json@.
--
-- Under @state\/@ because it is ephemeral: the grant is authority with a
-- minutes-scale lifetime, and nothing needs it after it is consumed. Deleting
-- the whole @state\/@ directory loses at most the current enrollment, which is
-- what @--cancel@ does on purpose.
enrollmentGrantPath :: SealPaths -> FilePath
enrollmentGrantPath paths = spState paths </> "enrollment-grant.json"

-- | Path to the exclusive claim marker for one grant:
-- @\<state\>\/enrollment-grant.claimed-\<grant-id\>@.
--
-- The claim is created @O_CREAT|O_EXCL@: the /create/ result decides which
-- ceremony wins, so two verifies cannot both redeem one grant (design §7.3).
enrollmentClaimPath :: SealPaths -> T.Text -> FilePath
enrollmentClaimPath paths grantId =
  spState paths </> ("enrollment-grant.claimed-" <> T.unpack grantId)

-- | Path to the plaintext enrollment token:
-- @\<state\>\/enrollment-token@.
--
-- Written only when @seal access-control enroll@ (or the boot banner) runs with
-- stderr not a TTY, so a daemon operator is never left holding a token that was
-- printed into a log. Mode @0600@; reaped on @--cancel@, on the next mint and at
-- boot.
enrollmentTokenPath :: SealPaths -> FilePath
enrollmentTokenPath paths = spState paths </> "enrollment-token"

-- | Path to the daemon liveness lock: @\<state\>\/serve.lock@.
--
-- @seal serve@ holds an advisory write lock on this file for its whole
-- lifetime, and the commands that must not race a live daemon (@disable@,
-- @reset@, @migrate-credentials@) probe it. The lock lives in the kernel, so a
-- crashed daemon releases it: the file's existence says nothing, only a
-- successful lock acquisition does.
serveLockPath :: SealPaths -> FilePath
serveLockPath paths = spState paths </> "serve.lock"

-- | Absolute path to the source-control repo registry TOML file:
-- @\<config\>\/repos.toml@.
reposFilePath :: SealPaths -> FilePath
reposFilePath paths = spConfig paths </> "repos.toml"

-- | Private state dir for clone-time temp files (GIT_ASKPASS helper scripts,
-- deploy-key keyfiles, managed known_hosts). Security invariants: created
-- mode @0700@, never under @\/tmp@ (so secrets never touch a world-writable
-- temp dir), never version-controlled (so secret bytes never land in git).
repoCloneStateDir :: SealPaths -> FilePath
repoCloneStateDir paths = spState paths </> "repos"

-- | The harness-private dir holding the encrypted deploy-key keyfiles (rev 3
-- of the design: the encrypted keyfile stays on the harness disk as
-- ciphertext; the passphrase lives in the vault; @ssh-add@ decrypts the
-- keyfile into agent memory at git-op time using the passphrase piped to its
-- stdin). Path: @\<state\>\/repos\/keys@. Created mode @0700@ by the caller
-- (the @ssh-keygen@ invocation in W5 creates it on first key generation).
-- The encrypted keyfile is the per-repo artifact named by 'repoIdText'.
repoKeysDir :: SealPaths -> FilePath
repoKeysDir paths = repoCloneStateDir paths </> "keys"

-- | The directory holding the persistent ssh-agent registry file:
-- @\<state\>\/repos\/ssh-agents@. The registry (@registry.json@) records the
-- @SSH_AUTH_SOCK@ \/ @SSH_AGENT_PID@ of each repo's agent so they survive
-- @seal serve@ restarts (#88). Created mode @0700@ by 'ensureSealDirs'
-- (the socket paths are not secrets but shouldn't be world-readable).
sshAgentsDir :: SealPaths -> FilePath
sshAgentsDir paths = repoCloneStateDir paths </> "ssh-agents"

-- | Default gateway TLS certificate, under the 0700 key directory.
--
-- Defaulting the pair is what lets @[gateway] tls = true@ be the whole
-- configuration; an operator with a real certificate overrides both paths.
tlsCertPath :: SealPaths -> FilePath
tlsCertPath paths = spKeys paths </> "tls" </> "cert.pem"

-- | Default gateway TLS private key. Written 0600 when generated.
tlsKeyPath :: SealPaths -> FilePath
tlsKeyPath paths = spKeys paths </> "tls" </> "key.pem"

-- | Root directory holding one subdirectory per session: @\<state\>\/sessions@.
sessionsRoot :: SealPaths -> FilePath
sessionsRoot paths = spState paths </> "sessions"

-- | Directory for one session: @\<state\>\/sessions\/\<id\>@.
sessionDir :: SealPaths -> SessionId -> FilePath
sessionDir paths sid = sessionsRoot paths </> T.unpack (sessionIdText sid)

-- | The session's metadata file: @\<sessionDir\>\/session.json@.
sessionMetaPath :: SealPaths -> SessionId -> FilePath
sessionMetaPath paths sid = sessionDir paths sid </> "session.json"

-- | The session's archived marker: @\<sessionDir\>\/archived@. An empty file
-- whose presence marks the session as archived (a UI hint — the transcript
-- and session.json stay on disk). Absent = not archived.
sessionArchivedMarkerPath :: SealPaths -> SessionId -> FilePath
sessionArchivedMarkerPath paths sid = sessionDir paths sid </> "archived"

-- | The session's mark marker: @\<sessionDir\>\/mark@. Holds one of
-- @on_hold@, @done@ or @abandoned@; absent means @active@ (the session has
-- never been marked). Beside 'sessionArchivedMarkerPath' and used the same
-- way — a UI hint, so the transcript and @session.json@ stay untouched.
sessionMarkPath :: SealPaths -> SessionId -> FilePath
sessionMarkPath paths sid = sessionDir paths sid </> "mark"

-- | The once-per-session truncation-prompt marker in a given session
-- directory: @\<sessionDir\>\/context-truncation-prompted@. Presence means
-- the person has already been asked (or the ask was claimed before showing).
-- The claim uses the located session directory; tests/fixtures use
-- 'sessionContextTruncationPromptedPath'.
contextTruncationPromptedMarkerIn :: FilePath -> FilePath
contextTruncationPromptedMarkerIn dir = dir </> "context-truncation-prompted"

-- | Top-level convenience for the truncation-prompt marker path.
sessionContextTruncationPromptedPath :: SealPaths -> SessionId -> FilePath
sessionContextTruncationPromptedPath paths sid =
  contextTruncationPromptedMarkerIn (sessionDir paths sid)

-- | The session's transcript: @\<sessionDir\>\/transcript.jsonl@.
sessionTranscriptPath :: SealPaths -> SessionId -> FilePath
sessionTranscriptPath paths sid = sessionDir paths sid </> "transcript.jsonl"

-- | The session's conversation file (new indexed transcript format): @\<sessionDir\>\/conversation.jsonl@.
sessionConversationPath :: SealPaths -> SessionId -> FilePath
sessionConversationPath paths sid = sessionDir paths sid </> "conversation.jsonl"

-- | The session's entry log (new indexed transcript format): @\<sessionDir\>\/entries.jsonl@.
sessionEntriesPath :: SealPaths -> SessionId -> FilePath
sessionEntriesPath paths sid = sessionDir paths sid </> "entries.jsonl"

-- | The session's conversation index file: @\<sessionDir\>\/conversation.idx@.
-- A binary file of contiguous little-endian 'Word64' values storing the byte
-- offset of the start of each line in @conversation.jsonl@. N lines → N+1
-- offsets (offset[0]=0, offset[N]=fileSize). Used by
-- 'Seal.Transcript.ConvIndex' for random-access reads.
sessionConversationIndexPath :: SealPaths -> SessionId -> FilePath
sessionConversationIndexPath paths sid = sessionDir paths sid </> "conversation.idx"

-- | The session's debug requests file: @\<sessionDir\>\/requests.jsonl@. Each
-- line is the complete 'CompletionRequest' JSON exactly as sent to the LLM,
-- including the full @crMessages@ history. Only written when the
-- @debug_session_transcript@ config flag is set.
sessionRequestsPath :: SealPaths -> SessionId -> FilePath
sessionRequestsPath paths sid = sessionDir paths sid </> "requests.jsonl"

-- | The session's debug response log: @\<sessionDir\>\/responses.jsonl@.
-- Each line is a JSON object with the raw 'StreamEvent' values, the
-- 'StreamOutcome', and the aggregated 'CompletionResponse'. Only written
-- when the @debug_model_responses@ config flag is set.
sessionResponsesPath :: SealPaths -> SessionId -> FilePath
sessionResponsesPath paths sid = sessionDir paths sid </> "responses.jsonl"

-- | The session's diagnostic log: @\<sessionDir\>\/seal.log@. Records turn
-- lifecycle events (start/end/duration) and failures (exceptions, provider
-- errors) that are NOT already captured in @entries.jsonl@ or
-- @conversation.jsonl@. Best-effort: a write error is swallowed (the log
-- must never break the agent loop). Append-only, one line per event, with
-- an ISO-8601 timestamp prefix.
sessionLogPath :: SealPaths -> SessionId -> FilePath
sessionLogPath paths sid = sessionDir paths sid </> "seal.log"

-- | The persisted tab list: @\<state\>\/tabs.json@. Mirrors 'ui_state.json'
-- (the frontend-owned recall file). Written atomically (0600) by
-- 'Seal.Tabs.Persist.saveTabList' on every tab mutation; loaded at boot by
-- 'loadTabList' so the tab list survives a @seal serve@ restart.
tabListPath :: SealPaths -> FilePath
tabListPath paths = spState paths </> "tabs.json"

-- | The persisted cursor map: @\<state\>\/cursors.json@. Maps each
-- conversation ('ConversationKey') to the 'TabRef' it's focused on.
-- Written atomically (0600) by 'Seal.Channels.Cursor.Persist.saveCursorMap'
-- on every cursor mutation; loaded at boot by 'loadCursorMap' so a
-- conversation re-resolves to its prior session (carrying the user's
-- @\/model use@ choice) after a @seal serve@ restart. Without this, the
-- in-memory cursor store is lost on restart and the loop mints a fresh
-- default-model session for every existing conversation.
cursorMapPath :: SealPaths -> FilePath
cursorMapPath paths = spState paths </> "cursors.json"

-- | Directory for a sub-agent's transcript, nested under its parent session:
-- @\<state\>\/sessions\/\<parent-id\>\/agents\/\<child-id\>@. Each forked agent
-- | The persisted watch-state map: @\<state\>\/watch_state.json@. Maps each
-- conversation ('ConversationKey') to whether watch-all-tabs mode is
-- enabled. Written atomically (0600) by
-- 'Seal.Channels.Chat.WatchPersist.saveWatchMap' on every watch-mode
-- mutation; loaded at boot by 'loadWatchMap' so a conversation's watch
-- mode survives a @seal serve@ restart. Without this, the in-memory watch
-- state is lost on restart and every conversation resets to watch-off.
watchMapPath :: SealPaths -> FilePath
watchMapPath paths = spState paths </> "watch_state.json"
-- instance gets its own indexed transcript here so the parent's
-- @conversation.jsonl@ \/ @entries.jsonl@ stay uncontaminated (the two-file
-- format's @erConvLen@ and envelope-delta fold are per-session; mixing a
-- sub-agent's entries into the parent's files would corrupt reconstruction).
-- The Audited log is shared (cross-session and canonical).
agentSessionDir :: SealPaths -> SessionId -> SessionId -> FilePath
agentSessionDir paths parentSid childSid =
  sessionDir paths parentSid </> "agents" </> T.unpack (sessionIdText childSid)

-- | Where a session's files actually live.
--
-- 'sessionDir' assumes a TOP-LEVEL session: @<root>/<sid>@. A nested child
-- lives at @<root>/<ancestor>/agents/[<child>/agents/]<sid>@, which no formula
-- over a bare 'SessionId' can recover. 'locateSession' is the single place that
-- knows the difference, and callers must use it instead of 'sessionDir' when
-- they need a session's real home.
data SessionLocation
  = Located FilePath
    -- ^ The session's own directory, canonical and verified under
    -- 'sessionsRoot'.
  | NotFound
    -- ^ No directory for this id holds a session. The session does not exist.
  | LookupFailed Text
    -- ^ The search itself failed (an I/O error while listing). Distinct from
    -- 'NotFound' because the operator action differs.
  deriving stock (Eq, Show)

-- | Whether @candidate@ resolves to a path inside @root@. Both are
-- canonicalised first, so a symlink pointing out of @root@ is caught. The
-- comparison is component-wise, so @/ws/barbaz@ is correctly rejected as not
-- inside @/ws/bar@. Reused from the idiom in "Seal.Session.Workdir".
isUnderRoot :: FilePath -> FilePath -> IO Bool
isUnderRoot root candidate = do
  eCanon <- tryBoth root candidate
  pure $ case eCanon of
    (Just cRoot, Just cCand) ->
      splitDirectories cRoot `isPrefixOf` splitDirectories cCand
    _ -> False
  where
    tryBoth r c = do
      a <- catchIO (canonicalizePath r)
      b <- catchIO (canonicalizePath c)
      pure (a, b)
    catchIO x = do
      r <- tryIO x
      pure (either (const Nothing) Just r)
    tryIO :: IO a -> IO (Either IOError a)
    tryIO = try

-- | The markers that make a directory a *session* rather than an empty ghost.
-- A directory that is merely present (a @mkdir@'d child dir whose spawn then
-- failed, or the phantom a bare formula invents) holds neither, and must not
-- be mistaken for a session.
hasSessionFiles :: FilePath -> IO Bool
hasSessionFiles dir = do
  meta <- doesFileExist (dir </> "session.json")
  conv <- doesFileExist (dir </> "conversation.jsonl")
  pure (meta || conv)

-- | Locate a session's real directory from its id alone.
--
-- Search order, cheapest first, so the common case is one @stat@:
--
--   1. @<root>/<sid>@ — a top-level session.
--   2. @<root>/<top>/agents/<sid>@ — a level-1 child.
--   3. @<root>/<top>/agents/<mid>/agents/<sid>@ — a level-2 child.
--
-- Three levels because @delegation.max_spawn_depth@ caps the spawn chain at
-- @[1,3]@ and the gate reads the spawning session's depth, so @agents/@ can
-- nest at most three deep.
--
-- Every hit is verified by 'isUnderRoot' before it is returned; a hit that
-- escapes is treated as 'NotFound' (fail-closed). A directory counts as a
-- session only if 'hasSessionFiles' is true, so a bare @mkdir@'d ghost is
-- rejected — that is what makes this correct where a plain
-- @doesDirectoryExist@ is not.
locateSession :: SealPaths -> SessionId -> IO SessionLocation
locateSession paths sid = do
  let root = sessionsRoot paths
      sidText = T.unpack (sessionIdText sid)
  rootExists <- doesDirectoryExist root
  if not rootExists
    then pure (LookupFailed (T.pack ("sessions root does not exist: " <> root)))
    else do
      -- 1. Top-level.
      top <- check (sessionDir paths sid)
      case top of
        Just d  -> pure (Located d)
        Nothing -> do
          -- 2 + 3. Bounded breadth-first over agents/ subtrees.
          eTops <- try (listDirectory root) :: IO (Either IOError [FilePath])
          case eTops of
            Left e -> pure (LookupFailed (T.pack (show e)))
            Right tops -> do
              dirs <- filterM (doesDirectoryExist . (root </>)) tops
              found <- searchLevels root sidText dirs
              case found of
                Just d  -> pure (Located d)
                Nothing -> pure NotFound
  where
    -- A candidate is a session only if it holds session files AND resolves
    -- inside sessionsRoot.
    check dir = do
      isDir <- doesDirectoryExist dir
      if not isDir
        then pure Nothing
        else do
          files <- hasSessionFiles dir
          if not files
            then pure Nothing
            else do
              ok <- isUnderRoot (sessionsRoot paths) dir
              pure (if ok then Just dir else Nothing)

    -- Level 1: <root>/<top>/agents/<sid>. Level 2:
    -- <root>/<top>/agents/<mid>/agents/<sid>. Both are tried for each top-level
    -- ancestor before moving on, so the shallow hit wins.
    searchLevels root sidText = tryAll
      where
        tryAll [] = pure Nothing
        tryAll (t : ts) = do
          let ag = root </> t </> "agents"
          -- Level 1.
          l1 <- check (ag </> sidText)
          case l1 of
            Just d  -> pure (Just d)
            Nothing -> do
              -- Level 2: enumerate this top-level's level-1 children.
              eMids <- try (listDirectory ag) :: IO (Either IOError [FilePath])
              let mids = fromRight [] eMids
              l2 <- firstHit [ ag </> m </> "agents" </> sidText | m <- mids ]
              case l2 of
                Just d  -> pure (Just d)
                Nothing -> tryAll ts
        firstHit [] = pure Nothing
        firstHit (c : cs) = do
          hit <- check c
          case hit of
            Just d  -> pure (Just d)
            Nothing -> firstHit cs

-- | Locate a child session's directory by scanning every parent session's
-- @agents\/@ subtree: @\<state\>\/sessions\/\<parent\>\/agents\/\<sid\>@.
-- Returns the first @parentSid@ whose @agents\/\<sid\>\/conversation.jsonl@
-- exists, paired with the child directory path. Returns 'Nothing' when no
-- parent nests such a child. Used by the session opcodes to make forked
-- sub-agent transcripts visible to SESSION_GET / SESSION_SEARCH / SESSION_LIST.
resolveChildSessionPath :: SealPaths -> SessionId -> IO (Maybe (SessionId, FilePath))
resolveChildSessionPath paths sid = do
  let root = sessionsRoot paths
      sidText = sessionIdText sid
  exists <- doesDirectoryExist root
  if not exists
    then pure Nothing
    else do
      entries <- listDirectory root
      dirs <- filterM (doesDirectoryExist . (root </>)) entries
      matches <- forM dirs $ \e -> do
        let parentDir = root </> e
            agentsDir = parentDir </> "agents"
            childDir = agentsDir </> T.unpack sidText
            convPath = childDir </> "conversation.jsonl"
        agentsOk <- doesDirectoryExist agentsDir
        if not agentsOk
          then pure Nothing
          else do
            convOk <- doesFileExist convPath
            if not convOk
              then pure Nothing
              else case mkSessionId (T.pack e) of
                Left _ -> pure Nothing
                Right parentSid -> pure (Just (parentSid, childDir))
      pure (listToMaybe (catMaybes matches))

-- | Where a session's transcript files live: the directory 'locateSession'
-- resolves for it, falling back to the session's own directory when the
-- session cannot be located.
--
-- This is the single rule the transcript readers share —
-- 'Seal.ISA.Ops.Session', 'Seal.Session.Search' and 'Seal.Gateway.Transcript'
-- all read through here — so the gateway and the opcodes cannot disagree about
-- where a child's transcript is.
--
-- It delegates to 'locateSession' rather than scanning for
-- @conversation.jsonl@ itself, so there is one answer to "where does this
-- session live" in the whole tree, and it is the same one the writers use.
-- 'locateSession' also verifies every hit with 'isUnderRoot', so a symlink
-- cannot redirect a transcript read outside the sessions root.
--
-- The fallback to the session's own directory is what a missing session has
-- always resolved to, and every reader already handles it (it finds no file
-- and reports 'TSMissing'), so a nonexistent or unlocatable session reads as
-- empty rather than erroring.
sessionReadDir :: SealPaths -> SessionId -> IO FilePath
sessionReadDir paths sid = do
  loc <- locateSession paths sid
  pure $ case loc of
    Located dir -> dir
    NotFound    -> sessionDir paths sid
    LookupFailed _ -> sessionDir paths sid

-- | The four transcript files of a session, all resolved from ONE directory.
--
-- The four paths must not disagree about which directory they live in: when
-- the reader derived each from the session id it looked in
-- @sessions\/\<child\>@ for a child that lives under its parent, so a child's
-- transcript read found nothing and its conversation index pointed at the
-- wrong place. One record built from one directory makes that disagreement
-- unrepresentable.
data SessionTranscriptFiles = SessionTranscriptFiles
  { stfLegacy       :: !FilePath  -- ^ @transcript.jsonl@ (the pre-index format)
  , stfConversation :: !FilePath  -- ^ @conversation.jsonl@
  , stfEntries      :: !FilePath  -- ^ @entries.jsonl@
  , stfIndex        :: !FilePath  -- ^ @conversation.idx@
  } deriving stock (Eq, Show)

-- | Resolve a session's transcript files wherever they live.
sessionTranscriptDir :: SealPaths -> SessionId -> IO SessionTranscriptFiles
sessionTranscriptDir paths sid = do
  dir <- sessionReadDir paths sid
  pure SessionTranscriptFiles
    { stfLegacy       = dir </> "transcript.jsonl"
    , stfConversation = dir </> "conversation.jsonl"
    , stfEntries      = dir </> "entries.jsonl"
    , stfIndex        = dir </> "conversation.idx"
    }

-- | Root for per-session working directories: @\<cache\>\/workdirs@.
workdirsRoot :: SealPaths -> FilePath
workdirsRoot paths = spCache paths </> "workdirs"

-- | One session's working directory: @\<cache\>\/workdirs\/\<session-id\>@.
-- Asserts 'isValidSessionId' as defense-in-depth (the constructor is
-- locked down, but this catches any future raw-constructor leak before
-- the path reaches mkdir or rm -rf).
sessionWorkdir :: SealPaths -> SessionId -> FilePath
sessionWorkdir paths sid
  | isValidSessionId (sessionIdText sid) =
      workdirsRoot paths </> T.unpack (sessionIdText sid)
  | otherwise =
      error ("sessionWorkdir: invalid session id: " <> T.unpack (sessionIdText sid))

