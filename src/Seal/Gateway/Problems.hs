{-# LANGUAGE OverloadedStrings #-}
-- | The Problems routes: @GET /api/problems@ and
-- @POST /api/problems/:id/resolve@.
--
-- The reply carries Seal's own values: ids, fixed codes and sentences,
-- counts and times. A failure's own text appears only as an item's
-- @detail@, which was cleaned of secrets ('Seal.Security.Scrub') before it
-- was saved. Like every route here it is behind the sign-in.
--
-- Resolving by hand is for a person only: a browser signed in with a
-- passkey, or the local app while access control is off. Who asked is
-- decided from how the gateway authenticated the request
-- ('Seal.Gateway.AccessControl.accessControlCaller'), never from anything
-- the request says about itself.
module Seal.Gateway.Problems
  ( ProblemsDeps (..)
  , ListState (..)
  , ListQuery (..)
  , parseListQuery
  , ProblemsPage (..)
  , problemsPage
  , problemsListJson
  , problemsSources
  , handleProblemsList
  , handleProblemResolve
  , announceProblems
  ) where

import Data.Aeson (Value, object, (.=))
import Data.ByteString (ByteString)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime)
import Data.Time.Format.ISO8601 (iso8601ParseM, iso8601Show)
import Network.HTTP.Types (Status, status200, status403, status404)
import Network.Wai (Request)
import System.Directory (doesDirectoryExist)
import System.FilePath ((</>))
import Text.Read (readMaybe)

import Seal.Config.Paths (SealPaths, sessionsRoot)
import Seal.Cron.Store (CronStore (..))
import Seal.Cron.Types (CronJob (..), mkCronJobId)
import Seal.Gateway.AccessControl (RequestCaller, callerIsPerson)
import Seal.Gateway.ApiError (ApiErrorCode (..), apiErrorJson)
import Seal.Gateway.Broadcast (broadcastProblemsChanged)
import Seal.Gateway.Health (HealthSources)
import Seal.Gateway.StreamBroker (StreamBroker)
import Seal.Problems (ProblemsHandle, ResolveOutcome (..), readProblemsState, resolveProblem)
import Seal.Problems.Model

-- | What the Problems routes need from the running gateway.
data ProblemsDeps = ProblemsDeps
  { _problemsDeps_handle :: ProblemsHandle
  , _problemsDeps_health :: HealthSources
    -- ^ What the health checks read.
  , _problemsDeps_healthChanged :: IO ()
    -- ^ Call after something a health check reads changed; sends the
    -- @health@ frame if the summary is different.
  , _problemsDeps_caller :: Request -> IO RequestCaller
    -- ^ How the gateway authenticated a request.
  }

-- | Which list is asked for.
data ListState = ListUnresolved | ListResolved
  deriving stock (Eq, Show)

-- | A list request: @state@, @since@, @limit@ and @before@.
data ListQuery = ListQuery
  { _listQuery_state :: !ListState
  , _listQuery_since :: !(Maybe UTCTime)
    -- ^ Only problems whose last failure is later.
  , _listQuery_limit :: !Int
    -- ^ 0 to 200; 0 returns the counts only.
  , _listQuery_before :: !(Maybe (UTCTime, Text))
    -- ^ Continue after this item: its last failure time and id.
  }
  deriving stock (Eq, Show)

