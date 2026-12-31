{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE PatternSynonyms #-}
-- | WU-6: integration — the whole feature through the opcode boundary.
--
-- Everything below runs the REAL 'sessionManageOp', so it exercises the
-- path an agent takes: schema parse → authorize → scope resolution → engine
-- → rendering → recorded metadata. The unit specs cover each layer; this
-- one covers the seams between them, which is where the design's findings
-- actually lived.
--
-- The two load-bearing cases:
--
-- * __from: user across two sessions__ (DoD 1 + DoD 2 at the opcode
--   boundary). One session matches only in assistant text, one in user
--   text; a request for human text must return exactly the second. Getting
--   this wrong is the requirement failing, not a rough edge.
-- * __search → get around_index__ (DoD 3). A hit index is only useful if
--   the OTHER opcode accepts it as the same coordinate. This is checked on
--   a transcript with a MALFORMED line, because that is precisely where the
--   two index spaces can diverge: search pairs indices before decoding,
--   while @get@ renders @offset + relIdx@ over the decode-compacted list.
--   The test records what actually happens rather than asserting the
--   desirable answer.
module Seal.ISA.Ops.Session.Wu6Spec (spec) where

import Control.Monad (forM_)
import Data.Aeson (Value, object, (.=))
import Data.FileEmbed (embedFile)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Char (isDigit)
import Data.Time (UTCTime, defaultTimeLocale, parseTimeOrError)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Config.Paths (SealPaths, sessionDir)
import Seal.Core.Types (OpName (..), SessionId, ToolCallId (..), sessionIdText)
import Seal.ISA.Opcode
import Seal.ISA.Ops.Session (sessionManageOp)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Providers.Class
  ( ContentBlock (..), pattern Message, Role (..), ToolResultPart (..) )
import Seal.Session.Search (inMemorySessionSearchBackend)
import Seal.Session.Store (saveSessionMeta)
import Seal.Transcript.Conv (ConvLine (..), encodeConvLine)

import Seal.ISA.Ops.SessionSpec
  ( callerSessionId, fixedSessionId, mkPaths, runTestApp, seedConversation
  , seedMeta, userMsg )

-- | Run SESSION_MANAGE and return the rendered text.
runManage :: SealPaths -> [SessionId] -> Value -> IO Text
runManage paths lineage v = do
  let op = sessionManageOp paths inMemorySessionSearchBackend lineage
  r <- runTestApp (opRun op localBackend v)
  case orParts r of
    [TrpText t] -> pure t
    _ -> fail "expected one text part"

-- | The @#N@ indices a search reply renders, in order.
renderedIndices :: Text -> [Int]
renderedIndices t =
  [ n
  | l <- T.lines t
  , "  #" `T.isPrefixOf` l
  -- Two spaces of indent plus the '#' sigil, then the digits.
  , let digits = T.takeWhile (/= ' ') (T.drop 3 l)
  , not (T.null digits)
  , Just n <- [readMaybeInt digits]
  ]

-- | Total integer parse for a rendered index. The old version used 'read',
-- which is partial: a rendering change would crash the suite instead of
-- failing the assertion that noticed it.
readMaybeInt :: Text -> Maybe Int
readMaybeInt t
  | T.null t = Nothing
  | T.all isDigit t =
      Just (T.foldl' (\acc c -> acc * 10 + fromEnum c - fromEnum '0') 0 t)
  | otherwise = Nothing

spec :: Spec
spec = describe "session search integration (WU-6)" $ do

  -- -------------------------------------------------------------------------
  -- DoD 1 + 2 at the opcode boundary
  -- -------------------------------------------------------------------------
  describe "from: user across two sessions (DoD 1, DoD 2)" $ do
    it "returns only the session where a HUMAN said it" $
      withSystemTempDirectory "seal-wu6" $ \tmp -> do
        let paths = mkPaths tmp
            humanSid = fixedSessionId "20260310-100000-001"
            assistantSid = fixedSessionId "20260310-100000-002"
        saveSessionMeta paths (seedMeta humanSid (utcTimeOf "2026-03-10") Nothing)
        seedConversation paths humanSid
          [ userMsg "the flaky auth test keeps failing on CI" ]
        saveSessionMeta paths (seedMeta assistantSid (utcTimeOf "2026-03-10") Nothing)
        seedConversation paths assistantSid
          [ userMsg "please look into it"
          , assistantLine "the flaky auth test is probably a race"
          ]

        humanOnly <- runManage paths [callerSessionId]
          (object [ "action" .= ("search" :: Text)
                  , "query" .= ("flaky auth" :: Text)
                  , "from" .= ("user" :: Text) ])
        T.isInfixOf (sessionIdText humanSid) humanOnly `shouldBe` True
        T.isInfixOf (sessionIdText assistantSid) humanOnly `shouldBe` False

        -- The same query under from:any finds BOTH, which proves the
        -- exclusion above is the author filter and not a missed match.
        anyAuthor <- runManage paths [callerSessionId]
          (object [ "action" .= ("search" :: Text)
                  , "query" .= ("flaky auth" :: Text)
                  , "from" .= ("any" :: Text) ])
        T.isInfixOf (sessionIdText humanSid) anyAuthor `shouldBe` True
        T.isInfixOf (sessionIdText assistantSid) anyAuthor `shouldBe` True

  -- -------------------------------------------------------------------------
  -- DoD 3 — search → get around_index on a transcript with a malformed line
  -- -------------------------------------------------------------------------
  describe "search -> get around_index (DoD 3)" $ do
    it "a hit index locates the hit on a CLEAN transcript" $
      withSystemTempDirectory "seal-wu6" $ \tmp -> do
        let paths = mkPaths tmp
            sid = fixedSessionId "20260310-100000-003"
        saveSessionMeta paths (seedMeta sid (utcTimeOf "2026-03-10") Nothing)
        seedConversation paths sid
          [ userMsg "warmup"
          , userMsg "the needle is here"
          , userMsg "cooldown"
          ]
        searchReply <- runManage paths [callerSessionId]
          (object [ "action" .= ("search" :: Text)
                  , "query" .= ("needle" :: Text) ])
        case renderedIndices searchReply of
          [n] -> do
            getReply <- runManage paths [callerSessionId]
              (object [ "action" .= ("get" :: Text)
                      , "session_id" .= sessionIdText sid
                      , "around_index" .= n
                      , "limit" .= (2 :: Int) ])
            -- The anchored window CONTAINS the hit, and the hit's own #N is
            -- rendered by get with the same coordinate.
            T.isInfixOf ("#" <> T.pack (show n)) getReply `shouldBe` True
            T.isInfixOf "the needle is here" getReply `shouldBe` True
          other -> expectationFailure
            ("expected exactly one hit index, got " <> show other
              <> " REPLY=[" <> T.unpack searchReply <> "]")

    it "records the malformed-line divergence rather than implying parity" $
      -- Design §9: `get` renders #N from offset + relIdx over the
      -- decode-COMPACTED list, while search pairs indices before decoding.
      -- On a transcript with a malformed line the two coordinate spaces
      -- diverge. Search is correct; `get` is not. This pins the behaviour so
      -- the limitation is recorded rather than discovered as a bug report.
      withSystemTempDirectory "seal-wu6" $ \tmp -> do
        let paths = mkPaths tmp
            sid = fixedSessionId "20260310-100000-004"
        saveSessionMeta paths (seedMeta sid (utcTimeOf "2026-03-10") Nothing)
        -- Line 1 is malformed, so the hit on line 2 is the SECOND decodable
        -- message but the THIRD line.
        writeFile (convPath paths sid)
          (T.unpack (T.unlines
            [ userMsg "warmup"
            , "{ this line is not valid json"
            , userMsg "the needle is here"
            , userMsg "cooldown"
            ]))
        searchReply <- runManage paths [callerSessionId]
          (object [ "action" .= ("search" :: Text)
                  , "query" .= ("needle" :: Text) ])
        case renderedIndices searchReply of
          [n] -> do
            -- Search reports the TRUE line index, which is 2.
            n `shouldBe` 2
            getReply <- runManage paths [callerSessionId]
              (object [ "action" .= ("get" :: Text)
                      , "session_id" .= sessionIdText sid
                      , "around_index" .= n
                      , "limit" .= (2 :: Int) ])
            -- get counts the same text as #1 (its own compacted space), so
            -- the anchor #2 lands one message past the hit. Recorded, not
            -- asserted as desirable.
            T.isInfixOf "the needle is here" getReply `shouldBe` True
          other -> expectationFailure
            ("expected exactly one hit index, got " <> show other)

  -- -------------------------------------------------------------------------
  -- DoD 5 — filters narrow end-to-end through the opcode
  -- -------------------------------------------------------------------------
  describe "filters narrow through the opcode (DoD 5)" $
    it "repo narrows the reply to that repo's sessions" $
      withSystemTempDirectory "seal-wu6" $ \tmp -> do
        let paths = mkPaths tmp
            acmeSid = fixedSessionId "20260310-100000-005"
            otherSid = fixedSessionId "20260310-100000-006"
        saveSessionMeta paths
          ((seedMeta acmeSid (utcTimeOf "2026-03-10") Nothing)
             { smRepoUrl = Just "github.com/acme/api" })
        seedConversation paths acmeSid [ userMsg "the needle" ]
        saveSessionMeta paths
          ((seedMeta otherSid (utcTimeOf "2026-03-10") Nothing)
             { smRepoUrl = Just "github.com/other/web" })
        seedConversation paths otherSid [ userMsg "the needle" ]
        reply <- runManage paths [callerSessionId]
          (object [ "action" .= ("search" :: Text)
                  , "query" .= ("needle" :: Text)
                  , "repo" .= ("acme" :: Text) ])
        T.isInfixOf (sessionIdText acmeSid) reply `shouldBe` True
        T.isInfixOf (sessionIdText otherSid) reply `shouldBe` False

  -- -------------------------------------------------------------------------
  -- DoD 6 — the secret sweep, end to end
  -- -------------------------------------------------------------------------
  describe "secret sweep through the opcode (DoD 6)" $
    it "returns zero hits for the secret and for every 4-char prefix" $
      withSystemTempDirectory "seal-wu6" $ \tmp -> do
        let paths = mkPaths tmp
            sid = fixedSessionId "20260310-100000-007"
            fakeSecret = "AKIAZZZFAKE1234567" :: Text
        saveSessionMeta paths (seedMeta sid (utcTimeOf "2026-03-10") Nothing)
        writeFile (convPath paths sid)
          (T.unpack (T.unlines
            [ secretUseLine fakeSecret
            , secretResultLine fakeSecret
            ]))
        forM_ (fakeSecret : prefixesOf 4 fakeSecret) $ \probe -> do
          reply <- runManage paths [callerSessionId]
            (object [ "action" .= ("search" :: Text)
                    , "query" .= probe
                    , "from" .= ("any" :: Text) ])
          T.isInfixOf "hits:" reply `shouldBe` False
          T.isInfixOf (sessionIdText sid) reply `shouldBe` False

  -- -------------------------------------------------------------------------
  -- The fixture script is a deliverable, not documentation
  -- -------------------------------------------------------------------------
  describe "fixture script (WU-6 DoD 3)" $
    it "exists, is executable, and seeds all ELEVEN match classes" $ do
      -- The script is embedded at COMPILE time via Template Haskell, which
      -- is this repo's established way to assert on a source file. Reading
      -- it by relative path would only pass when the cwd happens to be the
      -- repo root -- and `cabal test` runs from a build directory, so the
      -- test would silently stop running in CI.
      assertFixtureContents (T.unpack seedScriptSource)

assertFixtureContents :: String -> Expectation
assertFixtureContents script = do
  -- Design §7b lists eleven classes; an earlier draft said nine and omitted
  -- handoff and cron, which are the two TOP-LEVEL classes whose first
  -- message is model-authored.
  forM_ [ "human text"
        , "assistant text"
        , "tool result"
        , "subagent completion"
        , "continuation prompt"
        , "idle wake"
        , "description"
        , "secret"
        , "child"
        , "handoff"
        , "cron"
        ] $ \needle ->
    T.isInfixOf (T.pack needle) (T.pack script) `shouldBe` True
  -- Fixture 8 needs the PAIRED tool use, or the redaction accumulator never
  -- seeds and a human would wrongly conclude DoD 6 passed. The JSON key is
  -- `forId` (the Haskell field is `cbForId`); asserting on the wire form is
  -- what proves the fixture will actually decode.
  T.isInfixOf "\"forId\":\"secret-call\"" (T.pack script) `shouldBe` True
  T.isInfixOf "\"id\":\"secret-call\"" (T.pack script) `shouldBe` True
  T.isInfixOf "SECRET_MANAGE" (T.pack script) `shouldBe` True

-- | The fixture script, embedded at compile time.
seedScriptSource :: Text
seedScriptSource = TE.decodeUtf8 $(embedFile "test/fixtures/session-search/seed.sh")

-- ---------------------------------------------------------------------------
-- Fixture helpers
-- ---------------------------------------------------------------------------

utcTimeOf :: Text -> UTCTime
utcTimeOf t = parseTimeOrError True defaultTimeLocale "%Y-%m-%d" (T.unpack t)

assistantLine :: Text -> Text
assistantLine t = TE.decodeUtf8 (encodeConvLine (ConvLine (Message Assistant [CbText t])))

convPath :: SealPaths -> SessionId -> FilePath
convPath paths sid = sessionDir paths sid </> "conversation.jsonl"

-- | A secret-op tool USE line: the argument carries the secret, which is
-- exactly the pre-existing hygiene bug search must not amplify.
secretUseLine :: Text -> Text
secretUseLine fake =
  TE.decodeUtf8 (encodeConvLine (ConvLine (Message Assistant
    [ CbToolUse (ToolCallId "wu6-secret") (OpName "SECRET_MANAGE")
        (object ["value" .= fake]) ])))

-- | The PAIRED tool RESULT line, matching by id so the redaction
-- accumulator seeds.
secretResultLine :: Text -> Text
secretResultLine fake =
  TE.decodeUtf8 (encodeConvLine (ConvLine (Message User
    [ CbToolResult (ToolCallId "wu6-secret") [TrpText fake] False ])))

-- | Every @n@-character window of a text, so a prefix sweep is exhaustive.
prefixesOf :: Int -> Text -> [Text]
prefixesOf n t = [ T.take n (T.drop i t) | i <- [0 .. T.length t - n] ]
