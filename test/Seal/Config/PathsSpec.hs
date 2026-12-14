module Seal.Config.PathsSpec (spec) where

import Control.Exception (bracket)
import Data.Foldable (for_)
import System.Directory
  ( createDirectoryIfMissing, createFileLink, doesDirectoryExist
  , getHomeDirectory )
import System.Environment (lookupEnv, setEnv, unsetEnv)
import System.FilePath ((</>), takeDirectory)
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (fileMode, getFileStatus, intersectFileModes)
import Test.Hspec

import Seal.Config.Paths
  ( SealPaths (..)
  , resolveSealHome, getSealPaths, ensureSealDirs
  , configFilePath, vaultFilePath, securityFilePath, credentialsFilePath
  , enrollmentGrantPath
  , serveLockPath
  , reposFilePath, repoCloneStateDir
  , sessionsRoot, sessionDir, sessionMetaPath, sessionTranscriptPath
  , sessionConversationPath, sessionConversationIndexPath, sessionEntriesPath, sessionRequestsPath
  , sessionLogPath
  , agentSessionDir
  , SessionLocation (..), locateSession, isUnderRoot
  , workdirsRoot, sessionWorkdir
  )
import Seal.Core.Types (SessionId, mkSessionId, sessionIdText)

import Data.Text (pack)
import Data.Text qualified as T
import Data.Either (fromRight)

