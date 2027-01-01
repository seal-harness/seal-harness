{-# LANGUAGE OverloadedStrings #-}
{-# OPTIONS_GHC -Wno-partial-fields #-}
module Seal.Vault.Backend
  ( VaultKeyBackend (..)
  , ResolvedKey (..)
  , KeySetupFailure (..)
  , detectAgePlugins
  , filterPluginNames
  , parsePluginRecipient
  , setupLocalAgeKey
  , setupYubiKey
  , setupYubiKeyCore
  , yubiCommandFor
  , setupUserSupplied
  , setupUserSuppliedFrom
  , parseUnlockMode
  , resolveEncryptor
  , readProcessNoInput
  ) where

import Control.Exception (IOException, try)
import Data.ByteString qualified as BS
import Data.Either (fromRight)
import Data.Char (isDigit)
import Data.List (isPrefixOf, nub, sort, stripPrefix)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Directory
  ( doesPathExist, findExecutable, getHomeDirectory, listDirectory )
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..))
import System.FilePath (splitSearchPath, (</>))
import System.Posix.Files (setFileMode)
import System.Process
  ( CreateProcess (..), StdStream (..), proc, waitForProcess, withCreateProcess )

import Seal.Channel.Caps (AskPrompt (..), ChannelCaps (..))
import Seal.Handles.AskReply (AskKind (..))
import Seal.Config.Security (SecurityConfig (..))
import Seal.Config.Paths (SealPaths (..))
import Seal.Security.Path
  ( KeysRoot, PathError (PathInsecureMode), ensureKeysRoot, getSafeKeyPath
  , mkSafeKeyPath )
import Seal.Security.Vault (UnlockMode (..))
import Seal.Security.Vault.Age
  ( AgeIdentity (..)
  , AgeRecipient (..)
  , VaultEncryptor
  , VaultError (..)
  , mkAgeEncryptor
  )
import Seal.Vault.IdentityPath (VaultIdentityPath, vaultIdentityPathText)

readProcessNoInput :: FilePath -> [String] -> IO (ExitCode, BS.ByteString, BS.ByteString)
readProcessNoInput cmdPath args =
  withCreateProcess
    ( (proc cmdPath args)
        { std_in = NoStream, std_out = CreatePipe, std_err = CreatePipe }
    ) $ \_ mOut mErr ph -> do
      (hOut, hErr) <- case (mOut, mErr) of
        (Just a, Just b) -> pure (a, b)
        _ -> error "readProcessNoInput: pipe creation failed (unreachable)"
      out <- BS.hGetContents hOut
      err <- BS.hGetContents hErr
      ec  <- waitForProcess ph
      let !_ = BS.length out
          !_ = BS.length err
      pure (ec, out, err)

data VaultKeyBackend
  = LocalAgeKey
  | YubiKey { ykTouchRequired :: Bool }
  | UserSupplied
  deriving stock (Eq, Show)

data ResolvedKey = ResolvedKey
  { rkRecipient :: Text
  , rkIdentity :: Text
  , rkKeyType :: Text
  } deriving stock (Eq, Show)

data KeySetupFailure
  = KeySetupMissing Text
  | KeySetupNeedsTty Text
  | KeySetupFailed Text
  deriving stock (Eq, Show)

filterPluginNames :: [FilePath] -> [Text]
filterPluginNames names =
  [ T.pack (drop prefixLen n)
  | n <- names
  , pluginPrefix `isPrefixOf` n
  ]
  where
    pluginPrefix = "age-plugin-"
    prefixLen    = length pluginPrefix

detectAgePlugins :: IO [Text]
detectAgePlugins = do
  mPath    <- lookupEnv "PATH"
  let dirs  = maybe [] splitSearchPath mPath
  allNames <- traverse safeList dirs
  pure (sort (nub (concatMap filterPluginNames allNames)))
  where
    safeList d = do
      r <- try @IOException (listDirectory d)
      pure (fromRight [] r)

