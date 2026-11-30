{-# LANGUAGE OverloadedStrings #-}
-- | The Problems routes: @GET /api/problems@.
--
-- The reply carries only Seal's own values: ids, fixed codes and sentences,
-- counts and times. A failure's own text is never in the Problems list, so it
-- can't be here either.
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
  , announceProblems
  , restoreFailedSessions
  ) where

import Data.Aeson (Value, object, (.=))
import Data.Either (rights)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.ByteString (ByteString)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime)
import Data.Time.Format.ISO8601 (iso8601ParseM, iso8601Show)
import System.Directory (doesDirectoryExist)
import System.FilePath ((</>))
import Text.Read (readMaybe)

import Seal.Config.Paths (SealPaths, sessionsRoot)
import Seal.Cron.Store (CronStore (..))
import Seal.Core.Types (SessionId, mkSessionId)
import Seal.Cron.Types (CronJob (..), mkCronJobId)
import Seal.Gateway.Broadcast (broadcastProblemsChanged)
import Seal.Gateway.Health (HealthSources)
import Seal.Gateway.StreamBroker (StreamBroker, setFailedSessions)
import Seal.Problems (ProblemsHandle, readProblemsState)
import Seal.Problems.Model

-- | What the Problems routes need from the running gateway.
data ProblemsDeps = ProblemsDeps
  { _problemsDeps_handle :: ProblemsHandle
  , _problemsDeps_health :: HealthSources
    -- ^ What the health checks read.
  , _problemsDeps_healthChanged :: IO ()
    -- ^ Call after something a health check reads changed; sends the
    -- @health@ frame if the summary is different.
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
-- Every problem is unresolved until problems can be resolved.
problemsPage :: ListQuery -> ProblemsState -> ProblemsPage
problemsPage q st = ProblemsPage
  { _problemsPage_items = page
  , _problemsPage_nextBefore =
      if length afterCursor > limit && limit > 0
        then cursorOf <$> lastOf page
        else Nothing
  , _problemsPage_unresolved = length unresolved
  , _problemsPage_resolved = 0
  , _problemsPage_unresolvedSince = (\_ -> length (filter isSince unresolved)) <$> _listQuery_since q
  }
  where
    limit = _listQuery_limit q
    unresolved = problemsNewestFirst st
    listed = case _listQuery_state q of
      ListUnresolved -> unresolved
      ListResolved -> []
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
  , "resolved" .= (Nothing :: Maybe Value)
  ]
  where
    src = _problem_source p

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

-- | Tell every browser the list changed ('broadcastProblemsChanged'). Used
-- as the Problems handle's listener, so it runs only after a saved change.
announceProblems :: StreamBroker -> ProblemsState -> IO ()
announceProblems broker st =
  broadcastProblemsChanged broker (_problemsState_version st)
    (length (problemsNewestFirst st)) (failedSessionIds st)

-- | At start-up, mark the sessions with an unresolved problem, without
-- telling anyone (nobody is connected yet).
restoreFailedSessions :: StreamBroker -> ProblemsState -> IO ()
restoreFailedSessions broker st = setFailedSessions broker (failedSessionIds st)

failedSessionIds :: ProblemsState -> Set SessionId
failedSessionIds st =
  Set.fromList (rights (map mkSessionId (Set.toList (_problemsState_failedSessions st))))
