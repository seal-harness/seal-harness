{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Chat.Frame
  ( maxFrameBytes
  , FrameReader
  , newFrameReader
  , readFrame
  , FrameError (..)
  , isFatalFrameError
  ) where

import Control.Exception (IOException, try)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Text (Text)
import Data.Text qualified as T
import System.IO (Handle)

maxFrameBytes :: Int
maxFrameBytes = 32 * 1024 * 1024

data FrameReader = FrameReader
  { _frHandle :: !Handle
  , _frCarry  :: !(IORef ByteString)
  , _frLimit  :: !Int
  }

newFrameReader :: Int -> Handle -> IO FrameReader
newFrameReader limit h = FrameReader h <$> newIORef BS.empty <*> pure limit

data FrameError
  = FrameOverLimit !Int
  | FrameEof
  | FrameReadFailed !Text
  deriving stock (Eq, Show)

isFatalFrameError :: FrameError -> Bool
isFatalFrameError (FrameOverLimit _) = False
isFatalFrameError FrameEof = True
isFatalFrameError (FrameReadFailed _) = True

readFrame :: FrameReader -> IO (Either FrameError ByteString)
readFrame (FrameReader h carryRef limit) = fill
  where
    chunkSize = 64 * 1024

    fill = do
      buf <- readIORef carryRef
      case BS.elemIndex 10 buf of
        Just i -> do
          let frame = BS.take i buf
              rest  = BS.drop (i + 1) buf
          writeIORef carryRef rest
          if BS.length frame > limit
            then pure (Left (FrameOverLimit limit))
            else pure (Right frame)
        Nothing
          | BS.length buf > limit -> discardOverlong buf
          | otherwise -> do
              eChunk <- try @IOException (BS.hGetSome h chunkSize)
              case eChunk of
                Left err -> pure (Left (FrameReadFailed (T.pack (show err))))
                Right chunk
                  | BS.null chunk -> do
                      writeIORef carryRef BS.empty
                      if BS.null buf
                        then pure (Left FrameEof)
                        else if BS.length buf > limit
                               then pure (Left (FrameOverLimit limit))
                               else pure (Right buf)
                  | otherwise -> writeIORef carryRef (buf <> chunk) >> fill

    discardOverlong buf = case BS.elemIndex 10 buf of
      Just i -> writeIORef carryRef (BS.drop (i + 1) buf)
             >> pure (Left (FrameOverLimit limit))
      Nothing -> do
        writeIORef carryRef BS.empty
        swallow

    swallow = do
      eChunk <- try @IOException (BS.hGetSome h chunkSize)
      case eChunk of
        Left _ -> pure (Left (FrameOverLimit limit))
        Right chunk
          | BS.null chunk -> pure (Left (FrameOverLimit limit))
          | otherwise -> case BS.elemIndex 10 chunk of
              Nothing -> swallow
              Just i -> do
                writeIORef carryRef (BS.drop (i + 1) chunk)
                pure (Left (FrameOverLimit limit))
