{-# LANGUAGE OverloadedStrings #-}
module Seal.Providers.OllamaCopySpec (spec) where

import Data.Text (Text)
import Data.Text qualified as T
import Network.HTTP.Client (HttpException (..), HttpExceptionContent (..), defaultRequest)
import Test.Hspec
import Test.QuickCheck

import Seal.Providers.Ollama

cloudBases :: Gen Text
cloudBases = do
  scheme <- elements ["https://", "http://", ""]
  host <- elements [ "ollama.com"
                   , "ollama.com/"
                   , "ollama.com:443"
                   , "api.ollama.com"
                   , "www.ollama.com"
                   , "ollama.com/v1"
                   ]
  pure (scheme <> host)

localBases :: Gen Text
localBases = do
  scheme <- elements ["http://", ""]
  host <- elements [ "localhost:11434"
                   , "127.0.0.1:11434"
                   , "192.168.1.10:11434"
                   , "gpu-box.lan:11434"
                   , "ollama.internal:11434"
                   , "my-ollama-host:11434"
                   ]
  pure (scheme <> host)

cloudBase :: Gen Text
cloudBase = cloudBases `suchThat` ollamaNeedsKey

localBase :: Gen Text
localBase = localBases `suchThat` (not . ollamaNeedsKey)

responseTimeout :: HttpException
responseTimeout = HttpExceptionRequest defaultRequest ResponseTimeout

infixOf :: Text -> Text -> Bool
infixOf = T.isInfixOf

daemonAdvice :: [Text]
daemonAdvice = ["ollama serve", "faster/local model", "local model"]

spec :: Spec
spec = describe "Seal.Providers.Ollama endpoint-aware copy (#370)" $ do

  describe "unreachableMsg (cloud)" $ do
    it "names the endpoint and points at service status + API key" $ do
      let m = unreachableMsg "https://ollama.com"
      m `shouldSatisfy` T.isInfixOf "https://ollama.com"
      m `shouldSatisfy` T.isInfixOf "status"
      m `shouldSatisfy` T.isInfixOf "API key"

    it "never advises `ollama serve` or a local model" $ do
      let m = unreachableMsg "https://ollama.com"
      m `shouldSatisfy` (not . T.isInfixOf "ollama serve")
      m `shouldSatisfy` (not . T.isInfixOf "local")

    it "quotes the exact unreachable copy for a cloud host (regression)" $ do
      let m = unreachableMsg "https://ollama.com"
      m `shouldNotSatisfy` T.isInfixOf "(try: ollama serve)"

    it "property: every cloud base URL gets status/key guidance, no daemon advice"
      $ property
      $ forAll cloudBase
      $ \base ->
        let m = unreachableMsg base
        in counterexample (T.unpack m) $ conjoin
             [ property (base `infixOf` m)
             , property ("API key" `infixOf` m)
             , property (not ("ollama serve" `infixOf` m))
             , property (all (\t -> not (t `infixOf` m)) daemonAdvice)
             ]

  describe "unreachableMsg (local / custom host)" $ do
    it "keeps the existing ollama serve guidance" $ do
      let m = unreachableMsg "http://localhost:11434"
      m `shouldSatisfy` T.isInfixOf "http://localhost:11434"
      m `shouldSatisfy` T.isInfixOf "ollama serve"

    it "property: every non-cloud base URL keeps the daemon advice"
      $ property
      $ forAll localBase
      $ \base ->
        let m = unreachableMsg base
        in counterexample (T.unpack m) $ conjoin
             [ property (base `infixOf` m)
             , property ("ollama serve" `infixOf` m)
             ]

  describe "ollamaHttpExceptionMsg ResponseTimeout (cloud)" $ do
    it "does not suggest a faster/local model" $ do
      let m = ollamaHttpExceptionMsg "https://ollama.com" responseTimeout
      m `shouldSatisfy` T.isInfixOf "timed out"
      m `shouldSatisfy` (not . T.isInfixOf "local")
      m `shouldSatisfy` (not . T.isInfixOf "faster")

    it "still offers an actionable next step" $ do
      let m = ollamaHttpExceptionMsg "https://ollama.com" responseTimeout
      m `shouldSatisfy` T.isInfixOf "continue"

    it "property: no cloud base URL gets daemon or local-model advice"
      $ property
      $ forAll cloudBase
      $ \base ->
        let m = ollamaHttpExceptionMsg base responseTimeout
        in counterexample (T.unpack m)
             (property (all (\t -> not (t `infixOf` m)) daemonAdvice))

  describe "ollamaHttpExceptionMsg ResponseTimeout (local / custom host)" $ do
    it "keeps the faster/local-model suggestion" $ do
      let m = ollamaHttpExceptionMsg "http://localhost:11434" responseTimeout
      m `shouldSatisfy` T.isInfixOf "faster/local model"

    it "property: every non-cloud base URL keeps it"
      $ property
      $ forAll localBase
      $ \base ->
        let m = ollamaHttpExceptionMsg base responseTimeout
        in counterexample (T.unpack m) (property ("faster/local model" `infixOf` m))

  describe "ollamaNeedsKey" $ do
    it "classifies the generated cloud bases as cloud" $
      property $ forAll cloudBases $ \base ->
        counterexample (T.unpack base) (property (ollamaNeedsKey base))
    it "classifies the generated local bases as local" $
      property $ forAll localBases $ \base ->
        counterexample (T.unpack base) (property (not (ollamaNeedsKey base)))
