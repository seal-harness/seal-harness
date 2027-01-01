{-# LANGUAGE OverloadedStrings #-}
-- | The CRON_MANAGE opcode: action-based interface for managing cron jobs.
-- Audited trust level — cron job definitions are persistent, cross-session
-- state.
module Seal.ISA.Ops.Cron
  ( cronManageOp
  , CronFireDelegate
  , CronFireOutcome (..)
  ) where

import Control.Monad.IO.Class (liftIO)
import Data.Aeson
  ( Value, object, withObject, (.:), (.:?), (.=) )
import Data.Aeson.Key (fromText)
import Data.Aeson.Types (parseMaybe)
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime, getCurrentTime)

import Seal.Core.Types (OpName (..), SessionId, TrustLevel (..), sessionIdText)
import Seal.Types.App (App)
import Seal.ISA.Opcode
import Seal.Providers.Class (ToolResultPart (..))
import Seal.Cron.Operations
  ( createJob, updateJob, setJobEnabled, deleteJob, CronUpdate (..), NewCronJob (..) )
import Seal.Cron.Scheduler (fireGuarded, defaultMaxConcurrent)
import Seal.Cron.Types
import Seal.Cron.Store

data CronAction
  = CaCreate | CaRead | CaList | CaUpdate | CaDelete | CaTrigger | CaEnable | CaDisable

parseCronAction :: Value -> Either Text CronAction
parseCronAction v =
  case parseMaybe (withObject "in" (.: "action")) v of
    Just t -> case t :: Text of
      "create"  -> Right CaCreate
      "read"    -> Right CaRead
      "list"    -> Right CaList
      "update"  -> Right CaUpdate
      "delete"  -> Right CaDelete
      "trigger" -> Right CaTrigger
      "enable"  -> Right CaEnable
      "disable" -> Right CaDisable
      other     -> Left ("unknown cron action: " <> other)
    Nothing -> Left "missing or invalid action field"

idField :: Value -> Maybe Text
idField = parseMaybe (withObject "in" (.: "id"))

nameField :: Value -> Maybe Text
nameField = parseMaybe (withObject "in" (.: "name"))

scheduleField :: Value -> Maybe Text
scheduleField = parseMaybe (withObject "in" (.: "schedule"))

timezoneField :: Value -> Maybe Text
timezoneField v = joinMaybe (parseMaybe (withObject "in" (.:? "timezone")) v)

promptField :: Value -> Maybe Text
promptField = parseMaybe (withObject "in" (.: "prompt"))

agentDefIdField :: Value -> Maybe Text
agentDefIdField v = joinMaybe (parseMaybe (withObject "in" (.:? "agent_def_id")) v)

providerField :: Value -> Maybe Text
providerField v = joinMaybe (parseMaybe (withObject "in" (.:? "provider")) v)

modelField :: Value -> Maybe Text
modelField v = joinMaybe (parseMaybe (withObject "in" (.:? "model")) v)

enabledField :: Value -> Bool
enabledField v = fromMaybe False (joinMaybe (parseMaybe (withObject "in" (.:? "enabled")) v))

oneShotField :: Value -> Bool
oneShotField v = fromMaybe False (joinMaybe (parseMaybe (withObject "in" (.:? "one_shot")) v))

kindField :: Value -> Maybe Text
kindField v = joinMaybe (parseMaybe (withObject "in" (.:? "kind")) v)

programField :: Value -> Maybe Text
programField v = joinMaybe (parseMaybe (withObject "in" (.:? "program")) v)

argsField :: Value -> Maybe Text
argsField v = joinMaybe (parseMaybe (withObject "in" (.:? "args")) v)

workdirField :: Value -> Maybe (Maybe Text)
workdirField = parseMaybe (withObject "in" (.:? "workdir"))

messageAfterField :: Value -> Maybe Bool
messageAfterField v = joinMaybe (parseMaybe (withObject "in" (.:? "message_after")) v)

