{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ToolResultPreviewSpec (spec) where

import Data.Aeson (Value (..), object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as BS
import Data.IORef (modifyIORef', newIORef, readIORef)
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

-- | Every slice from offset 0, following nextOffset.
allSlices :: Int -> Text -> Either Text [Slice]
allSlices limit t = go (0 :: Int) 0
  where
    go n off
      | n > 1000 = Left "did not end"
      | otherwise = do
          s <- slicePart off limit t
          case sliceNext s of
            Nothing -> Right [s]
            Just next -> (s :) <$> go (n + 1) next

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

  it "slices joined give back the original, each at most the limit unless one character is larger" $
    property $ \(Mixed t) (Positive limit0) ->
      let limit = 1 + limit0 `mod` 12
      in case allSlices limit t of
           Left e -> counterexample (T.unpack e) False
           Right ss ->
             T.concat (map sliceText ss) === t
               .&&. conjoin [ bytes (sliceText s) <= max limit 4 | s <- ss ]
               .&&. conjoin [ sliceTotal s === bytes t | s <- ss ]

  it "refuses an offset inside a character or past the end" $ do
    let t = "\233a" :: Text
    slicePart 1 10 t `shouldSatisfy` either (const True) (const False)
    slicePart 4 10 t `shouldSatisfy` either (const True) (const False)
    slicePart (-1) 10 t `shouldSatisfy` either (const True) (const False)
    fmap sliceText (slicePart 2 10 t) `shouldBe` Right "a"
    fmap sliceNext (slicePart 3 10 t) `shouldBe` Right Nothing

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
    toolResultText 0 1 (toolEntry "57" ["small", big]) `shouldBe` Just big

  it "reads a part once while the transcript stays the same, and again once it grew" $ do
    cache <- newPartCache
    count <- newIORef (0 :: Int)
    let readPart = modifyIORef' count (+ 1) >> pure (Just ("text" :: Text))
        key = PartKey "s1" "57" 0 0
    cachedPart cache (key 100) readPart `shouldReturn` Just "text"
    cachedPart cache (key 100) readPart `shouldReturn` Just "text"
    readIORef count `shouldReturn` 1
    cachedPart cache (key 200) readPart `shouldReturn` Just "text"
    readIORef count `shouldReturn` 2

  it "leaves an entry with only small results as it was" $ do
    let e = toolEntry "3" ["small"]
    previewEntry 16 e `shouldBe` e
