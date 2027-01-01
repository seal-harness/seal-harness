{-# LANGUAGE OverloadedStrings #-}
module Seal.Session.AgentMetaCache
  ( AgentMetaOutcome (..)
  , MetaCacheEnv (..)
  , agentMetaCacheDir
  , agentMetaCacheKeepN
  , agentMetaCacheKey
  , agentMetaMaxFileSize
  , agentMetaTransferArgv
  , agentMetaProbeCmd
  , buildRoutingWorkdirFs
  , ensureAgentMetaSnapshot
  , gcAgentMetaCache
  , parseGitConfigUrl
  , parseProbeHash
  , probeRepoUrlCmd
  , rsyncArgv
  , rsyncRshString
  , rsyncTransferIO
  , sanitizeSnapshot
  ) where

import Control.Exception (IOException, try)
import Data.Either (fromRight)
import Data.Maybe (isNothing)
import Data.List (sortOn)
import Data.Ord (Down (..))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time.Clock (getCurrentTime, UTCTime)
import Data.Time.Format (defaultTimeLocale, formatTime)

import System.Directory
  ( createDirectoryIfMissing, doesFileExist, getModificationTime
  , listDirectory, removeDirectoryRecursive, removeFile, renameDirectory
  )
import System.FilePath ((</>))
import System.Posix.Files
  ( getSymbolicLinkStatus, isDirectory, isRegularFile, isSymbolicLink
  , setFileMode
  )
import System.Exit (ExitCode (..))
import System.Process
  ( CreateProcess (..), StdStream (..), proc, waitForProcess )

import Katip qualified as K

import Seal.Config.Paths (SealPaths (..))
import Control.Monad (forM, when)

import Seal.Logging.Global (globalLogIO)
import Seal.Security.Crypto (sha256Hash)
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Tools.Args (mkShellCommand)
import Seal.Tools.Exec.Proc (readBoundedMaybe, withManagedProcess)
import Seal.Tools.Exec.Remote (RemoteRunner (..), runRemoteShell)
import Seal.Tools.Exec.Types
  ( ExecError (..), RemotePath, SshConfig (..), authOptions, getRemotePath
  , getSshHost, getSshUser, keyFilePath, mkRemotePath
  )
import Seal.Tools.Exec.WorkdirFs
  ( WorkdirFs (..), WorkdirFsErr (..), mkLocalWorkdirFs
  )

amcLog :: Text -> IO ()
amcLog msg = globalLogIO K.DebugS (K.ls ("[agent-meta] " <> msg))

agentMetaProbeCmd :: FilePath -> Text
agentMetaProbeCmd repoDir =
  "cd " <> shellQuoteDir (T.pack repoDir)
  <> " && tar -cf - .agents 2>/dev/null | sha256sum"

shellQuoteDir :: Text -> Text
shellQuoteDir t = "'" <> T.concatMap q t <> "'"
  where
    q :: Char -> Text
    q '\'' = "'\\''"
    q c    = T.singleton c

parseProbeHash :: Text -> Maybe Text
parseProbeHash out =
  case filter (not . T.null) (T.words out) of
    (hex : _)
      | T.length hex == 64
          && T.all (`elem` ("0123456789abcdefABCDEF" :: String)) hex
      -> Just (T.toLower hex)
    _ -> Nothing

agentMetaCacheKey :: Text -> Text -> Text
agentMetaCacheKey normalizedUrl contentHash =
  hexOf normalizedUrl <> "-" <> hexOf contentHash
  where
    hexOf :: Text -> Text
    hexOf = T.toLower . TE.decodeUtf8 . sha256Hash . TE.encodeUtf8

sanitizeSnapshot :: FilePath -> IO ()
sanitizeSnapshot = go
  where
    go dir = do
      setFileMode dir 0o700
      names <- listDirectory dir
      mapM_ (handleEntry dir) names
    handleEntry parent name = do
      let path = parent </> name
      st <- getSymbolicLinkStatus path
      if isSymbolicLink st
        then ignoreIO (removeFile path)
        else if isDirectory st
          then go path
          else if isRegularFile st
            then setFileMode path 0o600
            else ignoreIO (removeFile path)
    ignoreIO :: IO () -> IO ()
    ignoreIO action = do
      _ <- try @IOException action
      pure ()

agentMetaMaxFileSize :: Int
agentMetaMaxFileSize = 1024 * 1024

rsyncRshString :: SshConfig -> String
rsyncRshString cfg =
  unwords
    ( [ "ssh"
      , "-o", shq "StrictHostKeyChecking=yes"
      , "-o", shq ("UserKnownHostsFile=" <> scKnownHosts cfg)
      ]
        <> authArgs
        <> portArgs
        <> identityArgs
    )
  where
    shq :: String -> String
    shq s = "'" <> concatMap esc s <> "'"
    esc :: Char -> String
    esc '\'' = "'\\''"
    esc c    = [c]
    portArgs = case scPort cfg of
      22 -> []
      p  -> ["-p", show p]
    authArgs = concatMap (\(k, v) -> ["-o", shq (k <> "=" <> v)])
                         (authOptions (scKey cfg))
    identityArgs = case keyFilePath (scKey cfg) of
      Nothing -> []
      Just f  -> [ "-i", shq f
                 , "-o", shq "IdentitiesOnly=yes"
                 , "-o", shq "IdentityAgent=none"
                 ]

rsyncArgv :: SshConfig -> FilePath -> FilePath -> [String]
rsyncArgv cfg srcAbs destDir =
  [ "rsync"
  , "-r"
  , "--max-size=" <> show agentMetaMaxFileSize
  , "-e", rsyncRshString cfg
  , T.unpack (getSshUser (scUser cfg)) <> "@" <> T.unpack (getSshHost (scHost cfg))
      <> ":" <> srcAbs
  , destDir ++ "/"
  ]

agentsSrcPath :: FilePath -> FilePath
agentsSrcPath repoDir = repoDir </> ".agents/"

agentMetaTransferArgv :: SshConfig -> FilePath -> FilePath -> [String]
agentMetaTransferArgv cfg repoDir = rsyncArgv cfg (agentsSrcPath repoDir)

data AgentMetaOutcome
  = MetaSnapshot FilePath
  | MetaFallback
  deriving stock (Eq, Show)

ensureAgentMetaSnapshot
  :: RemoteRunner
  -> SshConfig
  -> FilePath
  -> Text
  -> FilePath
  -> ([String] -> FilePath -> IO (Either ExecError ()))
  -> IO AgentMetaOutcome
ensureAgentMetaSnapshot runner cfg cacheRoot normalizedUrl repoDir runTransfer = do
  r <- try @IOException $ do
    mHash <- runProbe
    case mHash of
      Nothing -> pure MetaFallback
      Just contentHash -> do
        let entry = cacheRoot </> T.unpack (agentMetaCacheKey normalizedUrl contentHash)
        hit <- doesFileExist (entry </> metaFileName)
        if hit
          then do
            amcLog ("snapshot: cache HIT " <> T.pack entry)
            pure (MetaSnapshot entry)
          else do
            amcLog ("snapshot: cache MISS, transferring " <> T.pack entry)
            transferAndPublish entry contentHash
  pure (fromRight MetaFallback r)
  where
    runProbe = case mkShellCommand (agentMetaProbeCmd repoDir) of
      Left _    -> pure Nothing
      Right cmd -> do
        eRes <- runRemoteShell Nothing runner cfg cmd
        let mh = either (const Nothing) parseProbeHash eRes
        when (isNothing mh) $
          amcLog ("snapshot: content-hash probe failed for " <> T.pack repoDir
                  <> " raw=" <> either (T.pack . show) id eRes)
        pure mh

    transferAndPublish entry contentHash = do
      createDirectoryIfMissing True cacheRoot
      let tmp = entry ++ ".tmp"
      -- A stale .tmp from a crashed prior attempt must not survive.
      _ <- try @IOException (removeDirectoryRecursive tmp)
      createDirectoryIfMissing True tmp
      xfer <- runTransfer (agentMetaTransferArgv cfg repoDir tmp) tmp
      case xfer of
        Left _ -> do
          amcLog ("snapshot: rsync failed for " <> T.pack repoDir
                  <> " — see [agent-meta rsync] line above if present")
          _ <- try @IOException (removeDirectoryRecursive tmp)
          pure MetaFallback
        Right () -> do
          sanitizeSnapshot tmp
          writeMeta tmp contentHash
          published <- publish entry tmp
          pure (MetaSnapshot published)

    writeMeta dir contentHash = do
      now <- getCurrentTime
      let metaPath = dir </> metaFileName
      writeFile metaPath (metaJson repoDir contentHash now)
      setFileMode metaPath 0o600

    publish entry tmp = do
      exists <- doesFileExist (entry </> metaFileName)
      if exists
        then do removeDirectoryRecursive tmp; pure entry
        else do renameDirectory tmp entry; pure entry

metaFileName :: FilePath
metaFileName = "seal-meta.json"

metaJson :: FilePath -> Text -> UTCTime -> String
metaJson repoDir contentHash now =
  "{\"repo_dir\":" <> show repoDir
  <> ",\"content_hash\":" <> show (T.unpack contentHash)
  <> ",\"synced_at\":" <> show (formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%SZ" now)
  <> "}"

agentMetaCacheDir :: SealPaths -> FilePath
agentMetaCacheDir paths = spState paths </> "repos" </> "agent-meta-cache"

agentMetaCacheKeepN :: Int
agentMetaCacheKeepN = 20

data MetaCacheEnv = MetaCacheEnv
  { mceRunner       :: RemoteRunner
  , mceSshCfg       :: SshConfig
  , mceCacheRoot    :: FilePath
  , mceRunTransfer  :: [String] -> FilePath -> IO (Either ExecError ())
  }

probeRepoUrlCmd :: FilePath -> Text
probeRepoUrlCmd repoDir =
  "cd " <> shellQuoteDir (T.pack repoDir)
  <> " && git config --get remote.origin.url"

parseGitConfigUrl :: Text -> Maybe Text
parseGitConfigUrl out =
  case lines (T.unpack out) of
    [l] -> let t = T.strip (T.pack l)
           in if T.null t then Nothing else Just t
    _   -> Nothing

metaReadCeilingBytes :: Int
metaReadCeilingBytes = 131072

buildRoutingWorkdirFs
  :: MetaCacheEnv
  -> WorkdirFs
  -> Text
  -> [Text]
  -> IO WorkdirFs
buildRoutingWorkdirFs env underlying wsRootAbs topDirs = do
  amcLog ("routing: session-workdir=" <> wsRootAbs
          <> " candidates=" <> T.pack (show topDirs))
  routes <- concat <$> mapM routeOne topDirs
  if null routes
    then amcLog "routing: no routes established (all repos fell back)"
    else amcLog ("routing: " <> T.pack (show (map fst routes)))
  pure (applyRoutes routes underlying)
  where
    routeOne topDir = do
      let repoDirAbs = T.unpack wsRootAbs </> T.unpack topDir
      mUrl <- probeUrl repoDirAbs
      case mUrl of
        Nothing -> do
          amcLog ("routing: url probe failed for " <> topDir
                  <> " — falling back to legacy reads")
          pure []
        Just url -> do
          amcLog ("routing: url=" <> url <> " repo=" <> T.pack repoDirAbs)
          outcome <- ensureAgentMetaSnapshot (mceRunner env) (mceSshCfg env)
                       (mceCacheRoot env) url repoDirAbs (mceRunTransfer env)
          case outcome of
            MetaSnapshot dir -> do
              amcLog ("routing: snapshot OK for " <> T.pack repoDirAbs)
              pure [(topDir <> "/.agents", dir)]
            MetaFallback -> do
              amcLog ("routing: snapshot failed for " <> T.pack repoDirAbs
                      <> " — falling back to legacy reads")
              pure []
    probeUrl rd = case mkShellCommand (probeRepoUrlCmd rd) of
      Left _    -> pure Nothing
      Right cmd -> do
        eRes <- runRemoteShell Nothing (mceRunner env) (mceSshCfg env) cmd
        pure $ either (const Nothing) parseGitConfigUrl eRes

applyRoutes :: [(Text, FilePath)] -> WorkdirFs -> WorkdirFs
applyRoutes [] fs = fs
applyRoutes routes fs = fs
  { wfsReadFile           = \rp ->
      route rp (wfsReadFile fs) serveRead
  , wfsDoesFileExist      = \rp ->
      route rp (wfsDoesFileExist fs) (existsIn wfsDoesFileExist)
  , wfsDoesDirectoryExist = \rp ->
      route rp (wfsDoesDirectoryExist fs) (existsIn wfsDoesDirectoryExist)
  , wfsListDirectory      = \rp ->
      route rp (wfsListDirectory fs) serveList
  }
  where
    route
      :: RemotePath
      -> (RemotePath -> IO a)
      -> (FilePath -> Text -> IO a)
      -> IO a
    route rp onRemote onLocal =
      case matchRoute (getRemotePath rp) of
        Nothing          -> onRemote rp
        Just (root, rel) -> onLocal root rel
    matchRoute t = foldr
      (\(prefix, root) acc ->
        if t == prefix
          then Just (root, ".")
          else if (prefix <> "/") `T.isPrefixOf` t
            then Just (root, T.drop (T.length prefix + 1) t)
            else acc)
      Nothing routes
    localFs root = mkLocalWorkdirFs (WorkspaceRoot root) metaReadCeilingBytes
    toRp :: Text -> Either WorkdirFsErr RemotePath
    toRp rel = either (const (Left WfsNotFound)) Right (mkRemotePath rel)

    serveRead root rel =
      case toRp rel of
        Left e    -> pure (Left e)
        Right rp  -> wfsReadFile (localFs root) rp
    existsIn
      :: (WorkdirFs -> RemotePath -> IO Bool)
      -> FilePath -> Text -> IO Bool
    existsIn sel root rel =
      case toRp rel of
        Left _   -> pure False
        Right rp -> sel (localFs root) rp
    serveList root rel =
      case toRp rel of
        Left e    -> pure (Left e)
        Right rp  -> wfsListDirectory (localFs root) rp

gcAgentMetaCache :: FilePath -> Int -> IO ()
gcAgentMetaCache root keepN = do
  _ <- try @IOException $ do
    names <- listDirectory root
    dated <- forM names $ \n -> do
      let p = root </> n
      mTime <- try @IOException (getModificationTime p)
      pure (either (const []) (\t -> [(t, p)]) mTime)
    let sorted = sortOn (Down . fst) (concat dated)
        stale  = drop keepN sorted
    mapM_ (removeDirectoryRecursive . snd) stale
  pure ()

rsyncTransferIO :: SshConfig -> [String] -> FilePath -> IO (Either ExecError ())
rsyncTransferIO cfg argv _destTmp = case argv of
  []                -> pure (Left ExecRemoteUnreachable)
  (prog : progArgs) ->
    let cp = (proc prog progArgs)
               { std_in = NoStream, std_out = CreatePipe, std_err = CreatePipe
               , create_group = True
               }
    in runManagedRsync cfg cp

runManagedRsync :: SshConfig -> CreateProcess -> IO (Either ExecError ())
runManagedRsync cfg cp = do
  res <- try @IOException $
    withManagedProcess cp $ \ph _mIn mOut mErr -> do
      out <- readBoundedMaybe mOut agentMetaMaxFileSize
      err <- readBoundedMaybe mErr agentMetaMaxFileSize
      ec  <- waitForProcess ph
      pure (ec, out, err)
  case res of
    Left _ioErr -> pure (Left ExecRemoteUnreachable)
    Right (ExitSuccess, _, _) -> pure (Right ())
    Right (ExitFailure _n, _, err) -> do
      globalLogIO K.DebugS (K.ls (T.pack
        ("[agent-meta rsync] failed: " <> T.unpack (T.strip (T.takeEnd 400 err))
         <> " host=" <> show (getSshHost (scHost cfg)))))
      pure (Left ExecRemoteUnreachable)
