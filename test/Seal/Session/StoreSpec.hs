{-# LANGUAGE OverloadedStrings #-}
module Seal.Session.StoreSpec (spec) where

import Control.Concurrent.Async (concurrently)
import Control.Monad (forM_)
import Data.Either (fromRight)
import Data.ByteString qualified as BS
import Data.List (isPrefixOf, sort)
import Data.Time (UTCTime (..), fromGregorian, secondsToDiffTime)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, doesFileExist, listDirectory)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (fileMode, getFileStatus, setFileMode)
import Test.Hspec

import qualified Data.Text as T
import qualified Seal.Core.Types

import Seal.Agent.Def.Backend qualified as Def
import Seal.Agent.Def.Types (mkAgentDefId)
import Seal.Config.File
  (ProviderConfig (..), defaultRuntimeConfig, upsertProvider, RuntimeConfig (..))
import Seal.Config.Paths
  ( SealPaths (..), agentSessionDir, sessionConversationPath,
  sessionContextTruncationPromptedPath, sessionDir, sessionEntriesPath,
  sessionMarkPath, sessionMetaPath, sessionTranscriptPath )
import Seal.Core.Types (isValidSessionId, sessionIdText)
import Seal.Git.Repo (ensureConfigRepo, openConfigRepo)
import Seal.Core.TurnEngine (loadSessionMeta)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Mark (SessionMark (..), readSessionMark)
import Seal.Session.Store
  ( claimContextTruncationPrompt
  , defaultSessionSelection, formatSessionId, initSession, listSessions
  , newSession, saveSessionMeta, saveChildSessionMeta
  , reactivateForMessage, updateSessionMark
  , updateSessionAgent, updateSessionSealFrontMatter, updateSessionSystemOverride
  , updateSessionRepo )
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
        let parentDir = sessionDir paths parent
        saveChildSessionMeta paths parentDir child childMeta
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
        saveChildSessionMeta paths (sessionDir paths parent) child childMeta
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

  describe "updateSessionMark" $ do
    it "writes and reads back each value" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let sp = mkPaths root
        m <- newSession sp "anthropic" "claude-opus-4-8" "cli" Nothing Nothing
        forM_ [MarkOnHold, MarkDone, MarkAbandoned, MarkActive] $ \mark -> do
          updateSessionMark sp (smId m) mark `shouldReturn` True
          readSessionMark sp (smId m) `shouldReturn` mark

    it "MarkActive removes the marker file" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let sp = mkPaths root
        m <- newSession sp "anthropic" "claude-opus-4-8" "cli" Nothing Nothing
        updateSessionMark sp (smId m) MarkDone `shouldReturn` True
        doesFileExist (sessionMarkPath sp (smId m)) `shouldReturn` True
        updateSessionMark sp (smId m) MarkActive `shouldReturn` True
        doesFileExist (sessionMarkPath sp (smId m)) `shouldReturn` False

    it "returns False for a session with no session.json" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let sp = mkPaths root
            missing = fromRight (error "bad sid") (Seal.Core.Types.mkSessionId "20260701-120000-077")
        updateSessionMark sp missing MarkDone `shouldReturn` False
        doesFileExist (sessionMarkPath sp missing) `shouldReturn` False

    -- The mark does not depend on the meta, so a corrupt session.json cannot
    -- block a mark change — the same property the archive route has.
    it "returns True for a session whose session.json is corrupt" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let sp = mkPaths root
            broken = fromRight (error "bad sid") (Seal.Core.Types.mkSessionId "20260701-120000-078")
        createDirectoryIfMissing True (sessionDir sp broken)
        writeFile (sessionMetaPath sp broken) "{ not json"
        updateSessionMark sp broken MarkOnHold `shouldReturn` True
        readSessionMark sp broken `shouldReturn` MarkOnHold

  describe "claimContextTruncationPrompt" $ do
    it "claims once and creates a 0600 marker that survives a fresh paths value" $
      withSystemTempDirectory "seal-claim" $ \root -> do
        let sp = mkPaths root
        m <- newSession sp "anthropic" "claude-opus-4-8" "cli" Nothing Nothing
        claimContextTruncationPrompt sp (smId m) `shouldReturn` True
        let marker = sessionContextTruncationPromptedPath sp (smId m)
        doesFileExist marker `shouldReturn` True
        markerMode <- fileMode <$> getFileStatus marker
        (markerMode `mod` 0o1000) `shouldBe` 0o600
        -- A fresh SealPaths over the same root is a restart: still claimed.
        claimContextTruncationPrompt (mkPaths root) (smId m) `shouldReturn` False

    it "returns False when the marker already exists" $
      withSystemTempDirectory "seal-claim" $ \root -> do
        let sp = mkPaths root
        m <- newSession sp "anthropic" "claude-opus-4-8" "cli" Nothing Nothing
        writeFile (sessionContextTruncationPromptedPath sp (smId m)) ""
        claimContextTruncationPrompt sp (smId m) `shouldReturn` False

    it "returns False without creating a phantom session for an unknown id" $
      withSystemTempDirectory "seal-claim" $ \root -> do
        let sp = mkPaths root
            sid = fromRight (error "bad sid") (Seal.Core.Types.mkSessionId "20990101-000000-001")
        claimContextTruncationPrompt sp sid `shouldReturn` False
        doesDirectoryExist (sessionDir sp sid) `shouldReturn` False

    it "returns False when the session directory is unwritable, without throwing" $
      withSystemTempDirectory "seal-claim" $ \root -> do
        let sp = mkPaths root
        m <- newSession sp "anthropic" "claude-opus-4-8" "cli" Nothing Nothing
        let dir = sessionDir sp (smId m)
        setFileMode dir 0o500
        r <- claimContextTruncationPrompt sp (smId m)
        setFileMode dir 0o700
        r `shouldBe` False
        doesFileExist (sessionContextTruncationPromptedPath sp (smId m)) `shouldReturn` False

  describe "reactivateForMessage" $ do
    it "is False and writes nothing when the session is already active" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let sp = mkPaths root
        m <- newSession sp "anthropic" "claude-opus-4-8" "cli" Nothing Nothing
        reactivateForMessage sp (smId m) `shouldReturn` False
        doesFileExist (sessionMarkPath sp (smId m)) `shouldReturn` False

    it "is True and removes the marker for each non-active mark" $
      forM_ [MarkOnHold, MarkDone, MarkAbandoned] $ \mark ->
        withSystemTempDirectory "seal-sess-mark" $ \root -> do
          let sp = mkPaths root
          m <- newSession sp "anthropic" "claude-opus-4-8" "cli" Nothing Nothing
          updateSessionMark sp (smId m) mark `shouldReturn` True
          reactivateForMessage sp (smId m) `shouldReturn` True
          doesFileExist (sessionMarkPath sp (smId m)) `shouldReturn` False
          readSessionMark sp (smId m) `shouldReturn` MarkActive

  -- The storage invariant, pinned: no session.json writer can disturb the
  -- mark, because the mark is not a field of session.json. This is the test
  -- that fails if a future change puts the mark back into the meta.
  describe "session.json writers cannot revert the mark" $
    it "a whole-record save of a stale snapshot leaves a done mark done" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let sp = mkPaths root
        m <- newSession sp "anthropic" "claude-opus-4-8" "cli" Nothing Nothing
        updateSessionMark sp (smId m) MarkDone `shouldReturn` True
        mAfter <- loadSessionMeta sp (smId m)
        forM_ mAfter $ \meta -> saveSessionMeta sp meta { smDescription = Just "renamed" }
        readSessionMark sp (smId m) `shouldReturn` MarkDone

  -- Constraint 3: nothing is destructive. The mark adds or removes exactly
  -- one file in the session directory and touches nothing else.
  describe "nothing is destructive" $ do
    it "leaves session.json and the transcript byte-identical" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let sp = mkPaths root
        m <- newSession sp "anthropic" "claude-opus-4-8" "cli" Nothing Nothing
        let sid = smId m
            files =
              [ sessionMetaPath sp sid, sessionTranscriptPath sp sid
              , sessionConversationPath sp sid, sessionEntriesPath sp sid ]
            transcripts = [sessionTranscriptPath sp sid, sessionConversationPath sp sid, sessionEntriesPath sp sid]
        mapM_ (`writeFile` "{\"x\":1}\n") transcripts
        bytesBefore <- mapM BS.readFile files
        updateSessionMark sp sid MarkDone `shouldReturn` True
        updateSessionMark sp sid MarkActive `shouldReturn` True
        bytesAfter <- mapM BS.readFile files
        bytesAfter `shouldBe` bytesBefore

    it "adds then removes exactly one file in the session directory" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let sp = mkPaths root
        m <- newSession sp "anthropic" "claude-opus-4-8" "cli" Nothing Nothing
        let sid = smId m
        namesBefore <- sort <$> listDirectory (sessionDir sp sid)
        updateSessionMark sp sid MarkDone `shouldReturn` True
        marked <- sort <$> listDirectory (sessionDir sp sid)
        marked `shouldBe` sort ("mark" : namesBefore)
        updateSessionMark sp sid MarkActive `shouldReturn` True
        namesAfter <- sort <$> listDirectory (sessionDir sp sid)
        namesAfter `shouldBe` namesBefore

  -- Two writers, one file. Both racers are pinned to NON-active words on
  -- purpose: MarkActive's removeFile racing a temp-write-and-rename leaves
  -- the file present *or* absent, so that assertion would be flaky and would
  -- exercise the filesystem rather than the mark.
  describe "concurrent writers" $
    it "leave exactly one decodable word, no temp file and no truncated word" $
      withSystemTempDirectory "seal-sess" $ \root -> do
        let sp = mkPaths root
        m <- newSession sp "anthropic" "claude-opus-4-8" "cli" Nothing Nothing
        let sid = smId m
        _ <- concurrently
          (updateSessionMark sp sid MarkDone)
          (updateSessionMark sp sid MarkAbandoned)
        winner <- readSessionMark sp sid
        winner `shouldSatisfy` (`elem` [MarkDone, MarkAbandoned])
        names <- listDirectory (sessionDir sp sid)
        names `shouldContain` ["mark"]
        filter ("mark.tmp" `isPrefixOf`) names `shouldBe` []