enabledOnlyField :: Value -> Bool
enabledOnlyField v = fromMaybe False (joinMaybe (parseMaybe (withObject "in" (.:? "enabled_only")) v))

enabledField' :: Value -> Maybe Bool
enabledField' v = joinMaybe (parseMaybe (withObject "in" (.:? "enabled")) v)

oneShotField' :: Value -> Maybe Bool
oneShotField' v = joinMaybe (parseMaybe (withObject "in" (.:? "one_shot")) v)

joinMaybe :: Maybe (Maybe a) -> Maybe a
joinMaybe = (>>= id)

-- | The create-time task: a program schedule when @kind = "program"@ (then
-- @program@ is required and @prompt@ is the optional after-run message), else
-- today's message schedule (then @prompt@ is required).
createTaskFromValue :: Value -> Either Text (Text, Maybe CronProgram)
createTaskFromValue v = case kindField v of
  Just "program" ->
    case programField v of
      Nothing -> Left "create requires {program:string} for a program schedule"
      Just program ->
        Right ( fromMaybe "" (promptField v)
              , Just CronProgram
                  { cpProgram = program
                  , cpArgs = fromMaybe "" (argsField v)
                  , cpWorkdir = fromMaybe Nothing (workdirField v)
                  , cpMessageAfter = fromMaybe False (messageAfterField v)
                  , cpMessage = fromMaybe "" (promptField v) } )
  Just "message" -> messageTask
  Nothing -> messageTask
  Just other -> Left ("unknown kind: " <> other <> " (expected \"message\" or \"program\")")
  where
    messageTask = case promptField v of
      Nothing -> Left "create requires {prompt:string}"
      Just prompt -> Right (prompt, Nothing)

handleCreate :: CronStore -> Value -> App OpResult
handleCreate store v = do
  case (nameField v, scheduleField v) of
    (Nothing, _) -> pure (errResult "create requires {name:string}")
    (_, Nothing) -> pure (errResult "create requires {schedule:string}")
    (Just name, Just sched) -> case createTaskFromValue v of
      Left e -> pure (errResult e)
      Right (prompt, mTask) -> do
        let mTzStr = timezoneField v
            mAgentDefId = agentDefIdField v
            enabled = enabledField v
            oneShot = oneShotField v
            mProv = providerField v
            mModel = modelField v
        eJob <- liftIO (createJob store NewCronJob
          { ncName = name, ncSchedule = sched, ncTimezone = mTzStr
          , ncPrompt = prompt, ncAgentDefId = mAgentDefId
          , ncProvider = mProv, ncModel = mModel
          , ncEnabled = enabled, ncOneShot = oneShot
          , ncTask = mTask })
        case eJob of
          Left e -> pure (errResult e)
          Right job -> do
            now <- liftIO getCurrentTime
            mNextFire <- liftIO (computeNextFire (cjSchedule job) (cjTimezone job) now)
            let slug = cronJobIdText (cjId job)
            pure (OpResult
              [ TrpText ("created job '" <> name <> "' (id: " <> slug
                         <> "), next fire: " <> tshowUTC mNextFire) ]
              False
              (object [ "action" .= ("create" :: Text), "id" .= slug
                      , "name" .= name, "schedule" .= sched
                      , "kind" .= taskKindOf (cjTask job)
                      , "enabled" .= enabled, "one_shot" .= oneShot
                      , "next_fire" .= mNextFire ]))

handleRead :: CronStore -> Value -> App OpResult
handleRead store v = do
  case idField v >>= either (const Nothing) Just . mkCronJobId of
    Nothing -> pure (errResult "read requires {id:string}")
    Just jid -> do
      mJob <- liftIO (csRead store jid)
      case mJob of
        Nothing -> pure (OpResult
          [ TrpText ("cron job not found: " <> cronJobIdText jid) ] True
          (object [ "action" .= ("read" :: Text), "id" .= cronJobIdText jid, "found" .= False ]))
        Just job -> pure (OpResult
          [ TrpText (renderJob job) ] False
          (object [ "action" .= ("read" :: Text), "id" .= cronJobIdText jid, "found" .= True
                  , "name" .= cjName job, "schedule" .= cronExprText (cjSchedule job)
                  , "kind" .= taskKindOf (cjTask job)
                  , "enabled" .= cjEnabled job, "one_shot" .= cjOneShot job ]))

