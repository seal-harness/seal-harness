{-# LANGUAGE OverloadedStrings #-}
module Seal.Tools.Exec.CapabilityScopingFailSpec (spec) where

import Test.Hspec
import Test.QuickCheck ()

import Seal.TestHelpers.CompileFail

spec :: Spec
spec = describe "Capability scoping (spec §8 compile-fail fixture)" $ do

  it "a Trusted opcode whose toRun tries to use an ExecBackend fails to compile" $ do
    let src = unlines
          [ "{-# LANGUAGE OverloadedStrings #-}"
          , "module Probe where"
          , "import Seal.ISA.Opcode"
          , "import Seal.Tools.Exec.Types (ExecBackend)"
          , "import Data.Aeson (Value (..))"
          , "bad :: Opcode"
          , "bad = TrustedOpcode"
          , "  { toName = \"X\""
          , "  , toTrust = Trusted"
          , "  , toDesc = \"\""
          , "  , toInSchema = Null"
          , "  , toOutSchema = Null"
          , "  , toAuthorize = const (Right ())"
          , "  , toRun = \\backend v -> case backend of"
          , "      _ -> error \"this opcode tries to use an ExecBackend\""
          , "  }"
          ]
    assertCompileFail "trusted_shells_out" "Couldn't match" src