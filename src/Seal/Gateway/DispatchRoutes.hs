{-# LANGUAGE GADTs #-}
{-# LANGUAGE OverloadedStrings #-}
-- | A declarative description of 'Seal.Gateway.API.dispatchApi'\'s case
-- table, and the machinery to check it against the declared route spec
-- ('Seal.Gateway.Route.allRoutes').
--
-- == Why this exists
--
-- Two hand-maintained lists describe the gateway's HTTP API, and nothing
-- compares them:
--
--   * 'Seal.Gateway.Route.allRoutes' — the route spec, which
--     'Seal.Gateway.OpenApi' renders into @\/api\/openapi.json@. This is
--     what the world sees.
--   * 'Seal.Gateway.API.dispatchApi' — a single @case@ over
--     @(requestMethod, pathInfo)@, and the only thing that actually serves
--     a request. 'Seal.Gateway.Route.sealRouter' is exported and used by
--     nothing, so nothing enforces the spec.
--
-- So the published spec can under-document or mis-document the API while
-- CI stays green. The cross-check in
-- 'Seal.Gateway.DispatchRoutesSpec' is what closes that gap: it fails when
-- the two lists disagree, and names the routes.
--
-- == This is a description, not a router
--
-- 'dispatchRoutes' is written beside the code it describes; 'dispatchApi'
-- remains hand-rolled and does NOT consult it. Turning the @case@ into a
-- router driven by this list is a deliberate non-goal (it is a much larger,
-- riskier change). The list's only job is to be checked.
--
-- Keep 'dispatchRoutes' in @case@ order. Order is load-bearing in a
-- hand-rolled router: 'shadowingPairs' uses it to find a capture arm that
-- swallows a later literal arm, which is the classic way these tables break.
module Seal.Gateway.DispatchRoutes
  ( RouteSeg (..)
  , DispatchRoute (..)
  , dispatchRoutes
  , renderDispatchRoute
  , renderMethodAndPath
  , shadowingPairs
  ) where

import Data.Text (Text)
import qualified Data.Text as T

-- | One segment of a dispatched path, as 'Seal.Gateway.API.dispatchApi'
-- sees it: @pathInfo@ is already split, so a segment is either a literal
-- (compared with @==@) or a capture (bound to a variable, matches anything).
data RouteSeg
  = Lit !Text
  | Cap
  | Rest
  deriving stock (Eq, Ord, Show)

-- | One @case@ arm of 'Seal.Gateway.API.dispatchApi': an HTTP method and the
-- path shape it matches. The leading @\"api\"@ segment is included, because
-- that is what the arm actually pattern-matches on ("the gateway strips
-- @\/api@ before dispatching" is not true of this router — it matches
-- @[\"api\", …]@ directly).
data DispatchRoute = DispatchRoute
  { drMethod :: !Text
  , drPath   :: ![RouteSeg]
  }
  deriving stock (Eq, Ord, Show)

-- | Shorthand for 'DispatchRoute' so the tables below read as tables.
-- (Spelling the record out at every row would make the paths very hard to
-- scan — and scanning them next to @dispatchApi@ is the whole point.)
rt :: Text -> [RouteSeg] -> DispatchRoute
rt = DispatchRoute

-- | The @dispatchApi@ table, one entry per arm, in @case@ order.
--
-- The trailing catch-alls (the @OPTIONS@ 204 and the 404) are deliberately
-- absent: they match no path shape, so they are not routes. Anything that
-- reaches them is a request the gateway does not serve.
dispatchRoutes :: [DispatchRoute]
dispatchRoutes =
  [ rt "GET"    [Lit "api", Lit "health"]                              -- API.hs:364
  , rt "GET"    [Lit "api", Lit "setup"]                               -- API.hs:384
  , rt "POST"   [Lit "api", Lit "setup", Lit "vault"]                   -- API.hs:386
  , rt "POST"   [Lit "api", Lit "setup", Lit "vault", Lit "reopen"]     -- API.hs:390
  , rt "POST"   [Lit "api", Lit "setup", Lit "vault", Lit "use-key"]    -- API.hs:394
  , rt "POST"   [Lit "api", Lit "setup", Lit "vault", Lit "start-over"] -- API.hs:398
  , rt "POST"   [Lit "api", Lit "setup", Lit "local-execution"]          -- API.hs:setup arm
  , rt "POST"   [Lit "api", Lit "providers", Cap, Lit "test"]           -- API.hs:402
  , rt "GET"    [Lit "api", Lit "commands"]                            -- API.hs:410
  , rt "GET"    [Lit "api", Lit "machines"]                            -- API.hs:416
  , rt "POST"   [Lit "api", Lit "machines", Lit "key", Lit "classify"]   -- API.hs:420
  , rt "POST"   [Lit "api", Lit "machines", Cap, Lit "key"]             -- API.hs:424
  , rt "DELETE" [Lit "api", Lit "machines", Cap, Lit "key", Cap]        -- API.hs:427
  , rt "GET"    [Lit "api", Lit "machines", Cap]                        -- API.hs:430
  , rt "POST"   [Lit "api", Lit "machines"]                            -- API.hs:434
  , rt "PUT"    [Lit "api", Lit "machines", Lit "default"]              -- API.hs:439
  , rt "PUT"    [Lit "api", Lit "machines", Cap]                        -- API.hs:444
  , rt "DELETE" [Lit "api", Lit "machines", Cap]                        -- API.hs:448
  , rt "POST"   [Lit "api", Lit "machines", Cap, Lit "test"]            -- API.hs:456
  , rt "GET"    [Lit "api", Lit "tabs"]                                -- API.hs:459
  , rt "GET"    [Lit "api", Lit "version"]                             -- API.hs:471
  , rt "GET"    [Lit "api", Lit "health", Lit "checks"]                 -- API.hs:479
  , rt "GET"    [Lit "api", Lit "lists"]                               -- API.hs:482
  , rt "GET"    [Lit "api", Lit "sessions"]                            -- API.hs:496
  , rt "GET"    [Lit "api", Lit "sessions", Lit "archived"]             -- API.hs:504
  , rt "GET"    [Lit "api", Lit "sessions", Cap, Lit "transcript"]      -- API.hs:513
  , rt "GET"    [Lit "api", Lit "sessions", Cap, Lit "transcript", Lit "tool-result"] -- API.hs:517
  , rt "POST"   [Lit "api", Lit "sessions", Cap, Lit "send"]            -- API.hs:524
  , rt "POST"   [Lit "api", Lit "sessions", Cap, Lit "stop"]            -- API.hs:558
  , rt "POST"   [Lit "api", Lit "sessions", Cap, Lit "setup-repo"]      -- API.hs:601
  , rt "GET"    [Lit "api", Lit "sessions", Cap, Lit "agents"]          -- API.hs:623
  , rt "POST"   [Lit "api", Lit "sessions", Cap, Lit "attachments"]     -- API.hs:637
  , rt "GET"    [Lit "api", Lit "sessions", Cap, Lit "attachments", Cap] -- API.hs:642
  , rt "GET"    [Lit "api", Lit "sessions", Cap, Lit "workdir"]         -- API.hs:644
  , rt "PUT"    [Lit "api", Lit "sessions", Cap, Lit "description"]     -- API.hs:655
  , rt "PUT"    [Lit "api", Lit "sessions", Cap, Lit "archived"]        -- API.hs:665
  , rt "PUT"    [Lit "api", Lit "sessions", Cap, Lit "mark"]            -- API.hs:678
  , rt "PUT"    [Lit "api", Lit "sessions", Cap, Lit "prompt"]          -- API.hs:691
  , rt "PUT"    [Lit "api", Lit "sessions", Cap, Lit "agent"]           -- API.hs:701
  , rt "PUT"    [Lit "api", Lit "sessions", Cap, Lit "seal-front-matter"] -- API.hs:715
  , rt "GET"    [Lit "api", Lit "sessions", Cap, Lit "state"]           -- API.hs:729
  , rt "GET"    [Lit "api", Lit "sessions", Cap, Lit "questions"]       -- API.hs:733
  , rt "POST"   [Lit "api", Lit "sessions", Cap, Lit "questions", Cap, Lit "answer"] -- API.hs:746
  , rt "POST"   [Lit "api", Lit "sessions", Cap, Lit "questions", Cap, Lit "cancel"] -- API.hs:769
  , rt "GET"    [Lit "api", Lit "harnesses"]                           -- API.hs:779
  , rt "GET"    [Lit "api", Lit "harnesses", Lit "discover"]            -- API.hs:782
  , rt "GET"    [Lit "api", Lit "agents"]                              -- API.hs:792
  , rt "GET"    [Lit "api", Lit "agents", Lit "default"]                -- API.hs:799
  , rt "PUT"    [Lit "api", Lit "agents", Lit "default"]                -- API.hs:805
  , rt "GET"    [Lit "api", Lit "agents", Cap]                          -- API.hs:810
  , rt "POST"   [Lit "api", Lit "agents"]                              -- API.hs:817
  , rt "PUT"    [Lit "api", Lit "agents", Cap]                          -- API.hs:824
  , rt "DELETE" [Lit "api", Lit "agents", Cap]                          -- API.hs:829
  , rt "GET"    [Lit "api", Lit "tools"]                               -- API.hs:833
  , rt "GET"    [Lit "api", Lit "skills"]                              -- API.hs:836
  , rt "GET"    [Lit "api", Lit "skills", Cap]                          -- API.hs:841
  , rt "POST"   [Lit "api", Lit "skills"]                              -- API.hs:847
  , rt "PUT"    [Lit "api", Lit "skills", Cap]                          -- API.hs:853
  , rt "DELETE" [Lit "api", Lit "skills", Cap]                          -- API.hs:858
  , rt "GET"    [Lit "api", Lit "repos"]                               -- API.hs:862
  , rt "POST"   [Lit "api", Lit "repos"]                               -- API.hs:868
  , rt "GET"    [Lit "api", Lit "repos", Cap]                           -- API.hs:873
  , rt "PUT"    [Lit "api", Lit "repos", Cap]                           -- API.hs:878
  , rt "DELETE" [Lit "api", Lit "repos", Cap]                           -- API.hs:883
  , rt "GET"    [Lit "api", Lit "repos", Cap, Lit "deploy-key"]         -- API.hs:888
  , rt "POST"   [Lit "api", Lit "repos", Cap, Lit "deploy-key", Lit "generate"] -- API.hs:893
  , rt "POST"   [Lit "api", Lit "repos", Cap, Lit "check"]              -- API.hs:899
  , rt "GET"    [Lit "api", Lit "repos", Cap, Lit "branches"]           -- API.hs:905
  , rt "GET"    [Lit "api", Lit "secrets"]                             -- API.hs:910
  , rt "POST"   [Lit "api", Lit "secrets"]                             -- API.hs:915
  , rt "PUT"    [Lit "api", Lit "secrets", Cap]                         -- API.hs:922
  , rt "DELETE" [Lit "api", Lit "secrets", Cap]                         -- API.hs:928
  , rt "GET"    [Lit "api", Lit "providers"]                           -- API.hs:936
  , rt "GET"    [Lit "api", Lit "providers", Lit "all"]                 -- API.hs:959
  , rt "POST"   [Lit "api", Lit "providers"]                           -- API.hs:963
  , rt "GET"    [Lit "api", Lit "providers", Lit "default"]             -- API.hs:968
  , rt "PUT"    [Lit "api", Lit "providers", Lit "default"]             -- API.hs:972
  , rt "PUT"    [Lit "api", Lit "providers", Cap]                       -- API.hs:978
  , rt "DELETE" [Lit "api", Lit "providers", Cap]                       -- API.hs:982
  , rt "GET"    [Lit "api", Lit "providers", Cap, Lit "icon"]           -- API.hs:991
  , rt "GET"    [Lit "api", Lit "providers", Cap, Lit "models"]         -- API.hs:997
  , rt "GET"    [Lit "api", Lit "providers", Cap, Lit "models", Cap, Lit "context"] -- API.hs:1001
  , rt "GET"    [Lit "api", Lit "channels"]                            -- API.hs:1011
  , rt "POST"   [Lit "api", Lit "channels"]                            -- API.hs:1017
  , rt "PUT"    [Lit "api", Lit "channels", Cap]                        -- API.hs:1024
  , rt "DELETE" [Lit "api", Lit "channels", Cap]                        -- API.hs:1030
  , rt "GET"    [Lit "api", Lit "settings", Lit "attachments"]          -- API.hs:1038
  , rt "PUT"    [Lit "api", Lit "settings", Lit "attachments"]          -- API.hs:1040
  , rt "GET"    [Lit "api", Lit "ui", Lit "state"]                      -- API.hs:1043
  , rt "PUT"    [Lit "api", Lit "ui", Lit "state"]                      -- API.hs:1049
  , rt "POST"   [Lit "api", Lit "ui", Lit "custom-models"]              -- API.hs:1056
  , rt "POST"   [Lit "api", Lit "ui", Lit "repos"]                      -- API.hs:1064
  , rt "POST"   [Lit "api", Lit "tabs", Lit "new"]                      -- API.hs:1069
  , rt "POST"   [Lit "api", Lit "sessions", Lit "new"]                  -- API.hs:1078
  , rt "POST"   [Lit "api", Lit "sessions", Cap, Lit "new"]             -- API.hs:1089
  , rt "POST"   [Lit "api", Lit "tabs", Cap, Lit "close"]               -- API.hs:1094
  , rt "POST"   [Lit "api", Lit "tabs", Cap, Lit "rename"]              -- API.hs:1096
  , rt "POST"   [Lit "api", Lit "tabs", Cap, Lit "dismiss"]             -- API.hs:1099
  , rt "POST"   [Lit "api", Lit "tabs", Cap, Lit "acknowledge"]         -- API.hs:1101
  , rt "POST"   [Lit "api", Lit "tabs", Cap, Lit "release"]             -- API.hs:1103
  , rt "POST"   [Lit "api", Lit "tabs", Cap, Lit "destroy"]             -- API.hs:1105
  , rt "POST"   [Lit "api", Lit "adopt"]                               -- API.hs:1108
  , rt "GET"    [Lit "api", Lit "files"]                               -- API.hs:1113
  , rt "GET"    [Lit "api", Lit "files", Lit "content"]                 -- API.hs:1116
  , rt "GET"    [Lit "api", Lit "files", Lit "download"]                -- API.hs:1119
  , rt "GET"    [Lit "api", Lit "files", Lit "stat"]                    -- API.hs:1122
  , rt "GET"    [Lit "api", Lit "files", Lit "download", Lit "manifest"] -- API.hs:1125
  , rt "GET"    [Lit "api", Lit "files", Lit "download", Lit "chunk"]   -- API.hs:1128
  , rt "GET"    [Lit "api", Lit "files", Lit "site", Cap, Rest]          -- API.hs:handleSiteFile
  , rt "POST"   [Lit "api", Lit "files", Lit "site-preview"]            -- API.hs:handleMintSitePreview
  , rt "GET"    [Lit "api", Lit "openapi.json"]                        -- API.hs:1130
  , rt "GET"    [Lit "api", Lit "openapi"]                             -- API.hs:1132
  , rt "GET"    [Lit "api", Lit "cron"]                                -- API.hs:1135
  , rt "POST"   [Lit "api", Lit "cron"]                                -- API.hs:1138
  , rt "GET"    [Lit "api", Lit "cron", Cap]                            -- API.hs:1142
  , rt "PUT"    [Lit "api", Lit "cron", Cap]                            -- API.hs:1145
  , rt "DELETE" [Lit "api", Lit "cron", Cap]                            -- API.hs:1149
  ]

-- | Render a route the way it is written in the source comments:
-- @GET \/api\/sessions\/:id\/transcript@. Used by failure messages, where
-- naming the route matters more than a count.
renderDispatchRoute :: DispatchRoute -> Text
renderDispatchRoute route =
  drMethod route <> " /" <> T.intercalate "/" (map seg (drPath route))
  where
    seg (Lit t) = t
    seg Cap     = ":capture"
    seg Rest    = ":rest"

-- | Render just the method and path, for the two-list diff in a failure
-- message (the caller adds which side the route is missing from).
renderMethodAndPath :: Text -> [RouteSeg] -> Text
renderMethodAndPath m p = m <> " /" <> T.intercalate "/" (map seg p)
  where
    seg (Lit t) = t
    seg Cap     = ":capture"
    seg Rest    = ":rest"

-- | Find capture arms that shadow a later arm of the same method.
--
-- @dispatchApi@ matches on the exact @pathInfo@ list, so two arms can only
-- collide when their paths have the same length. An earlier arm whose
-- segments are all 'Cap' where the later arm has a 'Lit' matches every
-- request the later arm was written for — the later arm is dead code, and
-- the endpoint it was meant to serve silently answers as the capture
-- handler. That is the characteristic bug of a hand-rolled router (the
-- source comments call it out: @Literal "key" precedes the :name capture@),
-- so it is checked rather than assumed.
--
-- Duplicate shapes also fall out of this: an arm shadows an identical
-- later arm.
shadowingPairs :: [DispatchRoute] -> [(DispatchRoute, DispatchRoute)]
shadowingPairs routes =
  [ (earlier, later)
  | (i, earlier) <- zip [0 :: Int ..] routes
  , later <- drop (i + 1) routes
  , drMethod earlier == drMethod later
  , shadows (drPath earlier) (drPath later)
  ]
  where
    -- Does @pat@ accept every concrete path @cand@ describes?
    --
    -- A pattern that ends in 'Rest' matches a VARIABLE number of trailing
    -- segments (zero or more), so the length-exact test no longer applies:
    -- @pat@ accepts @cand@ when @cand@ has at least as many segments as
    -- @pat@ needs minus the one 'Rest' stands in for, and the leading
    -- (non-'Rest') segments accept @cand@'s pointwise. The reverse case —
    -- a 'Rest'-ended @cand@ — is shadowed by an earlier exact arm only when
    -- the exact arm is at least as long and accepts pointwise.
    shadows :: [RouteSeg] -> [RouteSeg] -> Bool
    shadows pat cand = case (dropRest pat, dropRest cand) of
      -- both patterns end in Rest. The later arm matches every path of at
      -- least @length candLead@ segments starting with @candLead@; the
      -- earlier one matches every path of at least @length patLead@
      -- segments starting with @patLead@. So the earlier shadows the later
      -- only when its leading run is no longer (otherwise the later arm
      -- still serves the shorter paths) and accepts candLead pointwise.
      (Just patLead, Just candLead) ->
        length patLead <= length candLead && and (zipWith accepts patLead candLead)
      -- the earlier arm ends in Rest: it accepts any longer candidate
      (Just patLead, Nothing) -> length cand >= length patLead && and (zipWith accepts patLead cand)
      -- the later arm ends in Rest: an exact earlier arm shadows it only
      -- when it is no longer than the later arm and accepts pointwise
      (Nothing, Just _) -> length cand <= length pat && and (zipWith accepts pat cand)
      -- neither ends in Rest: the original length-exact rule
      (Nothing, Nothing) -> length pat == length cand && and (zipWith accepts pat cand)
    -- The leading segments of a Rest-ended pattern, or Nothing when the
    -- pattern does not end in Rest. Total: a pattern that is only [Rest]
    -- has no leading segments at all.
    dropRest :: [RouteSeg] -> Maybe [RouteSeg]
    dropRest segs = case reverse segs of
      (Rest : revLead) -> Just (reverse revLead)
      _                -> Nothing
    accepts :: RouteSeg -> RouteSeg -> Bool
    accepts Cap _             = True
    accepts (Lit a) (Lit b)   = a == b
    -- A literal in the earlier arm does not accept a capture in the later
    -- one: the earlier arm only fires for that one literal, so the later
    -- capture arm is still reachable for every other segment.
    accepts (Lit _) Cap       = False
    accepts Rest _            = True
    accepts (Lit _) Rest      = False