handleList :: CronStore -> Value -> App OpResult
handleList store v = do
  let enabledOnly = enabledOnlyField v
  jobs <- liftIO (csList store enabledOnly)
  let rendered = case jobs of
        [] -> "(no cron jobs defined)"
        _ -> T.intercalate "\n"
               [ cronJobIdText (cjId j)
                 <> " [" <> (if cjEnabled j then "enabled" else "disabled" :: Text) <> "]: "
                 <> cjName j <> " — " <> cronExprText (cjSchedule j)
                 <> (if taskKindOf (cjTask j) == "program" then " — runs a program" else "" :: Text)
               | j <- jobs ]
  pure (OpResult [TrpText rendered] False
         (object [ "action" .= ("list" :: Text), "count" .= length jobs
                 , "ids" .= map (cronJobIdText . cjId) jobs
                 , "kinds" .= object [ fromText (cronJobIdText (cjId j)) .= taskKindOf (cjTask j)
                                     | j <- jobs ]
                 , "enabled_count" .= length (filter cjEnabled jobs) ]))

handleUpdate :: CronStore -> Value -> App OpResult
handleUpdate store v = do
  case idField v >>= either (const Nothing) Just . mkCronJobId of
    Nothing -> pure (errResult "update requires {id:string}")
    Just jid -> do
      eUpdated <- liftIO (updateJob store jid (CronUpdate
        { cuName = nameField v
        , cuSchedule = scheduleField v
        , cuTimezone = timezoneField v
        , cuPrompt = promptField v
        , cuKind = kindField v
        , cuProgram = programField v
        , cuArgs = argsField v
        , cuWorkdir = joinMaybe (workdirField v)
        , cuMessageAfter = messageAfterField v
        , cuAgentDefId = agentDefIdField v
        , cuProvider = providerField v
        , cuModel = modelField v
        , cuEnabled = enabledField' v
        , cuOneShot = oneShotField' v
        }))
      case eUpdated of
        Left e -> pure (errResult e)
        Right updatedJob -> do
          now <- liftIO getCurrentTime
          mNextFire <- liftIO (computeNextFire (cjSchedule updatedJob) (cjTimezone updatedJob) now)
          pure (OpResult
            [ TrpText ("updated job '" <> cronJobIdText jid <> "'") ] False
            (object [ "action" .= ("update" :: Text), "id" .= cronJobIdText jid
                    , "next_fire" .= mNextFire ]))

handleDelete :: CronStore -> Value -> App OpResult
handleDelete store v = do
  case idField v >>= either (const Nothing) Just . mkCronJobId of
    Nothing -> pure (errResult "delete requires {id:string}")
    Just jid -> do
      mJob <- liftIO (csRead store jid)
      _ <- liftIO (deleteJob store jid)
      let existed = isJust mJob
      pure (OpResult
        [ TrpText (if existed then "deleted" else "deleted (was not present)") ] False
        (object [ "action" .= ("delete" :: Text), "id" .= cronJobIdText jid, "existed" .= existed ]))

