{-# LANGUAGE OverloadedStrings #-}
-- | Provider identity in delegation notifications (issue #371) and the
-- no-hardcoded-fallback child-provider resolution (issue #374).
--
-- Both concerns live in the same notification surface: a parent agent that
-- receives @provider error: …@ must learn WHICH provider said it, and the
-- identity it learns must be the one the child actually ran — not a literal
-- baked into the source tree.
module Seal.Agent.Runtime.Delegation.ProviderIdentitySpec (spec) where

import Data.Aeson (Value (..))
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)

import Seal.Config.Paths (SealPaths (..), agentSessionDir, sessionDir)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Either (isLeft)
import Data.Map.Strict qualified as Map
import Data.Maybe (isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time
  ( UTCTime (..), fromGregorian, getCurrentTime, secondsToDiffTime )
import Test.Hspec
import Test.QuickCheck
import Seal.TestHelpers.Arbitrary ()

import Seal.Agent.Def.Types (AgentDef (..), AgentDefId (..), mkAgentDefId)
import Seal.Security.Policy (AllowList (..))
import Seal.Agent.Runtime.Delegation
  ( ChildExitReason (..)
  , ChildProviderInfo (..)
  , ChildResult (..)
  , ChildStatus (..)
  , SubagentId (..)
  , endpointHostOf
  , renderChildProviderInfo
  )
import Seal.Config.File
  ( ProviderConfig (..), RuntimeConfig (..), defaultRuntimeConfig )
import Seal.Core.Types (ModelId (..), mkSystemSessionId)
import Seal.Agent.Runtime.Delegation.Worker (resolveChildProvider)
import Seal.ISA.Ops.Agent (completionMessage, encodeForegroundResults)
import Seal.ISA.Ops.Agent qualified as Ops
import Seal.Providers.Registry (providerBaseUrlForName, resolveDefaultModelForName)
import Seal.Session.Meta (SessionMeta (..), readSessionMeta)
import Seal.Session.Store (saveChildSessionMeta, saveSessionMeta)

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------

t0 :: UTCTime
t0 = UTCTime (fromGregorian 2026 12 1) (secondsToDiffTime 0)

defId :: AgentDefId
defId = case mkAgentDefId "coder" of
  Right a -> a
  Left _  -> AgentDefId "coder"

-- | A def with empty provider/model — the case that used to fall through to
-- the hardcoded @fallbackMeta@ (issue #374).
bareDef :: AgentDef
bareDef = AgentDef
  { adId = defId
  , adName = "coder"
  , adProvider = ""
  , adModel = ModelId ""
  , adSystem = Nothing
  , adTools = AllowAll
  , adGroup = Nothing
  , adRole = Nothing
  , adDescription = Nothing
  , adAllowSpawn = Nothing
  , adCreatedAt = t0
  , adUpdatedAt = t0
  , adSession = mkSystemSessionId "def-owner"
  }

withDefProvider :: Text -> ModelId -> AgentDef
withDefProvider p m = bareDef { adProvider = p, adModel = m }

parentMeta :: Text -> Text -> SessionMeta
parentMeta p m = SessionMeta
  { smId = mkSystemSessionId "parent"
  , smProvider = p
  , smModel = m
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
  , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
  , smCreatedAt = t0
  , smLastActive = t0
  }

-- | A config whose default provider/model are explicitly the operator's
-- choice, so a test can tell "config default" from "hardcoded literal".
cfgWith :: Maybe Text -> Maybe Text -> Map.Map Text (Maybe Text) -> RuntimeConfig
cfgWith dp dm defaults = defaultRuntimeConfig
  { rcDefaultProvider = dp
  , rcDefaultModel = dm
  , rcProviders = Map.fromList
      [ (lbl, ProviderConfig { pcDefaultModel = mdl, pcBaseUrl = Nothing, pcModels = Nothing, pcProviderType = Nothing })
      | (lbl, mdl) <- Map.toList defaults
      ]
  }

sampleChildResult :: Maybe ChildProviderInfo -> ChildResult
sampleChildResult cpi = ChildResult
  { crTaskIndex = 0
  , crStatus = CsError
  , crSummary = Nothing
  , crExitReason = CerError
  , crDurationSeconds = 1.5
  , crSubagentId = SubagentId "sa-coder-1"
  , crTokensInput = 0
  , crTokensOutput = 0
  , crToolTrace = []
  , crError = Just "provider error: stream timed out (no data for 5 minutes)"
  , crFilesRead = []
  , crFilesWritten = []
  , crChildSession = Just (mkSystemSessionId "child")
  , crProvider = cpi
  }

metaPath :: FilePath
metaPath = "/home/op/.seal/state/sessions/parent/session.json"

-- ---------------------------------------------------------------------------
-- Spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = do
  describe "endpointHostOf (secret-free endpoint rendering)" $ do
    it "keeps the host and port, dropping the scheme" $ do
      endpointHostOf "http://localhost:11434" `shouldBe` Just "localhost:11434"
      endpointHostOf "https://ollama.com" `shouldBe` Just "ollama.com"
      endpointHostOf "https://ollama.com/v1" `shouldBe` Just "ollama.com"

    it "drops the path and query" $ do
      endpointHostOf "https://api.example.com/v1/chat?x=1"
        `shouldBe` Just "api.example.com"

    it "never renders URL userinfo (a key embedded in a URL)" $ do
      endpointHostOf "https://user:hunter2@api.example.com/v1"
        `shouldBe` Just "api.example.com"

    it "is Nothing for an empty URL" $ do
      endpointHostOf "" `shouldBe` Nothing
      endpointHostOf "   " `shouldBe` Nothing

    it "property: the rendered host never contains a secret-bearing segment" $
      property $ \raw ->
        let secretish = "hunter2" :: Text
            url = "https://user:" <> secretish <> "@host.example/v1"
        in case endpointHostOf (T.pack raw <> url) of
             Nothing -> True
             Just h  -> not (secretish `T.isInfixOf` h)

  describe "renderChildProviderInfo" $ do
    it "renders label@host plus the model" $ do
      renderChildProviderInfo
        ChildProviderInfo
          { cpiLabel = "ollama"
          , cpiModel = Just "glm-5.3"
          , cpiHost = Just "ollama.com"
          }
        `shouldBe` "provider=ollama@ollama.com model=glm-5.3"

    it "renders the label alone when host and model are unknown" $ do
      renderChildProviderInfo
        ChildProviderInfo { cpiLabel = "anthropic", cpiModel = Nothing, cpiHost = Nothing }
        `shouldBe` "provider=anthropic"

    it "renders a known provider with an unresolved model (partial knowledge)" $ do
      renderChildProviderInfo
        ChildProviderInfo { cpiLabel = "openrouter", cpiModel = Nothing, cpiHost = Just "openrouter.ai" }
        `shouldBe` "provider=openrouter@openrouter.ai"

    it "renders nothing for an entirely unknown identity" $ do
      renderChildProviderInfo
        ChildProviderInfo { cpiLabel = "", cpiModel = Nothing, cpiHost = Nothing }
        `shouldBe` ""

  describe "completionMessage carries provider identity (#371)" $ do
    let cpi = ChildProviderInfo
                { cpiLabel = "ollama", cpiModel = Just "glm-5.3", cpiHost = Just "ollama.com" }

    it "names provider and model on the ERROR path" $ do
      let m = completionMessage (sampleChildResult (Just cpi))
      m `shouldSatisfy` T.isInfixOf "provider=ollama@ollama.com model=glm-5.3"
      m `shouldSatisfy` T.isInfixOf "provider error: stream timed out"

    it "names provider and model on the SUCCESS path, identically" $ do
      let ok = (sampleChildResult (Just cpi))
                 { crStatus = CsCompleted
                 , crExitReason = CerCompleted
                 , crSummary = Just "all done"
                 , crError = Nothing
                 }
          m = completionMessage ok
      m `shouldSatisfy` T.isInfixOf "provider=ollama@ollama.com model=glm-5.3"
      m `shouldSatisfy` T.isInfixOf "all done"

    it "still renders when only the provider label is known" $ do
      let m = completionMessage (sampleChildResult (Just (cpi { cpiModel = Nothing, cpiHost = Nothing })))
      m `shouldSatisfy` T.isInfixOf "provider=ollama"

    it "never renders a key or vault-ish secret" $ do
      let m = completionMessage (sampleChildResult (Just cpi))
      m `shouldSatisfy` (not . T.isInfixOf "Bearer")
      m `shouldSatisfy` (not . T.isInfixOf "API_KEY")

  describe "encodeForegroundResults carries provider identity (#371)" $ do
    let cpi = ChildProviderInfo
                { cpiLabel = "anthropic", cpiModel = Just "claude-opus-4-8", cpiHost = Just "api.anthropic.com" }
    it "renders provider/model in the foreground block" $ do
      let t = encodeForegroundResults [sampleChildResult (Just cpi)]
      t `shouldSatisfy` T.isInfixOf "provider=anthropic@api.anthropic.com model=claude-opus-4-8"

    it "renders identically on success" $ do
      let ok = (sampleChildResult (Just cpi)) { crStatus = CsCompleted, crExitReason = CerCompleted, crError = Nothing }
          t = encodeForegroundResults [ok]
      t `shouldSatisfy` T.isInfixOf "provider=anthropic@api.anthropic.com model=claude-opus-4-8"

    it "omits the fragment entirely when no identity was captured (stub workers)" $ do
      let t = encodeForegroundResults [sampleChildResult Nothing]
      t `shouldSatisfy` (not . T.isInfixOf "provider=")

  describe "toJSONChildResult carries provider identity (#371)" $ do
    let cpi = ChildProviderInfo
                { cpiLabel = "ollama", cpiModel = Just "glm-5.3", cpiHost = Just "ollama.com" }
        v = Ops.toJSONChildResult (sampleChildResult (Just cpi))
        field k = case v of
          Object o -> KeyMap.lookup (Key.fromString k) o
          _        -> Nothing

    it "populates provider, model, and endpoint_host" $ do
      field "provider" `shouldBe` Just (String "ollama")
      field "model" `shouldBe` Just (String "glm-5.3")
      field "endpoint_host" `shouldBe` Just (String "ollama.com")

    it "carries no secret-bearing key" $ do
      let keys = case v of
            Object o -> map Key.toText (KeyMap.keys o)
            _        -> []
      keys `shouldSatisfy` (not . any (T.isInfixOf "key"))
      keys `shouldSatisfy` (not . any (T.isInfixOf "token"))
      T.pack (show v) `shouldSatisfy` (not . T.isInfixOf "Bearer")

  describe "resolveChildProvider: no hardcoded fallback (#374)" $ do

    it "a nested parent's provider is inherited (Done-when 1)" $
      -- The end-to-end consequence of WU-3: 'resolveChildProvider' layers
      -- def -> parent meta -> config default, and the parent meta is only
      -- readable now that 'readSessionMeta' locates nested directories.
      withSystemTempDirectory "seal-provider-inherit" $ \tmp -> do
        now <- getCurrentTime
        let paths = SealPaths
              { spHome = tmp, spConfig = tmp </> "config", spState = tmp </> "state"
              , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
            l0 = mkSystemSessionId "20260701-120000-l0"
            l1 = mkSystemSessionId "20260701-120001-l1"
            l1Dir = agentSessionDir paths l0 l1
            mkMeta sid mp = SessionMeta
              { smId = sid, smProvider = "anthropic", smModel = "claude-opus-4"
              , smChannel = "agent", smParent = mp
              , smAgent = Nothing, smSystemOverride = Nothing, smAgentName = Nothing
              , smDescription = Nothing, smSealFrontMatter = True, smRepoUrl = Nothing
              , smMachine = Nothing, smRepoBranch = Nothing, smBranchedFrom = Nothing
              , smAgentChosen = False, smModelChosen = False
              , smCreatedAt = now, smLastActive = now }
        saveSessionMeta paths (mkMeta l0 Nothing)
        createDirectoryIfMissing True l1Dir
        saveChildSessionMeta paths (sessionDir paths l0) l1 (mkMeta l1 (Just l0))
        -- A def with a BLANK provider (like harness-explorer.md) must inherit.
        mParent <- readSessionMeta paths l1
        fmap smId mParent `shouldBe` Just l1
        let cfg = cfgWith Nothing Nothing Map.empty
        resolveChildProvider cfg (l1Dir </> "session.json") mParent bareDef
          `shouldBe` Right ("anthropic", ModelId "claude-opus-4")
    let cfg = cfgWith (Just "anthropic") (Just "claude-opus-4-8")
                      (Map.fromList [("anthropic", Just "claude-opus-4-8")])

    it "uses the def's provider and model when both are set" $ do
      resolveChildProvider cfg metaPath Nothing
        (withDefProvider "openrouter" (ModelId "meta-llama/llama-4"))
        `shouldBe` Right ("openrouter", ModelId "meta-llama/llama-4")

    it "inherits the parent session meta when the def leaves both empty" $ do
      resolveChildProvider cfg metaPath (Just (parentMeta "ollama" "glm-5.3")) bareDef
        `shouldBe` Right ("ollama", ModelId "glm-5.3")

    it "mixes def-provider with meta-model" $ do
      resolveChildProvider cfg metaPath (Just (parentMeta "ollama" "glm-5.3"))
                               (bareDef { adProvider = "openrouter" })
        `shouldBe` Right ("openrouter", ModelId "glm-5.3")

    it "fails LOUDLY, naming the path, when the parent meta is unreadable" $ do
      let r = resolveChildProvider cfg metaPath Nothing bareDef
      r `shouldSatisfy` isLeft
      case r of
        Left e -> do
          e `shouldSatisfy` T.isInfixOf "cannot resolve child provider"
          e `shouldSatisfy` T.isInfixOf (T.pack metaPath)
        Right _ -> pure ()

    it "does not need the parent meta when the def is fully specified" $ do
      resolveChildProvider cfg metaPath Nothing
        (withDefProvider "anthropic" (ModelId "claude-opus-4-8"))
        `shouldBe` Right ("anthropic", ModelId "claude-opus-4-8")

    it "falls back to the CONFIG default, not a literal, when neither names a provider" $ do
      let cfg' = cfgWith (Just "openrouter") (Just "meta-llama/llama-4") Map.empty
      resolveChildProvider cfg' metaPath (Just (parentMeta "" "")) bareDef
        `shouldBe` Right ("openrouter", ModelId "meta-llama/llama-4")

    it "fails loudly when nothing names a provider and config sets no default" $ do
      let cfg' = cfgWith Nothing Nothing Map.empty
          r = resolveChildProvider cfg' metaPath (Just (parentMeta "" "")) bareDef
      r `shouldSatisfy` isLeft
      case r of
        Left e -> e `shouldSatisfy` T.isInfixOf "default_provider"
        Right _ -> pure ()

    it "never yields the historical hardcoded model glm-5.2:cloud" $ do
      let r = resolveChildProvider cfg metaPath (Just (parentMeta "anthropic" "claude-opus-4-8")) bareDef
      case r of
        Right (_, ModelId m) -> m `shouldNotBe` "glm-5.2:cloud"
        Left _               -> pure ()

    it "property: the resolved model always comes from def, meta, or config" $
      property $ \defModel metaModel cfgModel ->
        let cfg' = cfgWith (Just "anthropic") cfgModel
                          (Map.fromList [("anthropic", cfgModel)])
            d = maybe bareDef (\mdl -> bareDef { adModel = ModelId mdl }) defModel
            m = parentMeta "anthropic" <$> metaModel
            ModelId dflt = resolveDefaultModelForName cfg' "anthropic"
        in case resolveChildProvider cfg' metaPath m d of
             Left _ -> True
             Right (_, ModelId got) ->
               -- The implementation strips surrounding whitespace, which is
               -- normalisation rather than a new source, so compare stripped.
               got `elem` concat [ maybe [] (pure . T.strip) defModel
                                 , maybe [] (pure . T.strip) metaModel
                                 , maybe [] (pure . T.strip) cfgModel
                                 , [ got | got == dflt ]
                                 ]

    it "property: an unknown lineage is never silently resolved to a model" $
      property $ \defModel ->
        let cfg' = cfgWith Nothing Nothing Map.empty
            d = maybe bareDef (\x -> bareDef { adModel = ModelId x }) defModel
        in isNothing defModel ==> isLeft (resolveChildProvider cfg' metaPath Nothing d)

  describe "endpoint host plumbing (#371)" $ do
    it "resolves the ollama cloud host from config, no key required" $ do
      let cfg = defaultRuntimeConfig
                  { rcProviders = Map.fromList
                      [ ("ollama", ProviderConfig (Just "glm-5.3") (Just "https://ollama.com") Nothing Nothing) ] }
      endpointHostOf (providerBaseUrlForName cfg "ollama") `shouldBe` Just "ollama.com"

    it "is Just for a built-in provider with no configured base_url" $
      endpointHostOf (providerBaseUrlForName defaultRuntimeConfig "anthropic")
        `shouldBe` Just "api.anthropic.com"