-- | First available relative key-file name under the keys directory, of the
-- form @<base><ext>@, @<base>-1<ext>@, @<base>-2<ext>@, … A newly generated key
-- is always written to a name that does not yet exist, so setup NEVER
-- overwrites an identity file that an existing vault still depends on: key
-- rotation must keep the old key intact in order to decrypt the current vault.
freshKeyName :: FilePath -> String -> String -> IO FilePath
freshKeyName keysDir base ext = go (0 :: Int)
  where
    go n = do
      let rel = base <> (if n == 0 then "" else "-" <> show n) <> ext
      taken <- doesPathExist (keysDir </> rel)
      if taken then go (n + 1) else pure rel

setupLocalAgeKey :: SealPaths -> Text -> IO (Either Text ResolvedKey)
setupLocalAgeKey paths name = do
  keysRoot <- ensureKeysRoot (spKeys paths)
  rel      <- freshKeyName (spKeys paths) (T.unpack name) ".identity"
  pathRes  <- mkSafeKeyPath keysRoot rel
  case pathRes of
    Left err       -> pure (Left (T.pack (show err)))
    Right safePath -> do
      let identPath = getSafeKeyPath safePath
      (exitCode, _stdout, stderrBs) <-
        readProcessNoInput "age-keygen" ["-o", identPath]
      case exitCode of
        ExitFailure n ->
          pure (Left ("age-keygen exited with code " <> T.pack (show n)))
        ExitSuccess -> do
          let stderrText = TE.decodeUtf8Lenient stderrBs
          case parseAgePublicKey stderrText of
            Nothing  -> pure (Left "age-keygen: could not parse public key from stderr")
            Just pub -> do
              setFileMode identPath 0o600
              pure (Right ResolvedKey
                { rkRecipient = pub
                , rkIdentity  = T.pack identPath
                , rkKeyType   = "x25519"
                })

setupYubiKey
  :: SealPaths -> Text -> Bool -> Bool -> ChannelCaps
  -> IO (Either Text ResolvedKey)
setupYubiKey paths name touchRequired pinRequired caps = do
  mPlugin <- findExecutable "age-plugin-yubikey"
  case mPlugin of
    Nothing ->
      pure (Left "age-plugin-yubikey not found on PATH")
    Just _ -> do
      keysRoot <- ensureKeysRoot (spKeys paths)
      rel      <- freshKeyName (spKeys paths) (T.unpack name) ".yubikey.txt"
      pathRes  <- mkSafeKeyPath keysRoot rel
      case pathRes of
        Left err -> pure (Left (T.pack (show err)))
        Right safePath -> do
          let identPath   = getSafeKeyPath safePath
              touchPolicy = if touchRequired then "always" else "never"
              pinPolicy   = if pinRequired then "once" else "never"
          (exitCode, stdoutBs, _) <-
            readProcessNoInput "age-plugin-yubikey"
              [ "--generate"
              , "--touch-policy", touchPolicy
              , "--pin-policy", pinPolicy
              ]
          let stdoutText = TE.decodeUtf8Lenient stdoutBs
          mRecipient <-
            if exitCode == ExitSuccess && not (T.null (T.strip stdoutText))
              then do
                BS.writeFile identPath (TE.encodeUtf8 stdoutText)
                setFileMode identPath 0o600
                pure (Right (parsePluginRecipient stdoutText))
              else do
                ccSend caps
                  ("age-plugin-yubikey requires interactive input. Run:\n"
                   <> "    age-plugin-yubikey --generate --touch-policy "
                   <> T.pack touchPolicy <> " --pin-policy " <> T.pack pinPolicy
                   <> " > " <> T.pack identPath)
                _ <- ccPrompt caps (AskPrompt "Press Enter once the command has completed" [] AkAskHuman)
                rawE <- try @IOException (BS.readFile identPath)
                case rawE of
                  Left e ->
                    pure (Left ("age-plugin-yubikey: identity file not readable: "
                                 <> T.pack (show e)))
                  Right raw -> do
                    setFileMode identPath 0o600
                    pure (Right (parsePluginRecipient (TE.decodeUtf8Lenient raw)))
          case mRecipient of
            Left ioErr       -> pure (Left ioErr)
            Right Nothing    -> pure (Left "age-plugin-yubikey: could not parse recipient line")
            Right (Just pub) ->
              pure (Right ResolvedKey
                { rkRecipient = pub
                , rkIdentity  = T.pack identPath
                , rkKeyType   = "yubikey"
                })