handleTrigger :: Maybe CronFireDelegate -> CronStore -> Value -> App OpResult
handleTrigger mFireDelegate store v = do
  now0 <- liftIO getCurrentTime
  case idField v >>= either (const Nothing) Just . mkCronJobId of
    Nothing -> pure (errResult "trigger requires {id:string}")
    Just jid -> do
      mJob <- liftIO (csRead store jid)
      case mJob of
        Nothing -> pure (OpResult
          [ TrpText ("cron job not found: " <> cronJobIdText jid) ] True
          (object [ "action" .= ("trigger" :: Text), "id" .= cronJobIdText jid, "found" .= False ]))
        Just job -> case mFireDelegate of
          Nothing -> pure (errResult "trigger not available (no fire delegate configured)")
          Just fire -> do
            -- A program schedule fires exactly as the clock would: the same
            -- overlap and budget guards, with the budget the gateway uses
            -- (design D4). A message schedule keeps today's path unchanged: it
            -- calls the delegate directly and records no run row.
            eResult <- case cjTask job of
              CtMessage _ -> liftIO (fire job now0)
              CtProgram _ -> liftIO (fireGuarded store defaultMaxConcurrent fire (\_ -> pure ()) now0 job)
            case eResult of
              Left err -> pure (errResult ("trigger failed: " <> err))
              Right (CronSessionStarted sid) -> pure (OpResult
                [ TrpText ("triggered job '" <> cronJobIdText jid
                           <> "', session: " <> sessionIdText sid) ] False
                (object [ "action" .= ("trigger" :: Text), "id" .= cronJobIdText jid
                        , "session_id" .= sessionIdText sid ]))
              Right CronProgramStarted -> pure (OpResult
                [ TrpText ("triggered job '" <> cronJobIdText jid
                           <> "', program '" <> taskProgramOrEmpty (cjTask job) <> "'") ] False
                (object [ "action" .= ("trigger" :: Text), "id" .= cronJobIdText jid
                        , "kind" .= ("program" :: Text) ]))

handleEnable :: CronStore -> Value -> App OpResult
handleEnable store v = do
  case idField v >>= either (const Nothing) Just . mkCronJobId of
    Nothing -> pure (errResult "enable requires {id:string}")
    Just jid -> do
      eJob <- liftIO (setJobEnabled store jid True)
      case eJob of
        Left _ -> pure (OpResult
          [ TrpText ("cron job not found: " <> cronJobIdText jid) ] True
          (object [ "action" .= ("enable" :: Text), "id" .= cronJobIdText jid, "found" .= False ]))
        Right job -> do
          now <- liftIO getCurrentTime
          mNextFire <- liftIO (computeNextFire (cjSchedule job) (cjTimezone job) now)
          pure (OpResult
            [ TrpText ("enabled job '" <> cronJobIdText jid <> "', next fire: " <> tshowUTC mNextFire) ] False
            (object [ "action" .= ("enable" :: Text), "id" .= cronJobIdText jid, "next_fire" .= mNextFire ]))

handleDisable :: CronStore -> Value -> App OpResult
handleDisable store v = do
  case idField v >>= either (const Nothing) Just . mkCronJobId of
    Nothing -> pure (errResult "disable requires {id:string}")
    Just jid -> do
      eJob <- liftIO (setJobEnabled store jid False)
      case eJob of
        Left _ -> pure (OpResult
          [ TrpText ("cron job not found: " <> cronJobIdText jid) ] True
          (object [ "action" .= ("disable" :: Text), "id" .= cronJobIdText jid, "found" .= False ]))
        Right _job -> do
          pure (OpResult
            [ TrpText ("disabled job '" <> cronJobIdText jid <> "'") ] False
            (object [ "action" .= ("disable" :: Text), "id" .= cronJobIdText jid ]))

