{-# LANGUAGE OverloadedStrings #-}
-- | Shared cron job operations used by both the 'CRON_MANAGE' opcode and
-- the gateway REST API. This module is the single implementation of
-- create / update / enable / delete so the two surfaces cannot drift —
-- a validation rule added here applies to both paths.
module Seal.Cron.Operations
  ( createJob
  , NewCronJob (..)
  , validateJob
  , updateJob
  , updateJobWhen
  , setJobEnabled
  , deleteJob
  , dedupSlug
  , CronUpdate (..)
  ) where

import Control.Applicative ((<|>))
import Data.Either (fromRight)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime, getCurrentTime)

import Seal.Agent.Def.Types (mkAgentDefId)
import Seal.Providers.Registry (isProviderName)
import Seal.Cron.Program (programPathShape)
import Seal.Cron.Types
import Seal.Cron.Store

-- | The partial-update record for 'updateJob'. 'Nothing' means "leave
-- this field unchanged". For 'cuTimezone' and 'cuAgentDefId', 'Nothing'
-- means unchanged (NOT "clear the field").
data CronUpdate = CronUpdate
  { cuName       :: Maybe Text
  , cuSchedule   :: Maybe Text
  , cuTimezone   :: Maybe Text
  , cuPrompt     :: Maybe Text
  , cuKind       :: Maybe Text
    -- ^ @\"message\"@ or @\"program\"@: the kind the job must have after the
    -- update. 'Nothing' leaves the kind alone. A switch is validated on the
    -- whole job, so message->program needs a program and program->message
    -- needs a prompt.
  , cuProgram    :: Maybe Text
  , cuArgs       :: Maybe Text
  , cuWorkdir    :: Maybe Text
    -- ^ Three-way like the provider: 'Nothing' = leave it, @Just \"\"@ = clear
    -- (the home directory), @Just dir@ = set.
  , cuMessageAfter :: Maybe Bool
  , cuAgentDefId :: Maybe Text
  , cuProvider   :: Maybe Text
    -- ^ 'Nothing' = leave unchanged; 'Just ""' = clear (fall back to the
    -- configured default); 'Just name' = set. Validated with 'isProviderName'
    -- exactly as on create, so an update cannot smuggle in a value that
    -- 'createJob' would reject.
  , cuModel      :: Maybe Text
    -- ^ Same three-way convention as 'cuProvider'.
  , cuEnabled    :: Maybe Bool
  , cuOneShot    :: Maybe Bool
  } deriving stock (Eq, Show)

-- | The inputs to 'createJob': every field a person can set on a new
-- schedule. A record rather than ten positional arguments, so that adding a
-- field (as a program schedule did) is a compiler-checked change at each call
-- site instead of a silent shift.
data NewCronJob = NewCronJob
  { ncName        :: Text
  , ncSchedule    :: Text
  , ncTimezone    :: Maybe Text
  , ncPrompt      :: Text
    -- ^ A message schedule's message. For a program schedule this is the
    -- optional message sent after the output (may be empty).
  , ncAgentDefId  :: Maybe Text
  , ncProvider    :: Maybe Text
  , ncModel       :: Maybe Text
  , ncEnabled     :: Bool
  , ncOneShot     :: Bool
  , ncTask        :: Maybe CronProgram
    -- ^ 'Just' for a program schedule; 'Nothing' for a message schedule (whose
    -- message is 'ncPrompt').
  }

