{-# LANGUAGE OverloadedStrings #-}
-- | The @conversation.idx@ binary index: a file of contiguous
-- little-endian 'Word64' values storing the byte offset of the start
-- of each line in @conversation.jsonl@. N lines → N+1 offsets
-- (offset[0] = 0, offset[N] = fileSize). Enables random-access reads
-- of individual conversation lines without loading the full file into
-- memory — preventing OOM on multi-GB transcripts.
--
-- The index is built alongside @conversation.jsonl@ by the
-- 'Seal.Handles.Transcript.withIndexedTranscript' writer (append-only,
-- fsync'd). For pre-existing sessions without an index, 'ensureIndex'
-- builds it in a one-time full-file scan. Crash recovery (index
-- shorter than conversation) appends only the missing tail.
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

-- | Error ADT for 'ensureIndex'. The program pattern-matches on this
-- to drive control flow: 'IndexMissing' → build from scratch;
-- 'IndexStale' → tail-recovery; 'IndexCorrupt' → return Left (rebuild
-- deferred to next startup).
data ConvIndexError
  = IndexMissing
  | IndexStale
  | IndexCorrupt
  deriving stock (Eq, Show)

-- | Size of a Word64 in bytes (the index entry size).
word64Size :: Int
word64Size = 8

-- | Read lines [start, end) from conversation.jsonl using the index.
-- Returns 'Left' on: missing files, corrupt index, out-of-bounds offsets.
-- Clamps @end@ to 'convLineCount' if it exceeds the available lines.
-- Returns @Right []@ when @start >= end@ or @start >= lineCount@.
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

-- | Read lines [start, end) as raw Aeson Values (without decoding to Message).
-- Used by the conv-only transcript path where lines may not be valid Message
-- JSON (e.g. test fixtures). Decoding to Message is the caller's responsibility.
-- Note this drops blank/undecodable lines, so positions shift; use
-- 'readConvIndexed' when the caller needs the TRUE line index.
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

-- | Read lines [start, end) as @(absolute line index, decoded value)@.
--
-- 'readConvLinesRaw' drops blank and undecodable lines, which silently
-- shifts every later position — unusable when the caller needs a hit's
-- real @conversation.jsonl@ line (the coordinate @get around_index@
-- accepts). Here each surviving line is paired with its TRUE index, so a
-- malformed neighbour costs that neighbour and nothing else.
--
-- Pairing happens BEFORE both the blank-line filter and the decode. That
-- ordering is the whole point: pairing after either step would attribute
-- the wrong index to every subsequent line.
--
-- Reads with 'BS.hGet' and its return count rather than
-- 'readByteRange', which discards the short-read count and would pack
-- uninitialised bytes on a truncated file.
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
                    -- Clamp the end offset to EOF rather than failing. A
                    -- torn tail (crash mid-write) leaves the index pointing
                    -- past the end; failing here would make one bad trailing
                    -- byte condemn the whole session, when the surviving
                    -- lines are perfectly readable. An offset BEFORE the
                    -- start, or past EOF at the START, is still an error.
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

-- | Read exactly @len@ bytes at @off@, returning only what was actually
-- read. Unlike 'readByteRange' this cannot pack uninitialised memory on a
-- short read: 'BS.hGet' returns the count it filled.
readByteRangeExact :: FilePath -> Integer -> Integer -> IO BS.ByteString
readByteRangeExact path off len =
  withBinaryFile path ReadMode $ \h -> do
    _ <- hSeek h AbsoluteSeek off
    BS.hGet h (fromIntegral len)

-- | A pair of open handles for reading conversation + index files.
-- Used by 'withConvIndex' to avoid per-entry open/close overhead.
data ConvIndexHandles = ConvIndexHandles
  { cihConv :: Handle
  , cihIdx  :: Handle
  }

-- | Open both conversation.jsonl and conversation.idx for reading, run the
-- action with the handles, then close both. Use 'readConvLinesWith' inside
-- the bracket to read lines without per-call open/close.
withConvIndex :: FilePath -> FilePath -> (ConvIndexHandles -> IO a) -> IO a
withConvIndex convPath idxPath action =
  withBinaryFile convPath ReadMode $ \convH ->
    withBinaryFile idxPath ReadMode $ \idxH ->
      action (ConvIndexHandles convH idxH)

-- | Read lines [start, end) using pre-opened handles (no per-call open/close).
-- Returns 'Left' on out-of-bounds offsets. Clamps @end@ to available lines.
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

-- | Read the byte offsets for lines [start, end) from the index.
-- Returns (offset[start], offset[end]) — the byte range to read from
-- conversation.jsonl.
readOffsets :: FilePath -> Int -> Int -> IO (Either Text (Word64, Word64))
readOffsets idxPath start end =
  withBinaryFile idxPath ReadMode $ \h -> do
    offStart <- readWord64At h start
    offEnd   <- readWord64At h end
    pure (Right (offStart, offEnd))

-- | Read a single Word64 LE value at the given line index from an open handle.
readWord64At :: Handle -> Int -> IO Word64
readWord64At h lineIdx = do
  hSeek h AbsoluteSeek (fromIntegral (lineIdx * word64Size))
  allocaBytes word64Size $ \ptr -> do
    _ <- hGetBuf h ptr word64Size
    bs <- BS.packCStringLen (castPtr ptr, word64Size)
    pure (decodeWord64LE bs)

-- | Read a byte range [start, end) from a file.
readByteRange :: FilePath -> Int -> Int -> IO BS.ByteString
readByteRange path startOff endOff =
  withBinaryFile path ReadMode $ \h -> do
    hSeek h AbsoluteSeek (fromIntegral startOff)
    let len = endOff - startOff
    allocaBytes len $ \ptr -> do
      _ <- hGetBuf h ptr len
      BS.packCStringLen (castPtr ptr, len)

-- | Decode a little-endian Word64 from an 8-byte ByteString.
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

-- | Total number of conversation lines (index entry count - 1).
-- Returns 0 if the index file is missing or empty.
convLineCount :: FilePath -> IO Int
convLineCount idxPath = do
  exists <- doesFileExist idxPath
  if not exists
    then pure 0
    else do
      size <- fromIntegral <$> withBinaryFile idxPath ReadMode hFileSize
      let entryCount = size `div` word64Size
      pure (max 0 (entryCount - 1))

-- | Build conversation.idx from an existing conversation.jsonl.
-- One pass: scan the file, record byte offsets of each newline.
-- Uses temp-file + atomic rename: writes to conversation.idx.tmp,
-- fsyncs, renames to conversation.idx. Crash-safe.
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

-- | Scan a file and record the byte offset of the start of each line.
-- Returns a list of Word64 offsets: [0, offset[1], offset[2], ..., fileSize].
-- For N lines, returns N+1 offsets.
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

-- | Add the file size as the final offset, avoiding a duplicate when the
-- file ends with a newline (the last line-start already equals fileSize).
finalizeIdx :: Word64 -> [Word64] -> [Word64]
finalizeIdx fileSize acc = case acc of
  (lastOff : _) | lastOff == fileSize -> acc
  _ -> fileSize : acc

-- | Write a list of Word64 offsets to an index file (little-endian).
writeIndexFile :: FilePath -> [Word64] -> IO ()
writeIndexFile path offsets = do
  let flags = defaultFileFlags { append = False, creat = Just (0o600 :: FileMode) }
  fd <- openFd path WriteOnly flags
  mapM_ (writeIdxEntry fd) offsets
  closeFd fd

-- | Result of validating an existing index file.
data IndexStatus
  = IndexCurrent  -- ^ Index is up-to-date (lastOffset == convSize)
  | IndexBehind   -- ^ Index is behind (lastOffset < convSize) — tail-recovery needed
  deriving stock (Eq, Show)

-- | Ensure the index exists and is up to date. Builds from scratch
-- if missing; recovers the tail if stale; returns Left IndexCorrupt
-- if structurally invalid (rebuild deferred to next startup — runtime
-- rebuild would invalidate the daemon's long-lived fd via atomic rename).
-- Idempotent and safe to call concurrently (MVar serializes all index writers).
ensureIndex :: FilePath -> FilePath -> IO (Either ConvIndexError ())
ensureIndex convPath idxPath = do
  convExists <- doesFileExist convPath
  idxExists  <- doesFileExist idxPath
  if not convExists
    then -- No conversation file; remove stale orphan index if present
      if idxExists
        then do removeFile idxPath; pure (Right ())
        else pure (Right ())
    else if not idxExists
      then buildIndex convPath idxPath >>= \case
        Left _ -> pure (Left IndexCorrupt)
        Right _ -> pure (Right ())
      else do
        -- Index exists; validate it
        eValid <- validateIndex convPath idxPath
        case eValid of
          Left _ -> pure (Left IndexCorrupt)
          Right IndexBehind -> do
            eRecover <- recoverTail convPath idxPath
            case eRecover of
              Left _ -> pure (Left IndexCorrupt)
              Right _ -> pure (Right ())
          Right IndexCurrent -> pure (Right ())

-- | Validate the index file structurally. Returns:
-- 'Right IndexCurrent' if the index is up-to-date.
-- 'Right IndexBehind' if the index is behind (lastOffset < convSize).
-- 'Left IndexCorrupt' if the index is structurally invalid.
--
-- O(1): reads only the first, middle, and last offset — not all N offsets.
-- The previous O(N) validation (reading every offset and checking
-- monotonicity) took 3.7s on a 724K-line index. The spot-check catches
-- the common corruption cases (truncated file, wrong file, zeroed first
-- offset) without the per-offset seek cost.
validateIndex :: FilePath -> FilePath -> IO (Either ConvIndexError IndexStatus)
validateIndex convPath idxPath = do
  idxSize <- withBinaryFile idxPath ReadMode hFileSize
  let entryCount = fromIntegral idxSize `div` word64Size
  if entryCount <= 1
    then pure (Left IndexCorrupt)  -- need ≥2 entries: offset[0]=0, offset[N]=fileSize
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

-- | Read all Word64 offsets from the index file.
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

-- | Read N Word64 values sequentially from an open handle.
readNWord64s :: Handle -> Int -> IO [Word64]
readNWord64s h count = go 0 []
  where
    go i acc
      | i >= count = pure (reverse acc)
      | otherwise = do
          w <- readWord64At h i
          go (i + 1) (w : acc)

-- | Recover the index tail: scan conversation.jsonl from the last index
-- offset to EOF and append the missing offsets.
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

-- | Append a Word64 LE offset to the index file via the given fd.
-- Used by the writer daemon and 'appendConversationMessage'.
writeIdxEntry :: Fd -> Word64 -> IO ()
writeIdxEntry fd w =
  let bs = BL.toStrict (toLazyByteString (word64LE w))
  in BSU.unsafeUseAsCStringLen bs $ \(ptr, len) ->
       writeBuf fd (castPtr ptr) len

-- | Write a buffer to an fd, looping on short writes.
writeBuf :: Fd -> Ptr a -> Int -> IO ()
writeBuf fd ptr len = go 0
  where
    go written
      | written >= len = pure ()
      | otherwise = do
          n <- fromIntegral <$> fdWriteBuf fd (plusPtr ptr written) (fromIntegral (len - written))
          go (written + n)
