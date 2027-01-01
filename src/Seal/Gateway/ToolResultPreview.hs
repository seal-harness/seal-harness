{-# LANGUAGE OverloadedStrings #-}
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

maxSliceBytes :: Int
maxSliceBytes = 262144

clampPreviewBytes :: Int -> Maybe Int
clampPreviewBytes n
  | n <= 0 = Nothing
  | otherwise = Just (min maxSliceBytes n)

boundary :: Text -> Int -> Bool
boundary t@(TI.Text arr off _) i =
  i <= 0 || i >= lengthWord8 t || TA.unsafeIndex arr (off + i) .&. 0xC0 /= 0x80

boundaryAtOrBefore :: Text -> Int -> Int
boundaryAtOrBefore t i
  | boundary t i = i
  | otherwise = boundaryAtOrBefore t (i - 1)

previewText :: Int -> Text -> Text
previewText limit t
  | lengthWord8 t <= limit = t
  | otherwise = takeWord8 (boundaryAtOrBefore t (max 0 limit)) t

data Slice = Slice
  { sliceText :: !Text
  , sliceOffset :: !Int
  , sliceNext :: !(Maybe Int)
  , sliceTotal :: !Int
  } deriving stock (Eq, Show)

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

toolResultText :: Int -> Int -> Value -> Maybe Text
toolResultText blockN partN entry
  | blockN < 0 || partN < 0 = Nothing
  | otherwise = do
      b <- listToMaybe (drop blockN (toolResults entry))
      join (listToMaybe (drop partN (resultParts b)))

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

data PartKey = PartKey
  { _partKey_session :: !Text
  , _partKey_entry :: !Text
  , _partKey_block :: !Int
  , _partKey_part :: !Int
  , _partKey_transcriptBytes :: !Integer
  } deriving stock (Eq, Show)

newtype PartCache = PartCache (IORef (Maybe (PartKey, Text)))

newPartCache :: IO PartCache
newPartCache = PartCache <$> newIORef Nothing

cachedPart :: PartCache -> PartKey -> IO (Maybe Text) -> IO (Maybe Text)
cachedPart (PartCache ref) key readPart = do
  held <- readIORef ref
  case held of
    Just (k, t) | k == key -> pure (Just t)
    _ -> do
      found <- readPart
      mapM_ (\t -> atomicWriteIORef ref (Just (key, t))) found
      pure found