-- | Create a new cron job. Slugifies the name, dedups against existing
-- ids, validates all fields, and defaults @enabled@ to 'False'.
-- Returns 'Left' with a human-readable error on validation failure.
createJob :: CronStore -> NewCronJob -> IO (Either Text CronJob)
createJob store nj
  | T.null (ncName nj) || T.length (ncName nj) > 100 =
      pure (Left "name must be 1-100 characters")
  -- A message schedule needs a message; a program schedule's message is the
  -- optional after-run text (rules are in 'validateJob', whole-job). A
  -- '/'-leading prompt is routed by the gateway to the slash-command path,
  -- which never starts a plain turn — so a scheduled run could never report
  -- completion and would look permanently in-flight.
  | Nothing <- ncTask nj, T.null (ncPrompt nj) || T.length (ncPrompt nj) > 4000 =
      pure (Left "prompt must be 1-4000 characters")
  | Nothing <- ncTask nj, "/" `T.isPrefixOf` T.stripStart (ncPrompt nj) =
      pure (Left "prompt must not start with '/'")
  | otherwise = createWithTask
  where
    createWithTask =
      case mkCronExpr (ncSchedule nj) of
        Left e -> pure (Left e)
        Right expr -> do
          mValidTz <- validateTimezone (ncTimezone nj)
          case mValidTz of
            Left e -> pure (Left e)
            Right mTz ->
              case validateAgentDefId (ncAgentDefId nj) of
                Left e -> pure (Left e)
                Right mValidAid ->
                  case validateProvider (ncProvider nj) of
                    Left e -> pure (Left e)
                    Right mValidProv -> do
                      allJobs <- csList store False
                      if length allJobs >= 100
                        then pure (Left "maximum job count (100) reached")
                        else do
                          let baseSlug = slugify (ncName nj)
                          existingIds <- map (cronJobIdText . cjId) <$> csList store False
                          let slug = dedupSlug baseSlug existingIds
                          case mkCronJobId slug of
                            Left e -> pure (Left e)
                            Right jid -> do
                              now <- getCurrentTime
                              let job = CronJob
                                    { cjId = jid, cjName = ncName nj
                                    , cjSchedule = expr, cjTimezone = mTz
                                    , cjTask = maybe (CtMessage (ncPrompt nj)) CtProgram (ncTask nj)
                                    , cjAgentDefId = mValidAid
                                    , cjProvider = mValidProv
                                    , cjModel = validateModel (ncModel nj)
                                    , cjEnabled = ncEnabled nj
                                    , cjOneShot = ncOneShot nj
                                    , cjCreatedAt = now, cjUpdatedAt = now
                                    , cjLastFire = Nothing
                                    , cjRunCount = 0
                                    , cjConsecutiveFailures = 0 }
                              case validateJob job of
                                Left e -> pure (Left e)
                                Right ok -> do
                                  csCreate store ok
                                  pure (Right ok)

-- | Update an existing cron job, patching only the supplied fields.
-- Applies the same validation as 'createJob' to each supplied field.
-- Returns 'Left' if the job doesn't exist or a field is invalid.
updateJob
  :: CronStore
  -> CronJobId
  -> CronUpdate
  -> IO (Either Text CronJob)
updateJob store jid upd = do
  mJob <- csRead store jid
  case mJob of
    Nothing -> pure (Left ("cron job not found: " <> cronJobIdText jid))
    Just job -> updateJobValidated store job upd

-- | Like 'updateJob', but the change is made on the job as it is stored now,
-- under the store's lock, and only when @current@ holds for it. A change Seal
-- made in between (after a run) is therefore seen. 'Right (Left job)': not
-- changed, because @current@ didn't hold; @job@ is the job as stored.
updateJobWhen
  :: CronStore
  -> CronJobId
  -> (CronJob -> Bool)
  -> CronUpdate
  -> IO (Either Text (Either CronJob CronJob))
updateJobWhen store jid current upd = do
  eApply <- validateUpdate upd
  case eApply of
    Left e -> pure (Left e)
    Right apply -> do
      now <- getCurrentTime
      -- The whole-job check is inside the store's transformation, so an
      -- update that would leave an invalid job is NOT written: 'csModify'
      -- takes a pure function, and a rejected job is left as it was found.
      found <- csModify store jid $ \j ->
        if current j then fromRight j (validateJob (apply now j)) else j
      pure $ case found of
        Nothing -> Left ("cron job not found: " <> cronJobIdText jid)
        Just j
          | not (current j) -> Right (Left j)
          | otherwise -> case validateJob (apply now j) of
              Left e -> Left e
              Right ok -> Right (Right ok)

-- | Internal: validate all supplied fields and persist the update.
updateJobValidated :: CronStore -> CronJob -> CronUpdate -> IO (Either Text CronJob)
updateJobValidated store job upd = do
  eApply <- validateUpdate upd
  case eApply of
    Left e -> pure (Left e)
    Right apply -> do
      now <- getCurrentTime
      case validateJob (apply now job) of
        Left e -> pure (Left e)
        Right updatedJob -> do
          csSave store updatedJob
          pure (Right updatedJob)

