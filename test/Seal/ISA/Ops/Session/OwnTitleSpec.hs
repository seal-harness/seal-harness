{-# LANGUAGE OverloadedStrings #-}
-- | WU-2: @SESSION_MANAGE action="retitle"@ — the opcode, its authorize gate,
-- its result shapes, the schema and description, and the child-registry
-- narrowing that keeps a sub-agent out of it.
--
-- Every handler test goes through the REAL 'sessionManageOp', so the wiring
-- (action dispatch, lineage-head targeting, 'setOwnTitle') is exercised as
-- shipped. The authorize tests call 'opAuthorize' directly because refusal
-- there is the contract: a malformed call never reaches the handler.
module Seal.ISA.Ops.Session.OwnTitleSpec (spec) where

import Control.Monad (forM_)
import Data.Aeson (Value (..), object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key (fromText)
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime, defaultTimeLocale, parseTimeOrError)
import System.Directory (doesFileExist)
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Config.Paths (SealPaths, sessionOwnTitlePath)
import Seal.Core.Types (SessionId, sessionIdText)
import Seal.ISA.Opcode
import Seal.ISA.Ops.Session
import Seal.ISA.Ops.SessionSpec
  ( callerSessionId, fixedSessionId, mkPaths, runTestApp, seedMeta )
import Seal.Providers.Class (ToolResultPart (..))
import Seal.Session.Meta (SessionMeta (..), readSessionMeta)
import Seal.Session.Search (inMemorySessionSearchBackend)
import Seal.Session.Store (saveSessionMeta)
import Seal.Session.Title (readOwnTitle)

spec :: Spec
spec = describe "SESSION_MANAGE action=retitle (WU-2)" $ do
  describe "authorizeRetitle (parsing and the key allow-list)" $ do
    it "accepts {action, title}" $ do
      let op = manageOpFor (mkPaths "/tmp/x")
      opAuthorize op (object [ "action" .= ("retitle" :: Text), "title" .= ("ok" :: Text) ])
        `shouldBe` Right ()

    it "leaves the unknown-action message unchanged" $ do
      let op = manageOpFor (mkPaths "/tmp/x")
      opAuthorize op (object [ "action" .= ("frobnicate" :: Text) ])
        `shouldBe` Left "unknown session action: frobnicate"

    it "refuses a missing, non-string or blank title" $ do
      let op = manageOpFor (mkPaths "/tmp/x")
      opAuthorize op (object [ "action" .= ("retitle" :: Text) ])
        `shouldBe` Left "retitle requires {title:string}"
      forM_ ([42 :: Int] :: [Int]) $ \n ->
        opAuthorize op (object [ "action" .= ("retitle" :: Text), "title" .= n ])
          `shouldBe` Left "retitle requires {title:string}"
      opAuthorize op (object [ "action" .= ("retitle" :: Text), "title" .= Null ])
        `shouldBe` Left "retitle requires {title:string}"
      opAuthorize op (object [ "action" .= ("retitle" :: Text), "title" .= ([1, 2] :: [Int]) ])
        `shouldBe` Left "retitle requires {title:string}"
      forM_ ["", "   ", "\n\t"] $ \bad ->
        opAuthorize op (object [ "action" .= ("retitle" :: Text), "title" .= (bad :: Text) ])
          `shouldBe` Left "retitle: the title must not be blank"

    it "refuses every extra key — the key set is allow-listed, not deny-listed" $
      withCaller $ \paths -> do
        let op = manageOpFor paths
        forM_ ["session_id", "sessionId", "sessionID", "id", "target", "session", "nonsense"] $
          \k -> opAuthorize op (object
            [ "action" .= ("retitle" :: Text)
            , fromText k .= ("x" :: Text)
            , "title" .= ("ok" :: Text) ])
            `shouldBe` Left "retitle names only this session and takes no other field"
        doesFileExist (sessionOwnTitlePath paths callerSessionId) `shouldReturn` False

    it "a session_id naming another existing session is refused at opAuthorize" $
      withCaller $ \paths -> do
        let other = fixedSessionId "20260302-120000-777"
        saveSessionMeta paths (seedMeta other (utcTimeOf "2026-03-02") Nothing)
        let op = manageOpFor paths
        opAuthorize op (object
          [ "action" .= ("retitle" :: Text)
          , "session_id" .= sessionIdText other
          , "title" .= ("Hijack" :: Text) ])
          `shouldBe` Left "retitle names only this session and takes no other field"
        doesFileExist (sessionOwnTitlePath paths other) `shouldReturn` False
        readOwnTitle paths other `shouldReturn` Nothing
        readOwnTitle paths callerSessionId `shouldReturn` Nothing

  describe "applied" $ do
    it "sets the title, reports applied=true, and writes the own-title file" $
      withCaller $ \paths -> do
        r <- runManage paths [callerSessionId] (object
          [ "action" .= ("retitle" :: Text), "title" .= ("Flaky auth test in CI" :: Text) ])
        orIsError r `shouldBe` False
        t <- partText r
        t `shouldBe` "Session title set to \"Flaky auth test in CI\"."
        T.length t <= 90 `shouldBe` True
        orRecorded r `shouldBe` object
          [ "session_id" .= sessionIdText callerSessionId
          , "applied" .= True
          , "title" .= ("Flaky auth test in CI" :: Text) ]
        readOwnTitle paths callerSessionId `shouldReturn` Just "Flaky auth test in CI"

    it "quotes at most 60 characters so even a 200-char title fits a 90-char reply" $
      withCaller $ \paths -> do
        let longTitle = T.unwords (replicate 40 "word")
            longTitleLen = T.length longTitle
        longTitleLen > 190 `shouldBe` True
        r <- runManage paths [callerSessionId] (object
          [ "action" .= ("retitle" :: Text), "title" .= longTitle ])
        orIsError r `shouldBe` False
        t <- partText r
        T.length t <= 90 `shouldBe` True
        T.isSuffixOf "…\"." t `shouldBe` True
        stored <- readOwnTitle paths callerSessionId
        case stored of
          Nothing -> expectationFailure "expected a stored own title"
          Just s -> do
            T.length s <= 80 `shouldBe` True
            T.isSuffixOf "…" s `shouldBe` True

    it "retitleQuote is pure and exported: short unchanged, long cut to 60 with ellipsis" $ do
      retitleQuote "Flaky auth test in CI" `shouldBe` "Flaky auth test in CI"
      T.length (retitleQuote (T.replicate 200 "a")) `shouldBe` 60
      retitleQuote (T.replicate 200 "a") `shouldBe` T.replicate 59 "a" <> "…"

  describe "refused — the person named the session" $ do
    it "leaves the person's title alone and quotes no title in the reply" $
      withNamed "Auth refactor" $ \paths -> do
        r <- runManage paths [callerSessionId] (object
          [ "action" .= ("retitle" :: Text), "title" .= ("New name" :: Text) ])
        orIsError r `shouldBe` False
        t <- partText r
        t `shouldBe` "Title not changed: the person has named this session. Keep their title."
        T.length t <= 90 `shouldBe` True
        T.isInfixOf "Auth refactor" t `shouldBe` False
        orRecorded r `shouldBe` object
          [ "session_id" .= sessionIdText callerSessionId
          , "applied" .= False
          , "reason" .= ("person-named" :: Text) ]
        doesFileExist (sessionOwnTitlePath paths callerSessionId) `shouldReturn` False
        mMeta <- readSessionMeta paths callerSessionId
        fmap smDescription mMeta `shouldBe` Just (Just "Auth refactor")

  describe "unreadable and over-long titles" $ do
    it "a zero-width-only title writes nothing and is not an error" $
      withCaller $ \paths -> do
        let zw = T.singleton '\x200B'
        r <- runManage paths [callerSessionId] (object
          [ "action" .= ("retitle" :: Text), "title" .= zw ])
        orIsError r `shouldBe` False
        t <- partText r
        t `shouldBe` "retitle: the title had no readable characters."
        orRecorded r `shouldBe` object
          [ "session_id" .= sessionIdText callerSessionId
          , "applied" .= False
          , "reason" .= ("unreadable" :: Text) ]
        doesFileExist (sessionOwnTitlePath paths callerSessionId) `shouldReturn` False

  describe "no session record / empty lineage" $ do
    it "an empty lineage is a wiring fault: orIsError, no file, nothing written" $
      withCaller $ \paths -> do
        r <- runManage paths [] (object
          [ "action" .= ("retitle" :: Text), "title" .= ("ok" :: Text) ])
        orIsError r `shouldBe` True
        t <- partText r
        t `shouldBe` "retitle: this session has no session record to name"
        orRecorded r `shouldBe` object []
        doesFileExist (sessionOwnTitlePath paths callerSessionId) `shouldReturn` False

    it "a caller with no session.json is refused, not named" $
      withSystemTempDirectory "seal-own-title-ghost" $ \tmp -> do
        let paths = mkPaths tmp
            ghost = fixedSessionId "20260305-120000-404"
        r <- runManage paths [ghost] (object
          [ "action" .= ("retitle" :: Text), "title" .= ("ok" :: Text) ])
        orIsError r `shouldBe` True
        t <- partText r
        t `shouldBe` "retitle: this session has no session record to name"
        doesFileExist (sessionOwnTitlePath paths ghost) `shouldReturn` False

  describe "schema and description" $ do
    it "toInSchema's action enum contains retitle and a title property exists" $ do
      let op = manageOpFor (mkPaths "/tmp/x")
      case propOf op "action" of
        Just (Object a) -> case KeyMap.lookup (fromText "enum") a of
          Just ev -> A.fromJSON ev `shouldBe` A.Success
            (["new", "list", "search", "get", "summarize_output", "read_output", "retitle"] :: [Text])
          Nothing -> expectationFailure "expected the action enum"
        other -> expectationFailure ("expected the action property, got " ++ show other)
      isJust (propOf op "title") `shouldBe` True
      T.isInfixOf "retitle" (propDescription op "title") `shouldBe` True
      T.isInfixOf "80" (propDescription op "title") `shouldBe` True
      -- The description property is the PERSON's title on new — it says so.
      T.isInfixOf "person" (propDescription op "description") `shouldBe` True
      T.isInfixOf "new" (propDescription op "description") `shouldBe` True

    it "toDesc lists retitle positively and warns never to put a secret in it" $ do
      let op = manageOpFor (mkPaths "/tmp/x")
          desc = toDesc op
      T.isInfixOf "action to select: new, list, search, get, summarize_output, read_output, retitle" desc
        `shouldBe` True
      T.isInfixOf "never put a secret" desc `shouldBe` True
      T.isInfixOf "80 characters" desc `shouldBe` True
      T.isInfixOf "person's title always wins" desc `shouldBe` True

  describe "child registry does not offer retitle" $ do
    it "its action enum is exactly the five allowed actions" $ do
      let child = childOpFor (mkPaths "/tmp/x")
      case propOf child "action" of
        Just (Object a) -> case KeyMap.lookup (fromText "enum") a of
          Just ev -> A.fromJSON ev `shouldBe` A.Success
            (["list", "search", "get", "summarize_output", "read_output"] :: [Text])
          Nothing -> expectationFailure "expected the child action enum"
        other -> expectationFailure ("expected the child action property, got " ++ show other)

    it "its description contains neither retitle nor new" $ do
      let desc = toDesc (childOpFor (mkPaths "/tmp/x"))
      T.isInfixOf "retitle" desc `shouldBe` False
      T.isInfixOf "new" desc `shouldBe` False

    it "opAuthorize refuses action=retitle for a sub-agent" $ do
      let child = childOpFor (mkPaths "/tmp/x")
      opAuthorize child (object
        [ "action" .= ("retitle" :: Text), "title" .= ("ok" :: Text) ])
        `shouldBe` Left "SESSION_MANAGE action=retitle is not available to a sub-agent"

    it "a direct opRun of retitle on the child is an error and writes nothing" $
      withCaller $ \paths -> do
        let child = sessionSearchOnlyOp paths inMemorySessionSearchBackend [callerSessionId]
        r <- runTestApp (opRun child localBackend (object
          [ "action" .= ("retitle" :: Text), "title" .= ("ok" :: Text) ]))
        orIsError r `shouldBe` True
        doesFileExist (sessionOwnTitlePath paths callerSessionId) `shouldReturn` False

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

utcTimeOf :: Text -> UTCTime
utcTimeOf t = parseTimeOrError True defaultTimeLocale "%Y-%m-%d" (T.unpack t)

manageOpFor :: SealPaths -> Opcode
manageOpFor paths = sessionManageOp paths inMemorySessionSearchBackend [callerSessionId]

childOpFor :: SealPaths -> Opcode
childOpFor paths = sessionSearchOnlyOp paths inMemorySessionSearchBackend [callerSessionId]

runManage :: SealPaths -> [SessionId] -> Value -> IO OpResult
runManage paths lineage v =
  runTestApp (opRun (sessionManageOp paths inMemorySessionSearchBackend lineage) localBackend v)

partText :: OpResult -> IO Text
partText r = case orParts r of
  [TrpText t] -> pure t
  _ -> fail "expected exactly one text part"

withCaller :: (SealPaths -> IO a) -> IO a
withCaller act = withSystemTempDirectory "seal-own-title-op" $ \tmp -> do
  let paths = mkPaths tmp
  saveSessionMeta paths (seedMeta callerSessionId (utcTimeOf "2026-03-01") Nothing)
  act paths

withNamed :: Text -> (SealPaths -> IO a) -> IO a
withNamed desc act = withSystemTempDirectory "seal-own-title-named" $ \tmp -> do
  let paths = mkPaths tmp
  saveSessionMeta paths (seedMeta callerSessionId (utcTimeOf "2026-03-01") (Just desc))
  act paths

propOf :: Opcode -> Text -> Maybe Value
propOf op k = case toInSchema op of
  Object o -> case KeyMap.lookup (fromText "properties") o of
    Just (Object props) -> KeyMap.lookup (fromText k) props
    _ -> Nothing
  _ -> Nothing

propDescription :: Opcode -> Text -> Text
propDescription op k = case propOf op k of
  Just (Object t) -> case KeyMap.lookup (fromText "description") t of
    Just (String d) -> d
    _ -> ""
  _ -> ""
