{-# LANGUAGE OverloadedStrings #-}
-- | WU3 — the pure candidate assembly / ranking / trimming half of the
-- new-session field suggestions (design §5–§7). No IO, no network, no
-- 'ApiDeps': every input is a literal or a generated value.
module Seal.Gateway.SuggestCandidatesSpec (spec) where

import Data.Aeson (Value (..), encode)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy.Char8 qualified as BL8
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime (..), fromGregorian, secondsToDiffTime)
import Data.Vector qualified as V
import Test.Hspec
import Test.QuickCheck

import Seal.Agent.Def.Types
  ( AgentDef (..)
  , AgentDefId (..)
  , mkAgentDefId
  )
import Seal.Config.Machines
  ( MachineRegistry (..)
  , MachineTarget (..)
  , RejectReason (..)
  , Selectable (..)
  , emptyRegistry
  , localMachineName
  , machineNameText
  , mkMachineName
  , selectables
  )
import Seal.Core.Types (ModelId (..), mkSystemSessionId)
import Seal.Gateway.Suggest
import Seal.Security.Policy (AllowList (..))
import Seal.Session.Meta (SessionMeta (..))
import Seal.TestHelpers.Arbitrary ()

spec :: Spec
spec = describe "Seal.Gateway.Suggest" $ do
  trimSpec
  rankSpec
  stripSpec
  repoSpec
  agentSpec
  modelSpec
  machineSpec
  questionSpec
  recentSpec

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------

sampleTime :: UTCTime
sampleTime = UTCTime (fromGregorian 2026 12 4) (secondsToDiffTime 0)

-- | A candidate whose value doubles as its label. The key is irrelevant to
-- the ranking/trimming properties, which look only at values.
cand :: Text -> Candidate
cand v = Candidate "k" v v

-- | Total construction of an agent-def id (the fallback branch is unreachable
-- for the ids used below, but keeps the fixture free of a partial).
defId :: Text -> AgentDefId
defId t = case mkAgentDefId t of
  Right aid -> aid
  Left _    -> AgentDefId "fallback"