authorizeCronManage :: Value -> Either Text ()
authorizeCronManage v =
  case parseCronAction v of
    Left e -> Left e
    Right action -> case action of
      CaCreate -> do
        case (nameField v, scheduleField v) of
          (Just name, Just sched) -> do
            whenB (T.null name || T.length name > 100) (Left "name must be 1-100 characters")
            case mkCronExpr sched of
              Left e -> Left e
              Right _ -> case timezoneField v of
                Just tzText -> const (Right ()) =<< mkCronTimeZone tzText
                Nothing -> Right ()
            -- Either a message (kind message) or a program (kind program) is
            -- required — a program-only create must not be refused here.
            case createTaskFromValue v of
              Left e -> Left e
              Right _ -> Right ()
          _ -> Left "create requires {name, schedule, prompt | program}"
      CaRead    -> checkId v "read"
      CaList    -> Right ()
      CaUpdate  -> do
        _ <- checkId v "update"
        let hasField = any isJust [ nameField v, scheduleField v, timezoneField v
                                  , promptField v, providerField v, modelField v
                                  , kindField v, programField v, argsField v
                                  , joinMaybe (workdirField v) ]
                      || isJust (messageAfterField v)
                      || isJust (enabledField' v) || isJust (oneShotField' v)
        -- The kind, when supplied, must be one of the two.
        case kindField v of
          Just k | k /= "message" && k /= "program" ->
            Left ("unknown kind: " <> k <> " (expected \"message\" or \"program\")")
          _ -> pure ()
        if hasField then Right () else Left "update requires at least one field to update"
      CaDelete  -> checkId v "delete"
      CaTrigger -> checkId v "trigger"
      CaEnable  -> checkId v "enable"
      CaDisable -> checkId v "disable"

checkId :: Value -> Text -> Either Text ()
checkId v actionName =
  case idField v of
    Nothing -> Left (actionName <> " requires {id:string}")
    Just t -> const (Right ()) =<< mkCronJobId t

cronManageOp :: Maybe CronFireDelegate -> CronStore -> SessionId -> Opcode
cronManageOp mFireDelegate store _session = TrustedOpcode
  { toName = OpName "CRON_MANAGE"
  , toTrust = Audited
  , toDesc = "Manage cron jobs. Use action to select: create (new job), read (by id), list (all jobs), update (modify by id), delete (by id, idempotent), trigger (fire immediately), enable (enable job), disable (pause job)."
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          [ fromText "action" .= object
              [ "type" .= ("string" :: Text)
              , "enum" .= (["create","read","list","update","delete","trigger","enable","disable"] :: [Text])
              , "description" .= ("Operation to perform." :: Text) ]
          , fromText "id" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Cron job id ([a-z0-9-]+) (read, update, delete, trigger, enable, disable)." :: Text) ]
          , fromText "name" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Human-readable job name, max 100 chars (create, update)." :: Text) ]
          , fromText "schedule" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("5-field cron expression, e.g. \"0 9 * * 1-5\" (create, update)." :: Text) ]
          , fromText "timezone" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("IANA timezone, e.g. \"America/New_York\" (create, update)." :: Text) ]
          , fromText "prompt" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Prompt to run on each fire, max 4000 chars (create, update)." :: Text) ]
          , fromText "kind" .= object
              [ "type" .= ("string" :: Text)
              , "enum" .= (["message","program"] :: [Text])
              , "description" .= ("What a run does: \"message\" sends prompt to an agent, \"program\" runs a program. Absent on decode: \"message\". A program schedule needs program; prompt is then the optional message sent after the output (create, update)." :: Text) ]
          , fromText "program" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("The program to run: a bare name, /abs/path, ~/... or ./... (1-255 chars). Required for kind program (create, update)." :: Text) ]
          , fromText "args" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Arguments handed to the program, separated by spaces. Nothing is interpreted by a shell: no quotes, variables, globs or ; (up to 1,000 chars) (create, update)." :: Text) ]
          , fromText "workdir" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Working directory: /abs/path or ~/...; absent or \"\" is the home directory. Not inside ~/.seal (create, update)." :: Text) ]
          , fromText "message_after" .= object
              [ "type" .= ("boolean" :: Text)
              , "description" .= ("Open a session with what the program printed, when it printed something (create, update). Default: false." :: Text) ]
          , fromText "agent_def_id" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Agent def id to use (create, update). Default: default agent." :: Text) ]
          , fromText "provider" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Provider override for this job (create, update). Omit or send \"\" to use Seal's configured default provider." :: Text) ]
          , fromText "model" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Model override for this job (create, update). Omit or send \"\" to use Seal's configured default model." :: Text) ]
          , fromText "enabled" .= object
              [ "type" .= ("boolean" :: Text)
              , "description" .= ("Initial enabled state (create, update). Default: false on create." :: Text) ]
          , fromText "one_shot" .= object
              [ "type" .= ("boolean" :: Text)
              , "description" .= ("If true, auto-disable after first run (create, update). Default: false." :: Text) ]
          , fromText "enabled_only" .= object
              [ "type" .= ("boolean" :: Text)
              , "description" .= ("List only enabled jobs (list). Default: false." :: Text) ]
          ]
      , "required" .= (["action"] :: [Text])
      ]
  , toOutSchema = object []
  , toAuthorize = authorizeCronManage
  , toBlocking = False
  , toRun = \_ v ->
      case parseCronAction v of
        Left e -> pure (errResult e)
        Right action -> case action of
          CaCreate  -> handleCreate store v
          CaRead    -> handleRead store v
          CaList    -> handleList store v
          CaUpdate  -> handleUpdate store v
          CaDelete  -> handleDelete store v
          CaTrigger -> handleTrigger mFireDelegate store v
          CaEnable  -> handleEnable store v
          CaDisable -> handleDisable store v
  }

