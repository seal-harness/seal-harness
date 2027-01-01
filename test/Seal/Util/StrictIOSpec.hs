{-# LANGUAGE OverloadedStrings #-}
module Seal.Util.StrictIOSpec (spec) where

import Data.Aeson (Value (..), object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (mapMaybe)
import System.IO.Temp (withSystemTempDirectory)
import System.FilePath ((</>))
import Test.Hspec

import Seal.Util.StrictIO (streamDecodeLines, streamDecodeAfter)

encVal :: Value -> ByteString
encVal = BL.toStrict . A.encode

writeJsonl :: FilePath -> [Value] -> IO ()
writeJsonl path vals =
  BS.writeFile path (BS.concat (map (\v -> encVal v <> "\n") vals))

writeRawLines :: FilePath -> [ByteString] -> IO ()
writeRawLines path lines' =
  BS.writeFile path (BS.concat (map (<> "\n") lines'))

getInt :: Value -> Maybe Int
getInt (Object o) = case KeyMap.lookup (Key.fromString "i") o of
  Just (Number n) -> Just (round n)
  _ -> Nothing
getInt _ = Nothing

spec :: Spec
spec = describe "Seal.Util.StrictIO streaming" $ do

  describe "streamDecodeLines" $ do
    it "decodes all JSON lines from a file" $
      withSystemTempDirectory "seal-strictio" $ \dir -> do
        let path = dir </> "test.jsonl"
            vals = [ object ["i" .= (1 :: Int)]
                   , object ["i" .= (2 :: Int)]
                   , object ["i" .= (3 :: Int)]
                   ]
        writeJsonl path vals
        result <- streamDecodeLines path :: IO [Value]
        length result `shouldBe` 3
        result `shouldBe` vals

    it "skips empty lines" $
      withSystemTempDirectory "seal-strictio" $ \dir -> do
        let path = dir </> "test.jsonl"
        writeRawLines path
          [ encVal (object ["i" .= (1 :: Int)])
          , ""
          , encVal (object ["i" .= (2 :: Int)])
          , ""
          ]
        result <- streamDecodeLines path :: IO [Value]
        length result `shouldBe` 2

    it "handles file with no trailing newline" $
      withSystemTempDirectory "seal-strictio" $ \dir -> do
        let path = dir </> "test.jsonl"
            v1 = object ["i" .= (1 :: Int)]
            v2 = object ["i" .= (2 :: Int)]
        BS.writeFile path (encVal v1 <> "\n" <> encVal v2)
        result <- streamDecodeLines path :: IO [Value]
        length result `shouldBe` 2
        result `shouldBe` [v1, v2]

    it "returns empty list for empty file" $
      withSystemTempDirectory "seal-strictio" $ \dir -> do
        let path = dir </> "empty.jsonl"
        BS.writeFile path ""
        result <- streamDecodeLines path :: IO [Value]
        result `shouldBe` []

    it "drops unparseable lines silently" $
      withSystemTempDirectory "seal-strictio" $ \dir -> do
        let path = dir </> "test.jsonl"
        writeRawLines path
          [ encVal (object ["i" .= (1 :: Int)])
          , "not valid json{{"
          , encVal (object ["i" .= (2 :: Int)])
          ]
        result <- streamDecodeLines path :: IO [Value]
        length result `shouldBe` 2

  describe "streamDecodeAfter" $ do
    it "skips first K lines and decodes the rest" $
      withSystemTempDirectory "seal-strictio" $ \dir -> do
        let path = dir </> "test.jsonl"
            vals = [ object ["i" .= (1 :: Int)]
                   , object ["i" .= (2 :: Int)]
                   , object ["i" .= (3 :: Int)]
                   , object ["i" .= (4 :: Int)]
                   , object ["i" .= (5 :: Int)]
                   ]
        writeJsonl path vals
        result <- streamDecodeAfter 2 path :: IO [Value]
        length result `shouldBe` 3
        mapMaybe getInt result `shouldBe` [3, 4, 5]

    it "returns all lines when skip=0" $
      withSystemTempDirectory "seal-strictio" $ \dir -> do
        let path = dir </> "test.jsonl"
            vals = [ object ["i" .= (1 :: Int)]
                   , object ["i" .= (2 :: Int)]
                   ]
        writeJsonl path vals
        result <- streamDecodeAfter 0 path :: IO [Value]
        length result `shouldBe` 2

    it "returns empty when skip >= total lines" $
      withSystemTempDirectory "seal-strictio" $ \dir -> do
        let path = dir </> "test.jsonl"
            vals = [ object ["i" .= (1 :: Int)]
                   , object ["i" .= (2 :: Int)]
                   ]
        writeJsonl path vals
        result <- streamDecodeAfter 5 path :: IO [Value]
        result `shouldBe` []

    it "does not count empty lines toward skip count" $
      withSystemTempDirectory "seal-strictio" $ \dir -> do
        let path = dir </> "test.jsonl"
        writeRawLines path
          [ encVal (object ["i" .= (1 :: Int)])
          , ""
          , encVal (object ["i" .= (2 :: Int)])
          , ""
          , encVal (object ["i" .= (3 :: Int)])
          ]
        result <- streamDecodeAfter 1 path :: IO [Value]
        length result `shouldBe` 2

    it "handles skip=1 with no trailing newline on last line" $
      withSystemTempDirectory "seal-strictio" $ \dir -> do
        let path = dir </> "test.jsonl"
            v1 = object ["i" .= (1 :: Int)]
            v2 = object ["i" .= (2 :: Int)]
        BS.writeFile path (encVal v1 <> "\n" <> encVal v2)
        result <- streamDecodeAfter 1 path :: IO [Value]
        length result `shouldBe` 1
        result `shouldBe` [v2]

    it "handles empty file with skip > 0" $
      withSystemTempDirectory "seal-strictio" $ \dir -> do
        let path = dir </> "empty.jsonl"
        BS.writeFile path ""
        result <- streamDecodeAfter 3 path :: IO [Value]
        result `shouldBe` []

    it "drops unparseable lines in the decode phase" $
      withSystemTempDirectory "seal-strictio" $ \dir -> do
        let path = dir </> "test.jsonl"
        writeRawLines path
          [ encVal (object ["i" .= (1 :: Int)])
          , encVal (object ["i" .= (2 :: Int)])
          , "not valid json{{"
          , encVal (object ["i" .= (3 :: Int)])
          ]
        result <- streamDecodeAfter 1 path :: IO [Value]
        length result `shouldBe` 2