mkDef :: Text -> Text -> AgentDef
mkDef aid name = AgentDef
  { adId = defId aid
  , adName = name
  , adProvider = "ollama"
  , adModel = ModelId "llama3"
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

-- | A registry built from selectable and rejected names, in the given order.
-- @local@ is not constructible via 'mkMachineName' (it is reserved), so it is
-- mapped to the real value.
mkReg :: [Text] -> [Text] -> MachineRegistry
mkReg selectableNames rejectedNames =
  MachineRegistry
    { regMachines =
        Map.fromList [(n, MtLocal) | Just n <- map nameOf selectableNames]
    , regRejected =
        Map.fromList
          [ (n, RrInvalidName (machineNameText n)) | Just n <- map nameOf rejectedNames ]
    , regDefault = Nothing
    , regWarnings = []
    }
  where
    nameOf t
      | t == machineNameText localMachineName = Just localMachineName
      | otherwise = either (const Nothing) Just (mkMachineName t)

baseSession :: SessionMeta
baseSession = SessionMeta
  { smId = mkSystemSessionId "s-1"
  , smProvider = "anthropic"
  , smModel = "claude-opus-4-8"
  , smChannel = "cli"
  , smParent = Nothing
  , smAgent = Nothing
  , smSystemOverride = Nothing
  , smAgentName = Nothing
  , smDescription = Nothing
  , smSealFrontMatter = True
  , smRepoUrl = Nothing
  , smMachine = Nothing
  , smRepoBranch = Nothing
  , smBranchedFrom = Nothing
  , smCreatedAt = sampleTime
  , smLastActive = sampleTime
  , smAgentChosen = False
  , smModelChosen = False
  }

-- | The JSON text of a 'Value', for "this string appears nowhere" assertions.
valueText :: Value -> Text
valueText = T.pack . BL8.unpack . encode

-- | The keys of an object value (sorted), or a marker that makes a failed
-- assertion readable when the value is not an object.
objectKeys :: Value -> [Text]
objectKeys (Object o) = sort (map Key.toText (KeyMap.keys o))
objectKeys _ = ["<not-an-object>"]

-- | The elements of an array value, or the value itself (never reached by the
-- assertions below, which would then fail loudly).
arrayItems :: Value -> [Value]
arrayItems (Array v) = V.toList v
arrayItems other = [other]

-- ---------------------------------------------------------------------------
-- 1 & 2 — trimming
-- ---------------------------------------------------------------------------

trimSpec :: Spec
trimSpec = describe "trimTo" $ do
  it "caps the list at n, keeping a subsequence of the input" $
    property $ \(NonNegative rawN) (xs :: [Text]) ->
      let n = rawN `mod` 8
          out = trimTo n (map cand xs)
      in counterexample (show out) $
           length out <= n
             .&&. values out `isSubsequenceOf` xs

  it "is idempotent" $
    property $ \(rawN :: Int) (xs :: [Text]) ->
      let n = abs rawN `mod` 8
          trimmed = trimTo n (map cand xs)
      in trimTo n trimmed === trimmed

  it "treats a negative cap as zero rather than panicking" $
    trimTo (-3) (map cand ["a", "b"]) `shouldBe` []

  it "is a no-op when the list already fits" $
    values (trimTo 5 (map cand ["a", "b"])) `shouldBe` ["a", "b"]

  it "keeps the leading items (ranked order is preserved)" $
    values (trimTo 2 (map cand ["a", "b", "c"])) `shouldBe` ["a", "b"]

values :: [Candidate] -> [Text]
values = map cValue

isSubsequenceOf :: Eq a => [a] -> [a] -> Bool
isSubsequenceOf [] _ = True
isSubsequenceOf _ [] = False
isSubsequenceOf (x:xs) (y:ys)
  | x == y = isSubsequenceOf xs ys
  | otherwise = isSubsequenceOf (x:xs) ys

-- ---------------------------------------------------------------------------
-- 3 — ranking
-- ---------------------------------------------------------------------------

rankSpec :: Spec
rankSpec = describe "rankCandidates" $ do
  it "is stable — candidates that score equally keep their source order" $ do
    -- Not @f x == f x@, which any pure function satisfies vacuously. A real tie
    -- has to be constructed: with n = 2 the recency term is 3.0 for index 0 and
    -- 0.0 for index 1, so index 1 needs exactly 3.0 of its own to draw level --
    -- a full token-overlap match (2.0) plus the registration bonus (1.0).
    let first  = "https://github.com/o/zzz"
        second = "https://github.com/o/acme"
        input  = map cand [first, second]
        tied   = rankCandidates [second] "acme" input
    -- 3.0 for the first, 0.0 + 2.0 + 1.0 = 3.0 for the second: an exact tie, so
    -- source order must survive. An unstable sort on the decorated key would flip
    -- these two.
    values tied `shouldBe` [first, second]

  it "still ranks by recency when nothing overlaps and nothing is registered" $
    property $ \(tags :: [Text]) ->
      let input = map (\t -> cand ("https://github.com/o/" <> t)) tags
      in values (rankCandidates [] "" input) === values input

  it "only reorders — it never adds or drops a candidate" $
    property $ \(msg :: String) (xs :: [Text]) ->
      let input = map cand xs
      in sort (values (rankCandidates [] (T.pack msg) input))
           === sort (values input)

  it "lets token overlap overtake a more recent non-matching candidate" $ do
    let vRecent = "https://github.com/zzz/zzz"
        vMatch  = "https://github.com/acme/one"
        vOther  = "https://github.com/acme/two"
        out = rankCandidates [] "acme/one" (map cand [vRecent, vMatch, vOther])
    values out `shouldBe` [vMatch, vRecent, vOther]

  it "keeps source order when every score is equal" $
    values (rankCandidates [] "" (map cand ["a", "b", "c"])) `shouldBe` ["a", "b", "c"]

  it "lets the registration term decide a near-tie" $ do
    -- Five candidates with no token overlap, so recency and registration are the
    -- only terms. recencyRank(5,i) = (4-i)/4, i.e. 1.0, 0.75, 0.5, 0.25, 0.0, so
    -- the scores are 3.0, 2.25, 1.5, 0.75, 0.0 and the plain order is source order.
    --
    -- Registering the LAST candidate adds exactly 1.0, lifting it from 0.0 to 1.0:
    -- above the 0.75 of the fourth and below the 1.5 of the third. Registration is
    -- therefore decisive here, which is what the 1.0 weight is for. (It cannot
    -- overturn a full 3.0 recency step -- by construction, per design §6.)
    let vs   = ["https://github.com/o/a", "https://github.com/o/b", "https://github.com/o/c",
                "https://github.com/o/d", "https://github.com/o/e"]
        lastV = case reverse vs of
                  (v : _) -> v
                  []      -> ""
    values (rankCandidates [] "" (map cand vs)) `shouldBe` vs
    values (rankCandidates [lastV] "" (map cand vs))
      `shouldBe` ["https://github.com/o/a", "https://github.com/o/b",
                  "https://github.com/o/c", "https://github.com/o/e",
                  "https://github.com/o/d"]

-- ---------------------------------------------------------------------------
-- 5 — userinfo scrubbing
-- ---------------------------------------------------------------------------

stripSpec :: Spec
stripSpec = describe "stripUserinfo" $ do
  it "removes a user:pass@ prefix and keeps the scheme" $
    stripUserinfo "https://user:pw@github.com/acme/repo"
      `shouldBe` "https://github.com/acme/repo"

  it "removes a bare user@ prefix" $
    stripUserinfo "ssh://git@github.com/acme/repo.git"
      `shouldBe` "ssh://github.com/acme/repo.git"

  it "leaves a URL with no userinfo untouched" $
    stripUserinfo "https://github.com/acme/repo"
      `shouldBe` "https://github.com/acme/repo"

  it "leaves SCP-style git@host:path alone — that @ is the transport user, not a secret" $ do
    -- Stripping it would leave host:path, which validateRepoUrl rejects for having
    -- no scheme, i.e. a candidate that is emitted but unusable.
    stripUserinfo "git@github.com:acme/widgets.git"
      `shouldBe` "git@github.com:acme/widgets.git"

  it "strips a real credential from an SCP-style address and leaves it for the validator to drop" $ do
    stripUserinfo "user:tok@github.com:acme/widgets.git"
      `shouldBe` "github.com:acme/widgets.git"

  it "leaves an @ in the path alone (it is not authority userinfo)" $
    stripUserinfo "https://github.com/acme/re@po"
      `shouldBe` "https://github.com/acme/re@po"

  it "is idempotent for a single userinfo segment (property)" $
    forAll genUrlWithUserinfo $ \u ->
      stripUserinfo (stripUserinfo u) === stripUserinfo u

-- | A well-formed URL carrying at most one @user[:pw]@ segment.
genUrlWithUserinfo :: Gen Text
genUrlWithUserinfo = do
  scheme <- elements ["https://", "ssh://", "git://", ""]
  user <- listOf (elements "abcxyz")
  pw <- listOf (elements "0123456789")
  host <- listOf1 (elements "abcxyz.")
  path <- listOf (elements "abc/")
  let creds
        | null user = ""
        | null pw = T.pack user <> "@"
        | otherwise = T.pack user <> ":" <> T.pack pw <> "@"
  pure (T.pack scheme <> creds <> T.pack host <> T.pack path)

-- ---------------------------------------------------------------------------
-- 5 — repository candidates
-- ---------------------------------------------------------------------------

repoSpec :: Spec
repoSpec = describe "repoCandidates" $ do
  it "offers registered URLs, then history, then session repos, deduped" $
    values (repoCandidates
              ["https://github.com/acme/one"]
              ["https://github.com/acme/one", "https://github.com/acme/two"]
              [ baseSession { smRepoUrl = Just "https://github.com/acme/three" }
              , baseSession { smRepoUrl = Just "https://github.com/acme/two" }
              ])
      `shouldBe` [ "https://github.com/acme/one"
                 , "https://github.com/acme/two"
                 , "https://github.com/acme/three"
                 ]

  it "strips userinfo before a URL is offered, so the token appears nowhere" $ do
    let secret = "ghp_THETOKEN1"
        raw = "https://user:" <> secret <> "@github.com/acme/repo"
        out = repoCandidates [] [raw] []
    values out `shouldBe` ["https://github.com/acme/repo"]
    valueText (toValue out) `shouldSatisfy` (not . T.isInfixOf secret)

  it "drops a URL whose authority still carries userinfo" $
    values (repoCandidates [] ["https://a@b@evil.example/x"] []) `shouldBe` []

  it "skips an empty or blank entry rather than emitting one" $
    values (repoCandidates [] ["", "   ", "https://github.com/acme/one"] [])
      `shouldBe` ["https://github.com/acme/one"]

  it "caps the list at repoCap" $ do
    let urls = [ "https://github.com/acme/r" <> T.pack (show (i :: Int)) | i <- [1 .. 40] ]
    length (repoCandidates urls [] []) `shouldBe` repoCap

  it "assigns contiguous option keys in source order" $
    map cKey (repoCandidates ["https://github.com/acme/a", "https://github.com/acme/b"] [] [])
      `shouldBe` ["r0", "r1"]

-- | A "no credential anywhere in the encoded form" check: the candidates are
-- rendered through the same label machinery the decision request uses, so
-- encoding the record is the honest way to assert absence.
toValue :: [Candidate] -> Value
toValue =
  String . T.intercalate "\n" . concatMap (\c -> [cKey c, cValue c, cLabel c])

-- ---------------------------------------------------------------------------
-- 4a — agent candidates never carry adSystem
-- ---------------------------------------------------------------------------

agentSpec :: Spec
agentSpec = describe "agentCandidates" $ do
  it "offers one candidate per def, labelled by its name" $
    values (agentCandidates [mkDef "a1" "greeter", mkDef "a2" "reviewer"])
      `shouldBe` ["a1", "a2", "none"]

  it "falls back to the id when the name is blank" $
    map cLabel (agentCandidates [mkDef "a1" " "]) `shouldBe` ["a1", "None"]

  it "always offers the synthetic none candidate, last" $ do
    let out = agentCandidates [mkDef "a1" "greeter"]
    values out `shouldBe` ["a1", "none"]
    map cLabel out `shouldBe` ["greeter", "None"]

  it "never emits adSystem, even when it holds a distinctive marker" $ do
    let marker = "SYSTEM-PROMPT-MARKER-9f2c"
        defs = [ (mkDef "a1" "greeter") { adSystem = Just marker }
               , (mkDef "a2" "reviewer") { adSystem = Just ("preamble " <> marker) }
               ]
    valueText (toValue (agentCandidates defs)) `shouldSatisfy` (not . T.isInfixOf marker)

  it "caps the defs so that the total is agentCap and none survives" $ do
    let defs = [ mkDef ("a" <> T.pack (show (i :: Int))) "n" | i <- [1 .. 40] ]
        out = agentCandidates defs
    length out `shouldBe` agentCap
    values out `shouldSatisfy` elem "none"

-- ---------------------------------------------------------------------------
-- 4 & 8 — model candidates
-- ---------------------------------------------------------------------------

modelSpec :: Spec
modelSpec = describe "modelCandidates" $ do
  it "emits flat provider::model values in provider order" $
    values (modelCandidates [("ollama", ["llama3", "qwen2"]), ("anthropic", ["claude-opus-4-8"])] [])
      `shouldBe` [ "ollama::llama3"
                 , "ollama::qwen2"
                 , "anthropic::claude-opus-4-8"
                 ]

  it "contributes ui_state.custom_models as model candidates" $
    values (modelCandidates [("ollama", ["llama3"])] ["my-custom-model"])
      `shouldBe` ["ollama::llama3", "ollama::my-custom-model"]

  it "drops a provider label or model id containing ::" $ do
    values (modelCandidates
              [ ("bad::provider", ["m1"])
              , ("ollama", ["bad::model", "llama3"])
              ]
              ["also::bad"])
      `shouldBe` ["ollama::llama3"]

  it "keeps a model id carrying a single colon, which is how Ollama tags are named" $ do
    -- /api/tags returns qwen3:8b; the Ollama Cloud default is gemma4:31b. Rejecting
    -- a single colon would empty the model field for the keyless local-Ollama case
    -- this feature exists for.
    values (modelCandidates [("ollama", ["qwen3:8b"])] [])
      `shouldBe` ["ollama::qwen3:8b"]
    values (modelCandidates [("ollama-cloud", ["gemma4:31b"])] [])
      `shouldBe` ["ollama-cloud::gemma4:31b"]

  it "rejects a provider and model pair that would assemble to two ::" $ do
    -- ":" + ":" => "::::", which no longer splits into two at the first ::
    values (modelCandidates [(":", [":"])] []) `shouldBe` []

  it "dedupes repeated provider::model pairs" $
    values (modelCandidates [("ollama", ["llama3", "llama3"])] ["llama3"])
      `shouldBe` ["ollama::llama3"]

  it "never emits a value with more than one :: (property)" $ do
    let genSeg = T.pack <$> listOf1 (elements "abc:-")
    forAll (listOf ((,) <$> genSeg <*> listOf genSeg)) $ \providers ->
      forAll (listOf genSeg) $ \customs ->
        let out = modelCandidates providers customs
        in counterexample (show (values out)) $
             all (\v -> T.count "::" v <= 1) (values out)

  it "caps the list at modelCap" $ do
    let models = [ "m" <> T.pack (show (i :: Int)) | i <- [1 .. 40] ]
    length (modelCandidates [("ollama", models)] []) `shouldBe` modelCap

-- ---------------------------------------------------------------------------
-- 4b — machine candidates
-- ---------------------------------------------------------------------------

machineSpec :: Spec
machineSpec = describe "machineCandidates" $ do
  it "emits exactly the selectable machines, local first" $ do
    let reg = mkReg ["local", "mac", "linux"] []
    values (machineCandidates reg) `shouldBe` map selText (selectables reg)
    values (machineCandidates reg) `shouldBe` ["local", "linux", "mac"]

  it "emits nothing from regRejected" $ do
    let reg = mkReg ["local", "mac"] ["bad-host", "other"]
        out = values (machineCandidates reg)
    out `shouldBe` ["local", "mac"]
    out `shouldSatisfy` all (`notElem` ["bad-host", "other"])

  it "contributes no candidate when zero machines are selectable" $
    machineCandidates emptyRegistry `shouldBe` []

  it "contributes no candidate when only one machine is selectable" $
    machineCandidates (mkReg ["local"] []) `shouldBe` []

  it "caps the list at machineCap" $ do
    let names = [ "host" <> T.pack (show (i :: Int)) | i <- [1 .. 20] ]
    length (machineCandidates (mkReg ("local" : names) [])) `shouldBe` machineCap

-- | The wire value a selectable machine contributes: @local@ for the harness
-- machine (design §5 — 'localMachineName' is reserved and unnameable), the
-- machine's own name otherwise.
selText :: Selectable -> Text
selText = \case
  SelLocal -> machineNameText localMachineName
  SelMachine n -> machineNameText n

-- ---------------------------------------------------------------------------
-- 4c — a field with no candidates contributes no question
-- ---------------------------------------------------------------------------

questionSpec :: Spec
questionSpec = describe "fieldsWithCandidates" $ do
  it "drops a field whose candidate list is empty" $
    fieldsWithCandidates (CandidateSets [] [] [] []) `shouldBe` []

  it "keeps only the fields that have candidates, in field order" $
    fieldsWithCandidates
      (CandidateSets [cand "u"] [] [cand "p::m"] [cand "local"])
      `shouldBe` [FieldRepo, FieldModel, FieldMachine]

  it "drops the machine field for a single-machine registry" $
    fieldsWithCandidates
      (CandidateSets [cand "u"] [] [] (machineCandidates (mkReg ["local"] [])))
      `shouldBe` [FieldRepo]

-- ---------------------------------------------------------------------------
-- 6 & 7 — the recent-sessions payload
-- ---------------------------------------------------------------------------

recentSpec :: Spec
recentSpec = describe "recentPayload" $ do
  it "emits exactly the five allowed keys" $ do
    let s = baseSession
              { smRepoUrl = Just "https://github.com/acme/one"
              , smAgent = Just (defId "a1")
              , smMachine = Just localMachineName
              }
        out = recentPayload [s]
    map objectKeys (arrayItems out)
      `shouldBe` [["agent", "machine", "model", "provider", "repo"]]

  it "omits a key whose source is Nothing" $
    map objectKeys (arrayItems (recentPayload [baseSession]))
      `shouldBe` [["model", "provider"]]

  it "carries no system override, description, id or parent" $ do
    let marker = "SYSTEM-OVERRIDE-MARKER-4a1d"
        descr = "DESCRIPTION-MARKER-7b3e"
        s = baseSession
              { smSystemOverride = Just marker
              , smDescription = Just descr
              , smAgentName = Just "uploaded-agent.md"
              }
        out = valueText (recentPayload [s])
    out `shouldSatisfy` (not . T.isInfixOf marker)
    out `shouldSatisfy` (not . T.isInfixOf descr)
    out `shouldSatisfy` (not . T.isInfixOf "uploaded-agent.md")

  it "strips userinfo from a remembered repo URL" $ do
    let secret = "ghp_PAYLOADTOKEN"
        s = baseSession { smRepoUrl = Just ("https://user:" <> secret <> "@github.com/acme/x") }
        out = valueText (recentPayload [s])
    out `shouldSatisfy` (not . T.isInfixOf secret)
    out `shouldSatisfy` T.isInfixOf "github.com/acme/x"

  it "caps the payload at ten sessions" $
    length (arrayItems (recentPayload (replicate 12 baseSession))) `shouldBe` 10
