{-# LANGUAGE OverloadedStrings #-}
-- | The SESSION_MANAGE @search@ input schema and its pure filter layer.
--
-- This module exists so the search options have ONE definition. Before it,
-- the opcode's schema was a flat bag of untyped properties and the only way
-- to learn what a field meant was to read the handler. Now:
--
-- * 'searchInputProperties' is the schema fragment, and every default it
--   names is the same constant the parser applies, so a documented default
--   cannot drift from the real one.
-- * 'parseSearchInput' turns a 'Value' into a 'SessionSearchInput' once, at
--   the boundary; the rest of the opcode works with the typed record.
-- * 'matchesFilters' is the metadata narrowing, exported pure so "each
--   filter narrows correctly" is an id-set assertion rather than a string
--   inspection.
--
-- Two policy decisions, stated once:
--
-- * __Reject versus clamp.__ @from@, @since@, @before@, @sessions@ and
--   @archived@ REJECT a bad value; @limit@ CLAMPS. A clamped limit still
--   expresses the caller's intent, but a rejected @from@ cannot silently
--   widen to @any@ — a model that asked for human text and received
--   assistant text under a filter it believes is human-only is exactly the
--   requirements' DoD 2 failing.
-- * __Dates are UTC days.__ The rendered @last active@ timestamps are UTC
--   ('Seal.ISA.Ops.Session.renderSessionMeta'), so UTC is the only choice
--   that lets the agent check a date against the timestamps it is reading.
--   @since@ is inclusive of the day; @before@ is exclusive, so "on or
--   before X" is asked for as @before: X+1 day@.
--
-- __The archived scope is NOT part of 'matchesFilters'.__ It cannot be: a
-- session's archived state is a marker file, not a 'SessionMeta' field, so
-- the only way to honour the scope is to enumerate the requested store in
-- the first place. 'matchesFilters' therefore only receives metas the
-- caller already scoped, and the "@sessions@ versus @archived@" interaction
-- is enforced there. 'sfArchived' is deliberately absent rather than
-- carried and ignored — a field that looks load-bearing and is not is how
-- a filter silently stops filtering.
module Seal.ISA.Ops.Session.SearchSchema
  ( -- * Input
    SessionSearchInput (..)
  , ArchivedScope (..)
  , defaultSearchInput
  , parseSearchInput
  , authorizeSearchInput
    -- * Filters
  , SearchFilters (..)
  , defaultSearchFilters
  , searchFiltersOf
  , matchesFilters
    -- * Schema
  , searchInputProperties
    -- * Limits and parsing
  , searchLimitDefault
  , searchLimitMax
  , searchQueryMaxChars
  , parseSearchDay
    -- * Shared constants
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

-- | The zero timestamp, for a synthesised record that has no real one.
zeroTime :: UTCTime
zeroTime = UTCTime (toEnum 0) 0

-- ---------------------------------------------------------------------------
-- Limits
-- ---------------------------------------------------------------------------

-- | Result rows rendered when the caller does not say.
searchLimitDefault :: Int
searchLimitDefault = 20

-- | Hard ceiling on result rows. A row is a SESSION — a header plus up to
-- three snippets — so this is already a large reply.
searchLimitMax :: Int
searchLimitMax = 50

-- | Cap on the query text. A multi-megabyte query makes each
-- @toCaseFold@/@isInfixOf@ superlinear per block, so it is refused rather
-- than quietly truncated.
searchQueryMaxChars :: Int
searchQueryMaxChars = 500

-- ---------------------------------------------------------------------------
-- Archived scope
-- ---------------------------------------------------------------------------

-- | Which session store to enumerate.
--
-- The frozen requirement pins the NAME @archived@ and these three values, so
-- the property accepts a string OR the legacy boolean: @handleList@ keeps
-- reading the boolean unchanged, and only @search@ interprets either shape.
-- Renaming the option would have been a scope change on an approved
-- baseline.
data ArchivedScope
  = ArchivedActive
  | ArchivedArchived
  | ArchivedBoth
  deriving stock (Eq, Show)

-- ---------------------------------------------------------------------------
-- Input
-- ---------------------------------------------------------------------------

-- | A parsed, validated search request.
data SessionSearchInput = SessionSearchInput
  { ssiQuery :: !Text
  , ssiFrom :: !AuthorFilter
  , ssiSessions :: ![SessionId]
  , ssiSessionsGiven :: !Bool
    -- ^ Distinguishes "no @sessions@ restriction" from "the caller passed
    -- @[]@", which selects nothing. Collapsing them would turn
    -- @sessions: []@ into "search everything" — the opposite of the ask.
  , ssiRepo :: !(Maybe Text)
  , ssiChannel :: !(Maybe Text)
  , ssiAgent :: !(Maybe Text)
  , ssiSince :: !(Maybe UTCTime)
    -- ^ UTC midnight of the named day, inclusive.
  , ssiBefore :: !(Maybe UTCTime)
    -- ^ UTC midnight of the day AFTER the named day, exclusive — so the
    -- named day is included.
  , ssiArchived :: !ArchivedScope
  , ssiIncludeChildren :: !Bool
  , ssiLimit :: !Int
  } deriving stock (Eq, Show)

-- | Everything absent: the documented defaults.
defaultSearchInput :: Text -> SessionSearchInput
defaultSearchInput q = SessionSearchInput
  { ssiQuery = T.strip q
  , ssiFrom = FilterAny
  , ssiSessions = []
  , ssiSessionsGiven = False
  , ssiRepo = Nothing
  , ssiChannel = Nothing
  , ssiAgent = Nothing
  , ssiSince = Nothing
  , ssiBefore = Nothing
  , ssiArchived = ArchivedActive
  , ssiIncludeChildren = False
  , ssiLimit = searchLimitDefault
  }

-- | Parse and validate a search request.
--
-- Every 'Left' message names the field and the accepted shape, because the
-- only consumer is a model choosing arguments.
parseSearchInput :: Value -> Either Text SessionSearchInput
parseSearchInput v = do
  q <- queryField v
  from' <- parseFrom v
  (sessions, sessionsGiven) <- parseSessions v
  since <- parseDayField v "since"
  before <- parseDayField v "before"
  archived <- parseArchived v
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
    , ssiArchived = archived
    , ssiIncludeChildren = includeChildren == Just True
    , ssiLimit = clampLimit limit
    }

-- | Authorize-time validation. Separate from the parse so the gate runs
-- before any work happens.
authorizeSearchInput :: Value -> Either Text ()
authorizeSearchInput v = do
  si <- parseSearchInput v
  if T.length (ssiQuery si) > searchQueryMaxChars
    then Left ("search: query is longer than "
                <> T.pack (show searchQueryMaxChars)
                <> " characters; use a shorter phrase")
    else Right ()

-- ---------------------------------------------------------------------------
-- Field parsers
-- ---------------------------------------------------------------------------

queryField :: Value -> Either Text Text
queryField v = do
  mq <- optionalField v "query"
  case mq of
    Nothing -> Left "search requires {query:string}"
    Just t
      | T.null (T.strip t) -> Left "search: query is empty"
      | otherwise -> Right (T.strip t)

-- | @user@, @assistant@ or @any@. An unknown value REJECTS rather than
-- defaulting — see the module header.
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

-- | The @sessions@ id list and whether it was given at all.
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

-- | @since@/@before@ as a @YYYY-MM-DD@ day, returned as UTC midnight.
parseDayField :: Value -> Text -> Either Text (Maybe UTCTime)
parseDayField v key = do
  mt <- optionalField v key
  case mt of
    Nothing -> Right Nothing
    Just t -> case parseSearchDay t of
      Nothing -> Left ("search: " <> key <> "=" <> t
                        <> " is not a date; use YYYY-MM-DD (UTC day boundaries)")
      Just d -> Right (Just (UTCTime d 0))

-- | Parse @YYYY-MM-DD@ into a 'Day'.
--
-- The shape is checked first so a bare number or a full datetime is
-- rejected rather than half-parsed, and 'parseTimeM' returns 'Nothing' on a
-- bad date instead of throwing.
parseSearchDay :: Text -> Maybe Day
parseSearchDay t
  | not (validDayShape t) = Nothing
  | otherwise = parseTimeM True defaultTimeLocale "%Y-%m-%d" (T.unpack t)

-- | Exactly @dddd-dd-dd@.
validDayShape :: Text -> Bool
validDayShape t =
  let s = T.unpack t
  in length s == 10
       && all isDigit (take 4 s)
       && s !! 4 == '-'
       && all isDigit (take 2 (drop 5 s))
       && s !! 7 == '-'
       && all isDigit (drop 8 s)

-- | @archived@ as a string or the legacy boolean.
-- | @archived@ accepts a string OR the legacy boolean, so it is inspected
-- raw: 'optionalField' would insist on one type.
parseArchived :: Value -> Either Text ArchivedScope
parseArchived v = case lookupKey v "archived" of
  Nothing -> Right ArchivedActive
  Just (String t) -> case t of
    "active" -> Right ArchivedActive
    "archived" -> Right ArchivedArchived
    "both" -> Right ArchivedBoth
    other -> Left ("search: unknown archived=" <> other
                    <> " (accepted: active, archived, both)")
  Just (Bool True) -> Right ArchivedArchived
  Just (Bool False) -> Right ArchivedActive
  Just other -> Left ("search: archived must be a string "
                       <> "(active|archived|both) or a boolean (got "
                       <> describeValue other <> ")")

clampLimit :: Maybe Int -> Int
clampLimit Nothing = searchLimitDefault
clampLimit (Just n) = max 1 (min searchLimitMax n)

-- ---------------------------------------------------------------------------
-- Filters
-- ---------------------------------------------------------------------------

-- | The pure narrowing predicate's inputs. See the module header for why
-- the archived scope is not among them.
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

-- | No narrowing at all.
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

-- | Project a parsed input onto the filter predicate.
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

-- | Does this session survive the caller's filters?
--
-- The @lineage@ is subtracted HERE rather than later, so a session named
-- explicitly in @sessions@ is still excluded when it is the caller or an
-- ancestor: @sessions@ NARROWS, it never widens.
--
-- A child session is identified by its parent link and is excluded unless
-- @include_children@ is set (the requirements' DoD 10 as a default). Its
-- metadata also carries @smAgent = Nothing@ and @smDescription = Nothing@,
-- so the agent filter can never match one — stated rather than silently
-- impossible.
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

-- ---------------------------------------------------------------------------
-- Schema
-- ---------------------------------------------------------------------------

-- | The @search@-specific schema properties, as pairs so the consolidated
-- opcode can splice them into its own object.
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
  , fromText "archived" .= object
      [ "type" .= ("string" :: Text)
      , "enum" .= (["active", "archived", "both"] :: [Text])
      , "description" .= ("Search scope (search): active (default) = live "
          <> "sessions, archived = archived only, both = both. Also accepts "
          <> "the legacy boolean: true = archived, false = active. For "
          <> "list it stays boolean: true = archived sessions." :: Text)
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

-- ---------------------------------------------------------------------------
-- Small JSON helpers
-- ---------------------------------------------------------------------------

-- | Read a field as @Just value@ when present and correctly typed,
-- @Nothing@ when absent, and a 'Left' when present with the WRONG TYPE.
--
-- The three-way split is the whole point. Collapsing "malformed" into
-- "absent" silently widens a search: @sessions: "<id>"@ would become "no
-- sessions restriction" (the entire store) and @from: 5@ would become
-- @any@. Both are the opposite of what was asked, and neither is visible in
-- the reply.
optionalField :: FromJSON a => Value -> Text -> Either Text (Maybe a)
optionalField v key =
  case lookupKey v key of
    Nothing -> Right Nothing
    Just raw -> case parseMaybe parseJSON raw of
      Just x -> Right (Just x)
      Nothing -> Left ("search: " <> key <> " must be "
                        <> expectedShape key <> " (got " <> describeValue raw <> ")")

-- | The raw 'Value' for a key, or 'Nothing' when the key is absent.
lookupKey :: Value -> Text -> Maybe Value
lookupKey v key =
  case v of
    Object o -> lookupObjectKey o key
    _ -> Nothing

lookupObjectKey :: Object -> Text -> Maybe Value
lookupObjectKey o key = KeyMap.lookup (fromText key) o

-- | The shape a field expects, for an actionable error message.
expectedShape :: Text -> Text
expectedShape key
  | key == "include_children" = "a boolean"
  | key == "limit" = "an integer"
  | key == "sessions" = "an array of strings"
  | key `elem` ["from", "archived", "repo", "channel", "agent", "since", "before"]
  = "a string"
  | otherwise = "the documented type"

-- | A short description of what was actually supplied.
describeValue :: Value -> Text
describeValue val = case val of
  String _ -> "a string"
  Number _ -> "a number"
  Bool _ -> "a boolean"
  Array _ -> "an array"
  Object _ -> "an object"
  Null -> "null"

