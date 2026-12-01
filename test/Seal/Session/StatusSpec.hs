{-# LANGUAGE OverloadedStrings #-}
-- | Tests for the session parking status: the closed vocabulary, its exact
-- lowercase wire words, the settable order the sidebar menu depends on, and
-- the on-disk storage (a @status@ marker file in the session directory).
--
-- Storage tests follow 'Seal.Session.StoreSpec': a real @SealPaths@ under
-- 'withSystemTempDirectory', real files, real permission bits.
module Seal.Session.StatusSpec (spec) where

import Control.Monad (forM_, void)
import Data.Text qualified as T
import Data.Time (UTCTime (..), fromGregorian, secondsToDiffTime)
import System.Directory
  ( createDirectoryIfMissing, doesDirectoryExist, doesFileExist )
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Data.Bits ((.&.))
import System.Posix.Files (FileStatus, fileMode, getFileStatus, setFileMode)
import Test.Hspec
import Test.QuickCheck hiding ((.&.))

import Seal.Config.Paths
  ( SealPaths (..), sessionArchivedMarkerPath, sessionDir, sessionStatusPath )
import Seal.Core.Types (SessionId, mkSessionId)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Status
  ( SessionStatus (..)
  , isDecidedStatus
  , isRecentListStatus
  , parseSessionStatus
  , sessionStatusWire
  , settableStatuses
  , shouldTabForStatus
  )
import Seal.Session.Store
  ( listArchivedSessions, listSessions, listSessionsWithStatus
  , readSessionStatus, saveSessionMeta, updateSessionStatus )
import Seal.TestHelpers.Arbitrary ()

spec :: Spec
spec = do
  wireSpec
  storageSpec

-- ── the vocabulary ──────────────────────────────────────────────────────

wireSpec :: Spec
wireSpec = do
  describe "sessionStatusWire" $ do
    it "produces the exact wire vocabulary the requirements fix" $
      map sessionStatusWire [minBound .. maxBound]
        `shouldBe` [ "recent", "backlog", "icebox", "finished", "canceled"
                   , "archived" ]

    it "is lowercase-only (the vocabulary is exact, not case-folded)" $
      mapM_ (\s -> sessionStatusWire s `shouldSatisfy` T.all isLowerAscii)
            [minBound .. maxBound :: SessionStatus]

  describe "parseSessionStatus" $ do
    it "round-trips every constructor" $
      property $ \s -> parseSessionStatus (sessionStatusWire s) == Just s

    it "rejects the empty string" $
      parseSessionStatus "" `shouldBe` Nothing

    it "rejects capitalised variants (no case folding)" $
      mapM_ (\w -> parseSessionStatus w `shouldBe` Nothing)
        [ "Recent", "Backlog", "RECENT", "Icebox", "Finished", "Canceled"
        , "Archived" ]

    it "rejects surrounding whitespace" $
      mapM_ (\w -> parseSessionStatus w `shouldBe` Nothing)
        [ "backlog ", " backlog", " recent\t", "recent\n" ]

    it "rejects 'active' — it is derived from tab presence, never settable" $
      parseSessionStatus "active" `shouldBe` Nothing

    it "rejects unknown words" $
      mapM_ (\w -> parseSessionStatus w `shouldBe` Nothing)
        [ "done", "todo", "next", "someday", "in-progress" ]

  describe "settableStatuses" $ do
    it "is the exact ordered list the menu renders" $
      settableStatuses `shouldBe`
        [ StBacklog, StIcebox, StFinished, StCanceled, StArchived ]

    it "covers every constructor EXCEPT Recent exactly once" $
      -- Recent is the default "no decision yet" value, not a choice: Recent
      -- Sessions is the union of finished + canceled (+ undecided), so offering
      -- it as a menu item would be meaningless.
      settableStatuses `shouldMatchList`
        [ s | s <- [minBound .. maxBound], s /= StRecent ]

    it "never offers Recent as a choice" $
      settableStatuses `shouldNotContain` [StRecent]

    it "puts Archived last (its section is last in the sidebar)" $
      case reverse settableStatuses of
        (StArchived : _) -> pure ()
        other            -> expectationFailure ("Archived is not last: " <> show other)

    it "agrees with parseSessionStatus for every entry" $
      mapM_ (\s -> parseSessionStatus (sessionStatusWire s) `shouldBe` Just s)
            settableStatuses

  describe "isRecentListStatus" $ do
    it "holds the undecided and the two decided end states" $
      filter isRecentListStatus [minBound .. maxBound]
        `shouldMatchList` [StRecent, StFinished, StCanceled]

    it "is the complement of the parked statuses" $
      [ s | s <- [minBound .. maxBound], not (isRecentListStatus s) ]
        `shouldMatchList` [StBacklog, StIcebox, StArchived]

  describe "isDecidedStatus" $ do
    it "is everything except the default" $
      [ s | s <- [minBound .. maxBound], isDecidedStatus s ]
        `shouldMatchList` [StBacklog, StIcebox, StFinished, StCanceled, StArchived]

    it "is false only for Recent" $
      filter (not . isDecidedStatus) [minBound .. maxBound]
        `shouldBe` [StRecent]

  describe "shouldTabForStatus" $ do
    it "suppresses automatic tabbing for exactly backlog and icebox" $
      [ s | s <- [minBound .. maxBound], not (shouldTabForStatus s) ]
        `shouldBe` [StBacklog, StIcebox]

    it "tabs the decided end states and the default" $
      map shouldTabForStatus [StRecent, StFinished, StCanceled, StArchived]
        `shouldBe` [True, True, True, True]

-- ── on-disk storage ─────────────────────────────────────────────────────

mkPaths :: FilePath -> SealPaths
mkPaths root = SealPaths
  { spHome = root, spConfig = root </> "config"
  , spState = root </> "state", spKeys = root </> "keys", spCache = "" }

sidOf :: T.Text -> SessionId
sidOf t = case mkSessionId t of
  Right s -> s
  Left e  -> error ("bad test session id: " <> T.unpack e)

aTime :: UTCTime
aTime = UTCTime (fromGregorian 2026 12 1) (secondsToDiffTime 43200)

metaFor :: SessionId -> SessionMeta
metaFor sid = SessionMeta
  { smId = sid
  , smProvider = "ollama"
  , smModel = "llama3.2"
  , smChannel = "web"
  , smParent = Nothing
  , smAgent = Nothing
  , smSystemOverride = Nothing
  , smAgentName = Nothing
  , smDescription = Nothing
  , smSealFrontMatter = True
  , smRepoUrl = Nothing
  , smMachine = Nothing
  , smRepoBranch = Nothing
  , smCreatedAt = aTime
  , smLastActive = aTime
  }

-- | A temp state tree holding one session with a valid @session.json@.
withSession :: (SealPaths -> SessionId -> IO ()) -> IO ()
withSession act = withSystemTempDirectory "seal-status" $ \root -> do
  let paths = mkPaths root
      sid = sidOf "20261201-120000-001"
  saveSessionMeta paths (metaFor sid)
  act paths sid

-- | A temp state tree holding no sessions.
withEmptyState :: (SealPaths -> IO ()) -> IO ()
withEmptyState act = withSystemTempDirectory "seal-status" $ \root ->
  act (mkPaths root)

-- | Mask off the file-type bits, keeping only the permission bits (same
-- helper as 'Seal.Session.AgentMetaCacheSpec').
modeOf :: FilePath -> IO Int
modeOf p = fileModeBits <$> getFileStatus p

fileModeBits :: FileStatus -> Int
fileModeBits st = fromIntegral (fileMode st) .&. 0o777

storageSpec :: Spec
storageSpec = describe "session status storage" $ do
  it "round-trips every status through updateSessionStatus/readSessionStatus" $
    withSession $ \paths sid -> forM_ [minBound .. maxBound] $ \s -> do
      ok <- updateSessionStatus paths sid s
      ok `shouldBe` True
      readSessionStatus paths sid `shouldReturn` s

  it "reports StRecent when no status file exists" $
    withSession $ \paths sid ->
      readSessionStatus paths sid `shouldReturn` StRecent

  it "reads a legacy 'archived' marker as StArchived" $
    withSession $ \paths sid -> do
      writeFile (sessionArchivedMarkerPath paths sid) ""
      readSessionStatus paths sid `shouldReturn` StArchived

  it "prefers the status file over a legacy marker" $
    withSession $ \paths sid -> do
      writeFile (sessionArchivedMarkerPath paths sid) ""
      _ <- updateSessionStatus paths sid StBacklog
      readSessionStatus paths sid `shouldReturn` StBacklog

  it "treats a garbage status file as StRecent (never breaks the sidebar)" $
    withSession $ \paths sid -> do
      writeFile (sessionStatusPath paths sid) "nonsense\n"
      readSessionStatus paths sid `shouldReturn` StRecent

  it "treats a status path that is a directory as StRecent (no throw)" $
    withSession $ \paths sid -> do
      createDirectoryIfMissing True (sessionStatusPath paths sid)
      readSessionStatus paths sid `shouldReturn` StRecent

  it "does not throw when the status file is unreadable" $
    withSession $ \paths sid -> do
      _ <- updateSessionStatus paths sid StBacklog
      let p = sessionStatusPath paths sid
      -- Make the file unreadable, then read. Root ignores this, so the
      -- assertion is still "no throw -> StRecent", which holds either way.
      setFileMode p 0o000
      r <- readSessionStatus paths sid
      setFileMode p 0o600
      r `shouldSatisfy` (`elem` [StBacklog, StRecent])

  it "StRecent removes BOTH the status file and a legacy marker" $
    withSession $ \paths sid -> do
      _ <- updateSessionStatus paths sid StFinished
      writeFile (sessionArchivedMarkerPath paths sid) ""
      ok <- updateSessionStatus paths sid StRecent
      ok `shouldBe` True
      doesFileExist (sessionStatusPath paths sid) `shouldReturn` False
      doesFileExist (sessionArchivedMarkerPath paths sid) `shouldReturn` False
      readSessionStatus paths sid `shouldReturn` StRecent

  it "a non-recent write also removes a legacy marker (single representation)" $
    withSession $ \paths sid -> do
      writeFile (sessionArchivedMarkerPath paths sid) ""
      ok <- updateSessionStatus paths sid StFinished
      ok `shouldBe` True
      doesFileExist (sessionArchivedMarkerPath paths sid) `shouldReturn` False
      readSessionStatus paths sid `shouldReturn` StFinished

  it "writes the status file 0600 in a directory it creates mode 0700" $
    withEmptyState $ \paths -> do
      let sid = sidOf "20261201-120000-077"
      saveSessionMeta paths (metaFor sid)
      _ <- updateSessionStatus paths sid StBacklog
      modeOf (sessionStatusPath paths sid) `shouldReturn` 0o600
      modeOf (sessionDir paths sid) `shouldReturn` 0o700

  it "rewrites an existing 0644 status file as 0600 (proves renameFile)" $
    withSession $ \paths sid -> do
      let p = sessionStatusPath paths sid
      writeFile p "backlog\n"
      setFileMode p 0o644
      _ <- updateSessionStatus paths sid StIcebox
      modeOf p `shouldReturn` 0o600

  it "returns False for a session with no session.json and writes nothing" $
    withEmptyState $ \paths -> do
      let sid = sidOf "20261201-130000-999"
      ok <- updateSessionStatus paths sid StBacklog
      ok `shouldBe` False
      doesDirectoryExist (sessionDir paths sid) `shouldReturn` False

  it "listSessionsWithStatus skips a corrupt session.json" $
    withEmptyState $ \paths -> do
      let good = sidOf "20261201-120000-001"
          bad  = sidOf "20261201-120000-002"
      saveSessionMeta paths (metaFor good)
      createDirectoryIfMissing True (sessionDir paths bad)
      writeFile (sessionDir paths bad </> "session.json") "{not json"
      rows <- listSessionsWithStatus paths
      map (smId . snd) rows `shouldBe` [good]

  it "listSessions hides only archived (every other status stays)" $
    withEmptyState $ \paths -> do
      forM_ (zip [1 :: Int ..] [minBound .. maxBound :: SessionStatus]) $ \(n, s) -> do
        let sid = sidOf ("20261201-120000-0" <> T.pack (show n))
        saveSessionMeta paths (metaFor sid)
        void (updateSessionStatus paths sid s)
      -- archived is the only status filtered out of listSessions.
      (length <$> listSessions paths) `shouldReturn` 5
      (length <$> listArchivedSessions paths) `shouldReturn` 1

  it "orders grouped sessions by lastActive descending" $
    withEmptyState $ \paths -> do
      let older = sidOf "20261201-100000-001"
          newer = sidOf "20261201-110000-002"
      saveSessionMeta paths (metaFor older)
      saveSessionMeta paths (metaFor newer) { smLastActive = UTCTime (fromGregorian 2026 12 1) (secondsToDiffTime 64800) }
      _ <- updateSessionStatus paths older StBacklog
      _ <- updateSessionStatus paths newer StBacklog
      rows <- listSessionsWithStatus paths
      map (smId . snd) rows `shouldBe` [newer, older]

isLowerAscii :: Char -> Bool
isLowerAscii c = c `elem` ['a' .. 'z']
