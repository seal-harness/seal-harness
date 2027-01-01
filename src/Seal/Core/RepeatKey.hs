{-# LANGUAGE OverloadedStrings #-}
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

canonicalKey :: OpName -> Value -> Text
canonicalKey (OpName name) input =
  name <> "\0"
       <> TE.decodeUtf8With lenientDecode (BL.toStrict (A.encode input))
