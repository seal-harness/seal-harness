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
  , sessionMarkPath
  , sessionOwnTitlePath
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

data SealPaths = SealPaths
  { spHome   :: FilePath
  , spConfig :: FilePath
  , spState  :: FilePath
  , spKeys   :: FilePath
  , spCache  :: FilePath
  } deriving stock (Eq, Show)

resolveSealHome :: IO FilePath
resolveSealHome = do
  mEnv <- lookupEnv "SEAL_HOME"
  case mEnv of
    Just h  -> pure h
    Nothing -> do
      home <- getHomeDirectory
      pure (home </> ".seal")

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

ensureSealDirs :: SealPaths -> IO ()
ensureSealDirs paths = do
  createDirectoryIfMissing True (spConfig paths)
  createDirectoryIfMissing True (spState  paths)
  createDirectoryIfMissing True (spCache  paths)
  createDirectoryIfMissing True (auditDir  paths)
  createDirectoryIfMissing True (spKeys   paths)
  createDirectoryIfMissing True (takeDirectory (vaultFilePath paths))
  createDirectoryIfMissing True (sshAgentsDir paths)
  setFileMode (spKeys paths) 0o700

configFilePath :: SealPaths -> FilePath
configFilePath paths = spConfig paths </> "config.toml"

vaultFilePath :: SealPaths -> FilePath
vaultFilePath paths = spConfig paths </> "vault" </> "vault.age"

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

execKnownHostsPath :: SealPaths -> FilePath
execKnownHostsPath paths = spHome paths </> "exec-known-hosts"

machineKeysDir :: SealPaths -> FilePath
machineKeysDir paths = spKeys paths </> "machines"

credentialsFilePath :: SealPaths -> FilePath
credentialsFilePath paths = spHome paths </> "credentials.toml"

auditDir :: SealPaths -> FilePath
auditDir paths = spHome paths </> "audit"

enrollmentGrantPath :: SealPaths -> FilePath
enrollmentGrantPath paths = spState paths </> "enrollment-grant.json"

enrollmentClaimPath :: SealPaths -> T.Text -> FilePath
enrollmentClaimPath paths grantId =
  spState paths </> ("enrollment-grant.claimed-" <> T.unpack grantId)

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

reposFilePath :: SealPaths -> FilePath
reposFilePath paths = spConfig paths </> "repos.toml"

repoCloneStateDir :: SealPaths -> FilePath
repoCloneStateDir paths = spState paths </> "repos"

repoKeysDir :: SealPaths -> FilePath
repoKeysDir paths = repoCloneStateDir paths </> "keys"

sshAgentsDir :: SealPaths -> FilePath
sshAgentsDir paths = repoCloneStateDir paths </> "ssh-agents"

tlsCertPath :: SealPaths -> FilePath
tlsCertPath paths = spKeys paths </> "tls" </> "cert.pem"

tlsKeyPath :: SealPaths -> FilePath
tlsKeyPath paths = spKeys paths </> "tls" </> "key.pem"

sessionsRoot :: SealPaths -> FilePath
sessionsRoot paths = spState paths </> "sessions"

sessionDir :: SealPaths -> SessionId -> FilePath
sessionDir paths sid = sessionsRoot paths </> T.unpack (sessionIdText sid)

sessionMetaPath :: SealPaths -> SessionId -> FilePath
sessionMetaPath paths sid = sessionDir paths sid </> "session.json"

sessionMarkPath :: SealPaths -> SessionId -> FilePath
sessionMarkPath paths sid = sessionDir paths sid </> "mark"

sessionOwnTitlePath :: SealPaths -> SessionId -> FilePath
sessionOwnTitlePath paths sid
  | isValidSessionId (sessionIdText sid) =
      sessionDir paths sid </> "own-title"
  | otherwise =
      error ("sessionOwnTitlePath: invalid session id: " <> T.unpack (sessionIdText sid))

sessionTranscriptPath :: SealPaths -> SessionId -> FilePath
sessionTranscriptPath paths sid = sessionDir paths sid </> "transcript.jsonl"

sessionConversationPath :: SealPaths -> SessionId -> FilePath
sessionConversationPath paths sid = sessionDir paths sid </> "conversation.jsonl"

sessionEntriesPath :: SealPaths -> SessionId -> FilePath
sessionEntriesPath paths sid = sessionDir paths sid </> "entries.jsonl"

sessionConversationIndexPath :: SealPaths -> SessionId -> FilePath
sessionConversationIndexPath paths sid = sessionDir paths sid </> "conversation.idx"

sessionRequestsPath :: SealPaths -> SessionId -> FilePath
sessionRequestsPath paths sid = sessionDir paths sid </> "requests.jsonl"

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

tabListPath :: SealPaths -> FilePath
tabListPath paths = spState paths </> "tabs.json"

cursorMapPath :: SealPaths -> FilePath
cursorMapPath paths = spState paths </> "cursors.json"

watchMapPath :: SealPaths -> FilePath
watchMapPath paths = spState paths </> "watch_state.json"
agentSessionDir :: SealPaths -> SessionId -> SessionId -> FilePath
agentSessionDir paths parentSid childSid =
  sessionDir paths parentSid </> "agents" </> T.unpack (sessionIdText childSid)

data SessionLocation
  = Located FilePath
  | NotFound
  | LookupFailed Text
  deriving stock (Eq, Show)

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

locateSession :: SealPaths -> SessionId -> IO SessionLocation
locateSession paths sid = do
  let root = sessionsRoot paths
      sidText = T.unpack (sessionIdText sid)
  rootExists <- doesDirectoryExist root
  if not rootExists
    then pure (LookupFailed (T.pack ("sessions root does not exist: " <> root)))
    else do
      top <- check (sessionDir paths sid)
      case top of
        Just d  -> pure (Located d)
        Nothing -> do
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

    searchLevels root sidText = tryAll
      where
        tryAll [] = pure Nothing
        tryAll (t : ts) = do
          let ag = root </> t </> "agents"
          l1 <- check (ag </> sidText)
          case l1 of
            Just d  -> pure (Just d)
            Nothing -> do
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
  { stfLegacy       :: !FilePath
  , stfConversation :: !FilePath
  , stfEntries      :: !FilePath
  , stfIndex        :: !FilePath
  } deriving stock (Eq, Show)

sessionTranscriptDir :: SealPaths -> SessionId -> IO SessionTranscriptFiles
sessionTranscriptDir paths sid = do
  dir <- sessionReadDir paths sid
  pure SessionTranscriptFiles
    { stfLegacy       = dir </> "transcript.jsonl"
    , stfConversation = dir </> "conversation.jsonl"
    , stfEntries      = dir </> "entries.jsonl"
    , stfIndex        = dir </> "conversation.idx"
    }

workdirsRoot :: SealPaths -> FilePath
workdirsRoot paths = spCache paths </> "workdirs"

sessionWorkdir :: SealPaths -> SessionId -> FilePath
sessionWorkdir paths sid
  | isValidSessionId (sessionIdText sid) =
      workdirsRoot paths </> T.unpack (sessionIdText sid)
  | otherwise =
      error ("sessionWorkdir: invalid session id: " <> T.unpack (sessionIdText sid))

