{-# LANGUAGE OverloadedStrings #-}
-- | Tests for the Ollama Cloud catalogue.
--
-- The properties that matter, in order of how badly they would hurt:
--
-- 1. a malformed body never yields models (a picker must not offer an id it
--    could not fully decode);
-- 2. an unreachable API is never reported as an empty catalogue ('ccReachable'
--    is the distinction the wizard renders);
-- 3. @supported_in_api: false@ entries are removed when the metadata is
--    present, and /nothing/ is removed when it is absent.
module Seal.Providers.OllamaCloudCatalogueSpec (spec) where

import Data.Aeson (Value, object, (.=))
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word8)
import Network.HTTP.Client (defaultManagerSettings, newManager)
import Network.HTTP.Types.Status (Status, status200, status503)
import Network.Wai (Application, responseLBS)
import Network.Wai.Handler.Warp (testWithApplication)
import Test.Hspec
import Test.QuickCheck

import Seal.Providers.OllamaCloudCatalogue

spec :: Spec
spec = describe "Seal.Providers.OllamaCloudCatalogue" $ do

  describe "parseCloudCatalogue" $ do
    it "decodes the real wire shape" $ do
      let raw = encodeValue $ object
            [ "models" .=
                [ object
                    [ "name" .= ("gemma4:31b" :: String)
                    , "size" .= (62546177752 :: Integer)
                    , "capabilities" .= (["completion", "tools"] :: [String])
                    ]
                ]
            ]
      fmap (map cmName) (parseCloudCatalogue raw) `shouldBe` Right ["gemma4:31b"]
      fmap (map cmSize) (parseCloudCatalogue raw) `shouldBe` Right [Just 62546177752]
      fmap (map cmCapabilities) (parseCloudCatalogue raw)
        `shouldBe` Right [["completion", "tools"]]

    it "treats an absent models key as an empty list, not a failure" $
      parseCloudCatalogue (encodeValue (object [])) `shouldBe` Right []

    it "an entry without a name makes the whole body malformed" $ do
      let raw = encodeValue $ object
            [ "models" .=
                [ object ["name" .= ("ok" :: String)]
                , object ["size" .= (1 :: Integer)]
                ]
            ]
      parseCloudCatalogue raw `shouldSatisfy` isLeft

    it "rejects a body that is not JSON at all" $
      parseCloudCatalogue "not json" `shouldSatisfy` isLeft

    it "tolerates a missing size and missing capabilities" $ do
      let raw = encodeValue $ object ["models" .= [object ["name" .= ("m" :: String)]]]
      parseCloudCatalogue raw `shouldBe` Right [CloudModel "m" Nothing []]

  describe "catalogueFromTags" $ do
    let models = [CloudModel "keep-me" Nothing [], CloudModel "clef:27b" Nothing []]

    it "removes a model the API marks supported_in_api: false" $ do
      let meta = object
            [ "models" .=
                [ object ["slug" .= ("clef:27b" :: String), "supported_in_api" .= False]
                , object ["slug" .= ("keep-me" :: String), "supported_in_api" .= True]
                ]
            ]
      map cmName (catalogueFromTags models meta) `shouldBe` ["keep-me"]

    it "removes nothing when the payload carries no metadata" $
      map cmName (catalogueFromTags models (object []))
        `shouldBe` ["keep-me", "clef:27b"]

    it "removes nothing when supported_in_api is absent on an entry" $ do
      let meta = object ["models" .= [object ["slug" .= ("clef:27b" :: String)]]]
      map cmName (catalogueFromTags models meta) `shouldBe` ["keep-me", "clef:27b"]

    it "keeps an unlisted model (metadata narrower than the list)" $ do
      let meta = object
            [ "models" .=
                [object ["slug" .= ("other" :: String), "supported_in_api" .= False]]
            ]
      map cmName (catalogueFromTags models meta) `shouldBe` ["keep-me", "clef:27b"]

    it "removes every blocked model when several are named" $ do
      let many = map (\n -> CloudModel n Nothing []) ["a", "b", "c"]
          meta = object
            [ "models" .=
                [ object ["slug" .= ("a" :: String), "supported_in_api" .= False]
                , object ["slug" .= ("c" :: String), "supported_in_api" .= False]
                ]
            ]
      map cmName (catalogueFromTags many meta) `shouldBe` ["b"]

  describe "CloudCatalogue contract" $ do
    it "an unreachable catalogue is not an empty success" $ do
      let c = CloudCatalogue [] False (Just "nope")
      ccModels c `shouldBe` []
      ccReachable c `shouldBe` False

    it "a reachable empty catalogue is distinguishable from unreachable" $
      ccReachable (CloudCatalogue [] True Nothing) `shouldBe` True

  describe "parseCloudCatalogue properties" $ do
    it "never returns a model with an empty name, whatever the bytes" $
      property $ \(bytes :: [Word8]) ->
        case parseCloudCatalogue (BL.pack bytes) of
          Left _   -> True
          Right ms -> not (any (T.null . cmName) ms)

    it "rejects any name-less entry, whatever else is present" $
      property $ \(n :: Int) ->
        let raw = encodeValue $ object ["models" .= [object ["size" .= n]]]
        in isLeft (parseCloudCatalogue raw)

    it "round-trips a catalogue it produced from a real-shaped payload" $
      property $ \(names :: [String]) ->
        let clean = filter (not . null) names
            raw = encodeValue $ object
              [ "models" .= [object ["name" .= n] | n <- clean]
              ]
        in fmap (map cmName) (parseCloudCatalogue raw) `shouldBe` Right (map toText clean)

  describe "constants" $ do
    it "fetches from the public listing endpoint" $
      cloudCatalogueUrl `shouldBe` "https://ollama.com/api/tags"

    it "keeps the listing timeout short enough for a wizard step" $
      cloudCatalogueTimeoutMicro `shouldSatisfy` (< 30_000_000)

    it "reports an unknown context window as 0 rather than inventing one" $
      cloudContextWindowDefault `shouldBe` 0

  -- The transport half. The pure tests above cannot reach these paths, and a
  -- mutant that turned a decode failure into "reachable, empty" survived
  -- without them — which is exactly the guarantee the wizard relies on to
  -- avoid telling the operator "no models" when it simply could not ask.
  describe "fetchCloudCatalogueFrom (transport)" $ do
    it "returns the models on 200" $ withServer (serve status200 okBody) $ \url -> do
      mgr <- newManager defaultManagerSettings
      cat <- fetchCloudCatalogueFrom url mgr
      ccReachable cat `shouldBe` True
      map cmName (ccModels cat) `shouldBe` ["gemma4:31b"]

    it "reports a 5xx as unreachable, NOT as an empty catalogue" $
      withServer (serve status503 "{}") $ \url -> do
        mgr <- newManager defaultManagerSettings
        cat <- fetchCloudCatalogueFrom url mgr
        ccReachable cat `shouldBe` False
        ccModels cat `shouldBe` []
        ccError cat `shouldSatisfy` maybe False (not . T.null)

    it "reports a malformed body as unreachable, NOT as an empty catalogue" $
      withServer (serve status200 "not json") $ \url -> do
        mgr <- newManager defaultManagerSettings
        cat <- fetchCloudCatalogueFrom url mgr
        ccReachable cat `shouldBe` False
        ccModels cat `shouldBe` []
        ccError cat `shouldSatisfy` maybe False (not . T.null)

    it "reports an empty catalogue as REACHABLE when the API really says []" $
      withServer (serve status200 "{\"models\":[]}") $ \url -> do
        mgr <- newManager defaultManagerSettings
        cat <- fetchCloudCatalogueFrom url mgr
        ccReachable cat `shouldBe` True
        ccModels cat `shouldBe` []

    it "reports a closed port as unreachable" $ do
      mgr <- newManager defaultManagerSettings
      cat <- fetchCloudCatalogueFrom "http://127.0.0.1:1" mgr
      ccReachable cat `shouldBe` False

-- helpers -------------------------------------------------------------------

withServer :: Application -> (Text -> IO a) -> IO a
withServer app body = testWithApplication (pure app) $ \port ->
  body (T.pack ("http://127.0.0.1:" <> show port))

serve :: Status -> BL.ByteString -> Application
serve st raw _ respond = respond (responseLBS st [] raw)

okBody :: BL.ByteString
okBody = "{\"models\":[{\"name\":\"gemma4:31b\",\"size\":62546177752}]}"

-- helpers -------------------------------------------------------------------

encodeValue :: Value -> BL.ByteString
encodeValue = A.encode

isLeft :: Either a b -> Bool
isLeft (Left _)  = True
isLeft (Right _) = False

toText :: String -> Text
toText = T.pack