setupUserSupplied :: ChannelCaps -> IO (Either Text ResolvedKey)
setupUserSupplied caps = do
  recipient <- ccPrompt caps (AskPrompt "Recipient (age1\x2026): " [] AkAskHuman)
  identity  <- ccPrompt caps (AskPrompt "Identity file path: " [] AkAskHuman)
  pure (Right ResolvedKey
    { rkRecipient = T.strip recipient
    , rkIdentity  = T.strip identity
    , rkKeyType   = "user"
    })

setupUserSuppliedFrom
  :: AgeRecipient -> VaultIdentityPath -> Either Text ResolvedKey
setupUserSuppliedFrom (AgeRecipient recipient) identity =
  Right ResolvedKey
    { rkRecipient = recipient
    , rkIdentity  = T.pack (vaultIdentityPathText identity)
    , rkKeyType   = "user"
    }

parseUnlockMode :: Maybe Text -> UnlockMode
parseUnlockMode (Just "startup")    = UnlockStartup
parseUnlockMode (Just "per_access") = UnlockPerAccess
parseUnlockMode _                   = UnlockOnDemand

resolveEncryptor :: SecurityConfig -> IO (Either VaultError VaultEncryptor)
resolveEncryptor fc =
  case (scVaultRecipient fc, scVaultIdentity fc) of
    (Just r, Just i) ->
      mkAgeEncryptor (AgeRecipient r) (AgeIdentity i)
    (Nothing, _) ->
      pure (Left (VaultBackendError "vault not configured: missing vault_recipient"))
    (_, Nothing) ->
      pure (Left (VaultBackendError "vault not configured: missing vault_identity"))

parseAgePublicKey :: Text -> Maybe Text
parseAgePublicKey txt =
  case filter (T.isPrefixOf "Public key: ") (T.lines txt) of
    []       -> Nothing
    (line:_) -> Just (T.drop (T.length "Public key: ") line)

setupYubiKeyCore
  :: SealPaths -> Text -> Bool -> Bool -> IO (Either KeySetupFailure ResolvedKey)
setupYubiKeyCore paths name touchRequired pinRequired = do
  keysRoot <- ensureKeysRoot (spKeys paths)
  adopted <- adoptExistingYubiKey keysRoot (spKeys paths) (T.unpack name)
  case adopted of
    Just key -> pure (Right key)
    Nothing -> do
      mPlugin <- findExecutable "age-plugin-yubikey"
      case mPlugin of
        Nothing -> pure (Left (KeySetupMissing "age-plugin-yubikey"))
        Just _ -> do
          rel      <- freshKeyName (spKeys paths) (T.unpack name) ".yubikey.txt"
          pathRes  <- mkSafeKeyPath keysRoot rel
          case pathRes of
            Left err -> pure (Left (KeySetupFailed (T.pack (show err))))
            Right safePath -> do
              let identPath   = getSafeKeyPath safePath
                  touchPolicy = if touchRequired then "always" else "never"
                  pinPolicy   = if pinRequired then "once" else "never"
              (exitCode, stdoutBs, stderrBs) <-
                readProcessNoInput "age-plugin-yubikey"
                  [ "--generate"
                  , "--touch-policy", touchPolicy
                  , "--pin-policy", pinPolicy
                  ]
              let stdoutText = TE.decodeUtf8Lenient stdoutBs
              if exitCode == ExitSuccess && not (T.null (T.strip stdoutText))
                then case parsePluginRecipient stdoutText of
                  Nothing -> pure (Left (KeySetupFailed
                    ("age-plugin-yubikey: could not parse a recipient line from its output; "
                     <> TE.decodeUtf8Lenient stderrBs)))
                  Just pub -> do
                    BS.writeFile identPath (TE.encodeUtf8 stdoutText)
                    setFileMode identPath 0o600
                    pure (Right ResolvedKey
                      { rkRecipient = pub
                      , rkIdentity  = T.pack identPath
                      , rkKeyType   = "yubikey"
                      })
                else do
                  home <- getHomeDirectory
                  pure (Left (KeySetupNeedsTty
                    (yubiCommandFor home identPath touchPolicy pinPolicy)))

