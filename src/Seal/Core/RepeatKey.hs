{-# LANGUAGE OverloadedStrings #-}
-- | The pure canonical key for a repeat-detection call, in a module that
-- imports no STM (design §8, finding 123).
--
-- 'Seal.ISA.RepeatDetect' re-exports this, and the IO-free context analysis
-- imports it from here: importing RepeatDetect would drag
-- @Control.Concurrent.STM@ into a module the guard declares IO-free.
module Seal.Core.RepeatKey
  ( canonicalKey
  ) where

import Data.Aeson (Value)
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error (lenientDecode)

import Seal.Core.Types (OpName (..))

-- | A canonical key for one call: the opcode name, a NUL, and the aeson
-- encoding of its input. The key is used only to count repeats within one
-- opcode; it is never emitted in a report.
canonicalKey :: OpName -> Value -> Text
canonicalKey (OpName name) input =
  name <> "\0"
       <> TE.decodeUtf8With lenientDecode (BL.toStrict (A.encode input))
