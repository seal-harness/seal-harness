{-# LANGUAGE OverloadedStrings #-}
module Seal.Transcript.Error
  ( TranscriptError (..)
  ) where

import Control.Exception (Exception, SomeException)
import Data.Text (Text)
import Data.Text qualified as T

data TranscriptError = TranscriptError Text (Maybe SomeException)

instance Eq TranscriptError where
  TranscriptError a ma == TranscriptError b mb = a == b && fmap displayEx ma == fmap displayEx mb

instance Show TranscriptError where
  show (TranscriptError msg Nothing)  = "TranscriptError " <> show msg
  show (TranscriptError msg (Just e)) =
    "TranscriptError " <> show msg <> " (caused by: " <> T.unpack (displayEx e) <> ")"

displayEx :: SomeException -> Text
displayEx = T.pack . show

instance Exception TranscriptError
