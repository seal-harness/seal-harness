{-# LANGUAGE GADTs #-}
{-# LANGUAGE OverloadedStrings #-}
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

data RouteSeg
  = Lit !Text
  | Cap
  | Rest
  deriving stock (Eq, Ord, Show)

data DispatchRoute = DispatchRoute
  { drMethod :: !Text
  , drPath   :: ![RouteSeg]
  }
  deriving stock (Eq, Ord, Show)

rt :: Text -> [RouteSeg] -> DispatchRoute
rt = DispatchRoute

dispatchRoutes :: [DispatchRoute]
dispatchRoutes =
  [ rt "GET"    [Lit "api", Lit "health"]
  , rt "GET"    [Lit "api", Lit "setup"]
  , rt "POST"   [Lit "api", Lit "setup", Lit "vault"]
  , rt "POST"   [Lit "api", Lit "setup", Lit "vault", Lit "reopen"]
  , rt "POST"   [Lit "api", Lit "setup", Lit "vault", Lit "use-key"]
  , rt "POST"   [Lit "api", Lit "setup", Lit "vault", Lit "start-over"]
  , rt "POST"   [Lit "api", Lit "setup", Lit "local-execution"]
  , rt "POST"   [Lit "api", Lit "providers", Cap, Lit "test"]
  , rt "GET"    [Lit "api", Lit "commands"]
  , rt "GET"    [Lit "api", Lit "machines"]
  , rt "POST"   [Lit "api", Lit "machines", Lit "key", Lit "classify"]
  , rt "POST"   [Lit "api", Lit "machines", Cap, Lit "key"]
  , rt "DELETE" [Lit "api", Lit "machines", Cap, Lit "key", Cap]
  , rt "GET"    [Lit "api", Lit "machines", Cap]
  , rt "POST"   [Lit "api", Lit "machines"]
  , rt "PUT"    [Lit "api", Lit "machines", Lit "default"]
  , rt "PUT"    [Lit "api", Lit "machines", Cap]
  , rt "DELETE" [Lit "api", Lit "machines", Cap]
  , rt "POST"   [Lit "api", Lit "machines", Cap, Lit "test"]
  , rt "GET"    [Lit "api", Lit "tabs"]
  , rt "GET"    [Lit "api", Lit "version"]
  , rt "GET"    [Lit "api", Lit "health", Lit "checks"]
  , rt "GET"    [Lit "api", Lit "lists"]
  , rt "GET"    [Lit "api", Lit "sessions"]
  , rt "GET"    [Lit "api", Lit "sessions", Cap, Lit "transcript"]
  , rt "GET"    [Lit "api", Lit "sessions", Cap, Lit "transcript", Lit "tool-result"]
  , rt "POST"   [Lit "api", Lit "sessions", Cap, Lit "send"]
  , rt "POST"   [Lit "api", Lit "sessions", Cap, Lit "stop"]
  , rt "POST"   [Lit "api", Lit "sessions", Cap, Lit "setup-repo"]
  , rt "GET"    [Lit "api", Lit "sessions", Cap, Lit "agents"]
  , rt "POST"   [Lit "api", Lit "sessions", Cap, Lit "attachments"]
  , rt "GET"    [Lit "api", Lit "sessions", Cap, Lit "attachments", Cap]
  , rt "GET"    [Lit "api", Lit "sessions", Cap, Lit "workdir"]
  , rt "PUT"    [Lit "api", Lit "sessions", Cap, Lit "description"]
  , rt "PUT"    [Lit "api", Lit "sessions", Cap, Lit "mark"]
  , rt "PUT"    [Lit "api", Lit "sessions", Cap, Lit "prompt"]
  , rt "PUT"    [Lit "api", Lit "sessions", Cap, Lit "agent"]
  , rt "PUT"    [Lit "api", Lit "sessions", Cap, Lit "seal-front-matter"]
  , rt "GET"    [Lit "api", Lit "sessions", Cap, Lit "state"]
  , rt "GET"    [Lit "api", Lit "sessions", Cap, Lit "questions"]
  , rt "POST"   [Lit "api", Lit "sessions", Cap, Lit "questions", Cap, Lit "answer"]
  , rt "POST"   [Lit "api", Lit "sessions", Cap, Lit "questions", Cap, Lit "cancel"]
  , rt "GET"    [Lit "api", Lit "harnesses"]
  , rt "GET"    [Lit "api", Lit "harnesses", Lit "discover"]
  , rt "GET"    [Lit "api", Lit "agents"]
  , rt "GET"    [Lit "api", Lit "agents", Lit "default"]
  , rt "PUT"    [Lit "api", Lit "agents", Lit "default"]
  , rt "GET"    [Lit "api", Lit "agents", Cap]
  , rt "POST"   [Lit "api", Lit "agents"]
  , rt "PUT"    [Lit "api", Lit "agents", Cap]
  , rt "DELETE" [Lit "api", Lit "agents", Cap]
  , rt "GET"    [Lit "api", Lit "tools"]
  , rt "GET"    [Lit "api", Lit "skills"]
  , rt "GET"    [Lit "api", Lit "skills", Cap]
  , rt "POST"   [Lit "api", Lit "skills"]
  , rt "PUT"    [Lit "api", Lit "skills", Cap]
  , rt "DELETE" [Lit "api", Lit "skills", Cap]
  , rt "GET"    [Lit "api", Lit "repos"]
  , rt "POST"   [Lit "api", Lit "repos"]
  , rt "GET"    [Lit "api", Lit "repos", Cap]
  , rt "PUT"    [Lit "api", Lit "repos", Cap]
  , rt "DELETE" [Lit "api", Lit "repos", Cap]
  , rt "GET"    [Lit "api", Lit "repos", Cap, Lit "deploy-key"]
  , rt "POST"   [Lit "api", Lit "repos", Cap, Lit "deploy-key", Lit "generate"]
  , rt "POST"   [Lit "api", Lit "repos", Cap, Lit "check"]
  , rt "GET"    [Lit "api", Lit "repos", Cap, Lit "branches"]
  , rt "GET"    [Lit "api", Lit "secrets"]
  , rt "POST"   [Lit "api", Lit "secrets"]
  , rt "PUT"    [Lit "api", Lit "secrets", Cap]
  , rt "DELETE" [Lit "api", Lit "secrets", Cap]
  , rt "GET"    [Lit "api", Lit "providers"]
  , rt "GET"    [Lit "api", Lit "providers", Lit "all"]
  , rt "POST"   [Lit "api", Lit "providers"]
  , rt "GET"    [Lit "api", Lit "providers", Lit "default"]
  , rt "PUT"    [Lit "api", Lit "providers", Lit "default"]
  , rt "PUT"    [Lit "api", Lit "providers", Cap]
  , rt "DELETE" [Lit "api", Lit "providers", Cap]
  , rt "GET"    [Lit "api", Lit "providers", Cap, Lit "icon"]
  , rt "GET"    [Lit "api", Lit "providers", Cap, Lit "models"]
  , rt "GET"    [Lit "api", Lit "providers", Cap, Lit "models", Cap, Lit "context"]
  , rt "GET"    [Lit "api", Lit "channels"]
  , rt "POST"   [Lit "api", Lit "channels"]
  , rt "PUT"    [Lit "api", Lit "channels", Cap]
  , rt "DELETE" [Lit "api", Lit "channels", Cap]
  , rt "GET"    [Lit "api", Lit "settings", Lit "attachments"]
  , rt "PUT"    [Lit "api", Lit "settings", Lit "attachments"]
  , rt "GET"    [Lit "api", Lit "ui", Lit "state"]
  , rt "PUT"    [Lit "api", Lit "ui", Lit "state"]
  , rt "POST"   [Lit "api", Lit "ui", Lit "custom-models"]
  , rt "POST"   [Lit "api", Lit "ui", Lit "repos"]
  , rt "POST"   [Lit "api", Lit "tabs", Lit "new"]
  , rt "POST"   [Lit "api", Lit "sessions", Lit "new"]
  , rt "POST"   [Lit "api", Lit "sessions", Cap, Lit "new"]
  , rt "POST"   [Lit "api", Lit "tabs", Cap, Lit "close"]
  , rt "POST"   [Lit "api", Lit "tabs", Cap, Lit "rename"]
  , rt "POST"   [Lit "api", Lit "tabs", Cap, Lit "dismiss"]
  , rt "POST"   [Lit "api", Lit "tabs", Cap, Lit "acknowledge"]
  , rt "POST"   [Lit "api", Lit "tabs", Cap, Lit "release"]
  , rt "POST"   [Lit "api", Lit "tabs", Cap, Lit "destroy"]
  , rt "POST"   [Lit "api", Lit "adopt"]
  , rt "GET"    [Lit "api", Lit "files"]
  , rt "GET"    [Lit "api", Lit "files", Lit "content"]
  , rt "GET"    [Lit "api", Lit "files", Lit "download"]
  , rt "GET"    [Lit "api", Lit "files", Lit "stat"]
  , rt "GET"    [Lit "api", Lit "files", Lit "download", Lit "manifest"]
  , rt "GET"    [Lit "api", Lit "files", Lit "download", Lit "chunk"]
  , rt "GET"    [Lit "api", Lit "files", Lit "site", Cap, Rest]
  , rt "POST"   [Lit "api", Lit "files", Lit "site-preview"]
  , rt "GET"    [Lit "api", Lit "openapi.json"]
  , rt "GET"    [Lit "api", Lit "openapi"]
  , rt "GET"    [Lit "api", Lit "cron"]
  , rt "POST"   [Lit "api", Lit "cron"]
  , rt "GET"    [Lit "api", Lit "cron", Cap]
  , rt "PUT"    [Lit "api", Lit "cron", Cap]
  , rt "DELETE" [Lit "api", Lit "cron", Cap]
  ]

renderDispatchRoute :: DispatchRoute -> Text
renderDispatchRoute route =
  drMethod route <> " /" <> T.intercalate "/" (map seg (drPath route))
  where
    seg (Lit t) = t
    seg Cap     = ":capture"
    seg Rest    = ":rest"

renderMethodAndPath :: Text -> [RouteSeg] -> Text
renderMethodAndPath m p = m <> " /" <> T.intercalate "/" (map seg p)
  where
    seg (Lit t) = t
    seg Cap     = ":capture"
    seg Rest    = ":rest"

shadowingPairs :: [DispatchRoute] -> [(DispatchRoute, DispatchRoute)]
shadowingPairs routes =
  [ (earlier, later)
  | (i, earlier) <- zip [0 :: Int ..] routes
  , later <- drop (i + 1) routes
  , drMethod earlier == drMethod later
  , shadows (drPath earlier) (drPath later)
  ]
  where
    shadows :: [RouteSeg] -> [RouteSeg] -> Bool
    shadows pat cand = case (dropRest pat, dropRest cand) of
      (Just patLead, Just candLead) ->
        length patLead <= length candLead && and (zipWith accepts patLead candLead)
      (Just patLead, Nothing) -> length cand >= length patLead && and (zipWith accepts patLead cand)
      (Nothing, Just _) -> length cand <= length pat && and (zipWith accepts pat cand)
      (Nothing, Nothing) -> length pat == length cand && and (zipWith accepts pat cand)
    dropRest :: [RouteSeg] -> Maybe [RouteSeg]
    dropRest segs = case reverse segs of
      (Rest : revLead) -> Just (reverse revLead)
      _                -> Nothing
    accepts :: RouteSeg -> RouteSeg -> Bool
    accepts Cap _             = True
    accepts (Lit a) (Lit b)   = a == b
    accepts (Lit _) Cap       = False
    accepts Rest _            = True
    accepts (Lit _) Rest      = False
