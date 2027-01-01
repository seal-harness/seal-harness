{-# LANGUAGE OverloadedStrings #-}
-- | The session's own title: the pure normaliser, the @own-title@ marker file,
-- and the guarded write.
--
-- Tests are grouped by the invariant they defend:
--
-- * the pure rule ('normalizeSessionTitle') — one short line, no control or
--   bidi characters, at most 80 characters, idempotent, and never a title with
--   no letter or number;
-- * the tolerant reader ('readOwnTitle') — nothing about one odd file may
--   throw on the @lists@ path, and no link may be followed out of the session
--   directory;
-- * the atomic writer ('writeOwnTitle') — a half-written title must never
--   exist, 0600 in a 0700 directory, no temp file left;
-- * the guard ('setOwnTitle') — a person's title wins, and a refusal writes
--   nothing and leaves @session.json@ byte-unchanged.
module Seal.Session.TitleSpec (spec) where

import Control.Exception (evaluate)
import Data.Aeson qualified as A
import Data.Bits ((.&.))
import Data.ByteString qualified as BS
import Data.Char (GeneralCategory (..), generalCategory, isControl)
import Data.Either (fromRight)
import Data.List (sort)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime (..), fromGregorian, secondsToDiffTime)
import System.Directory
  ( createDirectoryIfMissing, doesFileExist, listDirectory )
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files
  ( createNamedPipe, createSymbolicLink, fileMode, getFileStatus )
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, elements, forAll, frequency, listOf)

import Seal.Config.Paths
  ( SealPaths (..), sessionDir, sessionMetaPath, sessionOwnTitlePath )
import Seal.Core.Types (SessionId, mkSessionId)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (saveSessionMeta, updateSessionDescription)
import Seal.Session.Title
  ( OwnTitleOutcome (..), normalizeSessionTitle, readOwnTitle, sessionTitleMaxChars
  , setOwnTitle, writeOwnTitle )
import Seal.Util.StrictIO (decodeFileStrict)

sampleTime :: UTCTime
sampleTime = UTCTime (fromGregorian 2026 11 17) (secondsToDiffTime 0)

-- ---------------------------------------------------------------------------
-- Character fixtures (T.singleton avoids hex-escape continuation surprises)
-- ---------------------------------------------------------------------------

esc, nul, rlo, zwsp, zwnj, zwj, ls, ps, combining, privUse :: Text
esc       = T.singleton '\ESC'
nul       = T.singleton '\NUL'
rlo       = T.singleton '\x202E'
zwsp      = T.singleton '\x200B'
zwnj      = T.singleton '\x200C'
zwj       = T.singleton '\x200D'
ls        = T.singleton '\x2028'
ps        = T.singleton '\x2029'
combining = T.singleton '\x0301'
privUse   = T.singleton '\xE000'

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------

sid :: SessionId
sid = fromRight (error "invalid session id fixture") (mkSessionId "20260101-000000-000")

-- | An invalid 'SessionId', built through @FromJSON@ — the constructor is
-- hidden, so this is the only way a test can hold one (and the same shape a
-- raw-constructor leak would produce).
badSid :: SessionId
badSid = fromMaybe (error "could not decode an invalid session id")
  (A.decode "\"../escape\"")

mkPaths :: FilePath -> SealPaths
mkPaths root = SealPaths
  { spHome = root, spConfig = root </> "config"
  , spState = root </> "state", spKeys = root </> "keys"
  , spCache = root </> "cache" }

freshMeta :: SessionId -> SessionMeta
freshMeta s = SessionMeta
  { smId = s
  , smProvider = "ollama"
  , smModel = "llama3"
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
  , smBranchedFrom = Nothing
  , smAgentChosen = False
  , smModelChosen = False
  , smCreatedAt = sampleTime
  , smLastActive = sampleTime
  }

-- | A temp root with one real session (a @session.json@ saved through the
-- single writer, so 'setOwnTitle' can read its meta).
withSession :: (SealPaths -> SessionId -> IO a) -> IO a
withSession act = withSystemTempDirectory "seal-title" $ \root -> do
  let paths = mkPaths root
  saveSessionMeta paths (freshMeta sid)
  act paths sid