errResult :: Text -> OpResult
errResult msg = OpResult [TrpText msg] True (object [])

-- | A job as text. A message schedule keeps today's lines exactly; a program
-- schedule adds its kind and program lines (design D7).
renderJob :: CronJob -> Text
renderJob j = case cjTask j of
  CtMessage prompt -> T.intercalate "\n"
    [ "id: " <> cronJobIdText (cjId j)
    , "name: " <> cjName j
    , "schedule: " <> cronExprText (cjSchedule j)
    , "timezone: " <> maybe "(host local)" cronTimeZoneText (cjTimezone j)
    , "provider: " <> fromMaybe "(configured default)" (cjProvider j)
    , "model: " <> fromMaybe "(configured default)" (cjModel j)
    , "prompt: " <> prompt
    , "enabled: " <> (if cjEnabled j then "true" else "false" :: Text)
    , "one_shot: " <> (if cjOneShot j then "true" else "false" :: Text)
    , "run_count: " <> T.pack (show (cjRunCount j))
    , "consecutive_failures: " <> T.pack (show (cjConsecutiveFailures j))
    ]
  CtProgram p -> T.intercalate "\n"
    [ "id: " <> cronJobIdText (cjId j)
    , "name: " <> cjName j
    , "kind: program"
    , "schedule: " <> cronExprText (cjSchedule j)
    , "timezone: " <> maybe "(host local)" cronTimeZoneText (cjTimezone j)
    , "program: " <> cpProgram p
    , "args: " <> (if T.null (cpArgs p) then "(none)" else cpArgs p)
    , "workdir: " <> fromMaybe "(home directory)" (cpWorkdir p)
    , "message_after: " <> (if cpMessageAfter p then "true" else "false" :: Text)
    , "provider: " <> fromMaybe "(configured default)" (cjProvider j)
    , "model: " <> fromMaybe "(configured default)" (cjModel j)
    , "prompt: " <> (if T.null (cpMessage p) then "(none)" else cpMessage p)
    , "enabled: " <> (if cjEnabled j then "true" else "false" :: Text)
    , "one_shot: " <> (if cjOneShot j then "true" else "false" :: Text)
    , "run_count: " <> T.pack (show (cjRunCount j))
    , "consecutive_failures: " <> T.pack (show (cjConsecutiveFailures j))
    ]

-- | What kind a task is, as the wire spells it.
taskKindOf :: CronTask -> Text
taskKindOf (CtMessage _) = "message"
taskKindOf (CtProgram _) = "program"

-- | A program task's program, or @""@ for a message task.
taskProgramOrEmpty :: CronTask -> Text
taskProgramOrEmpty (CtMessage _) = ""
taskProgramOrEmpty (CtProgram p) = cpProgram p

tshowUTC :: Maybe UTCTime -> Text
tshowUTC = maybe "unknown" (T.pack . show)

whenB :: Bool -> Either Text () -> Either Text ()
whenB True e = e
whenB False _ = Right ()
