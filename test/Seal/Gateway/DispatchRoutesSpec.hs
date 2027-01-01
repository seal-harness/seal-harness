{-# LANGUAGE GADTs #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.DispatchRoutesSpec (spec) where

import Control.Monad (unless)
import Data.List (nub, sort, (\\))
import Data.Text (Text)
import qualified Data.Text as T
import Test.Hspec

import Trasa.Core (Constructed (..), Meta (..), Path (..), encodeMethod)

import Seal.Gateway.DispatchRoutes
  ( DispatchRoute (..), RouteSeg (..), dispatchRoutes
  , renderDispatchRoute, shadowingPairs )
import Seal.Gateway.Route (SealRoute, allRoutes, routeMeta)

spec :: Spec
spec = describe "gateway route table vs dispatch table" $ do

  describe "the dispatch list itself" $ do
    it "has no duplicate (method, path) entries" $ do
      let dups = [ r | r <- nub dispatchRoutes
                 , length (filter (== r) dispatchRoutes) > 1 ]
      map renderDispatchRoute dups `shouldBe` []

    it "does not count the catch-all arms as routes" $
      [ r | r <- dispatchRoutes, null (drPath r) ] `shouldBe` []

  describe "declared side is served (no dead declarations)" $
    it "every route in Seal.Gateway.Route.allRoutes has a dispatchApi arm" $
      failWith "declared but not dispatched" $
        sortedNames (declaredRoutes \\ nub dispatchRoutes)

  describe "served side is declared (no undocumented endpoints)" $
    it "every dispatchApi arm is in allRoutes, or is a recorded known gap" $
      failWith "dispatched but not declared (and not a known gap)" $
        sortedNames (nub dispatchRoutes \\ (declaredRoutes ++ knownUndeclared))

  describe "the known-gap allow-list" $ do
    it "has no stale entries (every recorded gap is still a real gap)" $
      failWith "recorded as a known gap, but now declared — delete the entry" $
        sortedNames (knownUndeclared \\ (nub dispatchRoutes \\ declaredRoutes))

    it "has no entries that are not dispatched at all" $
      failWith "recorded as a known gap, but no dispatchApi arm serves it" $
        sortedNames (knownUndeclared \\ dispatchRoutes)

  describe "the Rest constructor (a variable-length arm)" $ do
    it "no arm has Rest anywhere but its last segment" $ do
      let bad = [ r | r <- dispatchRoutes
                , not (null (drPath r))
                , any isRest (init (drPath r)) ]
      map renderDispatchRoute bad `shouldBe` []

    it "a Rest-ended arm shadows a later longer literal arm" $ do
      let earlier = rt "GET" [Lit "api", Lit "files", Lit "site", Cap, Rest]
          later = rt "GET" [Lit "api", Lit "files", Lit "site", Lit "fixed", Lit "x"]
      shadowingPairs [earlier, later] `shouldBe` [(earlier, later)]

    it "a Rest-ended arm shadows a later 4-segment arm (Rest is zero-or-more)" $ do
      let earlier = rt "GET" [Lit "api", Lit "files", Lit "site", Cap, Rest]
          later = rt "GET" [Lit "api", Lit "files", Lit "site", Cap]
      shadowingPairs [earlier, later] `shouldBe` [(earlier, later)]

    it "reports a later 3-segment literal arm as NOT shadowed by the Rest arm" $ do
      let earlier = rt "GET" [Lit "api", Lit "files", Lit "site", Cap, Rest]
          later = rt "GET" [Lit "api", Lit "files", Lit "site"]
      shadowingPairs [earlier, later] `shouldBe` []

    it "an exact earlier arm shadows a later Rest-ended arm only when it is at least as long and accepts pointwise" $ do
      let restEnded = rt "GET" [Lit "api", Lit "files", Lit "site", Cap, Rest]
      shadowingPairs [rt "GET" [Lit "api", Lit "files"], restEnded] `shouldBe` []
      shadowingPairs [rt "GET" [Lit "api", Lit "files", Lit "site", Lit "x"], restEnded] `shouldBe` []
      let allCap = rt "GET" [Lit "api", Lit "files", Lit "site", Cap, Cap]
      shadowingPairs [allCap, restEnded] `shouldBe` [(allCap, restEnded)]

    it "shadows is total on the odd shapes: [Rest] alone, and empty paths against each other" $ do
      let onlyRest = rt "GET" [Rest]
          site = rt "GET" [Lit "api", Lit "files", Lit "site", Cap, Rest]
          emptyPath = rt "GET" []
      shadowingPairs [onlyRest, site] `shouldBe` [(onlyRest, site)]
      shadowingPairs [emptyPath, site] `shouldBe` []
      shadowingPairs [onlyRest] `shouldBe` []

    it "a Rest-ended earlier arm does not shadow a later Rest-ended arm with fewer leading segments" $ do
      let longer = rt "GET" [Lit "api", Lit "files", Lit "site", Cap, Rest]
          shorter = rt "GET" [Lit "api", Lit "files", Lit "site", Rest]
      shadowingPairs [longer, shorter] `shouldBe` []
      shadowingPairs [shorter, longer] `shouldBe` [(shorter, longer)]

    it "the real table has the site arm, and nothing reports it shadowed" $ do
      map renderDispatchRoute (filter isSiteArm dispatchRoutes)
        `shouldBe` ["GET /api/files/site/:capture/:rest"]
      shadowingPairs dispatchRoutes `shouldBe` []

  describe "literal-before-capture ordering" $
    it "no capture arm shadows a later arm of the same method" $
      case shadowingPairs dispatchRoutes of
        [] -> pure ()
        pairs -> expectationFailure $ T.unpack $ T.unlines $
          "capture arms shadow later arms of the same method:"
            : [ "  " <> renderDispatchRoute earlier
                <> " shadows " <> renderDispatchRoute later
              | (earlier, later) <- pairs ]

failWith :: Text -> [DispatchRoute] -> Expectation
failWith what bad =
  unless (null bad) $
    expectationFailure $ T.unpack $ T.unlines $
      (what <> " (" <> T.pack (show (length bad)) <> "):")
        : [ "  " <> renderDispatchRoute r | r <- bad ]

sortedNames :: [DispatchRoute] -> [DispatchRoute]
sortedNames = sort

declaredRoutes :: [DispatchRoute]
declaredRoutes = [ toDispatchRoute r | Constructed r <- allRoutes ]
  where
    toDispatchRoute :: SealRoute caps qrys req resp -> DispatchRoute
    toDispatchRoute r =
      let m = routeMeta r
      in DispatchRoute
           { drMethod = encodeMethod (metaMethod m)
           , drPath   = Lit "api" : pathSegs (metaPath m)
           }

pathSegs :: Path cf caps -> [RouteSeg]
pathSegs PathNil = []
pathSegs (PathConsMatch t rest) = Lit t : pathSegs rest
pathSegs (PathConsCapture _ rest) = Cap : pathSegs rest

knownUndeclared :: [DispatchRoute]
knownUndeclared =
  [
    rt "POST"   [Lit "api", Lit "sessions", Cap, Lit "attachments"]
  , rt "GET"    [Lit "api", Lit "sessions", Cap, Lit "attachments", Cap]
  , rt "GET"    [Lit "api", Lit "sessions", Cap, Lit "workdir"]
  , rt "PUT"    [Lit "api", Lit "sessions", Cap, Lit "mark"]
  , rt "PUT"    [Lit "api", Lit "sessions", Cap, Lit "seal-front-matter"]
  , rt "GET"    [Lit "api", Lit "secrets"]
  , rt "POST"   [Lit "api", Lit "secrets"]
  , rt "PUT"    [Lit "api", Lit "secrets", Cap]
  , rt "DELETE" [Lit "api", Lit "secrets", Cap]
  , rt "POST"   [Lit "api", Lit "machines", Cap, Lit "test"]
  , rt "POST"   [Lit "api", Lit "setup", Lit "vault", Lit "use-key"]
  , rt "POST"   [Lit "api", Lit "setup", Lit "vault", Lit "start-over"]
  , rt "GET"    [Lit "api", Lit "providers", Cap, Lit "icon"]
  , rt "GET"    [Lit "api", Lit "settings", Lit "attachments"]
  , rt "PUT"    [Lit "api", Lit "settings", Lit "attachments"]
  , rt "GET"    [Lit "api", Lit "tools"]
  , rt "GET"    [Lit "api", Lit "files", Lit "site", Cap, Rest]
  , rt "POST"   [Lit "api", Lit "files", Lit "site-preview"]
  , rt "GET"    [Lit "api", Lit "openapi.json"]
  , rt "GET"    [Lit "api", Lit "openapi"]
  ]

isRest :: RouteSeg -> Bool
isRest Rest = True
isRest _ = False

isSiteArm :: DispatchRoute -> Bool
isSiteArm r = drMethod r == "GET" && drPath r == [Lit "api", Lit "files", Lit "site", Cap, Rest]

rt :: Text -> [RouteSeg] -> DispatchRoute
rt = DispatchRoute
