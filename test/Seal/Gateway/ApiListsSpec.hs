{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiListsSpec (spec) where

import Data.Aeson qualified as A
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Time (UTCTime(..), fromGregorian)
import Network.HTTP.Types (methodGet)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Seal.Config.Paths (SealPaths (..), sessionDir)
import Seal.Core.Types (mkSessionId)
import Seal.Gateway.API
import Seal.Gateway.StreamBroker (addLiveTurn, newStreamBroker, setFailedSessions, setNeedsYou, setThinking)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (saveSessionMeta)
import Seal.Handles.Tab (TabKind (KindAi))
import Seal.Tabs (insertTabH)
import Seal.Tabs.Types (TabRef (BoundSession))
import Seal.Gateway.ApiFixtures

spec :: Spec
spec = do

  it "GET /api/lists returns 200 with the partitioned shape (empty)" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "lists"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> do
          lookupK "tabs" o `shouldBe` Just (A.Array mempty)
          lookupK "recentSessions" o `shouldBe` Just (A.Array mempty)
          lookupK "archivedSessions" o `shouldBe` Just (A.Array mempty)
          lookupK "tabSessions" o `shouldBe` Just (A.Array mempty)
          -- thinkingSessionIds is [] when the broker has no thinking
          -- turns in flight (and when adBroker is Nothing in tests).
          lookupK "thinkingSessionIds" o `shouldBe` Just (A.Array mempty)
        other -> error ("unexpected lists body: " ++ show other)

  it "GET /api/lists surfaces thinkingSessionIds from the broker's in-memory thinking set" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      deps <- mkDepsFor paths
      -- Build a real broker and mark two sessions as thinking so the
      -- snapshot hydrates the sidebar on a mid-turn refresh.
      broker <- newStreamBroker 64
      let sidA = case mkSessionId "20260701-120000-aaa" of Right s -> s; Left _ -> error "sidA"
          sidB = case mkSessionId "20260701-120000-bbb" of Right s -> s; Left _ -> error "sidB"
      setThinking broker sidA True
      setThinking broker sidB True
      let app = apiApp deps { adBroker = Just broker }
      (status, body) <- runAppBody app (testRequest methodGet ["api", "lists"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) ->
          case lookupK "thinkingSessionIds" o of
            Just (A.Array xs) ->
              -- The set is serialized as a sorted JSON array of session-id
              -- texts (Set.toList is ordered by SessionId, which matches
              -- the text order for these same-prefix ids).
              length xs `shouldBe` 2
            other -> error ("unexpected thinkingSessionIds: " ++ show other)
        other -> error ("unexpected lists body: " ++ show other)

  it "GET /api/lists lists a session as working while its turn waits for a person" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      deps <- mkDepsFor paths
      broker <- newStreamBroker 64
      let sidA = case mkSessionId "20260701-120000-aaa" of Right s -> s; Left _ -> error "sidA"
      _ <- addLiveTurn broker sidA "turn-1"
      setThinking broker sidA False
      setNeedsYou broker sidA 1 0
      let app = apiApp deps { adBroker = Just broker }
      (status, body) <- runAppBody app (testRequest methodGet ["api", "lists"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> do
          lookupK "workingSessionIds" o `shouldBe` Just (A.toJSON ["20260701-120000-aaa" :: T.Text])
          -- The thinking set keeps its meaning for the chat channels.
          lookupK "thinkingSessionIds" o `shouldBe` Just (A.Array mempty)
        other -> error ("unexpected lists body: " ++ show other)

  it "GET /api/lists lists the sessions waiting for a person" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      deps <- mkDepsFor paths
      broker <- newStreamBroker 64
      let sidA = case mkSessionId "20260701-120000-aaa" of Right s -> s; Left _ -> error "sidA"
          sidB = case mkSessionId "20260701-120000-bbb" of Right s -> s; Left _ -> error "sidB"
      setNeedsYou broker sidA 1 0
      setNeedsYou broker sidB 0 0
      let app = apiApp deps { adBroker = Just broker }
      (status, body) <- runAppBody app (testRequest methodGet ["api", "lists"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) ->
          lookupK "needsYouSessionIds" o `shouldBe` Just (A.toJSON ["20260701-120000-aaa" :: T.Text])
        other -> error ("unexpected lists body: " ++ show other)

  it "GET /api/lists lists the sessions with an unresolved problem" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      deps <- mkDepsFor paths
      broker <- newStreamBroker 64
      let sidA = case mkSessionId "20260701-120000-aaa" of Right s -> s; Left _ -> error "sidA"
      setFailedSessions broker (Set.singleton sidA)
      let app = apiApp deps { adBroker = Just broker }
      (status, body) <- runAppBody app (testRequest methodGet ["api", "lists"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) ->
          lookupK "failedSessionIds" o `shouldBe` Just (A.toJSON ["20260701-120000-aaa" :: T.Text])
        other -> error ("unexpected lists body: " ++ show other)

  it "GET /api/lists partitions: a session with a tab appears in tabSessions, not recentSessions" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-061"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      -- Insert a tab binding this sid
      _ <- insertTabH (adTabsHandle deps) (BoundSession sid) KindAi Nothing
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "lists"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> do
          -- tabSessions contains the sid
          case lookupK "tabSessions" o of
            Just (A.Array xs) -> length xs `shouldBe` 1
            other -> error ("unexpected tabSessions: " ++ show other)
          -- recentSessions is empty (the only session is tab-bound)
          lookupK "recentSessions" o `shouldBe` Just (A.Array mempty)
          -- tabs has the one tab
          case lookupK "tabs" o of
            Just (A.Array xs) -> length xs `shouldBe` 1
            other -> error ("unexpected tabs: " ++ show other)
        other -> error ("unexpected lists body: " ++ show other)

  it "GET /api/lists partitions: an archived session appears in archivedSessions" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-062"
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
      (status, body) <- runAppBody app (testRequest methodGet ["api", "lists"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> do
          case lookupK "archivedSessions" o of
            Just (A.Array xs) -> length xs `shouldBe` 1
            other -> error ("unexpected archivedSessions: " ++ show other)
          lookupK "recentSessions" o `shouldBe` Just (A.Array mempty)
          lookupK "tabSessions" o `shouldBe` Just (A.Array mempty)
        other -> error ("unexpected lists body: " ++ show other)

  it "GET /api/lists partitions: an archived+tab-bound session appears in archivedSessions (the flag wins)" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-063"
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
      _ <- insertTabH (adTabsHandle deps) (BoundSession sid) KindAi Nothing
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "lists"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> do
          case lookupK "archivedSessions" o of
            Just (A.Array xs) -> length xs `shouldBe` 1
            other -> error ("unexpected archivedSessions: " ++ show other)
          -- NOT in tabSessions (an archived session stays archived)
          lookupK "tabSessions" o `shouldBe` Just (A.Array mempty)
        other -> error ("unexpected lists body: " ++ show other)