-- ---------------------------------------------------------------------------
-- Generators
-- ---------------------------------------------------------------------------

-- | A title-shaped string of at most 300 characters: letters, digits, the
-- whitespace characters that matter, the dropped categories, the kept
-- joiners, and some arbitrary Unicode.
genTitle :: Gen Text
genTitle = T.take 300 . T.pack <$> listOf genChar
  where
    genChar = frequency
      [ (6, elements ['a' .. 'z'])
      , (2, elements ['A' .. 'Z'])
      , (2, elements ['0' .. '9'])
      , (3, elements (" \t\n\r\f\v" :: String))
      , (1, elements "\x00\x1b\x7f\x85\x200b\x202e\x2028\x2029\x200c\x200d")
      , (2, elements ("!-.,;:?" :: String))
      , (1, elements "\x0301\x05b0\xe000\xfffd")
      ]

-- ---------------------------------------------------------------------------
-- Spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = describe "Seal.Session.Title" $ do
  describe "sessionTitleMaxChars" $
    it "is 80" $ sessionTitleMaxChars `shouldBe` 80

  describe "normalizeSessionTitle" $ do
    it "maps a newline to a space rather than joining the words" $
      normalizeSessionTitle "fix the\nbuild" `shouldBe` Just "fix the build"

    it "collapses a run of tabs and spaces to one space" $
      normalizeSessionTitle "a \t  b" `shouldBe` Just "a b"

    it "trims leading and trailing whitespace" $
      normalizeSessionTitle "  hello there  " `shouldBe` Just "hello there"

    it "removes ESC, NUL, a bidi override and a zero-width space" $ do
      normalizeSessionTitle ("a" <> esc <> "b") `shouldBe` Just "ab"
      normalizeSessionTitle ("a" <> nul <> "b") `shouldBe` Just "ab"
      normalizeSessionTitle ("a" <> rlo <> "b") `shouldBe` Just "ab"
      normalizeSessionTitle ("a" <> zwsp <> "b") `shouldBe` Just "ab"

    it "keeps ZWNJ and ZWJ (real names and compound emoji)" $ do
      let t = "a" <> zwnj <> "b" <> zwj <> "c"
      normalizeSessionTitle t `shouldBe` Just t

    it "turns U+2028 and U+2029 into spaces" $
      normalizeSessionTitle ("a" <> ls <> "b" <> ps <> "c") `shouldBe` Just "a b c"

    it "is Nothing for an empty or whitespace-only title" $ do
      normalizeSessionTitle "" `shouldBe` Nothing
      normalizeSessionTitle "   \t\n " `shouldBe` Nothing

    it "is Nothing for a title with no letter or number" $ do
      normalizeSessionTitle "!!!" `shouldBe` Nothing
      normalizeSessionTitle (T.replicate 5 combining) `shouldBe` Nothing
      normalizeSessionTitle (privUse <> privUse) `shouldBe` Nothing
      normalizeSessionTitle (zwnj <> zwj <> zwsp) `shouldBe` Nothing

    it "returns a title of 80 characters or fewer unchanged (no ellipsis)" $ do
      let t79 = T.replicate 79 "a"
          t80 = T.replicate 80 "a"
      normalizeSessionTitle t79 `shouldBe` Just t79
      normalizeSessionTitle t80 `shouldBe` Just t80

    it "cuts a longer title to 80 characters including the ellipsis" $
      case normalizeSessionTitle (T.replicate 200 "a") of
        Nothing -> expectationFailure "expected a title"
        Just t -> do
          T.length t `shouldBe` 80
          t `shouldBe` T.replicate 79 "a" <> "…"

    it "drops the trailing space before the ellipsis" $
      case normalizeSessionTitle (T.replicate 78 "a" <> " " <> T.replicate 30 "b") of
        Nothing -> expectationFailure "expected a title"
        Just t -> do
          t `shouldBe` T.replicate 78 "a" <> "…"
          T.length t `shouldSatisfy` (<= 80)

    -- The letter/number check must run AFTER the cut, or the result would not
    -- be a fixed point: "!"*79 ++ "ok" would pass the check and then cut to an
    -- all-punctuation title, which re-normalizing refuses.
    it "refuses a title whose letters are cut away (\"!\"*79 ++ \"ok\")" $
      normalizeSessionTitle (T.replicate 79 "!" <> "ok") `shouldBe` Nothing

    prop "never yields Just \"\"" $
      forAll genTitle $ \t -> normalizeSessionTitle t /= Just ""

    prop "never exceeds the 80-character bound" $
      forAll genTitle $ \t -> maybe True ((<= sessionTitleMaxChars) . T.length)
                                 (normalizeSessionTitle t)

    prop "is idempotent" $
      forAll genTitle $ \t ->
        (normalizeSessionTitle t >>= normalizeSessionTitle)
          == normalizeSessionTitle t

    prop "leaves no control, format or separator character behind" $
      forAll genTitle $ \t -> maybe True (T.all harmless) (normalizeSessionTitle t)

    prop "leaves no double space and no leading or trailing space" $
      forAll genTitle $ \t ->
        maybe True noStraySpace (normalizeSessionTitle t)

    prop "always yields a title with at least one letter or number" $
      forAll genTitle $ \t ->
        maybe True (T.any isLetterOrNumber) (normalizeSessionTitle t)

  describe "sessionOwnTitlePath" $ do
    it "is <sessionDir>/own-title" $
      sessionOwnTitlePath (mkPaths "/h") sid
        `shouldBe` "/h/state/sessions/20260101-000000-000/own-title"

    -- The write path's assert, mirroring 'sessionWorkdir'.
    it "asserts on an invalid session id" $
      evaluate (sessionOwnTitlePath (mkPaths "/h") badSid)
        `shouldThrow` anyErrorCall

  describe "readOwnTitle" $ do
    it "is Nothing when there is no own-title file" $
      withSession $ \paths s ->
        readOwnTitle paths s `shouldReturn` Nothing

    it "round-trips a written title" $
      withSession $ \paths s -> do
        writeOwnTitle paths s "Flaky auth test in CI"
        readOwnTitle paths s `shouldReturn` Just "Flaky auth test in CI"

    it "reads a blank file as Nothing" $
      withSession $ \paths s -> do
        writeFile (sessionOwnTitlePath paths s) ""
        readOwnTitle paths s `shouldReturn` Nothing

    it "reads a file holding invalid UTF-8 as Nothing instead of throwing" $
      withSession $ \paths s -> do
        BS.writeFile (sessionOwnTitlePath paths s)
          (BS.pack [0x61, 0x62, 0xff, 0xfe, 0x80])
        readOwnTitle paths s `shouldReturn` Nothing

    it "reads a file over 4 KiB as Nothing" $
      withSession $ \paths s -> do
        BS.writeFile (sessionOwnTitlePath paths s)
          (TE.encodeUtf8 (T.replicate 5000 "a"))
        readOwnTitle paths s `shouldReturn` Nothing

    it "reads a 4096-byte file (normalized and cut to 80)" $
      withSession $ \paths s -> do
        BS.writeFile (sessionOwnTitlePath paths s)
          (TE.encodeUtf8 (T.replicate 4096 "a"))
        readOwnTitle paths s `shouldReturn` Just (T.replicate 79 "a" <> "…")

    it "reads an invalid session id as Nothing without throwing" $
      readOwnTitle (mkPaths "/h") badSid `shouldReturn` Nothing

    -- A planted link must not surface another ~/.seal file in the rail.
    it "reads a symlink as Nothing and never follows it" $
      withSystemTempDirectory "seal-title" $ \root -> do
        let paths = mkPaths root
            secret = root </> "secret"
            link = sessionOwnTitlePath paths sid
        saveSessionMeta paths (freshMeta sid)
        writeFile secret "Another file's contents"
        createSymbolicLink secret link
        readOwnTitle paths sid `shouldReturn` Nothing

    it "reads a directory at own-title as Nothing" $
      withSystemTempDirectory "seal-title" $ \root -> do
        let paths = mkPaths root
        saveSessionMeta paths (freshMeta sid)
        createDirectoryIfMissing True (sessionOwnTitlePath paths sid)
        readOwnTitle paths sid `shouldReturn` Nothing

    it "reads a FIFO at own-title as Nothing" $
      withSystemTempDirectory "seal-title" $ \root -> do
        let paths = mkPaths root
        saveSessionMeta paths (freshMeta sid)
        createNamedPipe (sessionOwnTitlePath paths sid) 0o600
        readOwnTitle paths sid `shouldReturn` Nothing

  describe "writeOwnTitle" $ do
    it "creates the file 0600 in a 0700 directory" $
      withSession $ \paths s -> do
        writeOwnTitle paths s "Flaky auth test in CI"
        titleMode <- fileMode <$> getFileStatus (sessionOwnTitlePath paths s)
        dirMode   <- fileMode <$> getFileStatus (sessionDir paths s)
        (titleMode .&. 0o777) `shouldBe` 0o600
        (dirMode   .&. 0o777) `shouldBe` 0o700

    it "leaves no temp file behind" $
      withSession $ \paths s -> do
        writeOwnTitle paths s "First title"
        writeOwnTitle paths s "Second title"
        names <- listDirectory (sessionDir paths s)
        sort names `shouldBe` ["own-title", "session.json"]

    it "replaces an earlier title" $
      withSession $ \paths s -> do
        writeOwnTitle paths s "First title"
        writeOwnTitle paths s "Second title"
        readOwnTitle paths s `shouldReturn` Just "Second title"

    it "creates the session directory 0700 when it is missing" $
      withSystemTempDirectory "seal-title" $ \root -> do
        let paths = mkPaths root
        writeOwnTitle paths sid "Flaky auth test in CI"
        dirMode <- fileMode <$> getFileStatus (sessionDir paths sid)
        (dirMode .&. 0o777) `shouldBe` 0o700

    it "asserts on an invalid session id" $
      withSession $ \paths _ ->
        evaluate' (writeOwnTitle paths badSid "x") `shouldThrow` anyErrorCall

  describe "setOwnTitle" $ do
    it "sets a title on a fresh session and writes the file" $
      withSession $ \paths s -> do
        out <- setOwnTitle paths s "Flaky auth test in CI"
        out `shouldBe` OwnTitleSet "Flaky auth test in CI"
        readOwnTitle paths s `shouldReturn` Just "Flaky auth test in CI"

    it "refuses when the person has named the session, writing no file" $
      withSession $ \paths s -> do
        _ <- updateSessionDescription paths s (Just "Auth refactor")
        namedBytes <- BS.readFile (sessionMetaPath paths s)
        out <- setOwnTitle paths s "Flaky auth test in CI"
        out `shouldBe` OwnTitleRefused
        doesFileExist (sessionOwnTitlePath paths s) `shouldReturn` False
        BS.readFile (sessionMetaPath paths s) `shouldReturn` namedBytes

    it "allows a whitespace-only person description" $
      withSession $ \paths s -> do
        _ <- updateSessionDescription paths s (Just "   ")
        out <- setOwnTitle paths s "Flaky auth test in CI"
        out `shouldBe` OwnTitleSet "Flaky auth test in CI"

    it "lets a second retitle replace the first" $
      withSession $ \paths s -> do
        _ <- setOwnTitle paths s "First title"
        out <- setOwnTitle paths s "Second title"
        out `shouldBe` OwnTitleSet "Second title"
        readOwnTitle paths s `shouldReturn` Just "Second title"

    it "refuses after a person's rename" $
      withSession $ \paths s -> do
        _ <- updateSessionDescription paths s (Just "Mine")
        out <- setOwnTitle paths s "Theirs"
        out `shouldBe` OwnTitleRefused
        doesFileExist (sessionOwnTitlePath paths s) `shouldReturn` False

    it "applies again once the person clears their title" $
      withSession $ \paths s -> do
        _ <- updateSessionDescription paths s (Just "Mine")
        out1 <- setOwnTitle paths s "Theirs"
        out1 `shouldBe` OwnTitleRefused
        _ <- updateSessionDescription paths s Nothing
        out2 <- setOwnTitle paths s "Theirs"
        out2 `shouldBe` OwnTitleSet "Theirs"

    it "is OwnTitleUnreadable for a zero-width-only title and writes no file" $
      withSession $ \paths s -> do
        out <- setOwnTitle paths s (zwsp <> zwnj)
        out `shouldBe` OwnTitleUnreadable
        doesFileExist (sessionOwnTitlePath paths s) `shouldReturn` False

    it "stores at most 80 characters for an over-long title" $
      withSession $ \paths s -> do
        out <- setOwnTitle paths s (T.replicate 200 "a")
        out `shouldBe` OwnTitleSet (T.replicate 79 "a" <> "…")
        raw <- BS.readFile (sessionOwnTitlePath paths s)
        T.length (TE.decodeUtf8 raw) `shouldSatisfy` (<= 80)

    it "is OwnTitleNoSession for a missing session" $
      withSystemTempDirectory "seal-title" $ \root -> do
        let paths = mkPaths root
        out <- setOwnTitle paths sid "Flaky auth test in CI"
        out `shouldBe` OwnTitleNoSession
        doesFileExist (sessionOwnTitlePath paths sid) `shouldReturn` False

    -- The invariant, as a test: the session's write path never touches
    -- smDescription.
    it "leaves a set smDescription byte-unchanged" $
      withSession $ \paths s -> do
        _ <- updateSessionDescription paths s (Just "Mine")
        metaBefore <- BS.readFile (sessionMetaPath paths s)
        out <- setOwnTitle paths s "Flaky auth test in CI"
        out `shouldBe` OwnTitleRefused
        metaAfter <- BS.readFile (sessionMetaPath paths s)
        metaAfter `shouldBe` metaBefore
        mMeta <- decodeFileStrict (sessionMetaPath paths s)
        fmap smDescription mMeta `shouldBe` Just (Just "Mine")

    -- A hand-written blank description counts as not named (the same
    -- tolerance 'updateSessionDescription' applies on its way in).
    it "treats a whitespace-only smDescription as not named and leaves it be" $
      withSession $ \paths s -> do
        mMeta0 <- decodeFileStrict (sessionMetaPath paths s)
        case mMeta0 of
          Nothing -> expectationFailure "expected a session.json"
          Just m0 -> do
            saveSessionMeta paths m0 { smDescription = Just "   " }
            out <- setOwnTitle paths s "Flaky auth test in CI"
            out `shouldBe` OwnTitleSet "Flaky auth test in CI"
            mMeta <- decodeFileStrict (sessionMetaPath paths s)
            fmap smDescription mMeta `shouldBe` Just (Just "   ")

    -- A refusal must not disturb a title the session set earlier: clearing the
    -- person's title hands that earlier name back.
    it "leaves an earlier own-title file untouched when refused" $
      withSession $ \paths s -> do
        _ <- setOwnTitle paths s "Earlier title"
        _ <- updateSessionDescription paths s (Just "Mine")
        out <- setOwnTitle paths s "Later title"
        out `shouldBe` OwnTitleRefused
        readOwnTitle paths s `shouldReturn` Just "Earlier title"

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

-- | Force an 'IO' action that must throw. 'evaluate' alone would not force a
-- @FilePath@ (a lazily produced String) far enough to reach the assert.
evaluate' :: IO a -> IO a
evaluate' act = act >>= evaluate

-- | No character that could mislead a reader in a rail or a terminal. ZWNJ and
-- ZWJ are the two deliberate survivors.
harmless :: Char -> Bool
harmless c =
  not (isControl c)
    && c /= '\n' && c /= '\t'
    && case generalCategory c of
         Control            -> False
         Format             -> c == '\x200C' || c == '\x200D'
         LineSeparator      -> False
         ParagraphSeparator -> False
         _                  -> True

noStraySpace :: Text -> Bool
noStraySpace u =
  u == T.strip u
    && not ("  " `T.isInfixOf` u)
    && not (T.any (\c -> c == '\n' || c == '\t' || c == '\r') u)

isLetterOrNumber :: Char -> Bool
isLetterOrNumber c = case generalCategory c of
  UppercaseLetter        -> True
  LowercaseLetter        -> True
  TitlecaseLetter        -> True
  ModifierLetter         -> True
  OtherLetter            -> True
  DecimalNumber          -> True
  LetterNumber           -> True
  OtherNumber            -> True
  _                      -> False
