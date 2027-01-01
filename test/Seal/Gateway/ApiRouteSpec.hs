{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiRouteSpec (spec) where

import Test.Hspec

import Trasa.Core (Meta (..))
import qualified Trasa.Method as M

import Seal.Gateway.Route (allRoutes, routeMeta, SealRoute (..))

expectedRouteCount :: Int
expectedRouteCount = 95

spec :: Spec
spec = do
  describe "Seal.Gateway.Route.allRoutes" $ do
    it "has the expected number of routes (§3.2 table)" $
      length allRoutes `shouldBe` expectedRouteCount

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