spec :: Spec
spec = describe "Seal.Config.Paths" $ do

  describe "resolveSealHome" $ do
    it "returns SEAL_HOME when the env var is set" $
      withSystemTempDirectory "seal-home" $ \tmp ->
        withSealHomeEnv tmp $ do
          result <- resolveSealHome
          result `shouldBe` tmp

    it "returns ~/.seal when SEAL_HOME is not set" $
      withoutSealHome $ do
        result   <- resolveSealHome
        expected <- fmap (</> ".seal") getHomeDirectory
        result `shouldBe` expected

  describe "getSealPaths" $ do
    it "derives config, state, keys, and cache sub-paths from home" $
      withSystemTempDirectory "seal-home" $ \tmp ->
        withSealHomeEnv tmp $ do
          paths <- getSealPaths
          spHome   paths `shouldBe` tmp
          spConfig paths `shouldBe` tmp </> "config"
          spState  paths `shouldBe` tmp </> "state"
          spKeys   paths `shouldBe` tmp </> "keys"
          spCache  paths `shouldBe` tmp </> "cache"

  describe "ensureSealDirs" $ do
    it "creates config, state, and cache directories" $
      withSystemTempDirectory "seal-home" $ \tmp ->
        withSealHomeEnv tmp $ do
          paths <- getSealPaths
          ensureSealDirs paths
          doesDirectoryExist (spConfig paths) `shouldReturn` True
          doesDirectoryExist (spState  paths) `shouldReturn` True
          doesDirectoryExist (spCache  paths) `shouldReturn` True

    it "creates the vault's parent directory (so the atomic write succeeds)" $
      withSystemTempDirectory "seal-home" $ \tmp ->
        withSealHomeEnv tmp $ do
          paths <- getSealPaths
          ensureSealDirs paths
          doesDirectoryExist (takeDirectory (vaultFilePath paths))
            `shouldReturn` True

    it "creates keys/ with mode 0700" $
      withSystemTempDirectory "seal-home" $ \tmp ->
        withSealHomeEnv tmp $ do
          paths <- getSealPaths
          ensureSealDirs paths
          st <- getFileStatus (spKeys paths)
          let mode = fileMode st `intersectFileModes` 0o777
          mode `shouldBe` 0o700

    it "is idempotent (calling twice does not throw)" $
      withSystemTempDirectory "seal-home" $ \tmp ->
        withSealHomeEnv tmp $ do
          paths <- getSealPaths
          ensureSealDirs paths
          ensureSealDirs paths
          doesDirectoryExist (spKeys paths) `shouldReturn` True

  describe "path helpers" $ do
    it "configFilePath returns config/config.toml" $
      withSystemTempDirectory "seal-home" $ \tmp ->
        withSealHomeEnv tmp $ do
          paths <- getSealPaths
          configFilePath paths `shouldBe` tmp </> "config" </> "config.toml"

    it "vaultFilePath returns config/vault/vault.age" $
      withSystemTempDirectory "seal-home" $ \tmp ->
        withSealHomeEnv tmp $ do
          paths <- getSealPaths
          vaultFilePath paths `shouldBe` tmp </> "config" </> "vault" </> "vault.age"

    it "securityFilePath returns credentials.toml's sibling security.toml" $
      withSystemTempDirectory "seal-home" $ \tmp ->
        withSealHomeEnv tmp $ do
          paths <- getSealPaths
          securityFilePath paths `shouldBe` tmp </> "security.toml"
          credentialsFilePath paths `shouldBe` tmp </> "credentials.toml"

    it "enrollmentGrantPath lives under state/ (ephemeral, not config)" $
      withSystemTempDirectory "seal-home" $ \tmp ->
        withSealHomeEnv tmp $ do
          paths <- getSealPaths
          enrollmentGrantPath paths `shouldBe` tmp </> "state" </> "enrollment-grant.json"

    it "serveLockPath lives under state/ (per-SEAL_HOME, ephemeral)" $
      withSystemTempDirectory "seal-home" $ \tmp ->
        withSealHomeEnv tmp $ do
          paths <- getSealPaths
          serveLockPath paths `shouldBe` tmp </> "state" </> "serve.lock"

    it "reposFilePath returns config/repos.toml" $
      withSystemTempDirectory "seal-home" $ \tmp ->
        withSealHomeEnv tmp $ do
          paths <- getSealPaths
          reposFilePath paths `shouldBe` tmp </> "config" </> "repos.toml"

    it "repoCloneStateDir returns state/repos" $
      withSystemTempDirectory "seal-home" $ \tmp ->
        withSealHomeEnv tmp $ do
          paths <- getSealPaths
          repoCloneStateDir paths `shouldBe` tmp </> "state" </> "repos"

  describe "session paths" $ do
    it "derives sessions root, dir, meta and transcript paths under state/" $ do
      let paths = SealPaths
            { spHome = "/h", spConfig = "/h/config"
            , spState = "/h/state", spKeys = "/h/keys", spCache = "/h/cache" }
          sid = fromRight (error "Invalid session ID") (mkSessionId (pack "20260701-120000-042"))
      sessionsRoot paths          `shouldBe` "/h/state/sessions"
      sessionDir paths sid        `shouldBe` "/h/state/sessions/20260701-120000-042"
      sessionMetaPath paths sid   `shouldBe` "/h/state/sessions/20260701-120000-042/session.json"
      sessionTranscriptPath paths sid `shouldBe` "/h/state/sessions/20260701-120000-042/transcript.jsonl"
      sessionConversationPath paths sid `shouldBe` "/h/state/sessions/20260701-120000-042/conversation.jsonl"
      sessionConversationIndexPath paths sid `shouldBe` "/h/state/sessions/20260701-120000-042/conversation.idx"
      sessionEntriesPath paths sid    `shouldBe` "/h/state/sessions/20260701-120000-042/entries.jsonl"
      sessionRequestsPath paths sid    `shouldBe` "/h/state/sessions/20260701-120000-042/requests.jsonl"
      sessionLogPath paths sid         `shouldBe` "/h/state/sessions/20260701-120000-042/seal.log"

  describe "agentSessionDir" $ do
    it "nests a sub-agent transcript dir under the parent session dir" $ do
      let paths = SealPaths
            { spHome = "/h", spConfig = "/h/config"
            , spState = "/h/state", spKeys = "/h/keys", spCache = "/h/cache" }
          parent = fromRight (error "Invalid parent id") (mkSessionId (pack "20260701-120000-042"))
          child  = fromRight (error "Invalid child id")  (mkSessionId (pack "20260701-120001-999"))
      agentSessionDir paths parent child
        `shouldBe` "/h/state/sessions/20260701-120000-042/agents/20260701-120001-999"

  describe "locateSession" $ do
    -- A session's directory cannot be derived from its id: a top-level session
    -- lives at sessions/<sid>, but a nested one lives under an ancestor's
    -- agents/ tree. This is the single resolver that knows the difference, and
    -- these tests pin each level plus the two ways it must refuse.

    let mkPaths tmp = SealPaths
          { spHome = tmp, spConfig = tmp </> "config", spState = tmp </> "state"
          , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
        seed :: FilePath -> IO ()
        seed dir = do
          createDirectoryIfMissing True dir
          writeFile (dir </> "session.json") "{}"

    it "finds a top-level session" $ withSystemTempDirectory "paths-locate-l0" $ \tmp -> do
      let paths = mkPaths tmp
          l0 = mkSid "20260701-120000-l0"
      seed (sessionDir paths l0)
      locateSession paths l0 `shouldReturn` Located (sessionDir paths l0)

    it "finds a level-1 child under its parent's agents/ tree" $
      withSystemTempDirectory "paths-locate-l1" $ \tmp -> do
        let paths = mkPaths tmp
            l0 = mkSid "20260701-120000-l0"
            l1 = mkSid "20260701-120001-l1"
            l1Dir = agentSessionDir paths l0 l1
        seed (sessionDir paths l0)
        seed l1Dir
        locateSession paths l1 `shouldReturn` Located l1Dir

    it "finds a level-2 child two agents/ levels down" $
      -- The case the incident was about. 'max_spawn_depth' defaults to 3, so
      -- this level is the mainline configuration, not a corner case.
      withSystemTempDirectory "paths-locate-l2" $ \tmp -> do
        let paths = mkPaths tmp
            l0 = mkSid "20260701-120000-l0"
            l1 = mkSid "20260701-120001-l1"
            l2 = mkSid "20260701-120002-l2"
            l2Dir = agentSessionDir paths l0 l1 </> "agents" </> unpackSid l2
        seed (sessionDir paths l0)
        seed (agentSessionDir paths l0 l1)
        seed l2Dir
        locateSession paths l2 `shouldReturn` Located l2Dir

    it "returns NotFound for an id that exists nowhere" $
      withSystemTempDirectory "paths-locate-none" $ \tmp -> do
        let paths = mkPaths tmp
        createDirectoryIfMissing True (sessionsRoot paths)
        locateSession paths (mkSid "20260701-120009-nope") `shouldReturn` NotFound

    it "rejects a bare directory holding no session" $
      -- A mkdir'd ghost — the phantom the old formula created — must not be
      -- mistaken for a session. This is the assertion that makes the resolver
      -- correct where a plain doesDirectoryExist is not.
      withSystemTempDirectory "paths-locate-ghost" $ \tmp -> do
        let paths = mkPaths tmp
            ghost = mkSid "20260701-120010-ghost"
        createDirectoryIfMissing True (sessionDir paths ghost)
        locateSession paths ghost `shouldReturn` NotFound

    it "rejects a symlink that escapes the sessions root" $
      -- The resolver's answer becomes an append target, so a symlink under
      -- agents/ must not be able to redirect a write outside the root.
      withSystemTempDirectory "paths-locate-symlink" $ \tmp -> do
        let paths = mkPaths tmp
            l0 = mkSid "20260701-120000-l0"
            escaped = mkSid "20260701-120011-esc"
            outside = tmp </> "outside"
        seed (sessionDir paths l0)
        seed outside
        -- sessions/<l0>/agents/<escaped> -> ../../../outside
        createDirectoryIfMissing True (sessionsRoot paths </> unpackSid l0 </> "agents")
        createFileLink outside
          (sessionsRoot paths </> unpackSid l0 </> "agents" </> unpackSid escaped)
        locateSession paths escaped `shouldReturn` NotFound

  describe "isUnderRoot" $ do
    it "accepts a path inside the root" $ withSystemTempDirectory "paths-ur-in" $ \tmp -> do
      createDirectoryIfMissing True (tmp </> "root" </> "child")
      isUnderRoot (tmp </> "root") (tmp </> "root" </> "child") `shouldReturn` True

    it "rejects a sibling whose name shares a prefix" $
      -- Component-wise, so /root/barbaz is not inside /root/bar.
      withSystemTempDirectory "paths-ur-sib" $ \tmp -> do
        createDirectoryIfMissing True (tmp </> "root")
        createDirectoryIfMissing True (tmp </> "rootbarbaz")
        isUnderRoot (tmp </> "root") (tmp </> "rootbarbaz") `shouldReturn` False

  describe "workdir paths" $ do
    it "workdirsRoot is under cache/" $ do
      let paths = SealPaths
            { spHome = "/h", spConfig = "/h/config"
            , spState = "/h/state", spKeys = "/h/keys", spCache = "/h/cache" }
      workdirsRoot paths `shouldBe` "/h/cache/workdirs"

    it "sessionWorkdir is cache/workdirs/<sid>" $ do
      let paths = SealPaths
            { spHome = "/h", spConfig = "/h/config"
            , spState = "/h/state", spKeys = "/h/keys", spCache = "/h/cache" }
          sid = fromRight (error "Invalid session ID") (mkSessionId (pack "20260701-120000-042"))
      sessionWorkdir paths sid `shouldBe` "/h/cache/workdirs/20260701-120000-042"

-- | Run an action with SEAL_HOME set to the given path, restoring the
-- previous value (or unsetting) on exit, even if the action throws.
withSealHomeEnv :: FilePath -> IO a -> IO a
withSealHomeEnv home act =
  bracket
    (do prev <- lookupEnv "SEAL_HOME"
        setEnv "SEAL_HOME" home
        pure prev)
    (\case
        Nothing -> unsetEnv "SEAL_HOME"
        Just v  -> setEnv "SEAL_HOME" v)
    (const act)

-- | Run an action with SEAL_HOME unset, restoring any previous value on exit.
withoutSealHome :: IO a -> IO a
withoutSealHome act =
  bracket
    (do prev <- lookupEnv "SEAL_HOME"
        maybe (pure ()) (const (unsetEnv "SEAL_HOME")) prev
        pure prev)
    (\prev -> for_ prev (setEnv "SEAL_HOME"))
    (const act)

-- | A validated 'SessionId' from a literal, for the locateSession fixtures.
mkSid :: String -> SessionId
mkSid = fromRight (error "invalid test session id") . mkSessionId . pack

unpackSid :: SessionId -> FilePath
unpackSid = T.unpack . sessionIdText
