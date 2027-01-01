{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeApplications #-}
-- | The SSH-agent capability seam — a record-of-IO-actions (mirrors
-- 'Seal.Tools.Exec.Remote.RemoteRunner' and 'Seal.Security.Vault.VaultHandle')
-- so the ssh-agent lifecycle is testable without spawning a real
-- @ssh-agent@ / @ssh-add@ (unit-test-speed; no process spawning in the
-- test suite).
--
-- Security model (one agent per repo, key persists for the harness lifetime):
--
--   * Each unique repo (identified by its vault key) gets its own
--     @ssh-agent -s@ process, started lazily on first use. The agent
--     persists until the harness shuts down (no @-t@ lifetime, no
--     per-op @sahDeleteAll@).
--   * @sahAddKey@ runs @ssh-add <keyfile>@ once per repo (when the agent
--     is first started). The passphrase is supplied via an
--     @SSH_ASKPASS@ helper script + @SSH_ASKPASS_REQUIRE=force@. The
--     helper script reads the passphrase from the @SEAL_ASKPASS_SECRET@
--     environment variable — the script itself contains NO secret, so it
--     can be written to a temp file without violating the "no secret on
--     disk" requirement. The passphrase flows: vault (encrypted at rest)
--     → Haskell process memory → @ssh-add@'s env → askpass helper's
--     inherited env → stdout → @ssh-add@. Never touches disk.
--   * @sahGetAuthEnv@ yields the @SSH_AUTH_SOCK@ / @SSH_AGENT_PID@ env to
--     forward to the untrusted git run (via @ssh -A@ agent forwarding).
--
-- The untrusted machine NEVER sees the keyfile (encrypted or otherwise) —
-- only the forwarded @SSH_AUTH_SOCK@ via @ssh -A@. The agent keeps
-- passwords in memory, not on disk.
module Seal.Tools.Ssh.Agent
  ( SshAgentEnv (..)
  , SshAgentHandle (..)
  , mkRealSshAgentHandle
  , mkFakeSshAgentHandle
  , FakeAgentCall (..)
  , agentCreateProcessCloseFds
  , addKeyCreateProcessCloseFds
  , killCreateProcessCloseFds
  , writeMachineAskpassHelper
  , keyFileNeedsPassphrase
  , keyFileAlgorithm
  , askpassEnvFor
  , askpassSecretEnv
  ) where

import Control.Applicative ((<|>))
import Control.Exception (try)
import Data.Aeson (FromJSON (..), ToJSON (..), object, withObject, (.=), (.:))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Base64 qualified as B64
import Data.ByteString.Char8 qualified as BC
import Data.IORef
import Data.List (isInfixOf, isPrefixOf)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Word (Word32)
import System.Directory (createDirectoryIfMissing, removeFile)
import System.Exit (ExitCode (..))
import System.IO (Handle, hClose, hFlush)
import System.IO.Temp (openBinaryTempFile)
import System.FilePath (takeDirectory)
import System.Posix.Files (setFileMode)
import System.Process
  ( CreateProcess (..), StdStream (..), proc, readCreateProcessWithExitCode
  , waitForProcess, withCreateProcess
  )

data SshAgentEnv = SshAgentEnv
  { saeAuthSock :: String
  , saeAgentPid :: String
  }
  deriving stock (Eq, Show)

instance ToJSON SshAgentEnv where
  toJSON env = object [ "auth_sock" .= saeAuthSock env
                      , "agent_pid" .= saeAgentPid env ]

instance FromJSON SshAgentEnv where
  parseJSON = withObject "SshAgentEnv" $ \o -> do
    sock <- o .: "auth_sock"
    pid  <- o .: "agent_pid"
    pure SshAgentEnv { saeAuthSock = sock, saeAgentPid = pid }

data SshAgentHandle = SshAgentHandle
  { sahStart      :: IO (Either Text SshAgentEnv)
  , sahAddKey     :: SshAgentEnv -> FilePath -> ByteString -> IO (Either Text ())
  , sahDeleteAll  :: SshAgentEnv -> IO ()
  , sahKill       :: SshAgentEnv -> IO ()
  , sahGetAuthEnv :: SshAgentEnv -> [(String, String)]
  }

saeGetAuthEnv :: SshAgentEnv -> [(String, String)]
saeGetAuthEnv env =
  [ ("SSH_AUTH_SOCK", saeAuthSock env)
  , ("SSH_AGENT_PID", saeAgentPid env)
  ]

parseAgentEnv :: String -> Maybe SshAgentEnv
parseAgentEnv out = do
  sock <- findAssign "SSH_AUTH_SOCK"
  pid  <- findAssign "SSH_AGENT_PID"
  Just SshAgentEnv { saeAuthSock = sock, saeAgentPid = pid }
  where
    ls = lines out
    findAssign name =
      let prefix = name <> "="
      in case filter (prefix `isPrefixOf`) ls of
           (l : _) -> Just (takeWhile (/= ';') (drop (length prefix) l))
           []      -> Nothing

mkRealSshAgentHandle :: SshAgentHandle
mkRealSshAgentHandle = SshAgentHandle
  { sahStart = do
      let agentArgv = ["ssh-agent", "-s"]
      eRes <- try @IOError (readProcessCollect agentArgv "")
      pure $ case eRes of
        Left _ioErr -> Left "ssh-agent: failed to start (unreachable)"
        Right (ExitSuccess, out, _err) -> case parseAgentEnv out of
          Nothing -> Left "ssh-agent: could not parse SSH_AUTH_SOCK/SSH_AGENT_PID"
          Just env -> Right env
        Right (ExitFailure _n, _out, _err) -> Left "ssh-agent: non-zero exit"
  , sahAddKey = \env keyfile passphrase -> do
      (askpassPath, askpassCleanup) <- writeAskpassHelper
      let addEnv =
            [ ("SSH_ASKPASS", askpassPath)
            , ("SSH_ASKPASS_REQUIRE", "force")
            , ("SEAL_ASKPASS_SECRET", T.unpack (TE.decodeUtf8Lenient passphrase))
            ] ++ saeGetAuthEnv env
      eRes <- try @IOError (runProcessEnv addEnv "ssh-add" [keyfile] "")
      askpassCleanup
      pure $ case eRes of
        Left _ioErr -> Left "ssh-add: failed to start"
        Right (ExitSuccess, _out, _err) -> Right ()
        Right (ExitFailure _n, _out, err)
          | "Enter passphrase" `isInfixOf` T.unpack err ->
              Left "ssh-add: passphrase rejected (wrong passphrase?)"
          | T.null err -> Left "ssh-add: non-zero exit"
          | otherwise -> Left ("ssh-add: " <> err)
  , sahDeleteAll = \env -> do
      _ <- try @IOError (runProcessEnv (saeGetAuthEnv env) "ssh-add" ["-D"] "")
      pure ()
  , sahKill = \env -> do
      _ <- try @IOError (runProcessEnv (saeGetAuthEnv env) "ssh-agent" ["-k"] "")
      pure ()
  , sahGetAuthEnv = saeGetAuthEnv
  }

agentCreateProcess :: [String] -> CreateProcess
agentCreateProcess argv =
  case argv of
    (p : as) -> mkCloseFds (proc p as)
    []       -> error "agentCreateProcess: empty argv (unreachable)"
  where
    mkCloseFds cp = cp { close_fds = True }

addKeyCreateProcess :: [(String, String)] -> String -> [String] -> CreateProcess
addKeyCreateProcess env program args =
  (proc program args) { close_fds = True, std_in = CreatePipe
                      , std_out = CreatePipe, std_err = CreatePipe
                      , env = Just env }

killCreateProcess :: [(String, String)] -> CreateProcess
killCreateProcess env =
  (proc "ssh-agent" ["-k"]) { close_fds = True
                             , std_in = CreatePipe
                             , std_out = CreatePipe
                             , std_err = CreatePipe
                             , env = Just env }

agentCreateProcessCloseFds :: Bool
agentCreateProcessCloseFds =
  close_fds (agentCreateProcess ["ssh-agent", "-s"])

addKeyCreateProcessCloseFds :: Bool
addKeyCreateProcessCloseFds =
  close_fds (addKeyCreateProcess [] "ssh-add" ["-D"])

killCreateProcessCloseFds :: Bool
killCreateProcessCloseFds = close_fds (killCreateProcess [])

runProcessEnv
  :: [(String, String)] -> String -> [String] -> ByteString
  -> IO (ExitCode, Text, Text)
runProcessEnv env program args stdinBytes = do
  let cp = addKeyCreateProcess env program args
  withCreateProcess cp $ \mIn mOut mErr ph -> do
    case mIn of
      Just hIn -> do
        BS.hPutStr hIn stdinBytes
        hFlush hIn
        hClose hIn
      Nothing -> pure ()
    out <- readHandle mOut
    err <- readHandle mErr
    ec  <- waitForProcess ph
    pure (ec, out, err)
  where
    readHandle :: Maybe Handle -> IO Text
    readHandle Nothing  = pure ""
    readHandle (Just h) = TE.decodeUtf8Lenient <$> BS.hGetContents h

readProcessCollect :: [String] -> String -> IO (ExitCode, String, String)
readProcessCollect argv stdinStr =
  case argv of
    (_ : _) -> readCreateProcessWithExitCode (agentCreateProcess argv) stdinStr
    []       -> error "readProcessCollect: empty argv (unreachable)"

writeAskpassHelper :: IO (FilePath, IO ())
writeAskpassHelper = do
  let script = "#!/bin/sh\necho $SEAL_ASKPASS_SECRET\n"
  (path, h) <- openBinaryTempFile "/tmp" "seal-askpass-"
  BS.hPutStr h (TE.encodeUtf8 (T.pack script))
  hClose h
  setFileMode path 0o700
  let cleanup = do
        _ <- try @IOError (removeFile path)
        pure ()
  pure (path, cleanup)

data FakeAgentCall
  = SahStart
  | SahAddKey FilePath ByteString
  | SahDeleteAll
  | SahKill
  deriving stock (Eq, Show)

mkFakeSshAgentHandle :: IORef [FakeAgentCall] -> SshAgentEnv -> SshAgentHandle
mkFakeSshAgentHandle ref cannedEnv = SshAgentHandle
  { sahStart = do
      modifyIORef' ref (++ [SahStart])
      pure (Right cannedEnv)
  , sahAddKey = \_env keyfile pass -> do
      modifyIORef' ref (++ [SahAddKey keyfile pass])
      pure (Right ())
  , sahDeleteAll = \_env -> do
      modifyIORef' ref (++ [SahDeleteAll])
      pure ()
  , sahKill = \_env -> do
      modifyIORef' ref (++ [SahKill])
      pure ()
  , sahGetAuthEnv = saeGetAuthEnv
  }

writeMachineAskpassHelper :: FilePath -> IO ()
writeMachineAskpassHelper path = do
  createDirectoryIfMissing True (takeDirectory path)
  BS.writeFile path (TE.encodeUtf8 (T.pack "#!/bin/sh\necho $SEAL_ASKPASS_SECRET\n"))
  setFileMode path 0o700

keyFileNeedsPassphrase :: FilePath -> IO Bool
keyFileNeedsPassphrase path = do
  eRes <- try @IOError (readCreateProcessWithExitCode
    (proc "ssh-keygen" ["-y", "-P", "", "-f", path]) "")
  pure $ case eRes of
    Left _                       -> False
    Right (ExitSuccess, _, _)    -> False
    Right (ExitFailure _, _, err) -> "passphrase" `isInfixOf` err

keyFileAlgorithm :: ByteString -> Maybe Text
keyFileAlgorithm bs = parseBlob bs <|> (decodePemArmor bs >>= parseBlob)
  where
    parseBlob raw = do
      rest0 <- BS.stripPrefix "openssh-key-v1\0" raw
      (_, rest1) <- getLenString rest0
      (_, rest2) <- getLenString rest1
      (_, rest3) <- getLenString rest2
      (_, rest4) <- getWord32BE rest3
      (pubBlob, _) <- getLenString rest4
      (alg, _) <- getLenString pubBlob
      if BS.null alg then Nothing else either (const Nothing) Just (TE.decodeUtf8' alg)

    decodePemArmor raw = do
      body <- pemBody raw
      either (const Nothing) Just (B64.decode body)

    pemBody raw = do
      let ls = BC.lines raw
      (_, afterBegin) <- dropThroughBegin ls
      let content = takeWhile (not . isEnd) afterBegin
      if null content then Nothing else Just (BS.intercalate "" (map BC.strip content))
      where
        dropThroughBegin [] = Nothing
        dropThroughBegin (l : rest)
          | "-----BEGIN OPENSSH PRIVATE KEY-----" `BS.isPrefixOf` l = Just (BS.empty, rest)
          | otherwise = dropThroughBegin rest
        isEnd l = "-----END OPENSSH PRIVATE KEY-----" `BS.isPrefixOf` l

getWord32BE :: ByteString -> Maybe (Word32, ByteString)
getWord32BE b
  | BS.length b < 4 = Nothing
  | otherwise =
      let (h, t) = BS.splitAt 4 b
          w = foldl' (\acc x -> acc * 256 + fromIntegral x) (0 :: Word32) (BS.unpack h)
      in Just (w, t)

getLenString :: ByteString -> Maybe (ByteString, ByteString)
getLenString b = do
  (n, rest) <- getWord32BE b
  let len = fromIntegral n
  if BS.length rest < len then Nothing else Just (BS.splitAt len rest)

askpassEnvFor :: FilePath -> [(String, String)]
askpassEnvFor helper =
  [ ("SSH_ASKPASS", helper)
  , ("SSH_ASKPASS_REQUIRE", "force")
  ]

askpassSecretEnv :: Text -> [(String, String)]
askpassSecretEnv passphrase = [("SEAL_ASKPASS_SECRET", T.unpack passphrase)]
