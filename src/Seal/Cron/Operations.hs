{-# LANGUAGE OverloadedStrings #-}
module Seal.Cron.Operations
  ( createJob
  , updateJob
  , updateJobWhen
  , setJobEnabled
  , deleteJob
  , dedupSlug
  , CronUpdate (..)
  ) where

import Control.Applicative ((<|>))
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime, getCurrentTime)

import Seal.Agent.Def.Types (mkAgentDefId)
import Seal.Providers.Registry (isProviderName)
import Seal.Cron.Types
import Seal.Cron.Store

data CronUpdate = CronUpdate
  { cuName       :: Maybe Text
  , cuSchedule   :: Maybe Text
  , cuTimezone   :: Maybe Text
  , cuPrompt     :: Maybe Text
  , cuAgentDefId :: Maybe Text
  , cuProvider   :: Maybe Text
  , cuModel      :: Maybe Text
  , cuEnabled    :: Maybe Bool
  , cuOneShot    :: Maybe Bool
  }

createJob
  :: CronStore
  -> Text
  -> Text
  -> Maybe Text
  -> Text
  -> Maybe Text
  -> Maybe Text
  -> Maybe Text
  -> Bool
  -> Bool
  -> IO (Either Text CronJob)
createJob store name schedStr mTzStr prompt mAgentDefId mProvider mModel enabled oneShot
  | T.null name || T.length name > 100 =
      pure (Left "name must be 1-100 characters")
  | T.null prompt || T.length prompt > 4000 =
      pure (Left "prompt must be 1-4000 characters")
  | "/" `T.isPrefixOf` T.stripStart prompt =
      pure (Left "prompt must not start with '/'")
  | otherwise =
      case mkCronExpr schedStr of
        Left e -> pure (Left e)
        Right expr -> do
          mValidTz <- validateTimezone mTzStr
          case mValidTz of
            Left e -> pure (Left e)
            Right mTz ->
              case validateAgentDefId mAgentDefId of
                Left e -> pure (Left e)
                Right mValidAid ->
                  case validateProvider mProvider of
                    Left e -> pure (Left e)
                    Right mValidProv -> do
                      allJobs <- csList store False
                      if length allJobs >= 100
                        then pure (Left "maximum job count (100) reached")
                        else do
                          let baseSlug = slugify name
                          existingIds <- map (cronJobIdText . cjId) <$> csList store False
                          let slug = dedupSlug baseSlug existingIds
                          case mkCronJobId slug of
                            Left e -> pure (Left e)
                            Right jid -> do
                              now <- getCurrentTime
                              let job = CronJob
                                    { cjId = jid, cjName = name
                                    , cjSchedule = expr, cjTimezone = mTz
                                    , cjPrompt = prompt
                                    , cjAgentDefId = mValidAid
                                    , cjProvider = mValidProv
                                    , cjModel = validateModel mModel
                                    , cjEnabled = enabled
                                    , cjOneShot = oneShot
                                    , cjCreatedAt = now, cjUpdatedAt = now
                                    , cjLastFire = Nothing
                                    , cjRunCount = 0
                                    , cjConsecutiveFailures = 0 }
                              csCreate store job
                              pure (Right job)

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
      found <- csModify store jid (\j -> if current j then apply now j else j)
      pure $ case found of
        Nothing -> Left ("cron job not found: " <> cronJobIdText jid)
        Just j
          | current j -> Right (Right (apply now j))
          | otherwise -> Right (Left j)

updateJobValidated :: CronStore -> CronJob -> CronUpdate -> IO (Either Text CronJob)
updateJobValidated store job upd = do
  eApply <- validateUpdate upd
  case eApply of
    Left e -> pure (Left e)
    Right apply -> do
      now <- getCurrentTime
      let updatedJob = apply now job
      csSave store updatedJob
      pure (Right updatedJob)

validateUpdate :: CronUpdate -> IO (Either Text (UTCTime -> CronJob -> CronJob))
validateUpdate upd
  | Just name <- cuName upd
  , T.null name || T.length name > 100 =
      pure (Left "name must be 1-100 characters")
  | Just prompt <- cuPrompt upd
  , T.null prompt || T.length prompt > 4000 =
      pure (Left "prompt must be 1-4000 characters")
  | Just prompt <- cuPrompt upd
  , "/" `T.isPrefixOf` T.stripStart prompt =
      pure (Left "prompt must not start with '/'")
  | otherwise = do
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

applyUpdate
  :: CronJob
  -> CronUpdate
  -> Maybe CronTimeZone
  -> Maybe Text
  -> Maybe Text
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
  , cjPrompt   = fromMaybe (cjPrompt job) (cuPrompt upd)
  , cjAgentDefId = mValidAid <|> cjAgentDefId job
  , cjProvider = applyTriState (cjProvider job) (cuProvider upd) mValidProv
  , cjModel    = applyTriState (cjModel job) (cuModel upd)
                   (validateModel (cuModel upd))
  , cjEnabled  = fromMaybe (cjEnabled job) (cuEnabled upd)
  , cjOneShot  = fromMaybe (cjOneShot job) (cuOneShot upd)
  , cjUpdatedAt = now
  }

applyTriState :: Maybe Text -> Maybe Text -> Maybe Text -> Maybe Text
applyTriState current supplied validated =
  case supplied of
    Nothing -> current
    Just raw
      | T.null raw -> Nothing
      | otherwise  -> validated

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

deleteJob :: CronStore -> CronJobId -> IO (Either Text ())
deleteJob store jid = do
  csDelete store jid
  pure (Right ())

dedupSlug :: Text -> [Text] -> Text
dedupSlug base existingIds
  | base `notElem` existingIds = base
  | otherwise = go (2 :: Int)
  where
    go :: Int -> Text
    go n = let c = base <> "-" <> T.pack (show n)
           in if c `notElem` existingIds then c else go (n + 1)

validateTimezone :: Maybe Text -> IO (Either Text (Maybe CronTimeZone))
validateTimezone Nothing = pure (Right Nothing)
validateTimezone (Just tzStr) = case mkCronTimeZone tzStr of
  Left e -> pure (Left e)
  Right tz -> do
    eValid <- validateCronTimeZone tz
    pure $ case eValid of
      Left e -> Left e
      Right _ -> Right (Just tz)

validateAgentDefId :: Maybe Text -> Either Text (Maybe Text)
validateAgentDefId Nothing = Right Nothing
validateAgentDefId (Just aidStr) = case mkAgentDefId aidStr of
  Left e -> Left e
  Right _ -> Right (Just aidStr)

validateProvider :: Maybe Text -> Either Text (Maybe Text)
validateProvider Nothing = Right Nothing
validateProvider (Just provStr)
  | T.null provStr = Right Nothing
  | isProviderName provStr = Right (Just provStr)
  | otherwise = Left ("invalid provider name: " <> provStr)

validateModel :: Maybe Text -> Maybe Text
validateModel Nothing = Nothing
validateModel (Just m) = if T.null m then Nothing else Just m
