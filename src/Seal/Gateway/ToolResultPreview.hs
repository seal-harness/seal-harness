{-# LANGUAGE OverloadedStrings #-}
-- | Shortened tool results, for clients that ask for them.
--
-- A tool result can be tens of megabytes. A client that asks for previews
-- gets each tool-result text part longer than its limit as its first bytes
-- (cut at a character boundary), marked @truncated@, with its full size in
-- UTF-8 bytes and a @ref@ naming where it is (the entry, the tool result's
-- position among the entry's tool results, and the part's position in that
-- result). The rest is loaded in slices by byte offset.
--
-- Only what the transcript route serves is ever shortened or sliced, so a
-- slice never holds anything the full entry wouldn't.
module Seal.Gateway.ToolResultPreview
  ( previewText
  , previewEntry
  , toolResultText
  , Slice (..)
  , slicePart
  , maxSliceBytes
  , clampPreviewBytes
  , PartCache
  , PartKey (..)
  , newPartCache
  , cachedPart
  ) where

import Data.Aeson (Value (..), object, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Bits ((.&.))
import Data.IORef (IORef, atomicWriteIORef, newIORef, readIORef)
import Control.Monad (join)
import Data.Maybe (listToMaybe)
import Data.Text (Text)
import Data.Text.Array qualified as TA
import Data.Text.Internal qualified as TI
import Data.Text.Unsafe (dropWord8, lengthWord8, takeWord8)
import Data.List (mapAccumL)
import Data.Vector qualified as V

-- | The most bytes one slice, or one preview, may hold.
maxSliceBytes :: Int
maxSliceBytes = 262144

-- | A requested preview size: positive, at most 'maxSliceBytes'.
-- 'Nothing' for zero or less (no previews).
clampPreviewBytes :: Int -> Maybe Int
clampPreviewBytes n
  | n <= 0 = Nothing
  | otherwise = Just (min maxSliceBytes n)

-- | Whether byte @i@ starts a character (or is either end of the text).
boundary :: Text -> Int -> Bool
boundary t@(TI.Text arr off _) i =
  i <= 0 || i >= lengthWord8 t || TA.unsafeIndex arr (off + i) .&. 0xC0 /= 0x80

-- | The nearest character boundary at or before byte @i@.
boundaryAtOrBefore :: Text -> Int -> Int
boundaryAtOrBefore t i
  | boundary t i = i
  | otherwise = boundaryAtOrBefore t (i - 1)

-- | The longest prefix of whole characters that fits in @limit@ bytes.
previewText :: Int -> Text -> Text
previewText limit t
  | lengthWord8 t <= limit = t
  | otherwise = takeWord8 (boundaryAtOrBefore t (max 0 limit)) t

-- | One slice of a text: the slice, its byte offset, where the next one
-- starts ('Nothing' at the end), and the whole text's size in bytes.
data Slice = Slice
  { sliceText :: !Text
  , sliceOffset :: !Int
  , sliceNext :: !(Maybe Int)
  , sliceTotal :: !Int
  } deriving stock (Eq, Show)

-- | The slice starting at byte @offset@ of at most @limit@ bytes, cut at a
-- character boundary. A slice holds at least one character, so a limit
-- smaller than a character still moves on. The offset must start a
-- character and be at most the text's size.
slicePart :: Int -> Int -> Text -> Either Text Slice
slicePart offset limit t
  | offset < 0 || offset > total = Left "offset is outside the result"
  | not (boundary t offset) = Left "offset is inside a character"
  | otherwise = Right Slice
      { sliceText = takeWord8 (end - offset) (dropWord8 offset t)
      , sliceOffset = offset
      , sliceNext = if end >= total then Nothing else Just end
      , sliceTotal = total
      }
  where
    total = lengthWord8 t
    cut = boundaryAtOrBefore t (min total (offset + max 1 limit))
    end
      | cut > offset || offset >= total = cut
      | otherwise = nextBoundary (offset + 1)
    nextBoundary i
      | boundary t i = i
      | otherwise = nextBoundary (i + 1)

lookupKey :: Text -> KeyMap.KeyMap Value -> Maybe Value
lookupKey k = KeyMap.lookup (Key.fromText k)

-- | Rewrite each tool result of an entry's messages, numbered in order:
-- @f block result@ is the result's new value.
mapToolResults :: (Int -> KeyMap.KeyMap Value -> Value) -> Value -> Value
mapToolResults f = \case
  Object e
    | Just (Object p) <- lookupKey "payload" e
    , Just (Array ms) <- lookupKey "messages" p ->
        let ms' = V.fromList (snd (mapAccumL message 0 (V.toList ms)))
        in Object (KeyMap.insert "payload" (Object (KeyMap.insert "messages" (Array ms') p)) e)
  v -> v
  where
    message n = \case
      Object m | Just (Array bs) <- lookupKey "content" m ->
        let (n', bs') = mapAccumL block n (V.toList bs)
        in (n', Object (KeyMap.insert "content" (Array (V.fromList bs')) m))
      other -> (n, other)
    block n = \case
      Object b | lookupKey "type" b == Just (String "tool_result") -> (n + 1, f n b)
      other -> (n, other)

-- | The text parts of one tool result, by position; other parts are 'Nothing'.
resultParts :: KeyMap.KeyMap Value -> [Maybe Text]
resultParts b = case lookupKey "content" b of
  Just (Array ps) -> map partText (V.toList ps)
  _ -> []
  where
    partText = \case
      Object o
        | lookupKey "type" o == Just (String "text")
        , Just (String t) <- lookupKey "text" o -> Just t
      _ -> Nothing

-- | The entry with every tool-result text part over @limit@ bytes shortened
-- to its preview. An entry that had any part shortened loses its @raw@
-- copy too, which would carry the whole text again.
previewEntry :: Int -> Value -> Value
previewEntry limit entry
  | not (any (any long . resultParts) (toolResults entry)) = entry
  | otherwise = case mapToolResults shortenResult entry of
      Object o | KeyMap.member "raw" o -> Object (KeyMap.insert "raw" (String "") o)
      other -> other
  where
    entryId = case entry of
      Object o | Just (String i) <- lookupKey "id" o -> i
      _ -> ""
    shortenResult n b = case lookupKey "content" b of
      Just (Array ps) | any long (resultParts b) ->
        Object (KeyMap.insert "content" (Array (V.imap (shortenPart n) ps)) b)
      _ -> Object b
    long = maybe False ((> limit) . lengthWord8)
    shortenPart n i = \case
      Object o
        | lookupKey "type" o == Just (String "text")
        , Just (String t) <- lookupKey "text" o
        , lengthWord8 t > limit -> object
            [ "type" .= ("text" :: Text)
            , "text" .= previewText limit t
            , "truncated" .= True
            , "totalBytes" .= lengthWord8 t
            , "ref" .= object ["entryId" .= entryId, "block" .= n, "part" .= (i :: Int)]
            ]
      other -> other

-- | The full text of part @part@ of the entry's tool result number @block@.
toolResultText :: Int -> Int -> Value -> Maybe Text
toolResultText blockN partN entry
  | blockN < 0 || partN < 0 = Nothing
  | otherwise = do
      b <- listToMaybe (drop blockN (toolResults entry))
      join (listToMaybe (drop partN (resultParts b)))

-- | The entry's tool results, in the order 'mapToolResults' numbers them.
toolResults :: Value -> [KeyMap.KeyMap Value]
toolResults = \case
  Object e
    | Just (Object p) <- lookupKey "payload" e
    , Just (Array ms) <- lookupKey "messages" p ->
        [ b
        | Object m <- V.toList ms
        , Just (Array bs) <- [lookupKey "content" m]
        , Object b <- V.toList bs
        , lookupKey "type" b == Just (String "tool_result")
        ]
  _ -> []

-- | Which part, and the transcript's size when it was read: the transcript
-- only grows, so the same size means the same part.
data PartKey = PartKey
  { _partKey_session :: !Text
  , _partKey_entry :: !Text
  , _partKey_block :: !Int
  , _partKey_part :: !Int
  , _partKey_transcriptBytes :: !Integer
  } deriving stock (Eq, Show)

-- | The last part read for slicing. Loading a large result in parts then
-- reads the transcript once, not once per slice. One part is held at a time.
newtype PartCache = PartCache (IORef (Maybe (PartKey, Text)))

newPartCache :: IO PartCache
newPartCache = PartCache <$> newIORef Nothing

-- | The part for @key@: the one held when it matches, else read and held.
cachedPart :: PartCache -> PartKey -> IO (Maybe Text) -> IO (Maybe Text)
cachedPart (PartCache ref) key readPart = do
  held <- readIORef ref
  case held of
    Just (k, t) | k == key -> pure (Just t)
    _ -> do
      found <- readPart
      mapM_ (\t -> atomicWriteIORef ref (Just (key, t))) found
      pure found
