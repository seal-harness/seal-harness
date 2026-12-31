{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
-- | The @machines.toml@ execution-machine registry: the named machines
-- untrusted opcodes may run on, plus the pure resolution from the file's
-- (mostly-optional) shape to a validated 'MachineRegistry'.
--
-- __Boot-only and agent-immutable.__ The file is a sibling of @security.toml@
-- under @~\/.seal/@, created @0600@, and no opcode may read or write it. This
-- module is therefore imported by boot, migration and the human-driven
-- @seal machine@ command — never by @Seal.ISA.Ops.*@. The
-- @CapabilityScopingWorkdirFsFailSpec@ guard asserts that mechanically.
--
-- == Why resolution is pure
--
-- 'resolveMachines' takes @allow_localhost@, the 'SealPaths' and the decoded
-- 'MachinesConfig' as arguments and performs no IO. That keeps two config files
-- ('security.toml' for the flag, 'machines.toml' for the machines) independently
-- testable, and makes every refusal directly assertable without a boot.
--
-- == "Configured but unusable"
--
-- A machine may be present in the file and still not selectable (a missing
-- field, a loopback host, a reserved name). Those land in 'regRejected' with a
-- typed reason rather than being dropped silently, because the operator must be
-- able to see why — and because the model-facing and operator-facing renderings
-- of that reason differ (model sees the field name only, operator sees the
-- value; see @Seal.ISA.Ops.Machine.renderMachineError@).
module Seal.Config.Machines
  ( MachineName
  , mkMachineName
  , machineNameText
  , MachinesConfig (..)
  , MachineFileConfig (..)
  , defaultMachinesConfig
  , MachinesConfigError (..)
  , decodeMachinesConfig
  , loadMachinesConfig
  , saveMachinesConfig
  , resolveMachinesForBoot
  , resolveRegistryForSecurity
  , machinesConfigCodec
  , Selectable (..)
  , MachineTarget (..)
  , MissingField (..)
  , RejectReason (..)
  , MachineRegistry (..)
  , resolveMachines
  , reachedMachines
  , isLoopbackHost
  , localMachineName
  , normalizeKeyPath
  , generatedKeyPath
  , machinePassphraseVaultKey
  , machinePasswordVaultKey
  , secretVaultKey
  , pendingMachineKeyDir
  , pendingMachineKeyPath
  , pendingPassphraseVaultKey
  , pendingOldPassVaultKey
  , isValidPendingToken
  , isBlankKey
  ) where

import Control.Exception (IOException, try)
import Data.Char (isAscii, isAlphaNum, isControl, isDigit, isSpace)
import Data.HashMap.Strict qualified as HashMap
import Toml.Type.Key (pattern (:||))
import Data.Maybe (fromMaybe, isJust)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Validation (Validation (..))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import System.Directory (doesFileExist)
import System.FilePath ((</>), isAbsolute)
import Toml (TomlCodec, (.=))
import Toml qualified

import Seal.Config.Paths (SealPaths, execKnownHostsPath, machineKeysDir, machinesFilePath)
import Seal.Config.Security
  ( SecurityConfig, allowLocalhostFromSecurity, writeSecretFile )
import Seal.Tools.Exec.Types
  ( SshConfig (..), MachineKey (..), mkSshHost, mkSshUser, mkRemotePath )

-- ---------------------------------------------------------------------------
-- MachineName
-- ---------------------------------------------------------------------------

-- | A validated execution-machine name. Smart-constructed: the constructor is
-- not exported, so a name from the model or from the TOML file can only become
-- a 'MachineName' by passing 'mkMachineName'.
--
-- The charset is deliberately conservative — ASCII alphanumerics plus @-@, @_@
-- and @.@ — because a name is simultaneously a TOML key, a @\/new -x@ value, a
-- JSON-schema enum member, transcript metadata and a field in @session.json@.
-- ASCII-only also removes any NFC-normalisation mismatch between the file and a
-- model-supplied string.
newtype MachineName = MachineName Text
  deriving stock (Eq, Ord, Show)

-- | The reserved name for the harness machine itself. Never constructible via
-- 'mkMachineName' — the implicit local machine is injected by resolution
-- ('resolveMachines'), so no file can shadow it.
localMachineName :: MachineName
localMachineName = MachineName "local"

machineNameText :: MachineName -> Text
machineNameText (MachineName t) = t

-- | Maximum name length. Long enough for any real host-derived label, short
-- enough that a name is unambiguous in a schema enum.
maxMachineNameLength :: Int
maxMachineNameLength = 64

mkMachineName :: Text -> Either Text MachineName
mkMachineName t
  | T.null t =
      Left "machine name is empty"
  | T.length t > maxMachineNameLength =
      Left ("machine name is longer than " <> T.pack (show maxMachineNameLength) <> " characters")
  | t == "local" =
      Left "machine name \"local\" is reserved for the harness machine"
  | t == "." || t == ".." =
      Left "machine name must not be \".\" or \"..\""
  | T.head t == '-' =
      Left "machine name must not start with '-'"
  | T.head t == '.' =
      Left "machine name must not start with '.'"
  | T.any isBad t =
      Left "machine name has invalid characters"
  | otherwise =
      Right (MachineName t)
  where
    -- Reject anything outside [A-Za-z0-9._-]. isControl covers \t,\n; the
    -- isAscii/isAlphaNum test plus the explicit punctuation set rejects spaces,
    -- slashes and non-ASCII.
    isBad c = isControl c || not (isAscii c) || not (ok c)
    ok c = isAlphaNum c || c == '-' || c == '_' || c == '.'

-- ---------------------------------------------------------------------------
-- The file's shape
-- ---------------------------------------------------------------------------

-- | The whole @machines.toml@ document. Both fields are optional, so an absent
-- or empty file decodes to an empty registry rather than an error.
data MachinesConfig = MachinesConfig
  { mcDefault  :: !(Maybe Text)
    -- ^ Name of the machine used when the operator does not choose one.
    -- Deliberately 'Text', not 'MachineName': validation happens during
    -- resolution so a bad default is a reported warning rather than a decode
    -- failure that would make the whole file unusable.
  , mcMachines :: !(Map Text MachineFileConfig)
    -- ^ Keyed by raw text for the same reason — 'mkMachineName' runs in
    -- resolution, so one bad key does not discard the other machines.
  } deriving stock (Eq, Show)

defaultMachinesConfig :: MachinesConfig
defaultMachinesConfig = MachinesConfig Nothing Map.empty

-- | One @[machines.\<name\>]@ table. Every field is optional at the TOML layer;
-- resolution reports which required ones are missing. Fields stay lazy 'Maybe's
-- to match the sibling codec records in this tree (e.g. the pre-split
-- @[untrusted_execution.remote]@ table).
data MachineFileConfig = MachineFileConfig
  { mfcHost      :: Maybe Text
  , mfcUser      :: Maybe Text
  , mfcPort      :: Maybe Int
  , mfcIdentity  :: Maybe FilePath
    -- ^ Deprecated. Kept with today's semantics: when only this is set, ssh is
    -- given no @-i@ and keeps its defaults. Resolution warns once at boot.
  , mfcKey       :: Maybe FilePath
    -- ^ @Just ""@ means "generate"; @Just "/path"@ means "use this, or generate
    -- if it is absent"; 'Nothing' means "no key configured".
  , mfcAuth      :: Maybe Text
    -- ^ Additive method selector. Absent or @"key"@ keeps the historical
    -- key-based meaning; @"password"@ resolves to 'MkPassword'. Any other value
    -- is rejected by resolution rather than silently downgraded.
  , mfcOs        :: Maybe Text
    -- ^ The operating system, as discovered by Test connection. Never asked of
    -- the operator and never hand-written: it is a recorded observation, so a
    -- stale value means a machine was reinstalled, not that someone typed it
    -- wrong. Advisory only — nothing refuses to run because of it.
  , mfcWorkspace :: Maybe Text
  } deriving stock (Eq, Show)

-- | A decode failure. Kept as a small ADT so the caller can render the
-- tomland diagnostics verbatim (the security config does the same).
newtype MachinesConfigError
  = MceParse Text
  deriving stock (Eq, Show)

-- | Decode @machines.toml@ contents. An empty document yields
-- 'defaultMachinesConfig'.
decodeMachinesConfig :: Text -> Either MachinesConfigError MachinesConfig
decodeMachinesConfig input =
  case Toml.parse input of
    Left err -> Left (MceParse (T.pack (show err)))
    Right toml ->
      case Toml.runTomlCodec machinesConfigCodec (normalizeMachinesTable toml) of
        Failure errs -> Left (MceParse (T.pack (show errs)))
        Success cfg  -> Right cfg

-- | Make the @machines@ node explicit before decoding.
--
-- tomland's 'Toml.tableMap' looks the @machines@ node up by requiring it to
-- carry an explicit value in the parsed AST. A file that declares only
-- @[machines.\<name\>]@ sub-tables — the idiomatic style, and the only style the
-- shipped template and every hand-written file use — never writes a bare
-- @[machines]@ header, so that node is /implicit/ in tomland's prefix tree and
-- the lookup silently returns an /empty map/ instead of the sub-tables'
-- contents.
--
-- That failure mode is quiet enough to be dangerous here: an empty machine map
-- reads as "no machines configured", which with @allow_localhost = false@ is
-- the state that refuses to run anything. A file full of correct machines would
-- be silently ignored. ('Seal.Config.File' normalizes @providers@ and
-- @channels@ for exactly this reason.)
--
-- Round-tripped files (written by 'saveMachinesConfig') already carry the
-- explicit node and pass through unchanged.
normalizeMachinesTable :: Toml.TOML -> Toml.TOML
normalizeMachinesTable t =
  t { Toml.tomlTables = HashMap.adjust explicitNode "machines" (Toml.tomlTables t) }
  where
    -- Collapse an implicit @machines@ 'Toml.Branch' into a single 'Toml.Leaf'
    -- whose value embeds those children as its own tables, mirroring what a
    -- bare @[machines]@ header would have produced.
    explicitNode :: Toml.PrefixTree Toml.TOML -> Toml.PrefixTree Toml.TOML
    explicitNode tree = case tree of
      Toml.Branch pref Nothing children ->
        Toml.Leaf pref (mempty { Toml.tomlTables = children })
      Toml.Branch _ (Just _) _ -> tree
      Toml.Leaf (_ :|| [])  _  -> tree
      Toml.Leaf (_ :|| (p : ps)) v ->
        Toml.Leaf ("machines" :|| []) (mempty { Toml.tomlTables = Toml.single (p :|| ps) v })

machinesConfigCodec :: TomlCodec MachinesConfig
machinesConfigCodec = MachinesConfig
  <$> Toml.dioptional (Toml.text "default") .= mcDefault
  <*> Toml.tableMap Toml._KeyText (Toml.table machineFileCodec) "machines"
        .= mcMachines

machineFileCodec :: TomlCodec MachineFileConfig
machineFileCodec = MachineFileConfig
  <$> Toml.dioptional (Toml.text "host")       .= mfcHost
  <*> Toml.dioptional (Toml.text "user")       .= mfcUser
  <*> Toml.dioptional (Toml.int "port")        .= mfcPort
  <*> Toml.dioptional (Toml.string "identity") .= mfcIdentity
  <*> Toml.dioptional (Toml.string "key")      .= mfcKey
  <*> Toml.dioptional (Toml.text "auth")       .= mfcAuth
  <*> Toml.dioptional (Toml.text "os")         .= mfcOs
  <*> Toml.dioptional (Toml.text "workspace")  .= mfcWorkspace

-- ---------------------------------------------------------------------------
-- Resolution
-- ---------------------------------------------------------------------------

-- | What the user (and the model, via the tool schema) may choose. A separate
-- type from 'MachineTarget' because @local@ is not a constructible
-- 'MachineName' — 'mkMachineName' reserves it — so the choosable set cannot be
-- a @[MachineName]@ without either hardcoding the local row (and being unable
-- to suppress it when the flag is off) or offering a machine the selector then
-- rejects.
data Selectable
  = SelLocal
  | SelMachine !MachineName
  deriving stock (Eq, Show)

-- | A selectable machine. 'MtSsh' carries no name — the name is the key of the
-- 'regMachines' map, so a target cannot disagree with the key it was found
-- under.
data MachineTarget
  = MtLocal
  | MtSsh !SshConfig
  deriving stock (Eq, Show)

-- | Which required field a machine is missing.
data MissingField
  = MissingHost
  | MissingUser
  | MissingWorkspace
  deriving stock (Eq, Show)

-- | Why a configured machine is not selectable. Typed rather than 'Text' so the
-- operator-facing rendering (which may name the value) and the model-facing
-- rendering (which may name only the field) are two mechanical projections of
-- one value instead of two hand-written strings that can drift.
data RejectReason
  = RrMissingField !MissingField
  | RrLoopbackHost !Text
    -- ^ Carries the host the operator actually wrote, so @127.0.0.1@ renders as
    -- @127.0.0.1@ rather than a hardcoded @localhost@.
  | RrInvalidHost !Text
  | RrInvalidWorkspace !Text
  | RrInvalidPort
  | RrReservedName
  | RrInvalidName !Text
  | RrKeyUnusable !Text !Text
    -- ^ Field name is always @key@; the second field is the reason. Typed so the
    -- operator sees "key \"/p\" may not start with '-'" while the model sees
    -- only "key is not usable".
  | RrKeyMissing !Text
    -- ^ The named key file does not exist. Carries the path for the operator.
  | RrKeyNotAFile !Text
  | RrKeyNotAKey !Text
  | RrKeyUnreadable !Text
  | RrUnknownAuth !Text
    -- ^ An @auth@ value other than @key@ or @password@. Carries the value for
    -- the operator; the model sees the condition only.
  deriving stock (Eq, Show)

data MachineRegistry = MachineRegistry
  { regMachines :: !(Map MachineName MachineTarget)
    -- ^ Selectable machines. Includes the implicit local when permitted.
  , regRejected :: !(Map MachineName RejectReason)
    -- ^ Configured but unusable, with the reason.
  , regDefault  :: !(Maybe MachineName)
    -- ^ The configured default, only when it names a selectable machine.
  , regWarnings :: ![Text]
    -- ^ Diagnostics a pure resolver cannot log. The boot path prints them;
    -- tests assert on them.
  } deriving stock (Eq, Show)

-- | The machines a session can actually be sent to right now: each resolves to
-- a selectable 'MtSsh' target AND a passed Test connection recorded its OS
-- (@mfcOs@, written by @recordDiscoveredOs@).
--
-- 'mfcOs' is the sole fact on purpose. 'probeMachineConnection' records an OS
-- only after a command ran on the machine and answered ('MachineProbe.hs'),
-- and it runs that probe for an unpinned-but-lookup-failed host too, so "has
-- an OS" means "Seal reached it", not merely "it is named in machines.toml".
-- @local@ is never counted: it is 'MtLocal' and the operator did not add it.
reachedMachines :: MachinesConfig -> MachineRegistry -> [MachineName]
reachedMachines cfg reg =
  [ nm
  | (nm, MtSsh _) <- Map.toList (regMachines reg)
  , Just mfc <- [Map.lookup (machineNameText nm) (mcMachines cfg)]
  , isJust (mfcOs mfc)
  ]

-- | Resolve the decoded file plus @allow_localhost@ into the registry the
-- dispatcher and session layer consume. Pure.
--
-- Rules, in order (the order matters for the operator's error message):
--
--   1. Validate the name. A name that fails 'mkMachineName' — or that is the
--      reserved @local@ — is rejected with 'RrInvalidName' / 'RrReservedName'.
--   2. __Loopback guard before host validation.__ A loopback @host@ yields
--      'RrLoopbackHost' carrying the configured text, so the operator sees
--      "host \"localhost\" is this machine" rather than the generic
--      "invalid characters" that 'mkSshHost' would produce.
--   3. Field validation: required @host@/@user@/@workspace@, then @port@ range,
--      then the smart constructors.
--   4. Inject the implicit local machine iff @allow_localhost@.
--   5. Resolve @default@; a default naming no selectable machine is dropped with
--      a warning rather than failing the boot.
resolveMachines
  :: Bool               -- ^ @allow_localhost@
  -> SealPaths          -- ^ for the harness-owned @exec-known-hosts@ path
  -> MachinesConfig
  -> MachineRegistry
resolveMachines allowLocalhost paths cfg =
  let (machines, rejected) = foldl' step (Map.empty, Map.empty)
                               (Map.toList (mcMachines cfg))

      -- The implicit local machine. Injected AFTER the file's entries so a
      -- [machines.local] table cannot shadow it (it is rejected above).
      machinesWithLocal
        | allowLocalhost = Map.insert localMachineName MtLocal machines
        | otherwise      = machines

      localWarnings
        | Map.member localMachineName rejected =
            [ "machines.toml: the \"local\" machine is implicit; the "
                <> "[machines.local] table was ignored. Use allow_localhost in "
                <> "security.toml to permit local execution." ]
        | otherwise = []

      (mDef, defWarnings) = resolveDefault (mcDefault cfg) machinesWithLocal rejected

      -- The deprecated @identity@ field, when it is what is actually in force.
      -- One line at boot, so the behaviour change is visible rather than
      -- silent: under @identity@ a key is additive (ssh still tries the agent
      -- and its defaults), whereas @key@ is exclusive. Naming machines rather
      -- than counting them, because the operator's next action is to edit a
      -- specific table.
      identityWarnings = concatMap legacyWarning (Map.toList (mcMachines cfg))

      -- auth = "password" wins over a key line. Say it once at boot; the
      -- machine still works, but the operator should know which is in force.
      passwordKeyWarnings = concatMap passwordKeyWarning (Map.toList (mcMachines cfg))

      passwordKeyWarning (rawName, mfc) =
        case (mfcAuth mfc, mfcKey mfc, mkMachineName rawName) of
          (Just "password", Just _, Right name) ->
            [ "machines.toml: machine \"" <> machineNameText name
                <> "\" sets auth = \"password\" and also a key; the password is "
                <> "used and the key line is ignored." ]
          _ -> []

      legacyWarning (rawName, mfc) =
        case (mfcKey mfc, mfcIdentity mfc, mkMachineName rawName) of
          (Nothing, Just _, Right name) ->
            [ "machines.toml: machine \"" <> machineNameText name
                <> "\" uses the deprecated \"identity\" field. It still behaves "
                <> "as before (the key is offered in addition to ssh's "
                <> "defaults). Set \"key\" instead to make the key exclusive "
                <> "and to have Seal manage it." ]
          _ -> []

      step (ok, bad) (rawName, mfc) =
        case mkMachineName rawName of
          Left why -> (ok, Map.insert (MachineName rawName) (RrInvalidName why) bad)
          Right name ->
            case resolveMachine paths name mfc of
              Right target -> (Map.insert name target ok, bad)
              Left reason  -> (ok, Map.insert name reason bad)
  in MachineRegistry
       { regMachines = machinesWithLocal
       , regRejected = rejected
       , regDefault  = mDef
       , regWarnings = localWarnings <> defWarnings <> identityWarnings
                         <> passwordKeyWarnings
       }

-- | Resolve one machine's fields. 'Left' is a rejection reason, not a failure.
resolveMachine :: SealPaths -> MachineName -> MachineFileConfig -> Either RejectReason MachineTarget
resolveMachine paths _name mfc =
  case mfcHost mfc of
    Nothing -> Left (RrMissingField MissingHost)
    Just hostText
      -- Rule 2: loopback BEFORE any host validation, so the message names the
      -- condition the operator can act on.
      | isLoopbackHost hostText -> Left (RrLoopbackHost hostText)
      | otherwise -> case mfcUser mfc of
          Nothing -> Left (RrMissingField MissingUser)
          Just userText -> case mfcWorkspace mfc of
            Nothing -> Left (RrMissingField MissingWorkspace)
            Just wsText ->
              let port = fromMaybe 22 (mfcPort mfc)
              in if port < 1 || port > 65535
                   then Left RrInvalidPort
                   else case (mkSshHost hostText, mkSshUser userText, mkRemotePath wsText) of
                     (Left why, _, _) -> Left (RrInvalidHost why)
                     (_, Left why, _) -> Left (RrInvalidHost why)
                     (_, _, Left why) -> Left (RrInvalidWorkspace why)
                     (Right host, Right user, Right ws) ->
                       case resolveKey paths _name mfc of
                         Left reason -> Left reason
                         Right key ->
                           Right (MtSsh SshConfig
                             { scHost       = host
                             , scUser       = user
                             , scPort       = port
                             , scKey        = key
                             , scKnownHosts = execKnownHostsPath paths
                             , scWorkspace  = ws
                             })

-- | Resolve the @key@ field against the deprecated @identity@ field.
--
-- @key@ wins when both are set. This is pure: it validates the SHAPE of the
-- path and decides which case the machine is in, but it cannot stat the file —
-- 'resolveMachines' deliberately performs no IO so every refusal is assertable
-- without a boot. Existence and the unencrypted/encrypted/not-a-key
-- classification happen once, at save time, in the CRUD handler
-- ('Seal.Gateway.API.resolveMachineKey'). A path that was valid when saved and
-- has since vanished therefore surfaces as a connect-time failure, not a boot
-- rejection — which is the same guarantee the old @identity@ field gave.
--
-- Cases, in order:
--
--   1. @key@ absent  → 'MkNone'. Today's behaviour exactly. When the deprecated
--      @identity@ is set, it is used as a plain @-i@ path (no exclusivity, no
--      generation), which is what it meant before this feature existed.
--   2. @key = ""@ (present, blank) → 'MkGenerated'. Seal mints a keypair.
--   3. @key = "/path"@ → 'MkSupplied' at Seal's own generated location for this
--      machine (so Seal may delete it later), with the passphrase vault key
--      filled in by the save-time classifier.
--
-- The generated path is derived from the machine name, which 'mkMachineName'
-- has already restricted to @[A-Za-z0-9._-]@ — no separators, no leading dot or
-- dash — so the path cannot escape 'machineKeysDir'.
resolveKey :: SealPaths -> MachineName -> MachineFileConfig -> Either RejectReason MachineKey
resolveKey paths name mfc =
  case mfcAuth mfc of
    Just "password" -> Right (MkPassword (machinePasswordVaultKey name))
    Just "key"      -> keyCase
    Just other      -> Left (RrUnknownAuth other)
    Nothing         -> keyCase
  where
  keyCase = case (mfcKey mfc, mfcIdentity mfc) of
    (Nothing, Nothing) -> Right MkNone
    -- The deprecated field, with pre-existing semantics: a bare path, or
    -- nothing at all when it does not parse as one. Deliberately NOT
    -- generate-on-missing.
    (Nothing, Just legacy) ->
      case normalizeKeyPath legacy of
        Left why       -> Left (RrKeyUnusable "identity" why)
        Right absolute -> Right (MkSupplied absolute Nothing)
    -- Present and blank: generate. This is the only spelling that asks for
    -- generation, so no existing file can trigger it by accident.
    (Just raw, _)
      | isBlankKey raw ->
          Right (MkGenerated (generatedKeyPath paths name) (machinePassphraseVaultKey name))
      | otherwise ->
          case normalizeKeyPath raw of
            Left why       -> Left (RrKeyUnusable "key" why)
            Right absolute -> Right (MkSupplied absolute Nothing)

-- | The path of the key Seal generates for a machine. Derived from the
-- validated name, so it is always inside 'machineKeysDir'.
generatedKeyPath :: SealPaths -> MachineName -> FilePath
generatedKeyPath paths name =
  machineKeysDir paths </> T.unpack (machineNameText name)

-- | The vault key holding a machine's generated-key passphrase. Namespaced by
-- prefix so it can never collide with a provider key or a repo deploy key, and
-- suffixed with the machine name so per-machine rotation is a rename rather
-- than a schema change.
machinePassphraseVaultKey :: MachineName -> Text
machinePassphraseVaultKey name = "machine-key-passphrase:" <> machineNameText name

-- | The vault key holding a machine's login password.
machinePasswordVaultKey :: MachineName -> Text
machinePasswordVaultKey name = "machine-password:" <> machineNameText name

-- | The vault key a machine's secret needs: the password for 'MkPassword', the
-- passphrase for key modes, and the legacy per-machine passphrase fallback for
-- a supplied key that never had its own vault key recorded.
secretVaultKey :: MachineName -> MachineKey -> Maybe Text
secretVaultKey name = \case
  MkNone                  -> Nothing
  MkPassword vk           -> Just vk
  MkGenerated _ vk        -> Just vk
  MkSupplied  _ (Just vk) -> Just vk
  MkSupplied  _ Nothing   -> Just (machinePassphraseVaultKey name)

-- | The dot-directory holding keys minted by the Create key button but not yet
-- saved. A leading dot cannot be produced by 'mkMachineName', so it can never
-- collide with 'generatedKeyPath' for a machine literally named @pending@.
pendingMachineKeyDir :: SealPaths -> FilePath
pendingMachineKeyDir paths = machineKeysDir paths </> ".pending"

-- | The pending keyfile for a client-held token.
pendingMachineKeyPath :: SealPaths -> Text -> FilePath
pendingMachineKeyPath paths token =
  pendingMachineKeyDir paths </> T.unpack token

-- | The vault key holding a pending key's generated passphrase. Never the
-- machine's own key: abandoning the form cannot poison a later machine.
pendingPassphraseVaultKey :: Text -> Text
pendingPassphraseVaultKey token = "machine-pending-key-passphrase:" <> token

-- | The vault key holding the machine's previous passphrase during a journaled
-- promotion, so a crash can restore it.
pendingOldPassVaultKey :: Text -> Text
pendingOldPassVaultKey token = "machine-pending-oldpass:" <> token

-- | A pending token is exactly 32 lowercase hex characters. Validated before it
-- becomes a path or a vault key, so it cannot escape the pending directory.
isValidPendingToken :: Text -> Bool
isValidPendingToken t =
  T.length t == 32 && T.all isHexLower t
  where
    isHexLower c = isDigit c || (c >= 'a' && c <= 'f')

-- | Is this configured value the explicit "generate" spelling? Present and
-- blank, or whitespace only. 'Nothing' (absent) is /not/ generate — see
-- 'resolveKey'.
isBlankKey :: FilePath -> Bool
isBlankKey = T.null . T.strip . T.pack

-- | Validate a configured key path and normalise it to an absolute one.
--
-- Three separate hazards, all verified on OpenSSH 10.2p1 with @ssh -G@:
--
--   * __A relative path is passed through verbatim.__ @-i zz_probe@ yields
--     @identityfile zz_probe@, resolved against whatever the child's cwd
--     happens to be. That is a validation hole as well as a correctness bug, so
--     a relative path is refused outright rather than guessed at.
--   * __@~@ is expanded by ssh, but only where ssh does the expanding, and only
--     when the file exists.__ @-i \'~\/x\'@ expands to the home directory when
--     the file is there, and silently drops out of @ssh -G@ when it is not.
--     Inside @rsync -e@ the value is single-quoted for the local shell, so @~@
--     would reach the remote shell as a literal and never expand at all.
--   * __A leading @-@ is option injection.__ argv is a list, so @-i@ takes the
--     next token verbatim and cannot be split, but a value beginning with @-@
--     is still a flag in every other argument position and there is no reason
--     to accept one.
--
-- A @~@ form is refused rather than expanded, with its own message: this
-- function is pure (so that 'resolveMachines' stays assertable without a boot
-- and without touching the filesystem) and the home directory is not available
-- here. Expanding it against the wrong base would be worse than refusing, and
-- the absolute path is what the field asks for anyway.
normalizeKeyPath :: FilePath -> Either Text FilePath
normalizeKeyPath raw0
  | null raw = Left "key path is empty"
  | any isControl raw = Left "key path contains control characters"
  | isAbsolute raw = Right raw
  | otherwise = case raw of
      ('~' : _) -> Left "key path must be absolute; write ~/... out in full"
      ('-' : _) -> Left "key path must not start with '-'"
      _          -> Left "key path must be absolute"
  where
    raw = trim raw0

    trim = dropWhile isSpace . reverse . dropWhile isSpace . reverse

-- | Resolve @default@. Only a name that is actually selectable survives;
-- anything else is dropped with a warning, because a broken default must not
-- stop the harness booting (the machines are still usable explicitly).
resolveDefault
  :: Maybe Text
  -> Map MachineName MachineTarget
  -> Map MachineName RejectReason
  -> (Maybe MachineName, [Text])
resolveDefault Nothing _ _ = (Nothing, [])
resolveDefault (Just rawName) machines rejected =
  case mkMachineName rawName of
    Left why ->
      (Nothing, ["machines.toml: default = \"" <> rawName <> "\" is not a valid machine name: " <> why])
    Right name
      | Map.member name machines -> (Just name, [])
      | Map.member name rejected ->
          (Nothing, ["machines.toml: default = \"" <> rawName
                       <> "\" names a machine that is not usable; no default selected."])
      | otherwise ->
          (Nothing, ["machines.toml: default = \"" <> rawName
                       <> "\" names no configured machine; no default selected."])

-- | Does this host text denote the harness machine? Used at config load for the
-- obvious cases; the connect-time host-key comparison is the authoritative
-- check for a name that merely resolves here.
--
-- Covers @localhost@, the whole @127.0.0.0\/8@ block, IPv6 loopback with and
-- without brackets, and the unspecified addresses (@0.0.0.0@, @::@), which are
-- refused because a wildcard is never a specific remote machine.
isLoopbackHost :: Text -> Bool
isLoopbackHost raw =
  let h = T.toLower (T.strip raw)
      unbracketed = T.dropAround (\c -> c == '[' || c == ']') h
  in h == "localhost"
     || h == "::1"
     || h == "::"
     || h == "0.0.0.0"
     || unbracketed == "::1"
     || unbracketed == "::"
     || isIpv4Loopback unbracketed
  where
    -- 127.x.y.z, including the shorthand 127.1
    isIpv4Loopback t =
      case T.splitOn "." t of
        ("127" : rest) -> not (null rest) && all isOctet rest
        _              -> False
    isOctet o = not (T.null o) && T.all isDigit o

-- ---------------------------------------------------------------------------
-- File IO and the boot entry point
-- ---------------------------------------------------------------------------

-- | Read @machines.toml@. A missing file is an empty configuration (the
-- documented "keeps working exactly as it does today" case), not an error; a
-- malformed file is 'Left' naming it, so the operator gets a boot error instead
-- of silently losing every machine.
loadMachinesConfig :: SealPaths -> IO (Either Text MachinesConfig)
loadMachinesConfig paths = do
  let path = machinesFilePath paths
  exists <- doesFileExist path
  if not exists
    then pure (Right defaultMachinesConfig)
    else do
      read' <- try (TIO.readFile path) :: IO (Either IOException Text)
      pure $ case read' of
        Left err -> Left (T.pack path <> ": could not read: " <> T.pack (show err))
        Right contents -> case decodeMachinesConfig contents of
          Left (MceParse why) -> Left (T.pack path <> ": " <> why)
          Right cfg           -> Right cfg

-- | Write @machines.toml@ through the same @0600@ / @O_NOFOLLOW@ primitive the
-- other security-critical writers use.
saveMachinesConfig :: SealPaths -> MachinesConfig -> IO (Either Text ())
saveMachinesConfig paths cfg = do
  let path = machinesFilePath paths
      rendered = Toml.encode machinesConfigCodec cfg
  outcome <- try (writeSecretFile path rendered) :: IO (Either IOException ())
  pure $ case outcome of
    Left err -> Left (T.pack path <> ": could not write: " <> T.pack (show err))
    Right () -> Right ()

-- | Resolve the registry from the pair of files that decide it: the flag in
-- @security.toml@ and the machines in @machines.toml@.
--
-- The one place the two-file coupling lives. Callers that already hold a
-- 'SecurityConfig' (the boot paths, and the per-turn re-reads) use this rather
-- than pairing 'allowLocalhostFromSecurity' with 'resolveMachinesForBoot'
-- themselves, so no caller can accidentally resolve the machines against the
-- wrong flag.
resolveRegistryForSecurity
  :: SealPaths -> SecurityConfig -> IO (Either Text MachineRegistry)
resolveRegistryForSecurity paths secCfg =
  resolveMachinesForBoot paths (allowLocalhostFromSecurity secCfg)

-- | The boot entry point: load both configuration files and resolve them into
-- the registry every other layer consumes.
--
-- This is the function no other unit could be written against — a gate reviewer
-- caught that revision 1 of the plan defined the resolver and the loader but
-- never called either at startup.
--
-- A malformed @machines.toml@ fail-closes the boot with a message naming the
-- file (mirroring @security.toml@'s precedent). A malformed @security.toml@ is
-- treated as default-safe here; the existing boot paths already load and report
-- that file separately.
resolveMachinesForBoot :: SealPaths -> Bool -> IO (Either Text MachineRegistry)
resolveMachinesForBoot paths allowLocalhost = do
  loaded <- loadMachinesConfig paths
  pure $ case loaded of
    Left err  -> Left err
    Right cfg -> Right (resolveMachines allowLocalhost paths cfg)
