{-# LANGUAGE OverloadedStrings #-}
module Seal.Ingest
  ( RawInbound (..)
  , PreprocessStage
  , PreprocessChain (..)
  , emptyChain
  , runChain
  , Disposition (..)
  , ingest
  ) where

import Data.Text (Text)
import qualified Data.Text as T

import Seal.Command.Help (renderHelpFor, renderHelpIndex)
import Seal.Command.Parse (ParseOutcome (..), parseSlash)
import Seal.Command.Spec (CommandAction, Registry)

newtype RawInbound = RawInbound Text
  deriving stock (Eq, Show)

type PreprocessStage = RawInbound -> IO (Either Text RawInbound)

newtype PreprocessChain = PreprocessChain [PreprocessStage]

emptyChain :: PreprocessChain
emptyChain = PreprocessChain []

runChain :: PreprocessChain -> RawInbound -> IO (Either Text RawInbound)
runChain (PreprocessChain stages) = go stages
  where
    go []       r = pure (Right r)
    go (s : ss) r = s r >>= \case
      Left err -> pure (Left err)
      Right r' -> go ss r'

data Disposition
  = DispatchAction CommandAction
  | ShowText Text
  | PlainMessage Text
  | Rejected Text

ingest :: Registry -> PreprocessChain -> RawInbound -> IO Disposition
ingest registry chain raw = do
  chainResult <- runChain chain raw
  case chainResult of
    Left msg             -> pure (Rejected msg)
    Right (RawInbound t) ->
      if T.isPrefixOf "/" t
        then pure $ case parseSlash registry t of
          ParsedAction a     -> DispatchAction a
          ParseHelp Nothing  -> ShowText (renderHelpIndex registry)
          ParseHelp (Just n) -> ShowText (renderHelpFor registry n)
          ParseFailure txt   -> ShowText txt
        else pure (PlainMessage t)
