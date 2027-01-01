{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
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

newtype MachineName = MachineName Text
  deriving stock (Eq, Ord, Show)

localMachineName :: MachineName
localMachineName = MachineName "local"

machineNameText :: MachineName -> Text
machineNameText (MachineName t) = t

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
    isBad c = isControl c || not (isAscii c) || not (ok c)
    ok c = isAlphaNum c || c == '-' || c == '_' || c == '.'

data MachinesConfig = MachinesConfig
  { mcDefault  :: !(Maybe Text)
  , mcMachines :: !(Map Text MachineFileConfig)
  } deriving stock (Eq, Show)

defaultMachinesConfig :: MachinesConfig
defaultMachinesConfig = MachinesConfig Nothing Map.empty

data MachineFileConfig = MachineFileConfig
  { mfcHost      :: Maybe Text
  , mfcUser      :: Maybe Text
  , mfcPort      :: Maybe Int
  , mfcIdentity  :: Maybe FilePath
  , mfcKey       :: Maybe FilePath
  , mfcAuth      :: Maybe Text
  , mfcOs        :: Maybe Text
  , mfcWorkspace :: Maybe Text
  } deriving stock (Eq, Show)

newtype MachinesConfigError
  = MceParse Text
  deriving stock (Eq, Show)

decodeMachinesConfig :: Text -> Either MachinesConfigError MachinesConfig
decodeMachinesConfig input =
  case Toml.parse input of
    Left err -> Left (MceParse (T.pack (show err)))
    Right toml ->
      case Toml.runTomlCodec machinesConfigCodec (normalizeMachinesTable toml) of
        Failure errs -> Left (MceParse (T.pack (show errs)))
        Success cfg  -> Right cfg

normalizeMachinesTable :: Toml.TOML -> Toml.TOML
normalizeMachinesTable t =
  t { Toml.tomlTables = HashMap.adjust explicitNode "machines" (Toml.tomlTables t) }
  where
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

data Selectable
  = SelLocal
  | SelMachine !MachineName
  deriving stock (Eq, Show)

data MachineTarget
  = MtLocal
  | MtSsh !SshConfig
  deriving stock (Eq, Show)

data MissingField
  = MissingHost
  | MissingUser
  | MissingWorkspace
  deriving stock (Eq, Show)

data RejectReason
  = RrMissingField !MissingField
  | RrLoopbackHost !Text
  | RrInvalidHost !Text
  | RrInvalidWorkspace !Text
  | RrInvalidPort
  | RrReservedName
  | RrInvalidName !Text
  | RrKeyUnusable !Text !Text
  | RrKeyMissing !Text
  | RrKeyNotAFile !Text
  | RrKeyNotAKey !Text
  | RrKeyUnreadable !Text
  | RrUnknownAuth !Text
  deriving stock (Eq, Show)

data MachineRegistry = MachineRegistry
  { regMachines :: !(Map MachineName MachineTarget)
  , regRejected :: !(Map MachineName RejectReason)
  , regDefault  :: !(Maybe MachineName)
  , regWarnings :: ![Text]
  } deriving stock (Eq, Show)

reachedMachines :: MachinesConfig -> MachineRegistry -> [MachineName]
reachedMachines cfg reg =
  [ nm
  | (nm, MtSsh _) <- Map.toList (regMachines reg)
  , Just mfc <- [Map.lookup (machineNameText nm) (mcMachines cfg)]
  , isJust (mfcOs mfc)
  ]

resolveMachines
  :: Bool
  -> SealPaths
  -> MachinesConfig
  -> MachineRegistry
resolveMachines allowLocalhost paths cfg =
  let (machines, rejected) = foldl' step (Map.empty, Map.empty)
                               (Map.toList (mcMachines cfg))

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

      identityWarnings = concatMap legacyWarning (Map.toList (mcMachines cfg))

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

resolveMachine :: SealPaths -> MachineName -> MachineFileConfig -> Either RejectReason MachineTarget
resolveMachine paths _name mfc =
  case mfcHost mfc of
    Nothing -> Left (RrMissingField MissingHost)
    Just hostText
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
    (Nothing, Just legacy) ->
      case normalizeKeyPath legacy of
        Left why       -> Left (RrKeyUnusable "identity" why)
        Right absolute -> Right (MkSupplied absolute Nothing)
    (Just raw, _)
      | isBlankKey raw ->
          Right (MkGenerated (generatedKeyPath paths name) (machinePassphraseVaultKey name))
      | otherwise ->
          case normalizeKeyPath raw of
            Left why       -> Left (RrKeyUnusable "key" why)
            Right absolute -> Right (MkSupplied absolute Nothing)

generatedKeyPath :: SealPaths -> MachineName -> FilePath
generatedKeyPath paths name =
  machineKeysDir paths </> T.unpack (machineNameText name)

machinePassphraseVaultKey :: MachineName -> Text
machinePassphraseVaultKey name = "machine-key-passphrase:" <> machineNameText name

machinePasswordVaultKey :: MachineName -> Text
machinePasswordVaultKey name = "machine-password:" <> machineNameText name

secretVaultKey :: MachineName -> MachineKey -> Maybe Text
secretVaultKey name = \case
  MkNone                  -> Nothing
  MkPassword vk           -> Just vk
  MkGenerated _ vk        -> Just vk
  MkSupplied  _ (Just vk) -> Just vk
  MkSupplied  _ Nothing   -> Just (machinePassphraseVaultKey name)

pendingMachineKeyDir :: SealPaths -> FilePath
pendingMachineKeyDir paths = machineKeysDir paths </> ".pending"

pendingMachineKeyPath :: SealPaths -> Text -> FilePath
pendingMachineKeyPath paths token =
  pendingMachineKeyDir paths </> T.unpack token

pendingPassphraseVaultKey :: Text -> Text
pendingPassphraseVaultKey token = "machine-pending-key-passphrase:" <> token

pendingOldPassVaultKey :: Text -> Text
pendingOldPassVaultKey token = "machine-pending-oldpass:" <> token

isValidPendingToken :: Text -> Bool
isValidPendingToken t =
  T.length t == 32 && T.all isHexLower t
  where
    isHexLower c = isDigit c || (c >= 'a' && c <= 'f')

isBlankKey :: FilePath -> Bool
isBlankKey = T.null . T.strip . T.pack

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
    isIpv4Loopback t =
      case T.splitOn "." t of
        ("127" : rest) -> not (null rest) && all isOctet rest
        _              -> False
    isOctet o = not (T.null o) && T.all isDigit o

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

saveMachinesConfig :: SealPaths -> MachinesConfig -> IO (Either Text ())
saveMachinesConfig paths cfg = do
  let path = machinesFilePath paths
      rendered = Toml.encode machinesConfigCodec cfg
  outcome <- try (writeSecretFile path rendered) :: IO (Either IOException ())
  pure $ case outcome of
    Left err -> Left (T.pack path <> ": could not write: " <> T.pack (show err))
    Right () -> Right ()

resolveRegistryForSecurity
  :: SealPaths -> SecurityConfig -> IO (Either Text MachineRegistry)
resolveRegistryForSecurity paths secCfg =
  resolveMachinesForBoot paths (allowLocalhostFromSecurity secCfg)

resolveMachinesForBoot :: SealPaths -> Bool -> IO (Either Text MachineRegistry)
resolveMachinesForBoot paths allowLocalhost = do
  loaded <- loadMachinesConfig paths
  pure $ case loaded of
    Left err  -> Left err
    Right cfg -> Right (resolveMachines allowLocalhost paths cfg)
