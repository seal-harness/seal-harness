{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.HealthSpec (spec) where

import Control.Exception (ErrorCall (..), throwIO)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (find)
import Data.Time (UTCTime (..), addUTCTime, fromGregorian)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Test.QuickCheck

import Seal.Gateway.Health
import Seal.Gateway.StreamBroker (BrokerEvent (..), newStreamBroker, subscribe)
import Seal.Core.Types (mkSessionId)
import Seal.Security.Vault (VaultHandle (..))
import Seal.Security.WebAuthn.Types (AccessMode (..))
import Seal.Transcript.TurnFailure (FailureCause (..))

t0 :: UTCTime
t0 = UTCTime (fromGregorian 2026 11 1) 0

-- | A vault handle that fails the test if anything calls it.
untouchable :: VaultHandle
untouchable = VaultHandle
  { vhInit = boom, vhUnlock = boom, vhLock = boom, vhGet = const boom
  , vhPut = \_ _ -> boom, vhDelete = const boom, vhList = boom, vhStatus = boom
  , vhRekey = \_ _ _ -> boom }
  where
    boom :: IO a
    boom = throwIO (ErrorCall "a health check called the vault")

sources :: HealthSources
sources = HealthSources
  { _healthSources_now = pure t0
  , _healthSources_access = pure (Just (AccessPasskey, 1))
  , _healthSources_vault = pure (True, True)
  , _healthSources_provider = pure (Just (ProviderAnswered t0))
  , _healthSources_scheduler = pure (Just t0, 60, 1, Just (addUTCTime 60 t0))
  , _healthSources_channels = pure (Just 0)
  }

genStatus :: Gen CheckStatus
genStatus = elements
  [CheckOk, CheckAttention, CheckFailed, CheckNotChecked, CheckUnknown, CheckNotApplicable]

spec :: Spec
spec = describe "Seal.Gateway.Health" $ do
  it "reports the vault open without calling it" $
    withSystemTempDirectory "health" $ \dir -> do
      ref <- newIORef (Just untouchable)
      held <- vaultHeld ref (dir </> "vault.age")
      held `shouldBe` (True, False)
      checks <- runHealthChecks sources { _healthSources_vault = vaultHeld ref (dir </> "vault.age") }
      fst (overallOf checks) `shouldBe` "ok"

  it "is ok only when every check that applies is ok" $ property $
    forAll (resize 6 (listOf genStatus)) $ \ss ->
      let checks = [ Check "c" s "code" Nothing [] | s <- ss ]
          applies = filter (/= CheckNotApplicable) ss
      in (fst (overallOf checks) == "ok") == all (== CheckOk) applies

  it "counts access control being off as a setting, not as unknown health" $ do
    open1 <- runHealthChecks sources { _healthSources_access = pure (Just (AccessOpen, 0)) }
    open2 <- runHealthChecks sources { _healthSources_access = pure Nothing }
    map (fmap _check_code . find ((== "access") . _check_id)) [open1, open2]
      `shouldBe` [Just "access_open", Just "access_open"]
    fst (overallOf open1) `shouldBe` "ok"
    fst (overallOf open2) `shouldBe` "ok"

  it "shows a configured channel as not checked, never as ready" $ do
    checks <- runHealthChecks sources { _healthSources_channels = pure (Just 2) }
    overallOf checks `shouldBe` ("unknown", ["channels_not_checked"])

  it "keeps answering when one check fails to read" $ do
    checks <- runHealthChecks sources { _healthSources_provider = throwIO (ErrorCall "x") }
    map _check_id checks `shouldBe` ["access", "vault", "provider", "schedules", "channels"]
    overallOf checks `shouldBe` ("unknown", ["check_failed"])

  it "says the scheduler stopped when it hasn't ticked for two intervals" $
    _check_status (schedulesCheck (addUTCTime 121 t0) (Just t0, 60, 1, Nothing)) `shouldBe` CheckFailed

  it "takes the provider's state only from provider failures" $ do
    providerOutcomeOf CauseProviderTimeout t0 `shouldBe` Just (ProviderFailedWith "provider-timeout" t0)
    providerOutcomeOf CauseReplyBrokeOff t0 `shouldBe` Just (ProviderFailedWith "reply-broke-off" t0)
    providerOutcomeOf CauseNoSpace t0 `shouldBe` Nothing

  it "sends the health frame only when the summary changes" $ do
    broker <- newStreamBroker 8
    events <- newIORef []
    sid <- either (fail . show) pure (mkSessionId "any")
    _ <- subscribe broker sid (\e -> modifyIORef' events (e :)) (pure ())
    provider <- newIORef (Just (ProviderAnswered t0))
    n <- newHealthNotifier sources { _healthSources_provider = readIORef provider } broker
    announceHealthIfChanged n
    announceHealthIfChanged n
    writeIORef provider (Just (ProviderFailedWith "provider-timeout" t0))
    announceHealthIfChanged n
    got <- readIORef events
    length [ () | BeHealth _ <- got ] `shouldBe` 2
    case got of
      (BeHealth v : _) -> v `shouldBe` healthSummaryJson
        [ Check "provider" CheckFailed "provider-timeout" Nothing [] ]
      _ -> expectationFailure "no health frame"
