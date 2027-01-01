{-# LANGUAGE OverloadedStrings #-}
module Seal.Command.Machine
  ( renderMachineList
  ) where

import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Config.Machines (MachineRegistry (..), machineNameText)
import Seal.Session.Machine (renderMachineConfigError)

renderMachineList :: MachineRegistry -> IO Text
renderMachineList reg = pure $ T.intercalate "\n" (concat
  [ [ "selectable: " <> T.intercalate ", " (map machineNameText selectableNames) ]
      | not (null selectableNames) ]
  ++ [ "default: " <> machineNameText d | Just d <- [regDefault reg] ]
  ++ [ unusableSection | not (Map.null (regRejected reg)) ]
  )
  where
    selectableNames = Map.keys (regMachines reg)

    unusableSection =
      "unusable:\n" <> T.intercalate "\n"
        [ "  " <> T.strip (renderMachineConfigError name reason)
        | (name, reason) <- Map.toList (regRejected reg) ]
