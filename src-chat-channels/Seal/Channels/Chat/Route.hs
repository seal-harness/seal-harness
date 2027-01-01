{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Chat.Route
  ( ChatRoute (..)
  , RouteError (..)
  , route
  , parseTabFocus
  ) where

import Data.Text (Text)
import Data.Text qualified as T

import Seal.Gateway.Types.Tab
  ( TabIndex, tabIndexFromText )
import Seal.Gateway.Types.TabList
  ( TabSlashCommand (..) )

newtype RouteError = RouteError Text
  deriving stock (Eq, Show)

data ChatRoute
  = ChatFocus TabIndex
  | ChatInject TabIndex Text
  | ChatPlain Text
  | ChatTabCommand TabSlashCommand
  | ChatCurrentTab
  | ChatTabList
  | ChatNewSession Text
  | ChatBackground Text
  | ChatSlash Text
  | ChatLast Text
  deriving stock (Eq, Show)

route :: Text -> Either RouteError ChatRoute
route t
  | T.null t             = Right (ChatPlain t)
  | T.head t /= '/'      = Right (ChatPlain t)
  | otherwise            =
      let rest = T.drop 1 t
          (tok, after) = T.break (== ' ') rest
      in if T.null rest
           then Right (ChatPlain "/")
           else case tabIndexFromText tok of
             Right idx -> Right (focusOrInject idx after)
             Left _ | rest == "tab" ->
                  Right ChatCurrentTab
               | isTabListCmd rest -> Right ChatTabList
               | rest == "new" || T.isPrefixOf "new " rest ->
                  Right (ChatNewSession (stripNewPrefix rest))
               | T.toCaseFold tok == "bg" ->
                  Right (ChatBackground (stripBgPrefix rest))
               | T.toCaseFold tok == "last" ->
                   Right (ChatLast (stripLastPrefix rest))
               | otherwise ->
                  Right (ChatSlash rest)

isTabListCmd :: Text -> Bool
isTabListCmd rest =
  case T.words (T.toCaseFold rest) of
    ["tab", "list"] -> True
    _               -> False

stripNewPrefix :: Text -> Text
stripNewPrefix rest =
  if rest == "new"
    then ""
    else T.drop 1 (snd (T.breakOn " " rest))

stripBgPrefix :: Text -> Text
stripBgPrefix = stripNewPrefix

stripLastPrefix :: Text -> Text
stripLastPrefix = T.strip . stripNewPrefix

focusOrInject :: TabIndex -> Text -> ChatRoute
focusOrInject idx after
  | T.null (T.strip after) = ChatFocus idx
  | otherwise               =
      let payload = T.drop 1 after
      in ChatInject idx payload

parseTabFocus :: Text -> Maybe TabIndex
parseTabFocus body =
  case route body of
    Right (ChatSlash rest) ->
      let parts = T.words (T.toCaseFold rest)
      in case parts of
           ["tab", "focus", idxStr] -> either (const Nothing) Just (tabIndexFromText idxStr)
           _ -> Nothing
    _ -> Nothing

