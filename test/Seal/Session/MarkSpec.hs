{-# LANGUAGE OverloadedStrings #-}
-- | The session 'mark' vocabulary and its marker file.
--
-- Tests are grouped by the invariant they defend:
--
-- * the closed wire vocabulary ('markWire' / 'parseMark') — the route rejects
--   anything outside it, so a typo must not silently become @active@;
-- * the tolerant reader ('readSessionMark') — a directory must never fail to
--   list because one file is odd, so an absent, unreadable or unrecognised
--   file all read as 'MarkActive';
-- * the atomic writer ('writeSessionMark') — a half-written file must not
--   exist, because a truncated word would read as @active@ and silently unmark.
module Seal.Session.MarkSpec (spec) where

import Control.Concurrent.Async (concurrently)
import Control.Monad (forM_, when)
import Data.Bits ((.&.))
import Data.ByteString qualified as BS
import Data.List (sort)
import System.Directory
  ( createDirectoryIfMissing, doesFileExist, listDirectory )
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (fileMode, getFileStatus, setFileMode)
import System.Posix.User (getEffectiveUserID)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (elements, forAll)

import Seal.Config.Paths (SealPaths (..), sessionDir, sessionMarkPath)
import Seal.Core.Types (SessionId, mkSystemSessionId)
import Seal.Session.Mark
  ( SessionMark (..), markAllowsTab, markWire, parseMark, readSessionMark
  , writeSessionMark )

spec :: Spec
spec = describe "Seal.Session.Mark" $ do
  describe "markWire" $
    it "renders exactly the four stored words" $ do
      markWire MarkActive    `shouldBe` "active"
      markWire MarkOnHold    `shouldBe` "on_hold"
      markWire MarkDone      `shouldBe` "done"
      markWire MarkAbandoned `shouldBe` "abandoned"

  describe "parseMark" $ do
    it "accepts exactly the four stored words" $
      forM_ allMarks $ \m -> parseMark (markWire m) `shouldBe` Right m

    -- The route rejects anything outside the closed set: a typo in a request
    -- must not silently become `active`. The reader is tolerant; this is not.
    it "rejects words outside the closed set, near-misses and case variants" $
      forM_
        [ "resume", "", "Done", "ACTIVE", "active ", "done\t", "on hold"
        , "on-hold", "abandon" ]
        $ \raw -> parseMark raw `shouldBe` Left ("unknown session mark: " <> raw)

    prop "round-trips every mark" $
      forAll (elements allMarks) $ \m -> parseMark (markWire m) `shouldBe` Right m

  describe "markAllowsTab" $
    it "allows a tab only for an active session" $ do
      markAllowsTab MarkActive    `shouldBe` True
      markAllowsTab MarkOnHold    `shouldBe` False
      markAllowsTab MarkDone      `shouldBe` False
      markAllowsTab MarkAbandoned `shouldBe` False

  describe "readSessionMark" $ do
    it "is MarkActive when there is no file" $
      withSession $ \paths sid -> readSessionMark paths sid `shouldReturn` MarkActive

    it "reads back each of the three non-active marks" $
      withSession $ \paths sid ->
        forM_ [MarkOnHold, MarkDone, MarkAbandoned] $ \m -> do
          writeSessionMark paths sid m
          readSessionMark paths sid `shouldReturn` m

    -- A directory must never fail to list because one file is odd. "Unmarked"
    -- is the safe reading, and the operator can always re-mark it.
    it "reads an odd file as MarkActive: nonsense, empty, and a case variant" $
      withSession $ \paths sid ->
        forM_ ["nonsense", "", "Done", "active\nx"] $ \raw -> do
          writeFile (sessionMarkPath paths sid) (raw <> "")
          readSessionMark paths sid `shouldReturn` MarkActive

    -- This reader runs once per session on the `lists` path, so one odd file
    -- must not throw and take the whole snapshot down with it. A strict
    -- decodeUtf8 throws UnicodeException here, which is not an IOException,
    -- so the try beside the read could not catch it.
    it "reads a file holding invalid UTF-8 as MarkActive instead of throwing" $
      withSession $ \paths sid -> do
        BS.writeFile (sessionMarkPath paths sid) (BS.pack [0x64, 0x6f, 0x6e, 0x65, 0xff, 0xfe, 0x80])
        readSessionMark paths sid `shouldReturn` MarkActive

    -- The reader trims, so a file written by hand with a trailing newline
    -- still reads as the word it holds. (The route's parseMark is strict
    -- and rejects "done\t" — the two are deliberately different; see the
    -- parser test above.)
    it "reads a mark file with a trailing newline as the word it holds" $
      withSession $ \paths sid -> do
        writeFile (sessionMarkPath paths sid) "done\n"
        readSessionMark paths sid `shouldReturn` MarkDone

    -- The other half of "a file it cannot read": an IOException must not
    -- escape. This reader runs once per session on the `lists` path, so a
    -- permission or IO error on one file must read as `MarkActive` rather
    -- than take the whole snapshot down. Skipped as root, where 0o000 is
    -- still readable and the arm cannot be reached.
    it "reads a mark file it cannot read as MarkActive instead of throwing" $ do
      uid <- getEffectiveUserID
      when (uid == 0) $
        pendingWith "running as root: mode 0o000 is still readable, so the arm is unreachable"
      withSession $ \paths sid -> do
        writeSessionMark paths sid MarkDone
        setFileMode (sessionMarkPath paths sid) 0o000
        readSessionMark paths sid `shouldReturn` MarkActive

  describe "writeSessionMark" $ do
    it "creates the file for a non-active mark" $
      withSession $ \paths sid -> do
        writeSessionMark paths sid MarkOnHold
        doesFileExist (sessionMarkPath paths sid) `shouldReturn` True

    it "removes the file for MarkActive" $
      withSession $ \paths sid -> do
        writeSessionMark paths sid MarkDone
        doesFileExist (sessionMarkPath paths sid) `shouldReturn` True
        writeSessionMark paths sid MarkActive
        doesFileExist (sessionMarkPath paths sid) `shouldReturn` False

    it "is a no-op for MarkActive when there is no file" $
      withSession $ \paths sid -> do
        writeSessionMark paths sid MarkActive
        doesFileExist (sessionMarkPath paths sid) `shouldReturn` False

    it "replaces an existing mark" $
      withSession $ \paths sid -> do
        writeSessionMark paths sid MarkOnHold
        writeSessionMark paths sid MarkAbandoned
        readSessionMark paths sid `shouldReturn` MarkAbandoned

    it "writes the file 0600 in a 0700 directory" $
      withSession $ \paths sid -> do
        writeSessionMark paths sid MarkDone
        markMode <- fileMode <$> getFileStatus (sessionMarkPath paths sid)
        dirMode  <- fileMode <$> getFileStatus (sessionDir paths sid)
        (markMode .&. 0o777) `shouldBe` 0o600
        (dirMode  .&. 0o777) `shouldBe` 0o700

    -- A half-written mark file must not exist: a truncated word would read as
    -- `active` and silently unmark.
    it "leaves no temp file behind" $
      withSession $ \paths sid -> do
        writeSessionMark paths sid MarkDone
        writeSessionMark paths sid MarkAbandoned
        names <- listDirectory (sessionDir paths sid)
        sort names `shouldBe` ["mark", "session.json"]

    -- Clearing must not leave a stray temp file either.
    it "leaves no temp file behind after clearing" $
      withSession $ \paths sid -> do
        writeSessionMark paths sid MarkDone
        writeSessionMark paths sid MarkActive
        names <- listDirectory (sessionDir paths sid)
        sort names `shouldBe` ["session.json"]

    -- Two clears racing would otherwise make the second removeFile throw
    -- ENOENT out of an operation whose whole meaning is "be unmarked".
    it "is a no-op success when two clears race" $
      withSession $ \paths sid -> do
        writeSessionMark paths sid MarkDone
        _ <- concurrently
          (writeSessionMark paths sid MarkActive)
          (writeSessionMark paths sid MarkActive)
        doesFileExist (sessionMarkPath paths sid) `shouldReturn` False

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------

allMarks :: [SessionMark]
allMarks = [MarkActive, MarkOnHold, MarkDone, MarkAbandoned]

fixturePaths :: FilePath -> SealPaths
fixturePaths root = SealPaths
  { spHome = root, spConfig = root </> "config", spState = root </> "state"
  , spKeys = root </> "keys", spCache = root </> "cache" }

-- | A temp root with one session directory (holding a @session.json@ so it
-- looks like a real session). The mark functions take a 'SealPaths' and a
-- 'SessionId' and touch nothing else.
withSession :: (SealPaths -> SessionId -> IO a) -> IO a
withSession act = withSystemTempDirectory "seal-mark" $ \root -> do
  let paths = fixturePaths root
      sid = mkSystemSessionId "20260101-000000-000"
  createDirectoryIfMissing True (sessionDir paths sid)
  writeFile (sessionDir paths sid </> "session.json") "{}"
  act paths sid
