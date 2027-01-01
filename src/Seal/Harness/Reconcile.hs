{-# LANGUAGE OverloadedStrings #-}
module Seal.Harness.Reconcile
  ( reconcileTick
  , tickOrphans
  , defaultOrphanGraceTicks
  ) where

import Control.Concurrent.STM (STM, atomically, readTVar, writeTVar)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Harness.Id (HarnessId, parseHarnessId)
import Seal.Harness.Observer (observeClaudeCode)
import Seal.Harness.Registry
  ( HarnessEntry (..), HarnessRegistry (..), Liveness (..), ObservedHarness (..)
  , mergeReconcile, snapshot )
import Seal.Harness.Tmux (TmuxIdent, TmuxRunner, captureWindowNamed, readMarkers)
import Seal.Session.Kind (HarnessFlavour (..))

defaultOrphanGraceTicks :: Int
defaultOrphanGraceTicks = 3

reconcileTick
  :: HarnessRegistry -> TmuxRunner -> TmuxIdent -> HarnessFlavour
  -> Int
  -> IO [HarnessEntry]
reconcileTick reg runner session flavour graceTicks = do
  markersR <- readMarkers runner session
  captureR <- captureWindowNamed runner session
  observed <- case (markersR, captureR) of
    (Right markers, Right screenLines) ->
      let screen = T.intercalate "\n" screenLines
      in pure (buildObserved flavour screen markers)
    _ -> pure []
  _ <- atomically (mergeReconcile reg observed)
  let observedIds = Set.fromList (map ohId observed)
  _evicted <- atomically (tickOrphans reg observedIds graceTicks)
  snapshot reg

buildObserved :: HarnessFlavour -> Text -> Map.Map Text Text -> [ObservedHarness]
buildObserved flavour screen markers =
  case Map.lookup "seal_id" markers of
    Nothing -> []
    Just sealIdText -> case parseHarnessId sealIdText of
      Right hid ->
        let liveness = classify flavour screen markers
        in [ ObservedHarness
               { ohId = hid
               , ohLiveness = liveness
               , ohTmuxCoord = Nothing
               , ohFlavour = Just (flavourText flavour)
               } ]
      Left _ -> []

tickOrphans :: HarnessRegistry -> Set HarnessId -> Int -> STM [HarnessEntry]
tickOrphans (HarnessRegistry tv) observedIds graceTicks = do
  m <- readTVar tv
  let (m', evicted) = foldr step (m, []) (Map.toList m)
  writeTVar tv m'
  pure evicted
  where
    step (hid, entry) (m', ev)
      | hid `Set.member` observedIds = (m', ev)
      | otherwise =
          let ticks = heOrphanTicks entry + 1
              entry' = entry { heLiveness = LvOrphaned, heOrphanTicks = ticks }
          in if ticks > graceTicks
               then (Map.delete hid m', entry' : ev)
               else (Map.insert hid entry' m', ev)

classify :: HarnessFlavour -> Text -> Map.Map Text Text -> Liveness
classify HfClaudeCode screen markers = observeClaudeCode screen markers
classify _ _ _ = LvIdle

flavourText :: HarnessFlavour -> Text
flavourText HfClaudeCode = "claude-code"
flavourText HfCodex      = "codex"
flavourText HfGeneric    = "generic"
flavourText (HCustom t)  = t