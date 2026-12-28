{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiPreambleSpec (spec) where

import Control.Monad (forM_)
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (isJust)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime(..), fromGregorian)
import Network.HTTP.Types (methodDelete, methodGet)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Seal.Config.Paths (SealPaths (..), sessionDir, sessionMarkPath, sessionMetaPath)
import Seal.Core.Types (mkSessionId, OpName (..))
import Seal.Gateway.API
import Seal.Gateway.Stream (gatewayFeatures)
import Seal.Gateway.Types.Stream (ChangedArea (..), changedFrameType)
import Seal.Git.Repo (ensureConfigRepo)
import Seal.Cron.Store (CronStore (..), memoryCronStore)
import Seal.Cron.Types (CronJob (..), mkCronJobId)
import Seal.Core.TurnEngine (buildSessionRegistry)
import Seal.Agent.VccCompaction (defaultVccConfig)
import Seal.ISA.Ops.Session (SessionSendDeps (..))
import Seal.ISA.Registry (lookupOp, registryToolDefs)
import Seal.Providers.Class (ToolDefinition (..))
import Seal.Security.Policy qualified as Policy (AutonomyLevel (Full))
import Seal.TestHelpers.FakeVault (makeFakeVaultRuntime)
import Seal.Session.Store (saveSessionMeta, updateSessionArchived)
import Seal.Handles.Tab (TabKind (KindAi))
import Seal.Tabs (insertTabH, snapshotTabs)
import Seal.Tabs.Types (Tab (..), TabList (..), TabRef (BoundSession), tabCount)
import Seal.Gateway.ApiFixtures

-- | Specs that read better as named values than as inline blocks: saved
-- settings announcing themselves, stale-version saves, the tools list, and
-- the session mark endpoint.
spec :: Spec
spec = do
  changedSpec
  staleSaveSpec
  toolsSpec
  markSpec

