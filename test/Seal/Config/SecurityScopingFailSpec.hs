{-# LANGUAGE OverloadedStrings #-}
module Seal.Config.SecurityScopingFailSpec (spec) where

import Test.Hspec

import Seal.TestHelpers.CompileFail

spec :: Spec
spec = describe "Security scoping (design §9.1 compile-fail fixture)" $ do

  it "a RuntimeConfig handler that tries to reference scUntrustedExec fails to compile" $ do
    let src = unlines
          [ "{-# LANGUAGE OverloadedStrings #-}"
          , "module Probe where"
          , "import Seal.Config.File (RuntimeConfig (..))"
          , "import Seal.Config.Security (SecurityConfig (..))"
          , "-- A future CONFIG_UPDATE opcode would have this signature."
          , "handler :: RuntimeConfig -> RuntimeConfig"
          , "handler cfg = cfg { scUntrustedExec = Nothing }"
          ]
    assertCompileFail "config_update_cannot_touch_security" "Not in scope" src

  it "an updateRuntimeConfig lambda that tries to set a SecurityConfig field fails to compile" $ do
    let src = unlines
          [ "{-# LANGUAGE OverloadedStrings #-}"
          , "module Probe where"
          , "import Seal.Config.File (RuntimeConfig (..), updateRuntimeConfig)"
          , "import Seal.Config.Security (SecurityConfig (..))"
          , "-- The HTTP Gateway calls updateRuntimeConfig; this simulates"
          , "-- a handler that tries to flip untrusted_execution."
          , "gatewayBad :: FilePath -> IO (Either String ())"
          , "gatewayBad path = do"
          , "  let f cfg = cfg { scUntrustedExec = Nothing }"
          , "  r <- updateRuntimeConfig path f"
          , "  pure (case r of Left e -> Left (\"err: \" ++ T.unpack e); Right () -> Right ())"
          ]
    assertCompileFail "gateway_cannot_touch_security" "Not in scope" src

  it "a RuntimeConfig handler that tries to set the gateway table fails to compile" $ do
    let src = unlines
          [ "{-# LANGUAGE OverloadedStrings #-}"
          , "module Probe where"
          , "import Seal.Config.File (RuntimeConfig (..))"
          , "-- The [gateway] table moved to SecurityConfig: the bind address, the"
          , "-- Origin allowlist and the TLS paths are not expressible through the"
          , "-- mutable config, so a CONFIG_UPDATE handler cannot move the listener."
          , "handler :: RuntimeConfig -> RuntimeConfig"
          , "handler cfg = cfg { rcGateway = Nothing }"
          ]
    assertCompileFail "config_update_cannot_touch_gateway" "Not in scope" src
