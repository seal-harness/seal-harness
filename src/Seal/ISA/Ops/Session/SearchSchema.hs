{-# LANGUAGE OverloadedStrings #-}
module Seal.ISA.Ops.Session.SearchSchema
  (
    SessionSearchInput (..)
  , parseSearchInput
  , authorizeSearchInput
  , SearchFilters (..)
  , defaultSearchFilters
  , searchFiltersOf
  , matchesFilters
  , searchInputProperties
  , searchLimitDefault
  , searchLimitMax
  , searchQueryMaxChars
  , parseSearchDay
  , lookupKey
  , zeroTime
  ) where

import Data.Aeson (FromJSON (parseJSON), Object, Value (..), object, (.=))
import Data.Aeson.Key (fromText)
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Aeson.Types (Pair, parseMaybe)
import Data.Char (isDigit)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time
  ( Day, UTCTime (..), addDays, defaultTimeLocale, parseTimeM )

import Seal.Agent.Def.Types (bareAgentDefIdText)
import Seal.Core.Types (SessionId, mkSessionId)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Search (AuthorFilter (..))

zeroTime :: UTCTime
zeroTime = UTCTime (toEnum 0) 0

searchLimitDefault :: Int
searchLimitDefault = 20

searchLimitMax :: Int
searchLimitMax = 50

searchQueryMaxChars :: Int
searchQueryMaxChars = 500

data SessionSearchInput = SessionSearchInput
  { ssiQuery :: !Text
  , ssiFrom :: !AuthorFilter
  , ssiSessions :: ![SessionId]
  , ssiSessionsGiven :: !Bool
  , ssiRepo :: !(Maybe Text)
  , ssiChannel :: !(Maybe Text)
  , ssiAgent :: !(Maybe Text)
  , ssiSince :: !(Maybe UTCTime)
  , ssiBefore :: !(Maybe UTCTime)
  , ssiIncludeChildren :: !Bool
  , ssiLimit :: !Int
  } deriving stock (Eq, Show)

parseSearchInput :: Value -> Either Text SessionSearchInput
parseSearchInput v = do
  q <- queryField v
  from' <- parseFrom v
  (sessions, sessionsGiven) <- parseSessions v
  since <- parseDayField v "since"
  before <- parseDayField v "before"
  refuseArchived v
  repo <- optionalField v "repo"
  channel <- optionalField v "channel"
  agent <- optionalField v "agent"
  includeChildren <- optionalField v "include_children"
  limit <- optionalField v "limit"
  pure SessionSearchInput
    { ssiQuery = q
    , ssiFrom = from'
    , ssiSessions = sessions
    , ssiSessionsGiven = sessionsGiven
    , ssiRepo = repo
    , ssiChannel = channel
    , ssiAgent = agent
    , ssiSince = since
    , ssiBefore = fmap (\(UTCTime d _) -> UTCTime (addDays 1 d) 0) before
    , ssiIncludeChildren = includeChildren == Just True
    , ssiLimit = clampLimit limit
    }

authorizeSearchInput :: Value -> Either Text ()
authorizeSearchInput v = do
  si <- parseSearchInput v
  if T.length (ssiQuery si) > searchQueryMaxChars
    then Left ("search: query is longer than "
                <> T.pack (show searchQueryMaxChars)
                <> " characters; use a shorter phrase")
    else Right ()

queryField :: Value -> Either Text Text
queryField v = do
  mq <- optionalField v "query"
  case mq of
    Nothing -> Left "search requires {query:string}"
    Just t
      | T.null (T.strip t) -> Left "search: query is empty"
      | otherwise -> Right (T.strip t)

parseFrom :: Value -> Either Text AuthorFilter
parseFrom v = do
  mf <- optionalField v "from"
  case mf of
    Nothing -> Right FilterAny
    Just ("user" :: Text) -> Right FilterUser
    Just "assistant" -> Right FilterAssistant
    Just "any" -> Right FilterAny
    Just other -> Left ("search: unknown from=" <> other
                         <> " (accepted: user, assistant, any)")

parseSessions :: Value -> Either Text ([SessionId], Bool)
parseSessions v = case lookupKey v "sessions" of
  Nothing -> Right ([], False)
  Just (Array _) -> do
    ms <- optionalField v "sessions"
    case (ms :: Maybe [Text]) of
      Just ts -> do
        sids <- mapM toSid ts
        pure (sids, True)
      Nothing -> Left ("search: sessions must be an array of strings (got "
                        <> describeValue (fromMaybe Null (lookupKey v "sessions"))
                        <> ")")
  Just other -> Left ("search: sessions must be an array of strings (got "
                       <> describeValue other <> ")")
  where
    toSid t = case mkSessionId (T.strip t) of
      Right sid -> Right sid
      Left e -> Left ("search: malformed session id " <> T.pack (show t)
                       <> ": " <> e)

parseDayField :: Value -> Text -> Either Text (Maybe UTCTime)
parseDayField v key = do
  mt <- optionalField v key
  case mt of
    Nothing -> Right Nothing
    Just t -> case parseSearchDay t of
      Nothing -> Left ("search: " <> key <> "=" <> t
                        <> " is not a date; use YYYY-MM-DD (UTC day boundaries)")
      Just d -> Right (Just (UTCTime d 0))

parseSearchDay :: Text -> Maybe Day
parseSearchDay t
  | not (validDayShape t) = Nothing
  | otherwise = parseTimeM True defaultTimeLocale "%Y-%m-%d" (T.unpack t)

validDayShape :: Text -> Bool
validDayShape t =
  let s = T.unpack t
  in length s == 10
       && all isDigit (take 4 s)
       && s !! 4 == '-'
       && all isDigit (take 2 (drop 5 s))
       && s !! 7 == '-'
       && all isDigit (drop 8 s)

refuseArchived :: Value -> Either Text ()
refuseArchived v = case lookupKey v "archived" of
  Nothing -> Right ()
  Just _  -> Left "search: the archived option was removed — every session is searched"

clampLimit :: Maybe Int -> Int
clampLimit Nothing = searchLimitDefault
clampLimit (Just n) = max 1 (min searchLimitMax n)

data SearchFilters = SearchFilters
  { sfFrom :: !AuthorFilter
  , sfSessions :: ![SessionId]
  , sfSessionsGiven :: !Bool
  , sfRepo :: !(Maybe Text)
  , sfChannel :: !(Maybe Text)
  , sfAgent :: !(Maybe Text)
  , sfSince :: !(Maybe UTCTime)
  , sfBefore :: !(Maybe UTCTime)
  , sfIncludeChildren :: !Bool
  } deriving stock (Eq, Show)

defaultSearchFilters :: SearchFilters
defaultSearchFilters = SearchFilters
  { sfFrom = FilterAny
  , sfSessions = []
  , sfSessionsGiven = False
  , sfRepo = Nothing
  , sfChannel = Nothing
  , sfAgent = Nothing
  , sfSince = Nothing
  , sfBefore = Nothing
  , sfIncludeChildren = False
  }

searchFiltersOf :: SessionSearchInput -> SearchFilters
searchFiltersOf si = SearchFilters
  { sfFrom = ssiFrom si
  , sfSessions = ssiSessions si
  , sfSessionsGiven = ssiSessionsGiven si
  , sfRepo = ssiRepo si
  , sfChannel = ssiChannel si
  , sfAgent = ssiAgent si
  , sfSince = ssiSince si
  , sfBefore = ssiBefore si
  , sfIncludeChildren = ssiIncludeChildren si
  }

matchesFilters :: [SessionId] -> SearchFilters -> SessionMeta -> Bool
matchesFilters lineage f m =
  smId m `notElem` lineage
  && childOk
  && sessionsOk
  && repoOk
  && channelOk
  && agentOk
  && sinceOk
  && beforeOk
  where
    childOk = sfIncludeChildren f || isTopLevel m

    sessionsOk
      | not (sfSessionsGiven f) = True
      | otherwise = smId m `elem` sfSessions f

    repoOk = case sfRepo f of
      Nothing -> True
      Just needle ->
        T.toCaseFold needle `T.isInfixOf`
          T.toCaseFold (fromMaybe "" (smRepoUrl m))

    channelOk = case sfChannel f of
      Nothing -> True
      Just needle -> T.toCaseFold needle == T.toCaseFold (smChannel m)

    agentOk = case sfAgent f of
      Nothing -> True
      Just needle -> case smAgent m of
        Nothing -> False
        Just aid -> T.toCaseFold needle == T.toCaseFold (bareAgentDefIdText aid)

    sinceOk = case sfSince f of
      Nothing -> True
      Just t -> smLastActive m >= t

    beforeOk = case sfBefore f of
      Nothing -> True
      Just t -> smLastActive m < t

isTopLevel :: SessionMeta -> Bool
isTopLevel m = case smParent m of
  Nothing -> True
  Just _ -> False

searchInputProperties :: [Pair]
searchInputProperties =
  [ fromText "from" .= object
      [ "type" .= ("string" :: Text)
      , "enum" .= (["user", "assistant", "any"] :: [Text])
      , "description" .= (T.concat
          [ "Which authors to search (search). user = text a HUMAN TYPED — "
          , "excludes assistant prose, tool calls and results, thinking, and "
          , "harness-injected notices. assistant = the assistant's prose "
          , "only. any = everything. Default: any. An unknown value is "
          , "REJECTED, not defaulted." ] :: Text)
      ]
  , fromText "sessions" .= object
      [ "type" .= ("array" :: Text)
      , "items" .= object ["type" .= ("string" :: Text)]
      , "description" .= ("Restrict to these exact session ids (search). "
          <> "Narrows only, never widens: a session in this session's "
          <> "lineage stays excluded, and a child id still needs "
          <> "include_children. [] selects no sessions." :: Text)
      ]
  , fromText "repo" .= object
      [ "type" .= ("string" :: Text)
      , "description" .= ("Case-insensitive SUBSTRING of the session's repo "
          <> "URL (search) — not a glob." :: Text)
      ]
  , fromText "channel" .= object
      [ "type" .= ("string" :: Text)
      , "description" .= ("Exact, case-insensitive channel (search): "
          <> "cli|web|telegram|signal|api|agent|cron. An open set, because "
          <> "delegation uses agent and cron uses cron." :: Text)
      ]
  , fromText "agent" .= object
      [ "type" .= ("string" :: Text)
      , "description" .= ("Agent def id bound to the session (search), bare "
          <> "or repo-qualified." :: Text)
      ]
  , fromText "since" .= object
      [ "type" .= ("string" :: Text)
      , "description" .= ("YYYY-MM-DD only (search). Sessions active ON OR "
          <> "AFTER UTC midnight of that day. A malformed date is REJECTED." :: Text)
      ]
  , fromText "before" .= object
      [ "type" .= ("string" :: Text)
      , "description" .= ("YYYY-MM-DD only (search). Sessions active BEFORE "
          <> "UTC midnight of that day — to include a day, pass the next "
          <> "day. A malformed date is REJECTED." :: Text)
      ]
  , fromText "include_children" .= object
      [ "type" .= ("boolean" :: Text)
      , "description" .= ("Include sub-agent (child) transcripts (search). "
          <> "Default: false." :: Text)
      ]
  , fromText "limit" .= object
      [ "type" .= ("integer" :: Text)
      , "description" .= (T.concat
          [ "Max result SESSIONS to list (search); each row is a header plus "
          , "up to 3 snippets. Default: ", T.pack (show searchLimitDefault)
          , ", max: ", T.pack (show searchLimitMax), ", clamped. For get it "
          , "is max messages: default 50, max 200." ] :: Text)
      ]
  ]

optionalField :: FromJSON a => Value -> Text -> Either Text (Maybe a)
optionalField v key =
  case lookupKey v key of
    Nothing -> Right Nothing
    Just raw -> case parseMaybe parseJSON raw of
      Just x -> Right (Just x)
      Nothing -> Left ("search: " <> key <> " must be "
                        <> expectedShape key <> " (got " <> describeValue raw <> ")")

lookupKey :: Value -> Text -> Maybe Value
lookupKey v key =
  case v of
    Object o -> lookupObjectKey o key
    _ -> Nothing

lookupObjectKey :: Object -> Text -> Maybe Value
lookupObjectKey o key = KeyMap.lookup (fromText key) o

expectedShape :: Text -> Text
expectedShape key
  | key == "include_children" = "a boolean"
  | key == "limit" = "an integer"
  | key == "sessions" = "an array of strings"
  | key `elem` ["from", "repo", "channel", "agent", "since", "before"]
  = "a string"
  | otherwise = "the documented type"

describeValue :: Value -> Text
describeValue val = case val of
  String _ -> "a string"
  Number _ -> "a number"
  Bool _ -> "a boolean"
  Array _ -> "an array"
  Object _ -> "an object"
  Null -> "null"

