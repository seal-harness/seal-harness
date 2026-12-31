{-# LANGUAGE OverloadedStrings #-}
-- | Bounded frame reading for signal-cli's JSON-RPC pipe.
--
-- signal-cli answers @getAttachment@ with @{data: <base64>}@ — a 20 MiB file
-- is ~28 MiB of base64 on the same pipe that carries every inbound message and
-- every RPC response. 'System.IO.hGetLine' buffers to the newline and returns a
-- 'String', so a hostile or malformed value is already ~300-450 MB of GHC heap
-- by the time any parser could reject it. The ceiling therefore has to live in
-- the reader, in bytes, before a line becomes a 'String'.
--
-- A frame over the limit is DISCARDED to its next newline and reported as
-- 'Left'. The reader then carries on with the following frame: this pipe is the
-- only source of both inbound messages and RPC responses, so one bad frame must
-- not kill the channel.
--
-- The reader is a small mutable value rather than a bare @Handle -> IO@
-- function because reads arrive in chunks, and a chunk routinely contains the
-- end of one frame and the start of the next. The bytes after a newline are
-- carried forward to the next call rather than dropped.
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

-- | The largest frame the reader will hold: 32 MiB.
--
-- Covers a 20 MiB attachment as base64 (4/3 x 20971520 = 27.96 MiB) plus the
-- JSON-RPC envelope. Deliberately below the upload route's 200 MiB ceiling:
-- this is the transport budget for one line on the demux pipe, not the store
-- budget for a file. An operator who raises @maxFileMb@ past ~24 MB gets a
-- reported fetch failure rather than a reader that can be made to allocate
-- arbitrarily.
maxFrameBytes :: Int
maxFrameBytes = 32 * 1024 * 1024

-- | A line reader that carries the tail of one chunk into the next frame.
data FrameReader = FrameReader
  { _frHandle :: !Handle
  , _frCarry  :: !(IORef ByteString)
    -- ^ Bytes read but not yet returned: either the start of the next frame,
    -- or (after an over-limit frame) the remainder of the one we discarded.
  , _frLimit  :: !Int
  }

-- | A reader over @h@ that refuses a frame longer than @limit@ bytes.
newFrameReader :: Int -> Handle -> IO FrameReader
newFrameReader limit h = FrameReader h <$> newIORef BS.empty <*> pure limit

-- | Why a frame could not be returned.
--
-- The distinction matters to the caller. An over-limit frame is discarded and
-- the pipe is still usable, so the reader must carry on with the next frame. A
-- closed pipe or a read error is the end, and the reader must stop.
data FrameError
  = FrameOverLimit !Int
    -- ^ The frame passed the limit. Its remainder has already been discarded,
    -- so the next 'readFrame' starts on a fresh frame.
  | FrameEof
  | FrameReadFailed !Text
  deriving stock (Eq, Show)

-- | 'True' when the caller should stop reading. An over-limit frame is not
-- fatal — discarding it rather than trusting it is the whole point.
isFatalFrameError :: FrameError -> Bool
isFatalFrameError (FrameOverLimit _) = False
isFatalFrameError FrameEof = True
isFatalFrameError (FrameReadFailed _) = True

-- | One frame, without its trailing newline.
--
-- Over-limit, EOF and read failure are distinguished ('FrameError') because an
-- over-limit frame is recoverable: it is discarded to its next newline and the
-- following frame is read normally.
readFrame :: FrameReader -> IO (Either FrameError ByteString)
readFrame (FrameReader h carryRef limit) = fill
  where
    chunkSize = 64 * 1024

    -- Fill the carry until it holds a newline, or EOF, or provably exceeds
    -- the limit. Every exit from here either returns a frame or leaves the
    -- carry positioned at the start of the NEXT frame.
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
                      -- EOF. A final frame with no newline is still a frame.
                      writeIORef carryRef BS.empty
                      if BS.null buf
                        then pure (Left FrameEof)
                        else if BS.length buf > limit
                               then pure (Left (FrameOverLimit limit))
                               else pure (Right buf)
                  | otherwise -> writeIORef carryRef (buf <> chunk) >> fill

    -- The frame is already known to be too long. Throw bytes away up to and
    -- including the next newline, keeping whatever follows it as the start of
    -- the next frame, and report the excess.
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