-- | Validate all supplied fields; on success, the change to make to a job.
validateUpdate :: CronUpdate -> IO (Either Text (UTCTime -> CronJob -> CronJob))
validateUpdate upd
  -- Validate name
  | Just name <- cuName upd
  , T.null name || T.length name > 100 =
      pure (Left "name must be 1-100 characters")
  -- Validate prompt: a message must be 1-4000 chars and not start with '/'.
  -- A program schedule's message is optional, so the whole-job check
  -- ('validateJob') is what decides whether a given update is allowed to
  -- leave the message empty — an empty prompt on a message schedule is
  -- refused there, not here.
  | Just prompt <- cuPrompt upd
  , T.length prompt > 4000 =
      pure (Left "prompt must be 1-4000 characters")
  | Just prompt <- cuPrompt upd
  , "/" `T.isPrefixOf` T.stripStart prompt =
      pure (Left "prompt must not start with '/'")
  | otherwise = do
      -- Validate schedule
      case cuSchedule upd of
        Just schedStr ->
          case mkCronExpr schedStr of
            Left e -> pure (Left e)
            Right _ -> continueAfterSchedule
        Nothing -> continueAfterSchedule
  where
    continueAfterSchedule = do
      mValidTz <- validateTimezone (cuTimezone upd)
      case mValidTz of
        Left e -> pure (Left e)
        Right mTz ->
          case validateAgentDefId (cuAgentDefId upd) of
            Left e -> pure (Left e)
            Right mValidAid ->
              case validateProvider (cuProvider upd) of
                Left e -> pure (Left e)
                Right mValidProv ->
                  pure (Right (\now job -> applyUpdate job upd mTz mValidAid mValidProv now))

-- | Merge a validated 'CronUpdate' into an existing job. Pure, so the
-- three-way "leave alone / clear / set" rule is readable in one place.
--
-- Provider and model follow the same convention: 'Nothing' means the client
-- did not supply the field (an absent key and an explicit JSON @null@ both
-- decode to 'Nothing'), @Just ""@ means the operator emptied the form field
-- and wants the job back on Seal's configured default, and @Just x@ sets it.
applyUpdate
  :: CronJob
  -> CronUpdate
  -> Maybe CronTimeZone   -- ^ validated timezone ('Nothing' = unchanged)
  -> Maybe Text           -- ^ validated agent def id ('Nothing' = unchanged)
  -> Maybe Text           -- ^ validated provider ('Nothing' = absent/empty)
  -> UTCTime
  -> CronJob
applyUpdate job upd mTz mValidAid mValidProv now = job
  { cjName     = fromMaybe (cjName job) (cuName upd)
  , cjSchedule = case cuSchedule upd of
      Nothing -> cjSchedule job
      Just sc ->
        case mkCronExpr sc of
          Right e -> e
          Left _  -> cjSchedule job
  , cjTimezone = mTz <|> cjTimezone job
  , cjTask     = applyTaskUpdate (cjTask job) upd
  , cjAgentDefId = mValidAid <|> cjAgentDefId job
  , cjProvider = applyTriState (cjProvider job) (cuProvider upd) mValidProv
  , cjModel    = applyTriState (cjModel job) (cuModel upd)
                   (validateModel (cuModel upd))
  , cjEnabled  = fromMaybe (cjEnabled job) (cuEnabled upd)
  , cjOneShot  = fromMaybe (cjOneShot job) (cuOneShot upd)
  , cjUpdatedAt = now
  }

