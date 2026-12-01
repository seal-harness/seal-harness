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
  , maxSliceBytes
  , clampPreviewBytes
  ) where

import Data.Aeson (Value (..), object, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Bits ((.&.))
import Data.Text (Text)
import Data.Text.Array qualified as TA
import Data.Text.Internal qualified as TI
import Data.Text.Unsafe (lengthWord8, takeWord8)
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
