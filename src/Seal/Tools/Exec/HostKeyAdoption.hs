{-# LANGUAGE OverloadedStrings #-}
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

data ConfirmOutcome = Confirmed | Rejected | ConfirmTimedOut
  deriving stock (Eq, Show)

data AdoptionOutcome
  = Adopted
  | Declined
  | TimedOut
  | DifferentKey
  | SelfKeyRefused
  | ProbeFailed
  | AppendFailed
  deriving stock (Eq, Show)

data PinLookup
  = NoPins
  | Pinned [Text]
  | LookupFailed
  deriving stock (Eq, Show)

newtype HostKeyAdoption = HostKeyAdoption
  { hkaAdopt :: SessionId -> MachineName -> SshConfig -> IO AdoptionOutcome
  }

mkHostKeyAdoptionStub :: HostKeyAdoption
mkHostKeyAdoptionStub = HostKeyAdoption { hkaAdopt = \_ _ _ -> pure TimedOut }

mkHostKeyAdoptionFromAction
  :: (SessionId -> MachineName -> SshConfig -> IO AdoptionOutcome)
  -> HostKeyAdoption
mkHostKeyAdoptionFromAction = HostKeyAdoption

data HostKeyInfo = HostKeyInfo
  { hkiMachine :: !(Maybe MachineName)
  , hkiHost    :: !Text
  , hkiKeyType :: !Text
  , hkiKeyLine :: !Text
  , hkiKeyBlob :: !Text
  , hkiFingerprint :: !Text
  }
  deriving stock (Eq, Show)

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

probeHostKey :: SshConfig -> IO (Either Text HostKeyInfo)
probeHostKey cfg = do
  eInfos <- probeHostKeys cfg
  pure $ case eInfos of
    Left why -> Left why
    Right infos -> case chooseHostKey infos of
      Nothing -> Left "ssh-keyscan returned no keys"
      Just info -> Right info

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

sshKeyscanArgv :: SshConfig -> [String]
sshKeyscanArgv cfg =
  let host = T.unpack (getSshHost (scHost cfg))
      port = scPort cfg
      keyTypes = "ed25519,rsa,ecdsa"
      portArg = if port == 22 then [] else ["-p", show port]
  in ["ssh-keyscan", "-T", "10"] <> portArg <> ["-t", keyTypes, "--", host]

extractFirstKeyLine :: Text -> Maybe (Text, Text)
extractFirstKeyLine output = do
  (kt, line, _blob) <- extractFirstKey output
  pure (kt, line)

extractFirstKey :: Text -> Maybe (Text, Text, Text)
extractFirstKey = listToMaybe . extractKeys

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

hostLineParts :: Text -> Maybe (Text, Text)
hostLineParts line =
  case T.words line of
    (_host : keyType : blob : _)
      | looksLikeKeyType keyType -> Just (keyType, blob)
    _ -> Nothing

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

buildAdoptionPrompt :: HostKeyInfo -> Text
buildAdoptionPrompt info = T.unlines
  [ "machine \"" <> subject <> "\" is not yet known."
  , "  host: " <> hkiHost info
  , "  key:  " <> hkiKeyType info <> " " <> hkiFingerprint info
  , "Trust this key? [y/N]"
  ]
  where
    subject = maybe (hkiHost info) machineNameText (hkiMachine info)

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

isSelfHostKey :: HostKeyPaths -> Text -> IO Bool
isSelfHostKey paths presented =
  case presentedBlob presented of
    Nothing   -> pure False
    Just blob -> isSelfKeyBlob paths blob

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
