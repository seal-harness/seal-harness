{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Config.Security
  ( SecurityConfig (..)
  , UntrustedExecFileConfig (..)
  , AccessControlFileConfig (..)
  , CredentialFileConfig (..)
  , accessControlCodec
  , credentialCodec
  , normalizeAccessControlTable
  , expandDottedKeys
  , fixNode
  , hasLegacyLayout
  , readLegacyCredentials
  , tomlKeyPaths
  , WriteMode (..)
  , ModeRaise
  , raiseMode
  , restoreMode
  , updateAccessControlSection
  , VaultKeyFields (..)
  , updateVaultKeySection
  , LocalExecutionRefusal (..)
  , updateAllowLocalhostSection
  , clearAccessControlSection
  , gatewayConfigFromSecurity
  , writeSecretFile
  , openUniqueTemp
  , securityWriteLock
  , defaultSecurityConfig
  , securityConfigCodec
  , loadSecurityConfig
  , decodeSecurityConfig
  , saveSecurityConfig
  , updateSecurityConfig
  , untrustedExecConfigFromSecurity
  , allowLocalhostFromSecurity
  ) where

import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Exception (IOException, bracketOnError, try)
import Control.Monad (void)
import Data.ByteString qualified as BS
import Data.HashMap.Strict qualified as HashMap
import Data.Functor ((<&>))
import Data.List.NonEmpty qualified as NonEmpty
import Data.Maybe (fromMaybe, isNothing)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.IO qualified as TIO
import System.Directory (doesFileExist, removeFile, renameFile)
import System.FilePath (takeDirectory, takeFileName)
import System.IO (Handle, hClose, openBinaryTempFile)
import System.IO.Unsafe (unsafePerformIO)
import System.Posix.Files (setFileMode)
import System.Posix.IO
  ( OpenFileFlags (creat, nofollow, trunc), OpenMode (WriteOnly), closeFd
  , defaultFileFlags, fdToHandle, openFd )
import Validation (Validation (..))

import Toml ((.=))
import Toml qualified

import Seal.Gateway.Config
  ( GatewayConfig, PartialGatewayConfig, defaultGatewayConfig, gatewayTableCodec
  , withGatewayDefaults )
import Seal.Tools.Exec.Untrusted (UntrustedExecConfig (..))

data SecurityConfig = SecurityConfig
  { scVaultPath :: Maybe Text
  , scVaultRecipient :: Maybe Text
  , scVaultIdentity :: Maybe Text
  , scVaultUnlock :: Maybe Text
  , scVaultKeyType :: Maybe Text
  , scUntrustedExec :: Maybe UntrustedExecFileConfig
  , scAccessControl :: Maybe AccessControlFileConfig
  , scGateway :: Maybe PartialGatewayConfig
  } deriving stock (Eq, Show)

data UntrustedExecFileConfig = UntrustedExecFileConfig
  { uefcAllowLocalhost         :: !Bool
  , uefcLocalExecutionRecorded :: !Bool
  } deriving stock (Eq, Show)

data AccessControlFileConfig = AccessControlFileConfig
  { acfcMode        :: Maybe Text
  , acfcOrigin      :: Maybe Text
  , acfcRpId        :: Maybe Text
  } deriving stock (Eq, Show)

data CredentialFileConfig = CredentialFileConfig
  { cfcPublicKey :: Text
  , cfcSignCount :: Int
  , cfcLabel     :: Text
  , cfcCreatedAt :: Text
  , cfcRpId      :: Text
  , cfcAddedVia  :: Maybe Text
  } deriving stock (Eq, Show)

accessControlCodec :: Toml.TomlCodec AccessControlFileConfig
accessControlCodec = AccessControlFileConfig
  <$> Toml.dioptional (Toml.text "mode") .= acfcMode
  <*> Toml.dioptional (Toml.text "origin") .= acfcOrigin
  <*> Toml.dioptional (Toml.text "rp_id") .= acfcRpId

credentialCodec :: Toml.TomlCodec CredentialFileConfig
credentialCodec = CredentialFileConfig
  <$> Toml.text "public_key" .= cfcPublicKey
  <*> Toml.int "sign_count" .= cfcSignCount
  <*> Toml.text "label" .= cfcLabel
  <*> Toml.text "created_at" .= cfcCreatedAt
  <*> Toml.text "rp_id" .= cfcRpId
  <*> Toml.dioptional (Toml.text "added_via") .= cfcAddedVia

tomlKeyPaths :: Toml.TOML -> [[Toml.Piece]]
tomlKeyPaths = go []
  where
    go prefix toml =
         [ prefix <> keyPieces key
         | key <- HashMap.keys (Toml.tomlPairs toml) ]
      <> concatMap nodePaths (HashMap.elems (Toml.tomlTables toml))

    nodePaths tree = case tree of
      Toml.Branch pref mValue children ->
           maybe [] (go (keyPieces pref)) mValue
        <> concatMap nodePaths (HashMap.elems children)
      Toml.Leaf pref value -> go (keyPieces pref) value

keyPieces :: Toml.Key -> [Toml.Piece]
keyPieces = NonEmpty.toList . Toml.unKey

expandDottedKeys :: Toml.TOML -> Toml.TOML
expandDottedKeys toml = foldl' insert base dottedPaths
  where
    pairs       = HashMap.toList (Toml.tomlPairs toml)
    dottedPaths = [(keyPieces key, value) | (key, value) <- pairs, isDotted key]
    base = toml
      { Toml.tomlPairs  = HashMap.fromList
          [(key, value) | (key, value) <- pairs, not (isDotted key)]
      , Toml.tomlTables = fmap expandNode (Toml.tomlTables toml)
      }
    insert acc (pieces, value) = insertDotted pieces value acc
    isDotted key = case keyPieces key of
      _ : _ : _ -> True
      _         -> False

    expandNode node = case node of
      Toml.Branch pref mValue children ->
        Toml.Branch pref (fmap expandDottedKeys mValue) (fmap expandNode children)
      Toml.Leaf pref value -> Toml.Leaf pref (expandDottedKeys value)

    insertDotted [] _ target = target
    insertDotted (piece : rest) value target = case rest of
      [] -> target { Toml.tomlPairs = HashMap.insert (piece Toml.:|| []) value
                                            (Toml.tomlPairs target) }
      _  -> target
        { Toml.tomlTables = HashMap.insert piece
            (Toml.Leaf (piece Toml.:|| []) (insertDotted rest value (nodeValue existing)))
            (Toml.tomlTables target) }
      where
        existing = HashMap.lookupDefault (Toml.Leaf (piece Toml.:|| []) mempty) piece
                     (Toml.tomlTables target)

    nodeValue node = case node of
      Toml.Leaf _ value -> value
      Toml.Branch _ mValue children ->
        maybe mempty (\value -> value { Toml.tomlTables = children }) mValue

normalizeSecurityToml :: Toml.TOML -> Toml.TOML
normalizeSecurityToml = normalizeAccessControlTable . expandDottedKeys

newtype LegacyAccessControlFileConfig = LegacyAccessControlFileConfig
  { lacfcCredentials :: Map Text CredentialFileConfig
  } deriving stock (Eq, Show)

legacyAccessControlCodec :: Toml.TomlCodec LegacyAccessControlFileConfig
legacyAccessControlCodec = LegacyAccessControlFileConfig
  <$> Toml.tableMap Toml._KeyText (Toml.table credentialCodec) "credentials"
        .= lacfcCredentials

-- | Read the credential tables that still live in a pre-split @security.toml@.
--
-- An absent section is an empty map, not an error: that is the idempotent case.
-- A document that does not parse is an error, because the caller is about to
-- rewrite it and must not do so on a guess.
readLegacyCredentials :: Text -> Either Text (Map Text CredentialFileConfig)
readLegacyCredentials raw = case Toml.parse raw of
  Left err -> Left (Toml.unTomlParseError err)
  Right toml -> case Toml.runTomlCodec legacySectionCodec
                     (normalizeSecurityToml toml) of
    Success Nothing          -> Right Map.empty
    Success (Just section)   -> Right (lacfcCredentials section)
    Failure errs             -> Left (Toml.prettyTomlDecodeErrors errs)

legacySectionCodec :: Toml.TomlCodec (Maybe LegacyAccessControlFileConfig)
legacySectionCodec = Toml.dioptional (Toml.table legacyAccessControlCodec "access_control")

hasLegacyLayout :: Text -> Bool
hasLegacyLayout raw = case Toml.parse raw of
  Left _     -> False
  Right toml -> any isCredentialPath (tomlKeyPaths toml)
  where
    isCredentialPath (p1 : p2 : _) = p1 == "access_control" && p2 == "credentials"
    isCredentialPath _             = False

normalizeAccessControlTable :: Toml.TOML -> Toml.TOML
normalizeAccessControlTable t =
  t { Toml.tomlTables = HashMap.adjust fixAccessControl "access_control" (Toml.tomlTables t) }
  where
    fixAccessControl tree = fixChildIn "credentials" (fixNode "access_control" tree)

    fixChildIn child tree = case tree of
      Toml.Branch pref mv children ->
        Toml.Branch pref mv (HashMap.adjust (fixNode child) child children)
      Toml.Leaf pref v ->
        Toml.Leaf pref v { Toml.tomlTables =
                             HashMap.adjust (fixNode child) child (Toml.tomlTables v) }

fixNode :: Toml.Piece -> Toml.PrefixTree Toml.TOML -> Toml.PrefixTree Toml.TOML
fixNode root tree = case tree of
  Toml.Branch pref Nothing children ->
    Toml.Leaf pref (mempty { Toml.tomlTables = children })
  Toml.Branch _ (Just _) _ -> tree
  Toml.Leaf (_ Toml.:|| []) _ -> tree
  Toml.Leaf (_ Toml.:|| (p : ps)) v ->
    Toml.Leaf (root Toml.:|| [])
      (mempty { Toml.tomlTables = Toml.single (p Toml.:|| ps) v })

defaultSecurityConfig :: SecurityConfig
defaultSecurityConfig = SecurityConfig
  { scVaultPath      = Nothing
  , scVaultRecipient = Nothing
  , scVaultIdentity  = Nothing
  , scVaultUnlock    = Nothing
  , scVaultKeyType   = Nothing
  , scUntrustedExec  = Nothing
  , scAccessControl  = Nothing
  , scGateway        = Nothing
  }

securityConfigCodec :: Toml.TomlCodec SecurityConfig
securityConfigCodec = SecurityConfig
  <$> Toml.dioptional (Toml.text "vault_path")     .= scVaultPath
  <*> Toml.dioptional (Toml.text "vault_recipient") .= scVaultRecipient
  <*> Toml.dioptional (Toml.text "vault_identity")  .= scVaultIdentity
  <*> Toml.dioptional (Toml.text "vault_unlock")    .= scVaultUnlock
  <*> Toml.dioptional (Toml.text "vault_key_type")  .= scVaultKeyType
  <*> Toml.dioptional (Toml.table untrustedExecConfigCodec "untrusted_execution") .= scUntrustedExec
  <*> Toml.dioptional (Toml.table accessControlCodec "access_control")
        .= scAccessControl
  <*> gatewayTableCodec .= scGateway

untrustedExecConfigCodec :: Toml.TomlCodec UntrustedExecFileConfig
untrustedExecConfigCodec =
  (\allow recorded -> UntrustedExecFileConfig allow (fromMaybe False recorded))
    <$> (Toml.bool "allow_localhost" .= uefcAllowLocalhost)
    <*> (Toml.dioptional (Toml.bool "local_execution_recorded")
           .= recordMarker)
  where
    -- The marker is written ONLY when it is set: absence means "not recorded",
    -- so a rewrite of an operator's document must not gain a line saying so.
    recordMarker mfc = if uefcLocalExecutionRecorded mfc then Just True else Nothing

loadSecurityConfig :: FilePath -> IO (Either Text SecurityConfig)
loadSecurityConfig path = do
  exists <- doesFileExist path
  if not exists
    then pure (Right defaultSecurityConfig)
    else TIO.readFile path <&> decodeSecurityConfig

decodeSecurityConfig :: Text -> Either Text SecurityConfig
decodeSecurityConfig contents = case Toml.parse contents of
  Left err   -> Left (Toml.unTomlParseError err)
  Right toml -> case Toml.runTomlCodec securityConfigCodec
                     (normalizeSecurityToml toml) of
    Failure errs -> Left (Toml.prettyTomlDecodeErrors errs)
    Success cfg
      | sectionPresent "untrusted_execution" toml && isNothing (scUntrustedExec cfg) ->
          Left (T.unlines
            [ "the [untrusted_execution] section is present but does not decode."
            , "It now carries allow_localhost = true | false, and nothing else:"
            , "  [untrusted_execution]"
            , "  allow_localhost = false"
            , "A section that still holds the retired mode = \"remote\" key is a"
            , "leftover from a failed migration. Refusing to boot rather than"
            , "assuming the default, because the default permits local execution."
            ])
      | otherwise -> Right cfg

sectionPresent :: Text -> Toml.TOML -> Bool
sectionPresent name toml =
  hasAKey || hasANode
  where
    hasAKey = any startsWithName (tomlKeyPaths toml)
    startsWithName pieces = case map Toml.unPiece pieces of
      (p : _) -> p == name
      []      -> False
    hasANode = HashMap.member (Toml.Piece name) (Toml.tomlTables toml)

data WriteMode = PreserveCredentials | DropCredentials
  deriving stock (Eq, Show)

saveSecurityConfig :: FilePath -> SecurityConfig -> WriteMode -> IO (Either Text ())
saveSecurityConfig path cfg mode = do
  refusal <- legacyCredentialRefusal path mode
  case refusal of
    Just err -> pure (Left err)
    Nothing  -> do
      let encoded = Toml.encode securityConfigCodec cfg
      outcome <- try (writeAtomicText path encoded) :: IO (Either IOException ())
      pure $ case outcome of
        Left err -> Left ("could not write " <> T.pack path <> ": "
                            <> T.pack (show err))
        Right () -> Right ()

openUniqueTemp :: FilePath -> IO (FilePath, Handle)
openUniqueTemp path =
  openBinaryTempFile (takeDirectory path) (takeFileName path <> ".tmp")

writeAtomicText :: FilePath -> Text -> IO ()
writeAtomicText path contents =
  bracketOnError (openUniqueTemp path) cleanup $ \(tmp, h) -> do
    BS.hPutStr h (TE.encodeUtf8 contents)
    hClose h
    setFileMode tmp 0o600
    renameFile tmp path
  where
    cleanup (tmp, h) = do
      ignoreIO (hClose h)
      ignoreIO (removeFile tmp)
    ignoreIO action = void (try action :: IO (Either IOException ()))

legacyCredentialRefusal :: FilePath -> WriteMode -> IO (Maybe Text)
legacyCredentialRefusal _    DropCredentials   = pure Nothing
legacyCredentialRefusal path PreserveCredentials = do
  exists <- doesFileExist path
  if not exists
    then pure Nothing
    else do
      raw <- TIO.readFile path
      pure $ if hasLegacyLayout raw
        then Just ("refusing to rewrite " <> T.pack path <> ": it still holds the "
                    <> "pre-split [access_control.credentials] tables. Run "
                    <> "`seal access-control migrate-credentials` first.")
        else Nothing

writeSecretFile :: FilePath -> Text -> IO ()
writeSecretFile path contents =
  bracketOnError
    (openFd path WriteOnly defaultFileFlags
       { trunc = True, creat = Just 0o600, nofollow = True })
    closeFd
                 (\fd -> do
                     h <- fdToHandle fd
                     TIO.hPutStr h contents
                     hClose h
                     setFileMode path 0o600)

-- | Process-wide lock serializing security config writes (design V7).
--
-- Exported because the credential store shares it: a credential write and a
-- @security.toml@ write must not interleave (an enrollment raises the mode and
-- writes a credential as one operation — design §6.1). It is
-- /non-reentrant/: a caller that already holds it must use the unlocked
-- primitives, never a writer that takes it. 'Seal.Config.Credentials'\\'s
-- writers take it; nothing else may call them from inside it.
{-# NOINLINE securityWriteLock #-}
securityWriteLock :: MVar ()
securityWriteLock = unsafePerformIO (newMVar ())

-- | Load the security config at @path@, apply @f@, save. Propagates any load
-- error as @Left Text@ without writing. This is the admin/boot path (e.g.
-- @\/vault setup@); it is NEVER called by an opcode or the HTTP Gateway
-- (those operate on 'RuntimeConfig' and physically cannot reach
-- 'SecurityConfig' — design §4 E). Serialized behind 'securityWriteLock'
-- to prevent lost-update races (design V7).
updateSecurityConfig :: FilePath -> (SecurityConfig -> SecurityConfig) -> IO (Either Text ())
updateSecurityConfig path f = withMVar securityWriteLock $ \_ -> do
  result <- loadSecurityConfig path
  case result of
    Left err  -> pure (Left err)
    Right cfg -> saveSecurityConfig path (f cfg) PreserveCredentials

updateAccessControlSection
  :: FilePath
  -> (AccessControlFileConfig -> AccessControlFileConfig)
  -> IO (Either Text AccessControlFileConfig)
updateAccessControlSection path f = withMVar securityWriteLock $ \_ -> do
  loaded <- loadSecurityConfig path
  case loaded of
    Left err -> pure (Left err)
    Right cfg -> do
      let updated = f (fromMaybe emptyAccessControl (scAccessControl cfg))
          newCfg = cfg { scAccessControl = Just updated }
          encoded = Toml.encode securityConfigCodec newCfg
      case reDecode encoded of
        Just roundTripped
          | scAccessControl roundTripped == Just updated
          , scGateway       roundTripped == scGateway cfg ->
              fmap (>> Right updated)
                (saveSecurityConfig path newCfg PreserveCredentials)
        _ -> pure (Left "refusing to write security.toml: the encoded document does not round-trip the new [access_control] section")
  where
    reDecode encoded = case Toml.parse encoded of
      Left _     -> Nothing
      Right toml -> case Toml.runTomlCodec securityConfigCodec toml of
        Success c -> Just c
        Failure _ -> Nothing

data VaultKeyFields = VaultKeyFields
  { vkfRecipient :: !Text
  , vkfIdentity  :: !FilePath
  , vkfKeyType   :: !Text
  } deriving stock (Eq, Show)

updateVaultKeySection
  :: FilePath
  -> (SecurityConfig -> Either e VaultKeyFields)
  -> IO (Either Text (Either e VaultKeyFields))
updateVaultKeySection path f = withMVar securityWriteLock $ \_ -> do
  loaded <- loadSecurityConfig path
  case loaded of
    Left err -> pure (Left err)
    Right cfg -> case f cfg of
      Left rejection -> pure (Right (Left rejection))
      Right fields -> do
        let newCfg = cfg
              { scVaultRecipient = Just (vkfRecipient fields)
              , scVaultIdentity  = Just (T.pack (vkfIdentity fields))
              , scVaultKeyType   = Just (vkfKeyType fields)
              }
            encoded = Toml.encode securityConfigCodec newCfg
        case reDecode encoded of
          Just roundTripped
            | scVaultRecipient roundTripped == scVaultRecipient newCfg
            , scVaultIdentity  roundTripped == scVaultIdentity newCfg
            , scVaultKeyType   roundTripped == scVaultKeyType newCfg
            , scAccessControl  roundTripped == scAccessControl cfg
            , scUntrustedExec  roundTripped == scUntrustedExec cfg
            , scGateway        roundTripped == scGateway cfg
            , scVaultPath      roundTripped == scVaultPath cfg
            , scVaultUnlock    roundTripped == scVaultUnlock cfg ->
                fmap (>> Right (Right fields))
                  (saveSecurityConfig path newCfg PreserveCredentials)
          _ -> pure (Left "refusing to write security.toml: the encoded document does not round-trip the new vault key fields")
  where
    reDecode encoded = case Toml.parse encoded of
      Left _     -> Nothing
      Right toml -> case Toml.runTomlCodec securityConfigCodec toml of
        Success c -> Just c
        Failure _ -> Nothing

data LocalExecutionRefusal
  = LocalExecutionRecorded
  deriving stock (Eq, Show)

updateAllowLocalhostSection
  :: FilePath
  -> (SecurityConfig -> Either LocalExecutionRefusal Bool)
  -> IO (Either Text (Either LocalExecutionRefusal Bool))
updateAllowLocalhostSection path f = withMVar securityWriteLock $ \_ -> do
  loaded <- loadSecurityConfig path
  case loaded of
    Left err -> pure (Left err)
    Right cfg -> case f cfg of
      Left refusal -> pure (Right (Left refusal))
      Right allow -> do
        let wanted = UntrustedExecFileConfig allow True
            newCfg = cfg { scUntrustedExec = Just wanted }
            encoded = Toml.encode securityConfigCodec newCfg
        case reDecode encoded of
          Just roundTripped
            | scUntrustedExec roundTripped == Just wanted
            , scAccessControl roundTripped == scAccessControl cfg
            , scGateway       roundTripped == scGateway cfg
            , scVaultPath     roundTripped == scVaultPath cfg
            , scVaultUnlock   roundTripped == scVaultUnlock cfg
            , scVaultRecipient roundTripped == scVaultRecipient cfg
            , scVaultIdentity roundTripped == scVaultIdentity cfg
            , scVaultKeyType  roundTripped == scVaultKeyType cfg ->
                fmap (>> Right (Right allow))
                  (saveSecurityConfig path newCfg PreserveCredentials)
          _ -> pure (Left "refusing to write security.toml: the encoded document does not round-trip the local-execution record")
  where
    reDecode encoded = case Toml.parse encoded of
      Left _     -> Nothing
      Right toml -> case Toml.runTomlCodec securityConfigCodec toml of
        Success c -> Just c
        Failure _ -> Nothing

clearAccessControlSection :: FilePath -> WriteMode -> IO (Either Text ())
clearAccessControlSection path mode = withMVar securityWriteLock $ \_ -> do
  loaded <- loadSecurityConfig path
  case loaded of
    Left err  -> pure (Left err)
    Right cfg -> saveSecurityConfig path (cfg { scAccessControl = Nothing }) mode

gatewayConfigFromSecurity :: SecurityConfig -> GatewayConfig
gatewayConfigFromSecurity cfg =
  maybe defaultGatewayConfig withGatewayDefaults (scGateway cfg)

-- | The section a first write starts from when the file has none.
--
-- 'acfcMode' is deliberately 'Nothing', not @Just \"none\"@. Any write to a
-- section-less file would otherwise record an /implicit/ waiver, and invariant
-- 1 says absence never means off: an open gateway has to be written out by a
-- human. With 'Nothing', the write leaves the mode unstated, and boot resolves
-- it from whether credentials exist — @passkey@ if they do, @unconfigured@ if
-- they do not.
emptyAccessControl :: AccessControlFileConfig
emptyAccessControl = AccessControlFileConfig
  { acfcMode = Nothing
  , acfcOrigin = Nothing
  , acfcRpId = Nothing
  }

untrustedExecConfigFromSecurity :: SecurityConfig -> UntrustedExecConfig
untrustedExecConfigFromSecurity cfg =
  UntrustedExecConfig
    { uecAllowLocalhost = maybe True uefcAllowLocalhost (scUntrustedExec cfg)
    }

allowLocalhostFromSecurity :: SecurityConfig -> Bool
allowLocalhostFromSecurity = uecAllowLocalhost . untrustedExecConfigFromSecurity

data ModeRaise
  = AlreadyRaised
  | RaisedFrom !(Maybe Text)
  deriving stock (Eq, Show)

raiseMode :: FilePath -> IO (Either Text ModeRaise)
raiseMode path = do
  loaded <- loadSecurityConfig path
  case loaded of
    Left err  -> pure (Left err)
    Right cfg -> do
      let section = fromMaybe emptyAccessControl (scAccessControl cfg)
      case acfcMode section of
        Just "passkey" -> pure (Right AlreadyRaised)
        previous -> do
          written <- saveSecurityConfig path
                       (cfg { scAccessControl = Just (section { acfcMode = Just "passkey" }) })
                       PreserveCredentials
          pure (RaisedFrom previous <$ written)

restoreMode :: FilePath -> ModeRaise -> IO (Either Text ())
restoreMode _ AlreadyRaised = pure (Right ())
restoreMode path (RaisedFrom previous) = do
  loaded <- loadSecurityConfig path
  case loaded of
    Left err  -> pure (Left err)
    Right cfg -> case scAccessControl cfg >>= acfcMode of
      Just "passkey" ->
        saveSecurityConfig path
          (cfg { scAccessControl =
                   fmap (\section -> section { acfcMode = previous }) (scAccessControl cfg) })
          PreserveCredentials
      _ -> pure (Right ())
