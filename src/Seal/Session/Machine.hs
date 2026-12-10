{-# LANGUAGE OverloadedStrings #-}
-- | The session-machine resolver and the operator-facing config-error renderer
-- (design §5.1, §5.5 row 4).
--
-- Two pure responsibilities, plus 'defaultMachineNow', which reads the
-- configuration to name the machine a new session starts on:
--
-- * 'machineForSession' turns "what the session recorded, if anything" plus the
--   resolved 'MachineRegistry' into the machine the session runs on, or the
--   typed reason it cannot.
-- * 'renderMachineConfigError' renders a 'RejectReason' for a /human/ — the
--   operator reading a boot report or @/machine list@, never the model.
--
-- The model-facing renderer is 'Seal.ISA.Ops.Machine.renderMachineError', which
-- takes a 'MachineError' and may name only the machine. The split is why
-- 'RejectReason' and 'UnusableReason' are two types: this renderer may print the
-- host the operator wrote, and the other one structurally cannot.
--
-- __This module is the reason @Config@ does not own it.__ It needs
-- 'SessionMeta', which is a leaf; putting it in 'Seal.Config.Machines' would make
-- config depend on session state.
module Seal.Session.Machine
  ( machineForSession
  , defaultMachineNow
  , renderMachineConfigError
  ) where

import Data.Map.Strict qualified as Map
import Data.Text (Text)

import Seal.Config.Machines
  ( MachineName, MachineRegistry (..), MachineTarget, MissingField (..)
  , RejectReason (..), machineNameText, resolveRegistryForSecurity )
import Seal.Config.Paths (SealPaths, securityFilePath)
import Seal.Config.Security (loadSecurityConfig)
import Seal.Session.Meta (SessionMeta, smMachine)
import Seal.Tools.Exec.Machine
  ( MachineError (..), UnusableReason (..), resolveRegistryTarget )

-- | Which machine does this session run on?
--
-- The ordered table from design §5.1. The order is the whole content of the
-- function: each case is a different user-facing reason, and collapsing any two
-- of them produces either an unreachable constructor or the wrong message.
--
-- @
--   1  Just n, n in regMachines      -> that target
--   2  Just n, n in regRejected      -> MachineUnusable n reason
--   3  Just "local", flag false      -> MachineNotPermitted "local"
--   4  Just n, otherwise             -> MachineGone n
--   5a Nothing, regDefault = Just d  -> d
--   5b Nothing, no default, flag off, regMachines empty
--                                    -> NoMachineSelected
--   5c Nothing, no default, else     -> MachineDefaultUnset
-- @
--
-- Cases 2 and 3 are why this is not just 'resolveRegistryTarget': a /named/
-- machine can be present-but-unusable, or known-but-forbidden, and the operator
-- needs to be told which. Case 5b is why 'NoMachineSelected' is not redundant
-- with 'MachineDefaultUnset' — it is the only state that produces the
-- requirements' @allow_localhost is false and no execution machine is
-- configured@ text.
--
-- __When the failure surfaces:__ at the start of every turn and every dispatch,
-- so a session whose machine is gone still resumes and reads, and the error
-- appears at its first untrusted call. Stated because the requirements do not
-- pin the timing.
-- | The machine a session started now would run on: the configured default,
-- else @local@ when it is allowed. A new session records it, so it keeps
-- running there when the default changes later. 'Nothing' when there is no
-- such machine, or the configuration can't be read; the session then
-- resolves at call time.
defaultMachineNow :: SealPaths -> IO (Maybe MachineName)
defaultMachineNow paths = do
  eSec <- loadSecurityConfig (securityFilePath paths)
  case eSec of
    Left _ -> pure Nothing
    Right sec -> do
      eReg <- resolveRegistryForSecurity paths sec
      pure $ case eReg of
        Right reg | Right (name, _) <- resolveRegistryTarget reg Nothing -> Just name
        _ -> Nothing

machineForSession
  :: MachineRegistry
  -> SessionMeta
  -> Either MachineError (MachineName, MachineTarget)
machineForSession reg meta = case smMachine meta of
  Just name
    | Map.member name (regMachines reg) -> resolveRegistryTarget reg (Just name)
    | Map.member name (regRejected reg) ->
        Left (MachineUnusable name (unusableReasonOf name))
    -- A named `local` under allow_localhost = false. `local` is not in
    -- regRejected (it is never a file entry), so this must be its own case.
    | machineNameText name == "local" -> Left (MachineNotPermitted name)
    | otherwise -> Left (MachineGone name)
  Nothing -> case regDefault reg of
    Just d  -> resolveRegistryTarget reg (Just d)
    Nothing
      | Map.null (regMachines reg) -> Left NoMachineSelected
      | otherwise                  -> Left MachineDefaultUnset
  where
    -- The registry stores the /config-side/ reason, which may carry the
    -- operator's text; the model-facing projection is 'MachineError''s job, so
    -- the conversion happens in 'Seal.Tools.Exec.Machine'. Here we only need to
    -- know that the machine is rejected, and hand the reason along.
    unusableReasonOf name =
      maybe UrrInvalidName rejectToUnusable (Map.lookup name (regRejected reg))
    rejectToUnusable = \case
      RrMissingField MissingHost      -> UrrMissingHost
      RrMissingField MissingUser      -> UrrMissingUser
      RrMissingField MissingWorkspace -> UrrMissingWorkspace
      RrLoopbackHost _                -> UrrLoopbackHost
      RrInvalidHost _                 -> UrrInvalidHost
      RrInvalidWorkspace _            -> UrrInvalidWorkspace
      RrInvalidPort                   -> UrrInvalidPort
      RrReservedName                  -> UrrReservedName
      RrInvalidName _                 -> UrrInvalidName
      -- The four key rejections collapse to one model-facing reason. The model
      -- must not learn a filesystem path from an error message, and it has no
      -- action available for "not a key" versus "unreadable" — both are the
      -- operator's to fix, so the operator-facing renderer keeps that detail.
      RrKeyUnusable _ _               -> UrrInvalidKey
      RrKeyMissing _                  -> UrrInvalidKey
      RrKeyNotAFile _                 -> UrrInvalidKey
      RrKeyNotAKey _                  -> UrrInvalidKey
      RrKeyUnreadable _               -> UrrInvalidKey
      RrUnknownAuth _                 -> UrrUnknownAuth

-- | Render a rejection for a human, with the @machines.toml:@ prefix.
--
-- Unlike the model-facing renderer this one /does/ name the configured value —
-- that is the point of a boot report. @RrLoopbackHost@ carries the host exactly
-- as written, so an operator who typed @127.0.0.1@ is told about @127.0.0.1@,
-- not about a hardcoded @localhost@.
renderMachineConfigError :: MachineName -> RejectReason -> Text
renderMachineConfigError name reason =
  "machines.toml: machine \"" <> machineNameText name <> "\" is unusable: "
    <> body reason
  where
    body = \case
      RrMissingField MissingHost      -> "host is not configured."
      RrMissingField MissingUser      -> "user is not configured."
      RrMissingField MissingWorkspace -> "workspace not configured."
      RrLoopbackHost host ->
        "host \"" <> host <> "\" is this machine. A remote execution machine "
          <> "must be a separate machine."
      RrInvalidHost why      -> "host is not usable: " <> why
      RrInvalidWorkspace why -> "workspace is not usable: " <> why
      RrInvalidPort ->
        "port must be between 1 and 65535."
      RrReservedName ->
        "\"local\" is reserved for the harness machine; it is implicit and "
          <> "cannot be declared."
      RrInvalidName why -> "the name is not usable: " <> why
      -- Operator-facing: name the field and, where it helps, the path. This is
      -- the whole reason 'RejectReason' is typed rather than 'Text' — the model
      -- sees 'UrrInvalidKey' ("its SSH key is not usable"), the operator sees
      -- which key and why.
      RrKeyUnusable field why -> "\"" <> field <> "\" is not usable: " <> why
      RrKeyMissing path       -> "key \"" <> path <> "\" does not exist."
      RrKeyNotAFile path      -> "key \"" <> path <> "\" is not a file."
      RrKeyNotAKey path       -> "key \"" <> path <> "\" is not an SSH private key."
      RrKeyUnreadable path    -> "key \"" <> path <> "\" could not be read."
      RrUnknownAuth value ->
        "auth \"" <> value <> "\" is not recognized. Use \"key\" or \"password\"."
