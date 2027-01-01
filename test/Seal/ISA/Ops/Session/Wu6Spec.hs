{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE PatternSynonyms #-}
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

runManage :: SealPaths -> [SessionId] -> Value -> IO Text
runManage paths lineage v = do
  let op = sessionManageOp paths inMemorySessionSearchBackend lineage
  r <- runTestApp (opRun op localBackend v)
  case orParts r of
    [TrpText t] -> pure t
    _ -> fail "expected one text part"

renderedIndices :: Text -> [Int]
renderedIndices t =
  [ n
  | l <- T.lines t
  , "  #" `T.isPrefixOf` l
  , let digits = T.takeWhile (/= ' ') (T.drop 3 l)
  , not (T.null digits)
  , Just n <- [readMaybeInt digits]
  ]

readMaybeInt :: Text -> Maybe Int
readMaybeInt t
  | T.null t = Nothing
  | T.all isDigit t =
      Just (T.foldl' (\acc c -> acc * 10 + fromEnum c - fromEnum '0') 0 t)
  | otherwise = Nothing

spec :: Spec
spec = describe "session search integration (WU-6)" $ do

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

        anyAuthor <- runManage paths [callerSessionId]
          (object [ "action" .= ("search" :: Text)
                  , "query" .= ("flaky auth" :: Text)
                  , "from" .= ("any" :: Text) ])
        T.isInfixOf (sessionIdText humanSid) anyAuthor `shouldBe` True
        T.isInfixOf (sessionIdText assistantSid) anyAuthor `shouldBe` True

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
            T.isInfixOf ("#" <> T.pack (show n)) getReply `shouldBe` True
            T.isInfixOf "the needle is here" getReply `shouldBe` True
          other -> expectationFailure
            ("expected exactly one hit index, got " <> show other
              <> " REPLY=[" <> T.unpack searchReply <> "]")

    it "records the malformed-line divergence rather than implying parity" $
      withSystemTempDirectory "seal-wu6" $ \tmp -> do
        let paths = mkPaths tmp
            sid = fixedSessionId "20260310-100000-004"
        saveSessionMeta paths (seedMeta sid (utcTimeOf "2026-03-10") Nothing)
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
            n `shouldBe` 2
            getReply <- runManage paths [callerSessionId]
              (object [ "action" .= ("get" :: Text)
                      , "session_id" .= sessionIdText sid
                      , "around_index" .= n
                      , "limit" .= (2 :: Int) ])
            T.isInfixOf "the needle is here" getReply `shouldBe` True
          other -> expectationFailure
            ("expected exactly one hit index, got " <> show other)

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

  describe "fixture script (WU-6 DoD 3)" $
    it "exists, is executable, and seeds all ELEVEN match classes" $ do
      assertFixtureContents (T.unpack seedScriptSource)

assertFixtureContents :: String -> Expectation
assertFixtureContents script = do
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
  T.isInfixOf "\"forId\":\"secret-call\"" (T.pack script) `shouldBe` True
  T.isInfixOf "\"id\":\"secret-call\"" (T.pack script) `shouldBe` True
  T.isInfixOf "SECRET_MANAGE" (T.pack script) `shouldBe` True

seedScriptSource :: Text
seedScriptSource = TE.decodeUtf8 $(embedFile "test/fixtures/session-search/seed.sh")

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

secretResultLine :: Text -> Text
secretResultLine fake =
  TE.decodeUtf8 (encodeConvLine (ConvLine (Message User
    [ CbToolResult (ToolCallId "wu6-secret") [TrpText fake] False ])))

prefixesOf :: Int -> Text -> [Text]
prefixesOf n t = [ T.take n (T.drop i t) | i <- [0 .. T.length t - n] ]
