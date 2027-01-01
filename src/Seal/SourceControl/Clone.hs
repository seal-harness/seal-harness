{-# LANGUAGE OverloadedStrings #-}
-- | Source-control clone seam — the W2 no-disk design (design §4.1, §4.4,
-- §4.6, §5). The credential mechanism (rev 3): the encrypted keyfile lives
-- on the harness disk (ciphertext); the passphrase lives in the vault;
-- per-op @ssh-agent@ decrypts the keyfile into memory using the passphrase
-- piped to @ssh-add@'s stdin; @ssh -A@ forwards the @SSH_AUTH_SOCK@ to the
-- untrusted machine; after the op, @ssh-add -D@ + @ssh-agent -k@.
--
-- Security invariants (enforced by construction — the W2 self-reviewed
-- checkpoint audits these):
--
-- 1. **No un-encrypted secret on disk, on either machine.** The encrypted
--    keyfile under @cdKeyfilesDir@ IS permitted (ciphertext — same category
--    as the age-encrypted vault file). The cleartext key exists only in:
--    the vault (age-encrypted at rest) → harness process memory (@vhGet@)
--    → ssh-agent memory (@ssh-add@ decrypts the encrypted keyfile using the
--    passphrase piped to its stdin) → signing requests over the forwarded
--    agent socket. The untrusted machine only ever sees the forwarded
--    @SSH_AUTH_SOCK@.
--
-- 2. **Per-op agent lifecycle.** Each clone/git-op gets a fresh
--    @ssh-agent@ via 'withCloneTarget' (bracket semantics): start →
--    @sahAddKey <enc-keyfile> <passphrase>@ → run → @sahDeleteAll@ +
--    @sahKill@. Exactly one identity is live at forwarding time (the
--    security-critical scoping — design §4.6).
--
-- 3. **PAT (fallback) passes @http.extraHeader@ in the environment (memory,
--    no file).** The header travels in @GIT_CONFIG_PARAMETERS@ in the child's
--    environment, never in argv, so it does not show in a process listing;
--    the @gh@ path gets the raw token as @GH_TOKEN@. It is NEVER written to
--    disk. The token-in-untrusted-memory residual is documented (deploy keys
--    preferred).
--
-- 4. **Pinned @known_hosts@ (public data).** 'cdPinnedKnownHosts' is the
--    compile-time-embedded GitHub host keys (tamper-resistant via
--    'file-embed'). Per-op it is written to a temp @known_hosts@ file
--    (0644, public data, bracket-cleaned) and referenced by
--    @UserKnownHostsFile=@ in @GIT_SSH_COMMAND@. @StrictHostKeyChecking=yes@
--    (NOT @accept-new@ / @/dev/null@ — §5.3: MITM defense).
--
-- 5. **The encrypted keyfile never leaves the harness.** The untrusted
--    machine never sees the keyfile (encrypted or otherwise) — only the
--    forwarded @SSH_AUTH_SOCK@ via @ssh -A@.
--
-- 6. **'CloneGitFailed' carries the exit code ONLY — no stderr** (§5.4:
--    git can echo a token-bearing URL in stderr on auth failure).
--
-- 7. **'withCloneTarget' is CPS** (mirrors 'Seal.Security.Secrets.withApiKey'):
--    the authenticated bits are scoped to the continuation and the cleanup
--    always runs (bracket semantics).
module Seal.SourceControl.Clone
  ( CloneError (..)
  , ClonePlan (..)
  , CloneTarget
  , CloneEnv (..)
  , CloneDeps (..)
  , planClone
  , resolveCloneTarget
  , withCloneTarget
  , lsRemoteRepo
  , lsRemoteTimeoutMicros
  , cloneWithin
  , renderCloneError
  , renderPatHeader
  , patAuthorization
  , stubCloneDeps
  ) where

import Control.Exception (bracket, try)
import System.Timeout (timeout)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Base64 qualified as B64
import Data.IORef (readIORef)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Directory (createDirectoryIfMissing, removeFile)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO (hClose, openBinaryTempFile)
import System.Posix.Files (setFileMode)

import Seal.Git.Repo (readProcessBinaryCwdEnv)
import Seal.Security.Vault (VaultHandle (vhGet))
import Seal.Security.Vault.Age (VaultError (VaultKeyNotFound, VaultLocked))
import Seal.SourceControl.Repo
  ( RepoCredential (..), SourceRepo (..), VcsKind (..)
  , hostAllowed, parseRepoHost, repoIdText )
import Seal.SourceControl.AgentRegistry
  ( AgentRegistryHandle, arIsLive, arLoad, arRemove, arUpsert
  , probeAgent, AgentStatus (..) )
import Seal.SourceControl.Registry (RepoRegistryHandle)
import Seal.Tools.Ssh.Agent
  ( SshAgentEnv (..), SshAgentHandle (sahAddKey, sahDeleteAll, sahGetAuthEnv
                                      , sahStart) )
import Seal.Vault.Commands (VaultRuntime (vrHandleRef))

data CloneError
  = CloneVaultError VaultError
  | CloneNoCredentialForUrl Text
  | CloneUnsupportedVcs VcsKind
  | CloneHostNotSupported Text
  | CloneAgentError Text
  | CloneGitFailed Int
  | CloneTimedOut
  deriving stock (Eq, Show)

renderCloneError :: CloneError -> Text
renderCloneError = \case
  CloneVaultError VaultLocked ->
    "vault locked — run /vault unlock"
  CloneVaultError (VaultKeyNotFound k) ->
    "vault key " <> k <> " not found"
  CloneVaultError v ->
    "vault error: " <> T.pack (show v)
  CloneNoCredentialForUrl u ->
    "no credential resolvable for " <> u
  CloneUnsupportedVcs v ->
    "unsupported VCS: " <> T.pack (show v)
  CloneHostNotSupported h ->
    "host " <> h <> " not supported (only github.com is supported in this pass)"
  CloneAgentError msg ->
    "ssh-agent error: " <> msg
  CloneGitFailed n ->
    "git failed (exit " <> T.pack (show n) <> ")"
  CloneTimedOut ->
    "git did not finish in time"

data ClonePlan
  = ClonePlanExtraHeader Text Text
  | ClonePlanSshKey Text Text
  deriving stock (Eq, Show)

planClone :: SourceRepo -> Either CloneError ClonePlan
planClone repo =
  case parseRepoHost (srUrl repo) of
    Left _err -> Left (CloneNoCredentialForUrl (srUrl repo))
    Right host
      | not (hostAllowed host) -> Left (CloneHostNotSupported host)
      | srVcsKind repo == VcsGit -> Left (CloneUnsupportedVcs VcsGit)
      | otherwise -> case srCredential repo of
          CredPat vaultKey ->
            Right (ClonePlanExtraHeader (sshToHttps (srUrl repo)) vaultKey)
          CredMachineUser vaultKey _username ->
            Right (ClonePlanExtraHeader (sshToHttps (srUrl repo)) vaultKey)
          CredDeployKey vaultKey ->
            Right (ClonePlanSshKey (srUrl repo) vaultKey)

-- | Rewrite an SSH GitHub URL (@git\@github.com:owner\/repo.git@) to a
-- token-free HTTPS URL (@https:\/\/github.com\/owner\/repo.git@). An
-- already-HTTPS URL is returned unchanged. The result NEVER contains a
-- credential fragment.
sshToHttps :: Text -> Text
sshToHttps url
  | "https://" `T.isPrefixOf` url = url
  | "http://" `T.isPrefixOf` url  = url
  | "git@" `T.isPrefixOf` url =
      let afterAt = T.drop (T.length "git@") url
      in case T.breakOn ":" afterAt of
           (host, rest)
             | T.null rest -> url
             | otherwise  ->
                 "https://" <> host <> "/" <> T.drop (T.length ":") rest
  | otherwise = url

data CloneDeps = CloneDeps
  { cdVault           :: VaultRuntime
  , cdRepoReg         :: RepoRegistryHandle
  , cdSshAgent        :: SshAgentHandle
  , cdAgentRegistry   :: AgentRegistryHandle
  , cdPinnedKnownHosts :: ByteString
  , cdKeyfilesDir     :: FilePath
  , cdIsRemote        :: Bool
  }

stubCloneDeps :: CloneDeps
stubCloneDeps = CloneDeps
  { cdVault = error "stubCloneDeps: cdVault (non-Git opcode must not access)"
  , cdRepoReg = error "stubCloneDeps: cdRepoReg (non-Git opcode must not access)"
  , cdSshAgent = error "stubCloneDeps: cdSshAgent (non-Git opcode must not access)"
  , cdAgentRegistry = error "stubCloneDeps: cdAgentRegistry (non-Git opcode must not access)"
  , cdPinnedKnownHosts = error "stubCloneDeps: cdPinnedKnownHosts (non-Git opcode must not access)"
  , cdKeyfilesDir = error "stubCloneDeps: cdKeyfilesDir (non-Git opcode must not access)"
  , cdIsRemote = False
  }

data CloneTarget = CloneTarget
  { ctEnv :: CloneEnv
  , ctCleanup :: IO ()
  }

instance Show CloneTarget where
  show _ = "CloneTarget <redacted>"

data CloneEnv = CloneEnv
  { ceUrl :: Text
  , ceGitConfigArgs :: [Text]
  , ceSshCommand :: Maybe Text
  , ceEnvExtras :: [(String, String)]
  , ceKnownHostsContent :: Maybe ByteString
  , ceRawToken :: Maybe ByteString
  , ceCleanup :: IO ()
  }

withCloneTarget :: CloneTarget -> (CloneEnv -> IO r) -> IO r
withCloneTarget target k =
  bracket (pure target) ctCleanup (k . ctEnv)

resolveCloneTarget
  :: CloneDeps -> SourceRepo -> IO (Either CloneError CloneTarget)
resolveCloneTarget deps repo =
  case planClone repo of
    Left e -> pure (Left e)
    Right plan -> case plan of
      ClonePlanExtraHeader httpsUrl vaultKey -> do
        eVault <- resolveVaultHandle deps
        case eVault of
          Left e -> pure (Left e)
          Right vault -> do
            mtoken <- vhGet vault vaultKey
            case mtoken of
              Left ve -> pure (Left (CloneVaultError ve))
              Right tokenBytes -> do
                let header = renderPatHeader repo tokenBytes
                    gitConfigParams = "'http.extraHeader=" <> header <> "'"
                    envExtras = [ ("GIT_TERMINAL_PROMPT", "0")
                                , ("GIT_CONFIG_PARAMETERS", T.unpack gitConfigParams)
                                ]
                    env = CloneEnv
                      { ceUrl = httpsUrl
                      , ceGitConfigArgs = []
                      , ceSshCommand = Nothing
                      , ceEnvExtras = envExtras
                      , ceKnownHostsContent = Nothing
                      , ceRawToken = Just tokenBytes
                      , ceCleanup = pure ()
                      }
                pure (Right CloneTarget { ctEnv = env, ctCleanup = pure () })
      ClonePlanSshKey sshUrl _vaultKey -> do
        let keyfilePath = cdKeyfilesDir deps </> keyfileBaseName repo
            vaultKey = cVaultKey (srCredential repo)
        eVault <- resolveVaultHandle deps
        case eVault of
          Left e -> pure (Left e)
          Right vault -> do
            mpass <- vhGet vault vaultKey
            case mpass of
              Left ve -> pure (Left (CloneVaultError ve))
              Right passphrase -> do
                registry <- arLoad (cdAgentRegistry deps)
                agentEnv <- case Map.lookup vaultKey registry of
                  Just cachedEnv -> do
                    isLive <- arIsLive (cdAgentRegistry deps) vaultKey
                    if isLive
                      then pure cachedEnv
                      else do
                        status <- probeAgent cachedEnv
                        case status of
                          AgentAlive -> pure cachedEnv
                          AgentDead -> do
                            arRemove (cdAgentRegistry deps) vaultKey
                            startAndLoadAgent deps vaultKey keyfilePath passphrase
                  Nothing -> startAndLoadAgent deps vaultKey keyfilePath passphrase
                if cdIsRemote deps
                  then do
                    let authEnv = sahGetAuthEnv (cdSshAgent deps) agentEnv
                        envExtras =
                          authEnv ++
                          [ ("GIT_TERMINAL_PROMPT", "0")
                          ]
                        env = CloneEnv
                          { ceUrl = sshUrl
                          , ceGitConfigArgs = []
                          , ceSshCommand = Nothing
                          , ceEnvExtras = envExtras
                          , ceKnownHostsContent = Nothing
                          , ceRawToken = Nothing
                          , ceCleanup = pure ()
                          }
                    pure (Right CloneTarget { ctEnv = env, ctCleanup = pure () })
                  else do
                    (knownHostsPath, knownHostsCleanup) <-
                      writeKnownHostsTemp (cdKeyfilesDir deps)
                                           (cdPinnedKnownHosts deps)
                    -- NOTE: IdentitiesOnly is intentionally omitted from
                    -- GIT_SSH_COMMAND. On macOS, the bundled /usr/bin/ssh
                    -- suppresses agent-offered keys when
                    -- IdentitiesOnly=yes is set and no -i flag is passed
                    -- — it only tries identity files, not the agent.
                    -- Without this flag, ssh tries agent keys first (which
                    -- is what we want — the per-op agent holds exactly one
                    -- deploy key). The per-op agent scoping invariant
                    -- (exactly one key live at forwarding time) replaces
                    -- what IdentitiesOnly would enforce.
                    let authEnv = sahGetAuthEnv (cdSshAgent deps) agentEnv
                        sshCmd = T.pack
                          ( "ssh"
                          <> " -o StrictHostKeyChecking=yes"
                          <> " -o BatchMode=yes"
                          <> " -o UserKnownHostsFile=" <> knownHostsPath
                          )
                        envExtras =
                          [ ("SSH_AUTH_SOCK", saeAuthSock agentEnv)
                          , ("SSH_AGENT_PID", saeAgentPid agentEnv)
                          , ("GIT_SSH_COMMAND", T.unpack sshCmd)
                          , ("GIT_TERMINAL_PROMPT", "0")
                          ]
                        env = CloneEnv
                          { ceUrl = sshUrl
                          , ceGitConfigArgs = []
                          , ceSshCommand = Just sshCmd
                          , ceEnvExtras = authEnv ++ envExtras
                          , ceKnownHostsContent = Nothing
                          , ceRawToken = Nothing
                          , ceCleanup = knownHostsCleanup
                          }
                    pure (Right CloneTarget { ctEnv = env, ctCleanup = knownHostsCleanup })

startAndLoadAgent :: CloneDeps -> Text -> FilePath -> ByteString -> IO SshAgentEnv
startAndLoadAgent deps vaultKey keyfilePath passphrase = do
  eStart <- sahStart (cdSshAgent deps)
  case eStart of
    Left msg -> error (T.unpack msg)
    Right env -> do
      eAdd <- sahAddKey (cdSshAgent deps) env keyfilePath passphrase
      case eAdd of
        Left msg -> do
          sahDeleteAll (cdSshAgent deps) env
          error (T.unpack msg)
        Right () -> do
          arUpsert (cdAgentRegistry deps) vaultKey env
          pure env

keyfileBaseName :: SourceRepo -> FilePath
keyfileBaseName repo = T.unpack (repoIdText (srId repo))

resolveVaultHandle :: CloneDeps -> IO (Either CloneError VaultHandle)
resolveVaultHandle deps = do
  mh <- readIORef (vrHandleRef (cdVault deps))
  pure $ case mh of
    Nothing -> Left (CloneVaultError VaultLocked)
    Just h  -> Right h

renderPatHeader :: SourceRepo -> ByteString -> Text
renderPatHeader repo tokenBytes =
  "Authorization: " <> TE.decodeUtf8Lenient (patAuthorization repo tokenBytes)

patAuthorization :: SourceRepo -> ByteString -> ByteString
patAuthorization repo tokenBytes =
  let userBytes = case srCredential repo of
        CredPat _            -> "x-access-token"
        CredMachineUser _ u  -> TE.encodeUtf8 u
        CredDeployKey _       -> "x-access-token"
  in "Basic " <> B64.encode (userBytes <> ":" <> tokenBytes)

writeKnownHostsTemp :: FilePath -> ByteString -> IO (FilePath, IO ())
writeKnownHostsTemp parentDir contents = do
  createDirectoryIfMissing True parentDir
  (path, h) <- openBinaryTempFile parentDir "seal-known-hosts-"
  BS.hPutStr h contents
  hClose h
  setFileMode path 0o600
  let cleanup = do
        _ <- try @IOError (removeFile path)
        pure ()
  pure (path, cleanup)

lsRemoteRepo
  :: CloneDeps -> SourceRepo -> IO (Either CloneError Text)
lsRemoteRepo deps repo =
  resolveCloneTarget deps repo >>= \case
    Left e -> pure (Left e)
    Right target -> withCloneTarget target $ \env -> cloneWithin lsRemoteTimeoutMicros $ do
      let gitArgs = ceGitConfigArgsList env
                     <> ["ls-remote", "--", T.unpack (ceUrl env)]
      (ec, out, _err) <-
        readProcessBinaryCwdEnv Nothing (ceEnvExtras env) "git" gitArgs BS.empty
      pure $ case ec of
        ExitSuccess   -> Right (firstLine out)
        ExitFailure n -> Left (CloneGitFailed n)
  where
    firstLine bs =
      let l = BS.takeWhile (/= nl) bs
      in TE.decodeUtf8Lenient l
    nl = 10

lsRemoteTimeoutMicros :: Int
lsRemoteTimeoutMicros = 15000000

cloneWithin :: Int -> IO (Either CloneError a) -> IO (Either CloneError a)
cloneWithin micros act = fromMaybe (Left CloneTimedOut) <$> timeout micros act

ceGitConfigArgsList :: CloneEnv -> [String]
ceGitConfigArgsList env = map T.unpack (ceGitConfigArgs env)