changedSpec :: Spec
changedSpec = describe "changed broadcasts" $ do
  it "providers: a create, an update, the default and a delete each announce providers; a refused create does not" $
    withSystemTempDirectory "seal-prov" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      (deps, seen) <- withChangeCapture =<< mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      refused <- testPost ["api", "providers"] (A.encode (A.object [ "name" .= ("no-such-provider" :: T.Text) ]))
      (refusedStatus, _) <- runAppBody app refused
      refusedStatus `shouldSatisfy` (>= 400)
      seen `shouldReturn` []
      create <- testPost ["api", "providers"]
        (A.encode (A.object
          [ "name" .= ("local-vllm" :: T.Text)
          , "type" .= ("openai-compatible" :: T.Text)
          , "api_key" .= ("sk-local" :: T.Text)
          , "base_url" .= ("http://localhost:8000/v1" :: T.Text)
          ]))
      (createStatus, _) <- runAppBody app create
      createStatus `shouldBe` 201
      update <- testPut ["api", "providers", "local-vllm"] (A.encode (A.object [ "default_model" .= ("my-model" :: T.Text) ]))
      (updateStatus, _) <- runAppBody app update
      updateStatus `shouldBe` 200
      dflt <- testPut ["api", "providers", "default"] (A.encode (A.object [ "provider" .= ("local-vllm" :: T.Text) ]))
      (defaultStatus, _) <- runAppBody app dflt
      defaultStatus `shouldBe` 200
      del <- testDelete ["api", "providers", "local-vllm"]
      (deleteStatus, _) <- runAppBody app del
      deleteStatus `shouldSatisfy` (\c -> c >= 200 && c < 300)
      seen `shouldReturn` replicate 4 ChangedProviders

  it "secrets: a store, an update and a delete each announce secrets with no name in the frame; a refused store does not" $ do
    vault <- makeFakeVaultRuntime []
    (deps, seen) <- withChangeCapture =<< mkProviderTestDeps "/tmp/seal-changed-secrets" "/tmp/seal-changed-secrets" vault
    let app = apiApp deps
    refused <- testPost ["api", "secrets"] (A.encode (A.object [ "name" .= ("" :: T.Text), "value" .= ("v" :: T.Text) ]))
    runAppStatus app refused `shouldReturn` 400
    seen `shouldReturn` []
    store <- testPost ["api", "secrets"] (A.encode (A.object [ "name" .= ("API_KEY" :: T.Text), "value" .= ("s3cret" :: T.Text) ]))
    runAppStatus app store `shouldReturn` 201
    update <- testPut ["api", "secrets", "API_KEY"] (A.encode (A.object [ "value" .= ("n3w" :: T.Text) ]))
    runAppStatus app update `shouldReturn` 200
    runAppStatus app (testRequest methodDelete ["api", "secrets", "API_KEY"]) `shouldReturn` 204
    seen `shouldReturn` replicate 3 ChangedSecrets
    changedFrameType ChangedSecrets `shouldBe` "secrets-changed"

  it "channels: a create, an update and a delete each announce channels; an update of an unknown channel does not" $
    withSystemTempDirectory "seal-chan" $ \tmp -> do
      let cfgRoot = tmp </> "config"
      createDirectoryIfMissing True cfgRoot
      ensureConfigRepo cfgRoot
      vault <- makeFakeVaultRuntime []
      (deps, seen) <- withChangeCapture =<< mkProviderTestDeps tmp cfgRoot vault
      let app = apiApp deps
      refused <- testPut ["api", "channels", "nope"] (A.encode (A.object [ "label" .= ("x" :: T.Text) ]))
      runAppStatus app refused `shouldReturn` 404
      seen `shouldReturn` []
      create <- testPost ["api", "channels"]
        (A.encode (A.object [ "id" .= ("sig1" :: T.Text), "kind" .= ("signal" :: T.Text), "account" .= ("+15555550123" :: T.Text) ]))
      runAppStatus app create `shouldReturn` 201
      update <- testPut ["api", "channels", "sig1"] (A.encode (A.object [ "label" .= ("Sig One" :: T.Text) ]))
      runAppStatus app update `shouldReturn` 200
      runAppStatus app (testRequest methodDelete ["api", "channels", "sig1"]) `shouldReturn` 204
      seen `shouldReturn` replicate 3 ChangedChannels

  it "schedules: a create, an update and a delete each announce schedules; a refused create does not" $
    withSystemTempDirectory "seal-cron-changed" $ \tmp -> do
      let paths = fakePaths { spState = tmp </> "state", spConfig = tmp </> "config" }
      createDirectoryIfMissing True (spState paths </> "sessions")
      createDirectoryIfMissing True (spConfig paths)
      base <- mkDepsFor paths
      store <- memoryCronStore
      (deps, seen) <- withChangeCapture (base { adCronStore = store })
      let app = apiApp deps
      refused <- testPost ["api", "cron"] (A.encode (A.object [ "name" .= ("Daily" :: T.Text), "schedule" .= ("not a schedule" :: T.Text), "prompt" .= ("x" :: T.Text) ]))
      refusedStatus <- runAppStatus app refused
      refusedStatus `shouldSatisfy` (>= 400)
      seen `shouldReturn` []
      create <- testPost ["api", "cron"] (A.encode (A.object [ "name" .= ("Daily" :: T.Text), "schedule" .= ("0 9 * * *" :: T.Text), "prompt" .= ("summarize" :: T.Text) ]))
      (createStatus, body) <- runAppBody app create
      createStatus `shouldBe` 201
      jid <- case A.decode body :: Maybe A.Value of
        Just (A.Object o) | Just (A.String i) <- lookupK "id" o -> pure i
        _ -> expectationFailure "expected a cron job with an id" >> pure ""
      update <- testPut ["api", "cron", jid] (A.encode (A.object [ "prompt" .= ("summarize again" :: T.Text) ]))
      runAppStatus app update `shouldReturn` 200
      deleteStatus <- runAppStatus app (testRequest methodDelete ["api", "cron", jid])
      deleteStatus `shouldSatisfy` (\c -> c >= 200 && c < 300)
      seen `shouldReturn` replicate 3 ChangedSchedules