-- | Read the query string. An unreadable value is refused rather than
-- ignored, so a client never gets a different list than it asked for.
parseListQuery :: [(ByteString, Maybe ByteString)] -> Either Text ListQuery
parseListQuery qs = do
  st <- case param "state" of
    Nothing -> Right ListUnresolved
    Just "unresolved" -> Right ListUnresolved
    Just "resolved" -> Right ListResolved
    Just _ -> Left "state must be unresolved or resolved"
  since <- traverse (parseTime "since") (param "since")
  limit <- case param "limit" of
    Nothing -> Right 50
    Just t -> case readMaybe (T.unpack t) of
      Just n | n >= 0 && n <= 200 -> Right n
      _ -> Left "limit must be a number from 0 to 200"
  before <- traverse parseCursor (param "before")
  pure ListQuery
    { _listQuery_state = st
    , _listQuery_since = since
    , _listQuery_limit = limit
    , _listQuery_before = before
    }
  where
    param k = case lookup k qs of
      Just (Just v) -> Just (TE.decodeUtf8Lenient v)
      _ -> Nothing
    parseTime name t = maybe (Left (name <> " must be an ISO 8601 time")) Right
      (iso8601ParseM (T.unpack t))
    parseCursor t = case T.breakOn "|" t of
      (at, rest) | Just pid <- T.stripPrefix "|" rest, not (T.null pid) ->
        (, pid) <$> parseTime "before" at
      _ -> Left "before must be a cursor from nextBefore"

-- | One page of the list.
data ProblemsPage = ProblemsPage
  { _problemsPage_items :: ![Problem]
  , _problemsPage_nextBefore :: !(Maybe Text)
  , _problemsPage_unresolved :: !Int
  , _problemsPage_resolved :: !Int
  , _problemsPage_unresolvedSince :: !(Maybe Int)
  }
  deriving stock (Eq, Show)

-- | The page a query asks for. Ordered by last failure, newest first; @since@
-- and @before@ both filter on that order, so paging works with either.
problemsPage :: ListQuery -> ProblemsState -> ProblemsPage
problemsPage q st = ProblemsPage
  { _problemsPage_items = page
  , _problemsPage_nextBefore =
      if length afterCursor > limit && limit > 0
        then cursorOf <$> lastOf page
        else Nothing
  , _problemsPage_unresolved = length unresolved
  , _problemsPage_resolved = length resolved
  , _problemsPage_unresolvedSince = (\_ -> length (filter isSince unresolved)) <$> _listQuery_since q
  }
  where
    limit = _listQuery_limit q
    unresolved = unresolvedNewestFirst st
    resolved = resolvedNewestFirst st
    listed = case _listQuery_state q of
      ListUnresolved -> unresolved
      ListResolved -> resolved
    isSince p = maybe True (_problem_lastAt p >) (_listQuery_since q)
    isAfter p = maybe True (after (sortKey p)) (_listQuery_before q)
    afterCursor = filter isAfter (filter isSince listed)
    page = take limit afterCursor
    cursorOf p = T.pack (iso8601Show (_problem_lastAt p)) <> "|" <> _problem_id p
    lastOf xs = case reverse xs of
      (x : _) -> Just x
      [] -> Nothing
    sortKey p = (_problem_lastAt p, _problem_id p)
    -- In list order (newest first, then by id), is @k@ after the cursor?
    after (t, i) (ct, ci) = t < ct || (t == ct && i > ci)

-- | The kinds of failure this server records. The app words its intro and
-- empty state from this list and never names a kind that isn't in it.
problemsSources :: [Text]
problemsSources = [sourceKindWire SourceSession, sourceKindWire SourceSchedule]

-- | The reply for a page, given whether each item's source still exists.
problemsListJson :: ListQuery -> ProblemsState -> ProblemsPage -> [Bool] -> Value
problemsListJson q st page available = object
  ( [ "version" .= _problemsState_version st
    , "counts" .= object
        ( [ "unresolved" .= _problemsPage_unresolved page
          , "resolved" .= _problemsPage_resolved page ]
          <> maybe [] (\n -> ["unresolvedSince" .= n]) (_problemsPage_unresolvedSince page) )
    , "sources" .= problemsSources
    ]
    <> if _listQuery_limit q == 0
         then []
         else [ "items" .= zipWith itemJson (_problemsPage_items page) available
              , "nextBefore" .= _problemsPage_nextBefore page ] )

