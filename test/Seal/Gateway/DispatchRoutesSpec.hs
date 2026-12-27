{-# LANGUAGE GADTs #-}
{-# LANGUAGE OverloadedStrings #-}
-- | Cross-checks the gateway's two hand-maintained descriptions of its HTTP
-- API:
--
--   * the route spec — 'Seal.Gateway.Route.allRoutes', which
--     'Seal.Gateway.OpenApi' renders into @\/api\/openapi.json@ (what the
--     world sees);
--   * the dispatch table — 'Seal.Gateway.API.dispatchApi', the single @case@
--     that actually serves requests, described by
--     'Seal.Gateway.DispatchRoutes.dispatchRoutes'.
--
-- Nothing else compares them: @sealRouter@ is exported and unused, so the
-- published spec can under-document or mis-document the API while CI stays
-- green. These tests are the comparison.
--
-- The check is bidirectional, both ways name the routes involved, and the
-- known gaps are an explicit allow-list rather than a count (a count lets
-- one wrong route be swapped for another silently, and cannot say which).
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
      -- dispatchApi ends in two catch-alls: the OPTIONS 204 and the 404.
      -- Neither matches a path shape, so neither may appear in the list —
      -- otherwise every request would "match" a route.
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
      -- If a route is added to the spec, its allow-list entry must be
      -- deleted. Leaving it behind would let a *later* regression at the
      -- same shape go unnoticed.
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
      -- `GET /api/files/site/:capture/:*` matches /api/files/site/x/y too, so
      -- a later literal arm of the same method would be dead code.
      let earlier = rt "GET" [Lit "api", Lit "files", Lit "site", Cap, Rest]
          later = rt "GET" [Lit "api", Lit "files", Lit "site", Lit "fixed", Lit "x"]
      shadowingPairs [earlier, later] `shouldBe` [(earlier, later)]

    it "a Rest-ended arm shadows a later 4-segment arm (Rest is zero-or-more)" $ do
      -- length cand (4) >= length pat (5) - 1 = 4 and the first four accept,
      -- so a later [api files site :capture] arm would never fire.
      let earlier = rt "GET" [Lit "api", Lit "files", Lit "site", Cap, Rest]
          later = rt "GET" [Lit "api", Lit "files", Lit "site", Cap]
      shadowingPairs [earlier, later] `shouldBe` [(earlier, later)]

    it "reports a later 3-segment literal arm as NOT shadowed by the Rest arm" $ do
      -- length 3 < length 5 - 1 = 4: the Rest arm cannot match it.
      let earlier = rt "GET" [Lit "api", Lit "files", Lit "site", Cap, Rest]
          later = rt "GET" [Lit "api", Lit "files", Lit "site"]
      shadowingPairs [earlier, later] `shouldBe` []

    it "an exact earlier arm shadows a later Rest-ended arm only when it is at least as long and accepts pointwise" $ do
      let restEnded = rt "GET" [Lit "api", Lit "files", Lit "site", Cap, Rest]
      -- A SHORTER exact arm cannot cover the Rest arm's paths.
      shadowingPairs [rt "GET" [Lit "api", Lit "files"], restEnded] `shouldBe` []
      -- As long, but a literal where the Rest arm captures: no shadow.
      shadowingPairs [rt "GET" [Lit "api", Lit "files", Lit "site", Lit "x"], restEnded] `shouldBe` []
      -- At least as long and all-capture where the Rest arm captures: reported.
      let allCap = rt "GET" [Lit "api", Lit "files", Lit "site", Cap, Cap]
      shadowingPairs [allCap, restEnded] `shouldBe` [(allCap, restEnded)]

    it "shadows is total on the odd shapes: [Rest] alone, and empty paths against each other" $ do
      let onlyRest = rt "GET" [Rest]
          site = rt "GET" [Lit "api", Lit "files", Lit "site", Cap, Rest]
          emptyPath = rt "GET" []
      -- neither crashes, and a lone Rest accepts everything of its method
      shadowingPairs [onlyRest, site] `shouldBe` [(onlyRest, site)]
      shadowingPairs [emptyPath, site] `shouldBe` []
      shadowingPairs [onlyRest] `shouldBe` []

    it "a Rest-ended earlier arm does not shadow a later Rest-ended arm with fewer leading segments" $ do
      -- The earlier arm needs 4 leading segments; the later one needs 3. So
      -- the 3-segment path (and everything down to it) is still served by
      -- the later arm — not shadowed.
      let longer = rt "GET" [Lit "api", Lit "files", Lit "site", Cap, Rest]
          shorter = rt "GET" [Lit "api", Lit "files", Lit "site", Rest]
      shadowingPairs [longer, shorter] `shouldBe` []
      -- The other way round IS shadowed: the earlier arm matches everything
      -- the later one matches, and more.
      shadowingPairs [shorter, longer] `shouldBe` [(shorter, longer)]

    it "the real table has the site arm, and nothing reports it shadowed" $ do
      map renderDispatchRoute (filter isSiteArm dispatchRoutes)
        `shouldBe` ["GET /api/files/site/:capture/:rest"]
      shadowingPairs dispatchRoutes `shouldBe` []

  describe "literal-before-capture ordering" $
    it "no capture arm shadows a later arm of the same method" $
      -- A hand-rolled router matches top to bottom. An earlier arm whose
      -- segments are captures where a later arm has literals swallows every
      -- request the later arm was written for: the endpoint is dead code and
      -- silently answers as the capture handler. dispatchApi's own comments
      -- call the hazard out ("Literal \"key\" precedes the :name capture"),
      -- so it is checked rather than trusted.
      case shadowingPairs dispatchRoutes of
        [] -> pure ()
        pairs -> expectationFailure $ T.unpack $ T.unlines $
          "capture arms shadow later arms of the same method:"
            : [ "  " <> renderDispatchRoute earlier
                <> " shadows " <> renderDispatchRoute later
              | (earlier, later) <- pairs ]

-- | Report a non-empty list of offending routes, naming each one. A bare
-- count would not say which route is wrong, which is the whole point.
failWith :: Text -> [DispatchRoute] -> Expectation
failWith what bad =
  unless (null bad) $
    expectationFailure $ T.unpack $ T.unlines $
      (what <> " (" <> T.pack (show (length bad)) <> "):")
        : [ "  " <> renderDispatchRoute r | r <- bad ]

-- | Sorted by name so a failure message is stable and diffable.
sortedNames :: [DispatchRoute] -> [DispatchRoute]
sortedNames = sort

-- | The route spec, expressed in the same shape as 'dispatchRoutes'.
--
-- 'Seal.Gateway.Route.routeMeta' gives the path as a trasa 'Path'; a
-- 'PathConsMatch' segment is a literal and a 'PathConsCapture' segment
-- matches anything — the same distinction @dispatchApi@ makes between
-- @\"health\"@ and a bound variable. The @\"api\"@ prefix is added here
-- because dispatchApi matches @[\"api\", …]@ itself (it does not strip the
-- prefix), while the spec paths start after it.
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

-- | Dispatch arms that have no counterpart in the route spec: the OpenAPI
-- document does not describe them, so they are real endpoints a client
-- cannot discover.
--
-- These are recorded rather than fixed, because every one is a spec change
-- (@Route.hs@ constructor + @routeMeta@ arm + @openApiMeta@ arm + the
-- @ApiRouteSpec@ count), and there are 18 of them — too many to fold into
-- the change that introduced the check. The set is exact, so the count
-- cannot grow without a test failing and naming the new route.
knownUndeclared :: [DispatchRoute]
knownUndeclared =
  [ -- Session sub-resources served since the spec was written.
    rt "POST"   [Lit "api", Lit "sessions", Cap, Lit "attachments"]
  , rt "GET"    [Lit "api", Lit "sessions", Cap, Lit "attachments", Cap]
  , rt "GET"    [Lit "api", Lit "sessions", Cap, Lit "workdir"]
  , rt "PUT"    [Lit "api", Lit "sessions", Cap, Lit "mark"]
  , rt "PUT"    [Lit "api", Lit "sessions", Cap, Lit "seal-front-matter"]
    -- The /api/secrets CRUD pair (vault key names; values never returned).
  , rt "GET"    [Lit "api", Lit "secrets"]
  , rt "POST"   [Lit "api", Lit "secrets"]
  , rt "PUT"    [Lit "api", Lit "secrets", Cap]
  , rt "DELETE" [Lit "api", Lit "secrets", Cap]
    -- Machine connectivity test (the Add-machine form's "Test" button).
  , rt "POST"   [Lit "api", Lit "machines", Cap, Lit "test"]
    -- First-run wizard branches beyond create/reopen.
  , rt "POST"   [Lit "api", Lit "setup", Lit "vault", Lit "use-key"]
  , rt "POST"   [Lit "api", Lit "setup", Lit "vault", Lit "start-over"]
    -- Provider favicon proxy (the settings UI's provider glyphs).
  , rt "GET"    [Lit "api", Lit "providers", Cap, Lit "icon"]
    -- Gateway attachment settings.
  , rt "GET"    [Lit "api", Lit "settings", Lit "attachments"]
  , rt "PUT"    [Lit "api", Lit "settings", Lit "attachments"]
    -- The tool-name catalog an agent can be given.
  , rt "GET"    [Lit "api", Lit "tools"]
    -- The static-site preview (a folder served as a website). One
    -- variable-length arm, so it has no trasa Route constructor.
  , rt "GET"    [Lit "api", Lit "files", Lit "site", Cap, Rest]
    -- Minting a preview-origin token for a folder.
  , rt "POST"   [Lit "api", Lit "files", Lit "site-preview"]
    -- The OpenAPI document itself, and the Swagger UI that renders it.
  , rt "GET"    [Lit "api", Lit "openapi.json"]
  , rt "GET"    [Lit "api", Lit "openapi"]
  ]

-- | Whether a segment is the variable-length tail marker.
isRest :: RouteSeg -> Bool
isRest Rest = True
isRest _ = False

-- | Whether a route is the site-preview arm.
isSiteArm :: DispatchRoute -> Bool
isSiteArm r = drMethod r == "GET" && drPath r == [Lit "api", Lit "files", Lit "site", Cap, Rest]

-- | Shorthand for 'DispatchRoute' (see 'Seal.Gateway.DispatchRoutes.rt').
rt :: Text -> [RouteSeg] -> DispatchRoute
rt = DispatchRoute
