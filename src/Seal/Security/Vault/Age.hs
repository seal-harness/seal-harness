{-# LANGUAGE OverloadedStrings #-}
module Seal.Security.Vault.Age
  ( VaultError (..)
  , VaultEncryptor (..)
  , AgeRecipient (..)
  , AgeIdentity (..)
  , mkAgeRecipient
  , ageEncryptArgs
  , ageDecryptArgs
  , mkAgeEncryptor
  , mkMockEncryptor
  , mkFailingEncryptor
  ) where

import Control.Exception (IOException, try)
import Data.Bits (xor)
import Data.Char (isAsciiLower, isDigit)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Exit (ExitCode (..))
import System.IO (hClose, hFlush)
import System.Process
  ( CreateProcess (..), StdStream (..), proc, waitForProcess, withCreateProcess )

-- | Run a process with a strict 'ByteString' stdin, capturing stdout and
-- stderr as strict 'ByteString's. Used by the age encrypt/decrypt seam
-- where the payload is binary (ciphertext) and must not be round-tripped
-- through 'String'. Closes all handles and waits for the child before
-- returning.
readProcessBinary :: FilePath -> [String] -> ByteString
                 -> IO (ExitCode, ByteString, ByteString)
readProcessBinary cmdPath args input =
  withCreateProcess
    ( (proc cmdPath args)
        { std_in = CreatePipe, std_out = CreatePipe, std_err = CreatePipe }
    ) $ \mIn mOut mErr ph -> do
      (hIn, hOut, hErr) <- case (mIn, mOut, mErr) of
        (Just a, Just b, Just c) -> pure (a, b, c)
        _ -> error "readProcessBinary: pipe creation failed (unreachable)"
      BS.hPutStr hIn input
      hFlush hIn
      hClose hIn
      out <- BS.hGetContents hOut
      err <- BS.hGetContents hErr
      ec  <- waitForProcess ph
      let !_ = BS.length out
          !_ = BS.length err
      pure (ec, out, err)

data VaultError
  = VaultLocked
  | VaultNotFound
  | VaultAlreadyExists
  | VaultKeyNotFound Text
  | VaultBackendError Text
  deriving stock (Eq, Show)

newtype AgeRecipient = AgeRecipient Text deriving stock (Eq, Show)
newtype AgeIdentity  = AgeIdentity  Text deriving stock (Eq, Show)

mkAgeRecipient :: Text -> Either Text AgeRecipient
mkAgeRecipient raw
  | T.null t = Left "recipient is empty"
  | T.length t > 512 = Left "recipient is implausibly long"
  | T.head t == '-' = Left "recipient must not start with '-'"
  | "age1" `T.isPrefixOf` t = checkRest (T.drop 4 t)
  | otherwise = Left "recipient must start with \"age1\""
  where
    t = T.strip raw
    checkRest rest
      | T.null rest = Left "recipient is truncated"
      | T.all isBech32Char rest = Right (AgeRecipient t)
      | otherwise = Left "recipient has characters outside the age alphabet"
    isBech32Char c = isAsciiLower c || isDigit c

ageEncryptArgs :: AgeRecipient -> [String]
ageEncryptArgs (AgeRecipient recipient) = ["--encrypt", "--recipient=" <> T.unpack recipient]

ageDecryptArgs :: AgeIdentity -> [String]
ageDecryptArgs (AgeIdentity identity) = ["--decrypt", "--identity=" <> T.unpack identity]

data VaultEncryptor = VaultEncryptor
  { veEncrypt :: ByteString -> IO (Either VaultError ByteString)
  , veDecrypt :: ByteString -> IO (Either VaultError ByteString)
  }

mkAgeEncryptor :: AgeRecipient -> AgeIdentity -> IO (Either VaultError VaultEncryptor)
mkAgeEncryptor recipient identity =
  case (mkAgeRecipient (recipientText recipient), validateAgeIdentity identity) of
    (Left err, _) -> pure (Left (VaultBackendError ("invalid recipient: " <> err)))
    (_, Left err) -> pure (Left (VaultBackendError ("invalid identity path: " <> err)))
    (Right _, Right ()) -> do
      versionResult <- try @IOException (callProcessNoOutput "age" ["--version"])
      case versionResult of
        Right ExitSuccess ->
          pure (Right VaultEncryptor
            { veEncrypt = run (ageEncryptArgs recipient)
            , veDecrypt = run (ageDecryptArgs identity)
            })
        _ -> pure notInstalled
  where
    recipientText (AgeRecipient t) = t
    notInstalled =
      Left (VaultBackendError "age not installed; see https://age-encryption.org")
    run :: [String] -> ByteString -> IO (Either VaultError ByteString)
    run args input = do
      (code, out, err) <- readProcessBinary "age" args input
      pure $ case code of
        ExitSuccess   -> Right out
        ExitFailure _ -> Left (VaultBackendError (TE.decodeUtf8Lenient err))

validateAgeIdentity :: AgeIdentity -> Either Text ()
validateAgeIdentity (AgeIdentity path) = do
  let t = T.strip path
  if T.null t then Left "identity path is empty" else Right ()
  if T.head t == '-' then Left "identity path must not start with '-'" else Right ()
  if not (T.isPrefixOf "/" t) then Left "identity path must be absolute" else Right ()
  if T.any (\c -> c < ' ' || c == '\DEL') t
    then Left "identity path contains a control character"
    else Right ()

callProcessNoOutput :: FilePath -> [String] -> IO ExitCode
callProcessNoOutput cmdPath args =
  withCreateProcess ((proc cmdPath args) { std_out = NoStream, std_err = NoStream }) $
    \_ _ _ ph -> waitForProcess ph

mkMockEncryptor :: VaultEncryptor
mkMockEncryptor = VaultEncryptor
  { veEncrypt = pure . Right . BS.map (`xor` 0xAB)
  , veDecrypt = pure . Right . BS.map (`xor` 0xAB)
  }

mkFailingEncryptor :: VaultError -> VaultEncryptor
mkFailingEncryptor e = VaultEncryptor
  { veEncrypt = const (pure (Left e))
  , veDecrypt = const (pure (Left e))
  }
