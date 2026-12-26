{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
-- | Tests for 'readConvIndexed' — the index-preserving batched reader that
-- session search uses to report a hit's TRUE @conversation.jsonl@ line.
--
-- The property that matters is that a decoded line's reported index IS its
-- line number in the file, even when a neighbouring line is malformed or
-- blank. 'readConvLines' cannot do this: it 'mapMaybe's the decode, so a
-- dropped line silently shifts every later position by one. Search needs
-- the real position because that is the coordinate @get around_index@
-- accepts.
module Seal.Transcript.ConvIndexReadSpec (spec) where

import Data.Aeson qualified as A
import Data.Aeson (Value (..), object, (.=))
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Char8 qualified as BS8
import Data.Either (isLeft, isRight)
import Data.Maybe (mapMaybe)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Transcript.ConvIndex (ensureIndex, readConvIndexed)

-- | Write raw lines (each gets a trailing newline).
writeRaw :: FilePath -> [BS.ByteString] -> IO ()
writeRaw path lns = BS.writeFile path (BS.concat [ l <> BS8.pack "\n" | l <- lns ])

-- | A well-formed conversation line carrying a marker we can identify.
goodLine :: Int -> BS.ByteString
goodLine n = BL.toStrict $ A.encode (object
  [ "role" .= ("User" :: String)
  , "content" .= [ object [ "t" .= ("msg" :: String), "n" .= n ] ]
  ])

spec :: Spec
spec = describe "readConvIndexed" $ do

  it "returns each surviving line paired with its TRUE line index" $
    withSystemTempDirectory "convindexed" $ \tmp -> do
      let conv = tmp </> "conversation.jsonl"
          idx  = tmp </> "conversation.idx"
      -- line 0 good, line 1 MALFORMED, line 2 good
      writeRaw conv [ goodLine 0, "{\"role\":\"User\",\"content\":[" , goodLine 2 ]
      _ <- ensureIndex conv idx
      r <- readConvIndexed conv idx 0 3
      case r of
        Left e -> expectationFailure ("expected Right, got Left: " <> show e)
        Right pairs -> do
          map fst pairs `shouldBe` [0, 2]
          length pairs `shouldBe` 2

  it "does not shift indices across a blank line" $
    withSystemTempDirectory "convindexed" $ \tmp -> do
      let conv = tmp </> "conversation.jsonl"
          idx  = tmp </> "conversation.idx"
      -- line 0 good, line 1 BLANK, line 2 good
      writeRaw conv [ goodLine 0, BS.empty, goodLine 2 ]
      _ <- ensureIndex conv idx
      r <- readConvIndexed conv idx 0 3
      case r of
        Left e -> expectationFailure ("expected Right, got Left: " <> show e)
        Right pairs -> map fst pairs `shouldBe` [0, 2]

  it "returns an empty list for an empty range" $
    withSystemTempDirectory "convindexed" $ \tmp -> do
      let conv = tmp </> "conversation.jsonl"
          idx  = tmp </> "conversation.idx"
      writeRaw conv [ goodLine 0 ]
      _ <- ensureIndex conv idx
      r <- readConvIndexed conv idx 0 0
      r `shouldBe` Right []

  it "Left when the conversation file is missing" $
    withSystemTempDirectory "convindexed" $ \tmp -> do
      let conv = tmp </> "conversation.jsonl"
          idx  = tmp </> "conversation.idx"
      writeRaw conv [ goodLine 0 ]
      _ <- ensureIndex conv idx
      BS.writeFile conv BS.empty
      r <- readConvIndexed (tmp </> "nope.jsonl") idx 0 1
      isLeft r `shouldBe` True

  it "Left when the index file is missing" $
    withSystemTempDirectory "convindexed" $ \tmp -> do
      let conv = tmp </> "conversation.jsonl"
      writeRaw conv [ goodLine 0 ]
      r <- readConvIndexed conv (tmp </> "nope.idx") 0 1
      isLeft r `shouldBe` True

  it "clamps a range whose end exceeds the line count" $
    withSystemTempDirectory "convindexed" $ \tmp -> do
      let conv = tmp </> "conversation.jsonl"
          idx  = tmp </> "conversation.idx"
      writeRaw conv [ goodLine 0, goodLine 1 ]
      _ <- ensureIndex conv idx
      r <- readConvIndexed conv idx 0 99
      case r of
        Left e -> expectationFailure ("expected Right, got Left: " <> show e)
        Right pairs -> length pairs `shouldBe` 2

  it "a truncated final line does not disturb earlier indices" $
    withSystemTempDirectory "convindexed" $ \tmp -> do
      let conv = tmp </> "conversation.jsonl"
          idx  = tmp </> "conversation.idx"
      writeRaw conv [ goodLine 0, goodLine 1 ]
      _ <- ensureIndex conv idx
      -- Append a torn tail (no trailing newline, invalid JSON).
      BS.appendFile conv "{\"role\":"
      _ <- ensureIndex conv idx
      r <- readConvIndexed conv idx 0 3
      case r of
        Left e -> expectationFailure ("expected Right, got Left: " <> show e)
        Right pairs -> take 2 (map fst pairs) `shouldBe` [0, 1]

  it "reads a mid-file window with correct absolute indices" $
    withSystemTempDirectory "convindexed" $ \tmp -> do
      let conv = tmp </> "conversation.jsonl"
          idx  = tmp </> "conversation.idx"
      writeRaw conv [ goodLine n | n <- [0 .. 9] ]
      _ <- ensureIndex conv idx
      r <- readConvIndexed conv idx 4 7
      case r of
        Left e -> expectationFailure ("expected Right, got Left: " <> show e)
        Right pairs -> map fst pairs `shouldBe` [4, 5, 6]

  it "matches a whole-file decode for well-formed input" $
    withSystemTempDirectory "convindexed" $ \tmp -> do
      let conv = tmp </> "conversation.jsonl"
          idx  = tmp </> "conversation.idx"
          raw  = [ goodLine n | n <- [0 .. 5] ]
      writeRaw conv raw
      _ <- ensureIndex conv idx
      r <- readConvIndexed conv idx 0 6
      case r of
        Left e -> expectationFailure ("expected Right, got Left: " <> show e)
        Right pairs -> do
          let decoded = mapMaybe (A.decodeStrict' :: BS.ByteString -> Maybe Value)
                        raw
          map snd pairs `shouldBe` decoded
          isRight r `shouldBe` True
