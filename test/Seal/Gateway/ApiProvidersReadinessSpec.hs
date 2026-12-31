{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE LambdaCase #-}
module Seal.Gateway.ApiProvidersReadinessSpec (specWith) where

import Control.Monad (forM_)
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (isJust, listToMaybe)
import Data.Text qualified as T
import Data.Vector qualified as V
import Network.HTTP.Types (methodDelete, methodGet, methodPut)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Seal.Config.Paths (SealPaths (..))
import Seal.Gateway.API
import Seal.Git.Repo (ensureConfigRepo)
import Seal.Providers.OllamaReadiness (OllamaReadiness (..))
import Seal.TestHelpers.FakeVault (makeFakeVaultRuntime)
import Seal.Gateway.ApiFixtures

-- | Takes the state dir the aggregate created, so the suite keeps
-- exactly one shared temp dir (see @Seal.Gateway.ApiSpec@).
specWith :: FilePath -> Spec
specWith sharedStateDir = do
  let mkPaths = fakePaths { spState = sharedStateDir }
      -- An app whose Ollama readiness seam reports a chosen state,
      -- so the wire shape can be asserted (tests 9/10/11/31/32).
      mkAppWithReadiness r = do
        d <- mkDepsFor mkPaths
        pure (apiApp d { adOllamaReadiness = \_ -> pure r })

  describe "readiness on the wire (tests 9-11, 30-33b)" $ do

    it "31: GET /api/providers emits readiness + readiness_models for Ollama only" $ do
      app <- mkAppWithReadiness (RdReady 3)
      (status, body) <- runAppBody app (testRequest methodGet ["api", "providers"])
      status `shouldBe` 200
      case A.decode body :: Maybe [A.Value] of
        Nothing -> expectationFailure "could not decode /api/providers"
        Just arr -> forM_ arr $ \case
          A.Object o -> case lookupK "name" o of
            Just (A.String "ollama") -> do
              lookupK "readiness" o `shouldBe` Just (A.String "ready")
              -- snake_case on this endpoint.
              lookupK "readiness_models" o `shouldBe` Just (A.Number 3)
            Just (A.String _) -> do
              -- ABSENT, not null, for every other provider.
              lookupK "readiness" o `shouldBe` Nothing
              lookupK "readiness_models" o `shouldBe` Nothing
            _ -> pure ()
          _ -> expectationFailure "expected object"

    it "31b: for a non-Ollama provider the keys are ABSENT, not null" $ do
      -- `(.=)` on a Maybe emits an explicit null, which is a THIRD state no
      -- frontend consumer handles (`readiness === undefined` is the
      -- absent-field fallback). This asserts key absence, not null-ness.
      app <- mkAppWithReadiness (RdReady 2)
      (_, body) <- runAppBody app (testRequest methodGet ["api", "providers"])
      case A.decode body :: Maybe [A.Value] of
        Nothing -> expectationFailure "could not decode /api/providers"
        Just arr -> forM_ arr $ \case
          A.Object o -> case lookupK "name" o of
            Just (A.String "ollama") -> pure ()
            Just (A.String _) -> do
              KeyMap.member (Key.fromText "readiness") o `shouldBe` False
              KeyMap.member (Key.fromText "readiness_models") o `shouldBe` False
            _ -> pure ()
          _ -> expectationFailure "expected object"

    it "9: a not-running Ollama carries readiness and NO count" $ do
      app <- mkAppWithReadiness RdNotRunning
      (_, body) <- runAppBody app (testRequest methodGet ["api", "providers"])
      case A.decode body :: Maybe [A.Value] of
        Nothing -> expectationFailure "could not decode /api/providers"
        Just arr -> forM_ arr $ \case
          A.Object o -> case lookupK "name" o of
            Just (A.String "ollama") -> do
              lookupK "readiness" o `shouldBe` Just (A.String "not-running")
              lookupK "readiness_models" o `shouldBe` Nothing
            _ -> pure ()
          _ -> pure ()

    it "10: GET /api/providers/all emits readiness + readinessModels (camelCase)" $ do
      app <- mkAppWithReadiness (RdReady 2)
      (status, body) <- runAppBody app (testRequest methodGet ["api", "providers", "all"])
      status `shouldBe` 200
      case A.decode body :: Maybe [A.Value] of
        Nothing -> expectationFailure "could not decode providers/all"
        Just arr -> forM_ arr $ \case
          A.Object o -> case lookupK "name" o of
            Just (A.String "ollama") -> do
              lookupK "readiness" o `shouldBe` Just (A.String "ready")
              -- camelCase on this endpoint (1:1 wire mapping).
              lookupK "readinessModels" o `shouldBe` Just (A.Number 2)
              lookupK "readiness_models" o `shouldBe` Nothing
            Just (A.String _) -> do
              lookupK "readiness" o `shouldBe` Nothing
              lookupK "readinessModels" o `shouldBe` Nothing
            _ -> pure ()
          _ -> expectationFailure "expected object"

    it "30: configured is unchanged for every readiness value (the no-gate-flap invariant)" $ do
      let configuredFor r = do
            app <- mkAppWithReadiness r
            (_, body) <- runAppBody app (testRequest methodGet ["api", "providers"])
            pure $ case A.decode body :: Maybe [A.Value] of
              Nothing -> Nothing
              Just arr -> listToMaybe
                [ c | A.Object o <- arr
                    , lookupK "name" o == Just (A.String "ollama")
                    , Just (A.Bool c) <- [lookupK "configured" o] ]
      results <- mapM configuredFor
        [RdPending, RdUnknown, RdNotInstalled, RdNotRunning, RdNoModels
        , RdNoFittingModel, RdReady 2, RdCloud]
      -- Every value agrees: readiness never touches `configured`, so a daemon
      -- going down cannot re-open the blocking gate or eject Ollama from the
      -- dropdowns.
      results `shouldBe` replicate 8 (Just True)

    it "WU-B DoD 10: RdNoFittingModel is advisory — configured and required_complete unchanged" $ do
      -- The advisory state must never gate the wizard or flip `configured`.
      app <- mkAppWithReadiness RdNoFittingModel
      (_, body) <- runAppBody app (testRequest methodGet ["api", "providers"])
      case A.decode body :: Maybe [A.Value] of
        Nothing -> expectationFailure "could not decode /api/providers"
        Just arr -> do
          let ollamaCfg = listToMaybe
                [ c | A.Object o <- arr
                    , lookupK "name" o == Just (A.String "ollama")
                    , Just (A.Bool c) <- [lookupK "configured" o] ]
          ollamaCfg `shouldBe` Just True
          let ollamaRd = listToMaybe
                [ r | A.Object o <- arr
                    , lookupK "name" o == Just (A.String "ollama")
                    , Just (A.String r) <- [lookupK "readiness" o] ]
          ollamaRd `shouldBe` Just "no-fitting-model"
      -- And the setup gate is unaffected.
      (setupStatus, setupBody) <- runAppBody app (testRequest methodGet ["api", "setup"])
      setupStatus `shouldBe` 200
      case A.decode setupBody :: Maybe A.Value of
        Just (A.Object o) -> do
          lookupK "required_complete" o `shouldSatisfy` isJust
          -- The Ollama CARD carries the readiness; a non-Ollama card OMITS
          -- both keys (absent, never null). Asserting on a card, not on the
          -- top-level object, which has no such key either way.
          let cards = case lookupK "providers" o of
                Just (A.Array xs) -> [c | A.Object c <- V.toList xs]
                _                 -> []
              ollamaCard = [c | c <- cards, lookupK "id" c == Just (A.String "ollama")]
              otherCard  = [c | c <- cards, lookupK "id" c /= Just (A.String "ollama")]
          ollamaCard `shouldSatisfy` (not . null)
          forM_ ollamaCard $ \c ->
            lookupK "readiness" c `shouldBe` Just (A.String "no-fitting-model")
          forM_ otherCard $ \c -> do
            lookupK "readiness" c `shouldBe` Nothing
            lookupK "readiness_models" c `shouldBe` Nothing
        _ -> expectationFailure "could not decode /api/setup"

    it "10b: a PUT mutation response carries the same readiness (test 33b)" $
      -- providerDetailJsonFor is shared by /all and both mutations, so this
      -- pins that a saved Ollama cannot flip back to Keyless.
      withSystemTempDirectory "seal-prov-readiness" $ \tmp -> do
        let cfgRoot = tmp </> "config"
        createDirectoryIfMissing True cfgRoot
        ensureConfigRepo cfgRoot
        vault <- makeFakeVaultRuntime []
        deps <- mkProviderTestDeps tmp cfgRoot vault
        let app = apiApp deps { adOllamaReadiness = \_ -> pure RdNoModels }
        req <- testWithBody methodPut ["api", "providers", "ollama"]
          (A.encode (A.object ["default_model" .= ("llama3.2" :: T.Text)]))
        (status, body) <- runAppBody app req
        status `shouldBe` 200
        case A.decode body :: Maybe A.Value of
          Nothing -> expectationFailure "could not decode PUT response"
          Just (A.Object o) -> do
            lookupK "readiness" o `shouldBe` Just (A.String "no-models")
            lookupK "readinessModels" o `shouldBe` Nothing
          _ -> expectationFailure "expected object"

    it "10c: DELETE is unchanged — 204 with an empty body" $
      withSystemTempDirectory "seal-prov-del" $ \tmp -> do
        let cfgRoot = tmp </> "config"
        createDirectoryIfMissing True cfgRoot
        ensureConfigRepo cfgRoot
        vault <- makeFakeVaultRuntime []
        deps <- mkProviderTestDeps tmp cfgRoot vault
        let app = apiApp deps { adOllamaReadiness = \_ -> pure RdNotRunning }
        (status, body) <- runAppBody app (testRequest methodDelete ["api", "providers", "anthropic"])
        status `shouldBe` 204
        -- The bodiless 204 is asserted explicitly: DELETE returns noContent,
        -- and adding a readiness body here would be a wire change.
        BL.toStrict body `shouldBe` ""
