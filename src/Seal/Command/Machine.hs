{-# LANGUAGE OverloadedStrings #-}
-- | Operator-facing rendering for the execution-machine registry (WU-14).
--
-- __Operator-facing, never model-facing.__ Everything here is read by the human
-- reading @\/machine list@ output, so it may name the machine and, for an
-- unusable one, the condition an operator has to fix in @~\/.seal\/machines.toml@.
-- The model-facing renderer ('Seal.ISA.Ops.Machine.renderMachineError') is a
-- different function with a different type, and structurally cannot print a
-- host. Keeping the two apart is the reason 'RejectReason' and
-- 'UnusableReason' are separate types rather than one with two renderings.
--
-- The rendering deliberately REUSES
-- 'Seal.Session.Machine.renderMachineConfigError' rather than formatting the
-- reasons itself. A second renderer would drift from the boot report, and the
-- operator would see two different explanations of one broken machine.
module Seal.Command.Machine
  ( renderMachineList
  ) where

import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Config.Machines (MachineRegistry (..), machineNameText)
import Seal.Session.Machine (renderMachineConfigError)

-- | Render the registry for a human.
--
-- Three sections, each omitted when empty — an operator reading a clean install
-- should see one line, not three headers and nothing under them:
--
-- @
--   selectable: alpha, local
--   default: alpha
--   unusable: beta (machines.toml: machine "beta" is unusable: workspace not
--             configured.)
-- @
--
-- Coordinates are NOT rendered. 'MachineTarget' carries the host, user and
-- workspace; printing them would put the operator's SSH details in terminal
-- scrollback and in any transcript the channel records, for no diagnostic
-- value — the name is what a command takes back.
renderMachineList :: MachineRegistry -> IO Text
renderMachineList reg = pure $ T.intercalate "\n" (concat
  [ [ "selectable: " <> T.intercalate ", " (map machineNameText selectableNames) ]
      | not (null selectableNames) ]
  ++ [ "default: " <> machineNameText d | Just d <- [regDefault reg] ]
  ++ [ unusableSection | not (Map.null (regRejected reg)) ]
  )
  where
    -- Selectable = what resolution accepted, in name order. Sorted because
    -- Map.keys is already ordered and an operator scanning for a name should
    -- not have to read the whole list to find it.
    selectableNames = Map.keys (regMachines reg)

    unusableSection =
      "unusable:\n" <> T.intercalate "\n"
        [ "  " <> T.strip (renderMachineConfigError name reason)
        | (name, reason) <- Map.toList (regRejected reg) ]
