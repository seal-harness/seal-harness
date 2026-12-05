{-# LANGUAGE OverloadedStrings #-}
-- | The red tests for WU1 of the new-session field suggestions feature:
-- 'Seal.Providers.Decision'. One 'describe' per numbered item of the plan,
-- plus one for the key smart constructors (whose charset is the
-- anti-injection boundary the rest of the module relies on).
--
-- Everything runs against **loopback Warp fakes**: no real decision model and
-- no external network. The one test that would need a live server is
-- @pendingWith@, so the suite never depends on an Ollama install.
module Seal.Providers.DecisionSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Exception (bracket)
import Data.Aeson (Value, eitherDecode, encode, object, (.=))
import Data.ByteString.Lazy qualified as BL
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Network.HTTP.Client
  ( Manager, defaultManagerSettings, managerSetProxy, newManager, noProxy
  , parseRequest, proxy )
-- The internal import is deliberate: @mSetProxy@ is the only way to observe the
-- proxy decision a 'Manager' applies to a 'Request', and the plan requires
-- asserting that the decision client's manager is proxy-free. Precedent:
-- test/Seal/SourceControl/AccessCheckSpec.hs:28 imports 'ResponseTimeout' from
-- this same internal module to observe a value with no public accessor.
import Network.HTTP.Client.Internal (mSetProxy)
import Network.HTTP.Types (status200, status302, status400, status500)
import Network.Wai (Application, responseLBS)
import Network.Wai qualified as Wai
import Network.Wai.Handler.Warp (testWithApplication)
import System.Environment (lookupEnv, setEnv, unsetEnv)
import Test.Hspec

import Seal.Providers.Decision
import Seal.Security.Secrets (mkApiKey)
import Seal.TestHelpers.RawHttpServer (freePort)

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------

-- | A key we minted ourselves. The fixtures use only known-good literals, so
-- the unreachable left arm mirrors the repo's fixture idiom
-- (@test/Seal/SourceControl/AccessCheckSpec.hs:47@).
qk :: Text -> QuestionKey
qk t = either (\e -> error ("test fixture: " <> T.unpack e)) id (mkQuestionKey t)

ok :: Text -> OptionKey
ok t = either (\e -> error ("test fixture: " <> T.unpack e)) id (mkOptionKey t)

repoInstructions, modelInstructions :: Text
repoInstructions = "Which repository does this message belong to?"
modelInstructions = "Which model does this message want?"

qRepo :: Question
qRepo = ChoiceQ (qk "repo") repoInstructions
  [ (ok "r0", "acme/widgets")
  , (ok "r1", "acme/gadgets")
  ]

qModel :: Question
qModel = ChoiceQ (qk "model") modelInstructions
  [ (ok "m0", "anthropic::claude-sonnet-4")
  , (ok "m1", "ollama::nimble")
  ]

-- | The state a caller would send: the message plus the allow-listed recent
-- sessions.
sampleState :: Value
sampleState = object
  [ "message" .= ("add a retry to the cron parser" :: Text)
  , "recent"  .= [object ["repo" .= ("acme/widgets" :: Text)]]
  ]

-- | @{"answers": ...}@ — a well-formed reply envelope.
answersBody :: Value -> BL.ByteString
answersBody answers = encode (object ["answers" .= answers])

-- | One entry of the @answers@ object.
choiceAnswer :: Text -> Value -> Maybe Double -> Value
choiceAnswer choice probs conf = object $
  [ "type" .= ("choice" :: Text)
  , "choice" .= choice
  , "probabilities" .= probs
  ] <> maybe [] (\c -> ["confidence" .= c]) conf

-- | A manager built the way production builds it: proxy-free, so an inherited
-- @HTTP_PROXY@ cannot re-route a loopback endpoint off this machine.
proxyFreeManager :: IO Manager
proxyFreeManager = newManager (managerSetProxy noProxy defaultManagerSettings)

-- | A client pointed at a local fake, with an injectable deadline. The refusal
-- sink records nothing here: a test that cares passes its own.
clientAt :: Int -> Int -> IO DecisionClient
clientAt port deadlineMicro = do
  mgr <- proxyFreeManager
  pure DecisionClient
    { dcBaseUrl = "http://127.0.0.1:" <> T.pack (show port)
    , dcModel = "nimble"
    , dcManager = mgr
    , dcDeadlineMicro = deadlineMicro
    , dcOnRefusal = \_ _ -> pure ()
    }

jsonApp :: BL.ByteString -> Application
jsonApp body _ respond =
  respond (responseLBS status200 [("content-type", "application/json")] body)

-- | Answer every request with @body@, then run @action@ against a client for it.
withFakeAnswers :: BL.ByteString -> (DecisionClient -> IO a) -> IO a
withFakeAnswers body action =
  testWithApplication (pure (jsonApp body)) $ \port -> clientAt port 2_000_000 >>= action

-- | Run @action@ with @HTTP_PROXY@/@http_proxy@ pointing at a black-hole proxy,
-- restoring the previous environment afterwards.
withBlackHoleProxy :: IO a -> IO a
withBlackHoleProxy action = bracket setup teardown (const action)
  where
    names = ["HTTP_PROXY", "http_proxy"]
    setup = do
      previous <- mapM (\n -> (,) n <$> lookupEnv n) names
      mapM_ (`setEnv` "http://10.9.9.9:3128") names
      pure previous
    teardown = mapM_ (\(n, v) -> maybe (unsetEnv n) (setEnv n) v)

isRight :: Either a b -> Bool
isRight = either (const False) (const True)

isLeft :: Either a b -> Bool
isLeft = either (const True) (const False)

-- ---------------------------------------------------------------------------
-- Spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = describe "Seal.Providers.Decision" $ do
  describe "the key smart constructors" $ do
    it "accept [a-z0-9_-]{1,16} and reject everything else" $ do
      mkQuestionKey "repo" `shouldBe` Right (qk "repo")
      mkOptionKey "r0" `shouldBe` Right (ok "r0")
      mkOptionKey "a-b_c9" `shouldSatisfy` isRight
      mkOptionKey (T.replicate 16 "a") `shouldSatisfy` isRight
      mkOptionKey (T.replicate 17 "a") `shouldSatisfy` isLeft
      mkOptionKey "" `shouldSatisfy` isLeft
      mkOptionKey "acme/widgets" `shouldSatisfy` isLeft
      mkOptionKey "Repo" `shouldSatisfy` isLeft
      mkOptionKey "r 0" `shouldSatisfy` isLeft

  -- 1 -----------------------------------------------------------------------
  describe "1. mkDecisionRequest" $ do
    it "emits {model, state, questions} with the right nesting" $
      mkDecisionRequest "nimble" sampleState [qRepo, qModel]
        `shouldBe` object
          [ "model" .= ("nimble" :: Text)
          , "state" .= sampleState
          , "questions" .= object
              [ "repo" .= object
                  [ "type" .= ("choice" :: Text)
                  , "instructions" .= repoInstructions
                  , "criteria" .= object
                      [ "r0" .= ("acme/widgets" :: Text)
                      , "r1" .= ("acme/gadgets" :: Text)
                      ]
                  ]
              , "model" .= object
                  [ "type" .= ("choice" :: Text)
                  , "instructions" .= modelInstructions
                  , "criteria" .= object
                      [ "m0" .= ("anthropic::claude-sonnet-4" :: Text)
                      , "m1" .= ("ollama::nimble" :: Text)
                      ]
                  ]
              ]
          ]

    it "asks no question when the list is empty" $
      mkDecisionRequest "nimble" sampleState []
        `shouldBe` object
          [ "model" .= ("nimble" :: Text)
          , "state" .= sampleState
          , "questions" .= object []
          ]

  -- 2 -----------------------------------------------------------------------
  describe "2. a key we never offered" $ do
    it "is DecisionUnreadable when it is the choice" $
      withFakeAnswers (answersBody (object
        ["repo" .= choiceAnswer "r9" (object ["r9" .= (0.9 :: Double)]) Nothing])) $ \dc ->
        askDecision dc Nothing sampleState [qRepo]
          `shouldReturn` Left DecisionUnreadable

    it "is DecisionUnreadable when only a probability names it" $
      withFakeAnswers (answersBody (object
        ["repo" .= choiceAnswer "r0"
          (object ["r0" .= (0.9 :: Double), "r7" .= (0.1 :: Double)]) Nothing])) $ \dc ->
        askDecision dc Nothing sampleState [qRepo]
          `shouldReturn` Left DecisionUnreadable

    it "is DecisionUnreadable when it names a question we never asked" $
      withFakeAnswers (answersBody (object
        ["machine" .= choiceAnswer "r0" (object ["r0" .= (0.9 :: Double)]) Nothing])) $ \dc ->
        askDecision dc Nothing sampleState [qRepo]
          `shouldReturn` Left DecisionUnreadable

  -- 3 -----------------------------------------------------------------------
  describe "3. a probability outside [0,1]" $ do
    it "is DecisionUnreadable above 1" $
      withFakeAnswers (answersBody (object
        ["repo" .= choiceAnswer "r0" (object ["r0" .= (1.5 :: Double)]) Nothing])) $ \dc ->
        askDecision dc Nothing sampleState [qRepo]
          `shouldReturn` Left DecisionUnreadable

    it "is DecisionUnreadable below 0" $
      withFakeAnswers (answersBody (object
        ["repo" .= choiceAnswer "r0" (object ["r0" .= (-0.1 :: Double)]) Nothing])) $ \dc ->
        askDecision dc Nothing sampleState [qRepo]
          `shouldReturn` Left DecisionUnreadable

    it "is DecisionUnreadable when a probability is not a number" $
      withFakeAnswers (answersBody (object
        ["repo" .= choiceAnswer "r0" (object ["r0" .= ("0.9" :: Text)]) Nothing])) $ \dc ->
        askDecision dc Nothing sampleState [qRepo]
          `shouldReturn` Left DecisionUnreadable

  -- 4 -----------------------------------------------------------------------
  describe "4. the legal boundaries 0.0 and 1.0" $ do
    it "are accepted" $
      withFakeAnswers (answersBody (object
        ["repo" .= choiceAnswer "r1"
          (object ["r0" .= (0.0 :: Double), "r1" .= (1.0 :: Double)]) Nothing])) $ \dc ->
        askDecision dc Nothing sampleState [qRepo]
          `shouldReturn` Right (Map.fromList
            [ ( qk "repo"
              , ChosenOption (ok "r1")
                  (Map.fromList [(ok "r0", 0.0), (ok "r1", 1.0)]) Nothing )
            ])

  -- 5 -----------------------------------------------------------------------
  describe "5. a missing choice, and an empty answers map" $ do
    it "is DecisionUnreadable when choice is absent" $
      withFakeAnswers (answersBody (object ["repo" .= object
        [ "type" .= ("choice" :: Text)
        , "probabilities" .= object ["r0" .= (0.9 :: Double)]
        ]])) $ \dc ->
        askDecision dc Nothing sampleState [qRepo]
          `shouldReturn` Left DecisionUnreadable

    it "is DecisionUnreadable for an answer type we do not know" $
      withFakeAnswers (answersBody (object ["repo" .= object
        [ "type" .= ("freeform" :: Text)
        , "choice" .= ("r0" :: Text)
        ]])) $ \dc ->
        askDecision dc Nothing sampleState [qRepo]
          `shouldReturn` Left DecisionUnreadable

    it "gives an empty Map — not an error — for an empty answers map" $
      withFakeAnswers (answersBody (object [])) $ \dc ->
        askDecision dc Nothing sampleState [qRepo]
          `shouldReturn` Right Map.empty

    it "gives an empty Map when no question was asked" $
      withFakeAnswers (answersBody (object [])) $ \dc ->
        askDecision dc Nothing sampleState []
          `shouldReturn` Right Map.empty

  -- 6 -----------------------------------------------------------------------
  describe "6. decisionUrlProblem" $ do
    let allows u = decisionUrlProblem u `shouldSatisfy` isRight
        refuses u = decisionUrlProblem u `shouldSatisfy` isLeft

    it "allows https to any host" $ allows "https://x"
    it "allows http to localhost on any port and path" $ allows "http://localhost:11434/v1"
    it "allows http to 127.0.0.1" $ allows "http://127.0.0.1"
    it "allows http to the 127/8 shorthand 127.1" $ allows "http://127.1"
    it "allows http to a bare 127/8 address" $ allows "http://127.0.0.9:8080"
    it "allows http to [::1]" $ allows "http://[::1]"
    it "rejects http to a non-loopback host" $ refuses "http://example.com"
    it "rejects a host that merely looks loopback" $ refuses "http://localhost.evil.com"
    it "rejects the wildcard bind address 0.0.0.0" $ refuses "http://0.0.0.0:11434"
    it "rejects file://" $ refuses "file:///x"
    it "rejects git://" $ refuses "git://x"
    it "rejects ssh://" $ refuses "ssh://host/x"
    it "rejects a URL carrying userinfo" $ refuses "https://user:pw@x"
    it "rejects a URL carrying a bare user" $ refuses "https://user@x"
    it "rejects an empty URL" $ refuses ""
    it "rejects a relative URL" $ refuses "/v1/systemone"
    it "hands back the base without a trailing slash, for a caller to build on" $
      decisionUrlProblem "https://decision.example/v1/"
        `shouldBe` Right "https://decision.example/v1"
    it "builds the /v1/systemone path, with or without an explicit version" $ do
      decisionUrl "http://localhost:11434" `shouldBe` "http://localhost:11434/v1/systemone"
      decisionUrl "http://localhost:11434/" `shouldBe` "http://localhost:11434/v1/systemone"
      decisionUrl "http://localhost:11434/v1" `shouldBe` "http://localhost:11434/v1/systemone"
      decisionUrl "http://localhost:11434/v1/" `shouldBe` "http://localhost:11434/v1/systemone"

  -- 7 -----------------------------------------------------------------------
  describe "7. the manager is proxy-free" $ do
    it "leaves the request unproxied even with HTTP_PROXY set" $ withBlackHoleProxy $ do
      req <- parseRequest "http://127.0.0.1:11434/v1/systemone"
      mine <- proxyFreeManager
      proxy (mSetProxy mine req) `shouldBe` Nothing
      -- The assertion above only means something if this environment really
      -- would otherwise route the request through the proxy.
      inherited <- newManager defaultManagerSettings
      proxy (mSetProxy inherited req) `shouldSatisfy` isJust

    it "reaches a loopback fake through the proxy-free manager" $
      withFakeAnswers (answersBody (object
        ["repo" .= choiceAnswer "r0" (object ["r0" .= (0.9 :: Double)]) Nothing])) $ \dc ->
        askDecision dc Nothing sampleState [qRepo] >>= (`shouldSatisfy` isRight)

  describe "a refused request reports the status and body to the sink, never to the error" $ do
    it "hands the status and body to dcOnRefusal and still answers DecisionRefused" $ do
      seen <- newIORef []
      let refusing _ respond =
            respond (responseLBS status400
                      [("content-type", "application/json")]
                      "{\"error\":\"model 'nope' not found, try pulling it first\"}")
      testWithApplication (pure refusing) $ \port -> do
        dc0 <- clientAt port 2_000_000
        let dc = dc0 { dcOnRefusal = \code body -> modifyIORef' seen (++ [(code, body)]) }
        askDecision dc Nothing sampleState [qRepo] `shouldReturn` Left DecisionRefused
        got <- readIORef seen
        map fst got `shouldBe` [400]
        -- The body reaches the LOG SINK (so an operator can read the real reason),
        -- and is deliberately not part of the error value that reaches the page.
        map (TE.decodeUtf8 . snd) got
          `shouldSatisfy` any (T.isInfixOf "not found")

  describe "a base URL that fails the destination rule" $ do
    it "fails closed as DecisionNotConfigured without dialling out" $ do
      mgr <- proxyFreeManager
      let dc = DecisionClient
            { dcBaseUrl = "http://example.com/v1"
            , dcOnRefusal = \_ _ -> pure ()
            , dcModel = "nimble"
            , dcManager = mgr
            , dcDeadlineMicro = 50_000
            }
      askDecision dc Nothing sampleState [qRepo]
        `shouldReturn` Left DecisionNotConfigured

  -- 8 -----------------------------------------------------------------------
  describe "8. the HTTP round trip" $ do
    it "decodes a well-formed answer" $
      withFakeAnswers (answersBody (object
        ["repo" .= choiceAnswer "r0"
          (object ["r0" .= (0.82 :: Double), "r1" .= (0.11 :: Double)]) (Just 0.71)])) $ \dc ->
        askDecision dc Nothing sampleState [qRepo]
          `shouldReturn` Right (Map.fromList
            [ ( qk "repo"
              , ChosenOption (ok "r0")
                  (Map.fromList [(ok "r0", 0.82), (ok "r1", 0.11)])
                  (Just 0.71) )
            ])

    it "accepts an answer with no probabilities and no confidence" $
      withFakeAnswers (answersBody (object
        ["repo" .= object ["type" .= ("choice" :: Text), "choice" .= ("r1" :: Text)]])) $ \dc ->
        askDecision dc Nothing sampleState [qRepo]
          `shouldReturn` Right (Map.fromList
            [(qk "repo", ChosenOption (ok "r1") Map.empty Nothing)])

    it "POSTs exactly the request mkDecisionRequest builds" $ do
      seen <- newIORef []
      let capturing req respond = do
            body <- Wai.strictRequestBody req
            modifyIORef' seen (<> [(Wai.requestMethod req, body)])
            respond (responseLBS status200 [("content-type", "application/json")] "{\"answers\":{}}")
      testWithApplication (pure capturing) $ \port -> do
        dc <- clientAt port 2_000_000
        _ <- askDecision dc Nothing sampleState [qRepo, qModel]
        got <- readIORef seen
        case got of
          [] -> expectationFailure "the fake received no request"
          _ -> do
            map fst got `shouldBe` ["POST"]
            let bodies = map snd got
            map (\b -> eitherDecode b :: Either String Value) bodies
              `shouldBe` [Right (mkDecisionRequest "nimble" sampleState [qRepo, qModel])]

    it "sends no authorization header without a key" $ do
      seen <- newIORef []
      let capturing req respond = do
            modifyIORef' seen (<> [Wai.requestHeaders req])
            respond (responseLBS status200 [("content-type", "application/json")] "{\"answers\":{}}")
      testWithApplication (pure capturing) $ \port -> do
        dc <- clientAt port 2_000_000
        _ <- askDecision dc Nothing sampleState [qRepo]
        requests <- readIORef seen
        [v | (k, v) <- concat requests, k == "Authorization"] `shouldBe` []

    it "sends the key as a bearer header, and only for that call" $ do
      seen <- newIORef []
      let capturing req respond = do
            modifyIORef' seen (<> [Wai.requestHeaders req])
            respond (responseLBS status200 [("content-type", "application/json")] "{\"answers\":{}}")
      testWithApplication (pure capturing) $ \port -> do
        dc <- clientAt port 2_000_000
        _ <- askDecision dc (Just (mkApiKey "decision-key")) sampleState [qRepo]
        _ <- askDecision dc Nothing sampleState [qRepo]
        requests <- readIORef seen
        [v | (k, v) <- concat requests, k == "Authorization"]
          `shouldBe` ["Bearer decision-key"]

    it "times out as DecisionUnreachable rather than waiting for a slow model" $ do
      let slow _ respond = do
            threadDelay 3_000_000
            respond (responseLBS status200 [("content-type", "application/json")] "{\"answers\":{}}")
      testWithApplication (pure slow) $ \port -> do
        dc <- clientAt port 50_000
        askDecision dc Nothing sampleState [qRepo]
          `shouldReturn` Left DecisionUnreachable

    it "is DecisionRefused when the endpoint answers a server error" $ do
      let refusing _ respond =
            respond (responseLBS status500 [("content-type", "application/json")] "{\"error\":\"no\"}")
      testWithApplication (pure refusing) $ \port -> do
        dc <- clientAt port 2_000_000
        askDecision dc Nothing sampleState [qRepo]
          `shouldReturn` Left DecisionRefused

    it "is DecisionUnreadable when the body is not the JSON we expect" $
      withFakeAnswers "not json at all" $ \dc ->
        askDecision dc Nothing sampleState [qRepo]
          `shouldReturn` Left DecisionUnreadable

    it "is DecisionUnreachable when nothing is listening" $ do
      -- A port that was free a moment ago.
      port <- freePort
      dc <- clientAt port 2_000_000
      askDecision dc Nothing sampleState [qRepo]
        `shouldReturn` Left DecisionUnreachable

  -- 9 -----------------------------------------------------------------------
  describe "9. a live Ollama" $ do
    it "answers a decision question over /v1/systemone" $
      pendingWith
        "needs a local Ollama >= 0.35 with a decision model (nimble/d1/tev1) \
        \installed: not part of the automatic suite"

  -- 9a ----------------------------------------------------------------------
  describe "9a. redirectCount = 0" $ do
    it "does not follow a 302 and reports DecisionUnreachable" $ do
      -- The redirect target is a local recorder: a followed redirect would
      -- land on it and be counted, so an unfollowed one leaves the count at 0.
      followed <- newIORef (0 :: Int)
      let target _ respond = do
            modifyIORef' followed (+ 1)
            respond (responseLBS status200 [("content-type", "application/json")] "{\"answers\":{}}")
      testWithApplication (pure target) $ \evilPort -> do
        let redirecting _ respond =
              respond (responseLBS status302
                [("Location", "http://127.0.0.1:" <> TE.encodeUtf8 (T.pack (show evilPort)) <> "/v1/systemone")]
                "")
        testWithApplication (pure redirecting) $ \port -> do
          dc <- clientAt port 2_000_000
          askDecision dc Nothing sampleState [qRepo]
            `shouldReturn` Left DecisionUnreachable
          readIORef followed `shouldReturn` 0

