{-# LANGUAGE OverloadedStrings #-}
-- | Tests for 'Seal.Channels.Chat.Frame' — the bounded line reader on
-- signal-cli's JSON-RPC pipe.
module Seal.Channels.Chat.FrameSpec (spec) where

import Data.ByteString qualified as BS
import System.IO (BufferMode (..), hClose, hSetBuffering)
import System.IO.Temp (withSystemTempFile)
import System.Process (CreateProcess (..), StdStream (..), createProcess, proc, waitForProcess)
import Test.Hspec (Spec, describe, it, shouldBe, shouldReturn, shouldSatisfy)

import Seal.Channels.Chat.Frame
  (FrameError (..), FrameReader, isFatalFrameError, newFrameReader, readFrame)

-- | The same, with an explicit small limit so over-limit behaviour is
-- reachable without allocating 32 MiB in a test.
withTinyPipe :: Int -> BS.ByteString -> (FrameReader -> IO a) -> IO a
withTinyPipe limit input act = withSystemTempFile "frame-src" $ \path h -> do
  hClose h
  BS.writeFile path input
  (_, mOut, _, ph) <- createProcess (proc "cat" [path])
    { std_out = CreatePipe, std_err = NoStream }
  case mOut of
    Nothing -> error "pipe creation failed"
    Just hOut -> do
      hSetBuffering hOut NoBuffering
      r <- newFrameReader limit hOut
      out <- act r
      hClose hOut
      _ <- waitForProcess ph
      pure out

spec :: Spec
spec = do
  describe "readFrame" $ do
    it "returns a frame without its trailing newline" $
      withTinyPipe 1024 "hello\n" $ \r ->
        readFrame r `shouldReturn` Right "hello"

    it "returns successive frames in order" $
      withTinyPipe 1024 "one\ntwo\nthree\n" $ \r -> do
        a <- readFrame r
        b <- readFrame r
        c <- readFrame r
        (a, b, c) `shouldBe` (Right "one", Right "two", Right "three")

    it "returns a final frame that has no trailing newline" $
      withTinyPipe 1024 "only" $ \r ->
        readFrame r `shouldReturn` Right "only"

    it "reports EOF once the stream is drained" $
      withTinyPipe 1024 "one\n" $ \r -> do
        _ <- readFrame r
        (isLeft <$> readFrame r) `shouldReturn` True

    it "returns a frame exactly at the limit" $
      withTinyPipe 5 "12345\n" $ \r ->
        readFrame r `shouldReturn` Right "12345"

    it "refuses a frame over the limit" $
      withTinyPipe 5 "123456\n" $ \r ->
        (isLeft <$> readFrame r) `shouldReturn` True

    it "reads the frame AFTER an over-limit one intact" $
      -- The point of discarding to the newline: the reader stays aligned.
      withTinyPipe 5 "123456789012\nok\n" $ \r -> do
        bad <- readFrame r
        good <- readFrame r
        bad `shouldSatisfy` isLeft
        good `shouldBe` Right "ok"

    it "keeps the tail of a chunk that follows a newline" $
      -- Two short frames arriving in one 64 KiB read must not lose the
      -- second. This is the carry state, and dropping it would silently
      -- swallow every message that shares a read with its predecessor.
      withTinyPipe 1024 "alpha\nbeta\n" $ \r -> do
        a <- readFrame r
        b <- readFrame r
        (a, b) `shouldBe` (Right "alpha", Right "beta")

    it "does not hang on an over-limit frame with no newline at EOF" $
      withTinyPipe 3 "abcdefghij" $ \r ->
        (isLeft <$> readFrame r) `shouldReturn` True

    it "reports an over-limit frame as non-fatal, EOF as fatal" $ do
      -- The demux reader must carry on past a frame it refused; only a
      -- closed pipe or a read error may stop it.
      isFatalFrameError (FrameOverLimit 5) `shouldBe` False
      isFatalFrameError FrameEof `shouldBe` True
      isFatalFrameError (FrameReadFailed "boom") `shouldBe` True

  where
    isLeft (Left _) = True
    isLeft _        = False
