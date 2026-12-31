{-# LANGUAGE OverloadedStrings #-}
module Seal.Session.ExecCacheSpec (spec) where

import Data.IORef
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time (UTCTime (..), addUTCTime)
import Data.Time.Calendar (fromGregorian)
import Data.Time.Clock (secondsToDiffTime)
import System.Directory (createDirectoryIfMissing)
import System.IO.Temp (withSystemTempDirectory)
import System.FilePath ((</>), takeDirectory)
import Test.Hspec

import Seal.Agent.Def.Types (AgentDef (..), agentDefIdText)
import Seal.Config.Machines (MachineName, mkMachineName)
import Seal.Config.Paths (SealPaths (..), machinesFilePath)
import Seal.Config.Security
  ( SecurityConfig (..), UntrustedExecFileConfig (..), defaultSecurityConfig )
import Seal.Core.Types (SessionId, mkSystemSessionId, sessionIdText)
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Session.ExecCache
  ( cachedSessionExec, cachedWorkdirScan, invalidateExec
  , invalidateWorkdirScan, newSessionExecCacheWith
  )
import Seal.Session.Workdir (SessionExec (..))
import Seal.Tools.Exec.Remote (RemoteRunner (..))
import Seal.Tools.Exec.Types (ExecError (..), RemotePath, mkRemotePath)
import Seal.Tools.Exec.WorkdirFs
  ( WorkdirFs (..), mkInMemWorkdirFs, StubEntry (..)
  )
import Seal.TestHelpers.FixtureRepo (stubCloneDeps)

spec :: Spec
spec = describe "Seal.Session.ExecCache" $ do

  --------------------------------------------------------------------------
  -- cachedSessionExec (memoized mkSessionExec)
  --------------------------------------------------------------------------

  describe "cachedSessionExec" $ do

    it "builds once: a second call issues no additional SSH calls" $
      withSystemTempDirectory "seal-exec-cache-build-once" $ \tmp -> do
      calls <- newIORef []
      cache <- newSessionExecCacheWith (pure fakeNow)
      deps <- stubCloneDeps
      let paths = tmpPaths tmp
      writeMachinesToml paths "/srv/agent-workspace"
      _ <- cachedSessionExec cache paths remoteSecCfg sidA deps (recordingRunner calls) Nothing Nothing
      n1 <- length <$> readIORef calls
      _ <- cachedSessionExec cache paths remoteSecCfg sidA deps (recordingRunner calls) Nothing Nothing
      n2 <- length <$> readIORef calls
      -- The first build runs the remote mkdir -p bootstrap; the cached hit
      -- must not run anything.
      (n1, n2) `shouldBe` (1 :: Int, 1 :: Int)

    it "rebuilds when the security config fingerprint changes" $
      withSystemTempDirectory "seal-exec-cache-fingerprint" $ \tmp -> do
      calls <- newIORef []
      cache <- newSessionExecCacheWith (pure fakeNow)
      deps <- stubCloneDeps
      let paths = tmpPaths tmp
      writeMachinesToml paths "/srv/agent-workspace"
      _ <- cachedSessionExec cache paths remoteSecCfg sidA deps (recordingRunner calls) Nothing Nothing
      n1 <- length <$> readIORef calls
      -- A machines.toml edit must rebuild: the fingerprint covers the resolved
      -- registry, not just the security flag.
      writeMachinesToml paths "/srv/other-workspace"
      _ <- cachedSessionExec cache paths remoteSecCfg sidA deps (recordingRunner calls) Nothing Nothing
      n2 <- length <$> readIORef calls
      (n1, n2) `shouldBe` (1 :: Int, 2 :: Int)

    it "invalidateExec forces a rebuild on the next call" $
      withSystemTempDirectory "seal-exec-cache-invalidate" $ \tmp -> do
      calls <- newIORef []
      cache <- newSessionExecCacheWith (pure fakeNow)
      deps <- stubCloneDeps
      let paths = tmpPaths tmp
      writeMachinesToml paths "/srv/agent-workspace"
      _ <- cachedSessionExec cache paths remoteSecCfg sidA deps (recordingRunner calls) Nothing Nothing
      invalidateExec cache sidA
      _ <- cachedSessionExec cache paths remoteSecCfg sidA deps (recordingRunner calls) Nothing Nothing
      n <- length <$> readIORef calls
      n `shouldBe` (2 :: Int)

    it "caches per session (different sids do not collide)" $
      withSystemTempDirectory "seal-exec-cache-persid" $ \tmp -> do
      calls <- newIORef []
      cache <- newSessionExecCacheWith (pure fakeNow)
      deps <- stubCloneDeps
      let paths = tmpPaths tmp
      writeMachinesToml paths "/srv/agent-workspace"
      _ <- cachedSessionExec cache paths remoteSecCfg sidA deps (recordingRunner calls) Nothing Nothing
      _ <- cachedSessionExec cache paths remoteSecCfg sidB deps (recordingRunner calls) Nothing Nothing
      n <- length <$> readIORef calls
      n `shouldBe` (2 :: Int)

    it "does not poison the cache with a fail-closed exec" $
      withSystemTempDirectory "seal-exec-cache-failclosed" $ \tmp -> do
      calls <- newIORef []
      cache <- newSessionExecCacheWith (pure fakeNow)
      deps <- stubCloneDeps
      let paths = tmpPaths tmp
          -- No machines.toml AND local execution off: nothing to run on, so
          -- the build fail-closes rather than silently running locally.
          brokenCfg = defaultSecurityConfig
            { scUntrustedExec = Just (UntrustedExecFileConfig False False) }
      e1 <- cachedSessionExec cache paths brokenCfg sidA deps (recordingRunner calls) Nothing Nothing
      execRoot e1 `shouldBe` "/nonexistent-workdir-fail-closed"
      -- The failed build was NOT cached; once a machine exists the same session
      -- builds fresh rather than staying poisoned.
      writeMachinesToml paths "/srv/agent-workspace"
      e2 <- cachedSessionExec cache paths remoteSecCfg sidA deps (recordingRunner calls) Nothing Nothing
      execRoot e2 `shouldBe` "/srv/agent-workspace/workdirs/" <> sessionIdText sidA

    -- WU-9: the session's recorded machine must decide which exec is built.
    -- Without this, `smMachine` is a field nothing reads — the exact
    -- "looked done and wasn't" failure the handoff warns about.
    it "builds the exec for the session's RECORDED machine, not the default" $
      withSystemTempDirectory "seal-exec-cache-recorded" $ \tmp -> do
      calls <- newIORef []
      cache <- newSessionExecCacheWith (pure fakeNow)
      deps <- stubCloneDeps
      let paths = tmpPaths tmp
      -- machines.toml names "default" as the default, and "other" as a second
      -- machine with a different workspace.
      writeMachinesTomlWithDefault paths "default"
      appendFile (machinesFilePath paths) (unlines
        [ "[machines.other]"
        , "host = \"other.internal\""
        , "user = \"agent\""
        , "workspace = \"/srv/other-workspace\""
        ])
      e <- cachedSessionExec cache paths remoteSecCfg sidA deps
             (recordingRunner calls) Nothing (Just (machineName "other"))
      execRoot e `shouldBe` "/srv/other-workspace/workdirs/" <> sessionIdText sidA

    it "rebuilds when the session's machine changes" $
      withSystemTempDirectory "seal-exec-cache-machine-change" $ \tmp -> do
      calls <- newIORef []
      cache <- newSessionExecCacheWith (pure fakeNow)
      deps <- stubCloneDeps
      let paths = tmpPaths tmp
      writeMachinesTomlWithDefault paths "default"
      appendFile (machinesFilePath paths) (unlines
        [ "[machines.other]"
        , "host = \"other.internal\""
        , "user = \"agent\""
        , "workspace = \"/srv/other-workspace\""
        ])
      _ <- cachedSessionExec cache paths remoteSecCfg sidA deps
             (recordingRunner calls) Nothing (Just (machineName "default"))
      n1 <- length <$> readIORef calls
      -- Same session, same config, different recorded machine: the cache must
      -- not hand back the previous machine's handles.
      _ <- cachedSessionExec cache paths remoteSecCfg sidA deps
             (recordingRunner calls) Nothing (Just (machineName "other"))
      n2 <- length <$> readIORef calls
      (n1, n2) `shouldBe` (1 :: Int, 2 :: Int)

  --------------------------------------------------------------------------
  -- cachedWorkdirScan (fetch-or-scan agent defs + skills per session)
  --------------------------------------------------------------------------

  describe "cachedWorkdirScan" $ do

    it "scans once within the TTL: second call does not re-run wfsSnapshot" $ do
      snaps <- newIORef (0 :: Int)
      cache <- newSessionExecCacheWith (pure fakeNow)
      let fs = countingFs snaps protocolSeed
      r1@(defs1, skills1) <- cachedWorkdirScan cache sidA fs wsRoot Nothing
      r2 <- cachedWorkdirScan cache sidA fs wsRoot Nothing
      r1 `shouldBe` r2
      map defIdOf defs1 `shouldBe` ["my-repo--agents-md", "my-repo--foo-agent"]
      length skills1 `shouldBe` 0
      readIORef snaps `shouldReturn` 1

    it "re-scans after the TTL elapses (injected clock)" $ do
      nowRef <- newIORef fakeNow
      snaps <- newIORef (0 :: Int)
      cache <- newSessionExecCacheWith (readIORef nowRef)
      let fs = countingFs snaps protocolSeed
      _ <- cachedWorkdirScan cache sidA fs wsRoot Nothing
      modifyIORef' nowRef (addUTCTime 3600)
      _ <- cachedWorkdirScan cache sidA fs wsRoot Nothing
      readIORef snaps `shouldReturn` 2

    it "re-scans when the workspace root changes (config-switch guard)" $ do
      snaps <- newIORef (0 :: Int)
      cache <- newSessionExecCacheWith (pure fakeNow)
      let fs = countingFs snaps protocolSeed
      _ <- cachedWorkdirScan cache sidA fs wsRoot Nothing
      _ <- cachedWorkdirScan cache sidA fs (WorkspaceRoot "/other/workspace") Nothing
      readIORef snaps `shouldReturn` 2

    it "invalidates explicitly (the SETUP_REPO hook)" $ do
      snaps <- newIORef (0 :: Int)
      cache <- newSessionExecCacheWith (pure fakeNow)
      let fs = countingFs snaps protocolSeed
      _ <- cachedWorkdirScan cache sidA fs wsRoot Nothing
      invalidateWorkdirScan cache sidA
      _ <- cachedWorkdirScan cache sidA fs wsRoot Nothing
      readIORef snaps `shouldReturn` 2

    it "caches per session" $ do
      snaps <- newIORef (0 :: Int)
      cache <- newSessionExecCacheWith (pure fakeNow)
      let fs = countingFs snaps protocolSeed
      _ <- cachedWorkdirScan cache sidA fs wsRoot Nothing
      _ <- cachedWorkdirScan cache sidB fs wsRoot Nothing
      readIORef snaps `shouldReturn` 2

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

sidA, sidB :: SessionId
sidA = mkSystemSessionId "cache-a"
sidB = mkSystemSessionId "cache-b"

fakeNow :: UTCTime
fakeNow = UTCTime (fromGregorian 2026 8 22) (secondsToDiffTime (12 * 3600))

wsRoot :: WorkspaceRoot
wsRoot = WorkspaceRoot "/srv/agent-workspace"

-- | The @security.toml@ half: local execution is off, so the resolver must
-- take the machine from @machines.toml@.
remoteSecCfg :: SecurityConfig
remoteSecCfg = defaultSecurityConfig
  { scUntrustedExec = Just (UntrustedExecFileConfig False False) }

-- | Write a @machines.toml@ naming one machine, with the given workspace.
--
-- The exec cache's fingerprint covers this file, so the fixtures have to write
-- it: before this feature the coordinates lived in @security.toml@ and the two
-- configs below differed; now they differ here.
-- | A 'MachineName' for a fixture. `local` is reserved and cannot pass through
-- 'mkMachineName', so fixtures name ordinary machines.
machineName :: Text -> MachineName
machineName t = case mkMachineName t of
  Right n  -> n
  Left why -> error ("ExecCacheSpec.machineName: " <> T.unpack why)

-- | Write a @machines.toml@ naming one machine called @default@, and one called
-- @other@, so a test can distinguish "the default" from "the recorded machine".
writeMachinesTomlWithDefault :: SealPaths -> Text -> IO ()
writeMachinesTomlWithDefault paths defaultName = do
  let path = machinesFilePath paths
  createDirectoryIfMissing True (takeDirectory path)
  TIO.writeFile path (T.unlines
    [ "default = \"" <> defaultName <> "\""
    , "[machines.default]"
    , "host = \"exec.internal\""
    , "user = \"agent\""
    , "workspace = \"/srv/agent-workspace\""
    ])

writeMachinesToml :: SealPaths -> Text -> IO ()
writeMachinesToml paths workspace = do
  let path = machinesFilePath paths
  createDirectoryIfMissing True (takeDirectory path)
  TIO.writeFile path (T.unlines
    [ "default = \"builder\""
    , "[machines.builder]"
    , "host = \"exec.internal\""
    , "user = \"agent\""
    , "workspace = \"" <> workspace <> "\""
    ])

-- | A 'RemoteRunner' that records every invocation's argv and always
-- returns empty stdout (enough for the mkdir -p workdir bootstrap).
recordingRunner :: IORef [[String]] -> RemoteRunner
recordingRunner ref = RemoteRunner
  { runRemote      = \_sink argv -> record argv >> pure (Right "")
  , runRemoteStdin = \_sink argv _ -> record argv >> pure (Right "")
  , runRemoteStdinEnv = \_sink _env argv _ -> record argv >> pure (Right "")
  , runRemoteEnv   = \_sink _ argv -> record argv >> pure (Right "")
  , runRemoteStream = \argv _ -> record argv >> pure (Left ExecRemoteUnreachable)
  , runRemoteBytes = \argv -> record argv >> pure (Right ("", False))
  }
  where
    record argv = modifyIORef' ref (++ [argv])

-- | Extract the workspace-root text from a built 'SessionExec'.
execRoot :: SessionExec -> Text
execRoot e = case seWorkspaceRoot e of
  WorkspaceRoot p -> T.pack p

tmpPaths :: FilePath -> SealPaths
tmpPaths tmp = SealPaths
  { spHome = tmp </> "home", spConfig = tmp </> "config"
  , spState = tmp </> "state", spKeys = tmp </> "keys", spCache = tmp </> "cache" }

-- | Wrap a stub 'WorkdirFs' so every actual 'wfsSnapshot' scan increments
-- the counter.
countingFs :: IORef Int -> Map.Map RemotePath StubEntry -> WorkdirFs
countingFs ref seed =
  let base = mkInMemWorkdirFs seed
  in base { wfsSnapshot = do
              r <- wfsSnapshot base
              modifyIORef' ref (+ 1)
              pure r }

protocolSeed :: Map.Map RemotePath StubEntry
protocolSeed = Map.fromList
  [ (rp ".", Directory ["my-repo"])
  , (rp "my-repo", Directory [".agents"])
  , (rp "my-repo/.agents", Directory ["agents.md", "agents"])
  , (rp "my-repo/.agents/agents.md"
    , FileContent "---\nkind: agents\n---\n# Project\nDo good work.\n")
  , (rp "my-repo/.agents/agents", Directory ["foo-agent"])
  , (rp "my-repo/.agents/agents/foo-agent", Directory ["agent.md"])
  , (rp "my-repo/.agents/agents/foo-agent/agent.md"
    , FileContent "---\nname: Foo Agent\nprovider: ollama\n---\nYou are foo.\n")
  ]

defIdOf :: AgentDef -> Text
defIdOf = agentDefIdText . adId

rp :: Text -> RemotePath
rp t = case mkRemotePath t of
  Right r  -> r
  Left err -> error ("ExecCacheSpec.rp: bad path: " <> T.unpack err <> ": " <> T.unpack t)
