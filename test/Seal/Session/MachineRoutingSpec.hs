{-# LANGUAGE OverloadedStrings #-}
module Seal.Session.MachineRoutingSpec (spec) where

import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Config.Machines
  ( MachineName, MachineRegistry (..), localMachineName, mkMachineName
  , resolveRegistryForSecurity )
import Seal.Config.Paths (SealPaths (..), machinesFilePath)
import Seal.Config.Security
  ( SecurityConfig (..), UntrustedExecFileConfig (..), defaultSecurityConfig )
import Seal.Core.Types (mkSystemSessionId)
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Session.Workdir
  ( mkSessionExecFor, seUIOEnv, seWorkspaceRoot )
import Seal.SourceControl.Clone (stubCloneDeps)
import Seal.Tools.Exec.Machine (rtSelectable, rtSession)
import Seal.Tools.Exec.Remote (mkFakeRemoteRunner)
import Seal.Tools.Exec.UIO.Internal (uieMachines)

spec :: Spec
spec = describe "WU-5 the session's routing reaches the dispatcher" $ do

  it "a session on machine A can name machine B" $
    withTwoMachines $ \paths secCfg -> do
      exec <- mkSessionExecFor paths secCfg (mkSystemSessionId "s-route-1")
                 stubCloneDeps (mkFakeRemoteRunner (Right "")) Nothing
                 (Just (machine "alpha"))
      let routing = uieMachines (seUIOEnv exec)
      rtSession routing `shouldBe` machine "alpha"
      show (rtSelectable routing) `shouldContain` "beta"

  it "the selectable set is the registry's, not a singleton" $
    withTwoMachines $ \paths secCfg -> do
      eReg <- resolveRegistryForSecurity paths secCfg
      reg <- case eReg of
        Left e   -> expectationFailure ("fixture: " <> T.unpack e) >> error "unreachable"
        Right r  -> pure r
      exec <- mkSessionExecFor paths secCfg (mkSystemSessionId "s-route-2")
                 stubCloneDeps (mkFakeRemoteRunner (Right "")) Nothing
                 (Just (machine "alpha"))
      let routing = uieMachines (seUIOEnv exec)
      length (rtSelectable routing) `shouldBe` Map.size (regMachines reg)

  it "a session whose machine is local still sees the configured machines" $
    withTwoMachinesLocal $ \paths secCfg -> do
      exec <- mkSessionExecFor paths secCfg (mkSystemSessionId "s-route-3")
                 stubCloneDeps (mkFakeRemoteRunner (Right "")) Nothing
                 (Just (machine "alpha"))
      let routing = uieMachines (seUIOEnv exec)
      rtSession routing `shouldBe` machine "alpha"
      show (rtSelectable routing) `shouldContain` "local"

  it "a session recorded on local runs on local, not on the configured default" $
    withTwoMachinesLocal $ \paths secCfg -> do
      exec <- mkSessionExecFor paths secCfg (mkSystemSessionId "s-route-4")
                 stubCloneDeps (mkFakeRemoteRunner (Right "")) Nothing
                 (Just localMachineName)
      rtSession (uieMachines (seUIOEnv exec)) `shouldBe` localMachineName
      let WorkspaceRoot root = seWorkspaceRoot exec
      root `shouldBe` (spCache paths </> "workdirs" </> "s-route-4")

withTwoMachines :: (SealPaths -> SecurityConfig -> IO ()) -> IO ()
withTwoMachines = withMachinesToml twoMachinesToml
  (defaultSecurityConfig { scUntrustedExec = Just (UntrustedExecFileConfig False False) })

withTwoMachinesLocal :: (SealPaths -> SecurityConfig -> IO ()) -> IO ()
withTwoMachinesLocal = withMachinesToml twoMachinesToml
  (defaultSecurityConfig { scUntrustedExec = Just (UntrustedExecFileConfig True False) })

withMachinesToml :: Text -> SecurityConfig
                 -> (SealPaths -> SecurityConfig -> IO ()) -> IO ()
withMachinesToml toml secCfg body = withSystemTempDirectory "seal-wu5" $ \tmp -> do
  let paths = SealPaths
        { spHome = tmp, spState = tmp </> "state", spConfig = tmp </> "config"
        , spKeys = tmp </> "keys", spCache = tmp </> "cache" }
  createDirectoryIfMissing True (spCache paths)
  createDirectoryIfMissing True (spConfig paths)
  writeFile (machinesFilePath paths) (T.unpack toml)
  body paths secCfg

twoMachinesToml :: Text
twoMachinesToml = T.unlines
  [ "default = \"alpha\""
  , ""
  , "[machines.alpha]"
  , "host = \"alpha.invalid\""
  , "user = \"seal\""
  , "workspace = \"/srv/alpha\""
  , ""
  , "[machines.beta]"
  , "host = \"beta.invalid\""
  , "user = \"seal\""
  , "workspace = \"/srv/beta\""
  ]

machine :: Text -> MachineName
machine t = case mkMachineName t of
  Right n -> n
  Left e  -> error ("fixture: mkMachineName " <> T.unpack t <> ": " <> T.unpack e)
