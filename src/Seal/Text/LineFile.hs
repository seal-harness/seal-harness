{-# LANGUAGE OverloadedStrings #-}
module Seal.Text.LineFile
  ( LineWindow (..)
  , maxReadChars
  , windowLines
  , readLineWindow
  , readLineWindowFile
  , renderWindow
  , maxScanBytes
  ) where

import Control.Monad (when)
import Data.ByteString qualified as BS
import Data.IORef
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.IO (Handle, IOMode (ReadMode), SeekMode (AbsoluteSeek), hSeek, withFile)

import Seal.Core.Paging
  (PageParams, Page (..), clamp, paginate, windowSize)
import Seal.Security.Path (SafePath, getSafePath)

data LineWindow = LineWindow
  { lwLines     :: ![Text]
  , lwStart     :: !Int
  , lwEnd       :: !Int
  , lwTotal     :: !Int
  , lwHasMore   :: !Bool
  , lwTruncated :: !Bool
  } deriving stock (Eq, Show)

windowLines :: PageParams -> Int -> Maybe Int -> [Text] -> LineWindow
windowLines params offset mLimit ls =
  let Page items off total hasMore = paginate params offset mLimit ls
  in LineWindow
       { lwLines     = items
       , lwStart     = off
       , lwEnd       = off + length items
       , lwTotal     = total
       , lwHasMore   = hasMore
       , lwTruncated = False
       }

maxReadChars :: Int
maxReadChars = 100000

-- bound). Used by callers that do not have an operator-configured ceiling;
-- 'FILE_READ' resolves the ceiling from the @[retrieval]@ config section (via
-- 'Seal.Config.File.retrievalMaxScanBytes') and passes it in, so this default
-- only applies to bare reuse (e.g. tests, future CRUD) that wants the same
-- out-of-the-box bound.
maxScanBytes :: Int
maxScanBytes = 131072

readLineWindow :: PageParams -> Int -> Maybe Int -> Int -> SafePath -> IO LineWindow
readLineWindow params offset mLimit scanBytes safe =
  readLineWindowFile params offset mLimit scanBytes (getSafePath safe)

readLineWindowFile :: PageParams -> Int -> Maybe Int -> Int -> FilePath -> IO LineWindow
readLineWindowFile params offset mLimit scanBytes path =
  withFile path ReadMode $ \h -> do
    (total, truncated) <- countLines h scanBytes
    hSeek h AbsoluteSeek 0
    let size  = windowSize params total mLimit
        start = clamp 0 total offset
    win <- windowPass h start size scanBytes truncated
    pure LineWindow
      { lwLines     = win
      , lwStart     = start
      , lwEnd       = start + length win
      , lwTotal     = total
      , lwHasMore   = start + length win < total || truncated
      , lwTruncated = truncated
      }