staleSaveSpec :: Spec
staleSaveSpec = describe "stale saves" $ do
  let withApp body = withSystemTempDirectory "seal-stale" $ \tmp -> do
        deps <- mkDepsFor fakePaths { spState = tmp }
        body (apiApp deps)
      createWriter app = do
        req <- testPost ["api", "skills"] (A.encode (A.object
          [ "id" .= ("writer" :: T.Text), "description" .= ("first" :: T.Text), "body" .= ("b" :: T.Text) ]))
        (st, b) <- runAppBody app req
        st `shouldBe` 201
        pure (replyObject b)
      putWriter app fields = do
        req <- testPut ["api", "skills", "writer"] (A.encode (A.object fields))
        runAppBody app req

  it "lists versions among the server's features" $
    gatewayFeatures `shouldContain` ["versions"]

  it "a skill saved with the version it read is saved, with a new version" $ withApp $ \app -> do
    created <- createWriter app
    let v1 = textAt "version" created
    v1 `shouldSatisfy` isJust
    (st, b) <- putWriter app [ "description" .= ("second" :: T.Text), "if_version" .= v1 ]
    st `shouldBe` 200
    textAt "description" (replyObject b) `shouldBe` Just "second"
    textAt "version" (replyObject b) `shouldSatisfy` (\v -> isJust v && v /= v1)

  it "a skill saved with an older version is refused with the current skill, and stays as it is" $ withApp $ \app -> do
    created <- createWriter app
    let v1 = textAt "version" created
    (st2, theirs) <- putWriter app [ "description" .= ("theirs" :: T.Text), "body" .= ("b" :: T.Text) ]
    st2 `shouldBe` 200
    (st, b) <- putWriter app [ "description" .= ("mine" :: T.Text), "body" .= ("b" :: T.Text), "if_version" .= v1 ]
    st `shouldBe` 409
    bodyCode b `shouldBe` Just "stale_version"
    textAt "description" (detailsOf b) `shouldBe` Just "theirs"
    textAt "version" (detailsOf b) `shouldBe` textAt "version" (replyObject theirs)
    (_, now) <- runAppBody app (testRequest methodGet ["api", "skills", "writer"])
    textAt "description" (replyObject now) `shouldBe` Just "theirs"

  describe "schedules" $ do
    let withSchedule body = withSystemTempDirectory "seal-stale-cron" $ \tmp -> do
          base <- mkDepsFor fakePaths { spState = tmp }
          store <- memoryCronStore
          let app = apiApp base { adCronStore = store }
          req <- testPost ["api", "cron"] (A.encode (A.object
            [ "name" .= ("Daily" :: T.Text), "schedule" .= ("0 9 * * *" :: T.Text), "prompt" .= ("summarize" :: T.Text) ]))
          (st, b) <- runAppBody app req
          st `shouldBe` 201
          let created = replyObject b
          jid <- maybe (expectationFailure "expected an id" >> pure "") pure (textAt "id" created)
          body app store jid created
        putJob app jid fields = do
          req <- testPut ["api", "cron", jid] (A.encode (A.object fields))
          runAppBody app req

    it "a schedule's list row and its own read carry the same version" $
      withSchedule $ \app _ jid created -> do
        (_, one) <- runAppBody app (testRequest methodGet ["api", "cron", jid])
        (_, listed) <- runAppBody app (testRequest methodGet ["api", "cron"])
        let rows = case A.decode listed of
              Just [A.Object o] -> o
              _ -> KeyMap.empty
        textAt "version" created `shouldSatisfy` isJust
        textAt "version" (replyObject one) `shouldBe` textAt "version" created
        textAt "version" rows `shouldBe` textAt "version" created

    it "a schedule saved with the version it read is saved" $
      withSchedule $ \app _ jid created -> do
        (st, b) <- putJob app jid [ "prompt" .= ("mine" :: T.Text), "if_version" .= textAt "version" created ]
        st `shouldBe` 200
        textAt "prompt" (replyObject b) `shouldBe` Just "mine"

    it "a run recorded by the scheduler after the read leaves the save current" $
      withSchedule $ \app store jid created -> do
        let cid = case mkCronJobId jid of Right c -> c; Left _ -> error "cron id"
            fired = UTCTime (fromGregorian 2026 7 1) 0
        _ <- csModify store cid (\j -> j { cjLastFire = Just fired, cjRunCount = cjRunCount j + 1, cjConsecutiveFailures = 1, cjUpdatedAt = fired })
        (st, b) <- putJob app jid [ "prompt" .= ("mine" :: T.Text), "if_version" .= textAt "version" created ]
        st `shouldBe` 200
        textAt "prompt" (replyObject b) `shouldBe` Just "mine"
        lookupK "run_count" (replyObject b) `shouldBe` Just (A.Number 1)

    it "the scheduler switching the schedule off after the read makes the save stale" $
      withSchedule $ \app store jid created -> do
        let cid = case mkCronJobId jid of Right c -> c; Left _ -> error "cron id"
        _ <- csModify store cid (\j -> j { cjEnabled = not (cjEnabled j) })
        (st, b) <- putJob app jid [ "prompt" .= ("mine" :: T.Text), "if_version" .= textAt "version" created ]
        st `shouldBe` 409
        bodyCode b `shouldBe` Just "stale_version"
        textAt "prompt" (detailsOf b) `shouldBe` Just "summarize"
        fmap cjPrompt <$> csRead store cid `shouldReturn` Just "summarize"

    it "a schedule saved without a version is saved as before" $
      withSchedule $ \app store jid _ -> do
        let cid = case mkCronJobId jid of Right c -> c; Left _ -> error "cron id"
        _ <- csModify store cid (\j -> j { cjRunCount = cjRunCount j + 1 })
        (st, _) <- putJob app jid [ "prompt" .= ("mine" :: T.Text) ]
        st `shouldBe` 200
        fmap cjPrompt <$> csRead store cid `shouldReturn` Just "mine"

