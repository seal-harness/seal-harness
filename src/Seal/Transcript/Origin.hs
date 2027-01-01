{-# LANGUAGE OverloadedStrings #-}
module Seal.Transcript.Origin
  ( originFromSource
  , renderOriginTag
  , annotateOrigins
  ) where

import Data.Text (Text)
import Data.Text qualified as T

import Data.Map.Strict qualified as Map
import Seal.Core.ChannelKind (channelKindToText)
import Seal.Core.MessageSource
  ( MessageSource (..), conversationIdText, userIdText )
import Seal.Providers.Class
  ( ContentBlock (..), Message (..), MessageOrigin (..), Role (..) )

originFromSource :: MessageSource -> MessageOrigin
originFromSource ms = MessageOrigin
  { moChannel = channelKindToText (msChannelKind ms)
  , moUserId = userIdText <$> msUserId ms
  , moConversationId = Just (conversationIdText (msConversationId ms))
  , moPasskeyId = if channelKindToText (msChannelKind ms) == "web"
      then case userIdText <$> msUserId ms of
             Just u  -> Just u
             Nothing -> Map.lookup "passkeyId" (msOpen ms)
      else Map.lookup "passkeyId" (msOpen ms)
  , moClientIp = case Map.lookup "clientIp" (msOpen ms) of
      Just i  -> Just i
      Nothing -> Map.lookup "ip" (msOpen ms)
  }

renderOriginTag :: MessageOrigin -> Text
renderOriginTag o = case moUserId o of
  Just u  -> "[" <> moChannel o <> ":" <> u <> "]"
  Nothing -> "[" <> moChannel o <> "]"

annotateOrigins :: [Message] -> [Message]
annotateOrigins = map annotateOne

annotateOne :: Message -> Message
annotateOne m = case (msgRole m, msgOrigin m) of
  (User, Just o) -> case tagFirstText (renderOriginTag o) (msgContent m) of
    Nothing     -> m
    Just blocks -> m { msgContent = blocks }
  _ -> m

tagFirstText :: Text -> [ContentBlock] -> Maybe [ContentBlock]
tagFirstText tag = go
  where
    go [] = Nothing
    go blocks@(CbAttachment{} : _)
      | not (any isText blocks) = Just (blocks <> [CbText tag])
    go (CbText t : rest)
      | tag `T.isPrefixOf` t = Just (CbText t : rest)
      | otherwise            = Just (CbText (tag <> " " <> t) : rest)
    go (b : rest) = (b :) <$> go rest
    isText = \case
      CbText _ -> True
      _ -> False