itemJson :: Problem -> Bool -> Value
itemJson p available = object
  [ "id" .= _problem_id p
  , "state" .= ("unresolved" :: Text)
  , "source" .= object
      [ "kind" .= sourceKindWire (_problemSource_kind src)
      , "id" .= _problemSource_id src
      , "label" .= _problemSource_label src
      , "available" .= available
      ]
  , "cause" .= object
      [ "code" .= problemCodeWire (_problem_code p)
      , "headline" .= problemHeadline (_problem_code p)
      ]
  , "startedBy" .= startedByWire (_problem_startedBy p)
  , "firstAt" .= _problem_firstAt p
  , "lastAt" .= _problem_lastAt p
  , "count" .= _problem_count p
  , "sessionId" .= _problem_sessionId p
  , "entryId" .= _problem_entryId p
  , "ref" .= _problem_ref p
  , "providerType" .= _problem_providerType p
  , "detail" .= _problem_detail p
  , "resolved" .= fmap resolutionJson (_problem_resolved p)
  , "reopenedAfter" .= _problem_reopenedAfter p
  ]
  where
    src = _problem_source p

-- | How a problem was resolved: when, and whether a person marked it or the
-- same thing worked again.
resolutionJson :: Resolution -> Value
resolutionJson r = object
  [ "at" .= _resolution_at r
  , "how" .= resolvedHowWire (_resolution_how r)
  ]

-- | Does the session or schedule a problem belongs to still exist? A
-- schedule counts only if it is the same one: same id and creation time.
sourceExists :: SealPaths -> CronStore -> ProblemSource -> IO Bool
sourceExists paths store src = case _problemSource_kind src of
  SourceSession
    | safeName (_problemSource_id src) ->
        doesDirectoryExist (sessionsRoot paths </> T.unpack (_problemSource_id src))
    | otherwise -> pure False
  SourceSchedule -> case mkCronJobId (_problemSource_id src) of
    Left _ -> pure False
    Right jid -> do
      mJob <- csRead store jid
      pure (maybe False (\j -> Just (cjCreatedAt j) == _problemSource_createdAt src) mJob)
  where
    -- A session id is Seal's own; refuse anything that could leave the
    -- sessions folder all the same.
    safeName t = not (T.null t) && not (T.any (`elem` ("/\\" :: String)) t) && t /= "." && t /= ".."

-- | @GET /api/problems@.
handleProblemsList
  :: ProblemsHandle -> SealPaths -> CronStore -> [(ByteString, Maybe ByteString)]
  -> IO (Either Text Value)
handleProblemsList h paths store qs = case parseListQuery qs of
  Left err -> pure (Left err)
  Right q -> do
    st <- readProblemsState h
    let page = problemsPage q st
    available <- traverse (sourceExists paths store . _problem_source) (_problemsPage_items page)
    pure (Right (problemsListJson q st page available))

-- | @POST /api/problems/:id/resolve@: mark a problem resolved, for a person
-- only. Resolving one already resolved is not an error: the answer says so
-- and carries the problem as it was resolved. Every open page hears of the
-- change through the list's live frame.
handleProblemResolve
  :: ProblemsHandle -> SealPaths -> CronStore -> RequestCaller -> Text -> UTCTime
  -> IO (Status, Value)
handleProblemResolve h paths store caller pid now
  | not (callerIsPerson caller) = pure (status403, apiErrorJson ErrPersonRequired
      "only a person signed in to this browser can mark a problem resolved")
  | otherwise = do
      outcome <- resolveProblem h pid now
      case outcome of
        NoSuchProblem -> pure (status404, apiErrorJson ErrNotFound "there is no such problem")
        Resolved p -> answer False p
        AlreadyResolved p -> answer True p
  where
    answer already p = do
      st <- readProblemsState h
      available <- sourceExists paths store (_problem_source p)
      pure (status200, object
        [ "already" .= already
        , "version" .= _problemsState_version st
        , "item" .= itemJson p available
        ])

-- | Tell every browser the list changed ('broadcastProblemsChanged'). Used
-- as the Problems handle's listener, so it runs only after a saved change.
announceProblems :: StreamBroker -> ProblemsState -> IO ()
announceProblems broker st =
  broadcastProblemsChanged broker (_problemsState_version st)
    (length (unresolvedNewestFirst st)) (length (resolvedNewestFirst st))