-- | Patch a job's task from an update: the kind, the program fields and the
-- message text, in that order.
--
-- @cuKind@ is the kind the job must have after the update. A switch carries
-- the other kind's fields across: message -> program keeps the text as the
-- optional message and starts from an empty program (the whole-job check
-- refuses it if no program is supplied by the same update); program ->
-- message keeps the text as the message (refused if it is empty).
applyTaskUpdate :: CronTask -> CronUpdate -> CronTask
applyTaskUpdate task upd = withMessage (withKind task)
  where
    withKind t = case (cuKind upd, t) of
      (Nothing, _) -> t
      (Just "message", CtMessage m) -> CtMessage m
      (Just "message", CtProgram p) -> CtMessage (cpMessage p)
      (Just "program", CtProgram p) -> CtProgram p
      (Just "program", CtMessage m) -> CtProgram (emptyProgram { cpMessage = m })
      -- An unknown kind is refused by the parser, not here: leave the task.
      (Just _, _) -> t
    emptyProgram = CronProgram
      { cpProgram = "", cpArgs = "", cpWorkdir = Nothing
      , cpMessageAfter = False, cpMessage = "" }
    -- The message text is the same field for both kinds: a message schedule's
    -- message, or a program schedule's optional after-run message.
    withMessage t = case t of
      CtMessage m -> CtMessage (fromMaybe m (cuPrompt upd))
      CtProgram p -> CtProgram p
        { cpProgram = fromMaybe (cpProgram p) (cuProgram upd)
        , cpArgs = fromMaybe (cpArgs p) (cuArgs upd)
        , cpWorkdir = applyWorkdir (cpWorkdir p) (cuWorkdir upd)
        , cpMessageAfter = fromMaybe (cpMessageAfter p) (cuMessageAfter upd)
        , cpMessage = fromMaybe (cpMessage p) (cuPrompt upd)
        }

-- | Whole-job validation, applied to the result of every create or update.
-- A schedule that passes the per-field rules can still be wrong as a whole (a
-- kind that needs a field it does not have, after a kind switch), so the last
-- word is always the whole job (design D7).
validateJob :: CronJob -> Either Text CronJob
validateJob job = case cjTask job of
  CtMessage prompt
    | T.null prompt || T.length prompt > 4000 ->
        Left "prompt must be 1-4000 characters"
    | "/" `T.isPrefixOf` T.stripStart prompt ->
        Left "prompt must not start with '/'"
    | otherwise -> Right job
  CtProgram p
    -- The program's write-time shape only; whether it may run is the fire-time
    -- allow-list check (canonical, in the runner).
    | T.null (T.strip (cpProgram p)) -> Left "program is required"
    | Left e <- programPathShape (cpProgram p) -> Left e
    | T.length (cpArgs p) > 1000 -> Left "arguments must be at most 1,000 characters"
    | Just wd <- cpWorkdir p, Left e <- validateWorkdirField wd -> Left e
    | Just wd <- cpWorkdir p, inSealHomeText wd ->
        Left "working directory must not be inside ~/.seal"
    | inSealHomeText (cpProgram p) ->
        Left "program must not be inside ~/.seal"
    | not (T.null (cpMessage p)) && T.length (cpMessage p) > 4000 ->
        Left "prompt must be 1-4000 characters"
    | not (T.null (cpMessage p))
    , "/" `T.isPrefixOf` T.stripStart (cpMessage p) ->
        Left "prompt must not start with '/'"
    | otherwise -> Right job
  where
    -- Shape only: an absolute path or one starting with ~/. The canonical
    -- check is the runner's.
    validateWorkdirField wd
      | T.null (T.strip wd) = Left "working directory must not be empty"
      | not ("/" `T.isPrefixOf` wd || "~/" `T.isPrefixOf` wd) =
          Left "working directory must be an absolute path or one starting with ~/"
      | otherwise = Right ()

-- | A lexical @~/.seal@ test, for the write-time shape rule only. The runner
-- canonicalises and refuses on the resolved path — that is the authoritative
-- check; this one catches the obvious case at write time.
inSealHomeText :: Text -> Bool
inSealHomeText t = any (\p -> p == "~/.seal" || ".seal" == p) (T.splitOn "/" (T.strip t))

-- | Patch the working directory: 'Nothing' leaves it, @Just ""@ clears it
-- (the home directory), @Just dir@ sets it.
applyWorkdir :: Maybe Text -> Maybe Text -> Maybe Text
applyWorkdir current supplied = case supplied of
  Nothing -> current
  Just raw
    | T.null (T.strip raw) -> Nothing
    | otherwise -> Just raw

