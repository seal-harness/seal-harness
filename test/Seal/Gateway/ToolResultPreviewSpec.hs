{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ToolResultPreviewSpec (spec) where

import Data.Aeson (Value (..), object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as BS
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Vector qualified as V
import Test.Hspec
import Test.QuickCheck

import Seal.Gateway.Stream (gatewayFeatures)
import Seal.Gateway.ToolResultPreview

-- | Text mixing one- to four-byte characters, at most 60 of them.
newtype Mixed = Mixed Text deriving stock (Show)

instance Arbitrary Mixed where
  arbitrary = Mixed . T.pack <$> resize 60 (listOf (elements "ab\n\233\8364\128512"))

bytes :: Text -> Int
bytes = BS.length . TE.encodeUtf8

toolEntry :: Text -> [Text] -> Value
toolEntry eid parts = object
  [ "id" .= eid
  , "direction" .= ("request" :: Text)
  , "payload" .= object
      [ "messages" .=
          [ object
              [ "role" .= ("user" :: Text)
              , "content" .=
                  [ object ["type" .= ("text" :: Text), "text" .= ("see" :: Text)]
                  , object
                      [ "type" .= ("tool_result" :: Text)
                      , "tool_use_id" .= ("c1" :: Text)
                      , "content" .= [ object ["type" .= ("text" :: Text), "text" .= p] | p <- parts ]
                      ]
                  ]
              ]
          ]
      ]
  , "raw" .= ("the whole payload" :: Text)
  ]

field :: Text -> Value -> Maybe Value
field k = \case
  Object o -> KeyMap.lookup (Key.fromText k) o
  _ -> Nothing

-- | The parts of the entry's first tool result.
resultParts :: Value -> [Value]
resultParts e = case field "payload" e >>= field "messages" of
  Just (Array ms) -> concat
    [ V.toList ps
    | m <- V.toList ms
    , Just (Array bs) <- [field "content" m]
    , b <- V.toList bs
    , field "type" b == Just (String "tool_result")
    , Just (Array ps) <- [field "content" b]
    ]
  _ -> []

spec :: Spec
spec = describe "Seal.Gateway.ToolResultPreview" $ do
  it "the server lists previews among its features" $
    gatewayFeatures `shouldContain` ["previews"]

  it "a preview is a prefix of whole characters, at most the limit, and as long as fits" $
    property $ \(Mixed t) (NonNegative limit0) ->
      let limit = limit0 `mod` 40
          p = previewText limit t
          rest = T.drop (T.length p) t
      in T.isPrefixOf p t
           .&&. bytes p <= limit
           .&&. TE.decodeUtf8' (TE.encodeUtf8 p) === Right p
           .&&. (T.null rest || bytes p + bytes (T.take 1 rest) > limit)

  it "shortens a large tool-result part, says where to load the rest, and drops raw" $ do
    let big = T.replicate 100 "x"
        e = previewEntry 16 (toolEntry "57" ["small", big])
    case resultParts e of
      [small, short] -> do
        small `shouldBe` object ["type" .= ("text" :: Text), "text" .= ("small" :: Text)]
        field "text" short `shouldBe` Just (String (T.replicate 16 "x"))
        field "truncated" short `shouldBe` Just (Bool True)
        field "totalBytes" short `shouldBe` Just (A.toJSON (100 :: Int))
        field "ref" short `shouldBe` Just (object ["entryId" .= ("57" :: Text), "block" .= (0 :: Int), "part" .= (1 :: Int)])
      other -> expectationFailure ("unexpected parts: " <> show other)
    field "raw" e `shouldBe` Just (String "")

  it "leaves an entry with only small results as it was" $ do
    let e = toolEntry "3" ["small"]
    previewEntry 16 e `shouldBe` e
