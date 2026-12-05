-- | The suggest route's contract: what it answers, what it never answers, and in
-- particular how many decision-model calls it makes. Most assertions here are
-- zero-call assertions, because the frozen requirements say the message leaves
-- the process only while the feature is on, and only for a message worth asking
-- about (constraint 6).
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE LambdaCase #-}
module Seal.Gateway.SuggestApiSpec (spec) where

import Data.Aeson (Value (..), encode, object, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Lazy.Char8 qualified as BL8
import Data.Either (fromRight)
import Data.IORef
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error qualified as TEE
import Data.Time (UTCTime (..), fromGregorian, secondsToDiffTime)
import Test.Hspec

import Seal.Agent.Def.Types (AgentDef (..), AgentDefId (..), mkAgentDefId)
import Seal.Config.Machines
  ( MachineRegistry (..), MachineTarget (..), emptyRegistry, localMachineName
  , mkMachineName )
import Seal.Core.Types (ModelId (..), mkSystemSessionId)
import Seal.Providers.Decision
  ( Answer (..), DecisionError (..), Question (..), mkOptionKey, optionKeyText
  , questionKeyText )
import Seal.Security.Policy (AllowList (..))
import Seal.Gateway.Stream (gatewayFeatures)
import Seal.Gateway.Suggest
  ( DecisionSetup (..), SkipReason (..), SuggestInputs (..), Why (..)
  , defaultSuggestInputs, handleSuggest, maxMessageChars )
import Seal.Session.Meta (SessionMeta (..))
import Seal.Web.UiState (UiState (..))

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------

sampleTime :: UTCTime
sampleTime = UTCTime (fromGregorian 2026 12 4) (secondsToDiffTime 0)

-- | One recorded ask: the state that would leave the process, and the questions.
-- Counting these is how the zero-call assertions are made.
data Ask = Ask
  { aState     :: !Value
  , aQuestions :: ![Question]
  }

newtype Fake = Fake { fAsks :: IORef [Ask] }

emptyFake :: IO Fake
emptyFake = Fake <$> newIORef []

defId :: Text -> AgentDefId
defId t = case mkAgentDefId t of
  Right aid -> aid
  Left _    -> AgentDefId "fallback"

mkDef :: Text -> AgentDef
mkDef aid = AgentDef
  { adId = defId aid
  , adName = aid
  , adProvider = "anthropic"
  , adModel = ModelId "claude-sonnet-4"
  , adSystem = Just "be polite"
  , adTools = AllowAll
  , adGroup = Nothing
  , adRole = Nothing
  , adDescription = Nothing
  , adAllowSpawn = Nothing
  , adCreatedAt = sampleTime
  , adUpdatedAt = sampleTime
  , adSession = mkSystemSessionId "s-1"
  }

baseSession :: SessionMeta
baseSession = SessionMeta
  { smId = mkSystemSessionId "s-1"
  , smProvider = "anthropic"
  , smModel = "claude-sonnet-4"
  , smChannel = "web"
  , smParent = Nothing
  , smAgent = Nothing
  , smSystemOverride = Nothing
  , smAgentName = Nothing
  , smDescription = Nothing
  , smSealFrontMatter = False
  , smRepoUrl = Nothing
  , smMachine = Nothing
  , smRepoBranch = Nothing
  , smBranchedFrom = Nothing
  , smCreatedAt = sampleTime
  , smLastActive = sampleTime
  , smAgentChosen = False
  , smModelChosen = False
  }

-- | Two selectable machines, so the machine field is a real question. 'local' is
-- always selectable; a second one is added by name. 'SshConfig' needs a pinned
-- known-hosts path and a validated remote workspace, none of which this spec is
-- about, so the second machine is built through the same smart constructors the
-- loader uses and its target details are left to 'Config.MachinesSpec'.
twoMachines :: MachineRegistry
twoMachines = MachineRegistry
  { regMachines = Map.fromList
      [ (localMachineName, MtLocal)
      , (buildBox, MtLocal)
      ]
  , regRejected = Map.empty
  , regDefault = Nothing
  , regWarnings = []
  }
  where
    buildBox = fromRight localMachineName (mkMachineName "build-box")

baseUiState :: UiState
baseUiState = UiState
  { usLastOptions = Nothing
  , usCustomModels = ["my-model"]
  , usRepoHistory = ["https://github.com/acme/other"]
  }

-- | Inputs wired to a fake asker. @answer@ maps a question to a chosen option
-- key and probability; the asker records the state and questions it was given.
mkInputs :: Fake -> (Question -> Maybe (Text, Double)) -> SuggestInputs
mkInputs f answer = defaultSuggestInputs
  { siRegisteredRepos = ["https://github.com/acme/widgets"]
  , siSessions = [baseSession { smRepoUrl = Just "https://github.com/acme/widgets"
                              , smAgent = Just (defId "coder")
                              , smProvider = "anthropic"
                              , smModel = "claude-sonnet-4"
                              , smMachine = Just localMachineName
                              }]
  , siUiState = baseUiState
  , siAgentDefs = [mkDef "coder"]
  , siMachines = twoMachines
  , siProviders = [("anthropic", ["claude-sonnet-4"])]
  , siDecision = Just (DecisionSetup 0.6 Nothing)
  , siAskDecision = \_mKey state questions -> do
      modifyIORef' (fAsks f) (++ [Ask state questions])
      let pick q@(ChoiceQ key _ opts) = case answer q of
            Nothing -> []
            Just (chosen, p) ->
              [ (key, ChosenOption opt (Map.singleton opt p) Nothing)
              | Right opt <- [mkOptionKey chosen]
              , optionKeyText opt `elem` map (optionKeyText . fst) opts
              ]
      pure (Right (Map.fromList (concatMap pick questions)))
  }

-- | Whether a suggestion object's @"value"@ is the expected text.
isJustValue :: Text -> Maybe Value -> Bool
isJustValue want (Just (Object o)) =
  case KeyMap.lookup "value" o of
    Just (String got) -> got == want
    _                 -> False
isJustValue _ _ = False

questionName :: Question -> Text
questionName (ChoiceQ k _ _) = questionKeyText k

questionOptions :: Question -> Int
questionOptions (ChoiceQ _ _ opts) = length opts

firstOption :: Question -> Text
firstOption (ChoiceQ _ _ opts) = case opts of
  ((k, _) : _) -> optionKeyText k
  []           -> ""

-- ---------------------------------------------------------------------------
-- Reading the answer
-- ---------------------------------------------------------------------------

reqBody :: Text -> Value
reqBody msg = object
  [ "message" .= msg
  , "open"    .= (["repo", "agent", "model", "machine"] :: [Text])
  , "known"   .= object []
  ]

lookupField :: Text -> Value -> Maybe Value
lookupField k (Object o) = KeyMap.lookup (Key.fromText k) o
lookupField _ _ = Nothing

bodyWhy :: Value -> Maybe Why
bodyWhy v = case lookupField "why" v of
  Just (String s) -> parseWhy s
  _               -> Nothing

parseWhy :: Text -> Maybe Why
parseWhy = \case
  "not-configured"     -> Just NotConfigured
  "message-too-long"   -> Just MessageTooLong
  "no-open-fields"     -> Just NoOpenFields
  "unreadable"         -> Just Unreadable
  "no-usable-provider" -> Just NoUsableProvider
  "bad-open"           -> Just BadOpen
  "model-unreachable"  -> Just ModelUnreachable
  "model-refused"      -> Just ModelRefused
  _                    -> Nothing

bodySuggestions :: Value -> [(Text, Value)]
bodySuggestions v = case lookupField "suggestions" v of
  Just (Object o) -> [ (Key.toText k, x) | (k, x) <- KeyMap.toList o ]
  _               -> []

bodySkipped :: Value -> [(Text, Maybe SkipReason)]
bodySkipped v = case lookupField "skipped" v of
  Just (Object o) -> [ (Key.toText k, parseSkip x) | (k, x) <- KeyMap.toList o ]
  _               -> []

parseSkip :: Value -> Maybe SkipReason
parseSkip (String s) = case s of
  "below-threshold"   -> Just BelowThreshold
  "only-one-machine"  -> Just OnlyOneMachine
  "no-control"        -> Just NoControl
  "invalid-candidate" -> Just InvalidCandidate
  _                   -> Nothing
parseSkip _ = Nothing

-- | Constraint 6's assertion: no message-bearing request left the process.
assertNoCalls :: Fake -> Expectation
assertNoCalls f = do
  asks <- readIORef (fAsks f)
  length asks `shouldBe` 0

-- | The JSON text of a 'Value', for "this string appears nowhere" assertions.
valueText :: Value -> Text
valueText = TE.decodeUtf8With TEE.lenientDecode . BL.toStrict . encode

-- ---------------------------------------------------------------------------
-- The spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = describe "Seal.Gateway.Suggest.handleSuggest" $ do

  -- Constraint 6, the off cases. Each is a zero-call assertion: with no
  -- decision model nothing is asked, so no message-bearing request leaves.
  it "answers not-configured with an empty body and zero calls when no [decision] table exists" $ do
    f <- emptyFake
    let inputs = (mkInputs f (const Nothing)) { siDecision = Nothing }
    out <- handleSuggest inputs (reqBody "add a retry to the cron parser")
    bodyWhy out `shouldBe` Just NotConfigured
    bodySuggestions out `shouldBe` []
    assertNoCalls f

  it "answers message-too-long and makes zero calls for an over-cap message" $ do
    f <- emptyFake
    let long = T.replicate (maxMessageChars + 1) "a"
    out <- handleSuggest (mkInputs f (const Nothing)) (reqBody long)
    bodyWhy out `shouldBe` Just MessageTooLong
    assertNoCalls f

  it "accepts a message of exactly the cap, asking once" $ do
    f <- emptyFake
    let exact = T.replicate maxMessageChars "a"
    out <- handleSuggest (mkInputs f (\q -> Just (firstOption q, 0.9))) (reqBody exact)
    bodyWhy out `shouldBe` Nothing
    length <$> readIORef (fAsks f) `shouldReturn` 1

  it "answers no-open-fields and makes zero calls when open is empty" $ do
    f <- emptyFake
    out <- handleSuggest (mkInputs f (const Nothing))
      (object [ "message" .= ("add a retry to the cron parser" :: Text)
              , "open" .= ([] :: [Text]) ])
    bodyWhy out `shouldBe` Just NoOpenFields
    assertNoCalls f

  it "answers bad-open and makes zero calls for a field name it does not know" $ do
    f <- emptyFake
    out <- handleSuggest (mkInputs f (const Nothing))
      (object [ "message" .= ("add a retry to the cron parser" :: Text)
              , "open" .= (["nonsense"] :: [Text]) ])
    bodyWhy out `shouldBe` Just BadOpen
    assertNoCalls f

  it "answers no-usable-provider and makes zero calls when no provider could answer" $ do
    f <- emptyFake
    let inputs = (mkInputs f (const Nothing)) { siProviders = [] }
    out <- handleSuggest inputs (reqBody "add a retry to the cron parser")
    bodyWhy out `shouldBe` Just NoUsableProvider
    assertNoCalls f

  -- The threshold, both sides (Done-when 2).
  it "drops a field whose probability is below the threshold" $ do
    f <- emptyFake
    out <- handleSuggest (mkInputs f (\q -> Just (firstOption q, 0.59)))
      (reqBody "add a retry to the cron parser")
    bodySuggestions out `shouldBe` []

  it "keeps a field whose probability exactly equals the threshold" $ do
    f <- emptyFake
    out <- handleSuggest (mkInputs f (\q -> Just (firstOption q, 0.6)))
      (reqBody "add a retry to the cron parser")
    map fst (bodySuggestions out) `shouldContain` ["repo"]

  -- The error arms the round-4 review found had no destination. Both answer
  -- 200 with the fields untouched -- a failure is never an error status.
  it "maps a failing model call to model-unreachable with the fields untouched" $ do
    f <- emptyFake
    let inputs = (mkInputs f (const Nothing))
          { siAskDecision = \_ _ _ -> pure (Left DecisionUnreachable) }
    out <- handleSuggest inputs (reqBody "add a retry to the cron parser")
    bodyWhy out `shouldBe` Just ModelUnreachable
    bodySuggestions out `shouldBe` []

  it "maps a refused model call to model-refused" $ do
    f <- emptyFake
    let inputs = (mkInputs f (const Nothing))
          { siAskDecision = \_ _ _ -> pure (Left DecisionRefused) }
    out <- handleSuggest inputs (reqBody "add a retry to the cron parser")
    bodyWhy out `shouldBe` Just ModelRefused
    bodySuggestions out `shouldBe` []

  it "maps an unreadable answer to unreadable, echoing no part of it" $ do
    f <- emptyFake
    let inputs = (mkInputs f (const Nothing))
          { siAskDecision = \_ _ _ -> pure (Left DecisionUnreadable) }
    out <- handleSuggest inputs (reqBody "add a retry to the cron parser")
    bodyWhy out `shouldBe` Just Unreadable
    valueText out `shouldNotSatisfy` T.isInfixOf "SECRET"

  -- Constraint 5, end to end: the body that would actually leave the process
  -- carries the five allowed SessionMeta fields and nothing else.
  it "sends recentPayload, so a system override and a description never leave" $ do
    f <- emptyFake
    let marker = "SYSTEM-OVERRIDE-MARKER-9f2c"
        descr = "DESCRIPTION-MARKER-7b3e"
        secretSession = baseSession
          { smRepoUrl = Just "https://github.com/acme/widgets"
          , smSystemOverride = Just marker
          , smDescription = Just descr
          , smAgent = Just (defId "coder")
          , smMachine = Just localMachineName
          }
        inputs = (mkInputs f (const Nothing)) { siSessions = [secretSession] }
    _ <- handleSuggest inputs (reqBody "add a retry to the cron parser")
    asks <- readIORef (fAsks f)
    case asks of
      [] -> expectationFailure "no ask was recorded"
      (a : _) -> do
        let wire = valueText (aState a)
        wire `shouldNotSatisfy` T.isInfixOf marker
        wire `shouldNotSatisfy` T.isInfixOf descr

  -- Constraint 5: a token pasted into repo history must not become an option
  -- label, which would send it to a hosted endpoint.
  it "strips userinfo from a repo taken out of history, so the token never leaves" $ do
    f <- emptyFake
    let tok = "ghp_SECRETTOKEN"
        inputs = (mkInputs f (const Nothing))
          { siUiState = baseUiState
              { usRepoHistory = ["https://user:" <> tok <> "@github.com/acme/widgets"] } }
    _ <- handleSuggest inputs (reqBody "add a retry to the cron parser")
    asks <- readIORef (fAsks f)
    case asks of
      [] -> pure ()
      (a : _) -> do
        let wire = valueText (aState a)
            qs = T.pack (show (aQuestions a))
        (wire <> qs) `shouldNotSatisfy` T.isInfixOf tok

  -- A choice question needs 2 to 26 options (the endpoint's own limit). Asking a
  -- 1-option question makes the WHOLE request invalid, so every field would lose
  -- its guess -- and one registered repo, or one provider with one model, is
  -- ordinary. This was the bug that made a real local-Ollama install answer
  -- "model-refused": Ollama 400s on a 1-option choice.
  it "never proposes an agent when it is proposing a repository: the repository owns its agent" $ do
    -- "The repository's, else none" is the page's default state, so the correct
    -- action is to leave the agent ALONE. Asking the model puts a different -- and
    -- wrong -- agent beside a correct repository, which is what the operator saw.
    f <- emptyFake
    let inputs = mkInputs f (\q -> Just (firstOption q, 0.9))
    _ <- handleSuggest inputs (reqBody "add a retry to the cron parser")
    asks <- readIORef (fAsks f)
    case asks of
      [] -> expectationFailure "no ask was recorded"
      (a : _) -> do
        -- A repository is on offer in this request...
        map questionName (aQuestions a) `shouldContain` ["repo"]
        -- ...so no agent question may be asked at all.
        map questionName (aQuestions a) `shouldNotContain` ["agent"]

  it "still proposes an agent when no repository is on offer, since nothing else decides it" $ do
    f <- emptyFake
    let inputs = (mkInputs f (\q -> Just (firstOption q, 0.9)))
          { siRegisteredRepos = []            -- no repository candidates at all
          , siSessions = []
          , siUiState = baseUiState { usRepoHistory = [] }
          }
    _ <- handleSuggest inputs (reqBody "add a retry to the cron parser")
    asks <- readIORef (fAsks f)
    case asks of
      [] -> expectationFailure "no ask was recorded"
      (a : _) -> do
        map questionName (aQuestions a) `shouldNotContain` ["repo"]
        map questionName (aQuestions a) `shouldContain` ["agent"]

  it "FILLS a field with exactly one candidate, because there is nothing to choose" $ do
    -- One registered repository and no history: the repo answer is not a guess,
    -- it is forced. The earlier revision asked nothing and filled nothing, which
    -- is why a single-repository install never got a repo suggestion at all.
    f <- emptyFake
    let inputs = (mkInputs f (const Nothing))
          { siRegisteredRepos = ["https://github.com/acme/only"]
          , siSessions = []
          , siUiState = baseUiState { usRepoHistory = [] }
          , siAgentDefs = [mkDef "coder"]
          , siProviders = [("anthropic", ["claude-sonnet-4"])]
          , siMachines = emptyRegistry
          -- No model configured at all: a forced field must not need one.
          , siDecision = Nothing
          }
    out <- handleSuggest inputs (reqBody "add a retry to the cron parser")
    lookup "repo" (bodySuggestions out) `shouldSatisfy` isJustValue "https://github.com/acme/only"

  it "fills a forced field even when the decision model fails" $ do
    -- The forced answer needed no model, so a model outage must not discard it.
    f <- emptyFake
    let inputs = (mkInputs f (const Nothing))
          { siRegisteredRepos = ["https://github.com/acme/only"]
          , siSessions = []
          , siUiState = baseUiState { usRepoHistory = [], usCustomModels = [] }
          , siAskDecision = \_ _ _ -> pure (Left DecisionUnreachable)
          }
    out <- handleSuggest inputs (reqBody "add a retry to the cron parser")
    lookup "repo" (bodySuggestions out) `shouldSatisfy` isJustValue "https://github.com/acme/only"

  it "asks no question for a field with a single candidate, so the request stays valid" $ do
    f <- emptyFake
    let inputs = (mkInputs f (\q -> Just (firstOption q, 0.9)))
          { siRegisteredRepos = ["https://github.com/acme/only"]  -- one repo
          , siSessions = []                                       -- no session repos
          , siUiState = baseUiState { usRepoHistory = [] }        -- no history
          , siAgentDefs = [mkDef "coder"]
          , siProviders = [("anthropic", ["claude-sonnet-4"])]
          , siMachines = emptyRegistry                            -- one machine
          }
    _ <- handleSuggest inputs (reqBody "add a retry to the cron parser")
    asks <- readIORef (fAsks f)
    case asks of
      [] -> expectationFailure "no ask was recorded"
      (a : _) -> do
        -- Every question sent must carry at least two options, or the endpoint
        -- rejects the request outright.
        map questionOptions (aQuestions a) `shouldSatisfy` all (>= 2)
        -- And the single-candidate repo is not sent at all.
        map questionName (aQuestions a) `shouldNotContain` ["repo"]

  -- The two per-field skips whose producers the plan review demanded.
  it "reports only-one-machine when fewer than two machines are selectable" $ do
    f <- emptyFake
    let inputs = (mkInputs f (\q -> Just (firstOption q, 0.9))) { siMachines = emptyRegistry }
    out <- handleSuggest inputs (reqBody "add a retry to the cron parser")
    lookup "machine" (bodySkipped out) `shouldBe` Just (Just OnlyOneMachine)

  it "reports no-control for the agent field when the page names an agent file" $ do
    f <- emptyFake
    let out = object [ "message" .= ("add a retry to the cron parser" :: Text)
                     , "open"    .= (["agent"] :: [Text])
                     , "known"   .= object [ "agent" .= ("agents.md" :: Text) ] ]
    answer <- handleSuggest (mkInputs f (const Nothing)) out
    lookup "agent" (bodySkipped answer) `shouldBe` Just (Just NoControl)

  -- The assertion that stops the feature shipping dead.
  it "advertises suggest in gatewayFeatures, so the page can turn it on" $ do
    gatewayFeatures `shouldContain` ["suggest"]

  it "never answers anything but an empty suggestions object when nothing can be asked" $ do
    f <- emptyFake
    let inputs = (mkInputs f (const Nothing)) { siDecision = Nothing }
    out <- handleSuggest inputs (reqBody "hi")
    bodySuggestions out `shouldBe` []
    bodyWhy out `shouldNotBe` Nothing

-- Keep the BL8 import honest: it is the helper the "appears nowhere" assertions
-- share with the candidate spec.
_unusedBl8 :: BL8.ByteString -> Text
_unusedBl8 = T.pack . BL8.unpack
