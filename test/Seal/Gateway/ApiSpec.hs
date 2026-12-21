{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiSpec (spec) where

import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec (Spec, describe, runIO)

import qualified Seal.Gateway.ApiPreambleSpec
import qualified Seal.Gateway.ApiHealthSpec
import qualified Seal.Gateway.ApiTabsSpec
import qualified Seal.Gateway.ApiSessionsNewSpec
import qualified Seal.Gateway.ApiSetupSpec
import qualified Seal.Gateway.ApiMachinesSpec
import qualified Seal.Gateway.ApiHarnessSpec
import qualified Seal.Gateway.ApiSessionsSpec
import qualified Seal.Gateway.ApiTranscriptSpec
import qualified Seal.Gateway.ApiListsSpec
import qualified Seal.Gateway.ApiSessionSettingsSpec
import qualified Seal.Gateway.ApiAgentsSpec
import qualified Seal.Gateway.ApiSkillsSpec
import qualified Seal.Gateway.ApiReposSpec
import qualified Seal.Gateway.ApiSecretsSpec
import qualified Seal.Gateway.ApiRepoAuthSpec
import qualified Seal.Gateway.ApiProvidersSpec
import qualified Seal.Gateway.ApiProvidersReadinessSpec
import qualified Seal.Gateway.ApiChannelsSpec
import qualified Seal.Gateway.ApiUiStateSpec
import qualified Seal.Gateway.ApiCronSpec
import qualified Seal.Gateway.ApiSessionAgentsSpec
import qualified Seal.Gateway.ApiSendSpec

-- | The gateway API specs, by resource.
--
-- Each sub-spec is spliced in at this describe's own level rather than nested
-- under a new one, so every test keeps the full name it had when this was a
-- single module (@Seal.Gateway.API > <test>@). The shared temp dir is created
-- once here and handed down, because a per-module dir would change how many
-- times each test path runs.
spec :: Spec
spec = describe "Seal.Gateway.API" $ do
  -- Shared temp dir for all mkApp-based tests. POST /api/tabs/new with
  -- kind=provider calls newSession, which writes session.json under
  -- spState/sessions/. With spState="" that resolves to ./sessions/ in the
  -- CWD, polluting the repo root. The temp dir isolates these writes.
  -- runIO runs at spec-construction time; the OS cleans up $TMPDIR
  -- (/var/folders/... on macOS) automatically.
  sharedStateDir <- runIO $ do
    dir <- withSystemTempDirectory "seal-api-spec" pure
    createDirectoryIfMissing True (dir </> "sessions")
    pure dir

  Seal.Gateway.ApiPreambleSpec.spec
  Seal.Gateway.ApiHealthSpec.specWith sharedStateDir
  Seal.Gateway.ApiTabsSpec.specWith sharedStateDir
  Seal.Gateway.ApiSessionsNewSpec.specWith sharedStateDir
  Seal.Gateway.ApiSetupSpec.specWith sharedStateDir
  Seal.Gateway.ApiMachinesSpec.specWith sharedStateDir
  Seal.Gateway.ApiHarnessSpec.specWith sharedStateDir
  Seal.Gateway.ApiSessionsSpec.specWith sharedStateDir
  Seal.Gateway.ApiTranscriptSpec.specWith sharedStateDir
  Seal.Gateway.ApiListsSpec.spec
  Seal.Gateway.ApiSessionSettingsSpec.specWith sharedStateDir
  Seal.Gateway.ApiAgentsSpec.specWith sharedStateDir
  Seal.Gateway.ApiSkillsSpec.specWith sharedStateDir
  Seal.Gateway.ApiReposSpec.specWith sharedStateDir
  Seal.Gateway.ApiSecretsSpec.specWith sharedStateDir
  Seal.Gateway.ApiRepoAuthSpec.spec
  Seal.Gateway.ApiProvidersSpec.specWith sharedStateDir
  Seal.Gateway.ApiProvidersReadinessSpec.specWith sharedStateDir
  Seal.Gateway.ApiChannelsSpec.spec
  Seal.Gateway.ApiUiStateSpec.specWith sharedStateDir
  Seal.Gateway.ApiCronSpec.spec
  Seal.Gateway.ApiSessionAgentsSpec.spec
  Seal.Gateway.ApiSendSpec.spec
