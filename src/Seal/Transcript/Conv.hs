module Seal.Transcript.Conv
  ( ConvLine (..)
  , encodeConvLine
  , readConversation
  , appendMessages
  , diffNew
  ) where

import Data.Aeson (decode, encode)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (fromMaybe, mapMaybe)

import Seal.Providers.Class (Message (..))

newtype ConvLine = ConvLine { clMessage :: Message }
  deriving stock (Eq, Show)

encodeConvLine :: ConvLine -> ByteString
encodeConvLine (ConvLine m) = BL.toStrict (encode m)

readConversation :: ByteString -> [Message]
readConversation bs = mapMaybe decodeLine (splitLines bs)
  where
    decodeLine l = decode (BL.fromStrict l)

splitLines :: ByteString -> [ByteString]
splitLines = filter (not . BS.null) . BS.split 0x0a

-- | The minimal append: the messages from @incoming@ that are not already
-- present in @written@, taken as a suffix of the written list. The writer
-- calls this to find what to append, then writes one line per result.
--
-- Invariant (caller responsibility): @incoming@ is the full message list for
-- the turn (prior messages + new ones); @written@ is the conversation as it
-- exists on disk. The new messages are the suffix of @incoming@ beyond the
-- length of @written@, after verifying @written@ is a prefix of @incoming@.
-- If @written@ is not a prefix of @incoming@ (a divergence — should not happen
-- under the single-writer daemon), the whole @incoming@ is returned (a safe,
-- if redundant, fallback).
diffNew :: [Message] -> [Message] -> [Message]
diffNew incoming written = fromMaybe incoming (stripPrefixMessages written incoming)

appendMessages :: [Message] -> [Message] -> [Message]
appendMessages written newLines = written <> newLines

stripPrefixMessages :: [Message] -> [Message] -> Maybe [Message]
stripPrefixMessages [] incoming              = Just incoming
stripPrefixMessages _   []                   = Nothing
stripPrefixMessages (w:ws) (i:is)
  | w == i    = stripPrefixMessages ws is
  | otherwise = Nothing
