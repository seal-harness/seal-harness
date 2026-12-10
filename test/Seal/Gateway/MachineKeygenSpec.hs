{-# LANGUAGE OverloadedStrings #-}
-- | The machine keygen plan is structurally unable to mint ed25519: the
-- algorithm lives only in 'machineKeygenPlan', and the deploy argv must stay
-- byte-identical. These are pure assertions; the behavioural "the artefact is
-- ecdsa-sha2-nistp384" test lives in 'Seal.Gateway.ApiSpec' (it needs a vault
-- and ssh-keygen).
module Seal.Gateway.MachineKeygenSpec (spec) where

import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Test.Hspec

import Seal.Gateway.API
  ( KeygenPlan (..), deployKeygenPlan, keygenArgv, machineKeygenPlan )

spec :: Spec
spec = describe "machine keygen plan" $ do
  it "builds the deploy argv byte-identically to today" $
    keygenArgv deployKeygenPlan "/home/u/.seal/keys/deploy/42" "PASS" "42"
      `shouldBe`
        [ "-t", "ed25519"
        , "-f", "/home/u/.seal/keys/deploy/42"
        , "-N", "PASS"
        , "-C", "seal-deploy-key-42"
        ]

  it "builds the machine argv with -t ecdsa -b 384" $
    keygenArgv machineKeygenPlan "/k" "PASS" "web"
      `shouldBe`
        [ "-t", "ecdsa", "-b", "384"
        , "-f", "/k"
        , "-N", "PASS"
        , "-C", "seal-machine-key-web"
        ]

  it "never names ed25519 for a machine, and pins nistp384" $ do
    kpAlgArgs machineKeygenPlan `shouldSatisfy` elem "ecdsa"
    kpAlgArgs machineKeygenPlan `shouldSatisfy` elem "384"
    kpAlgArgs machineKeygenPlan `shouldNotSatisfy` elem "ed25519"

  it "keeps the deploy algorithm on ed25519" $
    kpAlgArgs deployKeygenPlan `shouldBe` ["-t", "ed25519"]

  it "uses the documented comment prefixes" $ do
    kpCommentPrefix machineKeygenPlan `shouldBe` "seal-machine-key-"
    kpCommentPrefix deployKeygenPlan `shouldBe` "seal-deploy-key-"

  it "defines generateMachineKey from the machine plan and uses it for a machine" $ do
    src <- TIO.readFile "src/Seal/Gateway/API.hs"
    src `shouldSatisfy` T.isInfixOf
      "generateMachineKey = generateKeypairWith machineKeygenPlan"
    src `shouldSatisfy` T.isInfixOf
      "generateMachineKey vh (machinePassphraseVaultKey name)"

  it "never calls generateDeployKey from the machine generate branch" $ do
    src <- TIO.readFile "src/Seal/Gateway/API.hs"
    let offenders =
          filter (\l -> "generateDeployKey" `T.isInfixOf` l
                         && "machinePassphraseVaultKey" `T.isInfixOf` l)
                 (T.lines src)
    offenders `shouldBe` []
