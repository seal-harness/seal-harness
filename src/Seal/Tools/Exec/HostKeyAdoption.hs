{-# LANGUAGE OverloadedStrings #-}
-- | TOFU (Trust On First Use) host-key adoption with human confirmation.
--
-- This module holds the public types and the pure/process helpers used by the
-- adoption capability. The stateful single-flight capability and the injected
-- test seams live in "Seal.Tools.Exec.HostKeyAdoption.Internal"; opcode modules
-- may import neither (see the capability-scoping spec).
--
-- Security properties:
--
--   * Adoption happens only after the human confirms the probed key.
--   * An already-pinned host with a differing key is refused before any prompt.
--   * The harness machine's own host key is never pinned.
--   * The key is appended to the harness-owned @~/.seal/exec-known-hosts@, not
--     @~/.ssh/known_hosts@.
module Seal.Tools.Exec.HostKeyAdoption
  ( HostKeyAdoption (hkaAdopt)
  , AdoptionOutcome (..)
  , ConfirmOutcome (..)
  , PinLookup (..)
  , mkHostKeyAdoptionStub
  , mkHostKeyAdoptionFromAction
  , HostKeyInfo (..)
  , probeHostKey
  , probeHostKeys
  , chooseHostKey
  , sshKeyscanArgv
  , queryPinnedHost
  , extractFirstKeyLine
  , extractKeys
  , buildAdoptionPrompt
  , HostKeyPaths (..)
  , defaultHostKeyPaths
  , isSelfHostKey
  , isSelfKeyBlob
  , parseSshKeygenFingerprint
  , appendKeyToKnownHosts
  ) where

import Control.Exception (IOException, try)
import Control.Monad (forM)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.List (minimumBy)
import Data.Maybe (listToMaybe, mapMaybe)
import Data.Ord (comparing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.IO qualified as TIO
import System.Directory (doesDirectoryExist, doesFileExist)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory)
import System.IO (hClose)
import System.Process
  ( CreateProcess (..), StdStream (..), proc, waitForProcess
  , withCreateProcess
  )

import Seal.Config.Machines (MachineName, machineNameText)
import Seal.Core.Types (SessionId)
import Seal.Tools.Exec.Types
  ( SshConfig (..)
  , getSshHost
  , getSshUser
  )

-- | The human's answer to an adoption prompt.
data ConfirmOutcome = Confirmed | Rejected | ConfirmTimedOut
  deriving stock (Eq, Show)

-- | The result of one adoption attempt.
data AdoptionOutcome
  = Adopted
  | Declined
  | TimedOut
  | DifferentKey
  | SelfKeyRefused
  | ProbeFailed
  | AppendFailed
  deriving stock (Eq, Show)

-- | What a pin-file lookup found for a host.
data PinLookup
  = NoPins
  | Pinned [Text]
    -- ^ The matching lines (@ssh-keygen -F@ output, comments filtered).
  | LookupFailed
  deriving stock (Eq, Show)

-- | The capability handle. The constructor is opaque; construct handles via
-- "Seal.Tools.Exec.HostKeyAdoption.Internal".
newtype HostKeyAdoption = HostKeyAdoption
  { hkaAdopt :: SessionId -> MachineName -> SshConfig -> IO AdoptionOutcome
    -- ^ The 'SessionId' is the exec session (used for logging); the handle is
    -- bound to the human-facing session at construction.
  }

-- | A fail-closed stub: every attempt reports no human answer.
mkHostKeyAdoptionStub :: HostKeyAdoption
mkHostKeyAdoptionStub = HostKeyAdoption { hkaAdopt = \_ _ _ -> pure TimedOut }

-- | Smart constructor for the Internal implementation. The public record
-- constructor stays hidden from opcode modules.
mkHostKeyAdoptionFromAction
  :: (SessionId -> MachineName -> SshConfig -> IO AdoptionOutcome)
  -> HostKeyAdoption
mkHostKeyAdoptionFromAction = HostKeyAdoption

-- | Information about a host key discovered by @ssh-keyscan@.
data HostKeyInfo = HostKeyInfo
  { hkiMachine :: !(Maybe MachineName)
  , hkiHost    :: !Text
  , hkiKeyType :: !Text
  , hkiKeyLine :: !Text
  , hkiKeyBlob :: !Text
    -- ^ The key material (base64), carried structurally so the self-key guard
    -- and the pin comparison never re-derive it from a token-shape heuristic.
  , hkiFingerprint :: !Text
  }
  deriving stock (Eq, Show)

-- ---------------------------------------------------------------------------
-- Probe / pin lookup
-- ---------------------------------------------------------------------------

-- | Probe a remote host via @ssh-keyscan@ and return every key it presents,
-- each with the SHA256 fingerprint.
--
-- @ssh-keyscan@ fetches the requested key types over concurrent connections
-- and prints each line as that connection answers, so the line order changes
-- with network timing. Callers that need one stable key must choose with
-- 'chooseHostKey' rather than taking the first line.
probeHostKeys :: SshConfig -> IO (Either Text [HostKeyInfo])
probeHostKeys cfg = do
  let host = T.unpack (getSshHost (scHost cfg))
      scanArgv = sshKeyscanArgv cfg
  eScanOutput <- try (readProcessWithStderr scanArgv)
                    :: IO (Either IOException (ExitCode, Text, Text))
  case eScanOutput of
    Left ioErr -> pure (Left ("ssh-keyscan failed: " <> T.pack (show ioErr)))
    Right (ExitSuccess, stdout, _stderr) ->
      case extractKeys stdout of
        [] -> pure (Left ("ssh-keyscan returned no keys for " <> T.pack host))
        keys -> do
          infos <- forM keys $ \(keyType, keyLine, blob) -> do
            eFp <- computeFingerprint keyLine
            pure $ case eFp of
              Left err -> Left err
              Right fp -> Right HostKeyInfo
                { hkiMachine = Nothing
                , hkiHost = getSshUser (scUser cfg) <> "@" <> T.pack host
                , hkiKeyType = keyType
                , hkiKeyLine = keyLine
                , hkiKeyBlob = blob
                , hkiFingerprint = fp
                }
          pure (sequence infos)
    Right (ExitFailure n, _stdout, stderr) ->
      pure (Left ("ssh-keyscan exited " <> T.pack (show n) <> ": " <> stderr))

-- | Probe a host and pick the one key to show and pin. See 'chooseHostKey'.
probeHostKey :: SshConfig -> IO (Either Text HostKeyInfo)
probeHostKey cfg = do
  eInfos <- probeHostKeys cfg
  pure $ case eInfos of
    Left why -> Left why
    Right infos -> case chooseHostKey infos of
      Nothing -> Left "ssh-keyscan returned no keys"
      Just info -> Right info

-- | Pick the one host key to show the human, deterministically. The preference
-- mirrors OpenSSH's own host-key order, so a key pinned here is the type ssh
-- negotiates on the next connection. Without this, the fingerprint shown can
-- change between the probe that displays it and the probe that confirms it.
chooseHostKey :: [HostKeyInfo] -> Maybe HostKeyInfo
chooseHostKey [] = Nothing
chooseHostKey infos =
  Just (minimumBy (comparing (keyTypeRank . hkiKeyType)) infos)

keyTypeRank :: Text -> Int
keyTypeRank keyType
  | "ssh-ed25519" `T.isPrefixOf` keyType = 0
  | "ecdsa-" `T.isPrefixOf` keyType = 1
  | keyType == "ssh-rsa" || "rsa-" `T.isPrefixOf` keyType = 2
  | otherwise = 3

-- | The fixed argv for probing. The @--@ separator keeps a config-supplied
-- host that begins with @-@ from being parsed as an option.
sshKeyscanArgv :: SshConfig -> [String]
sshKeyscanArgv cfg =
  let host = T.unpack (getSshHost (scHost cfg))
      port = scPort cfg
      keyTypes = "ed25519,rsa,ecdsa"
      portArg = if port == 22 then [] else ["-p", show port]
  in ["ssh-keyscan", "-T", "10"] <> portArg <> ["-t", keyTypes, "--", host]

-- | Extract the first key line from @ssh-keyscan@ output. Returns the key
-- type, the full line, and the key blob (field 3).
extractFirstKeyLine :: Text -> Maybe (Text, Text)
extractFirstKeyLine output = do
  (kt, line, _blob) <- extractFirstKey output
  pure (kt, line)

extractFirstKey :: Text -> Maybe (Text, Text, Text)
extractFirstKey = listToMaybe . extractKeys

-- | Every key line in @ssh-keyscan@ output, in the order it printed them.
extractKeys :: Text -> [(Text, Text, Text)]
extractKeys output =
  [ (keyType, stripped, blob)
  | line <- T.lines output
  , let stripped = T.strip line
  , not (T.null stripped)
  , not ("#" `T.isPrefixOf` stripped)
  , (keyType, blob) <- maybeToList (hostLineParts stripped)
  ]
  where
    maybeToList Nothing  = []
    maybeToList (Just x) = [x]

-- | @\<host\> \<type\> \<blob\>@ → (type, blob). Position-independent: the
-- second token is the key type, so a hostname that looks like a key type
-- cannot confuse it.
hostLineParts :: Text -> Maybe (Text, Text)
hostLineParts line =
  case T.words line of
    (_host : keyType : blob : _)
      | looksLikeKeyType keyType -> Just (keyType, blob)
    _ -> Nothing

-- | Query the pinned file for any entry for this host.
queryPinnedHost :: SshConfig -> IO PinLookup
queryPinnedHost cfg = do
  let path = scKnownHosts cfg
      host = T.unpack (getSshHost (scHost cfg))
      port = scPort cfg
      lookupName = if port == 22
                     then host
                     else "[" <> host <> "]:" <> show port
  exists <- doesFileExist path
  if not exists
    then pure NoPins
    else do
      eContent <- try (TIO.readFile path) :: IO (Either IOException Text)
      case eContent of
        Left _ -> pure LookupFailed
        Right _ -> do
          let argv = ["ssh-keygen", "-F", lookupName, "-f", path]
          eRes <- try (readProcessWithStderr argv)
                    :: IO (Either IOException (ExitCode, Text, Text))
          case eRes of
            Left _ -> pure LookupFailed
            Right (ExitSuccess, out, _) ->
              pure (Pinned (filter (not . ("#" `T.isPrefixOf`)) (T.lines out)))
            Right (ExitFailure 1, _, _) -> pure NoPins
            Right _ -> pure LookupFailed

-- | Compute the SHA256 fingerprint token from an @ssh-keygen -lf -@ line.
parseSshKeygenFingerprint :: Text -> Maybe Text
parseSshKeygenFingerprint line =
  listToMaybe [ w | w <- T.words line, "SHA256:" `T.isPrefixOf` w ]

computeFingerprint :: Text -> IO (Either Text Text)
computeFingerprint keyLine = do
  let argv = ["ssh-keygen", "-lf", "-"]
  eRes <- try (readProcessWithStdin argv (TE.encodeUtf8 keyLine))
            :: IO (Either IOException (ExitCode, Text, Text))
  case eRes of
    Left ioErr -> pure (Left ("ssh-keygen failed: " <> T.pack (show ioErr)))
    Right (ExitSuccess, stdout, _stderr) ->
      case parseSshKeygenFingerprint stdout of
        Nothing -> pure (Left "ssh-keygen returned no fingerprint")
        Just fp -> pure (Right fp)
    Right (ExitFailure n, _stdout, stderr) ->
      pure (Left ("ssh-keygen exited " <> T.pack (show n) <> ": " <> stderr))

-- ---------------------------------------------------------------------------
-- Prompt / append / self-key guard
-- ---------------------------------------------------------------------------

-- | Build the human-facing adoption prompt (frozen copy).
buildAdoptionPrompt :: HostKeyInfo -> Text
buildAdoptionPrompt info = T.unlines
  [ "machine \"" <> subject <> "\" is not yet known."
  , "  host: " <> hkiHost info
  , "  key:  " <> hkiKeyType info <> " " <> hkiFingerprint info
  , "Trust this key? [y/N]"
  ]
  where
    subject = maybe (hkiHost info) machineNameText (hkiMachine info)

-- | Append a key line to the @known_hosts@ file (exact-line dedupe).
appendKeyToKnownHosts :: FilePath -> Text -> IO (Either Text ())
appendKeyToKnownHosts knownHostsPath keyLine = do
  exists <- doesFileExist knownHostsPath
  if not exists
    then do
      let dir = takeDirectory knownHostsPath
      dirExists <- doesDirectoryExist dir
      if not dirExists
        then pure (Left ("known_hosts directory does not exist: " <> T.pack dir))
        else do
          TIO.writeFile knownHostsPath (keyLine <> "\n")
          pure (Right ())
    else do
      existing <- TIO.readFile knownHostsPath
      if keyLine `elem` T.lines existing
        then pure (Right ())
        else do
          TIO.appendFile knownHostsPath (keyLine <> "\n")
          pure (Right ())

-- | Where the harness machine's own sshd host keys live.
newtype HostKeyPaths = HostKeyPaths
  { hkpSystemKeys :: [FilePath]
  }
  deriving stock (Eq, Show)

defaultHostKeyPaths :: HostKeyPaths
defaultHostKeyPaths = HostKeyPaths
  [ "/etc/ssh/ssh_host_ed25519_key.pub"
  , "/etc/ssh/ssh_host_ecdsa_key.pub"
  , "/etc/ssh/ssh_host_rsa_key.pub"
  ]

-- | Does this presented key line match one of the harness's own host keys?
-- Compares the structured key blob (not whole lines).
isSelfHostKey :: HostKeyPaths -> Text -> IO Bool
isSelfHostKey paths presented =
  case presentedBlob presented of
    Nothing   -> pure False
    Just blob -> isSelfKeyBlob paths blob

-- | Does this key blob match any own host key? The own @.pub@ files are
-- @\<type\> \<blob\> [comment]@, so the blob is field 2.
isSelfKeyBlob :: HostKeyPaths -> Text -> IO Bool
isSelfKeyBlob paths blob = do
  ownBlobs <- concat <$> mapM blobsIn (hkpSystemKeys paths)
  pure (blob `elem` ownBlobs)
  where
    blobsIn path = do
      eExists <- try (doesFileExist path) :: IO (Either IOException Bool)
      case eExists of
        Left _      -> pure []
        Right False -> pure []
        Right True  -> do
          eContent <- try (TIO.readFile path) :: IO (Either IOException Text)
          case eContent of
            Left _  -> pure []
            Right t -> pure (mapMaybe pubBlob (T.lines t))

-- | The blob from a presented host-key line. @ssh-keyscan@ is
-- @host type blob@; a bare @.pub@ line is @type blob [comment]@.
presentedBlob :: Text -> Maybe Text
presentedBlob line =
  case T.words (T.strip line) of
    (_host : keyType : blob : _) | looksLikeKeyType keyType -> Just blob
    (keyType : blob : _)         | looksLikeKeyType keyType -> Just blob
    _ -> Nothing

pubBlob :: Text -> Maybe Text
pubBlob line =
  case T.words (T.strip line) of
    (keyType : blob : _) | looksLikeKeyType keyType -> Just blob
    _ -> Nothing

looksLikeKeyType :: Text -> Bool
looksLikeKeyType t = any (`T.isPrefixOf` t)
  ["ssh-", "ecdsa-", "sk-", "rsa-"]

-- ---------------------------------------------------------------------------
-- Process helpers (harness-level IO, never reached by an opcode)
-- ---------------------------------------------------------------------------

readProcessWithStderr :: [String] -> IO (ExitCode, Text, Text)
readProcessWithStderr argv = do
  let (program, args) = case argv of
        (p : as) -> (p, as)
        []       -> ("", [])
      cp = (proc program args)
              { std_in = NoStream, std_out = CreatePipe, std_err = CreatePipe
              }
  withCreateProcess cp $ \_ mOut mErr ph -> do
    outTxt <- maybe (pure "") TIO.hGetContents mOut
    errTxt <- maybe (pure "") TIO.hGetContents mErr
    ec <- waitForProcess ph
    pure (ec, outTxt, errTxt)

readProcessWithStdin :: [String] -> ByteString -> IO (ExitCode, Text, Text)
readProcessWithStdin argv stdinBytes = do
  let (program, args) = case argv of
        (p : as) -> (p, as)
        []       -> ("", [])
      cp = (proc program args)
              { std_in = CreatePipe, std_out = CreatePipe, std_err = CreatePipe
              }
  withCreateProcess cp $ \mIn mOut mErr ph -> do
    case mIn of
      Just hIn -> do
        BS.hPut hIn stdinBytes
        hClose hIn
      Nothing -> pure ()
    outTxt <- maybe (pure "") TIO.hGetContents mOut
    errTxt <- maybe (pure "") TIO.hGetContents mErr
    ec <- waitForProcess ph
    pure (ec, outTxt, errTxt)
