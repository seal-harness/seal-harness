{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
-- | Pure helpers shared by the eight machine-selectable untrusted opcodes.
--
-- This module holds /only/ pure code: parsing the optional @machine@ property
-- out of a tool-call input 'Value', rendering a 'MachineError' for the model,
-- and rendering the machine property into a tool schema. Resolution and
-- execution live in 'Seal.ISA.Dispatch'.
--
-- == Why the error rendering is here and not in the dispatcher
--
-- The frozen requirement strings are @\<OP\> failed: \<body\>@, where @\<OP\>@ is
-- the opcode name. A renderer that takes an 'OpName' can produce them; one that
-- does not cannot. Keeping it pure and separate from the dispatch path also
-- makes every frozen string an exact-equality test with no IO in the way.
--
-- == Model-facing vs operator-facing
--
-- Everything this module emits is read by the model. It may therefore name the
-- machine and nothing else about it — no host, user, path, or key. The
-- operator's boot report is a different renderer
-- (@Seal.Session.Machine.renderMachineConfigError@), which may name the
-- configured value because only a human reads it. 'UnusableReason' exists
-- precisely so that split is mechanical rather than two hand-written strings.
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

-- ---------------------------------------------------------------------------
-- Input
-- ---------------------------------------------------------------------------

-- | Read the optional @machine@ property from a tool-call input.
--
-- 'Nothing' means the model did not name one, which resolves to the session's
-- machine. A malformed value (not a string) is also 'Nothing' rather than an
-- error: the call then runs on the session machine, which is the
-- documented default, and the schema already narrows the type.
machineField :: Value -> Maybe Text
machineField v =
  case parseMaybe (withObject "machine" (.:? "machine")) v :: Maybe (Maybe Text) of
    Just (Just t) | not (T.null (T.strip t)) -> Just t
    _                                        -> Nothing

-- ---------------------------------------------------------------------------
-- Schema
-- ---------------------------------------------------------------------------

-- | The JSON-schema fragment for the @machine@ property, given what may be
-- chosen. Rendered as an enum so the model can see the valid names rather than
-- discovering them by failing.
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

-- | Comma-separated machine names, @local@ first (it is the harness machine),
-- for the "Selectable machines:" tail of the unknown-machine error.
renderSelectableNames :: [MachineName] -> Text
renderSelectableNames [] = "none"
renderSelectableNames ns = T.intercalate ", " (map machineNameText ns)

-- ---------------------------------------------------------------------------
-- Errors
-- ---------------------------------------------------------------------------

-- | Why a machine is unusable, in the model's terms. Payload-free: the operator
-- sees the configured value, the model sees only the condition.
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

-- | Render a machine error for the model as @\<OP\> failed: \<body\>@.
--
-- The separator is a single space after the opcode name — @SHELL_EXEC failed:@,
-- not @SHELL_EXEC: failed:@. The repo's own convention inside error bodies is
-- @\<OPNAME\>: \<msg\>@, but the frozen requirement text for these particular
-- messages was written as @\<OP\> failed: \<msg\>@, and a frozen user-facing
-- string is not something a renderer may paraphrase.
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

-- 'renderUnreachableReason' is re-exported by Machine; referenced via the import
-- above so the dependency is visible without widening this module's surface.
renderUnreachable :: UnreachableReason -> Text
renderUnreachable = renderUnreachableReason

-- ---------------------------------------------------------------------------
-- ExecError → MachineError
-- ---------------------------------------------------------------------------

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
  -- Content-free for the model: it may not see ssh's stderr, which can name
  -- paths and users. The operator-facing renderer keeps the detail.
  ExecAuthFailed _               -> MachineUnreachable name UrAuthRejected
  ExecRemoteRequired             -> MachineUnreachable name UrConnectFailed
  ExecNotAllowed                 -> MachineUnreachable name UrConnectFailed
  ExecLocalNotPermittedForUntrusted -> MachineNotPermitted name
  ExecNotImplemented             -> MachineUnreachable name UrBootstrapFailed
  ExecNotImplementedReason _     -> MachineUnreachable name UrBootstrapFailed

-- ---------------------------------------------------------------------------
-- The TUI session-start picker (T-STR-8)
-- ---------------------------------------------------------------------------

-- | Render the session-start machine picker.
--
-- The frozen layout, with the §0.2 amendments applied — no platform labels
-- (@machines.toml@ defines no @os@ field), and the annotation column carries
-- only @(this machine)@ or @(default)@:
--
-- @
--   execution machine [default: linux-builder]:
--     1. local          (this machine)
--     2. linux-builder  (default)
--     3. mac-mini
--   > _
-- @
--
-- __Takes @[Selectable]@, not @[MachineName]@.__ @local@ is not a constructible
-- 'MachineName' ('mkMachineName' refuses the reserved name), so a name list
-- could not express it; and the @local@ row must be SUPPRESSED entirely when
-- @allow_localhost = false@, which is a property of the selectable set. The same
-- type is what @GET \/api\/machines@ returns, so the TUI and the web picker
-- cannot disagree about whether @local@ is offered.
--
-- Numbering is positional over the rows actually rendered, so suppressing
-- @local@ renumbers rather than leaving a gap.
--
-- The annotation column is padded to a fixed width so the parentheses align; an
-- UNANNOTATED row carries no trailing whitespace at all — invisible padding
-- would make exact-output assertions and terminal wrapping disagree.
buildMachinePrompt :: [Selectable] -> Maybe MachineName -> Text
buildMachinePrompt selectable mDefault = T.unlines (header : rows <> ["> "])
  where
    header = case mDefault of
      Just d  -> "execution machine [default: " <> machineNameText d <> "]:"
      Nothing -> "execution machine:"

    rows =
      [ "  " <> T.pack (show i) <> ". "
          <> case annotation sel of
               ""    -> name   -- no trailing padding on an unannotated row
               ann   -> pad name <> ann
      | (i, sel) <- zip [(1 :: Int) ..] selectable
      , let name = selectableNameText sel
      ]

    -- Pad the name so the annotation starts at a fixed column. Widest name in
    -- the set plus two spaces, so no annotation ever touches a name.
    widest = maximum (0 : map (T.length . selectableNameText) selectable)
    pad name = name <> T.replicate (widest - T.length name + 2) " "

    annotation sel = case sel of
      SelLocal              -> "(this machine)"
      SelMachine nm
        | Just nm == mDefault -> "(default)"
        | otherwise           -> ""
