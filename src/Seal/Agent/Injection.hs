{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.Injection
  ( Injection (..)
  , injectionMarker
  , classifyInjected
  , isHarnessAuthored
  , idleWakeText
  , checkpointOpenLine
  , checkpointCloseLine
  , Author (..)
  , MessageContext (..)
  , classifyMessage
  , injectionMarkers
  ) where

import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.Text (Text)
import Data.Maybe (isJust)
import Data.Text qualified as T
import GHC.Generics (Generic)

import Seal.Providers.Class
  ( ContentBlock (..), Message (..), Role (..) )

data Injection
  = InContinuation
  | InCompactionCheckpoint
  | InCompletion
  | InSkillFollowUp
  | InIdleWake
  | InPeerNotice
  deriving stock (Eq, Show, Generic)

injectionMarkers :: [Injection]
injectionMarkers =
  [ InContinuation, InCompactionCheckpoint, InCompletion
  , InSkillFollowUp, InIdleWake, InPeerNotice ]

injectionMarker :: Injection -> Text
injectionMarker InContinuation =
  "[System: Your previous response was truncated by the output length \
  \limit. Continue exactly where you left off. Do not restart or repeat \
  \prior text. Finish the answer directly.]"
injectionMarker InCompactionCheckpoint =
  "[harness: conversation checkpoint \8212 0 messages summarized]\n"
    <> "(summary)\n"
    <> checkpointCloseLine
injectionMarker InCompletion = "[subagent "
injectionMarker InSkillFollowUp =
  "Skill loaded. Follow the instructions in the skill above."
injectionMarker InIdleWake = "[harness: idle wake]"
injectionMarker InPeerNotice = "[session x is waiting for input]"

checkpointCloseLine :: Text
checkpointCloseLine =
  "[harness: end conversation checkpoint \8212 continue from it above; \
  \do not repeat work it records as done.]"

checkpointOpenLine :: Text
checkpointOpenLine = "[harness: conversation checkpoint \8212 "

classifyInjected :: Text -> Maybe Injection
classifyInjected t
  | t == injectionMarker InIdleWake = Just InIdleWake
  | checkpointOpenLine `T.isPrefixOf` t
  , checkpointCloseLine `T.isSuffixOf` t = Just InCompactionCheckpoint
  | peerNoticeHeader (firstLine t) = Just InPeerNotice
  | otherwise = case [ i | i <- injectionMarkers, matches i ] of
      (i : _) -> Just i
      []      -> Nothing
  where
    matches InIdleWake = False
    matches InCompactionCheckpoint = False
    matches InPeerNotice = False
    matches i          = injectionMarker i `T.isPrefixOf` t

firstLine :: Text -> Text
firstLine = T.takeWhile (/= '\n')

peerNoticeHeader :: Text -> Bool
peerNoticeHeader line =
  case T.stripPrefix "[session " line of
    Nothing   -> False
    Just rest -> case T.breakOn " " rest of
      (sid, afterSid)
        | not (validSid sid) -> False
        | not (T.null afterSid) -> any (`T.isSuffixOf` line) stateSuffixes
        | otherwise -> False
  where
    stateSuffixes =
      [ " is waiting for input]"
      , " is waiting for an answer]"
      , " failed]"
      ]

validSid :: Text -> Bool
validSid t = not (T.null t)
  && T.all (\c -> isAsciiUpper c || isAsciiLower c || isDigit c || c == '_' || c == '-') t

isHarnessAuthored :: Text -> Bool
isHarnessAuthored = isJust . classifyInjected

idleWakeText :: Text
idleWakeText = injectionMarker InIdleWake

data Author
  = AuthorUser
  | AuthorAssistant
  | AuthorHarness
  | AuthorTool
  | AuthorThinking
  deriving stock (Eq, Show, Generic)

newtype MessageContext = MessageContext
  { mcFirstMessageHarness :: Bool
  } deriving stock (Eq, Show)

classifyMessage :: MessageContext -> Message -> [(Author, ContentBlock)]
classifyMessage ctx msg =
  [ classifyBlock ctx (msgRole msg) b | b <- msgContent msg ]

classifyBlock :: MessageContext -> Role -> ContentBlock -> (Author, ContentBlock)
classifyBlock ctx role block = (author, block)
  where
    author = case block of
      CbText t
        | role == Assistant            -> AuthorAssistant
        | role == User
        , mcFirstMessageHarness ctx    -> AuthorHarness
        | isHarnessAuthored t          -> AuthorHarness
        | otherwise                    -> AuthorUser
      CbThinking _                     -> AuthorThinking
      CbToolUse{}                      -> AuthorTool
      CbToolResult{}                   -> AuthorTool
      CbAttachment{} | role == Assistant -> AuthorAssistant
                     | otherwise         -> AuthorUser