countLines :: Handle -> Int -> IO (Int, Bool)
countLines h scanBytes = do
  bytesRef <- newIORef (0 :: Int)
  countRef <- newIORef (0 :: Int)
  resRef   <- newIORef BS.empty
  let go = do
        bytes <- readIORef bytesRef
        if bytes >= scanBytes
          then pure True
          else do
            chunk <- BS.hGet h 4096
            if BS.null chunk
              then do
                res <- readIORef resRef
                if BS.null res
                  then pure False
                  else do modifyIORef' countRef (+ 1); pure False
              else do
                let remaining = scanBytes - bytes
                    chunk'    = if BS.length chunk <= remaining
                                  then chunk
                                  else BS.take remaining chunk
                    clipped   = BS.length chunk' < BS.length chunk
                modifyIORef' bytesRef (+ BS.length chunk')
                res0 <- readIORef resRef
                let (ls, newRes) = splitLines (res0 <> chunk')
                writeIORef resRef newRes
                modifyIORef' countRef (+ length ls)
                if clipped
                  then pure True
                  else go
  truncated <- go
  count <- readIORef countRef
  pure (count, truncated)

windowPass :: Handle -> Int -> Int -> Int -> Bool -> IO [Text]
windowPass h start size scanBytes truncated
  | size <= 0 = pure []
  | otherwise = do
      bytesRef    <- newIORef (0 :: Int)
      curRef      <- newIORef BS.empty
      skippedRef  <- newIORef (0 :: Int)
      takenRef    <- newIORef (0 :: Int)
      winRef      <- newIORef ([] :: [Text])
      let stop = do taken <- readIORef takenRef; pure (taken >= size)
          processChunk chunk = do
            cur0 <- readIORef curRef
            let (completeLines, residual) = splitLines (cur0 <> chunk)
            writeIORef curRef residual
            mapM_ emitLine completeLines
          emitLine lbs = do
            skipped <- readIORef skippedRef
            taken   <- readIORef takenRef
            if skipped < start
              then modifyIORef' skippedRef (+ 1)
              else if taken < size
                     then do modifyIORef' winRef (TE.decodeUtf8Lenient lbs :)
                             modifyIORef' takenRef (+ 1)
                     else modifyIORef' skippedRef (+ 1)
          go = do
            done <- stop
            if done
              then pure ()
              else do
                bytes <- readIORef bytesRef
                if bytes >= scanBytes
                  then pure ()
                  else do
                    chunk <- BS.hGet h 4096
                    if BS.null chunk
                      then pure ()
                      else do
                        let remaining = scanBytes - bytes
                            chunk'    = if BS.length chunk <= remaining
                                          then chunk
                                          else BS.take remaining chunk
                        modifyIORef' bytesRef (+ BS.length chunk')
                        processChunk chunk'
                        go
      go
      cur     <- readIORef curRef
      taken   <- readIORef takenRef
      skipped <- readIORef skippedRef
      when (not truncated && taken < size && not (BS.null cur) && skipped >= start)
        (modifyIORef' winRef (TE.decodeUtf8Lenient cur :))
      reverse <$> readIORef winRef

splitLines :: BS.ByteString -> ([BS.ByteString], BS.ByteString)
splitLines s
  | BS.null s = ([], BS.empty)
  | otherwise =
      case BS.elemIndex 0x0A s of
        Nothing -> ([], s)
        Just i  ->
          let line = BS.take i s
              rest = BS.drop (i + 1) s
              (ls, residual) = splitLines rest
          in (line : ls, residual)

renderWindow :: LineWindow -> Text
renderWindow lw =
  let body   = T.intercalate "\n" (lwLines lw)
      footer = renderFooter lw
  in if T.null body then footer else body <> "\n\n" <> footer

renderFooter :: LineWindow -> Text
renderFooter lw =
  let n     = lwTotal lw
      s     = lwStart lw
      e     = lwEnd lw
      trunc = lwTruncated lw
  in
    if n == 0 && trunc
      then "[no line break within the scan limit; file may be a single long line or non-line-oriented]"
    else if n == 0
      then "[empty file (0 lines)]"
    else if s == e
      then if trunc
             then "[offset " <> tshow s <> " reached the scan limit (" <> tshow n <> "+ lines counted so far); read with offset=0 to restart]"
             else "[offset " <> tshow s <> " is past end of file (" <> tshow n <> " lines); read with offset=0 to start over]"
    else if trunc
      then "[lines " <> tshow (s + 1) <> "-" <> tshow e <> " of >=" <> tshow n <> " (file exceeds scan limit; more may exist) - read with offset=" <> tshow e <> " for the next window]"
    else if e < n
      then "[lines " <> tshow (s + 1) <> "-" <> tshow e <> " of " <> tshow n <> "; " <> tshow (n - e) <> " more - read with offset=" <> tshow e <> " for the next window]"
    else
      "[lines " <> tshow (s + 1) <> "-" <> tshow e <> " of " <> tshow n <> " (end of file)]"

tshow :: Int -> Text
tshow = T.pack . show
