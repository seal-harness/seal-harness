{-# LANGUAGE OverloadedStrings #-}
module Seal.Session.StoreSpec (spec) where

import Data.ByteString qualified as BS
import Data.Either (fromRight)
import Data.List (isPrefixOf)
import Data.Time (UTCTime (..), fromGregorian, secondsToDiffTime)
import System.Directory
  ( createDirectoryIfMissing, doesDirectoryExist, doesFileExist, doesPathExist )
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files
  ( createSymbolicLink, fileID, fileMode, getFileStatus, getSymbolicLinkStatus
  , isSymbolicLink, setFileMode )
import Test.Hspec

import qualified Data.Text as T
import qualified Seal.Core.Types

import Seal.Agent.Def.Backend qualified as Def
import Seal.Agent.Def.Types (mkAgentDefId)
import Seal.Config.File
  (ProviderConfig (..), defaultRuntimeConfig, upsertProvider, RuntimeConfig (..))
import Seal.Config.Paths
  ( SealPaths (..), agentSessionDir, sessionArchivedMarkerPath, sessionDir
  , sessionMetaPath, sessionStatusPath )
import Seal.Core.Types (isValidSessionId, sessionIdText)
import Seal.Git.Repo (ensureConfigRepo, openConfigRepo)
import Seal.Core.TurnEngine (loadSessionMeta)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Status (SessionStatus (..))
import Seal.Session.Store
  ( defaultSessionSelection, formatSessionId, initSession, listArchivedSessions
  , listSessions, newSession, readSessionStatus, saveSessionMeta
  , saveChildSessionMeta, updateSessionAgent, updateSessionSealFrontMatter
  , updateSessionStatus, updateSessionSystemOverride, updateSessionRepo )
import Seal.Util.StrictIO (decodeFileStrict)

mkPaths :: FilePath -> SealPaths
mkPaths root = SealPaths
  { spHome = root, spConfig = root </> "config"
  , spState = root </> "state", spKeys = root </> "keys" , spCache = ""}

aTime :: UTCTime
aTime = UTCTime (fromGregorian 2026 7 1) (secondsToDiffTime 43200)

spec :: Spec
spec = describe "Seal.Session.Store" $ do
  describe "formatSessionId" $ do
    it "formats as YYYYMMDD-HHMMSS-mmm and is a valid session id" $ do
      let t = UTCTime (fromGregorian 2026 7 1) (secondsToDiffTime 43200 + 0.042)
      formatSessionId t `shouldBe` "20260701-120000-042"
      isValidSessionId (formatSessionId t) `shouldBe` True

  describe "newSession" $
    it "creates a 0700 dir with a 0600 session.json carrying the selection" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let paths = mkPaths root
        m <- newSession paths "anthropic" "claude-opus-4-8" "cli" Nothing Nothing
        smProvider m `shouldBe` "anthropic"
        smModel m    `shouldBe` "claude-opus-4-8"
        doesFileExist (sessionMetaPath paths (smId m)) >>= (`shouldBe` True)
        dirMode  <- fileMode <$> getFileStatus (sessionDir paths (smId m))
        metaMode <- fileMode <$> getFileStatus (sessionMetaPath paths (smId m))
        (dirMode  `mod` 0o1000) `shouldBe` 0o700
        (metaMode `mod` 0o1000) `shouldBe` 0o600

  describe "listSessions" $ do
    it "returns [] when no sessions exist" $
      withSystemTempDirectory "seal-sess" $ \root ->
        listSessions (mkPaths root) >>= (`shouldBe` [])

    it "lists saved sessions sorted by last_active descending, skipping corrupt" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let paths = mkPaths root
            mk idText la = do
              let sid = fromRight (error "invalid sid") (Seal.Core.Types.mkSessionId idText)
              saveSessionMeta paths SessionMeta
                { smId = sid, smProvider = "anthropic", smModel = "m"
                , smChannel = "cli", smParent = Nothing, smAgent = Nothing, smSystemOverride = Nothing, smAgentName = Nothing
                , smDescription = Nothing
                , smSealFrontMatter = True
                , smRepoUrl = Nothing
                ,smMachine    = Nothing
                , smRepoBranch = Nothing
                , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
                , smCreatedAt = aTime, smLastActive = la }
        mk "20260701-120000-001" aTime
        mk "20260701-120000-002" (aTime { utctDay = fromGregorian 2026 7 2 })
        -- a corrupt session dir is skipped
        let badSid = fromRight (error "invalid bad sid") (Seal.Core.Types.mkSessionId "20260701-120000-003")
        createDirectoryIfMissing True (sessionDir paths badSid)
        writeFile (sessionMetaPath paths badSid) "{ not json"
        metas <- listSessions paths
        map (sessionIdText . smId) metas
          `shouldBe` ["20260701-120000-002", "20260701-120000-001"]

  describe "saveChildSessionMeta" $ do
    it "writes session.json into the child (agents) dir with smParent = parent" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let paths = mkPaths root
            parent = fromRight (error "bad parent") (Seal.Core.Types.mkSessionId "20260701-120000-010")
            child = fromRight (error "bad child") (Seal.Core.Types.mkSessionId "20260701-120000-011")
            childMeta = SessionMeta
              { smId = child, smProvider = "anthropic", smModel = "m"
              , smChannel = "agent", smParent = Just parent, smAgent = Nothing
              , smSystemOverride = Nothing, smAgentName = Nothing
              , smDescription = Nothing
              , smSealFrontMatter = True
              , smRepoUrl = Nothing
              ,smMachine    = Nothing
              , smRepoBranch = Nothing
              , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
              , smCreatedAt = aTime, smLastActive = aTime }
        saveChildSessionMeta paths parent child childMeta
        let childMetaPath = agentSessionDir paths parent child </> "session.json"
        exists <- doesFileExist childMetaPath
        exists `shouldBe` True
        mMeta <- decodeFileStrict childMetaPath
        fmap smParent mMeta `shouldBe` Just (Just parent)
        fmap smId mMeta `shouldBe` Just child
        fmap smChannel mMeta `shouldBe` Just "agent"

    it "the child meta does not appear in listSessions" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let paths = mkPaths root
            parent = fromRight (error "bad parent") (Seal.Core.Types.mkSessionId "20260701-120000-012")
            child = fromRight (error "bad child") (Seal.Core.Types.mkSessionId "20260701-120000-013")
            childMeta = SessionMeta
              { smId = child, smProvider = "anthropic", smModel = "m"
              , smChannel = "agent", smParent = Just parent, smAgent = Nothing
              , smSystemOverride = Nothing, smAgentName = Nothing
              , smDescription = Nothing
              , smSealFrontMatter = True
              , smRepoUrl = Nothing
              ,smMachine    = Nothing
              , smRepoBranch = Nothing
              , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
              , smCreatedAt = aTime, smLastActive = aTime }
        saveChildSessionMeta paths parent child childMeta
        metas <- listSessions paths
        any ((== child) . smId) metas `shouldBe` False

  describe "defaultSessionSelection" $ do
    it "uses the parsed provider's default model when no model is configured" $ do
      let cfg = defaultRuntimeConfig { rcDefaultProvider = Just "ollama" }
      defaultSessionSelection cfg `shouldBe` ("ollama", "llama3.2")

    it "keeps an explicitly configured model" $ do
      let cfg = defaultRuntimeConfig
                  { rcDefaultProvider = Just "ollama"
                  , rcDefaultModel    = Just "qwen3" }
      defaultSessionSelection cfg `shouldBe` ("ollama", "qwen3")

    it "falls back to anthropic + its model when nothing is configured" $
      defaultSessionSelection defaultRuntimeConfig `shouldBe` ("anthropic", "claude-opus-4-8")

    it "uses the provider's configured section default when set" $ do
      let cfg = upsertProvider "ollama" (\p -> p { pcDefaultModel = Just "glm-5.2:cloud" })
                  (defaultRuntimeConfig { rcDefaultProvider = Just "ollama" })
      defaultSessionSelection cfg `shouldBe` ("ollama", "glm-5.2:cloud")

    it "still lets a global default_model win when present" $ do
      let cfg = (defaultRuntimeConfig { rcDefaultProvider = Just "ollama"
                                   , rcDefaultModel = Just "override" })
      defaultSessionSelection cfg `shouldBe` ("ollama", "override")

  describe "initSession" $ do
    it "creates a session from the config defaults on the cli channel" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let paths = mkPaths root
        backend <- Def.noneBackend
        m <- initSession paths defaultRuntimeConfig backend Nothing
        smProvider m `shouldBe` "anthropic"
        smModel m    `shouldBe` "claude-opus-4-8"
        smChannel m  `shouldBe` "cli"
        smAgent m    `shouldBe` Nothing
        sessionIdText (smId m) `shouldSatisfy` ("2" `isPrefixOf`) . T.unpack

    it "binds the default agent and lets its provider/model override config" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let paths = mkPaths root
            cfgRoot = root </> "config"
            agentsDir = cfgRoot </> "agents"
        createDirectoryIfMissing True agentsDir
        ensureConfigRepo cfgRoot
        let aid = fromRight (error "bad agent id") (mkAgentDefId "worker")
        writeFile (agentsDir </> "worker.md")
          "---\nid: worker\nname: worker\nprovider: ollama\nmodel: llama3\ntools: all\ncreated_at: 2026-07-01T00:00:00Z\nupdated_at: 2026-07-01T00:00:00Z\nsession: s1\n---\nbe brief\n"
        backend <- Def.markdownAgentDefBackend agentsDir (openConfigRepo cfgRoot)
        let cfg = defaultRuntimeConfig { rcDefaultAgent = Just "worker" }
        m <- initSession paths cfg backend Nothing
        smAgent m `shouldBe` Just aid
        smProvider m `shouldBe` "ollama"
        smModel m    `shouldBe` "llama3"

    it "warns and proceeds without a default agent when the def is missing" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let paths = mkPaths root
        backend <- Def.noneBackend
        let cfg = defaultRuntimeConfig { rcDefaultAgent = Just "missing" }
        m <- initSession paths cfg backend Nothing
        smAgent m    `shouldBe` Nothing
        smProvider m `shouldBe` "anthropic"
        smModel m    `shouldBe` "claude-opus-4-8"

  describe "updateSessionRepo" $ do
    it "persists the repo url and branch together" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let paths = mkPaths root
        m <- newSession paths "anthropic" "claude-opus-4-8" "cli" Nothing Nothing
        ok <- updateSessionRepo paths (smId m)
                (Just "https://github.com/seal-harness/seal-harness.git") (Just "release/1.2")
        ok `shouldBe` True
        mAfter <- loadSessionMeta paths (smId m)
        fmap smRepoUrl mAfter `shouldBe` Just (Just "https://github.com/seal-harness/seal-harness.git")
        fmap smRepoBranch mAfter `shouldBe` Just (Just "release/1.2")

    it "clears both when given blank values" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let paths = mkPaths root
        m <- newSession paths "anthropic" "claude-opus-4-8" "cli" Nothing Nothing
        _ <- updateSessionRepo paths (smId m) (Just "https://x/y.git") (Just "main")
        _ <- updateSessionRepo paths (smId m) (Just "  ") Nothing
        mAfter <- loadSessionMeta paths (smId m)
        fmap smRepoUrl mAfter `shouldBe` Just Nothing
        fmap smRepoBranch mAfter `shouldBe` Just Nothing

  describe "choosing a session's agent" $ do
    let zoe = fromRight (error "bad agent id") (mkAgentDefId "zoe")
    it "a new session's agent counts as not chosen" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        m <- newSession (mkPaths root) "anthropic" "claude-opus-4-8" "web" (Just zoe) Nothing
        smAgentChosen m `shouldBe` False

    it "binding an agent marks it as chosen" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let paths = mkPaths root
        m <- newSession paths "anthropic" "claude-opus-4-8" "web" Nothing Nothing
        updateSessionAgent paths (smId m) (Just zoe) `shouldReturn` True
        fmap smAgentChosen <$> loadSessionMeta paths (smId m) `shouldReturn` Just True

    it "clearing the agent marks no agent as the choice" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let paths = mkPaths root
        m <- newSession paths "anthropic" "claude-opus-4-8" "web" (Just zoe) Nothing
        updateSessionAgent paths (smId m) Nothing `shouldReturn` True
        mAfter <- loadSessionMeta paths (smId m)
        fmap smAgent mAfter `shouldBe` Just Nothing
        fmap smAgentChosen mAfter `shouldBe` Just True

    it "using an agent file marks it as chosen" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let paths = mkPaths root
        m <- newSession paths "anthropic" "claude-opus-4-8" "web" (Just zoe) Nothing
        updateSessionSystemOverride paths (smId m) (Just "You review.") (Just "review.md") `shouldReturn` True
        fmap smAgentChosen <$> loadSessionMeta paths (smId m) `shouldReturn` Just True

  describe "updateSessionSealFrontMatter" $ do
    it "persists the front-matter flag to session.json" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let paths = mkPaths root
        m <- newSession paths "anthropic" "claude-opus-4-8" "cli" Nothing Nothing
        -- The default is ON (front matter injected).
        smSealFrontMatter m `shouldBe` True
        ok <- updateSessionSealFrontMatter paths (smId m) False
        ok `shouldBe` True
        mAfter <- loadSessionMeta paths (smId m)
        fmap smSealFrontMatter mAfter `shouldBe` Just False

    it "can turn the front matter back on" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let paths = mkPaths root
        m <- newSession paths "anthropic" "claude-opus-4-8" "cli" Nothing Nothing
        _ <- updateSessionSealFrontMatter paths (smId m) False
        ok <- updateSessionSealFrontMatter paths (smId m) True
        ok `shouldBe` True
        mAfter <- loadSessionMeta paths (smId m)
        fmap smSealFrontMatter mAfter `shouldBe` Just True

    it "returns False for a session that does not exist" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let paths = mkPaths root
            sid = fromRight (error "bad sid") (Seal.Core.Types.mkSessionId "20260701-120000-042")
        updateSessionSealFrontMatter paths sid False `shouldReturn` False

  -- The status file is gateway session state on exactly the footing of
  -- session.json: one writer, no opcode, never inside session.json. These tests
  -- exercise it against a REAL temp filesystem, because the writer/reader
  -- contract (one trailing newline written; stripEnd before parse) is exactly
  -- the kind of thing an in-memory round-trip would pass while the feature was
  -- a silent no-op on disk.
  describe "the status file" $ do
    describe "readSessionStatus is total (design 1.4)" $ do
      it "reads every known word" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          m <- newSession (mkPaths root) "anthropic" "m" "cli" Nothing Nothing
          let paths = mkPaths root
              sp = sessionStatusPath paths (smId m)
          BS.writeFile sp "active\n"
          readSessionStatus paths (smId m) `shouldReturn` StActive
          BS.writeFile sp "backlog\n"
          readSessionStatus paths (smId m) `shouldReturn` StBacklog
          BS.writeFile sp "done\n"
          readSessionStatus paths (smId m) `shouldReturn` StDone
          BS.writeFile sp "canceled\n"
          readSessionStatus paths (smId m) `shouldReturn` StCanceled

      it "falls back to active for an unknown word" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          m <- newSession (mkPaths root) "anthropic" "m" "cli" Nothing Nothing
          let paths = mkPaths root
              sp = sessionStatusPath paths (smId m)
          mapM_ (\w -> do
                   BS.writeFile sp w
                   readSessionStatus paths (smId m) `shouldReturn` StActive)
                ["icebox\n", "ARCHIVED\n", "active-ish\n", "\n", ""]

      -- The writer/reader contract: stripEnd runs first, so trailing whitespace
      -- (including the writer's own newline) is tolerated. Without this the
      -- feature is a total no-op that an in-memory test would still pass.
      it "tolerates trailing whitespace, through a real file" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          m <- newSession (mkPaths root) "anthropic" "m" "cli" Nothing Nothing
          let paths = mkPaths root
              sp = sessionStatusPath paths (smId m)
          BS.writeFile sp "backlog\n"
          readSessionStatus paths (smId m) `shouldReturn` StBacklog
          BS.writeFile sp "done\n\n"
          readSessionStatus paths (smId m) `shouldReturn` StDone
          BS.writeFile sp "backlog "
          readSessionStatus paths (smId m) `shouldReturn` StBacklog

      it "does not trim the front, so a leading space is not a known word" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          m <- newSession (mkPaths root) "anthropic" "m" "cli" Nothing Nothing
          let paths = mkPaths root
          BS.writeFile (sessionStatusPath paths (smId m)) " backlog\n"
          readSessionStatus paths (smId m) `shouldReturn` StActive

      -- A legacy marker is planted on purpose: without it this test passes via
      -- the marker-absent fallback and says nothing about precedence. A
      -- directory at the status path must SHADOW the marker, not fall through
      -- to it. ('doesFileExist' is False for a directory, so a read gated on it
      -- would wrongly consult the marker here — which is the bug this pins.)
      it "shadows the marker when the status path is a directory (unreadable)" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          m <- newSession (mkPaths root) "anthropic" "m" "cli" Nothing Nothing
          let paths = mkPaths root
          writeFile (sessionArchivedMarkerPath paths (smId m)) ""
          createDirectoryIfMissing True (sessionStatusPath paths (smId m))
          readSessionStatus paths (smId m) `shouldReturn` StActive

      it "falls back to active on invalid UTF-8 (no UnicodeException escapes)" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          m <- newSession (mkPaths root) "anthropic" "m" "cli" Nothing Nothing
          let paths = mkPaths root
          BS.writeFile (sessionStatusPath paths (smId m)) (BS.pack [0xff, 0xfe, 0x20, 0x62])
          readSessionStatus paths (smId m) `shouldReturn` StActive

      it "falls back to active on a mode-000 status file (unreadable)" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          m <- newSession (mkPaths root) "anthropic" "m" "cli" Nothing Nothing
          let paths = mkPaths root
              sp = sessionStatusPath paths (smId m)
          BS.writeFile sp "backlog\n"
          setFileMode sp 0o000
          readSessionStatus paths (smId m) `shouldReturn` StActive
          setFileMode sp 0o600

      it "reads a legacy archived marker as done when no status file exists" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          m <- newSession (mkPaths root) "anthropic" "m" "cli" Nothing Nothing
          let paths = mkPaths root
          writeFile (sessionArchivedMarkerPath paths (smId m)) ""
          readSessionStatus paths (smId m) `shouldReturn` StDone

      it "reads active when neither file exists" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          m <- newSession (mkPaths root) "anthropic" "m" "cli" Nothing Nothing
          readSessionStatus (mkPaths root) (smId m) `shouldReturn` StActive

      -- Precedence, stated because it is easy to get wrong: a status file that
      -- EXISTS but is unknown does not fall through to the marker.
      it "shadows the marker with an unknown status file, yielding active" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          m <- newSession (mkPaths root) "anthropic" "m" "cli" Nothing Nothing
          let paths = mkPaths root
          writeFile (sessionArchivedMarkerPath paths (smId m)) ""
          BS.writeFile (sessionStatusPath paths (smId m)) "icebox\n"
          readSessionStatus paths (smId m) `shouldReturn` StActive

      it "returns active for a session id with no directory at all" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          let paths = mkPaths root
              sid = fromRight (error "bad sid") (Seal.Core.Types.mkSessionId "20260701-120000-777")
          readSessionStatus paths sid `shouldReturn` StActive

    describe "updateSessionStatus" $ do
      it "writes exactly one trailing newline, and the reader reads it back" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          m <- newSession (mkPaths root) "anthropic" "m" "cli" Nothing Nothing
          let paths = mkPaths root
              sp = sessionStatusPath paths (smId m)
          updateSessionStatus paths (smId m) StBacklog `shouldReturn` Right True
          BS.readFile sp `shouldReturn` "backlog\n"
          readSessionStatus paths (smId m) `shouldReturn` StBacklog

      it "round-trips all four statuses through a real file" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          m <- newSession (mkPaths root) "anthropic" "m" "cli" Nothing Nothing
          let paths = mkPaths root
          mapM_ (\s -> do
                   updateSessionStatus paths (smId m) s `shouldReturn` Right True
                   readSessionStatus paths (smId m) `shouldReturn` s)
                [StActive, StBacklog, StDone, StCanceled]

      -- Requirement 10's restart clause, at this layer: write it, throw away
      -- every in-memory value, read it back from disk.
      it "survives a restart (write, discard, read from disk)" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          m <- newSession (mkPaths root) "anthropic" "m" "cli" Nothing Nothing
          let paths = mkPaths root
              sid = smId m
          updateSessionStatus paths sid StCanceled `shouldReturn` Right True
          -- Same paths value, but no in-memory status was ever held: the read
          -- below can only succeed by going to disk.
          readSessionStatus paths sid `shouldReturn` StCanceled

      it "writes the word active rather than deleting the file" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          m <- newSession (mkPaths root) "anthropic" "m" "cli" Nothing Nothing
          let paths = mkPaths root
              sp = sessionStatusPath paths (smId m)
          updateSessionStatus paths (smId m) StBacklog `shouldReturn` Right True
          updateSessionStatus paths (smId m) StActive  `shouldReturn` Right True
          doesFileExist sp `shouldReturn` True
          BS.readFile sp `shouldReturn` "active\n"

      it "leaves a legacy archived marker untouched, and active shadows it" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          m <- newSession (mkPaths root) "anthropic" "m" "cli" Nothing Nothing
          let paths = mkPaths root
              marker = sessionArchivedMarkerPath paths (smId m)
          writeFile marker ""
          updateSessionStatus paths (smId m) StBacklog `shouldReturn` Right True
          doesFileExist marker `shouldReturn` True
          updateSessionStatus paths (smId m) StActive `shouldReturn` Right True
          doesFileExist marker `shouldReturn` True
          readSessionStatus paths (smId m) `shouldReturn` StActive
          -- And it is still readable through the marker by that marker's own
          -- readers (the previous app's archived list, SESSION_MANAGE
          -- archived=true) - which is why no branch deletes it.
          (map smId <$> listArchivedSessions paths) `shouldReturn` [smId m]
          updateSessionStatus paths (smId m) StDone `shouldReturn` Right True
          doesFileExist marker `shouldReturn` True
          (map smId <$> listArchivedSessions paths) `shouldReturn` [smId m]

      -- The mode narrowing alone would ALSO pass an in-place write followed by
      -- a chmod, so it does not prove the rename on its own. The inode number
      -- does: a rename installs a DIFFERENT inode at the path, an in-place write
      -- keeps the old one. Both are asserted, because the security property
      -- (rename-no-follow) is worth pinning by the mechanism that establishes it
      -- rather than by a side effect that has another cause.
      it "replaces the inode and narrows a 0644 status file to 0600 (a rename, not an in-place write)" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          m <- newSession (mkPaths root) "anthropic" "m" "cli" Nothing Nothing
          let paths = mkPaths root
              sp = sessionStatusPath paths (smId m)
          writeFile sp "backlog\n"
          setFileMode sp 0o644
          st0 <- getFileStatus sp
          ((`mod` 0o1000) . fileMode) st0 `shouldBe` 0o644
          updateSessionStatus paths (smId m) StDone `shouldReturn` Right True
          st1 <- getFileStatus sp
          ((`mod` 0o1000) . fileMode) st1 `shouldBe` 0o600
          fileID st1 `shouldSatisfy` (/= fileID st0)
          BS.readFile sp `shouldReturn` "done\n"

      it "replaces a pre-planted symlink without touching its target" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          m <- newSession (mkPaths root) "anthropic" "m" "cli" Nothing Nothing
          let paths = mkPaths root
              sp = sessionStatusPath paths (smId m)
              target = sessionDir paths (smId m) </> "precious"
          writeFile target "do not touch"
          createSymbolicLink target sp
          isSymbolicLink <$> getSymbolicLinkStatus sp `shouldReturn` True
          updateSessionStatus paths (smId m) StBacklog `shouldReturn` Right True
          isSymbolicLink <$> getSymbolicLinkStatus sp `shouldReturn` False
          ((`mod` 0o1000) . fileMode <$> getFileStatus sp) `shouldReturn` 0o600
          BS.readFile sp `shouldReturn` "backlog\n"
          readFile target `shouldReturn` "do not touch"

      -- No session.json -> Right False, and NOTHING is created. This test must
      -- not call newSession: against an existing session dir it would assert
      -- vacuously.
      it "returns Right False and creates no directory and no file for an unknown session" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          let paths = mkPaths root
              sid = fromRight (error "bad sid") (Seal.Core.Types.mkSessionId "20260701-120000-999")
          updateSessionStatus paths sid StDone `shouldReturn` Right False
          doesPathExist (sessionDir paths sid) `shouldReturn` False
          doesPathExist (sessionStatusPath paths sid) `shouldReturn` False
          doesDirectoryExist (spState paths </> "sessions") `shouldReturn` False

      -- A write failure must be Left, never Right False (which the handler
      -- renders as 404 "session not found" - a fabricated fact about the
      -- session, in response to a disk error). The failure is induced by
      -- putting a DIRECTORY where the status file goes: renameFile refuses to
      -- replace a directory with a regular file. (A mode-based failure would be
      -- undone by the writer's own setFileMode dir 0700.)
      it "returns Left when the write fails" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          m <- newSession (mkPaths root) "anthropic" "m" "cli" Nothing Nothing
          let paths = mkPaths root
          createDirectoryIfMissing True (sessionStatusPath paths (smId m))
          r <- updateSessionStatus paths (smId m) StDone
          r `shouldSatisfy` either (const True) (const False)

    describe "sessionStatusPath" $
      it "is <sessionDir>/status" $
        withSystemTempDirectory "seal-sess" $ \root -> do
          let paths = mkPaths root
              sid = fromRight (error "bad sid") (Seal.Core.Types.mkSessionId "20260701-120000-042")
          sessionStatusPath paths sid `shouldBe` sessionDir paths sid </> "status"