-- | The tools an agent can be given: the names the model is offered, from
-- the registry every session builds.
toolsSpec :: Spec
toolsSpec = describe "the tools list" $ do
  it "is listed among the server's features as tools" $
    gatewayFeatures `shouldContain` ["tools"]

  it "GET /api/tools answers the names of the session registry's tools, in its order" $ do
    let unused :: String -> a
        unused what = error ("not needed for tool names: " <> what)
        registry = buildSessionRegistry (unused "vault") (unused "paths") (unused "clone") (unused "backends")
          (unused "workspace") [] (unused "session") 0 Policy.Full Nothing (unused "start wiring")
          (unused "handoff") (SessionSendDeps { ssdSend = Nothing }) (unused "harness registry") (unused "tmux") Nothing (unused "caps") True Nothing
        offered = [ n | ToolDefinition (OpName n) _ _ <- registryToolDefs registry ]
    deps <- mkDepsFor fakePaths
    (st, b) <- runAppBody (apiApp deps) (testRequest methodGet ["api", "tools"])
    st `shouldBe` 200
    A.decode b `shouldBe` Just (map (\n -> A.object [ "name" .= n ]) offered)
    offered `shouldContain` ["SHELL_EXEC"]

  it "offers VCC_RECALL only when VCC compaction is enabled" $ do
    let unused :: String -> a
        unused what = error ("not needed for tool names: " <> what)
        mk = buildSessionRegistry (unused "vault") (unused "paths") (unused "clone") (unused "backends")
          (unused "workspace") [] (unused "session") 0 Policy.Full Nothing (unused "start wiring")
          (unused "handoff") (SessionSendDeps { ssdSend = Nothing }) (unused "harness registry") (unused "tmux") Nothing (unused "caps") True
        names r = [ n | ToolDefinition (OpName n) _ _ <- registryToolDefs r ]
    names (mk Nothing) `shouldNotContain` ["VCC_RECALL"]
    let on = mk (Just defaultVccConfig)
    names on `shouldContain` ["VCC_RECALL"]
    isJust (lookupOp on (OpName "VCC_RECALL")) `shouldBe` True

  it "does not offer the harness opcodes: they cannot do anything until the backend ships" $ do
    let unused :: String -> a
        unused what = error ("not needed for tool names: " <> what)
        registry = buildSessionRegistry (unused "vault") (unused "paths") (unused "clone") (unused "backends")
          (unused "workspace") [] (unused "session") 0 Policy.Full Nothing (unused "start wiring")
          (unused "handoff") (SessionSendDeps { ssdSend = Nothing }) (unused "harness registry") (unused "tmux") Nothing (unused "caps") True Nothing
        offered = [ n | ToolDefinition (OpName n) _ _ <- registryToolDefs registry ]
    -- HARNESS_START only opens a bare tmux window (it never launches the
    -- tool it is asked for), HARNESS_LIST can only show what HARNESS_START
    -- inserted, and HARNESS_STOP kills a fixed window. So every session of
    -- every user paid the catalog tokens for three tools that could not do
    -- the job. They stay REGISTERED (a transcript naming one still
    -- replays), they are just no longer advertised.
    offered `shouldNotContain` ["HARNESS_LIST", "HARNESS_START", "HARNESS_STOP"]
    -- Not a blanket removal: the neighbour in the same list stays.
    offered `shouldContain` ["WEB_SEARCH"]

  it "still dispatches a harness opcode a transcript names, though it is not advertised" $ do
    let unused :: String -> a
        unused what = error ("not needed for tool names: " <> what)
        registry = buildSessionRegistry (unused "vault") (unused "paths") (unused "clone") (unused "backends")
          (unused "workspace") [] (unused "session") 0 Policy.Full Nothing (unused "start wiring")
          (unused "handoff") (SessionSendDeps { ssdSend = Nothing }) (unused "harness registry") (unused "tmux") Nothing (unused "caps") True Nothing
    -- Hiding is not unregistering: 'hideOpcodes' leaves the dispatch map
    -- intact, so an old transcript that called HARNESS_LIST still replays.
    isJust (lookupOp registry (OpName "HARNESS_LIST")) `shouldBe` True

