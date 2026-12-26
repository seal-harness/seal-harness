{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiTabsSpec (specWith) where

import Control.Concurrent (threadDelay)
import Control.Monad (replicateM_, void, when)
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (fromMaybe)
import Data.Text qualified as T
import Network.HTTP.Types (methodGet)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, emptyPermissions, listDirectory, setOwnerReadable, setOwnerWritable, setPermissions)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Seal.Config.Paths (SealPaths (..), sessionConversationPath, sessionDir, sessionEntriesPath, sessionWorkdir)
import Seal.Core.Types (mkSessionId, sessionIdText)
import Seal.Gateway.API
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (listSessions)
import Seal.Handles.Tab (TabKind (KindHarness), maxTabCount)
import Seal.Harness.Id (newHarnessId)
import Seal.Tabs (insertTabH)
import Seal.Tabs.Types (TabRef (BoundHarness))
import Seal.Gateway.ApiFixtures

-- | Takes the state dir the aggregate created, so the suite keeps
-- exactly one shared temp dir (see @Seal.Gateway.ApiSpec@).
specWith :: FilePath -> Spec
specWith sharedStateDir = do
  let mkPaths = fakePaths { spState = sharedStateDir }
      mkApp = apiApp <$> mkDepsFor mkPaths

  it "POST /api/tabs/new with kind=provider returns 200" $ do
    app <- mkApp
    req <- testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("provider" :: T.Text), "provider" .= ("anthropic" :: T.Text), "model" .= ("claude-sonnet-4" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 200

  it "POST /api/tabs/new with kind=provider does NOT leave an orphan session when the tab insert fails (full tab list)" $ do
    -- Use a FRESH temp dir so sessions from other tests don't leak in and
    -- masquerade as orphans (every test gets its own TabsHandle, so a
    -- session created by another test has no backing tab in THIS handle).
    dir <- withSystemTempDirectory "seal-api-orphan" $ \d -> do
      createDirectoryIfMissing True (d </> "sessions")
      pure d
    let paths = fakePaths { spState = dir }
    deps <- mkDepsFor paths
    -- Fill the tab list to capacity so the next insert fails.
    -- The provider branch mints a session id and attempts the insert; the
    -- session.json must NOT be persisted when the insert fails, otherwise
    -- the orphan surfaces in Recent Sessions with no backing tab.
    replicateM_ maxTabCount $ do
      hid <- newHarnessId
      void $ insertTabH (adTabsHandle deps) (BoundHarness hid) KindHarness Nothing
    -- Drive the request through the real handler so the orphan-prevention
    -- logic in handleTabNew is exercised.
    let appFull = apiApp deps
    req <- testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("provider" :: T.Text), "provider" .= ("anthropic" :: T.Text), "model" .= ("claude-sonnet-4" :: T.Text) ]))
    status <- runAppStatus appFull req
    status `shouldBe` 400
    -- No session.json should have been written for the failed insert —
    -- the fresh dir started empty, and the harness tabs carry no
    -- session, so any on-disk session here is an orphan from this call.
    sessions <- listSessions paths
    sessions `shouldSatisfy` null

  it "POST /api/tabs/new {branch_from} WITHOUT branch_conv_len returns 400 (never a silent empty session)" $ do
    app <- mkApp
    req <- testPost ["api", "tabs", "new"]
      (A.encode (A.object
        [ "kind" .= ("provider" :: T.Text)
        , "provider" .= ("anthropic" :: T.Text)
        , "model" .= ("claude-sonnet-4" :: T.Text)
        , "branch_from" .= ("20260101-000000-000" :: T.Text)
        ]))
    status <- runAppStatus app req
    status `shouldBe` 400

  it "POST /api/tabs/new {branch_from} naming an unknown session returns 404" $ do
    app <- mkApp
    req <- testPost ["api", "tabs", "new"]
      (A.encode (A.object
        [ "kind" .= ("provider" :: T.Text)
        , "provider" .= ("anthropic" :: T.Text)
        , "model" .= ("claude-sonnet-4" :: T.Text)
        , "branch_from" .= ("20260101-000000-000" :: T.Text)
        , "branch_conv_len" .= (3 :: Int)
        ]))
    status <- runAppStatus app req
    status `shouldBe` 404

  it "POST /api/tabs/new with NEITHER branch field is a plain provider session (unchanged)" $ do
    dir <- withSystemTempDirectory "seal-api-plain" $ \d -> do
      createDirectoryIfMissing True (d </> "sessions")
      pure d
    let pathsPlain = fakePaths { spState = dir }
    deps <- mkDepsFor pathsPlain
    let appPlain = apiApp deps
    req <- testPost ["api", "tabs", "new"]
      (A.encode (A.object
        [ "kind" .= ("provider" :: T.Text)
        , "provider" .= ("anthropic" :: T.Text)
        , "model" .= ("claude-sonnet-4" :: T.Text)
        ]))
    status <- runAppStatus appPlain req
    status `shouldBe` 200
    sessionsPlain <- listSessions pathsPlain
    length sessionsPlain `shouldBe` (1 :: Int)

  it "END-TO-END: branching copies the parent transcript prefix into the child" $ do
    dir <- withSystemTempDirectory "seal-api-branch-e2e" $ \d -> do
      createDirectoryIfMissing True (d </> "sessions")
      pure d
    let pathsB = fakePaths { spState = dir }
    deps <- mkDepsFor pathsB
    let appB = apiApp deps
    -- 1. Create a parent session via the real endpoint.
    reqParent <- testPost ["api", "tabs", "new"]
      (A.encode (A.object
        [ "kind" .= ("provider" :: T.Text)
        , "provider" .= ("anthropic" :: T.Text)
        , "model" .= ("claude-sonnet-4" :: T.Text)
        ]))
    (statusParent, bodyParent) <- runAppBody appB reqParent
    statusParent `shouldBe` 200
    parentSidText <- case A.decode bodyParent of
      Just (A.Object o) -> case KeyMap.lookup (Key.fromText "session_id") o of
        Just (A.String t) -> pure t
        _                 -> expectationFailure "no session_id" >> pure ""
      _ -> expectationFailure "bad body" >> pure ""
    parentSid <- case mkSessionId parentSidText of
      Right x  -> pure x
      Left err -> expectationFailure (T.unpack err) >> fail "bad sid"
    -- 2. Give the parent a conversation.
    createDirectoryIfMissing True (sessionDir pathsB parentSid)
    BS.writeFile (sessionConversationPath pathsB parentSid)
      (BS.concat [ userConvLine "one", userConvLine "two", userConvLine "three" ])
    -- 2b. Session ids are timestamp-derived to the MILLISECOND, so minting
    -- the child in the same millisecond as the parent yields the SAME id —
    -- and branchSession refuses to clobber an existing session (a
    -- deliberate guard). Pause past a millisecond before branching. Real
    -- usage always has a human click between the two.
    threadDelay 20000
    -- 3. Branch from it at 2 lines.
    reqBranch <- testPost ["api", "tabs", "new"]
      (A.encode (A.object
        [ "kind" .= ("provider" :: T.Text)
        , "provider" .= ("anthropic" :: T.Text)
        , "model" .= ("claude-sonnet-4" :: T.Text)
        , "branch_from" .= parentSidText
        , "branch_conv_len" .= (2 :: Int)
        ]))
    (statusBranch, bodyBranch) <- runAppBody appB reqBranch
    when (statusBranch /= 200) $
      expectationFailure
        ("branch failed: status=" <> show statusBranch
         <> " body=" <> show bodyBranch)
    childSidText <- case A.decode bodyBranch of
      Just (A.Object o) -> case KeyMap.lookup (Key.fromText "session_id") o of
        Just (A.String t) -> pure t
        _                 -> expectationFailure "no child session_id" >> pure ""
      _ -> expectationFailure "bad body" >> pure ""
    childSid <- case mkSessionId childSidText of
      Right x  -> pure x
      Left err -> expectationFailure (T.unpack err) >> fail "bad child sid"
    -- 4. The child has exactly the first two conversation lines.
    childConv <- BS.readFile (sessionConversationPath pathsB childSid)
    childConv `shouldBe` BS.concat [ userConvLine "one", userConvLine "two" ]
    -- 5. The child's workdir does not exist (empty by construction).
    wdExists <- doesDirectoryExist (sessionWorkdir pathsB childSid)
    wdExists `shouldBe` False
    -- 6. The child does not inherit the parent's repo metadata.
    meta <- readSessionMeta pathsB childSid
    smRepoUrl meta `shouldBe` Nothing

  it "a fork through POST /api/tabs/new leaves no folder when no tab is free, and links back when one is" $ do
    dir <- withSystemTempDirectory "seal-api-tab-fork" $ \d -> do
      createDirectoryIfMissing True (d </> "sessions")
      pure d
    let pathsF = fakePaths { spState = dir }
    deps <- mkDepsFor pathsF
    let appF = apiApp deps
    parent <- postSessionNewIn appF (A.object [])
    BS.writeFile (sessionConversationPath pathsF parent) (userConvLine "one")
    replicateM_ maxTabCount $ do
      hid <- newHarnessId
      void $ insertTabH (adTabsHandle deps) (BoundHarness hid) KindHarness Nothing
    threadDelay 20000
    let forkReq = testPost ["api", "tabs", "new"]
          (A.encode (A.object
            [ "kind" .= ("provider" :: T.Text), "provider" .= ("anthropic" :: T.Text), "model" .= ("claude-sonnet-4" :: T.Text)
            , "branch_from" .= sessionIdText parent, "branch_conv_len" .= (1 :: Int) ]))
    full <- runAppStatus appF =<< forkReq
    full `shouldBe` 400
    listDirectory (dir </> "sessions") `shouldReturn` [T.unpack (sessionIdText parent)]
    -- The same state with tabs free: the fork is made and links back.
    appFree <- apiApp <$> mkDepsFor pathsF
    (status, body) <- runAppBody appFree =<< forkReq
    status `shouldBe` 200
    child <- case A.decode body of
      Just (A.Object o) | Just (A.String t) <- lookupK "session_id" o, Right c <- mkSessionId t -> pure c
      _ -> fail ("no session_id in " <> show body)
    smBranchedFrom <$> readSessionMeta pathsF child `shouldReturn` Just parent

  it "POST /api/sessions/new with branch fields forks without a tab, even with every tab slot in use" $ do
    dir <- withSystemTempDirectory "seal-api-fork" $ \d -> do
      createDirectoryIfMissing True (d </> "sessions")
      pure d
    let pathsF = fakePaths { spState = dir }
    deps <- mkDepsFor pathsF
    replicateM_ maxTabCount $ do
      hid <- newHarnessId
      void $ insertTabH (adTabsHandle deps) (BoundHarness hid) KindHarness Nothing
    let appF = apiApp deps
    parent <- postSessionNewIn appF (A.object [])
    BS.writeFile (sessionConversationPath pathsF parent)
      (BS.concat [ userConvLine "one", userConvLine "two", userConvLine "three" ])
    -- Session ids are minted to the millisecond.
    threadDelay 20000
    (status, body) <- runAppBody appF =<< testPost ["api", "sessions", "new"]
      (A.encode (A.object [ "branch_from" .= sessionIdText parent, "branch_conv_len" .= (2 :: Int) ]))
    status `shouldBe` 200
    child <- case A.decode body of
      Just (A.Object o) | Just (A.String t) <- lookupK "session_id" o, Right c <- mkSessionId t -> pure c
      _ -> fail ("no session_id in " <> show body)
    BS.readFile (sessionConversationPath pathsF child)
      `shouldReturn` BS.concat [ userConvLine "one", userConvLine "two" ]
    BS.readFile (sessionConversationPath pathsF parent)
      `shouldReturn` BS.concat [ userConvLine "one", userConvLine "two", userConvLine "three" ]
    (_, listBody) <- runAppBody appF (testRequest methodGet ["api", "sessions"])
    let infos = fromMaybe [] (A.decode listBody :: Maybe [A.Object])
        childInfo = [ o | o <- infos, lookupK "id" o == Just (A.String (sessionIdText child)) ]
    map (lookupK "branchedFrom") childInfo `shouldBe` [Just (A.String (sessionIdText parent))]

  it "a fork that fails partway leaves no folder behind" $ do
    dir <- withSystemTempDirectory "seal-api-fork-fail" $ \d -> do
      createDirectoryIfMissing True (d </> "sessions")
      pure d
    let pathsF = fakePaths { spState = dir }
    appF <- apiApp <$> mkDepsFor pathsF
    parent <- postSessionNewIn appF (A.object [])
    BS.writeFile (sessionConversationPath pathsF parent) (userConvLine "one")
    -- The conversation is copied, then reading the entries fails.
    let entries = sessionEntriesPath pathsF parent
    BS.writeFile entries "{}\n"
    setPermissions entries emptyPermissions
    threadDelay 20000
    status <- runAppStatus appF =<< testPost ["api", "sessions", "new"]
      (A.encode (A.object [ "branch_from" .= sessionIdText parent, "branch_conv_len" .= (1 :: Int) ]))
    setPermissions entries (setOwnerReadable True (setOwnerWritable True emptyPermissions))
    status `shouldBe` 500
    listDirectory (dir </> "sessions") `shouldReturn` [T.unpack (sessionIdText parent)]

  it "POST /api/sessions/new refuses a fork of an unknown session, or one without a length" $ do
    app <- mkApp
    unknown <- runAppStatus app =<< testPost ["api", "sessions", "new"]
      (A.encode (A.object [ "branch_from" .= ("20260101-000000-000" :: T.Text), "branch_conv_len" .= (1 :: Int) ]))
    unknown `shouldBe` 404
    noLen <- runAppStatus app =<< testPost ["api", "sessions", "new"]
      (A.encode (A.object [ "branch_from" .= ("20260101-000000-000" :: T.Text) ]))
    noLen `shouldBe` 400

  it "POST /api/tabs/new with kind=shell returns 501" $ do
    app <- mkApp
    req <- testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("shell" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 501

  it "POST /api/tabs/0/close returns 204 after a tab is created" $ do
    app <- mkApp
    req1 <- testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("provider" :: T.Text) ]))
    _ <- runAppStatus app req1
    req2 <- testPost ["api", "tabs", "0", "close"] BL.empty
    status <- runAppStatus app req2
    status `shouldBe` 204

  it "POST /api/tabs/0/close returns 404 when no tab exists" $ do
    app <- mkApp
    req <- testPost ["api", "tabs", "0", "close"] BL.empty
    status <- runAppStatus app req
    status `shouldBe` 404

  it "POST /api/tabs/0/rename renames the tab" $ do
    app <- mkApp
    _ <- runAppStatus app =<< testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("provider" :: T.Text) ]))
    req <- testPost ["api", "tabs", "0", "rename"]
      (A.encode (A.object [ "label" .= ("renamed" :: T.Text) ]))
    (status, body) <- runAppBody app req
    status `shouldBe` 200
    case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> do
        lookupK "label" o `shouldBe` Just (A.String "renamed")
        lookupK "tab_index" o `shouldBe` Just (A.Number 0)
      other -> error ("unexpected rename body: " ++ show other)

  it "POST /api/tabs/9/rename returns 404 for an out-of-range index" $ do
    app <- mkApp
    req <- testPost ["api", "tabs", "9", "rename"]
      (A.encode (A.object [ "label" .= ("x" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 404

  it "POST /api/tabs/0/rename returns 400 for a blank label" $ do
    app <- mkApp
    _ <- runAppStatus app =<< testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("provider" :: T.Text) ]))
    req <- testPost ["api", "tabs", "0", "rename"]
      (A.encode (A.object [ "label" .= ("   " :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 400

  it "POST /api/tabs/new {kind:resume} opens a tab on an existing session" $ do
    app <- mkApp
    (_, newBody) <- runAppBody app =<< testPost ["api", "sessions", "new"]
      (A.encode (A.object []))
    sid <- case A.decode newBody :: Maybe A.Value of
      Just (A.Object o) -> case lookupK "session_id" o of
        Just (A.String t) -> pure t
        _                 -> error "sessions/new response had no session_id"
      _ -> error "sessions/new returned a non-object"
    req <- testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("resume" :: T.Text), "session_id" .= sid ]))
    (status, body) <- runAppBody app req
    status `shouldBe` 200
    case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> lookupK "session_id" o `shouldBe` Just (A.String sid)
      other -> error ("unexpected resume body: " ++ show other)

  it "POST /api/tabs/new {kind:resume} returns 404 for an unknown session" $ do
    app <- mkApp
    req <- testPost ["api", "tabs", "new"]
      (A.encode (A.object
        [ "kind" .= ("resume" :: T.Text)
        , "session_id" .= ("20200101-000000-999" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 404

  it "POST /api/tabs/0/dismiss returns 204" $ do
    app <- mkApp
    req1 <- testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("provider" :: T.Text) ]))
    _ <- runAppStatus app req1
    req2 <- testPost ["api", "tabs", "0", "dismiss"] BL.empty
    status <- runAppStatus app req2
    status `shouldBe` 204

  it "POST /api/tabs/0/acknowledge returns 204" $ do
    app <- mkApp
    req1 <- testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("provider" :: T.Text) ]))
    _ <- runAppStatus app req1
    req2 <- testPost ["api", "tabs", "0", "acknowledge"] BL.empty
    status <- runAppStatus app req2
    status `shouldBe` 204

  it "POST /api/tabs/0/release returns 204" $ do
    app <- mkApp
    req1 <- testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("provider" :: T.Text) ]))
    _ <- runAppStatus app req1
    req2 <- testPost ["api", "tabs", "0", "release"] BL.empty
    status <- runAppStatus app req2
    status `shouldBe` 204

  it "POST /api/tabs/0/destroy returns 204" $ do
    app <- mkApp
    req1 <- testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("provider" :: T.Text) ]))
    _ <- runAppStatus app req1
    req2 <- testPost ["api", "tabs", "0", "destroy"] BL.empty
    status <- runAppStatus app req2
    status `shouldBe` 204
