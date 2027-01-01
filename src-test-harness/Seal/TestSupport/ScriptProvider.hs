{-# LANGUAGE OverloadedStrings #-}
module Seal.TestSupport.ScriptProvider
  ( ScriptProvider (..)
  ) where

import Data.IORef (IORef, atomicModifyIORef')

import Seal.Core.Types (ModelId (..))
import Seal.Providers.Class
  ( ContentBlock (..), CompletionResponse (..), Provider (..)
  , StopReason (..), Usage (..) )

newtype ScriptProvider = ScriptProvider (IORef [CompletionResponse])

instance Provider ScriptProvider where
  complete (ScriptProvider ref) _ = do
    let pop rs = case rs of
          (r : rest) -> (rest, Just r)
          []         -> ([], Nothing)
    mResp <- atomicModifyIORef' ref pop
    case mResp of
      Just r  -> pure (Right r)
      Nothing -> pure (Right (CompletionResponse [CbText "done"] StopEnd (Usage 0 0)))
  listModels _ = pure (Right [ModelId "llama3.2"])
