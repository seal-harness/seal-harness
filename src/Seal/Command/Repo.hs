{-# LANGUAGE OverloadedStrings #-}
-- | The @/repo@ command group: list, add, remove, inspect, or test the
-- source-control repos registered in @config\/repos.toml@ (design §4.6).
-- Mirrors 'Seal.Command.Skill' (hsubparser with @list@/@info@ subcommands,
-- 'InteractiveOnly' availability, plain-language renderers). Mutations
-- (@add@\/@remove@) go through 'RepoRegistryHandle' (the service layer over
-- @repos.toml@); the credential /value/ is NEVER read by this command (only
-- the vault key /name/) — secret bytes live in the vault and are fetched at
-- clone time by W3's 'Seal.SourceControl.Clone.resolveCloneTarget'.
--
-- /repo test runs @git ls-remote@ through the injected 'RepoTestSeam' (the
-- real seam is 'lsRemoteRepo'; tests inject a stub) so the command is fully
-- testable without running real git. The /repo test error-message mapping
-- (AC6) reconciles the W3 'renderCloneError' wording for the slash surface:
-- @git failed (exit N)@ becomes @git ls-remote failed (exit N)@ here, since
-- the only git invocation /repo test performs is @git ls-remote@.
module Seal.Command.Repo
  ( repoCommandSpec
  , renderRepoLine
  , renderRepoInfo
  , credentialKindLabel
  , RepoTestSeam (..)
  ) where

import Data.ByteString (ByteString)
import Data.Foldable (for_)
import Data.Text (Text)
import Data.Text qualified as T
import qualified Data.Text.Encoding as TE
import Options.Applicative

import Seal.Channel.Caps (ChannelCaps (..))
import Seal.Command.Spec
  ( Availability (..), CommandAction (..), CommandGroup (..), commandAction
  , CommandName (..), CommandSpec (..) )
import Seal.Security.Vault.Age (VaultError (..))
import Seal.SourceControl.Clone (CloneError (..))
import Seal.SourceControl.Repo
  ( RepoCredential (..), RepoId, SourceRepo (..)
  , hostAllowed, mkRepoId, parseCredentialKind, parseRepoHost, parseVcsKind
  , repoIdText, urlShapeValid, vcsKindText )
import Seal.SourceControl.Registry
  ( RepoRegistryHandle (..), removeRepo, upsertRepo )

data RepoTestSeam = RepoTestSeam
  { rtsLsRemote  :: SourceRepo -> IO (Either CloneError Text)
  , rtsVaultList :: IO (Either VaultError [Text])
  , rtsVaultPut :: Text -> ByteString -> IO (Either VaultError ())
  }

repoCommandSpec :: RepoRegistryHandle -> RepoTestSeam -> CommandSpec
repoCommandSpec regH seam = CommandSpec
  { csName         = CommandName "repo"
  , csAliases      = []
  , csGroup        = GroupRepos
  , csSynopsis     = "List, add, remove, inspect, or test source-control repos"
  , csParserInfo   = repoParserInfo regH seam
  , csAvailability = InteractiveOnly
  }

repoParserInfo :: RepoRegistryHandle -> RepoTestSeam -> ParserInfo CommandAction
repoParserInfo regH seam =
  info (repoParser regH seam <**> helper)
    (  progDesc "List, add, remove, inspect, or test source-control repos"
    <> header   "repo — manage the source-control repo registry"
    )

repoParser :: RepoRegistryHandle -> RepoTestSeam -> Parser CommandAction
repoParser regH seam = hsubparser
  (  command "list"
       (info (pure (listCmd regH))
             (progDesc "List all registered repos (id, url, credential kind)"))
  <> command "add"
       (info (addCmd regH seam <$> idArg <*> urlArg <*> vcsOpt <*> credOpt
                      <*> vaultKeyOpt <*> usernameOpt)
             (progDesc "Add or replace a source-control repo"))
  <> command "remove"
       (info (removeCmd regH <$> idArg)
             (progDesc "Remove a source-control repo by id"))
  <> command "info"
       (info (infoCmd regH seam <$> idArg)
             (progDesc "Show a repo's descriptor + a vault-key advisory"))
  <> command "test"
       (info (testCmd regH seam <$> idArg)
             (progDesc "Run git ls-remote to verify the credential resolves"))
  <> metavar "COMMAND"
  )

idArg :: Parser Text
idArg = T.pack <$> strArgument (metavar "ID" <> help "Repo id (e.g. myrepo)")

urlArg :: Parser Text
urlArg = T.pack <$> strArgument (metavar "URL" <> help "Repo URL (git@github.com:owner/repo.git or https://github.com/owner/repo.git)")

vcsOpt :: Parser Text
vcsOpt = T.pack <$> strOption
  (  long "vcs"
  <> metavar "KIND"
  <> value "github"
  <> showDefault
  <> help "VCS kind: git or github (default github)"
  )

credOpt :: Parser Text
credOpt = T.pack <$> strOption
  (  long "cred"
  <> metavar "KIND"
  <> value "pat"
  <> showDefault
  <> help ( "Credential kind: pat (Personal Access Token: a token stored in "
         <> "the vault, used to clone over HTTPS — token never in URL or "
        <> "process list); "
        <> "deploy_key (SSH deploy key: an encrypted keyfile on the harness "
        <> "disk + a passphrase in the vault); "
         <> "machine_user (bot account: a username + token stored in the vault, "
         <> "used to clone over HTTPS as the bot user — requires --username)"
         )
  )

-- | @--vault-key@ option (required). The vault key NAME (the secret value
-- is NEVER read by this command — only at clone time).
vaultKeyOpt :: Parser Text
vaultKeyOpt = T.pack <$> strOption
  (  long "vault-key"
  <> metavar "KEY"
  <> help "Vault key name under which the credential value is stored"
  )

usernameOpt :: Parser (Maybe Text)
usernameOpt = optional (T.pack <$> strOption
  (  long "username"
  <> metavar "USER"
  <> help "Public bot account handle (required iff --cred machine_user)"
  ))

listCmd :: RepoRegistryHandle -> CommandAction
listCmd regH = commandAction $ \caps -> do
  eRepos <- rrhList regH
  case eRepos of
    Left err      -> ccSend caps err
    Right []      -> ccSend caps "no repos registered"
    Right repos   -> mapM_ (ccSend caps . renderRepoLine) repos

-- | @/repo add <id> <url> --vcs --cred --vault-key [--username]@. Validates
-- the id, URL shape, host allow-list, VCS kind, and credential kind before
-- mutating. The credential /value/ is NEVER read (only the vault key name).
-- On a successful mutation, echoes @added repo \<id\>@.
addCmd
  :: RepoRegistryHandle
  -> RepoTestSeam
  -> Text
  -> Text
  -> Text
  -> Text
  -> Text
  -> Maybe Text
  -> CommandAction
addCmd regH seam rawId url rawVcs rawCred vaultKey mUsername =
  commandAction $ \caps -> do
    case validateAdd rawId url rawVcs rawCred vaultKey mUsername of
      Left err -> ccSend caps err
      Right repo -> case srCredential repo of
        CredDeployKey _      -> doUpsert caps repo
        CredPat _            -> doTokenPrompt caps repo
        CredMachineUser _ _ -> doTokenPrompt caps repo
  where
    doUpsert caps repo = do
      res <- rrhMutate regH (upsertRepo repo)
      case res of
        Left e  -> ccSend caps e
        Right _ -> ccSend caps ("added repo " <> repoIdText (srId repo))
    doTokenPrompt caps repo = do
      token <- ccPromptSecret caps ("PAT for " <> repoIdText (srId repo) <> ": ")
      ePut <- rtsVaultPut seam (cVaultKey (srCredential repo)) (TE.encodeUtf8 token)
      case ePut of
        Left VaultLocked -> ccSend caps "vault locked — run /vault unlock"
        Left _           -> ccSend caps "vault error — could not store token"
        Right _          -> doUpsert caps repo

validateAdd
  :: Text -> Text -> Text -> Text -> Text -> Maybe Text
  -> Either Text SourceRepo
validateAdd rawId url rawVcs rawCred vaultKey mUsername = do
  rid       <- mkRepoId rawId
  vcs       <- parseVcsKind rawVcs
  if not (urlShapeValid url)
    then Left "URL is neither SSH (git@<host>:...) nor HTTPS (https://<host>/...)"
    else do
      host <- parseRepoHost url
      if not (hostAllowed host)
        then Left ("host " <> host <> " not supported (only github.com is supported in this pass)")
        else do
          cred <- parseCredentialKind rawCred vaultKey mUsername
          Right SourceRepo
            { srId               = rid
            , srUrl              = url
            , srVcsKind          = vcs
            , srCredential       = cred
            , srDeployKeyPublic  = Nothing
            , srKeyfilePath      = Nothing
            }

removeCmd :: RepoRegistryHandle -> Text -> CommandAction
removeCmd regH raw = commandAction $ \caps ->
  case mkRepoId raw of
    Left err -> ccSend caps err
    Right rid -> do
      res <- rrhMutate regH (removeRepo rid)
      case res of
        Left e  -> ccSend caps e
        Right _ -> ccSend caps ("removed repo " <> repoIdText rid)

infoCmd :: RepoRegistryHandle -> RepoTestSeam -> Text -> CommandAction
infoCmd regH seam raw = commandAction $ \caps ->
  case mkRepoId raw of
    Left err -> ccSend caps err
    Right rid -> do
      eRepos <- rrhList regH
      case eRepos of
        Left e -> ccSend caps e
        Right repos -> case findRepo rid repos of
          Nothing  -> ccSend caps ("repo not found: " <> repoIdText rid)
          Just r  -> do
            mapM_ (ccSend caps) (renderRepoInfo r)
            advisory <- vaultKeyAdvisory seam (srCredential r)
            for_ advisory (ccSend caps)

findRepo :: RepoId -> [SourceRepo] -> Maybe SourceRepo
findRepo rid = go
  where
    go []       = Nothing
    go (r : rs) = if srId r == rid then Just r else go rs

vaultKeyAdvisory :: RepoTestSeam -> RepoCredential -> IO (Maybe Text)
vaultKeyAdvisory seam cred = do
  eKeys <- rtsVaultList seam
  let vaultKey = cVaultKey cred
  pure $ case eKeys of
    Left VaultLocked -> Just "vault locked — run /vault unlock to check"
    Left _           -> Nothing
    Right keys ->
      if vaultKey `elem` keys
        then Nothing
        else Just ("vault key " <> vaultKey <> " not found — clone will fail until it is added")

testCmd :: RepoRegistryHandle -> RepoTestSeam -> Text -> CommandAction
testCmd regH seam raw = commandAction $ \caps ->
  case mkRepoId raw of
    Left err -> ccSend caps err
    Right rid -> do
      eRepos <- rrhList regH
      case eRepos of
        Left e -> ccSend caps e
        Right repos -> case findRepo rid repos of
          Nothing  -> ccSend caps ("repo not found: " <> repoIdText rid)
          Just r   -> do
            res <- rtsLsRemote seam r
            case res of
              Left e  -> ccSend caps (renderRepoTestError e)
              Right s -> ccSend caps ("credential verified — " <> s)

renderRepoTestError :: CloneError -> Text
renderRepoTestError = \case
  CloneVaultError VaultLocked ->
    "vault locked — run /vault unlock"
  CloneVaultError (VaultKeyNotFound k) ->
    "vault key " <> k <> " not found"
  CloneVaultError _ ->
    "vault error"
  CloneNoCredentialForUrl u ->
    "no credential resolvable for " <> u
  CloneUnsupportedVcs v ->
    "unsupported VCS: " <> vcsKindText v
  CloneHostNotSupported h ->
    "host " <> h <> " not supported (only github.com is supported in this pass)"
  CloneGitFailed n ->
    "git ls-remote failed (exit " <> T.pack (show n) <> ")"
  CloneAgentError msg ->
    "ssh-agent error: " <> msg
  CloneTimedOut ->
    "git ls-remote did not finish within 15 seconds"

renderRepoLine :: SourceRepo -> Text
renderRepoLine r =
  repoIdText (srId r) <> "  " <> srUrl r <> "  " <> credentialKindLabel (srCredential r)

renderRepoInfo :: SourceRepo -> [Text]
renderRepoInfo r =
  baseLines <> usernameLine
  where
    baseLines =
      [ "id:          " <> repoIdText (srId r)
      , "url:         " <> srUrl r
      , "vcs:         " <> vcsKindText (srVcsKind r)
      , "credential:  " <> credentialKindLabel (srCredential r)
      , "vault key:   " <> cVaultKey (srCredential r)
      ]
    usernameLine = case srCredential r of
      CredMachineUser _ u -> ["username:    " <> u]
      _                   -> []

credentialKindLabel :: RepoCredential -> Text
credentialKindLabel = \case
  CredPat _         -> "Personal Access Token"
  CredDeployKey _   -> "SSH Deploy Key"
  CredMachineUser {} -> "Bot Account"
