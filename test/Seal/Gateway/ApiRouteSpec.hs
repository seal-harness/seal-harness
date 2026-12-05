{-# LANGUAGE OverloadedStrings #-}
-- | Tests for 'Seal.Gateway.Route' — asserts 'allRoutes' matches the §3.2
-- route table (count + method + path shape). This is the W6 TDD red-green
-- spec: it was written before 'Seal.Gateway.Route' existed, then went green
-- once the module was implemented.
module Seal.Gateway.ApiRouteSpec (spec) where

import Test.Hspec

import Trasa.Core (Meta (..))
import qualified Trasa.Method as M

import Seal.Gateway.Route (allRoutes, routeMeta, SealRoute (..))

-- | The expected route count: one per 'SealRoute' constructor.
expectedRouteCount :: Int
expectedRouteCount = 94

spec :: Spec
spec = do
  describe "Seal.Gateway.Route.allRoutes" $ do
    it "has the expected number of routes (§3.2 table)" $
      length allRoutes `shouldBe` expectedRouteCount

    -- ── Channel CRUD route round-trip cases (W3) ──────────────────────
    -- Each case verifies the route constructor maps to the expected HTTP
    -- method via 'routeMeta'. The path shape is typed (trasa 'Path'), so
    -- we assert the method (the last 'Meta' field) — the dispatch-relevant
    -- signal that a wrong method or swapped constructor would violate.

    it "RouteChannelsList maps to GET" $
      case routeMeta RouteChannelsList of
        Meta _ _ _ _ m -> m `shouldBe` M.get

    it "RouteChannelCreate maps to POST" $
      case routeMeta RouteChannelCreate of
        Meta _ _ _ _ m -> m `shouldBe` M.post

    it "RouteChannelUpdate maps to PUT" $
      case routeMeta RouteChannelUpdate of
        Meta _ _ _ _ m -> m `shouldBe` M.put

    it "RouteChannelDelete maps to DELETE" $
      case routeMeta RouteChannelDelete of
        Meta _ _ _ _ m -> m `shouldBe` M.delete

    -- ── Machine CRUD route round-trip cases (WU-1) ────────────────────
    -- Each case verifies the route constructor maps to the expected HTTP
    -- method via 'routeMeta'. The path shape is typed (trasa 'Path'), so
    -- we assert the method — the dispatch-relevant signal that a wrong
    -- method or swapped constructor would violate.

    it "RouteMachineGet maps to GET" $
      case routeMeta RouteMachineGet of
        Meta _ _ _ _ m -> m `shouldBe` M.get

    it "RouteMachineCreate maps to POST" $
      case routeMeta RouteMachineCreate of
        Meta _ _ _ _ m -> m `shouldBe` M.post

    it "RouteMachineUpdate maps to PUT" $
      case routeMeta RouteMachineUpdate of
        Meta _ _ _ _ m -> m `shouldBe` M.put

    it "RouteMachineDelete maps to DELETE" $
      case routeMeta RouteMachineDelete of
        Meta _ _ _ _ m -> m `shouldBe` M.delete

    it "RouteMachineDefault maps to PUT" $
      case routeMeta RouteMachineDefault of
        Meta _ _ _ _ m -> m `shouldBe` M.put

    -- ── Session status route (WU2) ───────────────────────────────────────
    -- The runtime does NOT use the typed route table: 'dispatchApi' matches
    -- on path segments itself. So a wrong method here is caught by no other
    -- test (the OpenAPI document pins the PATH, and the dispatch arm pins the
    -- handler, but neither pins 'routeMeta'). This asserts the method half of
    -- design §2.5's "five edits, all required".
    it "RouteSessionStatus maps to PUT" $
      case routeMeta RouteSessionStatus of
        Meta _ _ _ _ m -> m `shouldBe` M.put

    it "RouteSessionArchived still maps to PUT (the legacy route is untouched)" $
      case routeMeta RouteSessionArchived of
        Meta _ _ _ _ m -> m `shouldBe` M.put
