{-# LANGUAGE OverloadedStrings #-}
{-# OPTIONS_GHC -Wno-partial-fields #-}
-- | Vault key-backend selection and setup. Produces a ResolvedKey (recipient +
-- identity path) from whichever backend the user chooses; converts it into a
-- live VaultEncryptor via the Phase 1 mkAgeEncryptor seam.
module Seal.Vault.Backend
  ( VaultKeyBackend (..)
  , ResolvedKey (..)
  , KeySetupFailure (..)
  , detectAgePlugins
  , filterPluginNames    -- exported for testing
  , parsePluginRecipient -- exported for testing
  , setupLocalAgeKey
  , setupYubiKey
  , setupYubiKeyCore     -- non-interactive core shared with the web wizard
  , yubiCommandFor       -- exported for testing
  , setupUserSupplied
  , setupUserSuppliedFrom
  , parseUnlockMode
  , resolveEncryptor
  , readProcessNoInput   -- exported for test reuse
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

-- | Run a process with no stdin, capturing stdout and stderr as strict
-- 'ByteString's. Used by the age-keygen / age-plugin-yubikey setup seams
-- (their output may carry non-ASCII recipient strings).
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

-- ---------------------------------------------------------------------------
-- Types
-- ---------------------------------------------------------------------------

data VaultKeyBackend
  = LocalAgeKey
  | YubiKey { ykTouchRequired :: Bool }
  | UserSupplied
  deriving stock (Eq, Show)

data ResolvedKey = ResolvedKey
  { rkRecipient :: Text   -- age1... / age1yubikey1...
  , rkIdentity :: Text   -- absolute path to identity file
  , rkKeyType :: Text   -- "x25519" | "yubikey" | "user"
  } deriving stock (Eq, Show)

-- | Why a non-interactive key setup failed.
--
-- Kept as a sum type rather than a message so the web wizard can map each
-- class to the right response: a missing binary is "install it", a plugin that
-- wanted stdin is "run this command in a terminal", anything else is a 500-ish
-- failure. The 'Text' payloads are for the log; only 'KeySetupNeedsTty'\'s
-- command is ever shown to a user.
data KeySetupFailure
  = KeySetupMissing Text
    -- ^ The tool is not on PATH (the payload is the binary name).
  | KeySetupNeedsTty Text
    -- ^ The plugin needs a terminal; the payload is the runnable command.
  | KeySetupFailed Text
    -- ^ Anything else; the payload is the tool's own output.
  deriving stock (Eq, Show)

-- ---------------------------------------------------------------------------
-- Plugin detection
-- ---------------------------------------------------------------------------

-- | Pure helper: given the filenames in one directory, return the plugin suffixes.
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

-- ---------------------------------------------------------------------------
-- Backend setup
-- ---------------------------------------------------------------------------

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

-- | Generate (or reuse) a YubiKey-backed age identity.
--
-- @touchRequired@ -> @--touch-policy always|never@.
-- @pinRequired@   -> @--pin-policy   once|never@. Choosing @never@ means
-- decryption needs no PIN (only the token present, plus a touch if required);
-- choosing @once@ (the age-plugin-yubikey default) prompts for the PIN once per
-- decrypt session.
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
                -- TTY fallback: instruct user and wait for manual completion.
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

-- | The non-interactive form of 'setupUserSupplied': already-validated
-- credentials in, a 'ResolvedKey' out. The web wizard parses its body through
-- 'mkAgeRecipient' and 'mkVaultIdentityPath' first, so by the time this runs
-- neither value can carry an option-injection prefix or a control character.
setupUserSuppliedFrom
  :: AgeRecipient -> VaultIdentityPath -> Either Text ResolvedKey
setupUserSuppliedFrom (AgeRecipient recipient) identity =
  Right ResolvedKey
    { rkRecipient = recipient
    , rkIdentity  = T.pack (vaultIdentityPathText identity)
    , rkKeyType   = "user"
    }

-- ---------------------------------------------------------------------------
-- Unlock mode + encryptor resolution
-- ---------------------------------------------------------------------------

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

-- ---------------------------------------------------------------------------
-- Internal parsers
-- ---------------------------------------------------------------------------

-- | Parse "Public key: age1..." from age-keygen stderr.
-- age-keygen always emits exactly this line (capital P, no '#' prefix).
parseAgePublicKey :: Text -> Maybe Text
parseAgePublicKey txt =
  case filter (T.isPrefixOf "Public key: ") (T.lines txt) of
    []       -> Nothing
    (line:_) -> Just (T.drop (T.length "Public key: ") line)

-- | The non-interactive core of 'setupYubiKey': no 'ChannelCaps', no prompt,
-- no waiting. The web wizard cannot answer a terminal prompt, so a plugin that
-- wants one is reported as 'KeySetupNeedsTty' together with the exact command
-- the operator should run.
--
-- A key file left behind by that terminal command is adopted on the next
-- attempt: the wizard's Re-check re-sends this backend, the file under the keys
-- directory parses, and setup finishes without touching the token again. An
-- adoptable file is checked before 'findExecutable', so the completion path
-- does not depend on the plugin staying on the gateway's PATH.
--
-- The identity file it writes is @0600@ under the keys directory (mode 0700).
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

-- | Adopt the identity file the TTY fallback command wrote. Only files named
-- like 'freshKeyName''s output for this backend (@\<name\>.yubikey.txt@,
-- @\<name\>-1.yubikey.txt@, …) and containing a parseable @Recipient:@ line
-- qualify, so unrelated key material is never picked up. Names are sorted, so
-- the choice is deterministic when several attempts left several files.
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
    -- The shell command writes the file under the operator's umask, usually
    -- 0644. A confined-but-loose file is tightened to 0600 and re-validated;
    -- anything that escapes the keys root is never touched.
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

-- | The command the operator runs by hand when the plugin needs a TTY. The
-- path is rendered in tilde form when it is under the user's home, because
-- that is the form that stays readable in an error body and is still runnable
-- from the operator's own shell.
--
-- A tilde only expands when the shell sees it unquoted, so the default
-- @~/.seal/keys/…@ form is emitted bare. A path that needs quoting (a
-- @SEAL_HOME@ with a space) uses the double-quoted @\"\$HOME/…\"@ form, which
-- keeps expansion while still being one word; a path outside @\$HOME@ is
-- single-quoted absolute.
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

-- | Parse the recipient (public key) from age-plugin-yubikey @--generate@
-- output. The recipient appears on a comment line such as
-- @#    Recipient: age1yubikey1...@. age-plugin-yubikey RIGHT-ALIGNS its
-- comment labels, so the number of spaces between @#@ and the label varies
-- between lines; we therefore strip the leading @#@ and surrounding whitespace
-- before matching the label (case-insensitively per the age plugin spec) and
-- take everything after the first @:@.
parsePluginRecipient :: Text -> Maybe Text
parsePluginRecipient txt =
  case filter isRecipientLine (T.lines txt) of
    []       -> Nothing
    (line:_) ->
      let value = T.strip (T.drop 1 (T.dropWhile (/= ':') (labelOf line)))
      in if T.null value then Nothing else Just value
  where
    -- Drop a leading @#@ comment marker and the surrounding alignment spaces,
    -- leaving the label, e.g. @"Recipient: age1yubikey1..."@.
    labelOf l = T.stripStart (T.dropWhile (== '#') (T.stripStart l))
    isRecipientLine l = "recipient:" `T.isPrefixOf` T.toCaseFold (labelOf l)
