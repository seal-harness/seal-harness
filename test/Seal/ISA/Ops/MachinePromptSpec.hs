{-# LANGUAGE OverloadedStrings #-}
module Seal.ISA.Ops.MachinePromptSpec (spec) where

import Data.Text (Text)
import Data.Text qualified as T
import Test.Hspec

import Seal.Config.Machines (MachineName, Selectable (..), mkMachineName)
import Seal.ISA.Ops.Machine (buildMachinePrompt)

spec :: Spec
spec = describe "WU-11 buildMachinePrompt" $ do

  it "T-STR-8: renders the frozen layout exactly" $
    buildMachinePrompt threeMachines (Just (machine "linux-builder"))
      `shouldBe` T.unlines
        [ "execution machine [default: linux-builder]:"
        , "  1. local          (this machine)"
        , "  2. linux-builder  (default)"
        , "  3. mac-mini"
        , "> "
        ]

  it "omits the local row entirely when allow_localhost is false" $ do
    let out = buildMachinePrompt noLocal (Just (machine "linux-builder"))
    out `shouldNotSatisfy` T.isInfixOf "local"
    out `shouldSatisfy` T.isInfixOf "1. linux-builder"
    out `shouldSatisfy` T.isInfixOf "2. mac-mini"

  it "renumbers when the local row is absent" $ do
    -- The numbering is positional, so a suppressed row must not leave a gap.
    buildMachinePrompt noLocal (Just (machine "linux-builder"))
      `shouldBe` T.unlines
        [ "execution machine [default: linux-builder]:"
        , "  1. linux-builder  (default)"
        , "  2. mac-mini"
        , "> "
        ]

  it "names the default in the header" $
    buildMachinePrompt threeMachines (Just (machine "mac-mini"))
      `shouldSatisfy` T.isInfixOf "execution machine [default: mac-mini]:"

  it "marks `local` as this machine and never as default" $ do
    let out = buildMachinePrompt threeMachines Nothing
    out `shouldSatisfy` T.isInfixOf "(this machine)"
    out `shouldNotSatisfy` T.isInfixOf "(this machine)  (default)"

  it "renders no annotation column width padding after a bare machine" $ do
    let out = buildMachinePrompt threeMachines (Just (machine "linux-builder"))
        rows = filter (`notElem` ["> ", ">"]) (T.lines out)
    [ r | r <- rows, T.isSuffixOf " " r ] `shouldBe` []

  it "with no default the header says so rather than omitting the bracket" $
    buildMachinePrompt threeMachines Nothing
      `shouldSatisfy` T.isInfixOf "execution machine:"

threeMachines :: [Selectable]
threeMachines =
  [ SelLocal
  , SelMachine (machine "linux-builder")
  , SelMachine (machine "mac-mini") ]

noLocal :: [Selectable]
noLocal =
  [ SelMachine (machine "linux-builder")
  , SelMachine (machine "mac-mini") ]

machine :: Text -> MachineName
machine t = case mkMachineName t of
  Right n -> n
  Left e  -> error ("fixture: " <> T.unpack e)
