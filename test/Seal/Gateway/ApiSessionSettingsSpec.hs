{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiSessionSettingsSpec (specWith) where

import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time (UTCTime(..), fromGregorian)
import Network.HTTP.Types (methodGet)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Seal.Agent.Def.Types (mkAgentDefId)
import Seal.Config.Paths (SealPaths (..), sessionDir, sessionMetaPath)
import Seal.Config.Machines (mkMachineName)
import Seal.Core.Types (mkSessionId, sessionIdText)
import Seal.Gateway.API
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (saveSessionMeta)
import Seal.Gateway.ApiFixtures

-- | Takes the state dir the aggregate created, so the suite keeps
-- exactly one shared temp dir (see @Seal.Gateway.ApiSpec@).
specWith :: FilePath -> Spec
specWith sharedStateDir = do
  let mkPaths = fakePaths { spState = sharedStateDir }
      mkApp = apiApp <$> mkDepsFor mkPaths

  it "PUT /api/sessions/<sid>/prompt returns 200 when the session exists" $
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
      req <- testPut ["api", "sessions", sidTxt, "prompt"]
        (A.encode (A.object [ "prompt" .= ("be concise" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200

  it "PUT /api/sessions/<sid>/prompt with empty body clears the override" $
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
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "prompt"]
        (A.encode (A.object [ "prompt" .= ("" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200

  it "GET /api/sessions reports the agent file a session uses, and nothing once it is removed" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      createDirectoryIfMissing True (stateDir </> "sessions")
      let paths = fakePaths { spState = stateDir }
      deps <- mkDepsFor paths
      let app = apiApp deps
      sid <- postSessionNewIn app (A.object [])
      let sidTxt = sessionIdText sid
          agentFileOf = do
            (_, body) <- runAppBody app (testRequest methodGet ["api", "sessions"])
            case A.decode body :: Maybe [A.Value] of
              Just rows -> pure [ lookupK "agentFile" o | A.Object o <- rows, lookupK "id" o == Just (A.String sidTxt) ]
              Nothing   -> fail ("expected a session list, got: " <> show body)
      agentFileOf `shouldReturn` [Just A.Null]
      put1 <- testPut ["api", "sessions", sidTxt, "prompt"]
        (A.encode (A.object [ "prompt" .= ("You review." :: T.Text), "name" .= ("review.md" :: T.Text) ]))
      runAppStatus app put1 `shouldReturn` 200
      agentFileOf `shouldReturn` [Just (A.String "review.md")]
      put2 <- testPut ["api", "sessions", sidTxt, "prompt"] (A.encode (A.object [ "prompt" .= ("" :: T.Text) ]))
      runAppStatus app put2 `shouldReturn` 200
      agentFileOf `shouldReturn` [Just A.Null]

  it "PUT /api/sessions/<sid>/prompt returns 404 when the session is missing" $ do
    app <- mkApp
    req <- testPut ["api", "sessions", "20260701-999999-998", "prompt"]
      (A.encode (A.object [ "prompt" .= ("x" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 404

  it "PUT /api/sessions/<sid>/agent returns 200 when the session exists" $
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
      req <- testPut ["api", "sessions", sidTxt, "agent"]
        (A.encode (A.object [ "agent" .= ("dev" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200

  it "PUT /api/sessions/<sid>/agent with empty body clears the binding" $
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
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "agent"]
        (A.encode (A.object [ "agent" .= ("" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200

  it "PUT /api/sessions/<sid>/agent returns 404 when the session is missing" $ do
    app <- mkApp
    req <- testPut ["api", "sessions", "20260701-999999-999", "agent"]
      (A.encode (A.object [ "agent" .= ("dev" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 404

  it "PUT /api/sessions/<sid>/agent returns 400 on an invalid agent id" $ do
    app <- mkApp
    req <- testPut ["api", "sessions", "sess1", "agent"]
      (A.encode (A.object [ "agent" .= ("bad/id with spaces" :: T.Text) ]))
    status <- runAppStatus app req
    status `shouldBe` 400

  it "PUT /api/sessions/<sid>/agent atomically clears an existing system_override" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-061"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let aid = case mkAgentDefId "dev" of Right x -> x; Left _ -> error "aid"
          meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing (Just aid) (Just "one-off") Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "agent"]
        (A.encode (A.object [ "agent" .= ("zoe" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      -- Reload session.json and verify smAgent=zoe, smSystemOverride=Nothing
      let mp = sessionMetaPath paths sid
      mSaved <- A.decode <$> BL.readFile mp :: IO (Maybe A.Value)
      case mSaved of
        Just (A.Object o) -> do
          lookupK "agent" o `shouldBe` Just (A.String "zoe")
          lookupK "system_override" o `shouldBe` Just A.Null
        _ -> expectationFailure "session.json missing or unparseable"

  it "PUT /api/sessions/<sid>/prompt atomically clears an existing agent binding" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-062"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let aid = case mkAgentDefId "dev" of Right x -> x; Left _ -> error "aid"
          meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing (Just aid) Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "prompt"]
        (A.encode (A.object [ "prompt" .= ("be concise" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      let mp = sessionMetaPath paths sid
      mSaved <- A.decode <$> BL.readFile mp :: IO (Maybe A.Value)
      case mSaved of
        Just (A.Object o) -> do
          lookupK "agent" o `shouldBe` Just A.Null
          lookupK "system_override" o `shouldBe` Just (A.String "be concise")
        _ -> expectationFailure "session.json missing or unparseable"

  it "PUT /api/sessions/<sid>/agent with empty body does NOT clobber an active system_override" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-063"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing (Just "one-off") Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "agent"]
        (A.encode (A.object [ "agent" .= ("" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      let mp = sessionMetaPath paths sid
      mSaved <- A.decode <$> BL.readFile mp :: IO (Maybe A.Value)
      case mSaved of
        Just (A.Object o) -> do
          lookupK "agent" o `shouldBe` Just A.Null
          lookupK "system_override" o `shouldBe` Just (A.String "one-off")
        _ -> expectationFailure "session.json missing or unparseable"

  -- The "Add Seal Harness front matter" toggle. The endpoint persists the
  -- choice to session.json so subsequent turns resolve the system prompt
  -- accordingly (the agent's prompt alone when the front matter is off).
  it "PUT /api/sessions/<sid>/seal-front-matter sets seal_front_matter to false" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-080"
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
      req <- testPut ["api", "sessions", sidTxt, "seal-front-matter"]
        (A.encode (A.object [ "enabled" .= False ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      let mp = sessionMetaPath paths sid
      mSaved <- A.decode <$> BL.readFile mp :: IO (Maybe A.Value)
      case mSaved of
        Just (A.Object o) -> do
          lookupK "seal_front_matter" o `shouldBe` Just (A.Bool False)
        _ -> expectationFailure "session.json missing or unparseable"

  it "PUT /api/sessions/<sid>/seal-front-matter sets seal_front_matter back to true" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-081"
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
      -- Turn it off first.
      req0 <- testPut ["api", "sessions", sidTxt, "seal-front-matter"]
        (A.encode (A.object [ "enabled" .= False ]))
      s0 <- runAppStatus app req0
      s0 `shouldBe` 200
      -- Then back on.
      req <- testPut ["api", "sessions", sidTxt, "seal-front-matter"]
        (A.encode (A.object [ "enabled" .= True ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      let mp = sessionMetaPath paths sid
      mSaved <- A.decode <$> BL.readFile mp :: IO (Maybe A.Value)
      case mSaved of
        Just (A.Object o) -> do
          lookupK "seal_front_matter" o `shouldBe` Just (A.Bool True)
        _ -> expectationFailure "session.json missing or unparseable"

  it "PUT /api/sessions/<sid>/seal-front-matter rejects a missing 'enabled' field" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-082"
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
      req <- testPut ["api", "sessions", sidTxt, "seal-front-matter"]
        (A.encode (A.object []))
      status <- runAppStatus app req
      status `shouldBe` 400

  it "PUT /api/sessions/<sid>/agent sets agent_name to the agent's id" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-071"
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
      req <- testPut ["api", "sessions", sidTxt, "agent"]
        (A.encode (A.object [ "agent" .= ("zoe" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      let mp = sessionMetaPath paths sid
      mSaved <- A.decode <$> BL.readFile mp :: IO (Maybe A.Value)
      case mSaved of
        Just (A.Object o) -> lookupK "agent_name" o `shouldBe` Just (A.String "zoe")
        _ -> expectationFailure "session.json missing or unparseable"

  it "PUT /api/sessions/<sid>/prompt sets agent_name from the file's frontmatter id" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-072"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
          fileContent = "---\nid: my-uploaded-agent\n---\nYou are a helpful agent."
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "prompt"]
        (A.encode (A.object [ "prompt" .= (fileContent :: T.Text), "name" .= ("my-agent.md" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      let mp = sessionMetaPath paths sid
      mSaved <- A.decode <$> BL.readFile mp :: IO (Maybe A.Value)
      case mSaved of
        Just (A.Object o) -> do
          lookupK "agent" o `shouldBe` Just A.Null
          lookupK "system_override" o `shouldBe` Just (A.String fileContent)
          lookupK "agent_name" o `shouldBe` Just (A.String "my-uploaded-agent")
        _ -> expectationFailure "session.json missing or unparseable"

  it "PUT /api/sessions/<sid>/prompt falls back to the name field when no frontmatter id" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-073"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
          fileContent = "You are a helpful agent with no frontmatter."
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      req <- testPut ["api", "sessions", sidTxt, "prompt"]
        (A.encode (A.object [ "prompt" .= (fileContent :: T.Text), "name" .= ("random-prompt.md" :: T.Text) ]))
      status <- runAppStatus app req
      status `shouldBe` 200
      let mp = sessionMetaPath paths sid
      mSaved <- A.decode <$> BL.readFile mp :: IO (Maybe A.Value)
      case mSaved of
        Just (A.Object o) ->
          lookupK "agent_name" o `shouldBe` Just (A.String "random-prompt.md")
        _ -> expectationFailure "session.json missing or unparseable"

  it "GET /api/sessions emits agent from agent_name when set" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-074"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing (Just "my-uploaded-agent") Nothing True Nothing Nothing Nothing
                  Nothing
                  (UTCTime (fromGregorian 2026 7 1) 0)
                  (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      (_, body) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode sessions body: " ++ show body)
      length arr `shouldBe` 1
      case arr of
        (A.Object o : _) -> lookupK "agent" o `shouldBe` Just (A.String "my-uploaded-agent")
        _                -> expectationFailure "no session row"

  it "GET /api/sessions/:id/workdir returns 200 + the local workdir path" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let cacheDir = stateDir </> "cache"
          paths = fakePaths { spState = stateDir, spCache = cacheDir }
          sidTxt = "20260701-120000-099"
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
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions", sidTxt, "workdir"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> case lookupK "path" o of
          Just (A.String p) ->
            p `shouldBe` T.pack (cacheDir </> "workdirs" </> T.unpack sidTxt)
          other -> expectationFailure ("expected path string, got: " <> show other)
        _ -> expectationFailure ("expected JSON object, got: " <> show body)

  -- WU-6b: the reported workdir must be the one on the machine the session is
  -- RECORDED on, not the one on the current default. A resumed session reports
  -- where its work actually is.
  it "GET /api/sessions/:id/workdir follows the session's recorded machine" $
    withSystemTempDirectory "seal-api-machine" $ \stateDir -> do
      let cacheDir = stateDir </> "cache"
          homeDir = stateDir </> "home"
          paths = fakePaths { spHome = homeDir, spState = stateDir, spCache = cacheDir }
          sidTxt = "20260701-120000-098"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      -- machines.toml: "default" is the default, but this session is recorded on
      -- "builder", whose workspace differs.
      createDirectoryIfMissing True homeDir
      TIO.writeFile (homeDir </> "machines.toml") $ T.unlines
        [ "default = \"default\""
        , "[machines.default]"
        , "host = \"a.example.com\""
        , "user = \"seal\""
        , "workspace = \"/srv/default-ws\""
        , "[machines.builder]"
        , "host = \"b.example.com\""
        , "user = \"seal\""
        , "workspace = \"/srv/builder-ws\""
        ]
      let builder = case mkMachineName "builder" of
            Right n -> n; Left e -> error ("machine fixture: " <> T.unpack e)
          meta = SessionMeta sid "anthropic" "claude-sonnet-4" "web" Nothing Nothing Nothing Nothing Nothing True Nothing (Just builder) Nothing Nothing
                   (UTCTime (fromGregorian 2026 7 1) 0)
                   (UTCTime (fromGregorian 2026 7 1) 0) False False
      saveSessionMeta paths meta
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app (testRequest methodGet ["api", "sessions", sidTxt, "workdir"])
      status `shouldBe` 200
      case A.decode body :: Maybe A.Value of
        Just (A.Object o) -> case lookupK "path" o of
          Just (A.String p) ->
            -- The recorded machine's workspace, NOT the default's.
            p `shouldBe` T.pack ("/srv/builder-ws/workdirs/" <> T.unpack sidTxt)
          other -> expectationFailure ("expected path string, got: " <> show other)
        _ -> expectationFailure ("expected JSON object, got: " <> show body)

  it "GET /api/sessions/:id/workdir returns 404 for an unknown session" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "sessions", "unknown-sid-999", "workdir"])
    status `shouldBe` 404
