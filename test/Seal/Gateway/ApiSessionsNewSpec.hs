{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiSessionsNewSpec (specWith) where

import Control.Concurrent (threadDelay)
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as BS
import Data.Text qualified as T
import Network.HTTP.Types (methodGet)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Seal.Agent.Def.Backend (adbUpdate)
import Seal.Agent.Def.Types (agentDefIdText, mkAgentDefId)
import Seal.Config.File (RuntimeConfig (..), defaultRuntimeConfig)
import Seal.Config.Paths (SealPaths (..), sessionConversationPath)
import Seal.Config.Machines (machineNameText)
import Seal.Core.Types (sessionIdText)
import Seal.Gateway.API
import Seal.Gateway.Stream (gatewayFeatures)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (listSessions, newSession)
import Seal.Handles.Tab (TabKind (KindProvider))
import Seal.Tabs (insertTabH)
import Seal.Tabs.Types (TabRef (BoundSession))
import Seal.Gateway.ApiFixtures

-- | Takes the state dir the aggregate created, so the suite keeps
-- exactly one shared temp dir (see @Seal.Gateway.ApiSpec@).
specWith :: FilePath -> Spec
specWith sharedStateDir = do
  let mkPaths = fakePaths { spState = sharedStateDir }
      mkApp = apiApp <$> mkDepsFor mkPaths

  it "POST /api/sessions/new creates a bare session and returns 200 + session_id" $ do
    app <- mkApp
    req <- testPost ["api", "sessions", "new"]
      (A.encode (A.object [ "provider" .= ("anthropic" :: T.Text), "model" .= ("claude-sonnet-4" :: T.Text) ]))
    (status, body) <- runAppBody app req
    status `shouldBe` 200
    case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> case KeyMap.lookup (Key.fromText "session_id") o of
        Just (A.String sid) -> T.length sid `shouldSatisfy` (> 0)
        _ -> expectationFailure ("expected session_id string, got: " <> show body)
      _ -> expectationFailure ("expected JSON object, got: " <> show body)
    -- No tab should have been inserted (bare session).
    app2 <- mkApp
    ( _, body2) <- runAppBody app2 (testRequest methodGet ["api", "tabs"])
    case A.decode body2 :: Maybe [A.Value] of
      Just tabs -> tabs `shouldSatisfy` null
      Nothing   -> expectationFailure "expected a tabs array"

  it "POST /api/sessions/new with headless=true labels the session channel \"bg\"" $ do
    meta <- postSessionNewMeta
      (A.object [ "provider" .= ("anthropic" :: T.Text), "model" .= ("claude-sonnet-4" :: T.Text), "headless" .= True ])
    -- /bg sessions carry channel "bg": TurnEngine.shouldAutoTab keys off it to
    -- keep a headless turn out of Active Tabs.
    smChannel meta `shouldBe` "bg"

  it "POST /api/sessions/new without a headless field labels the session channel \"web\"" $ do
    -- The default must stay "web" — the web UI calls this endpoint too.
    metaWeb <- postSessionNewMeta (A.object [])
    smChannel metaWeb `shouldBe` "web"
    -- An explicit `{"headless": false}` is also "web".
    metaExplicit <- postSessionNewMeta (A.object [ "headless" .= False ])
    smChannel metaExplicit `shouldBe` "web"

  it "POST /api/sessions/new marks an agent named in the request as the person's choice" $ do
    chosen <- postSessionNewMeta (A.object [ "agent" .= ("zoe" :: T.Text) ])
    (agentDefIdText <$> smAgent chosen) `shouldBe` Just "zoe"
    smAgentChosen chosen `shouldBe` True
    -- Without one the session gets the default, which nobody chose.
    unchosen <- postSessionNewMeta (A.object [])
    smAgentChosen unchosen `shouldBe` False

  it "POST /api/sessions/new marks a provider or model named in the request as the person's choice" $ do
    picked <- postSessionNewMeta (A.object [ "provider" .= ("ollama" :: T.Text), "model" .= ("qwen3" :: T.Text) ])
    smModel picked `shouldBe` "qwen3"
    smModelChosen picked `shouldBe` True
    onlyProvider <- postSessionNewMeta (A.object [ "provider" .= ("ollama" :: T.Text) ])
    smModelChosen onlyProvider `shouldBe` True
    -- Without either the session runs the default model, which nobody chose.
    unpicked <- postSessionNewMeta (A.object [ "agent" .= ("zoe" :: T.Text) ])
    smModelChosen unpicked `shouldBe` False

  it "POST /api/sessions/new honors an explicit channel (chat-channel origin)" $ do
    metaTg <- postSessionNewMeta (A.object [ "channel" .= ("telegram" :: T.Text) ])
    smChannel metaTg `shouldBe` "telegram"
    -- headless still wins: a bg session must stay "bg".
    metaBg <- postSessionNewMeta
      (A.object [ "channel" .= ("telegram" :: T.Text), "headless" .= True ])
    smChannel metaBg `shouldBe` "bg"

  it "POST /api/sessions/:id/new on a nonexistent session returns 404" $ do
    app <- mkApp
    req <- testPost ["api", "sessions", "99999999-000000-000", "new"] (A.encode (A.object []))
    status <- runAppStatus app req
    status `shouldBe` 404

  it "POST /api/sessions/:id/new on an existing session rebinds its tab + returns 200" $ do
    app <- mkApp
    -- First create a provider tab (which mints a session).
    req1 <- testPost ["api", "tabs", "new"]
      (A.encode (A.object [ "kind" .= ("provider" :: T.Text), "provider" .= ("anthropic" :: T.Text), "model" .= ("claude-sonnet-4" :: T.Text) ]))
    (s1, b1) <- runAppBody app req1
    s1 `shouldBe` 200
    oldSid <- case A.decode b1 :: Maybe A.Value of
      Just (A.Object o) -> case KeyMap.lookup (Key.fromText "session_id") o of
        Just (A.String sid) -> pure sid
        _ -> pure (error "expected session_id in tab-new response")
      _ -> pure (error "expected JSON object")
    -- Sleep >1ms so the new session mints a distinct id (formatSessionId is
    -- millisecond-precision; back-to-back mint calls in the same ms would
    -- collide).
    threadDelay 5000  -- 5ms
    -- Now POST /api/sessions/<oldSid>/new — should rebind the tab to a fresh sid.
    req2 <- testPost ["api", "sessions", oldSid, "new"] (A.encode (A.object []))
    (s2, b2) <- runAppBody app req2
    s2 `shouldBe` 200
    let mResp = A.decode b2 :: Maybe A.Value
    case mResp of
      Just (A.Object o) -> do
        case KeyMap.lookup (Key.fromText "session_id") o of
          Just (A.String newSid) -> newSid `shouldNotBe` oldSid
          _ -> expectationFailure ("expected session_id, got: " <> show b2)
        case KeyMap.lookup (Key.fromText "rebound") o of
          Just (A.Bool r) -> r `shouldBe` True
          _ -> expectationFailure ("expected rebound: true, got: " <> show b2)
        case KeyMap.lookup (Key.fromText "tab_index") o of
          Just (A.Number n) -> n `shouldBe` 0
          _ -> expectationFailure ("expected tab_index: 0, got: " <> show b2)
      _ -> expectationFailure ("expected JSON object, got: " <> show b2)
    -- The tab should now be bound to the NEW sid (one tab; ref != oldSid).
    ( _, tabsBody) <- runAppBody app (testRequest methodGet ["api", "tabs"])
    case A.decode tabsBody :: Maybe [A.Value] of
      Just [A.Object tabObj] ->
        case KeyMap.lookup (Key.fromText "session_id") tabObj of
          Just (A.String sid') -> sid' `shouldNotBe` oldSid
          _ -> expectationFailure "expected session_id in tab row"
      Just xs -> expectationFailure ("expected one tab, got " <> show (length xs))
      Nothing -> expectationFailure "expected a tabs array"

  -- ── WU-6: POST /api/sessions/:id/new accepts provider/model/channel and
  -- reports the outcome in a 200 body (never a 400 — see the D2 rationale
  -- in the plan: the session is minted before the rebind, so a 400 would
  -- discard the id the caller needs to print the warning + confirmation).
  describe "POST /api/sessions/:id/new (WU-6)" $ do
    it "honours provider/model/channel overrides (D2)" $
      withRebindNewEnv defaultRuntimeConfig (\_ -> pure ()) $ \deps paths -> do
        oldMeta <- newSession paths "old-prov" "old-model" "web" Nothing Nothing
        -- Bind a tab so the real rebind path is exercised (not the
        -- no-tab path).
        _ <- insertTabH (adTabsHandle deps) (BoundSession (smId oldMeta)) KindProvider Nothing
        threadDelay 5000  -- >1ms: sid minting is millisecond-precision
        req <- testPost ["api", "sessions", sessionIdText (smId oldMeta), "new"]
          (A.encode (A.object
            [ "provider" .= ("x" :: T.Text)
            , "model"    .= ("y" :: T.Text)
            , "channel"  .= ("telegram" :: T.Text) ]))
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 200
        o <- decodedObject body
        lookupK "provider" o `shouldBe` Just (A.String "x")
        lookupK "model" o `shouldBe` Just (A.String "y")
        lookupK "rebound" o `shouldBe` Just (A.Bool True)
        lookupK "rebind_error" o `shouldBe` Just A.Null
        newSid <- sidFromRebindResponse body
        newSid `shouldNotBe` smId oldMeta
        meta <- readSessionMeta paths newSid
        smProvider meta `shouldBe` "x"
        smModel meta `shouldBe` "y"
        smChannel meta `shouldBe` "telegram"

    it "inherits provider/model, takes the agent from config defaults, labels web" $
      withRebindNewEnv (defaultRuntimeConfig { rcDefaultAgent = Just "zoe" })
                       (`adbUpdate` zoeDef) $ \deps paths -> do
        let oldAgent = case mkAgentDefId "old-agent" of
              Right x -> x
              Left _  -> error "old agent id"
        oldMeta <- newSession paths "anthropic" "claude-sonnet-4" "web" (Just oldAgent) Nothing
        _ <- insertTabH (adTabsHandle deps) (BoundSession (smId oldMeta)) KindProvider Nothing
        threadDelay 5000
        req <- testPost ["api", "sessions", sessionIdText (smId oldMeta), "new"]
          (A.encode (A.object []))
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 200
        o <- decodedObject body
        lookupK "provider" o `shouldBe` Just (A.String "anthropic")
        lookupK "model" o `shouldBe` Just (A.String "claude-sonnet-4")
        newSid <- sidFromRebindResponse body
        meta <- readSessionMeta paths newSid
        smProvider meta `shouldBe` "anthropic"
        smModel meta `shouldBe` "claude-sonnet-4"
        smChannel meta `shouldBe` "web"
        -- D8: the config-default agent, NOT the old session's agent.
        smAgent meta `shouldBe` Just zoeIdForTest

    it "returns tab_index null + rebound false when no tab is bound" $
      withRebindNewEnv defaultRuntimeConfig (\_ -> pure ()) $ \deps paths -> do
        oldMeta <- newSession paths "anthropic" "m" "web" Nothing Nothing
        threadDelay 5000
        req <- testPost ["api", "sessions", sessionIdText (smId oldMeta), "new"]
          (A.encode (A.object []))
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 200
        o <- decodedObject body
        lookupK "tab_index" o `shouldBe` Just A.Null
        lookupK "rebound" o `shouldBe` Just (A.Bool False)
        lookupK "rebind_error" o `shouldBe` Just A.Null
        -- The session is still minted: the caller needs the id even when
        -- there was no tab to rebind.
        newSid <- sidFromRebindResponse body
        _ <- readSessionMeta paths newSid
        pure ()

  -- ── /new -x on the chat-channel (HTTP API) path ──────────────────────
  -- The chat-channel loop calls these two endpoints, not the registry /new
  -- command. Both must thread the `machine` through, and reject an unknown
  -- name BEFORE minting, or `-x tokyo` silently created an unpinned session
  -- that ran on the default machine (the reported bug).
  describe "session machine selection (chat-channel /new -x)" $ do

    it "POST /api/sessions/new persists the requested machine" $
      withMachineSessionEnv $ \deps paths -> do
        m <- machineOfNewSession deps paths
               (A.object [ "channel" .= ("telegram" :: T.Text)
                         , "machine" .= ("tokyo" :: T.Text) ])
        m `shouldBe` Just "tokyo"

    it "a fork through POST /api/sessions/new stays on the parent's machine" $
      withMachineSessionEnv $ \deps paths -> do
        let app = apiApp deps
        parent <- postSessionNewIn app (A.object [ "machine" .= ("tokyo" :: T.Text) ])
        BS.writeFile (sessionConversationPath paths parent) (userConvLine "one")
        -- Session ids are minted to the millisecond.
        threadDelay 20000
        m <- machineOfNewSession deps paths
               (A.object [ "branch_from" .= sessionIdText parent, "branch_conv_len" .= (1 :: Int) ])
        m `shouldBe` Just "tokyo"

    it "the server lists machines among its features" $
      gatewayFeatures `shouldContain` ["machines"]

    it "POST /api/sessions/new records the default machine when machine is omitted" $
      -- A session runs where it started: a later change of the default
      -- must not move it.
      withMachineSessionEnv $ \deps paths -> do
        m <- machineOfNewSession deps paths (A.object [ "channel" .= ("telegram" :: T.Text) ])
        m `shouldBe` Just "arrakis"

    it "POST /api/sessions/new records local when no default is set and local is allowed" $
      withSystemTempDirectory "seal-machine-local" $ \tmp -> do
        createDirectoryIfMissing True (tmp </> "sessions")
        let paths = fakePaths { spState = tmp, spHome = tmp, spConfig = tmp }
        deps <- mkDepsFor paths
        m <- machineOfNewSession deps paths (A.object [])
        m `shouldBe` Just "local"

    it "POST /api/sessions/new rejects an unknown machine with 400 and mints nothing" $
      withMachineSessionEnv $ \deps paths -> do
        beforeSessions <- listSessions paths
        req <- testPost ["api", "sessions", "new"]
          (A.encode (A.object [ "machine" .= ("nope" :: T.Text) ]))
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 400
        case A.decode body :: Maybe A.Value of
          Just (A.Object o) -> case lookupK "error" o of
            Just (A.String e) -> do
              "unknown execution machine \"nope\"" `T.isInfixOf` e `shouldBe` True
              "tokyo" `T.isInfixOf` e `shouldBe` True
            _ -> expectationFailure ("expected an error string, got: " <> show body)
          _ -> expectationFailure ("expected a JSON object, got: " <> show body)
        afterSessions <- listSessions paths
        length afterSessions `shouldBe` length beforeSessions

    it "POST /api/sessions/:id/new persists the machine override" $
      withMachineSessionEnv $ \deps paths -> do
        oldMeta <- newSession paths "anthropic" "claude-sonnet-4" "telegram" Nothing Nothing
        threadDelay 5000
        req <- testPost ["api", "sessions", sessionIdText (smId oldMeta), "new"]
          (A.encode (A.object [ "machine" .= ("tokyo" :: T.Text) ]))
        (status, body) <- runAppBody (apiApp deps) req
        status `shouldBe` 200
        newSid <- sidFromRebindResponse body
        meta <- readSessionMeta paths newSid
        (machineNameText <$> smMachine meta) `shouldBe` Just "tokyo"

    it "POST /api/sessions/:id/new rejects an unknown machine with 400 before minting" $
      withMachineSessionEnv $ \deps paths -> do
        oldMeta <- newSession paths "anthropic" "claude-sonnet-4" "telegram" Nothing Nothing
        beforeSessions <- listSessions paths
        req <- testPost ["api", "sessions", sessionIdText (smId oldMeta), "new"]
          (A.encode (A.object [ "machine" .= ("nope" :: T.Text) ]))
        status <- runAppStatus (apiApp deps) req
        status `shouldBe` 400
        afterSessions <- listSessions paths
        length afterSessions `shouldBe` length beforeSessions

    it "GET /api/sessions shows an unpinned session's resolved default, not local" $
      -- The second half of the reported bug: a session with no recorded
      -- machine showed the hardcoded `local` even though local is forbidden.
      -- The sidebar must show the machine the session actually resolves to.
      withMachineSessionEnv $ \deps paths -> do
        _ <- newSession paths "anthropic" "claude-sonnet-4" "web" Nothing Nothing
        (status, body) <- runAppBody (apiApp deps)
          (testRequest methodGet ["api", "sessions"])
        status `shouldBe` 200
        case A.decode body :: Maybe [A.Value] of
          Just [A.Object o] ->
            lookupK "machine" o `shouldBe` Just (A.String "arrakis")
          other -> expectationFailure
            ("expected exactly one session row, got: " <> show other)

  -- The rebind-failure branch is not reliably inducible over HTTP (it needs
  -- an out-of-range race or a same-millisecond sid collision), so it is
  -- pinned through the pure response builder the handler calls.
  describe "rebindNewResponse" $ do
    it "renders the no-tab response (tab_index null, rebound false)" $
      rebindNewResponse "20260101-000000-000" Nothing False Nothing "anthropic" "m"
        `shouldBe` A.object
          [ "session_id"   .= ("20260101-000000-000" :: T.Text)
          , "tab_index"    .= (Nothing :: Maybe Int)
          , "rebound"      .= False
          , "rebind_error" .= (Nothing :: Maybe T.Text)
          , "provider"     .= ("anthropic" :: T.Text)
          , "model"        .= ("m" :: T.Text)
          ]
    it "renders the rebind-failure response (200 body carrying the raw error)" $
      rebindNewResponse "sid" (Just 2) False (Just "tab index out of range") "p" "m"
        `shouldBe` A.object
          [ "session_id"   .= ("sid" :: T.Text)
          , "tab_index"    .= Just (2 :: Int)
          , "rebound"      .= False
          , "rebind_error" .= (Just "tab index out of range" :: Maybe T.Text)
          , "provider"     .= ("p" :: T.Text)
          , "model"        .= ("m" :: T.Text)
          ]
