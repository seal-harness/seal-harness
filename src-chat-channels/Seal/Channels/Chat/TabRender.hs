{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Chat.TabRender
  ( TabListRow (..)
  , renderTabListRow
  , tabListRows
  , nameOf
  ) where

import Data.Aeson (Value)
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Channels.Chat.HttpClient (ListsJson (..), TabJson (..))
import Seal.Gateway.Types.Tab (mkTabIndex, tabIndexToText)

data TabListRow = TabListRow
  { tlrIndex :: !Int
  , tlrBusy  :: !Bool
  , tlrRepo  :: Maybe Text
  , tlrName  :: !Text
  } deriving stock (Eq, Show)

renderTabListRow :: TabListRow -> Text
renderTabListRow r =
  renderIndex (tlrIndex r) <> " " <> activity <> repoPart <> ": " <> tlrName r
  where
    activity = if tlrBusy r then "busy" else "idle"
    repoPart = maybe "" (" " <>) (tlrRepo r)

renderIndex :: Int -> Text
renderIndex n = case mkTabIndex n of
  Right i -> tabIndexToText i
  Left _  -> T.pack (show n)

tabListRows :: ListsJson -> [TabListRow]
tabListRows lj = map row (ljTabs lj)
  where
    thinking = ljThinkingSessionIds lj

    row t = TabListRow
      { tlrIndex = tjIndex t
      , tlrBusy  = isBusy t
      , tlrRepo  = mSession t >>= lookupText "repoUrl" >>= repoFromUrl
      , tlrName  = fromMaybe "harness" (nameOf lj t)
      }

    isBusy t = case tjSessionId t of
      Just sid -> sid `elem` thinking
      Nothing  -> tjStatus t == Just "running"

    mSession t = tjSessionId t >>= \sid ->
      case filter (\s -> lookupText "id" s == Just sid) (ljTabSessions lj) of
        (s : _) -> Just s
        []      -> Nothing


nameOf :: ListsJson -> TabJson -> Maybe Text
nameOf lj t = firstNonEmpty
  [ tjLabel t
  , mSession >>= lookupText "description"
  , mSession >>= lookupText "autoSummary"
  , mSession >>= lookupText "firstMessageSnippet"
  , mSession >>= lookupText "agent"
  , Just $ case tjSessionId t of
      Just sid -> "session:" <> T.take 12 sid
      Nothing  -> "harness"
  ]
  where
    mSession = tjSessionId t >>= \sid ->
      case filter (\s -> lookupText "id" s == Just sid) (ljTabSessions lj) of
        (s : _) -> Just s
        []      -> Nothing

repoFromUrl :: Text -> Maybe Text
repoFromUrl raw =
  case lastNonEmpty (T.splitOn "/" (T.dropWhileEnd (== '/') (T.strip raw))) of
    Nothing  -> Nothing
    Just seg -> Just (fromMaybe seg (T.stripSuffix ".git" seg))

lastNonEmpty :: [Text] -> Maybe Text
lastNonEmpty = foldl' (\acc t -> if T.null (T.strip t) then acc else Just t) Nothing

firstNonEmpty :: [Maybe Text] -> Maybe Text
firstNonEmpty = foldr pick Nothing
  where
    pick (Just t) _ | not (T.null (T.strip t)) = Just t
    pick _        acc                          = acc

lookupText :: Text -> Value -> Maybe Text
lookupText k val = case val of
  A.Object o -> case KeyMap.lookup (Key.fromText k) o of
    Just (A.String t) -> Just t
    _                 -> Nothing
  _ -> Nothing
