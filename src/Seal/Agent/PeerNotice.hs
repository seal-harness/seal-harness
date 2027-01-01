{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.PeerNotice
  ( PeerState (..)
  , PeerQuestion (..)
  , PeerNotice (..)
  , peerNoticeMessage
  , gateOpcodeOf
  , resultTextFor
  ) where

import Data.Char (GeneralCategory (..), generalCategory, isAsciiLower, isAsciiUpper, isDigit)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Core.Types (SessionId, sessionIdText)

data PeerState
  = PeerIdle
  | PeerAsking
  | PeerFailed
  deriving stock (Eq, Show)

data PeerQuestion = PeerQuestion
  { pqText       :: !(Maybe Text)
  , pqGateOpcode :: !(Maybe Text)
  } deriving stock (Eq, Show)

data PeerNotice = PeerNotice
  { pnPeer     :: !SessionId
  , pnTitle    :: !(Maybe Text)
  , pnAgent    :: !(Maybe Text)
  , pnState    :: !PeerState
  , pnReply    :: !(Maybe Text)
  , pnQuestion :: !(Maybe PeerQuestion)
  , pnCause    :: !(Maybe Text)
  } deriving stock (Eq, Show)

peerNoticeMessage :: PeerNotice -> Text
peerNoticeMessage n =
  T.intercalate "\n" (header : agentLine : body) <> "\n"
  where
    sid = sessionIdText (pnPeer n)
    stateWord = case pnState n of
      PeerIdle   -> " is waiting for input"
      PeerAsking -> " is waiting for an answer"
      PeerFailed -> " failed"
    header = "[session " <> sid <> titled <> stateWord <> "]"
    titled = case fmap cleanTitle (pnTitle n) of
      Just t | not (T.null t) -> " \"" <> t <> "\""
      _ -> case agent n of
             Just a  -> " " <> a
             Nothing -> ""
    agentLine = "agent=" <> fromMaybe "" (agent n) <> " child_session=" <> sid
    body = case pnState n of
      PeerIdle   -> idleBody n
      PeerAsking -> askingBody n
      PeerFailed -> failedBody n

idleBody :: PeerNotice -> [Text]
idleBody n =
  [ "It finished its turn and has nobody to answer."
  , ""
  ] <> replyBlock n
  <> [ ""
     , "Reply with SESSION_SEND to " <> sessionIdText (pnPeer n)
       <> ", or NO_REPLY if no action is needed."
     ]

askingBody :: PeerNotice -> [Text]
askingBody n = case pnQuestion n of
  Just q | Just op <- pqGateOpcode q -> gateBody (Just (cleanField op))
  Just q | Just t <- pqText q -> questionBody (pnPeer n) t
  _ -> gateBody Nothing

gateBody :: Maybe Text -> [Text]
gateBody mOp =
  [ "It is waiting for approval to run " <> name
    <> " and cannot continue until a person"
  , "approves it. You cannot approve it for them."
  , ""
  , "NO_REPLY."
  ]
  where
    name = case mOp of
      Just o | not (T.null o) -> o
      _                       -> "an approval"

questionBody :: SessionId -> Text -> [Text]
questionBody sid q =
  [ "It asked a question and cannot continue until someone answers it."
  , ""
  , "Question (1 open):"
  ] <> prefixedBlock pqQuestionCap (T.strip (cleanField q))
    <> [ ""
       , "Reply with SESSION_SEND mode=\"answer\" to " <> sessionIdText sid
         <> " to answer it,"
       , "or NO_REPLY if the person should answer instead."
       ]

failedBody :: PeerNotice -> [Text]
failedBody n =
  [ "Its last turn failed: " <> cause n <> "."
  , ""
  , "Reply with SESSION_SEND to " <> sessionIdText (pnPeer n)
    <> " to start it again, or NO_REPLY"
  , "if no action is needed."
  ]
  where
    cause p = case fmap cleanField (pnCause p) of
      Just c | not (T.null c) -> c
      _                       -> "unknown error"

replyBlock :: PeerNotice -> [Text]
replyBlock n = case fmap (T.strip . cleanReply) (pnReply n) of
  Just r | not (T.null r) ->
    ["Its last reply:"] <> prefixedBlock replyCap r
  _ -> []

cleanField :: Text -> Text
cleanField = neutralise . T.filter keep . collapseNewlines
  where
    keep c = case generalCategory c of
      Control            -> False
      Format             -> False
      LineSeparator      -> False
      ParagraphSeparator -> False
      _                  -> c /= '\n' && c /= '\r'

collapseNewlines :: Text -> Text
collapseNewlines = T.map (\c -> if c == '\n' || c == '\r' then ' ' else c)

neutralise :: Text -> Text
neutralise = T.map f
  where
    f '[' = '('
    f ']' = ')'
    f '"' = '\''
    f c   = c

cleanTitle :: Text -> Text
cleanTitle = T.strip . cleanField

cleanReply :: Text -> Text
cleanReply = T.filter keep
  where
    keep c = c == '\n' || c == '\t' || case generalCategory c of
      Control            -> False
      Format             -> False
      LineSeparator      -> False
      ParagraphSeparator -> False
      _                  -> True

replyCap :: Int
replyCap = 600

pqQuestionCap :: Int
pqQuestionCap = 240

prefixedBlock :: Int -> Text -> [Text]
prefixedBlock cap t =
  map ("| " <>) (T.lines body) <> ["[content truncated]" | cut]
  where
    (body, cut) = capText cap t

capText :: Int -> Text -> (Text, Bool)
capText cap t
  | T.length t <= cap = (t, False)
  | otherwise = (T.take (cap - T.length truncationMarker) t, True)

truncationMarker :: Text
truncationMarker = "\n[content truncated]"

-- | Pull the opcode out of a confirmation prompt
-- (@\"Allow \<NAME\> \<json>? [y/N] \"@).
--
-- The prompt's JSON is the opcode's tool input, which a notice must never
-- carry, so only the leading token is read, and only from a prompt that is
-- shaped like a gate (it ends @? [y/N]@). Anything else gives 'Nothing'.
gateOpcodeOf :: Text -> Maybe Text
gateOpcodeOf t
  | not (T.isSuffixOf "? [y/N]" (T.strip t)) = Nothing
  | otherwise = case T.words (T.strip t) of
      ("Allow" : name : _) | validOpcode name -> Just name
      _                                        -> Nothing
  where
    validOpcode = T.all (\c -> isAsciiUpper c || isAsciiLower c || isDigit c || c == '_')

resultTextFor :: Bool -> Text
resultTextFor on
  | on = T.unlines
      [ "You will be told when this session stops thinking and is waiting for input."
      , "Use SESSION_GET with the session_id to read its transcript."
      ]
  | otherwise = T.unlines
      [ "You will NOT be told when this session stops thinking — notifications are off for it. Use SESSION_GET with the session_id to read its transcript."
      ]

agent :: PeerNotice -> Maybe Text
agent n = case fmap cleanField (pnAgent n) of
  Just a | not (T.null a) -> Just a
  _                       -> Nothing
