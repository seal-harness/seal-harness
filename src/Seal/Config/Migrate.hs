{-# LANGUAGE OverloadedStrings #-}
-- | One-time, idempotent migration of security-critical fields (vault
-- settings, @[untrusted_execution]@ and @[gateway]@) from
-- @config\/config.toml@ to @~\/.seal\/security.toml@ (design §4 Approach B).
--
-- The migration runs at boot, before 'Seal.Config.Security.loadSecurityConfig' /
-- 'Seal.Config.File.loadRuntimeConfig'. It is idempotent and fail-open (a write
-- failure logs an error and boot proceeds — the legacy values stay where they
-- are, and the next boot retries).
--
-- Two rules keep it from losing data:
--
-- * __Strip only after a successful write.__ Re-encoding @config.toml@ (which
--   'cleanConfigToml' does) drops any section the runtime codec does not know,
--   so it only happens once the new copy exists in @security.toml@.
-- * __@security.toml@ wins, except where it has no answer.__ A stale
--   @[untrusted_execution]@ / vault field in @config.toml@ is discarded, as
--   before. The @[gateway]@ table is different: on an upgraded install
--   @security.toml@ exists (seeded on first run) but has never carried a
--   @[gateway]@ table, so "security wins" would reset every operator's bind
--   address to loopback. When security has no table and config has one, the
--   table is moved across first.
--
-- A third rule covers a subtler case: a live @[gateway]@ header whose values do
-- not survive decoding (every key is 'Toml.dioptional', which demotes a type
-- mismatch to "absent"). Moving that would silently drop a value, and stripping
-- it would destroy the table, so the migration does neither and says so.
module Seal.Config.Migrate
  ( migrateSecurityConfig
  , configHasLegacySecurityFields
  , migrateExecutionMachines
  , legacyPreviewPortError
  ) where

import Control.Exception (try, SomeException)
import Control.Monad (when)
import Data.Maybe (isJust, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import System.Directory (doesFileExist, doesPathExist)
import Data.HashMap.Strict qualified as HashMap
import Data.List.NonEmpty qualified as NonEmpty
import Data.Map.Strict qualified as Map
import System.IO (hPutStrLn, stderr)

import Toml ((.=))
import Toml qualified

import Validation (Validation (..))

import Seal.Config.File
  ( loadRuntimeConfig, saveRuntimeConfig )
import Seal.Config.Machines
  ( MachineFileConfig (..), MachinesConfig (..), saveMachinesConfig )
import Seal.Config.Paths
  ( SealPaths, configFilePath, machinesFilePath, securityFilePath )
import Seal.Config.Security
  ( SecurityConfig (..), UntrustedExecFileConfig (..), documentGatewayPort
  , expandDottedKeys, previewPortPresenceRefusal
  , securityConfigCodec, writeSecretFile
  , WriteMode (PreserveCredentials), loadSecurityConfig, saveSecurityConfig
  , tomlKeyPaths )
import Seal.Gateway.Config (gatewayTableCodec)

-- | One-time, idempotent migration. Examines both @config.toml@ and
-- @security.toml@ and moves any legacy security fields from @config.toml@ to
-- @security.toml@. Cases (design §4 B):
--
--   1. @security.toml@ absent, @config.toml@ has legacy fields → migrate.
--   2. @security.toml@ exists, @config.toml@ has stale legacy fields →
--      @security.toml@ wins (precedence); clean stale fields from @config.toml@.
--      The @[gateway]@ table is merged across instead when @security.toml@ has
--      none — see 'reconcileWithExisting'.
--   3. @security.toml@ exists, @config.toml@ clean → no-op (idempotent).
--   4. @config.toml@ absent → no-op (defaults apply; @security.toml@ may exist).
--   5. Write fails (permissions) → log a loud error and proceed (fail-open).
--   6. @config.toml@ carries a field but cannot be read, or carries a
--      @[gateway]@ header whose values do not decode → log a loud error and
--      change nothing (never strip what was not moved).
migrateSecurityConfig :: SealPaths -> IO ()
migrateSecurityConfig paths = do
  let cfgPath = configFilePath paths
      secPath = securityFilePath paths
  secExists <- doesFileExist secPath
  cfgExists <- doesFileExist cfgPath
  case (secExists, cfgExists) of
    -- Case 4 (and case 3 with no config.toml): nothing in config.toml to move.
    (_, False)    -> pure ()
    (False, True) -> migrateIntoNewFile cfgPath secPath
    (True, True)  -> reconcileWithExisting cfgPath secPath
  -- The execution-machine migration runs LAST, on purpose. It writes
  -- security.toml, and this function chooses its branch by asking whether that
  -- file already exists — so creating it earlier would send an upgraded install
  -- down the "security.toml wins" path and leave the vault fields stranded in
  -- config.toml. Running it after means the legacy move happens against the
  -- files as the operator left them.
  migrateExecutionMachines paths

-- | Do these @config.toml@ bytes still carry the pre-split security fields?
--
-- The same substring scan 'migrateSecurityConfig' uses, exported because the
-- first-run scaffolder ('Seal.Config.Templates.ensureConfigTemplates') has to
-- know: creating @security.toml@ while these fields are still in @config.toml@
-- would move the install onto the "security.toml wins" branch below.
--
-- The scan is deliberately crude: it also trips on a field name mentioned in a
-- comment, which at worst defers the template and lets the migration run. The
-- reverse mistake — missing a live field — is the one that loses data.
configHasLegacySecurityFields :: Text -> Bool
configHasLegacySecurityFields contents = any (`T.isInfixOf` contents) legacyMarkers

-- | Lines/tokens that indicate legacy security fields are present in config.toml.
legacyMarkers :: [Text]
legacyMarkers =
  [ "vault_path"
  , "vault_recipient"
  , "vault_identity"
  , "vault_unlock"
  , "vault_key_type"
  , "[untrusted_execution]"
  , "[gateway]"
  ]

-- | The keys the @[gateway]@ codec actually reads. A key outside this set was
-- never gateway configuration — TOML puts every bare key after a table header
-- inside that table, so a stray @default_provider@ under @[gateway]@ is ignored
-- by the loader and loses no setting when it is dropped.
gatewayKeys :: [Text]
gatewayKeys =
  [ "port", "preview_port", "host", "static_dir", "allowed_origins"
  , "tls_cert", "tls_key", "tls", "tls_hosts"
  ]

-- | Leaf paths of the keys the gateway codec reads, as @gateway.port@.
-- Empty for a commented-out block (it is not a table node at all).
gatewayLeafPaths :: Toml.TOML -> [Text]
gatewayLeafPaths toml =
  [ T.intercalate "." pieces
  | path <- tomlKeyPaths toml
  , let pieces = map Toml.unPiece path
  , startsWithGateway pieces
  , readsKey pieces
  ]
  where
    startsWithGateway ("gateway" : _) = True
    startsWithGateway _               = False
    readsKey pieces = case reverse pieces of
      (key : _) -> key `elem` gatewayKeys
      []        -> False

-- | Can every key of @config.toml@'s @[gateway]@ table be written back out?
--
-- Every gateway key is optional at the codec layer, and @Toml.dioptional@
-- demotes a value it cannot read to "absent": @port = "8443"@ reads as no port
-- at all. Moving such a table would silently drop the key, and stripping
-- @config.toml@ would destroy it, so the migration does neither and says why.
-- A commented-out block has no leaf paths, so it never blocks the migration.
gatewayTableSurvives :: Text -> SecurityConfig -> Bool
gatewayTableSurvives contents secCfg = case Toml.parse contents of
  Left _     -> True     -- a parse failure is reported by its own branch
  Right raw  -> all (`elem` reEncoded) (gatewayLeafPaths raw)
  where
    reEncoded = case scGateway secCfg of
      Nothing -> []
      Just gw -> case Toml.parse (Toml.encode gatewayTableCodec (Just gw)) of
        Left _     -> []
        Right toml -> gatewayLeafPaths toml

-- | Case 1: no @security.toml@. Everything the security codec understands is
-- written to a new one, then stripped from @config.toml@.
migrateIntoNewFile :: FilePath -> FilePath -> IO ()
migrateIntoNewFile cfgPath secPath = do
  contents <- TIO.readFile cfgPath
  if not (configHasLegacySecurityFields contents)
    then pure ()
    else case decodeSecurityFields contents of
      Left err -> warnUndecodable cfgPath err
      Right secCfg
        | not (gatewayTableSurvives contents secCfg) ->
            warnUndecodableGateway cfgPath
        | otherwise -> do
            written <- tryWriteSecurityConfig secPath secCfg
            case written of
              Left err -> warnWriteFailed secPath err
              Right () -> do
                cleanConfigToml cfgPath
                say ("[seal] migrated security settings from " <> T.pack cfgPath
                      <> " to " <> T.pack secPath
                      <> " (one-time). Edit " <> T.pack secPath <> " for future changes.")

-- | Case 2: @security.toml@ exists. Strip the stale fields from @config.toml@,
-- moving the @[gateway]@ table across first when security has none of its own.
reconcileWithExisting :: FilePath -> FilePath -> IO ()
reconcileWithExisting cfgPath secPath = do
  contents <- TIO.readFile cfgPath
  if not (configHasLegacySecurityFields contents)
    then pure ()
    else case decodeSecurityFields contents of
      Left err -> warnUndecodable cfgPath err
      Right fromCfg
        | not (gatewayTableSurvives contents fromCfg) ->
            warnUndecodableGateway cfgPath
        | otherwise -> do
            loaded <- loadSecurityConfig secPath
            case loaded of
              Left err ->
                -- Never rewrite a file we could not read: the merge would start
                -- from defaults and drop whatever else the operator has there.
                say ("[seal] WARNING: " <> T.pack secPath <> " could not be read ("
                      <> err <> "). Leaving " <> T.pack cfgPath <> " untouched; fix "
                      <> T.pack secPath <> " and restart.")
              Right sec
                | isJust (scGateway fromCfg) && isNothing (scGateway sec) -> do
                    written <- saveSecurityConfig secPath
                                 (sec { scGateway = scGateway fromCfg })
                                 PreserveCredentials
                    case written of
                      Left err -> warnWriteFailed secPath err
                      Right () -> do
                        cleanConfigToml cfgPath
                        say ("[seal] moved [gateway] from " <> T.pack cfgPath <> " to "
                              <> T.pack secPath <> " (one-time). Edit " <> T.pack secPath
                              <> " for future changes.")
                | otherwise -> do
                    cleanConfigToml cfgPath
                    say ("[seal] removed stale [untrusted_execution]/vault_*/[gateway] from "
                          <> T.pack cfgPath <> " (security.toml takes precedence)")

-- | Decode the security-shaped subset of a @config.toml@ document.
decodeSecurityFields :: Text -> Either Text SecurityConfig
decodeSecurityFields contents = case Toml.parse contents of
  Left err     -> Left (Toml.unTomlParseError err)
  Right toml   -> case Toml.runTomlCodec securityConfigCodec
                       (translateRetiredMode toml) of
    Success cfg  -> Right cfg
    Failure errs -> Left (Toml.prettyTomlDecodeErrors errs)

-- | Rewrite the retired @[untrusted_execution] mode@ key as its replacement,
-- @allow_localhost@, before decoding.
--
-- __This is what keeps an upgraded install from silently downgrading.__ Deleting
-- @mode@ from the codec is what makes the translation necessary: without it, a
-- @config.toml@ carrying @mode = \"remote\"@ would present a
-- @[untrusted_execution]@ table the new codec cannot read, the migration would
-- refuse to touch it (correctly — it never strips what it could not move), and
-- the next 'loadSecurityConfig' would find no @security.toml@ and fall back to
-- the default @allow_localhost = true@. A remote-only install would quietly
-- start running untrusted code on the harness machine.
--
-- The mapping is the one the frozen requirements pin: @mode = \"remote\"@ becomes
-- @allow_localhost = false@; @mode = \"local\"@ (or an absent @mode@) becomes
-- @allow_localhost = true@. An unrecognised value maps to @false@ — the
-- restrictive direction, so a typo cannot turn local execution on.
translateRetiredMode :: Toml.TOML -> Toml.TOML
translateRetiredMode toml = case Toml.runTomlCodec legacyUntrustedExecCodec toml of
  Success Nothing -> toml   -- no [untrusted_execution] table at all
  Failure _       -> toml   -- not the legacy shape; leave it for the real codec
  -- A table with no `mode` key: the retired shape does not apply.
  Success (Just Nothing) -> toml
  Success (Just (Just mode)) ->
    -- "Already decodes under the new shape" cannot be tested with the whole
    -- config codec: `Toml.dioptional` reports a table whose contents fail to
    -- decode as `Nothing`, so that codec *succeeds* on exactly the document we
    -- need to translate. Presence has to be asked at the AST level.
    case Toml.runTomlCodec (Toml.table allowLocalhostCodec "untrusted_execution") toml of
      Success _ -> toml
      Failure _ ->
        let allow = mode == "local"
        in toml { Toml.tomlTables = HashMap.insert (Toml.Piece "untrusted_execution")
                     (Toml.Leaf (Toml.Piece "untrusted_execution" Toml.:|| [])
                        (mempty { Toml.tomlPairs = HashMap.fromList
                                    [ (Toml.Piece "allow_localhost" Toml.:|| []
                                      , Toml.AnyValue (Toml.Bool allow)) ] }))
                     (Toml.tomlTables toml) }

-- | Just the @allow_localhost@ key, used only to ask "does this table already
-- carry the new shape?".
allowLocalhostCodec :: Toml.TomlCodec Bool
allowLocalhostCodec = Toml.bool "allow_localhost"

-- | Just the retired @mode@ key, read leniently so a table that also carries
-- other (ignored) keys still answers.
legacyUntrustedExecCodec :: Toml.TomlCodec (Maybe (Maybe Text))
legacyUntrustedExecCodec =
  Toml.dioptional (Toml.table (Toml.dioptional (Toml.text "mode")) "untrusted_execution")

-- | A field is present but does not decode. Changing nothing is the only safe
-- outcome: stripping it would destroy the value, and the migration is a move,
-- not a validation.
warnUndecodable :: FilePath -> Text -> IO ()
warnUndecodable cfgPath err =
  say ("[seal] WARNING: " <> T.pack cfgPath <> " carries security settings that could "
        <> "not be read, so nothing was moved or removed:\n  " <> err
        <> "\n  Fix the value, or move the table to ~/.seal/security.toml by hand. "
        <> "The gateway uses its defaults until then.")

-- | A live @[gateway]@ header whose values decode to "absent".
--
-- Every gateway key is optional at the codec layer, and @Toml.dioptional@
-- demotes a type mismatch to "absent": @port = "8443"@ (quoted) reads as no
-- port at all. Moving that would drop the value silently; stripping it would
-- destroy the table. Do neither and say why.
warnUndecodableGateway :: FilePath -> IO ()
warnUndecodableGateway cfgPath =
  say ("[seal] WARNING: " <> T.pack cfgPath <> " has a [gateway] table whose values could "
        <> "not all be read (every gateway key is optional, so a quoted number or an "
        <> "unexpected spelling reads as absent). Nothing was moved or removed.\n"
        <> "  Fix the value, or move the table to ~/.seal/security.toml by hand. "
        <> "The gateway uses its defaults until then.")

-- | Clean config.toml: re-save the loaded RuntimeConfig, which drops the
-- legacy fields (the RuntimeConfig codec no longer parses them).
--
-- Only ever called after the corresponding write to @security.toml@ succeeded.
cleanConfigToml :: FilePath -> IO ()
cleanConfigToml cfgPath = do
  eCfg <- loadRuntimeConfig cfgPath
  case eCfg of
    Right cfg -> saveRuntimeConfig cfgPath cfg
    Left _    -> pure ()

-- | Try to write the security config (fail-open on error).
tryWriteSecurityConfig :: FilePath -> SecurityConfig -> IO (Either Text ())
tryWriteSecurityConfig path cfg = do
  -- Two layers now: the write can throw, and it can refuse. Both are failures
  -- the caller reports the same way, so they are flattened here rather than
  -- letting a nested Either escape.
  result <- try @SomeException (saveSecurityConfig path cfg PreserveCredentials)
  pure $ case result of
    Left err         -> Left (T.pack (show err))
    Right (Left err) -> Left err
    Right (Right ()) -> Right ()

-- | A failed write leaves @config.toml@ alone, so the settings survive to the
-- next boot. Say that, because "your settings were not moved" is very different
-- from "your settings are gone".
warnWriteFailed :: FilePath -> Text -> IO ()
warnWriteFailed secPath err =
  say ("[seal] WARNING: could not write " <> T.pack secPath <> " — " <> err
        <> "\n  Your settings are still in config.toml and nothing was removed. "
        <> "Boot continues on defaults; the next boot retries. "
        <> "Fix permissions at ~/.seal/ and restart.")

say :: Text -> IO ()
say = hPutStrLn stderr . T.unpack

--------------------------------------------------------------------------------
-- The execution-machine migration (design 4)
--------------------------------------------------------------------------------

-- | Move an install's single remote execution target into @machines.toml@, and
-- replace @[untrusted_execution] mode@ with @allow_localhost@.
--
-- Runs from 'migrateSecurityConfig', so every boot path that already migrates
-- gets it, and it needs no separate call.
--
-- == The five rows, and why each one is what it is
--
--   * __No @[untrusted_execution]@, no machine@ — leave both alone. The absent
--     section already resolves to @allow_localhost = true@, and writing an
--     explicit @true@ would look like a decision the operator made.
--   * __@mode = \"remote\"@ with a complete remote block__ — write
--     @[machines.default]@ named @default@, point @default@ at it, set
--     @allow_localhost = false@, drop the block. @known_hosts@ is /dropped/,
--     not migrated: the pin file is harness-owned now and no machines.toml field
--     names it, so carrying the path across would add a key nothing reads.
--   * __@mode = \"remote\"@ with an incomplete block__ — set the flag, write no
--     machine, and say so loudly. A machine missing @host@/@user@/@workspace@
--     would resolve to a rejection, and making it the @default@ would then make
--     every session fail; and guessing the missing fields is not the migration's
--     job.
--   * __@mode = \"local\"@ or absent__ — @allow_localhost = true@.
--   * __@machines.toml@ exists__ — it wins. Only the strip happens, so an
--     operator who already wrote machines by hand keeps exactly them. The flag
--     is still set from the old @mode@, because "local execution is off" is a
--     fact about the install that the new file cannot express.
--
-- == Ordering: the flag first, the machine second
--
-- The flag write is what makes a remote-only install stop permitting local
-- execution, and it is the write that must not be lost. So it happens first, and
-- a later failure leaves @allow_localhost = false@ with no machine: the harness
-- refuses to run anything and says so, which is the fail-closed direction. The
-- opposite order would leave a permissive flag on a machine-less install.
--
-- Idempotent: after the first successful run the section no longer carries a
-- @mode@, so every branch below is a no-op.
migrateExecutionMachines :: SealPaths -> IO ()
migrateExecutionMachines paths = do
  let secPath = securityFilePath paths
      cfgPath = configFilePath paths
  -- The block may be in either file: an install that never completed the
  -- earlier config.toml -> security.toml move still has it in config.toml.
  secRaw <- readIfPresent secPath
  cfgRaw <- readIfPresent cfgPath
  case pickSource secPath cfgPath secRaw cfgRaw of
    Nothing -> pure ()
    Just (sourcePath, raw) -> case retiredMode raw of
      Nothing -> pure ()   -- no retired mode: already new-shape, or none at all
      Just mode -> do
        machineWritten <- case (mode, completeRemoteBlock raw) of
          ("remote", Just block) -> writeMigratedMachine paths block
          ("remote", Nothing)    -> do
            say ("[seal] WARNING: " <> T.pack sourcePath <> " had [untrusted_execution] "
                  <> "mode = \"remote\" with an incomplete [untrusted_execution.remote] "
                  <> "block, so no machine was written. allow_localhost is now false, so "
                  <> "nothing will run until you add a machine under [machines.<name>] in "
                  <> T.pack (machinesFilePath paths) <> ".")
            pure True   -- "no machine needed" — do not block the strip
          _ -> pure True
        when machineWritten $ do
          stripRetiredSection sourcePath secPath
          when (mode == "remote") $
            say ("[seal] migrated [untrusted_execution] from " <> T.pack sourcePath
                  <> " to allow_localhost = false in " <> T.pack secPath
                  <> " (one-time). Edit " <> T.pack secPath <> " for future changes.")

-- | Read a file, or 'Nothing' when it is absent or unreadable. A read failure
-- must not be mistaken for "no legacy block" in a way that strips something, so
-- unreadable files simply do not participate.
readIfPresent :: FilePath -> IO (Maybe Text)
readIfPresent path = do
  exists <- doesFileExist path
  if not exists
    then pure Nothing
    else do
      result <- try @SomeException (TIO.readFile path)
      pure (either (const Nothing) Just result)

-- | Which file's @[untrusted_execution]@ block wins. @security.toml@ is the
-- authoritative one (the same precedence the rest of the migration uses), so it
-- is consulted first; @config.toml@ only if security has no retired block.
pickSource :: FilePath -> FilePath -> Maybe Text -> Maybe Text -> Maybe (FilePath, Text)
pickSource secPath cfgPath secRaw cfgRaw =
  case secRaw of
    Just raw | hasRetiredMode raw -> Just (secPath, raw)
    _ -> case cfgRaw of
      Just raw | hasRetiredMode raw -> Just (cfgPath, raw)
      _                             -> Nothing
  where
    -- A file "has" the retired shape if it carries mode=, in either spelling.
    hasRetiredMode raw = case retiredMode raw of
      Just _  -> True
      Nothing -> False

-- | The value of the retired @mode@ key, in either spelling.
retiredMode :: Text -> Maybe Text
retiredMode raw = case Toml.parse raw of
  Left _     -> Nothing
  Right toml -> case Toml.runTomlCodec retiredModeCodec (expandDotted toml) of
    Success (Just (Just m)) -> Just m
    _                       -> Nothing
  where
    -- A dotted key (`untrusted_execution.mode = "remote"`) never becomes a table
    -- node, so the table codec would miss it. Reuse the same expansion the
    -- security loader uses.
    expandDotted = expandDottedKeys

-- | The retired @mode@ key, read leniently (a table carrying other keys still
-- answers).
retiredModeCodec :: Toml.TomlCodec (Maybe (Maybe Text))
retiredModeCodec =
  Toml.dioptional (Toml.table (Toml.dioptional (Toml.text "mode")) "untrusted_execution")

-- | The legacy @[untrusted_execution.remote]@ block, when every field a machine
-- needs is present. 'Nothing' means incomplete.
completeRemoteBlock :: Text -> Maybe MachineFileConfig
completeRemoteBlock raw = case Toml.parse raw of
  Left _     -> Nothing
  Right toml -> case Toml.runTomlCodec remoteBlockCodec (expandDottedKeys toml) of
    Success (Just (Just block))
      | Just _ <- mfcHost block
      , Just _ <- mfcUser block
      , Just _ <- mfcWorkspace block -> Just block
    _ -> Nothing

-- | The legacy remote block, read out of @[untrusted_execution.remote]@.
--
-- The nesting matters: the sub-table's codec is a complete codec, and
-- @Toml.table … \"remote\"@ finds it inside the section.
remoteBlockCodec :: Toml.TomlCodec (Maybe (Maybe MachineFileConfig))
remoteBlockCodec =
  Toml.dioptional (Toml.table remoteFields "untrusted_execution")
  where
    remoteFields = Toml.dioptional (Toml.table machineFields "remote")
    machineFields = MachineFileConfig
      <$> Toml.dioptional (Toml.text "host")       .= mfcHost
      <*> Toml.dioptional (Toml.text "user")       .= mfcUser
      <*> Toml.dioptional (Toml.int "port")        .= mfcPort
      <*> Toml.dioptional (Toml.string "identity") .= mfcIdentity
      -- The retired block predates the @key@ field, so there is nothing to
      -- migrate: a machine from it keeps its @identity@ and gets no key. Adding
      -- @key@ here would invent a value the old file never had.
      <*> pure Nothing                             .= mfcKey
      <*> pure Nothing                             .= mfcAuth
      <*> pure Nothing                             .= mfcOs
      -- known_hosts is deliberately NOT read: it is dropped. Leaving it out of
      -- the codec is what makes "we drop it" a property rather than a comment.
      <*> Toml.dioptional (Toml.text "workspace")  .= mfcWorkspace

-- | Write the migrated machine, unless @machines.toml@ already has an answer.
writeMigratedMachine :: SealPaths -> MachineFileConfig -> IO Bool
writeMigratedMachine paths block = do
  -- "Something is already at this path" — a regular file, a directory, a
  -- symlink. Anything at all means the operator (or another tool) has an answer
  -- there, and it wins (design §4 row 5): overwriting a document we cannot see
  -- is not a migration. 'doesPathExist' rather than 'doesFileExist' so a
  -- directory also counts, and the write below fails loudly instead of quietly
  -- replacing a file someone else owns.
  occupied <- doesPathExist (machinesFilePath paths)
  if occupied
    then pure True
    else do
      written <- saveMachinesConfig paths MachinesConfig
        { mcDefault = Just "default"
        , mcMachines = Map.fromList [("default", block)]
        }
      case written of
        Right () -> pure True
        Left err -> do
          say ("[seal] WARNING: could not write " <> T.pack (machinesFilePath paths)
                <> " - " <> err
                <> "\n  allow_localhost has been set to false, so nothing will run "
                <> "until a machine is added. Fix permissions and restart.")
          pure False

-- | Remove the retired @[untrusted_execution]@ table (and its @.remote@
-- sub-table) from whichever file carried it, setting @allow_localhost@ to the
-- value the old mode implied.
--
-- __@mode@ is removed, not retained.__ The frozen requirements say the install
-- "loses @[untrusted_execution] mode@", and Done-when 2 asserts the old block is
-- gone. Retaining it for rollback convenience is the hazard the CHANGELOG
-- documents instead (WU-17): reverting the binary after this leaves no section,
-- and the old codec reads that as @mode = \"local\"@.
stripRetiredSection :: FilePath -> FilePath -> IO ()
stripRetiredSection sourcePath secPath = do
  raw <- TIO.readFile sourcePath
  case Toml.parse raw of
    Left _ -> pure ()
    Right toml -> do
      let withoutBlock = dropSection toml
          flag = retiredMode raw == Just "remote" -- remote => false
      -- The setup wizard's one-time record outranks this migration's flag: a
      -- section carrying local_execution_recorded is a decision the operator
      -- made in the web app, and recomputing allow_localhost from the retired
      -- mode here would silently undo it. The block is still stripped (this is
      -- a boot path and must not re-run forever); the recorded value and its
      -- marker are carried through unchanged.
      recorded <- recordedChoice secPath
      let allowed = maybe (not flag) uefcAllowLocalhost recorded
          marker = maybe False uefcLocalExecutionRecorded recorded
      if sourcePath == secPath
        then do
          -- Rewrite security.toml with the flag and without the old table, in
          -- one write, so there is no window where the mode is gone and the flag
          -- is not yet there.
          let rewritten = setAllowLocalhost allowed marker withoutBlock
          outcome <- try @SomeException
            (writeSecretFile secPath
               (Toml.prettyOptions Toml.defaultOptions rewritten))
          case outcome of
            Right () -> pure ()
            Left err -> warnStripFailed secPath (T.pack (show err))
        else do
          -- The block lived in config.toml: set the flag in security.toml, then
          -- clean config.toml through the same path the other legacy fields use.
          loaded <- loadSecurityConfig secPath
          case loaded of
            Left _ -> pure ()   -- unreadable: change nothing
            Right sec -> do
              written <- saveSecurityConfig secPath
                           (sec { scUntrustedExec =
                                    Just (UntrustedExecFileConfig allowed marker) })
                           PreserveCredentials
              case written of
                Left err -> warnStripFailed secPath err
                Right () -> pure ()

-- | The setup wizard's record in this file, or 'Nothing' when the file is
-- absent, unparseable, or carries no @[untrusted_execution]@ section.
recordedChoice :: FilePath -> IO (Maybe UntrustedExecFileConfig)
recordedChoice secPath = do
  loaded <- loadSecurityConfig secPath
  pure $ case loaded of
    Right sec -> scUntrustedExec sec
    Left _    -> Nothing

-- | Drop the whole @[untrusted_execution]@ subtree from a parsed document.
dropSection :: Toml.TOML -> Toml.TOML
dropSection toml =
  toml { Toml.tomlTables = HashMap.delete (Toml.Piece "untrusted_execution")
                                  (Toml.tomlTables toml)
       , Toml.tomlPairs = HashMap.filterWithKey
           (\k _ -> case map Toml.unPiece (NonEmpty.toList (Toml.unKey k)) of
              ("untrusted_execution" : _) -> False
              _                           -> True)
           (Toml.tomlPairs toml)
       }

-- | Set @allow_localhost@ in a parsed document, replacing any existing value.
-- The marker, when it is set, is written beside it: absence means "not
-- recorded", so a document that never had a record gains no line.
setAllowLocalhost :: Bool -> Bool -> Toml.TOML -> Toml.TOML
setAllowLocalhost allow recorded toml =
  toml { Toml.tomlTables = HashMap.insert (Toml.Piece "untrusted_execution")
           (Toml.Leaf (Toml.Piece "untrusted_execution" Toml.:|| [])
              (mempty { Toml.tomlPairs = HashMap.fromList
                          ( [ (Toml.Piece "allow_localhost" Toml.:|| []
                              , Toml.AnyValue (Toml.Bool allow)) ]
                            <> [ (Toml.Piece "local_execution_recorded" Toml.:|| []
                                 , Toml.AnyValue (Toml.Bool True))
                               | recorded ] ) }))
           (Toml.tomlTables toml) }

warnStripFailed :: FilePath -> Text -> IO ()
warnStripFailed path err =
  say ("[seal] WARNING: could not rewrite " <> T.pack path <> " - " <> err
        <> "\n  The old [untrusted_execution] block is still there. Fix permissions "
        <> "at ~/.seal/ and restart; the next boot retries.")

-- | Refuse a legacy @config.toml@ @[gateway]@ table whose @preview_port@ is
-- present but not a whole number.
--
-- The migration itself warns and moves nothing for such a table
-- ('gatewayTableSurvives' returns 'False'), so the table stays in @config.toml@
-- and the gateway would never read it; this check — run at boot after
-- 'migrateSecurityConfig' — turns a bad value there into the same boot refusal
-- the @security.toml@ spelling gets.
legacyPreviewPortError :: Text -> Either Text ()
legacyPreviewPortError contents = case Toml.parse contents of
  Left _ -> Right ()
  Right toml -> case previewPortPresenceRefusal toml of
    Nothing -> Right ()
    Just refusal -> Left (T.unlines
      [ T.takeWhile (/= '\n') refusal
      , "  The value is in config.toml. Set [gateway] preview_port there to a port"
          <> " between 1 and 65535, or " <> legacyFixTail toml <> ", then restart."
      ])
  where
    legacyFixTail toml
      | documentGatewayPort toml == 65535 = "remove the line to let the OS choose a port"
      | otherwise = "remove the line to use port + 1 ("
          <> T.pack (show (documentGatewayPort toml + 1)) <> ")"
