{-# LANGUAGE OverloadedStrings #-}
-- | The Problems list, as pure data: what one recorded failure says, how
-- failures group into problems, and how the list is rebuilt from the
-- recorded lines.
--
-- == What decides what happened
--
-- The record that says what happened is the source record: the session's
-- @turn-failure@ entry, or the schedule's run row. An 'Occurrence' only
-- points at it (session id, entry id, log reference) and carries a fixed
-- 'ProblemCode'. The code and its sentence never carry error text. The one
-- exception is the occurrence's detail: the failure's own text (a provider's
-- answer, an exception's message), kept so a person can find out what went
-- wrong. It is a 'Scrubbed' value, so it was cleaned of secrets and capped
-- before it got here, and it lives only in this list, never in a transcript.
--
-- == Grouping
--
-- A problem is every occurrence with the same key: source kind, source id,
-- the schedule's creation time (so a new schedule that reuses a deleted
-- one's id starts clean) and the code. A scheduled session's failures are
-- keyed by the schedule, so two nights of the same failure are one problem
-- that happened twice.
--
-- == Rebuilding
--
-- 'replayOccurrences' folds occurrences in any order to the same list: an
-- occurrence whose source record was already counted is ignored, and the
-- newest occurrence decides the problem's pointers.
--
-- == Resolving
--
-- A resolve line closes one problem, by id. Resolving is idempotent: a line
-- for a problem already resolved changes nothing. The same failure after
-- that starts a new problem with the next episode number in its id, which
-- says when the earlier one was resolved. Nothing un-resolves a problem.
module Seal.Problems.Model
  ( -- * Codes
    ProblemCode (..)
  , turnFailureCode
  , problemCodeWire
  , parseProblemCode
  , problemHeadline
  , isProviderCode
    -- * Sources
  , SourceKind (..)
  , sourceKindWire
  , ProblemSource (..)
  , StartedBy (..)
  , startedByWire
  , startedByFor
    -- * Occurrences
  , Occurrence (..)
  , providerTypeOf
  , providerKeyOf
  , entryRecordId
  , runRecordId
  , TurnFailureNotice (..)
  , turnOccurrence
  , noticeOccurrence
  , entryOccurrence
  , runOccurrence
  , switchedOffAfter
  , switchOffOccurrence
    -- * The list
  , Problem (..)
  , ProblemsState (..)
  , emptyProblemsState
  , applyOccurrence
  , replayOccurrences
  , problemKeyText
  , problemsNewestFirst
  , unresolvedNewestFirst
  , resolvedNewestFirst
  , hasRecord
    -- * Resolving
  , ResolvedHow (..)
  , resolvedHowWire
  , Resolution (..)
  , ResolveLine (..)
  , ProblemLine (..)
  , applyResolve
  , applyLine
  , replayLines
  , WorkedAgain (..)
  , problemsWorkedAgain
  ) where

import Control.Applicative ((<|>))
import Data.Aeson
  ( FromJSON (..), ToJSON (..), object, withObject, withText, (.:), (.:?), (.!=), (.=) )
import Data.Aeson.Types (parseMaybe)
import Data.List (find, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Ord (Down (..))
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (NominalDiffTime, UTCTime, addUTCTime)
import Data.Time.Format.ISO8601 (iso8601Show)

import Seal.Core.ChannelKind (ChannelKind (..))
import Seal.Core.MessageSource (MessageSource (..))
import Seal.Core.Types (sessionIdText)
import Seal.Cron.Types (CronJob (..), CronRun (..), CronRunStatus (..), cronJobIdText)
import Seal.Providers.Registry (knownProviders, providerLabel)
import Seal.Security.Crypto (sha256Hash)
import Seal.Security.Scrub (Scrubbed)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Transcript.Entries (EntryRecord (..))
import Seal.Transcript.TurnFailure (FailureCause (..), TurnFailure (..), causeWire, headlineFor, parseCause)

-- ---------------------------------------------------------------------------
-- Codes
-- ---------------------------------------------------------------------------

-- | What went wrong, from a closed list. A turn failure keeps its cause; the
-- type name an internal error may carry is dropped ('turnFailureCode').
data ProblemCode
  = TurnFailed FailureCause
  | ScheduleStartFailed   -- ^ the schedule could not start its run
  | ScheduleInterrupted   -- ^ the run was still going when Seal stopped
  | ScheduleSwitchedOff   -- ^ switched off after repeated failures
  deriving stock (Eq, Show)

-- | The code for a turn failure. An internal error's type name is dropped:
-- every one reads as @other@.
turnFailureCode :: FailureCause -> ProblemCode
turnFailureCode = \case
  CauseOther _ -> TurnFailed (CauseOther "")
  cause -> TurnFailed cause

-- | The code on the wire. Turn failures use the transcript entry's cause tag,
-- so the list and the session show the same code.
problemCodeWire :: ProblemCode -> Text
problemCodeWire = \case
  TurnFailed (CauseOther _) -> "other"
  TurnFailed cause -> causeWire cause
  ScheduleStartFailed -> "schedule-start-failed"
  ScheduleInterrupted -> "schedule-interrupted"
  ScheduleSwitchedOff -> "schedule-switched-off"

-- | Read a code back. Anything not on the list reads as @other@.
parseProblemCode :: Text -> ProblemCode
parseProblemCode = \case
  "schedule-start-failed" -> ScheduleStartFailed
  "schedule-interrupted" -> ScheduleInterrupted
  "schedule-switched-off" -> ScheduleSwitchedOff
  t -> turnFailureCode (parseCause t)

-- | The fixed sentence for a code.
problemHeadline :: ProblemCode -> Text
problemHeadline = \case
  TurnFailed cause -> headlineFor cause
  ScheduleStartFailed -> "the schedule could not start its run"
  ScheduleInterrupted -> "the run was cut off when Seal stopped"
  ScheduleSwitchedOff -> "the schedule was switched off after repeated failures"

-- | Is this a failure of the model provider: it could not be found, refused
-- the key or the request, did not answer, or answered with an error or
-- nothing usable? Such a failure is over once the provider works again.
isProviderCode :: ProblemCode -> Bool
isProviderCode = \case
  TurnFailed cause -> case cause of
    CauseProviderUnresolved -> True
    CauseProviderRateLimited -> True
    CauseProviderKeyRejected -> True
    CauseProviderTimeout -> True
    CauseProviderUnreachable -> True
    CauseReplyBrokeOff -> True
    CauseProviderError -> True
    CauseUnusableResponse -> True
    _ -> False
  _ -> False

-- ---------------------------------------------------------------------------
-- Sources
-- ---------------------------------------------------------------------------

-- | Where a failure belongs.
data SourceKind = SourceSession | SourceSchedule
  deriving stock (Eq, Ord, Show)

sourceKindWire :: SourceKind -> Text
sourceKindWire = \case
  SourceSession -> "session"
  SourceSchedule -> "schedule"

parseSourceKind :: Text -> Maybe SourceKind
parseSourceKind = \case
  "session" -> Just SourceSession
  "schedule" -> Just SourceSchedule
  _ -> Nothing

-- | The thing that failed, as it was when the failure was recorded.
data ProblemSource = ProblemSource
  { _problemSource_kind :: !SourceKind
  , _problemSource_id :: !Text
  , _problemSource_label :: !(Maybe Text)
    -- ^ The schedule's name; 'Nothing' for a session.
  , _problemSource_createdAt :: !(Maybe UTCTime)
    -- ^ The schedule's creation time, part of the key.
  }
  deriving stock (Eq, Show)

-- | How the failed turn was started. Says nothing about who was watching.
data StartedBy = StartedWeb | StartedSchedule | StartedChannel | StartedBackground | StartedUnknown
  deriving stock (Eq, Show)

startedByWire :: StartedBy -> Text
startedByWire = \case
  StartedWeb -> "web"
  StartedSchedule -> "schedule"
  StartedChannel -> "channel"
  StartedBackground -> "background"
  StartedUnknown -> "unknown"

parseStartedBy :: Text -> StartedBy
parseStartedBy = \case
  "web" -> StartedWeb
  "schedule" -> StartedSchedule
  "channel" -> StartedChannel
  "background" -> StartedBackground
  _ -> StartedUnknown

-- | How a turn was started, from what is recorded about it: whether a
-- schedule ran it, the channel the message came through, and the channel
-- that created the session. Unknown unless one of them says.
startedByFor :: Bool -> Maybe ChannelKind -> Text -> StartedBy
startedByFor scheduled mKind sessionChannel
  | scheduled = StartedSchedule
  | otherwise = case mKind of
      Just Web -> StartedWeb
      Just Telegram -> StartedChannel
      Just Signal -> StartedChannel
      Just Background -> StartedBackground
      _ | sessionChannel `elem` ["bg", "agent"] -> StartedBackground
        | otherwise -> StartedUnknown

-- ---------------------------------------------------------------------------
-- Occurrences
-- ---------------------------------------------------------------------------

-- | One recorded failure: a line of the Problems file.
data Occurrence = Occurrence
  { _occurrence_record :: !Text
    -- ^ Which source record this is ('entryRecordId', 'runRecordId'). An
    -- occurrence for a record already counted is ignored.
  , _occurrence_at :: !UTCTime
  , _occurrence_code :: !ProblemCode
  , _occurrence_source :: !ProblemSource
  , _occurrence_startedBy :: !StartedBy
  , _occurrence_sessionId :: !(Maybe Text)
  , _occurrence_entryId :: !(Maybe Text)
    -- ^ The transcript entry that records the failure.
  , _occurrence_ref :: !(Maybe Text)
    -- ^ The failure's log reference.
  , _occurrence_imported :: !Bool
    -- ^ Found in the existing records when the list was first built.
  , _occurrence_providerType :: !(Maybe Text)
    -- ^ The session's provider as one of Seal's built-in types or
    -- @custom@ ('providerTypeOf'), never a name someone typed.
  , _occurrence_detail :: !(Maybe Scrubbed)
    -- ^ The failure's own text, cleaned of secrets. Only a failure reported
    -- while Seal runs has one.
  , _occurrence_providerKey :: !(Maybe Text)
    -- ^ Which configured provider the session used, as 'providerKeyOf' its
    -- name: enough to tell when that provider works again, without keeping
    -- the name. Kept in the file only; never sent to a browser.
  }
  deriving stock (Eq, Show)

-- | A provider as the report may show it: one of Seal's built-in provider
-- types, or @custom@ for any other name.
providerTypeOf :: Text -> Text
providerTypeOf name = maybe "custom" providerLabel (find ((== name) . providerLabel) knownProviders)

-- | A provider's name as the list keeps it: a short hash, so two failures on
-- the same provider match without the list holding a name someone typed.
providerKeyOf :: Text -> Text
providerKeyOf name = "pk_" <> T.take 16 (TE.decodeUtf8 (sha256Hash (TE.encodeUtf8 name)))

-- | The record id of a session's failure entry.
entryRecordId :: Text -> Text -> Text
entryRecordId sid entryId = "entry:" <> sid <> ":" <> entryId

-- | The record id of a schedule's run row.
runRecordId :: Text -> UTCTime -> Text
runRecordId jobId startedAt = "run:" <> jobId <> ":" <> T.pack (iso8601Show startedAt)

-- | The occurrence for a turn failure saved as entry @entryId@ of session
-- @sid@. A scheduled session's failure belongs to its schedule.
turnOccurrence
  :: Maybe CronJob -> StartedBy -> Text -> Text -> UTCTime -> TurnFailure -> Occurrence
turnOccurrence mJob startedBy sid entryId at failure = Occurrence
  { _occurrence_record = entryRecordId sid entryId
  , _occurrence_at = at
  , _occurrence_code = turnFailureCode (tfCause failure)
  , _occurrence_source = maybe sessionSource scheduleSource mJob
  , _occurrence_startedBy = startedBy
  , _occurrence_sessionId = Just sid
  , _occurrence_entryId = Just entryId
  , _occurrence_ref = nonEmpty (tfRef failure)
  , _occurrence_imported = False
  , _occurrence_providerType = Nothing
  , _occurrence_detail = Nothing
  , _occurrence_providerKey = Nothing
  }
  where
    sessionSource = ProblemSource
      { _problemSource_kind = SourceSession
      , _problemSource_id = sid
      , _problemSource_label = Nothing
      , _problemSource_createdAt = Nothing
      }

-- | A failed turn, as the turn engine reports it to the Problems list
-- ('Seal.Core.TurnEngine.tdOnTurnFailure'): the failure's closed-vocabulary
-- descriptor, and its own text only as a cleaned 'Scrubbed' detail.
data TurnFailureNotice = TurnFailureNotice
  { _turnFailureNotice_meta :: !SessionMeta
  , _turnFailureNotice_source :: !(Maybe MessageSource)
    -- ^ Where the turn's message came from, when known.
  , _turnFailureNotice_entryId :: !Text
    -- ^ The id of the failure's transcript entry.
  , _turnFailureNotice_at :: !UTCTime
    -- ^ The entry's time.
  , _turnFailureNotice_saved :: !Bool
    -- ^ Whether the entry was written. When it wasn't, nothing has that id.
  , _turnFailureNotice_failure :: !TurnFailure
  , _turnFailureNotice_detail :: !(Maybe Scrubbed)
    -- ^ The failure's own text, already cleaned of secrets.
  }

-- | The occurrence for a reported turn failure. @mJob@ is the schedule whose
-- run the turn was, if any. When the transcript entry could not be written,
-- the occurrence has no entry to point at.
noticeOccurrence :: Maybe CronJob -> TurnFailureNotice -> Occurrence
noticeOccurrence mJob n =
  let meta = _turnFailureNotice_meta n
      startedBy = startedByFor (isJust mJob)
        (msChannelKind <$> _turnFailureNotice_source n) (smChannel meta)
      o = turnOccurrence mJob startedBy (sessionIdText (smId meta))
            (_turnFailureNotice_entryId n) (_turnFailureNotice_at n) (_turnFailureNotice_failure n)
      typed = o
        { _occurrence_providerType = Just (providerTypeOf (smProvider meta))
        , _occurrence_detail = _turnFailureNotice_detail n
        , _occurrence_providerKey = Just (providerKeyOf (smProvider meta))
        }
  in if _turnFailureNotice_saved n then typed else typed { _occurrence_entryId = Nothing }

-- | The occurrence a session's saved @turn-failure@ entry records, for the
-- start-up scan. @runs@ are schedule runs with their schedules; the failure
-- belongs to the run of this session it happened during (from its start to
-- a minute after its end, or @openFor@ after its start while it has no end).
-- How the turn was started is not recorded, so it is unknown unless a
-- schedule ran it.
entryOccurrence
  :: NominalDiffTime -> [(CronJob, CronRun)] -> Text -> Maybe Text -> EntryRecord -> Maybe Occurrence
entryOccurrence openFor runs sid mProvider e
  | erHarness e /= Just "turn-failure" = Nothing
  | otherwise = do
      failure <- parseMaybe parseJSON =<< Map.lookup "failure" (erMeta e)
      let at = erTimestamp e
          ends r = addUTCTime 60 (fromMaybe (addUTCTime openFor (crStartedAt r)) (crEndedAt r))
          during (_, r) = crSessionId r == sid && crStartedAt r <= at && at <= ends r
          mJob = fst <$> find during runs
          startedBy = if isJust mJob then StartedSchedule else StartedUnknown
      pure (turnOccurrence mJob startedBy sid (erId e) at failure)
        { _occurrence_providerType = providerTypeOf <$> mProvider
        , _occurrence_providerKey = providerKeyOf <$> mProvider }

-- | The occurrence a failed run row records by itself, if any: a run that
-- could not start, or one cut off when Seal stopped (the row says so with
-- @interruptedText@). A run whose turn failed is recorded by the turn's own
-- failure entry instead, so it is not counted twice.
runOccurrence :: Text -> CronJob -> CronRun -> Maybe Occurrence
runOccurrence interruptedText job run
  | crStatus run /= CrFailed = Nothing
  | crError run == Just interruptedText = Just (mk ScheduleInterrupted)
  | T.null (crSessionId run) = Just (mk ScheduleStartFailed)
  | otherwise = Nothing
  where
    mk code = Occurrence
      { _occurrence_record = runRecordId (cronJobIdText (crJobId run)) (crStartedAt run)
      , _occurrence_at = fromMaybe (crStartedAt run) (crEndedAt run)
      , _occurrence_code = code
      , _occurrence_source = scheduleSource job
      , _occurrence_startedBy = StartedSchedule
      , _occurrence_sessionId = nonEmpty (crSessionId run)
      , _occurrence_entryId = Nothing
      , _occurrence_ref = Nothing
      , _occurrence_imported = False
      , _occurrence_providerType = Nothing
      , _occurrence_detail = Nothing
      , _occurrence_providerKey = Nothing
      }

-- | The newest run, when a change from @before@ to @after@ is the schedule
-- being switched off after @limit@ failed runs in a row: it was on, it is
-- off, and its newest @limit@ runs all failed. A one-shot schedule switched
-- off after a good run, or a schedule switched off by hand, is not.
switchedOffAfter :: Int -> CronJob -> CronJob -> [CronRun] -> Maybe CronRun
switchedOffAfter limit before after newestRuns
  | cjEnabled before
  , not (cjEnabled after)
  , length recent >= limit
  , all ((== CrFailed) . crStatus) recent
  , (newest : _) <- recent = Just newest
  | otherwise = Nothing
  where
    recent = take limit newestRuns

-- | The occurrence for a schedule switched off after its run @run@ failed.
switchOffOccurrence :: CronJob -> CronRun -> Occurrence
switchOffOccurrence job run = Occurrence
  { _occurrence_record = "switch-off:" <> cronJobIdText (cjId job) <> ":" <> T.pack (iso8601Show (crStartedAt run))
  , _occurrence_at = fromMaybe (crStartedAt run) (crEndedAt run)
  , _occurrence_code = ScheduleSwitchedOff
  , _occurrence_source = scheduleSource job
  , _occurrence_startedBy = StartedSchedule
  , _occurrence_sessionId = nonEmpty (crSessionId run)
  , _occurrence_entryId = Nothing
  , _occurrence_ref = Nothing
  , _occurrence_imported = False
  , _occurrence_providerType = Nothing
  , _occurrence_detail = Nothing
  , _occurrence_providerKey = Nothing
  }

scheduleSource :: CronJob -> ProblemSource
scheduleSource job = ProblemSource
  { _problemSource_kind = SourceSchedule
  , _problemSource_id = cronJobIdText (cjId job)
  , _problemSource_label = Just (cjName job)
  , _problemSource_createdAt = Just (cjCreatedAt job)
  }

nonEmpty :: Text -> Maybe Text
nonEmpty t = if T.null t then Nothing else Just t

instance ToJSON Occurrence where
  toJSON o = object $
    [ "type" .= ("occurred" :: Text)
    , "record" .= _occurrence_record o
    , "at" .= _occurrence_at o
    , "cause" .= problemCodeWire (_occurrence_code o)
    , "source" .= object
        [ "kind" .= sourceKindWire (_problemSource_kind src)
        , "id" .= _problemSource_id src
        , "label" .= _problemSource_label src
        , "createdAt" .= _problemSource_createdAt src
        ]
    , "startedBy" .= startedByWire (_occurrence_startedBy o)
    , "sessionId" .= _occurrence_sessionId o
    , "entryId" .= _occurrence_entryId o
    , "ref" .= _occurrence_ref o
    , "imported" .= _occurrence_imported o
    , "providerType" .= _occurrence_providerType o
    ]
    -- Left out when there is none, so older lines and newer ones look alike.
    <> maybe [] (\d -> ["detail" .= d]) (_occurrence_detail o)
    <> maybe [] (\k -> ["providerKey" .= k]) (_occurrence_providerKey o)
    where
      src = _occurrence_source o

instance FromJSON Occurrence where
  parseJSON = withObject "Occurrence" $ \o -> do
    ty <- o .: "type"
    if ty /= ("occurred" :: Text)
      then fail "not an occurrence"
      else do
        srcV <- o .: "source"
        src <- withObject "source" (\s -> do
          kindT <- s .: "kind"
          kind <- maybe (fail "unknown source kind") pure (parseSourceKind kindT)
          ProblemSource kind <$> s .: "id" <*> s .:? "label" <*> s .:? "createdAt") srcV
        Occurrence
          <$> o .: "record"
          <*> o .: "at"
          <*> (parseProblemCode <$> (o .: "cause" >>= withText "cause" pure))
          <*> pure src
          <*> (parseStartedBy <$> o .:? "startedBy" .!= "unknown")
          <*> o .:? "sessionId"
          <*> o .:? "entryId"
          <*> o .:? "ref"
          <*> o .:? "imported" .!= False
          <*> (fmap providerTypeOf <$> o .:? "providerType")
          <*> o .:? "detail"
          <*> o .:? "providerKey"

-- ---------------------------------------------------------------------------
-- The list
-- ---------------------------------------------------------------------------

-- | One problem: occurrences of one key, from the first one until it was
-- resolved. The pointers are the newest occurrence's.
data Problem = Problem
  { _problem_id :: !Text
  , _problem_code :: !ProblemCode
  , _problem_source :: !ProblemSource
  , _problem_startedBy :: !StartedBy
  , _problem_firstAt :: !UTCTime
  , _problem_lastAt :: !UTCTime
  , _problem_count :: !Int
  , _problem_sessionId :: !(Maybe Text)
  , _problem_entryId :: !(Maybe Text)
  , _problem_ref :: !(Maybe Text)
  , _problem_newestRecord :: !Text
    -- ^ The newest occurrence's source record.
  , _problem_providerType :: !(Maybe Text)
  , _problem_detail :: !(Maybe Scrubbed)
    -- ^ The newest occurrence's cleaned detail.
  , _problem_providerKey :: !(Maybe Text)
    -- ^ The newest occurrence's 'providerKeyOf'.
  , _problem_episode :: !Int
    -- ^ 1 for the key's first problem; one more each time the same failure
    -- happens again after the previous one was resolved.
  , _problem_reopenedAfter :: !(Maybe UTCTime)
    -- ^ When the previous problem with this key was resolved, if this one
    -- is a failure that happened again after that.
  , _problem_resolved :: !(Maybe Resolution)
  }
  deriving stock (Eq, Show)

-- | How a problem was resolved: by a signed-in person, or by Seal when the
-- same thing worked again.
data ResolvedHow = ResolvedByPerson | ResolvedWorkedAgain
  deriving stock (Eq, Show)

resolvedHowWire :: ResolvedHow -> Text
resolvedHowWire = \case
  ResolvedByPerson -> "marked"
  ResolvedWorkedAgain -> "worked-again"

parseResolvedHow :: Text -> Maybe ResolvedHow
parseResolvedHow = \case
  "marked" -> Just ResolvedByPerson
  "worked-again" -> Just ResolvedWorkedAgain
  _ -> Nothing

-- | When and how a problem was resolved.
data Resolution = Resolution
  { _resolution_at :: !UTCTime
  , _resolution_how :: !ResolvedHow
  }
  deriving stock (Eq, Show)

-- | A line of the Problems file saying a problem was resolved.
data ResolveLine = ResolveLine
  { _resolveLine_problem :: !Text
    -- ^ The problem's id.
  , _resolveLine_at :: !UTCTime
  , _resolveLine_how :: !ResolvedHow
  }
  deriving stock (Eq, Show)

instance ToJSON ResolveLine where
  toJSON l = object
    [ "type" .= ("resolved" :: Text)
    , "problem" .= _resolveLine_problem l
    , "at" .= _resolveLine_at l
    , "how" .= resolvedHowWire (_resolveLine_how l)
    ]

instance FromJSON ResolveLine where
  parseJSON = withObject "ResolveLine" $ \o -> do
    ty <- o .: "type"
    if ty /= ("resolved" :: Text)
      then fail "not a resolve line"
      else do
        howT <- o .: "how"
        how <- maybe (fail "unknown way of resolving") pure (parseResolvedHow howT)
        ResolveLine <$> o .: "problem" <*> o .: "at" <*> pure how

-- | A line of the Problems file.
data ProblemLine = LineOccurred !Occurrence | LineResolved !ResolveLine
  deriving stock (Eq, Show)

instance FromJSON ProblemLine where
  parseJSON v = (LineOccurred <$> parseJSON v) <|> (LineResolved <$> parseJSON v)

-- | The list as the recorded lines build it.
data ProblemsState = ProblemsState
  { _problemsState_version :: !Int
    -- ^ How many lines changed the list. Goes up with every saved line.
  , _problemsState_problems :: !(Map Text Problem)
    -- ^ Every problem, resolved or not, by id.
  , _problemsState_latest :: !(Map Text Text)
    -- ^ The id of each key's newest problem ('problemKeyText').
  , _problemsState_records :: !(Set Text)
    -- ^ The source records already counted.
  }
  deriving stock (Eq, Show)

emptyProblemsState :: ProblemsState
emptyProblemsState = ProblemsState
  { _problemsState_version = 0
  , _problemsState_problems = Map.empty
  , _problemsState_latest = Map.empty
  , _problemsState_records = Set.empty
  }

-- | Has this source record been counted?
hasRecord :: Text -> ProblemsState -> Bool
hasRecord record st = Set.member record (_problemsState_records st)

-- | The grouping key: source kind, source id, schedule creation time, code.
problemKeyText :: Occurrence -> Text
problemKeyText o = T.intercalate "\US"
  [ sourceKindWire (_problemSource_kind src)
  , _problemSource_id src
  , maybe "" (T.pack . iso8601Show) (_problemSource_createdAt src)
  , problemCodeWire (_occurrence_code o)
  ]
  where
    src = _occurrence_source o

-- | A problem's id: a hash of its key and the episode number.
problemIdFor :: Text -> Int -> Text
problemIdFor key episode =
  "p_" <> T.take 16 (TE.decodeUtf8 (sha256Hash (TE.encodeUtf8 key))) <> "_" <> T.pack (show episode)

-- | Count one occurrence. One for a source record already counted changes
-- nothing. A failure later than the key's resolved problem starts a new
-- problem that says when the earlier one was resolved; an earlier one (a
-- line written late) is counted into the problem it belongs to.
applyOccurrence :: Occurrence -> ProblemsState -> ProblemsState
applyOccurrence o st
  | hasRecord (_occurrence_record o) st = st
  | otherwise = st
      { _problemsState_version = _problemsState_version st + 1
      , _problemsState_problems = Map.insert (_problem_id p') p' (_problemsState_problems st)
      , _problemsState_latest = Map.insert key (_problem_id p') (_problemsState_latest st)
      , _problemsState_records = Set.insert (_occurrence_record o) (_problemsState_records st)
      }
  where
    key = problemKeyText o
    at = _occurrence_at o
    latest = Map.lookup key (_problemsState_latest st) >>= (`Map.lookup` _problemsState_problems st)
    p' = case latest of
      Nothing -> fresh 1 Nothing
      Just p -> case _problem_resolved p of
        Just r | at > _resolution_at r -> fresh (_problem_episode p + 1) (Just (_resolution_at r))
        _ -> merge p
    fresh episode reopened = Problem
      { _problem_id = problemIdFor key episode
      , _problem_code = _occurrence_code o
      , _problem_source = _occurrence_source o
      , _problem_startedBy = _occurrence_startedBy o
      , _problem_firstAt = at
      , _problem_lastAt = at
      , _problem_count = 1
      , _problem_sessionId = _occurrence_sessionId o
      , _problem_entryId = _occurrence_entryId o
      , _problem_ref = _occurrence_ref o
      , _problem_newestRecord = _occurrence_record o
      , _problem_providerType = _occurrence_providerType o
      , _problem_detail = _occurrence_detail o
      , _problem_providerKey = _occurrence_providerKey o
      , _problem_episode = episode
      , _problem_reopenedAfter = reopened
      , _problem_resolved = Nothing
      }
    merge p
      -- The newest occurrence decides the pointers; ties go to the larger
      -- record id so the result does not depend on the order of the lines.
      | (at, _occurrence_record o) > (_problem_lastAt p, _problem_newestRecord p) =
          (fresh (_problem_episode p) (_problem_reopenedAfter p))
            { _problem_id = _problem_id p
            , _problem_firstAt = min at (_problem_firstAt p)
            , _problem_count = _problem_count p + 1
            , _problem_resolved = _problem_resolved p
            }
      | otherwise = p
          { _problem_firstAt = min at (_problem_firstAt p)
          , _problem_count = _problem_count p + 1
          }

-- | Resolve a problem. A problem that is unknown or already resolved stays
-- as it is, so resolving twice is the same as resolving once.
applyResolve :: ResolveLine -> ProblemsState -> ProblemsState
applyResolve l st = case Map.lookup pid (_problemsState_problems st) of
  Just p | isNothing (_problem_resolved p) -> st
    { _problemsState_version = _problemsState_version st + 1
    , _problemsState_problems = Map.insert pid p
        { _problem_resolved = Just Resolution
            { _resolution_at = _resolveLine_at l
            , _resolution_how = _resolveLine_how l
            } }
        (_problemsState_problems st)
    }
  _ -> st
  where
    pid = _resolveLine_problem l

-- | Apply one line of the file.
applyLine :: ProblemLine -> ProblemsState -> ProblemsState
applyLine = \case
  LineOccurred o -> applyOccurrence o
  LineResolved l -> applyResolve l

-- | Rebuild the list from recorded occurrences.
replayOccurrences :: [Occurrence] -> ProblemsState
replayOccurrences = replayLines . map LineOccurred

-- | Rebuild the list from the file's lines, in the order they were saved.
replayLines :: [ProblemLine] -> ProblemsState
replayLines = foldl' (flip applyLine) emptyProblemsState

-- | Every problem, most recent failure first (ties by id).
problemsNewestFirst :: ProblemsState -> [Problem]
problemsNewestFirst st =
  sortOn (\p -> (Down (_problem_lastAt p), _problem_id p)) (Map.elems (_problemsState_problems st))

-- | The problems not resolved yet, most recent failure first.
unresolvedNewestFirst :: ProblemsState -> [Problem]
unresolvedNewestFirst = filter (isNothing . _problem_resolved) . problemsNewestFirst

-- | The resolved problems, most recent failure first.
resolvedNewestFirst :: ProblemsState -> [Problem]
resolvedNewestFirst = filter (isJust . _problem_resolved) . problemsNewestFirst

-- | Something that worked, which shows a failure is over.
data WorkedAgain
  = WorkedInSession !Text
    -- ^ A turn of this session finished without failing.
  | WorkedOnProvider !Text
    -- ^ A turn on this provider ('providerKeyOf') finished without failing,
    -- or a test asked the provider and it answered.
  | WorkedInSchedule !Text !UTCTime
    -- ^ A run of this schedule (id, creation time) finished without failing.
  deriving stock (Eq, Show)

-- | The unresolved problems that what worked at @at@ shows are over: only
-- ones whose last failure was not later than that.
problemsWorkedAgain :: WorkedAgain -> UTCTime -> ProblemsState -> [Problem]
problemsWorkedAgain w at st =
  [ p | p <- unresolvedNewestFirst st, _problem_lastAt p <= at, covers (_problem_source p) p ]
  where
    covers src p = case w of
      WorkedInSession sid ->
        _problemSource_kind src == SourceSession && _problemSource_id src == sid
      WorkedOnProvider key ->
        isProviderCode (_problem_code p) && _problem_providerKey p == Just key
      WorkedInSchedule jid created ->
        _problemSource_kind src == SourceSchedule && _problemSource_id src == jid
          && _problemSource_createdAt src == Just created
