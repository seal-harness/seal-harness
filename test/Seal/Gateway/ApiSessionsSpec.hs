{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE PatternSynonyms #-}
module Seal.Gateway.ApiSessionsSpec (specWith) where

import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Text qualified as T
import Data.Time (UTCTime(..), fromGregorian)
import Data.Vector qualified as V
import Network.HTTP.Types (methodGet)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Seal.Config.Paths (SealPaths (..), sessionDir, sessionMetaPath)
import Seal.Core.Types (mkSessionId)
import Seal.Gateway.API
import Seal.Providers.Class (ContentBlock (..), Message, pattern Message, Role (..))
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (saveSessionMeta)
import Seal.Handles.Tab (TabKind (KindAi))
import Seal.Tabs (insertTabH, snapshotTabs)
import Seal.Tabs.Types (Tab (..), TabList (..), TabRef (BoundSession))
import Seal.Util.StrictIO (decodeFileStrict)
import Seal.Gateway.ApiFixtures

-- | Takes the state dir the aggregate created, so the suite keeps
-- exactly one shared temp dir (see @Seal.Gateway.ApiSpec@).
specWith :: FilePath -> Spec
specWith sharedStateDir = do
  let mkPaths = fakePaths { spState = sharedStateDir }
      mkApp = apiApp <$> mkDepsFor mkPaths

  -- T11: sessions + agents + providers + context-window routes

  it "GET /api/sessions returns 200 with a JSON array (empty store)" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "sessions"])
    status `shouldBe` 200

  it "GET /api/sessions includes firstMessageSnippet from conversation.jsonl" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      let convLine :: Message -> BL.ByteString
          convLine m = A.encode m <> "\n"
          conv = [ Message User [CbText "Fix the login bug please"]
                  , Message Assistant [CbText "Sure, let me look"]
                  ]
      BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (mconcat (map convLine conv)))
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode sessions body: " ++ show body)
      length arr `shouldBe` 1
      let o = case arr of
            (A.Object m : _) -> m
            _ -> error "first session not an object"
      lookupK "firstMessageSnippet" o `shouldBe` Just (A.String "Fix the login bug please")

  it "GET /api/sessions truncates long firstMessageSnippet to 80 chars + ellipsis" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      let longMsg = T.replicate 100 "x"
          convLine :: Message -> BL.ByteString
          convLine m = A.encode m <> "\n"
      BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (convLine (Message User [CbText longMsg])))
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode sessions body: " ++ show body)
      let o = case arr of
            (A.Object m : _) -> m
            _ -> error "first session not an object"
      case lookupK "firstMessageSnippet" o of
        Just (A.String snippet) -> do
          T.length snippet `shouldBe` 81
          T.drop 80 snippet `shouldBe` "…"
        other -> error ("unexpected snippet: " ++ show other)

  it "GET /api/sessions returns null firstMessageSnippet when no conversation exists" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode sessions body: " ++ show body)
      let o = case arr of
            (A.Object m : _) -> m
            _ -> error "first session not an object"
      lookupK "firstMessageSnippet" o `shouldBe` Just A.Null

  it "GET /api/sessions surfaces lastUserMessageAt = the most recent request entry's timestamp" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      let convLine :: Message -> BL.ByteString
          convLine m = A.encode m <> "\n"
          -- Two user turns + one assistant turn so the LAST user message is
          -- the SECOND request entry, not the first.
          conv = [ Message User [CbText "first question"]
                  , Message Assistant [CbText "first answer"]
                  , Message User [CbText "second question"]
                  ]
      BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (mconcat (map convLine conv)))
      -- entries.jsonl: request / response / request. The most recent
      -- request entry's timestamp (2026-07-01T12:00:05.000Z) is what
      -- lastUserMessageAt must return.
      BC.writeFile (sdir </> "entries.jsonl") $ BC.pack $ unlines
        [ "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:00.100Z\",\"kind\":\"request\",\"convLen\":1}"
        , "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:01.234Z\",\"kind\":\"response\",\"convLen\":2}"
        , "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:05.000Z\",\"kind\":\"request\",\"convLen\":3}"
        ]
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode sessions body: " ++ show body)
      let o = case arr of
            (A.Object m : _) -> m
            _ -> error "first session not an object"
      lookupK "lastUserMessageAt" o `shouldBe` Just (A.String "2026-07-01T12:00:05.000Z")

  it "GET /api/sessions returns null lastUserMessageAt when no conversation exists" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode sessions body: " ++ show body)
      let o = case arr of
            (A.Object m : _) -> m
            _ -> error "first session not an object"
      lookupK "lastUserMessageAt" o `shouldBe` Just A.Null

  it "GET /api/sessions surfaces tokensUsed = last response's input+output" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      -- Two completed responses; the LAST one's occupancy (400+50) is what the
      -- status bar must show. A cumulative sum (or a per-window reduce) would
      -- give a different number.
      BC.writeFile (sdir </> "entries.jsonl") $ BC.pack $ unlines
        [ "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:00.100Z\",\"kind\":\"request\",\"convLen\":1}"
        , "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:01.234Z\",\"kind\":\"response\",\"convLen\":2,\"usage\":{\"input\":100,\"output\":20}}"
        , "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:02.000Z\",\"kind\":\"request\",\"convLen\":3}"
        , "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:03.000Z\",\"kind\":\"response\",\"convLen\":4,\"usage\":{\"input\":400,\"output\":50}}"
        ]
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode sessions body: " ++ show body)
      let o = case arr of
            (A.Object m : _) -> m
            _ -> error "first session not an object"
      lookupK "tokensUsed" o `shouldBe` Just (A.Number 450)
      -- tokensTotal is the whole session's sum: (100+20) + (400+50).
      lookupK "tokensTotal" o `shouldBe` Just (A.Number 570)

  it "GET /api/sessions carries the session's tool-call tally, and null when none" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-043"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      -- One entry carrying a tally: 3 ok, 1 failed.
      BC.writeFile (sdir </> "entries.jsonl") $ BC.pack $ unlines
        [ "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:00.100Z\",\"kind\":\"request\",\"convLen\":1,\"meta\":{\"toolCalls\":{\"ok\":3,\"failed\":1}}}"
        ]
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode sessions body: " ++ show body)
      let o = case arr of
            (A.Object m : _) -> m
            _ -> error "first session not an object"
      case lookupK "toolCalls" o of
        Just (A.Object t) -> do
          lookupK "ok" t `shouldBe` Just (A.Number 3)
          lookupK "failed" t `shouldBe` Just (A.Number 1)
        other -> expectationFailure ("expected a toolCalls object, got " <> show other)

  it "GET /api/sessions sends toolCalls: null for a session that recorded none" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-044"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode sessions body: " ++ show body)
      let o = case arr of
            (A.Object m : _) -> m
            _ -> error "first session not an object"
      lookupK "toolCalls" o `shouldBe` Just A.Null

  it "GET /api/sessions reports lastActive as the newest entry's time, not the creation time" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      BC.writeFile (sdir </> "entries.jsonl") $ BC.pack $ unlines
        [ "{\"id\":\"r1\",\"ts\":\"2026-07-01T12:00:00.100Z\",\"kind\":\"request\",\"convLen\":1}"
        , "{\"id\":\"a1\",\"ts\":\"2026-07-01T12:00:01.234Z\",\"kind\":\"response\",\"convLen\":2}"
        , "{\"id\":\"h1\",\"ts\":\"2026-07-02T08:30:00.000Z\",\"kind\":\"harness\",\"convLen\":0}"
        ]
      deps <- mkDepsFor paths
      (status, body) <- runAppBody (apiApp deps) (testRequest methodGet ["api", "sessions"])
      status `shouldBe` 200
      let o = case A.decode body :: Maybe [A.Value] of
            Just (A.Object m : _) -> m
            other -> error ("unexpected sessions body: " ++ show other)
          expected = UTCTime (fromGregorian 2026 7 2) (8 * 3600 + 30 * 60)
          asTime v = case A.fromJSON v of
            A.Success t -> Just (t :: UTCTime)
            A.Error _ -> Nothing
      (lookupK "lastActive" o >>= asTime) `shouldBe` Just expected
      (lookupK "createdAt" o >>= asTime) `shouldBe` Just (UTCTime (fromGregorian 2026 7 1) 0)

  it "GET /api/lists gives each session its newest entry's id and time" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      BC.writeFile (sdir </> "entries.jsonl") $ BC.pack $ unlines
        [ "{\"id\":\"r1\",\"ts\":\"2026-07-01T12:00:00.100Z\",\"kind\":\"request\",\"convLen\":1}"
        , "{\"id\":\"a1\",\"ts\":\"2026-07-01T12:00:01.234Z\",\"kind\":\"response\",\"convLen\":2}"
        , "{\"id\":\"h1\",\"ts\":\"2026-07-01T12:00:02.000Z\",\"kind\":\"harness\",\"convLen\":0}"
        ]
      deps <- mkDepsFor paths
      (status, body) <- runAppBody (apiApp deps) (testRequest methodGet ["api", "lists"])
      status `shouldBe` 200
      let o = case A.decode body :: Maybe A.Value of
            Just (A.Object top) -> case lookupK "recentSessions" top of
              Just (A.Array xs) | [A.Object m] <- foldr (:) [] xs -> m
              other -> error ("unexpected recentSessions: " ++ show other)
            other -> error ("unexpected lists body: " ++ show other)
      lookupK "lastEntryId" o `shouldBe` Just (A.String "a1")
      lookupK "lastEntryAt" o `shouldBe` Just (A.String "2026-07-01T12:00:01.234Z")

  it "GET /api/sessions returns null tokensUsed when no response reported usage" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode sessions body: " ++ show body)
      let o = case arr of
            (A.Object m : _) -> m
            _ -> error "first session not an object"
      lookupK "tokensUsed" o `shouldBe` Just A.Null
      lookupK "tokensTotal" o `shouldBe` Just A.Null

  it "GET /api/sessions/archived returns 200 with [] when none archived" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "sessions", "archived"])
    status `shouldBe` 200

  it "POST /api/sessions/<sid>/send returns 200 with {kind:assistant}" $ do
    app <- mkApp
    req <- testPost ["api", "sessions", "sess1", "send"]
      (A.encode (A.object [ "message" .= ("hi" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 200

  it "PUT /api/sessions/<sid>/description returns 200 {ok:true}, persists the description, and surfaces it in /api/sessions" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-050"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "description"]
        (A.encode (A.object [ "description" .= ("my tab name" :: T.Text) ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "ok" o `shouldBe` Just (A.Bool True)
        other -> error ("unexpected description body: " ++ show other)
      -- The description was persisted to session.json.
      mMeta <- decodeFileStrict (sessionMetaPath paths sid) :: IO (Maybe SessionMeta)
      smDescription <$> mMeta `shouldBe` Just (Just "my tab name")
      -- The new label surfaces in the session listing (the sidebar reads
      -- this — the bug was that the sidebar + a refresh lost the name).
      (_, listingBody) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      let arr = case A.decode listingBody :: Maybe A.Value of
            Just (A.Array v) -> V.toList v
            _                -> error "expected an array"
          ours = filter (\case A.Object o -> lookupK "id" o == Just (A.String sidTxt); _ -> False) arr
      length ours `shouldBe` 1
      case ours of
        [A.Object o] -> lookupK "description" o `shouldBe` Just (A.String "my tab name")
        _            -> expectationFailure "expected exactly one matching session"

  it "PUT /api/sessions/<sid>/description with an empty/whitespace body clears the description" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-052"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = (SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False)
                  { smDescription = Just "old name" }
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "description"]
        (A.encode (A.object [ "description" .= ("   " :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      mMeta <- decodeFileStrict (sessionMetaPath paths sid) :: IO (Maybe SessionMeta)
      smDescription <$> mMeta `shouldBe` Just Nothing

  it "PUT /api/sessions/<sid>/description returns 404 when the session has no session.json" $ do
    app <- mkApp
    req <- testPut ["api", "sessions", "missing", "description"]
      (A.encode (A.object [ "description" .= ("new" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 404

  it "PUT /api/sessions/<sid>/description returns 400 on invalid JSON" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-053"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "description"] "{not json"
      status <- runAppStatus app req
      status `shouldBe` 400

  it "PUT /api/sessions/<sid>/archived returns 200 {ok:true} and moves the session to /archived" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-051"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      -- Archive
      req <- testPut ["api", "sessions", sidTxt, "archived"]
        (A.encode (A.object [ "archived" .= True ]))
      (status, body) <- runAppBody app req
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> lookupK "ok" o `shouldBe` Just (A.Bool True)
        other -> error ("unexpected archived body: " ++ show other)
      -- Marker file now exists on disk
      doesFileExist (sdir </> "archived") >>= (`shouldBe` True)
      -- /api/sessions no longer lists it
      (status2, body2) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      status2 `shouldBe` 200
      case A.decode body2 :: Maybe [A.Value] of
        Just xs -> xs `shouldBe` []
        Nothing -> error "could not decode sessions body"
      -- /api/sessions/archived now lists it
      (status3, body3) <- runAppBody app (testRequest methodGet ["api", "sessions", "archived"])
      status3 `shouldBe` 200
      case A.decode body3 :: Maybe [A.Value] of
        Just [A.Object o] -> lookupK "id" o `shouldBe` Just (A.String sidTxt)
        Just xs          -> error ("expected exactly 1 archived session, got " ++ show (length xs))
        Nothing          -> error "could not decode archived body"

  it "PUT /api/sessions/<sid>/archived true closes that session's own tab" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-053"
          otherTxt = "20260701-120000-054"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          other = case mkSessionId otherTxt of Right s -> s; Left _ -> error "sid"
          mk s' = SessionMeta s' "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths (mk other)
      saveSessionMeta paths (mk sid)
      deps <- mkDepsFor paths
      _ <- insertTabH (adTabsHandle deps) (BoundSession other) KindAi Nothing
      _ <- insertTabH (adTabsHandle deps) (BoundSession sid) KindAi Nothing
      req <- testPut ["api", "sessions", sidTxt, "archived"]
        (A.encode (A.object [ "archived" .= True ]))
      status <- runAppStatus (apiApp deps) req
      status `shouldBe` 200
      tl <- snapshotTabs (adTabsHandle deps)
      map tRef (tlTabs tl) `shouldBe` [BoundSession other]

  it "PUT /api/sessions/<sid>/archived with archived:false unarchives (removes marker, returns to /sessions)" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-052"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      writeFile (sdir </> "archived") ""
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "archived"]
        (A.encode (A.object [ "archived" .= False ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      doesFileExist (sdir </> "archived") >>= (`shouldBe` False)
      -- /api/sessions lists it again
      (_, body2) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      case A.decode body2 :: Maybe [A.Value] of
        Just xs -> length xs `shouldBe` 1
        Nothing -> error "could not decode sessions body"

  it "PUT /api/sessions/<sid>/archived returns 404 when the session doesn't exist" $ do
    app <- mkApp
    req <- testPut ["api", "sessions", "nonexistent", "archived"]
      (A.encode (A.object [ "archived" .= True ]))
    status <- runAppStatus app req
    status `shouldBe` 404

  it "PUT /api/sessions/<sid>/archived returns 400 on a missing archived field" $ do
    app <- mkApp
    req <- testPut ["api", "sessions", "sess1", "archived"]
      (A.encode (A.object [ "other" .= (1 :: Int) ]))
    status <- runAppStatus app req
    status `shouldBe` 400