-- | Resolve one tri-state field. @supplied@ is the raw client value, needed to
-- tell "key absent" from "@Just \"\"@" (both would otherwise collapse to
-- 'Nothing'); @validated@ is the smart-constructed value produced by the
-- validator that already ran on this same field — it is 'Nothing' when nothing
-- usable was supplied.
applyTriState :: Maybe Text -> Maybe Text -> Maybe Text -> Maybe Text
applyTriState current supplied validated =
  case supplied of
    Nothing -> current
    Just raw
      | T.null raw -> Nothing
      | otherwise  -> validated

-- | Enable or disable a job. Idempotent — setting enabled to its current
-- value is a no-op that still returns 'Right'. Returns 'Left' if the job
-- doesn't exist.
setJobEnabled :: CronStore -> CronJobId -> Bool -> IO (Either Text CronJob)
setJobEnabled store jid newEnabled = do
  mJob <- csRead store jid
  case mJob of
    Nothing -> pure (Left ("cron job not found: " <> cronJobIdText jid))
    Just job -> do
      now <- getCurrentTime
      let updatedJob = job { cjEnabled = newEnabled, cjUpdatedAt = now }
      csSave store updatedJob
      pure (Right updatedJob)

-- | Delete a job. Idempotent — deleting a non-existent job returns
-- 'Right ()'. Never fails.
deleteJob :: CronStore -> CronJobId -> IO (Either Text ())
deleteJob store jid = do
  csDelete store jid
  pure (Right ())

-- | Ensure a slug does not collide with existing ids by appending a
-- numeric suffix. Owned here so both the opcode and the web path dedup
-- identically.
dedupSlug :: Text -> [Text] -> Text
dedupSlug base existingIds
  | base `notElem` existingIds = base
  | otherwise = go (2 :: Int)
  where
    go :: Int -> Text
    go n = let c = base <> "-" <> T.pack (show n)
           in if c `notElem` existingIds then c else go (n + 1)

-- | Validate a timezone string: format check via 'mkCronTimeZone',
-- then existence check via 'validateCronTimeZone'. 'Nothing' input
-- means "no timezone supplied" and yields 'Right Nothing'.
validateTimezone :: Maybe Text -> IO (Either Text (Maybe CronTimeZone))
validateTimezone Nothing = pure (Right Nothing)
validateTimezone (Just tzStr) = case mkCronTimeZone tzStr of
  Left e -> pure (Left e)
  Right tz -> do
    eValid <- validateCronTimeZone tz
    pure $ case eValid of
      Left e -> Left e
      Right _ -> Right (Just tz)

-- | Validate an agent_def_id string with 'mkAgentDefId'. 'Nothing' input
-- means "no agent_def_id supplied" and yields 'Right Nothing'.
validateAgentDefId :: Maybe Text -> Either Text (Maybe Text)
validateAgentDefId Nothing = Right Nothing
validateAgentDefId (Just aidStr) = case mkAgentDefId aidStr of
  Left e -> Left e
  Right _ -> Right (Just aidStr)

-- | Validate an optional provider name. @Nothing@ and @Just ""@ both mean
-- "no provider supplied" and yield 'Right Nothing' — an emptied form field is
-- an absent choice, not a provider named the empty string.
--
-- The check is '<Seal.Providers.Registry.isProviderName>': a built-in provider
-- label, or a syntactically valid custom instance name. A syntactically valid
-- but *unconfigured* name cannot be rejected here — this module is shared by
-- the opcode and the web gateway and holds no config handle. Such a name
-- surfaces as @\"unknown provider in session: …\"@ inside the spawned session's
-- transcript at fire time; see the design note in
-- @docs/plans/2026-11-15-cron-provider-model-plan.md@ (D2).
validateProvider :: Maybe Text -> Either Text (Maybe Text)
validateProvider Nothing = Right Nothing
validateProvider (Just provStr)
  | T.null provStr = Right Nothing
  | isProviderName provStr = Right (Just provStr)
  | otherwise = Left ("invalid provider name: " <> provStr)

-- | Validate an optional model id. @Nothing@ and @Just ""@ both mean "no model
-- supplied". Model ids are opaque to the harness (every provider names its own),
-- so the only rule is that an emptied field is an absent choice.
validateModel :: Maybe Text -> Maybe Text
validateModel Nothing = Nothing
validateModel (Just m) = if T.null m then Nothing else Just m
