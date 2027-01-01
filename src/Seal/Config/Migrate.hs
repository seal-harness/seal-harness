{-# LANGUAGE OverloadedStrings #-}
module Seal.Config.Migrate
  ( migrateSecurityConfig
  , configHasLegacySecurityFields
  , migrateExecutionMachines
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
  ( SecurityConfig (..), UntrustedExecFileConfig (..), expandDottedKeys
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
    (_, False)    -> pure ()
    (False, True) -> migrateIntoNewFile cfgPath secPath
    (True, True)  -> reconcileWithExisting cfgPath secPath
  migrateExecutionMachines paths

configHasLegacySecurityFields :: Text -> Bool
configHasLegacySecurityFields contents = any (`T.isInfixOf` contents) legacyMarkers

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

gatewayKeys :: [Text]
gatewayKeys =
  [ "port", "host", "static_dir", "allowed_origins"
  , "tls_cert", "tls_key", "tls", "tls_hosts"
  ]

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

gatewayTableSurvives :: Text -> SecurityConfig -> Bool
gatewayTableSurvives contents secCfg = case Toml.parse contents of
  Left _     -> True
  Right raw  -> all (`elem` reEncoded) (gatewayLeafPaths raw)
  where
    reEncoded = case scGateway secCfg of
      Nothing -> []
      Just gw -> case Toml.parse (Toml.encode gatewayTableCodec (Just gw)) of
        Left _     -> []
        Right toml -> gatewayLeafPaths toml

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

decodeSecurityFields :: Text -> Either Text SecurityConfig
decodeSecurityFields contents = case Toml.parse contents of
  Left err     -> Left (Toml.unTomlParseError err)
  Right toml   -> case Toml.runTomlCodec securityConfigCodec
                       (translateRetiredMode toml) of
    Success cfg  -> Right cfg
    Failure errs -> Left (Toml.prettyTomlDecodeErrors errs)

translateRetiredMode :: Toml.TOML -> Toml.TOML
translateRetiredMode toml = case Toml.runTomlCodec legacyUntrustedExecCodec toml of
  Success Nothing -> toml
  Failure _       -> toml
  Success (Just Nothing) -> toml
  Success (Just (Just mode)) ->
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

allowLocalhostCodec :: Toml.TomlCodec Bool
allowLocalhostCodec = Toml.bool "allow_localhost"

legacyUntrustedExecCodec :: Toml.TomlCodec (Maybe (Maybe Text))
legacyUntrustedExecCodec =
  Toml.dioptional (Toml.table (Toml.dioptional (Toml.text "mode")) "untrusted_execution")

warnUndecodable :: FilePath -> Text -> IO ()
warnUndecodable cfgPath err =
  say ("[seal] WARNING: " <> T.pack cfgPath <> " carries security settings that could "
        <> "not be read, so nothing was moved or removed:\n  " <> err
        <> "\n  Fix the value, or move the table to ~/.seal/security.toml by hand. "
        <> "The gateway uses its defaults until then.")

warnUndecodableGateway :: FilePath -> IO ()
warnUndecodableGateway cfgPath =
  say ("[seal] WARNING: " <> T.pack cfgPath <> " has a [gateway] table whose values could "
        <> "not all be read (every gateway key is optional, so a quoted number or an "
        <> "unexpected spelling reads as absent). Nothing was moved or removed.\n"
        <> "  Fix the value, or move the table to ~/.seal/security.toml by hand. "
        <> "The gateway uses its defaults until then.")

cleanConfigToml :: FilePath -> IO ()
cleanConfigToml cfgPath = do
  eCfg <- loadRuntimeConfig cfgPath
  case eCfg of
    Right cfg -> saveRuntimeConfig cfgPath cfg
    Left _    -> pure ()

tryWriteSecurityConfig :: FilePath -> SecurityConfig -> IO (Either Text ())
tryWriteSecurityConfig path cfg = do
  result <- try @SomeException (saveSecurityConfig path cfg PreserveCredentials)
  pure $ case result of
    Left err         -> Left (T.pack (show err))
    Right (Left err) -> Left err
    Right (Right ()) -> Right ()

warnWriteFailed :: FilePath -> Text -> IO ()
warnWriteFailed secPath err =
  say ("[seal] WARNING: could not write " <> T.pack secPath <> " — " <> err
        <> "\n  Your settings are still in config.toml and nothing was removed. "
        <> "Boot continues on defaults; the next boot retries. "
        <> "Fix permissions at ~/.seal/ and restart.")

say :: Text -> IO ()
say = hPutStrLn stderr . T.unpack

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
  secRaw <- readIfPresent secPath
  cfgRaw <- readIfPresent cfgPath
  case pickSource secPath cfgPath secRaw cfgRaw of
    Nothing -> pure ()
    Just (sourcePath, raw) -> case retiredMode raw of
      Nothing -> pure ()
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

pickSource :: FilePath -> FilePath -> Maybe Text -> Maybe Text -> Maybe (FilePath, Text)
pickSource secPath cfgPath secRaw cfgRaw =
  case secRaw of
    Just raw | hasRetiredMode raw -> Just (secPath, raw)
    _ -> case cfgRaw of
      Just raw | hasRetiredMode raw -> Just (cfgPath, raw)
      _                             -> Nothing
  where
    hasRetiredMode raw = case retiredMode raw of
      Just _  -> True
      Nothing -> False

retiredMode :: Text -> Maybe Text
retiredMode raw = case Toml.parse raw of
  Left _     -> Nothing
  Right toml -> case Toml.runTomlCodec retiredModeCodec (expandDotted toml) of
    Success (Just (Just m)) -> Just m
    _                       -> Nothing
  where
    expandDotted = expandDottedKeys

retiredModeCodec :: Toml.TomlCodec (Maybe (Maybe Text))
retiredModeCodec =
  Toml.dioptional (Toml.table (Toml.dioptional (Toml.text "mode")) "untrusted_execution")

completeRemoteBlock :: Text -> Maybe MachineFileConfig
completeRemoteBlock raw = case Toml.parse raw of
  Left _     -> Nothing
  Right toml -> case Toml.runTomlCodec remoteBlockCodec (expandDottedKeys toml) of
    Success (Just (Just block))
      | Just _ <- mfcHost block
      , Just _ <- mfcUser block
      , Just _ <- mfcWorkspace block -> Just block
    _ -> Nothing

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
      <*> pure Nothing                             .= mfcKey
      <*> pure Nothing                             .= mfcAuth
      <*> pure Nothing                             .= mfcOs
      <*> Toml.dioptional (Toml.text "workspace")  .= mfcWorkspace

writeMigratedMachine :: SealPaths -> MachineFileConfig -> IO Bool
writeMigratedMachine paths block = do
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

stripRetiredSection :: FilePath -> FilePath -> IO ()
stripRetiredSection sourcePath secPath = do
  raw <- TIO.readFile sourcePath
  case Toml.parse raw of
    Left _ -> pure ()
    Right toml -> do
      let withoutBlock = dropSection toml
          flag = retiredMode raw == Just "remote"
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
          let rewritten = setAllowLocalhost allowed marker withoutBlock
          outcome <- try @SomeException
            (writeSecretFile secPath
               (Toml.prettyOptions Toml.defaultOptions rewritten))
          case outcome of
            Right () -> pure ()
            Left err -> warnStripFailed secPath (T.pack (show err))
        else do
          loaded <- loadSecurityConfig secPath
          case loaded of
            Left _ -> pure ()
            Right sec -> do
              written <- saveSecurityConfig secPath
                           (sec { scUntrustedExec =
                                    Just (UntrustedExecFileConfig allowed marker) })
                           PreserveCredentials
              case written of
                Left err -> warnStripFailed secPath err
                Right () -> pure ()

recordedChoice :: FilePath -> IO (Maybe UntrustedExecFileConfig)
recordedChoice secPath = do
  loaded <- loadSecurityConfig secPath
  pure $ case loaded of
    Right sec -> scUntrustedExec sec
    Left _    -> Nothing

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
