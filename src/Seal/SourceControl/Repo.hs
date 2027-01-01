{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# OPTIONS_GHC -Wno-partial-fields #-}
module Seal.SourceControl.Repo
  ( VcsKind (..)
  , RepoCredential (..)
  , SourceRepo (..)
  , RepoRegistry (..)
  , RepoId (..)
  , mkRepoId
  , repoIdText
  , isValidRepoId
  , repoCodec
  , repoRegistryCodec
  , normalizeReposTable
  , normalizeRepoUrl
  , lookupRepoByUrl
  , parseRepoHost
  , hostAllowed
  , urlShapeValid
  , githubHosts
  , repoCredentialKindText
  , parseCredentialKind
  , vcsKindText
  , parseVcsKind
  ) where

import Control.Applicative ((<|>), empty)
import Control.Monad (void)
import Control.Monad.State (modify)
import Data.Aeson
  ( FromJSON (..), ToJSON (..), Value, object, withObject, (.:), (.:?) )
import Data.Aeson qualified as Aeson ((.=))
import Data.Aeson.Types (Parser)
import Data.Bifunctor (first)
import Data.HashMap.Strict qualified as HashMap
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Validation (Validation (..))

import Toml ((.=))
import Toml qualified
import Toml.Codec.BiMap (BiMap (..), TomlBiMap, TomlBiMapError (..))
import Toml.Codec.Error (TomlDecodeError (..))
import Toml.Codec.Types (Codec (..), TomlCodec, TomlState, eitherToTomlState)
import Toml.Parser (parseKey, unTomlParseError)
import Toml.Type.Key (Key, pattern (:||))
import Toml.Type.Printer (prettyKey)
import Toml.Type.TOML (TOML (..), insertKeyAnyVal)

data VcsKind = VcsGit | VcsGitHub
  deriving stock (Eq, Show)

data RepoCredential
  = CredPat         { cVaultKey :: Text }
  | CredDeployKey   { cVaultKey :: Text }
  | CredMachineUser { cVaultKey :: Text, cUsername :: Text }
  deriving stock (Eq, Show)

data SourceRepo = SourceRepo
  { srId               :: RepoId
  , srUrl              :: Text
  , srVcsKind          :: VcsKind
  , srCredential       :: RepoCredential
  , srDeployKeyPublic  :: Maybe Text
  , srKeyfilePath      :: Maybe Text
  } deriving stock (Eq, Show)

newtype RepoRegistry = RepoRegistry { rrRepos :: Map RepoId SourceRepo }
  deriving stock (Eq, Show)

newtype RepoId = RepoId Text
  deriving stock (Eq, Ord, Show)

isValidRepoId :: Text -> Bool
isValidRepoId t =
  not (T.null t)
    && T.head t /= '.'
    && T.all (`elem` chars) t
  where
    chars = ['A' .. 'Z'] <> ['a' .. 'z'] <> ['0' .. '9'] <> "_-"

mkRepoId :: Text -> Either Text RepoId
mkRepoId t
  | isValidRepoId t = Right (RepoId t)
  | otherwise       = Left ("invalid repo id: " <> T.pack (show t))

repoIdText :: RepoId -> Text
repoIdText (RepoId t) = t

vcsKindText :: VcsKind -> Text
vcsKindText VcsGit    = "git"
vcsKindText VcsGitHub = "github"

parseVcsKind :: Text -> Either Text VcsKind
parseVcsKind "git"    = Right VcsGit
parseVcsKind "github" = Right VcsGitHub
parseVcsKind other    = Left ("unknown vcs_kind: " <> other)

repoCredentialKindText :: RepoCredential -> Text
repoCredentialKindText CredPat{}         = "pat"
repoCredentialKindText CredDeployKey{}   = "deploy_key"
repoCredentialKindText CredMachineUser{} = "machine_user"

-- | Build a 'RepoCredential' from a wire kind + a vault key name + an optional
-- username. Validates that @machine_user@ carries a non-empty username and
-- that the vault key is non-empty. Used by the REST API (W4) and slash UI (W5).
--
-- @account_key@ is a /reserved/ credential kind (a future constructor may add
-- it; until then it fails-closed so a repo registered with @account_key@
-- cannot decode — the registry MUST NOT silently accept an unknown kind).
parseCredentialKind :: Text -> Text -> Maybe Text -> Either Text RepoCredential
parseCredentialKind kind vaultKey mUsername
  | T.null vaultKey = Left "credential vault_key must be non-empty"
  | kind == "pat"          = Right (CredPat vaultKey)
  | kind == "deploy_key"   = Right (CredDeployKey vaultKey)
  | kind == "machine_user" =
      case mUsername of
        Just u | not (T.null u) -> Right (CredMachineUser vaultKey u)
        _                       -> Left "machine_user requires a non-empty username"
  | kind == "account_key" = Left "account_key credential kind is reserved (not yet supported)"
  | otherwise = Left ("unknown credential_kind: " <> kind)

repoCodec :: RepoId -> TomlCodec SourceRepo
repoCodec srId = SourceRepo srId
  <$> Toml.text "url"                                       .= srUrl
  <*> validatedTextCodec "vcs_kind" parseVcsKind vcsKindText .= srVcsKind
  <*> credentialCodec                                       .= srCredential
  <*> Toml.dioptional (Toml.text "deploy_key_public")       .= srDeployKeyPublic
  <*> Toml.dioptional (Toml.text "keyfile_path")            .= srKeyfilePath

repoRegistryCodec :: TomlCodec (Map RepoId SourceRepo)
repoRegistryCodec = Toml.tableMap keyRepoBiMap repoCodecByKey "repos"

repoCodecByKey :: Key -> TomlCodec SourceRepo
repoCodecByKey rawKey =
  case mkRepoId (prettyKey rawKey) of
    Left _    -> empty
    Right rid -> Toml.table (repoCodec rid) rawKey

keyRepoBiMap :: TomlBiMap Key RepoId
keyRepoBiMap = BiMap
  { forward  = first (ArbitraryError . ("invalid repo id key: " <>) . T.pack . show)
                . mkRepoId . prettyKey
  , backward = first (ArbitraryError . unTomlParseError) . parseKey . repoIdText
  }

validatedTextCodec :: forall a. Key -> (Text -> Either Text a) -> (a -> Text) -> TomlCodec a
validatedTextCodec key parse render = Codec input output
  where
    input :: TOML -> Validation [TomlDecodeError] a
    input toml = case HashMap.lookup key (tomlPairs toml) of
      Nothing -> Failure [KeyNotFound key]
      Just v  -> case backward Toml._Text v of
        Left err -> Failure [BiMapError key err]
        Right txt -> case parse txt of
          Left msg -> Failure [BiMapError key (ArbitraryError msg)]
          Right a  -> Success a

    output :: a -> TomlState a
    output a = do
      anyVal <- eitherToTomlState (forward Toml._Text (render a))
      a <$ modify (insertKeyAnyVal key anyVal)

credentialCodec :: TomlCodec RepoCredential
credentialCodec = Codec input output
  where
    input :: TOML -> Validation [TomlDecodeError] RepoCredential
    input toml =
      let vKind  = fieldText          "credential_kind" toml
          vVault = fieldText          "vault_key"        toml
          vUser  = fieldOptionalText  "username"         toml
      in case (vKind, vVault, vUser) of
           (Success kind, Success vault, Success mUser) ->
             either (\msg -> Failure [BiMapError "credential_kind" (ArbitraryError msg)])
                    Success
                    (parseCredentialKind kind vault mUser)
           (e1, e2, e3) -> Failure (concatErrors e1 <> concatErrors e2 <> concatErrors e3)

    output :: RepoCredential -> TomlState RepoCredential
    output cred = do
      writeText "credential_kind" (repoCredentialKindText cred)
      writeText "vault_key"        (cVaultKey cred)
      case cred of
        CredMachineUser _ u -> writeText "username" u
        _                   -> pure ()
      pure cred

concatErrors :: Validation [e] a -> [e]
concatErrors (Failure es) = es
concatErrors (Success _)  = []

fieldText :: Key -> TOML -> Validation [TomlDecodeError] Text
fieldText key toml = case HashMap.lookup key (tomlPairs toml) of
  Nothing -> Failure [KeyNotFound key]
  Just v  -> case backward Toml._Text v of
    Left err -> Failure [BiMapError key err]
    Right t  -> Success t

fieldOptionalText :: Key -> TOML -> Validation [TomlDecodeError] (Maybe Text)
fieldOptionalText key toml = case HashMap.lookup key (tomlPairs toml) of
  Nothing -> Success Nothing
  Just v  -> case backward Toml._Text v of
    Left err -> Failure [BiMapError key err]
    Right t  -> Success (Just t)

writeText :: Key -> Text -> TomlState ()
writeText key txt = do
  anyVal <- eitherToTomlState (forward Toml._Text txt)
  void (modify (insertKeyAnyVal key anyVal))

normalizeReposTable :: TOML -> TOML
normalizeReposTable t =
  t { tomlTables = HashMap.adjust explicitNode "repos" (tomlTables t) }
  where
    explicitNode :: Toml.PrefixTree TOML -> Toml.PrefixTree TOML
    explicitNode tree = case tree of
      Toml.Branch pref Nothing children ->
        Toml.Leaf pref (mempty { tomlTables = children })
      Toml.Branch _ (Just _) _ -> tree
      Toml.Leaf (_ :|| [])  _  -> tree
      Toml.Leaf (_ :|| (p : ps)) v ->
        Toml.Leaf ("repos" :|| []) (mempty { tomlTables = Toml.single (p :|| ps) v })

githubHosts :: [Text]
githubHosts = ["github.com", "localhost", "127.0.0.1"]

hostAllowed :: Text -> Bool
hostAllowed h = h `elem` githubHosts

parseRepoHost :: Text -> Either Text Text
parseRepoHost url
  | T.null url = Left "empty repo URL"
  | Just afterAt <- stripUserAt url = parseSsh afterAt
  | "https://" `T.isPrefixOf` url = parseHttps
  | "http://" `T.isPrefixOf` url = parseHttps
  | otherwise = Left "URL is neither SSH (user@<host>:...) nor HTTPS (https://<host>/...)"
  where
    stripUserAt :: Text -> Maybe Text
    stripUserAt u =
      case T.breakOn ":" u of
        (_, "") -> Nothing
        (beforeColon, _) ->
          case T.breakOn "@" beforeColon of
            (_, rest) | not (T.null rest) -> Just (T.drop 1 rest <> T.drop (T.length beforeColon) u)
            _ -> Nothing

    parseSsh :: Text -> Either Text Text
    parseSsh afterUser =
      case T.breakOn ":" afterUser of
        (host, rest)
          | T.null rest -> Left "missing ':' in scp-form URL"
          | T.null host -> Left "empty host in scp-form URL"
          | otherwise   -> Right host

    parseHttps :: Either Text Text
    parseHttps =
      let rest = fromMaybe url (T.stripPrefix "https://" url <|> T.stripPrefix "http://" url)
          host = T.takeWhile (\c -> c /= '/' && c /= '?' && c /= '#') rest
      in if T.null host
           then Left "empty host in HTTPS URL"
           else Right host

urlShapeValid :: Text -> Bool
urlShapeValid url = not (T.null url) && (isSsh url || isHttps url)
  where
    isSsh u   = hasUserAt u && T.isInfixOf ":" u
    isHttps u = "https://" `T.isPrefixOf` u || "http://" `T.isPrefixOf` u
    hasUserAt u = case T.breakOn ":" u of
      (beforeColon, rest) -> not (T.null rest) && T.isInfixOf "@" beforeColon

normalizeRepoUrl :: Text -> Text
normalizeRepoUrl raw =
  let t1 = T.strip raw
      t2 = foldr (\s acc -> fromMaybe acc (T.stripPrefix s acc))
                 t1 [ "https://", "http://", "git://", "ssh://", "file://" ]
      t3 = case T.breakOn "@" t2 of
             (_, rest) | not (T.null rest) -> T.drop 1 rest
             _ -> t2
      t4 = case T.breakOn ":" t3 of
             (host, rest) | not (T.null rest), not (T.any (== '/') host) ->
               host <> "/" <> T.drop 1 rest
             _ -> t3
      stripTail t = T.dropWhileEnd (== '/') (fromMaybe t (T.stripSuffix ".git" (T.dropWhileEnd (== '/') t)))
      t5 = stripTail t4
  in T.toLower t5

lookupRepoByUrl :: Text -> RepoRegistry -> Maybe SourceRepo
lookupRepoByUrl query (RepoRegistry repos) =
  let q = normalizeRepoUrl query
  in listToMaybe
       [ r | r <- Map.elems repos, normalizeRepoUrl (srUrl r) == q ]

instance ToJSON SourceRepo where
  toJSON r = object
    [ "id"                Aeson..= repoIdText (srId r)
    , "url"               Aeson..= srUrl r
    , "vcs_kind"          Aeson..= vcsKindText (srVcsKind r)
    , "credential"        Aeson..= credentialToObject (srCredential r)
    , "deploy_key_public" Aeson..= srDeployKeyPublic r
    , "keyfile_path"      Aeson..= srKeyfilePath r
    ]

instance FromJSON SourceRepo where
  parseJSON = withObject "SourceRepo" $ \o -> do
    rid    <- o .:  "id"
    url    <- o .:  "url"
    kind   <- o .:  "vcs_kind"
    cred   <- o .:  "credential"
    mPub   <- o .:? "deploy_key_public"
    mPath  <- o .:? "keyfile_path"
    i  <- either (fail . T.unpack) pure (mkRepoId rid)
    vk <- either (fail . T.unpack) pure (parseVcsKind kind)
    cred' <- parseCredentialFromObject cred
    pure SourceRepo
      { srId = i
      , srUrl = url
      , srVcsKind = vk
      , srCredential = cred'
      , srDeployKeyPublic = mPub
      , srKeyfilePath = mPath
      }

credentialToObject :: RepoCredential -> Value
credentialToObject c = object $ case c of
  CredPat k ->
    [ "kind" Aeson..= ("pat" :: Text), "vault_key" Aeson..= k ]
  CredDeployKey k ->
    [ "kind" Aeson..= ("deploy_key" :: Text), "vault_key" Aeson..= k ]
  CredMachineUser k u ->
    [ "kind" Aeson..= ("machine_user" :: Text), "vault_key" Aeson..= k, "username" Aeson..= u ]

parseCredentialFromObject :: Value -> Parser RepoCredential
parseCredentialFromObject = withObject "RepoCredential" $ \o -> do
  kind  <- o .:  "kind"
  vault <- o .:  "vault_key"
  mUser <- o .:? "username"
  either (fail . T.unpack) pure (parseCredentialKind kind vault mUser)