{-# LANGUAGE OverloadedStrings #-}
-- | A fake provider whose every @complete@ blocks until the test fills the
-- 'MVar' it was built with. Shared by the specs that need a turn to be
-- observably in flight (e.g. asserting that a mid-turn mutation still lets
-- the turn finish, or that the bracket-based idle broadcast fires when the
-- turn thread is killed).
--
-- Held in one module so the specs cannot drift apart on the fake's behaviour:
-- it blocks forever by default and yields one @done@ reply once released.
module Seal.TestHelpers.BlockingProvider
  ( BlockingProvider (..)
  ) where

import Control.Concurrent.MVar (MVar, takeMVar)

import Seal.Core.Types (ModelId (..))
import Seal.Providers.Class
  ( ContentBlock (..), CompletionResponse (..), Provider (..)
  , StopReason (..), Usage (..) )

-- | A fake provider that blocks on 'complete' until the MVar is filled, then
-- returns a single @done@ assistant reply.
newtype BlockingProvider = BlockingProvider (MVar ())
instance Provider BlockingProvider where
  complete (BlockingProvider mv) _ =
    takeMVar mv >> pure (Right (CompletionResponse [CbText "done"] StopEnd (Usage 0 0)))
  listModels _ = pure (Right [ModelId "llama3.2"])
