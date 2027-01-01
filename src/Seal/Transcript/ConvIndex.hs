{-# LANGUAGE OverloadedStrings #-}
module Seal.Transcript.ConvIndex
  ( readConvLines
  , readConvLinesRaw
  , readConvLinesWith
  , readConvIndexed
  , withConvIndex
  , ConvIndexHandles(..)
  , convLineCount
  , buildIndex
  , ensureIndex
  , writeIdxEntry
  , ConvIndexError(..)
  ) where

import Data.Aeson qualified as A
import Data.Bits ((.|.), shiftL)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Builder (toLazyByteString, word64LE)
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Word (Word64)
import System.Directory (doesFileExist, removeFile, renameFile)
import System.IO
  ( Handle, IOMode(..), SeekMode(..), hFileSize, hGetBuf
  , hSeek, withBinaryFile )
import System.Posix.IO
  ( OpenFileFlags(..), OpenMode(..), closeFd, defaultFileFlags
  , fdWriteBuf, openFd )
import System.Posix.Types (Fd, FileMode)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Marshal.Alloc (allocaBytes)
import Data.ByteString.Unsafe qualified as BSU

import Seal.Providers.Class (Message)

data ConvIndexError
  = IndexMissing
  | IndexStale
  | IndexCorrupt
  deriving stock (Eq, Show)

word64Size :: Int
word64Size = 8

readConvLines :: FilePath -> FilePath -> Int -> Int -> IO (Either Text [Message])
readConvLines convPath idxPath start end
  | start >= end = pure (Right [])
  | otherwise = do
      convExists <- doesFileExist convPath
      idxExists  <- doesFileExist idxPath
      if not convExists
        then pure (Left "conversation.jsonl not found")
        else if not idxExists
          then pure (Left "conversation.idx not found")
          else do
            lc <- convLineCount idxPath
            if lc <= 0 || start >= lc
              then pure (Right [])
              else do
                let end' = min end lc
                eOffsets <- readOffsets idxPath start end'
                case eOffsets of
                  Left e -> pure (Left e)
                  Right (offStart, offEnd) -> do
                    convSize <- withBinaryFile convPath ReadMode hFileSize
                    if offStart > offEnd || offEnd > fromIntegral (convSize :: Integer)
                      then pure (Left "index offset out of bounds")
                      else do
                        raw <- readByteRange convPath (fromIntegral offStart) (fromIntegral offEnd)
                        let lns = filter (not . BS.null) (BS.split 0x0a raw)
                            msgs = mapMaybe (A.decode . BL.fromStrict) lns
                        pure (Right msgs)

readConvLinesRaw :: FilePath -> FilePath -> Int -> Int -> IO (Either Text [A.Value])
readConvLinesRaw convPath idxPath start end
  | start >= end = pure (Right [])
  | otherwise = do
      convExists <- doesFileExist convPath
      idxExists  <- doesFileExist idxPath
      if not convExists
        then pure (Left "conversation.jsonl not found")
        else if not idxExists
          then pure (Left "conversation.idx not found")
          else do
            lc <- convLineCount idxPath
            if lc <= 0 || start >= lc
              then pure (Right [])
              else do
                let end' = min end lc
                eOffsets <- readOffsets idxPath start end'
                case eOffsets of
                  Left e -> pure (Left e)
                  Right (offStart, offEnd) -> do
                    convSize <- withBinaryFile convPath ReadMode hFileSize
                    if offStart > offEnd || offEnd > fromIntegral (convSize :: Integer)
                      then pure (Left "index offset out of bounds")
                      else do
                        raw <- readByteRange convPath (fromIntegral offStart) (fromIntegral offEnd)
                        let lns = filter (not . BS.null) (BS.split 0x0a raw)
                            vals = mapMaybe (A.decode . BL.fromStrict) lns
                        pure (Right vals)

readConvIndexed
  :: FilePath -> FilePath -> Int -> Int
  -> IO (Either Text [(Int, A.Value)])
readConvIndexed convPath idxPath start end
  | start >= end = pure (Right [])
  | otherwise = do
      convExists <- doesFileExist convPath
      idxExists  <- doesFileExist idxPath
      if not convExists
        then pure (Left "conversation.jsonl not found")
        else if not idxExists
          then pure (Left "conversation.idx not found")
          else do
            lc <- convLineCount idxPath
            if lc <= 0 || start >= lc
              then pure (Right [])
              else do
                let end' = min end lc
                eOffsets <- readOffsets idxPath start end'
                case eOffsets of
                  Left e -> pure (Left e)
                  Right (offStart, offEnd) -> do
                    convSize <- withBinaryFile convPath ReadMode hFileSize
                    let convSizeI = fromIntegral (convSize :: Integer)
                        endClamped = min offEnd convSizeI
                    if offStart > endClamped || offStart > convSizeI
                      then pure (Left "index offset out of bounds")
                      else do
                        raw <- readByteRangeExact convPath
                                 (fromIntegral offStart)
                                 (fromIntegral endClamped - fromIntegral offStart)
                        let lns = BS.split 0x0a raw
                            paired =
                              [ (start + i, l)
                              | (i, l) <- zip [0 ..] lns
                              , not (BS.null l)
                              ]
                            vals =
                              [ (n, v)
                              | (n, l) <- paired
                              , Just v <- [ A.decode (BL.fromStrict l) ]
                              ]
                        pure (Right vals)

readByteRangeExact :: FilePath -> Integer -> Integer -> IO BS.ByteString
readByteRangeExact path off len =
  withBinaryFile path ReadMode $ \h -> do
    _ <- hSeek h AbsoluteSeek off
    BS.hGet h (fromIntegral len)

data ConvIndexHandles = ConvIndexHandles
  { cihConv :: Handle
  , cihIdx  :: Handle
  }

withConvIndex :: FilePath -> FilePath -> (ConvIndexHandles -> IO a) -> IO a
withConvIndex convPath idxPath action =
  withBinaryFile convPath ReadMode $ \convH ->
    withBinaryFile idxPath ReadMode $ \idxH ->
      action (ConvIndexHandles convH idxH)

readConvLinesWith :: ConvIndexHandles -> Int -> Int -> Int -> IO (Either Text [Message])
readConvLinesWith hs lineCount start end
  | start >= end = pure (Right [])
  | lineCount <= 0 || start >= lineCount = pure (Right [])
  | otherwise = do
      let end' = min end lineCount
      offStart <- readWord64At (cihIdx hs) start
      offEnd   <- readWord64At (cihIdx hs) end'
      convSize <- hFileSize (cihConv hs)
      if offStart > offEnd || offEnd > fromIntegral (convSize :: Integer)
        then pure (Left "index offset out of bounds")
        else do
          let len = fromIntegral (offEnd - offStart) :: Int
          hSeek (cihConv hs) AbsoluteSeek (fromIntegral offStart)
          allocaBytes len $ \ptr -> do
            _ <- hGetBuf (cihConv hs) ptr len
            bs <- BS.packCStringLen (castPtr ptr, len)
            let lns = filter (not . BS.null) (BS.split 0x0a bs)
                msgs = mapMaybe (A.decode . BL.fromStrict) lns
            pure (Right msgs)

readOffsets :: FilePath -> Int -> Int -> IO (Either Text (Word64, Word64))
readOffsets idxPath start end =
  withBinaryFile idxPath ReadMode $ \h -> do
    offStart <- readWord64At h start
    offEnd   <- readWord64At h end
    pure (Right (offStart, offEnd))

readWord64At :: Handle -> Int -> IO Word64
readWord64At h lineIdx = do
  hSeek h AbsoluteSeek (fromIntegral (lineIdx * word64Size))
  allocaBytes word64Size $ \ptr -> do
    _ <- hGetBuf h ptr word64Size
    bs <- BS.packCStringLen (castPtr ptr, word64Size)
    pure (decodeWord64LE bs)

readByteRange :: FilePath -> Int -> Int -> IO BS.ByteString
readByteRange path startOff endOff =
  withBinaryFile path ReadMode $ \h -> do
    hSeek h AbsoluteSeek (fromIntegral startOff)
    let len = endOff - startOff
    allocaBytes len $ \ptr -> do
      _ <- hGetBuf h ptr len
      BS.packCStringLen (castPtr ptr, len)

decodeWord64LE :: BS.ByteString -> Word64
decodeWord64LE bs =
  let w0 = fromIntegral (BS.index bs 0)
      w1 = fromIntegral (BS.index bs 1)
      w2 = fromIntegral (BS.index bs 2)
      w3 = fromIntegral (BS.index bs 3)
      w4 = fromIntegral (BS.index bs 4)
      w5 = fromIntegral (BS.index bs 5)
      w6 = fromIntegral (BS.index bs 6)
      w7 = fromIntegral (BS.index bs 7)
  in w0 .|. (w1 `shiftL` 8) .|. (w2 `shiftL` 16) .|. (w3 `shiftL` 24)
   .|. (w4 `shiftL` 32) .|. (w5 `shiftL` 40) .|. (w6 `shiftL` 48) .|. (w7 `shiftL` 56)

convLineCount :: FilePath -> IO Int
convLineCount idxPath = do
  exists <- doesFileExist idxPath
  if not exists
    then pure 0
    else do
      size <- fromIntegral <$> withBinaryFile idxPath ReadMode hFileSize
      let entryCount = size `div` word64Size
      pure (max 0 (entryCount - 1))

buildIndex :: FilePath -> FilePath -> IO (Either Text ())
buildIndex convPath idxPath = do
  convExists <- doesFileExist convPath
  if not convExists
    then pure (Left "conversation.jsonl not found")
    else do
      offsets <- scanLineOffsets convPath
      let tmpPath = idxPath <> ".tmp"
      writeIndexFile tmpPath offsets
      renameFile tmpPath idxPath
      pure (Right ())

scanLineOffsets :: FilePath -> IO [Word64]
scanLineOffsets path = do
  withBinaryFile path ReadMode $ \h -> do
    size <- hFileSize h
    let fileSize = fromIntegral size :: Word64
    scan h 0 [0] fileSize
  where
    chunkSize :: Int
    chunkSize = 65536
    scan h offset acc fileSize = do
      allocaBytes chunkSize $ \ptr -> do
        n <- hGetBuf h ptr chunkSize
        if n == 0
          then pure (reverse (finalizeIdx fileSize acc))
          else do
            bs <- BS.packCStringLen (castPtr ptr, n)
            let nlIdxs = BS.elemIndices 10 bs
                lineStarts = map (\i -> offset + fromIntegral i + 1) nlIdxs
                newOffset = offset + fromIntegral n
            scan h newOffset (reverse lineStarts ++ acc) fileSize

finalizeIdx :: Word64 -> [Word64] -> [Word64]
finalizeIdx fileSize acc = case acc of
  (lastOff : _) | lastOff == fileSize -> acc
  _ -> fileSize : acc

writeIndexFile :: FilePath -> [Word64] -> IO ()
writeIndexFile path offsets = do
  let flags = defaultFileFlags { append = False, creat = Just (0o600 :: FileMode) }
  fd <- openFd path WriteOnly flags
  mapM_ (writeIdxEntry fd) offsets
  closeFd fd

data IndexStatus
  = IndexCurrent
  | IndexBehind
  deriving stock (Eq, Show)

ensureIndex :: FilePath -> FilePath -> IO (Either ConvIndexError ())
ensureIndex convPath idxPath = do
  convExists <- doesFileExist convPath
  idxExists  <- doesFileExist idxPath
  if not convExists
    then
      if idxExists
        then do removeFile idxPath; pure (Right ())
        else pure (Right ())
    else if not idxExists
      then buildIndex convPath idxPath >>= \case
        Left _ -> pure (Left IndexCorrupt)
        Right _ -> pure (Right ())
      else do
        eValid <- validateIndex convPath idxPath
        case eValid of
          Left _ -> pure (Left IndexCorrupt)
          Right IndexBehind -> do
            eRecover <- recoverTail convPath idxPath
            case eRecover of
              Left _ -> pure (Left IndexCorrupt)
              Right _ -> pure (Right ())
          Right IndexCurrent -> pure (Right ())

validateIndex :: FilePath -> FilePath -> IO (Either ConvIndexError IndexStatus)
validateIndex convPath idxPath = do
  idxSize <- withBinaryFile idxPath ReadMode hFileSize
  let entryCount = fromIntegral idxSize `div` word64Size
  if entryCount <= 1
    then pure (Left IndexCorrupt)
    else do
      (firstOff, midOff, lastOff) <- withBinaryFile idxPath ReadMode $ \h -> do
        f <- readWord64At h 0
        m <- readWord64At h (entryCount `div` 2)
        l <- readWord64At h (entryCount - 1)
        pure (f, m, l)
      convSize <- withBinaryFile convPath ReadMode hFileSize
      let corrupt = firstOff /= 0
                 || not (firstOff < midOff && midOff <= lastOff)
                 || fromIntegral lastOff > convSize
      if corrupt
        then pure (Left IndexCorrupt)
        else if fromIntegral lastOff < convSize
          then pure (Right IndexBehind)
          else pure (Right IndexCurrent)

readAllOffsets :: FilePath -> IO [Word64]
readAllOffsets idxPath =
  withBinaryFile idxPath ReadMode $ \h -> do
    size <- hFileSize h
    let count = fromIntegral size `div` word64Size
    if count == 0
      then pure []
      else do
        hSeek h AbsoluteSeek 0
        readNWord64s h count

readNWord64s :: Handle -> Int -> IO [Word64]
readNWord64s h count = go 0 []
  where
    go i acc
      | i >= count = pure (reverse acc)
      | otherwise = do
          w <- readWord64At h i
          go (i + 1) (w : acc)

recoverTail :: FilePath -> FilePath -> IO (Either Text ())
recoverTail convPath idxPath = do
  offsets <- readAllOffsets idxPath
  case reverse offsets of
    [] -> pure (Left "cannot recover: index is empty")
    (lastOffW : _) -> do
      let lastOff = fromIntegral lastOffW :: Int
      convSize <- fromIntegral <$> withBinaryFile convPath ReadMode hFileSize
      let tailBytes = convSize - lastOff
      if tailBytes <= 0
        then pure (Right ())
        else do
          raw <- readByteRange convPath lastOff convSize
          let lns = BS.split 0x0a raw
              chunks = if not (null lns) && BS.null (last lns) then init lns else lns
              relOffsets = scanl (\off chunk -> off + fromIntegral (BS.length chunk) + 1) (fromIntegral lastOff) chunks
              newOffsets = drop 1 relOffsets
          let flags = defaultFileFlags { append = True, creat = Just (0o600 :: FileMode) }
          fd <- openFd idxPath WriteOnly flags
          mapM_ (writeIdxEntry fd) newOffsets
          closeFd fd
          pure (Right ())

writeIdxEntry :: Fd -> Word64 -> IO ()
writeIdxEntry fd w =
  let bs = BL.toStrict (toLazyByteString (word64LE w))
  in BSU.unsafeUseAsCStringLen bs $ \(ptr, len) ->
       writeBuf fd (castPtr ptr) len

writeBuf :: Fd -> Ptr a -> Int -> IO ()
writeBuf fd ptr len = go 0
  where
    go written
      | written >= len = pure ()
      | otherwise = do
          n <- fromIntegral <$> fdWriteBuf fd (plusPtr ptr written) (fromIntegral (len - written))
          go (written + n)
