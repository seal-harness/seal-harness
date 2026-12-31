{-# LANGUAGE OverloadedStrings #-}
-- | A scripted model provider for an out-of-tree channel test suite.
--
-- A 'ScriptProvider' pops one scripted 'CompletionResponse' per @complete@
-- call from an 'IORef'. When the script is exhausted it returns a default
-- @done@ response. This is the in-tree @Seal.TestHelpers.ScriptProvider@
-- shipped in the test-support library, so an external suite needs no real
-- LLM and no API key.
--
-- The pop goes through 'atomicModifyIORef'' so concurrent children sharing
-- one ref cannot lose responses to a read/write race.
module Seal.TestSupport.ScriptProvider
  ( ScriptProvider (..)
  ) where

import Data.IORef (IORef, atomicModifyIORef')

import Seal.Core.Types (ModelId (..))
import Seal.Providers.Class
  ( ContentBlock (..), CompletionResponse (..), Provider (..)
  , StopReason (..), Usage (..) )

-- | A fake provider returning one canned reply per turn, popping from the
-- 'IORef' script. Exhausted, it answers with the @done@ reply.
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
