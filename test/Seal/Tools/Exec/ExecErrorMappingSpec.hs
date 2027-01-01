{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Tools.Exec.ExecErrorMappingSpec (spec) where

import Data.Text (Text)
import Data.Text qualified as T
import Test.Hspec

import Seal.Config.Machines (MachineName, mkMachineName)
import Seal.Core.Types (OpName (..))
import Seal.ISA.Ops.Machine (execErrorToMachineError, renderMachineError)
import Seal.Tools.Exec.Machine (MachineError (..), UnreachableReason (..))
import Seal.Tools.Exec.Types (ExecError (..))

spec :: Spec
spec = describe "WU-15 execErrorToMachineError" $ do

  describe "the security-critical mapping" $ do
    it "ExecHostKeyMismatch becomes MachineHostKeyChanged, never adoption" $
      execErrorToMachineError alpha ExecHostKeyMismatch
        `shouldBe` MachineHostKeyChanged alpha

    it "ExecHostKeyUnknown becomes a typed unreachable reason" $
      execErrorToMachineError alpha ExecHostKeyUnknown
        `shouldBe` MachineUnreachable alpha UrHostKeyUnknown

    it "ExecRemoteUnreachable becomes UrConnectFailed" $
      execErrorToMachineError alpha ExecRemoteUnreachable
        `shouldBe` MachineUnreachable alpha UrConnectFailed

  describe "an ExecNotImplementedReason arm exists" $ do
    it "maps to a typed reason, NOT a MachineError carrying the text" $ do
      let merr = execErrorToMachineError alpha (ExecNotImplementedReason "why")
      merr `shouldSatisfy` isTyped

  describe "NO mapping leaks a host, user, path or key" $ do
    it "every ExecError renders without coordinates" $ do
      let reasons =
            [ ExecNotAllowed, ExecLocalNotPermittedForUntrusted, ExecRemoteRequired
            , ExecRemoteUnreachable, ExecHostKeyMismatch, ExecHostKeyUnknown
            , ExecNotImplemented
            , ExecNotImplementedReason "/srv/seal/workspace/x"
            , ExecNotImplementedReason "user@builder.example.com"
            ]
      mapM_ noCoordinates
        [ renderMachineError (OpName "SHELL_EXEC")
            (execErrorToMachineError alpha e)
        | e <- reasons ]

isTyped :: MachineError -> Bool
isTyped = \case
  MachineUnknown _ _                  -> True
  MachineUnusable _ _                 -> True
  MachineGone _                       -> True
  MachineNotPermitted _               -> True
  MachineDefaultUnset                 -> True
  NoMachineSelected                   -> True
  MachineUnreachable _ _              -> True
  MachineHostKeyChanged _             -> True
  MachineHostKeyNotTrusted _          -> True

noCoordinates :: Text -> Expectation
noCoordinates rendered = do
  rendered `shouldNotSatisfy` T.isInfixOf "builder.example.com"
  rendered `shouldNotSatisfy` T.isInfixOf "/srv/"
  rendered `shouldNotSatisfy` T.isInfixOf "user@"
  rendered `shouldNotSatisfy` T.isInfixOf "known_hosts"

alpha :: MachineName
alpha = case mkMachineName "alpha" of
  Right n -> n
  Left e  -> error ("fixture: " <> T.unpack e)