adoptExistingYubiKey :: KeysRoot -> FilePath -> FilePath -> IO (Maybe ResolvedKey)
adoptExistingYubiKey keysRoot keysDir name = do
  listed <- try @IOException (listDirectory keysDir)
  let candidates = sort (filter (isYubiCandidate name) (fromRight [] listed))
  firstAdoptable candidates
  where
    firstAdoptable [] = pure Nothing
    firstAdoptable (candidate : rest) = do
      accepted <- acceptCandidate candidate
      case accepted of
        Nothing -> firstAdoptable rest
        Just safePath -> do
          let identPath = getSafeKeyPath safePath
          parsed <- readRecipient identPath
          case parsed of
            Nothing -> firstAdoptable rest
            Just pub -> pure (Just ResolvedKey
              { rkRecipient = pub
              , rkIdentity  = T.pack identPath
              , rkKeyType   = "yubikey"
              })
    acceptCandidate candidate = do
      pathRes <- mkSafeKeyPath keysRoot candidate
      case pathRes of
        Right safePath -> pure (Just safePath)
        Left (PathInsecureMode p) -> do
          tightened <- try @IOException (setFileMode p 0o600)
          case tightened of
            Left _ -> pure Nothing
            Right () -> either (const Nothing) Just <$> mkSafeKeyPath keysRoot candidate
        Left _ -> pure Nothing
    readRecipient path = do
      raw <- try @IOException (BS.readFile path)
      pure $ either (const Nothing)
        (parsePluginRecipient . TE.decodeUtf8Lenient) raw

isYubiCandidate :: FilePath -> FilePath -> Bool
isYubiCandidate name candidate =
  case T.stripSuffix ".yubikey.txt" (T.pack candidate) of
    Nothing -> False
    Just stemText ->
      let stem = T.unpack stemText
      in stem == name || case stripPrefix (name <> "-") stem of
          Just suffix -> not (null suffix) && all isDigit suffix
          Nothing -> False

yubiCommandFor :: FilePath -> FilePath -> String -> String -> Text
yubiCommandFor home identPath touchPolicy pinPolicy =
  T.unwords
    [ "age-plugin-yubikey --generate"
    , "--touch-policy", T.pack touchPolicy
    , "--pin-policy", T.pack pinPolicy
    , ">", renderShellTarget home identPath
    ]

renderShellTarget :: FilePath -> FilePath -> Text
renderShellTarget home path = case stripPrefix (home <> "/") path of
  Just rest
    | isShellSafeWord rest -> "~/" <> T.pack rest
    | otherwise -> "\"$HOME/" <> T.pack (escapeDouble rest) <> "\""
  Nothing -> "'" <> T.pack (escapeSingle path) <> "'"

isShellSafeWord :: FilePath -> Bool
isShellSafeWord = all (`elem` safeChars)
  where
    safeChars = ['a' .. 'z'] ++ ['A' .. 'Z'] ++ ['0' .. '9'] ++ "/._-+"

escapeDouble :: String -> String
escapeDouble = concatMap escapeChar
  where
    escapeChar c
      | c `elem` ['\\', '"', '$', '`'] = ['\\', c]
      | otherwise = [c]

escapeSingle :: String -> String
escapeSingle = concatMap (\c -> if c == '\'' then "'\\''" else [c])

parsePluginRecipient :: Text -> Maybe Text
parsePluginRecipient txt =
  case filter isRecipientLine (T.lines txt) of
    []       -> Nothing
    (line:_) ->
      let value = T.strip (T.drop 1 (T.dropWhile (/= ':') (labelOf line)))
      in if T.null value then Nothing else Just value
  where
    labelOf l = T.stripStart (T.dropWhile (== '#') (T.stripStart l))
    isRecipientLine l = "recipient:" `T.isPrefixOf` T.toCaseFold (labelOf l)