markSpec :: Spec
markSpec = describe "PUT /api/sessions/:id/mark" $ do
  let sidTxt = "20260701-120000-061"
      sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"

  it "returns 200 {ok:true} and the session list then reports the mark" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      saveSessionMeta paths (markMeta sid)
      deps <- mkDepsFor paths
      let app = apiApp deps
      st <- runAppStatus app =<< testPut ["api", "sessions", sidTxt, "mark"]
        (A.encode (A.object [ "mark" .= ("on_hold" :: T.Text) ]))
      st `shouldBe` 200
      (listStatus, listBody) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      listStatus `shouldBe` 200
      markOf [sidTxt] listBody `shouldBe` Just "on_hold"

  it "each non-active mark closes that session's own tab" $
    forM_ ["on_hold" :: T.Text, "done", "abandoned"] $ \word ->
      withSystemTempDirectory "seal-api" $ \stateDir -> do
        let paths = fakePaths { spState = stateDir }
            otherTxt = "20260701-120000-062"
            other = case mkSessionId otherTxt of Right s -> s; Left _ -> error "sid"
        saveSessionMeta paths (markMeta other)
        saveSessionMeta paths (markMeta sid)
        deps <- mkDepsFor paths
        _ <- insertTabH (adTabsHandle deps) (BoundSession other) KindAi Nothing
        _ <- insertTabH (adTabsHandle deps) (BoundSession sid) KindAi Nothing
        st <- runAppStatus (apiApp deps) =<< testPut ["api", "sessions", sidTxt, "mark"]
          (A.encode (A.object [ "mark" .= word ]))
        st `shouldBe` 200
        tl <- snapshotTabs (adTabsHandle deps)
        -- Only this session's tab went; the other one is untouched.
        map tRef (tlTabs tl) `shouldBe` [BoundSession other]

  -- Deliberate API totality with no requirement and no caller: it is named so
  -- it is not mistaken for symmetry with /archived (design §5.3).
  it "accepts mark:active, removes the file, and creates no tab" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      saveSessionMeta paths (markMeta sid)
      deps <- mkDepsFor paths
      let app = apiApp deps
      _ <- runAppStatus app =<< testPut ["api", "sessions", sidTxt, "mark"]
        (A.encode (A.object [ "mark" .= ("done" :: T.Text) ]))
      doesFileExist (sessionMarkPath paths sid) `shouldReturn` True
      st <- runAppStatus app =<< testPut ["api", "sessions", sidTxt, "mark"]
        (A.encode (A.object [ "mark" .= ("active" :: T.Text) ]))
      st `shouldBe` 200
      doesFileExist (sessionMarkPath paths sid) `shouldReturn` False
      tl <- snapshotTabs (adTabsHandle deps)
      tabCount tl `shouldBe` 0

  it "returns 404 for an unknown session" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      deps <- mkDepsFor paths
      st <- runAppStatus (apiApp deps) =<< testPut
        ["api", "sessions", "20260701-120000-063", "mark"]
        (A.encode (A.object [ "mark" .= ("done" :: T.Text) ]))
      st `shouldBe` 404

  describe "400s, whose body never echoes the caller-supplied id" $ do
    let badBodies =
          [ ("a missing field", A.encode (A.object []))
          , ("a non-string", A.encode (A.object [ "mark" .= (3 :: Int) ]))
          , ("a word outside the closed set", A.encode (A.object [ "mark" .= ("resume" :: T.Text) ]))
          , ("a case variant", A.encode (A.object [ "mark" .= ("Done" :: T.Text) ]))
          , ("invalid JSON", "{ not json")
          ]
    it "is 400 for each bad body, and never echoes the id" $
      withSystemTempDirectory "seal-api" $ \stateDir -> do
        let paths = fakePaths { spState = stateDir }
        saveSessionMeta paths (markMeta sid)
        deps <- mkDepsFor paths
        let app = apiApp deps
        let noId b t = not (BS.isInfixOf (TE.encodeUtf8 t) b)
        forM_ badBodies $ \(why, body) -> do
          (st, resp) <- runAppBody app =<< testPut ["api", "sessions", sidTxt, "mark"] body
          st `shouldBe` 400
          -- The fixed 400 text never echoes the caller-supplied id.
          (why, noId (BL.toStrict resp) sidTxt) `shouldBe` (why :: T.Text, True)
        -- The mark was never written by any of the refused requests.
        doesFileExist (sessionMarkPath paths sid) `shouldReturn` False

    it "is 400 for a malformed session id, and the body does not echo it" $
      withSystemTempDirectory "seal-api" $ \stateDir -> do
        let paths = fakePaths { spState = stateDir }
        deps <- mkDepsFor paths
        (st, resp) <- runAppBody (apiApp deps) =<< testPut
          ["api", "sessions", "not an id", "mark"]
          (A.encode (A.object [ "mark" .= ("done" :: T.Text) ]))
        st `shouldBe` 400
        BL.toStrict resp `shouldSatisfy` not . BS.isInfixOf (TE.encodeUtf8 "not an id")

  -- The mark does not read or write session.json, so a corrupt one cannot
  -- block a mark change (contrast PUT …/description).
  it "succeeds for a corrupt session.json, and the list still skips that session" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      createDirectoryIfMissing True (sessionDir paths sid)
      writeFile (sessionMetaPath paths sid) "{ not json"
      deps <- mkDepsFor paths
      let app = apiApp deps
      st <- runAppStatus app =<< testPut ["api", "sessions", sidTxt, "mark"]
        (A.encode (A.object [ "mark" .= ("done" :: T.Text) ]))
      st `shouldBe` 200
      (listStatus, listBody) <- runAppBody app (testRequest methodGet ["api", "sessions"])
      listStatus `shouldBe` 200
      BL.toStrict listBody `shouldSatisfy` not . BS.isInfixOf (TE.encodeUtf8 sidTxt)

  it "succeeds for an already-archived session and leaves it in /api/sessions/archived" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      saveSessionMeta paths (markMeta sid)
      _ <- updateSessionArchived paths sid True
      deps <- mkDepsFor paths
      let app = apiApp deps
      st <- runAppStatus app =<< testPut ["api", "sessions", sidTxt, "mark"]
        (A.encode (A.object [ "mark" .= ("done" :: T.Text) ]))
      st `shouldBe` 200
      (archStatus, archBody) <- runAppBody app (testRequest methodGet ["api", "sessions", "archived"])
      archStatus `shouldBe` 200
      BL.toStrict archBody `shouldSatisfy` BS.isInfixOf (TE.encodeUtf8 sidTxt)

  it "broadcasts a lists frame" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
      saveSessionMeta paths (markMeta sid)
      (deps, frames) <- withListsCapture =<< mkDepsFor paths
      frames `shouldReturn` 0
      st <- runAppStatus (apiApp deps) =<< testPut ["api", "sessions", sidTxt, "mark"]
        (A.encode (A.object [ "mark" .= ("done" :: T.Text) ]))
      st `shouldBe` 200
      frames `shouldReturn` 1
