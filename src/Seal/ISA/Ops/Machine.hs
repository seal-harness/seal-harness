{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.ISA.Ops.Machine
  ( machineField
  , renderMachineError
  , renderUnusableReason
  , renderSelectableNames
  , machinePropertySchema
  , execErrorToMachineError
  , buildMachinePrompt
  ) where

import Data.Aeson
  ( Value (..), object, withObject, (.:?), (.=) )
import Data.Aeson.Types (parseMaybe)
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Config.Machines (MachineName, Selectable (..), machineNameText)
import Seal.Core.Types (OpName (..))
import Seal.Tools.Exec.Machine
  ( MachineError (..), UnusableReason (..)
  , UnreachableReason (..), renderUnreachableReason )
import Seal.Tools.Exec.Types (ExecError (..))

machineField :: Value -> Maybe Text
machineField v =
  case parseMaybe (withObject "machine" (.:? "machine")) v :: Maybe (Maybe Text) of
    Just (Just t) | not (T.null (T.strip t)) -> Just t
    _                                        -> Nothing

machinePropertySchema :: [Selectable] -> Value
machinePropertySchema selectable =
  let desc = "Execution machine to run this call on. Omit to use the session's \
             \machine. Each machine has its own filesystem, so a path written \
             \on one machine is not present on another."
  in object
       [ "type" .= ("string" :: Text)
       , "enum" .= map selectableNameText selectable
       , "description" .= (desc :: Text)
       ]

selectableNameText :: Selectable -> Text
selectableNameText SelLocal         = "local"
selectableNameText (SelMachine nm)  = machineNameText nm

renderSelectableNames :: [MachineName] -> Text
renderSelectableNames [] = "none"
renderSelectableNames ns = T.intercalate ", " (map machineNameText ns)

renderUnusableReason :: UnusableReason -> Text
renderUnusableReason = \case
  UrrMissingHost      -> "host not configured"
  UrrMissingUser      -> "user not configured"
  UrrMissingWorkspace -> "workspace not configured"
  UrrLoopbackHost     -> "its host is this machine"
  UrrInvalidHost      -> "invalid host"
  UrrInvalidWorkspace -> "invalid workspace"
  UrrInvalidPort      -> "invalid port"
  UrrReservedName     -> "reserved name"
  UrrInvalidName      -> "invalid name"
  UrrInvalidKey       -> "its SSH key is not usable"
  UrrUnknownAuth      -> "its authentication method is not recognized"

renderMachineError :: OpName -> MachineError -> Text
renderMachineError (OpName op) err = op <> " failed: " <> machineErrorBody err

machineErrorBody :: MachineError -> Text
machineErrorBody = \case
  MachineUnknown requested choices ->
    "unknown execution machine \"" <> requested <> "\". Selectable machines: "
      <> renderSelectableNames choices <> "."
  MachineUnusable nm reason ->
    "execution machine \"" <> machineNameText nm <> "\" is unusable: "
      <> renderUnusableReason reason
      <> ". Fix it in ~/.seal/machines.toml."
  MachineGone nm ->
    "this session runs on execution machine \"" <> machineNameText nm
      <> "\", which is no longer configured. Resuming it on another machine "
      <> "would run its work somewhere it never ran. Add \""
      <> machineNameText nm
      <> "\" back to ~/.seal/machines.toml, or start a new session."
  MachineNotPermitted nm ->
    "execution machine \"" <> machineNameText nm <> "\" is not permitted: "
      <> "allow_localhost is false. Set allow_localhost = true in "
      <> "~/.seal/security.toml to permit local execution."
  MachineDefaultUnset ->
    "no execution machine is configured and no default is set. Add one under "
      <> "[machines.<name>] in ~/.seal/machines.toml, or start a session with "
      <> "/new -x <machine>."
  NoMachineSelected ->
    "allow_localhost is false and no execution machine is configured. Add one "
      <> "under [machines.<name>] in ~/.seal/machines.toml."
  MachineUnreachable nm reason ->
    "execution machine \"" <> machineNameText nm <> "\" is not reachable: "
      <> renderUnreachable reason <> "."
  MachineHostKeyChanged nm ->
    "host key for \"" <> machineNameText nm <> "\" does not match the key "
      <> "recorded previously. This can mean the machine was rebuilt, or that "
      <> "something is intercepting the connection. Seal will not connect."
  MachineHostKeyNotTrusted nm ->
    "the host key for execution machine \"" <> machineNameText nm <> "\" was "
      <> "not trusted. The machine is unusable until its key is confirmed."

renderUnreachable :: UnreachableReason -> Text
renderUnreachable = renderUnreachableReason

-- | Project an 'ExecError' onto the model-facing 'MachineError'.
--
-- __Why a projection and not a reworded string.__ On the remote arm a failed
-- workdir bootstrap fail-closed with a string that rendered the machine's HOST
-- and the local known-hosts PATH, and that string reaches the model as the tool
-- error. The requirements say the model may never see a host, address, key or
-- path. Rewording would fix today's leak and leave the next one possible;
-- 'MachineError' structurally cannot carry a coordinate, so the type is the
-- guarantee.
--
-- The 'ExecNotImplementedReason' arm matters most: it carries free 'Text' that
-- callers populate with a path (the @Workdir.hs@ fail-closed reasons). It maps
-- to a NULLARY reason, so the text is dropped rather than forwarded —
-- deliberately lossy: the detail belongs in the harness log, not the transcript.
--
-- @ExecHostKeyMismatch@ maps to 'MachineHostKeyChanged', whose rendered text
-- states that adoption is never offered. It must not be conflated with
-- @ExecHostKeyUnknown@, which is the TOFU candidate.
execErrorToMachineError :: MachineName -> ExecError -> MachineError
execErrorToMachineError name = \case
  ExecHostKeyMismatch            -> MachineHostKeyChanged name
  ExecHostKeyUnknown             -> MachineUnreachable name UrHostKeyUnknown
  ExecRemoteUnreachable          -> MachineUnreachable name UrConnectFailed
  ExecAuthFailed _               -> MachineUnreachable name UrAuthRejected
  ExecRemoteRequired             -> MachineUnreachable name UrConnectFailed
  ExecNotAllowed                 -> MachineUnreachable name UrConnectFailed
  ExecLocalNotPermittedForUntrusted -> MachineNotPermitted name
  ExecNotImplemented             -> MachineUnreachable name UrBootstrapFailed
  ExecNotImplementedReason _     -> MachineUnreachable name UrBootstrapFailed

buildMachinePrompt :: [Selectable] -> Maybe MachineName -> Text
buildMachinePrompt selectable mDefault = T.unlines (header : rows <> ["> "])
  where
    header = case mDefault of
      Just d  -> "execution machine [default: " <> machineNameText d <> "]:"
      Nothing -> "execution machine:"

    rows =
      [ "  " <> T.pack (show i) <> ". "
          <> case annotation sel of
               ""    -> name
               ann   -> pad name <> ann
      | (i, sel) <- zip [(1 :: Int) ..] selectable
      , let name = selectableNameText sel
      ]

    widest = maximum (0 : map (T.length . selectableNameText) selectable)
    pad name = name <> T.replicate (widest - T.length name + 2) " "

    annotation sel = case sel of
      SelLocal              -> "(this machine)"
      SelMachine nm
        | Just nm == mDefault -> "(default)"
        | otherwise           -> ""
