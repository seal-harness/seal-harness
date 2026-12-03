{-# LANGUAGE OverloadedStrings #-}
-- | System health for the status page: @GET /api/health/checks@.
--
-- Every check reads what the gateway already knows. None of them runs
-- anything, calls a provider or touches the network, and the vault check
-- only looks at whether a vault handle is held: it never reads or decrypts,
-- so it can't cause a hardware-key prompt.
module Seal.Gateway.Health
  ( CheckStatus (..)
  , checkStatusWire
  , Check (..)
  , ProviderOutcome (..)
  , HealthSources (..)
  , HealthDeps (..)
  , accessCheck
  , vaultCheck
  , providerCheck
  , schedulesCheck
  , channelsCheck
  , overallOf
  , healthJson
  , runHealthChecks
  , providerOutcomeOf
  , vaultHeld
  , HealthNotifier
  , newHealthNotifier
  , announceHealthIfChanged
  , healthSummaryJson
  ) where

import Control.Exception (SomeException, catch)
import Data.Aeson (Value, object, (.=))
import Data.Aeson.Types (Pair)
import Data.Text (Text)
import Control.Concurrent.STM (TVar, atomically, newTVarIO, swapTVar)
import Control.Monad (when)
import Data.IORef (IORef, readIORef)
import Data.Maybe (isJust)
import Data.Time (NominalDiffTime, UTCTime, diffUTCTime)
import System.Directory (doesFileExist)

import Seal.Gateway.StreamBroker (StreamBroker, broadcast)
import Seal.Gateway.Types.Stream (BrokerEvent (..))
import Seal.Security.Vault (VaultHandle)
import Seal.Security.WebAuthn.Types (AccessMode (..), accessModeText)
import Seal.Transcript.TurnFailure (FailureCause (..), causeWire)

-- | What a check found.
data CheckStatus
  = CheckOk
  | CheckAttention
  | CheckFailed
  | CheckNotChecked
  | CheckUnknown
  | CheckNotApplicable
  deriving stock (Eq, Show)

checkStatusWire :: CheckStatus -> Text
checkStatusWire = \case
  CheckOk -> "ok"
  CheckAttention -> "attention"
  CheckFailed -> "failed"
  CheckNotChecked -> "not_checked"
  CheckUnknown -> "unknown"
  CheckNotApplicable -> "not_applicable"

-- | One check's result. @code@ is from a fixed list; @data@ holds counts and
-- times only.
data Check = Check
  { _check_id :: !Text
  , _check_status :: !CheckStatus
  , _check_code :: !Text
  , _check_checkedAt :: !(Maybe UTCTime)
  , _check_data :: ![Pair]
  }

-- | The outcome of the last real provider call, from finished turns.
data ProviderOutcome
  = ProviderAnswered !UTCTime
  | ProviderFailedWith !Text !UTCTime
    -- ^ The failure's cause code.
  deriving stock (Eq, Show)

-- | What the checks read, all from memory or local settings.
data HealthSources = HealthSources
  { _healthSources_now :: IO UTCTime
  , _healthSources_access :: IO (Maybe (AccessMode, Int))
    -- ^ The access mode and the number of passkeys; 'Nothing' when this
    -- gateway runs without access control.
  , _healthSources_vault :: IO (Bool, Bool)
    -- ^ Whether a vault handle is held, and whether a vault file exists.
  , _healthSources_provider :: IO (Maybe ProviderOutcome)
  , _healthSources_scheduler :: IO (Maybe UTCTime, NominalDiffTime, Int, Maybe UTCTime)
    -- ^ The scheduler's last tick, its tick interval, how many schedules
    -- are on, and the next run.
  , _healthSources_channels :: IO (Maybe Int)
    -- ^ How many channels are configured; 'Nothing' when the settings
    -- can't be read.
  }

-- | What the gateway's health route needs: the sources the checks read, and
-- what to call after something they read changed.
data HealthDeps = HealthDeps
  { _healthDeps_sources :: HealthSources
  , _healthDeps_changed :: IO ()
    -- ^ Sends the @health@ frame if the summary is different.
  , _healthDeps_providerTested :: ProviderOutcome -> IO ()
    -- ^ A provider test really called a provider: record how it went.
  }

accessCheck :: Maybe (AccessMode, Int) -> Check
accessCheck = \case
  Nothing -> mk CheckOk "access_open" []
  Just (mode, passkeys) ->
    let d = [ "mode" .= accessModeText mode, "passkeys" .= passkeys ]
    in case mode of
      AccessPasskey | passkeys > 0 -> mk CheckOk "passkey_required" d
                    | otherwise -> mk CheckAttention "no_passkeys" d
      AccessOpen -> mk CheckOk "access_open" d
      AccessUnconfigured -> mk CheckAttention "access_not_set_up" d
  where
    mk s c = Check "access" s c Nothing

vaultCheck :: (Bool, Bool) -> Check
vaultCheck (held, fileExists)
  | held = mk CheckOk "vault_available"
  | fileExists = mk CheckAttention "vault_locked"
  | otherwise = mk CheckNotApplicable "vault_not_set_up"
  where
    mk s c = Check "vault" s c Nothing []

providerCheck :: Maybe ProviderOutcome -> Check
providerCheck = \case
  Nothing -> Check "provider" CheckNotChecked "provider_not_used_yet" Nothing []
  Just (ProviderAnswered at) -> Check "provider" CheckOk "provider_answered" (Just at) []
  Just (ProviderFailedWith code at) -> Check "provider" CheckFailed code (Just at) []

-- | The scheduler counts as running when it ticked within two intervals.
schedulesCheck :: UTCTime -> (Maybe UTCTime, NominalDiffTime, Int, Maybe UTCTime) -> Check
schedulesCheck now (lastTick, interval, on, nextRun)
  | on == 0 = mk CheckNotApplicable "no_schedules_on"
  | maybe True (\t -> diffUTCTime now t > 2 * interval) lastTick = mk CheckFailed "scheduler_not_running"
  | otherwise = mk CheckOk "scheduler_running"
  where
    mk s c = Check "schedules" s c lastTick [ "on" .= on, "nextRunAt" .= nextRun ]

-- | Channels can't be checked yet: a configured channel reads as not
-- checked, never as ready.
channelsCheck :: Maybe Int -> Check
channelsCheck = \case
  Nothing -> mk CheckUnknown "settings_unreadable" []
  Just 0 -> mk CheckNotApplicable "no_channels" []
  Just n -> mk CheckNotChecked "channels_not_checked" [ "configured" .= n ]
  where
    mk s c = Check "channels" s c Nothing

-- | The overall state and its reasons. @ok@ only when every check that
-- applies is ok; any @failed@ or @attention@ makes it @attention@; otherwise
-- a check not checked or unknown makes it @unknown@. Not-applicable checks
-- don't count.
overallOf :: [Check] -> (Text, [Text])
overallOf checks
  | not (null bad) = ("attention", map _check_code bad)
  | not (null unsure) = ("unknown", map _check_code unsure)
  | otherwise = ("ok", [])
  where
    statusIn ss c = _check_status c `elem` ss
    bad = filter (statusIn [CheckFailed, CheckAttention]) checks
    unsure = filter (statusIn [CheckNotChecked, CheckUnknown]) checks

healthJson :: [Check] -> Value
healthJson checks = object
  [ "overall" .= overall
  , "reasons" .= reasons
  , "checks" .= map checkJson checks
  ]
  where
    (overall, reasons) = overallOf checks
    checkJson c = object
      [ "id" .= _check_id c
      , "status" .= checkStatusWire (_check_status c)
      , "code" .= _check_code c
      , "checkedAt" .= _check_checkedAt c
      , "data" .= object (_check_data c)
      ]

-- | Read every source and build the checks. One source that throws doesn't
-- stop the others: its check reads as unknown.
runHealthChecks :: HealthSources -> IO [Check]
runHealthChecks src = do
  now <- _healthSources_now src
  sequence
    [ guarded "access" (accessCheck <$> _healthSources_access src)
    , guarded "vault" (vaultCheck <$> _healthSources_vault src)
    , guarded "provider" (providerCheck <$> _healthSources_provider src)
    , guarded "schedules" (schedulesCheck now <$> _healthSources_scheduler src)
    , guarded "channels" (channelsCheck <$> _healthSources_channels src)
    ]
  where
    guarded cid act = act `catchAny` \_ -> pure (Check cid CheckUnknown "check_failed" Nothing [])

catchAny :: IO a -> (SomeException -> IO a) -> IO a
catchAny = catch

-- | What a turn failure says about the provider: a provider failure is the
-- provider's last outcome; any other failure says nothing about it.
providerOutcomeOf :: FailureCause -> UTCTime -> Maybe ProviderOutcome
providerOutcomeOf cause at
  | isProviderCause = Just (ProviderFailedWith (causeWire cause) at)
  | otherwise = Nothing
  where
    isProviderCause = case cause of
      CauseProviderUnresolved -> True
      CauseProviderRateLimited -> True
      CauseProviderKeyRejected -> True
      CauseProviderTimeout -> True
      CauseProviderUnreachable -> True
      CauseReplyBrokeOff -> True
      CauseProviderError -> True
      CauseUnusableResponse -> True
      _ -> False

-- | The vault source: whether a handle is held, and whether the vault file
-- exists. It never calls the handle, so no check can read or decrypt the
-- vault or cause a hardware-key prompt.
vaultHeld :: IORef (Maybe VaultHandle) -> FilePath -> IO (Bool, Bool)
vaultHeld ref vaultFile = (,) . isJust <$> readIORef ref <*> doesFileExist vaultFile

-- | Sends the @health@ frame when the summary changes.
data HealthNotifier = HealthNotifier
  { _healthNotifier_sources :: HealthSources
  , _healthNotifier_broker :: StreamBroker
  , _healthNotifier_last :: TVar (Maybe Value)
  }

newHealthNotifier :: HealthSources -> StreamBroker -> IO HealthNotifier
newHealthNotifier src broker = HealthNotifier src broker <$> newTVarIO Nothing

-- | The summary frame: the overall state, how many checks need attention,
-- and the reasons. Codes and counts only.
healthSummaryJson :: [Check] -> Value
healthSummaryJson checks = object
  [ "type" .= ("health" :: Text)
  , "overall" .= overall
  , "attention" .= length (filter ((`elem` [CheckFailed, CheckAttention]) . _check_status) checks)
  , "reasons" .= reasons
  ]
  where
    (overall, reasons) = overallOf checks

-- | Re-read the checks after something they depend on changed, and tell
-- every browser when the summary is different from the last one sent.
announceHealthIfChanged :: HealthNotifier -> IO ()
announceHealthIfChanged n = do
  frame <- healthSummaryJson <$> runHealthChecks (_healthNotifier_sources n)
  previous <- atomically (swapTVar (_healthNotifier_last n) (Just frame))
  when (previous /= Just frame) $
    broadcast (_healthNotifier_broker n) (BeHealth frame)
