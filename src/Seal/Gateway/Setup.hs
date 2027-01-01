{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.Setup
  ( maxSetupBodyBytes
  , collectBodyLimited
  , setupJson
  , setupJsonNoStore
  , setupErr
  , SetupDeps (..)
  , stubSetupDeps
  , SetupEnv (..)
  , handleSetupState
  , handleVaultCreate
  , handleVaultReopen
  , handleVaultUseKey
  , handleVaultStartOver
  , handleSetupLocalExecution
  , handleProviderTest
  ) where

import Control.Monad (void, when)
import Control.Exception (SomeException, try)
import Data.Aeson (Value, object, withObject, (.:), (.:?), (.=))
import Data.Aeson qualified as A
import Data.Aeson.Types (Parser, parseMaybe)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.CaseInsensitive qualified as CI
import Data.IORef (IORef, readIORef, writeIORef)
import Control.Concurrent.MVar (withMVar)
import Data.Either (fromRight)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import GHC.Clock (getMonotonicTimeNSec)
import Network.HTTP.Types
  ( Header, HeaderName, Status, hContentType, status200, status201, status400
  , status409, status413, status415, status422, status500 )
import Network.Wai (Request, Response, getRequestBodyChunk, requestHeaders, responseLBS)
import System.Directory (doesFileExist)
import System.FilePath (takeDirectory, takeFileName)

import Seal.Config.File
  ( RuntimeConfig (..), defaultRuntimeConfig, loadRuntimeConfig )
import Seal.Gateway.ApiError (ApiErrorCode (..), codeForStatus)
import Seal.Config.Machines
  ( MachinesConfig (..), machineNameText, loadMachinesConfig
  , reachedMachines, resolveMachines, saveMachinesConfig )
import Seal.Gateway.Setup.Build (hardenBuild)
import Seal.Gateway.MachineKeys
  ( machineKeysLock, recoverPendingMachineKeyPromotions, sweepPendingMachineKeys )
import Seal.Config.Paths (SealPaths (..), vaultFilePath)
import Seal.Config.Security
  ( SecurityConfig (..), UntrustedExecFileConfig (..), LocalExecutionRefusal (..)
  , allowLocalhostFromSecurity, defaultSecurityConfig, loadSecurityConfig )
import Seal.Core.Types (ModelId (..))
import Seal.Providers.Class
  ( KeyCheck (..), Provider (checkKey, modelListAsksProvider), SomeProvider (..) )
import Seal.Providers.OllamaReadiness (OllamaReadiness (..), readinessWire)
import Seal.Providers.Registry
  ( KnownProvider, customProviderNames, listSome, parseProvider
  , resolveDefaultModelForName )
import Seal.Providers.ListedModels (ListedModels (..), capListed, noListedModels)
import Seal.Security.Vault
  ( UnlockMode (UnlockStartup, UnlockOnDemand), VaultConfig (..), VaultHandle (..)
  , openVault )
import Seal.Security.Vault.Age
  ( AgeIdentity (..), AgeRecipient (..), VaultError (..) )
import Seal.SourceControl.AccessCheck (AccessResult, BranchesResult)
import Seal.SourceControl.Registry (RepoRegistryHandle (..))
import Seal.SourceControl.Repo (SourceRepo)
import Seal.Setup.State
  ( LocalExecution (..), ProviderCard (..), SetupInputs (..), SetupState (..)
  , SetupStep (..), StepStatus (..), deriveSetupState )
import Seal.Vault.Backend (parseUnlockMode)
import Seal.Vault.IdentityPath (mkVaultIdentityPath)
import Seal.Vault.Provision
  ( ProvisionDeps (..), ProvisionError (..), ProvisionOutcome (..)
  , RecoveryKey (..), SetupEncryptor (..), SetupKeygen (..), VaultSpec (..)
  , parseVaultSpec, provisionExistingKey, provisionVault
  , renderProvisionError, startOverVault, withSetupLock )
import Seal.Transcript.TurnFailure
  ( FailureCause (..), causeWire, classifyProviderError, headlineFor )

data SetupDeps = SetupDeps
  { sdProvision       :: ProvisionDeps
  , sdResolveProvider :: Text -> ModelId -> IO (Either Text SomeProvider)
  , sdListedModels    :: ListedModels
  , sdCheckRepo       :: SourceRepo -> IO (Either VaultError AccessResult)
  , sdRepoBranches    :: SourceRepo -> IO (Either VaultError BranchesResult)
  , sdRecordLocalExecution :: Bool -> IO (Either Text (Either LocalExecutionRefusal Bool))
  }

data SetupEnv = SetupEnv
  { sePaths        :: SealPaths
  , seHandleRef    :: IORef (Maybe VaultHandle)
  , seConfigPath   :: FilePath
  , seSecurityPath :: FilePath
  , seProviders    :: IO [KnownProvider]
  , seOllamaReadiness :: Text -> IO OllamaReadiness
  , seDeps         :: SetupDeps
  , seRepoRegistry :: RepoRegistryHandle
  }

-- | Inert dependencies for the 'ApiDeps' literals in tests that do not
-- exercise the setup endpoints. Every seam fails closed with a message that
-- names the stub, so a test that accidentally reaches one says so.
stubSetupDeps :: SetupDeps
stubSetupDeps = SetupDeps
  { sdProvision = ProvisionDeps
      { pdKeygen = SetupKeygen
          { skLocal = pure (Left stubError)
          , skYubi  = \_ _ _ -> pure (Left stubError)
          , skUser  = \_ _ -> Left "stub setup deps"
          }
      , pdEncryptor = SetupEncryptor
          { seMk     = \_ _ -> pure (Left (VaultBackendError "stub setup deps"))
          , seVerify = \_ -> pure (Left "stub setup deps")
          }
      , pdWriteConfig = \_ -> pure (Left "stub setup deps")
      -- A path that cannot exist: a stub must never take a real setup lock.
      , pdLockPath = "/nonexistent/seal-stub-setup.lock"
      , pdSaveIdentityText = \_ -> pure (Left "stub setup deps")
      , pdRecipientFromIdentity = \_ -> pure (Left "stub setup deps")
      , pdMoveAside = \_ -> pure (Left "stub setup deps")
      }
  , sdResolveProvider = \_ _ -> pure (Left "stub setup deps")
  , sdListedModels = noListedModels
  , sdCheckRepo = \_ -> pure (Left VaultLocked)
  , sdRepoBranches = \_ -> pure (Left VaultLocked)
  , sdRecordLocalExecution = \_ -> pure (Right (Left LocalExecutionRecorded))
  }
  where
    stubError = ProvisionInvalidInput "stub setup deps"

handleSetupState :: SetupEnv -> IO Response
handleSetupState env = do
  security <- loadSecurityConfig (seSecurityPath env)
  runtime <- loadRuntimeConfig (seConfigPath env)
  mhandle <- readIORef (seHandleRef env)
  readiness <- seOllamaReadiness env "ollama"
  let sec = fromRight defaultSecurityConfig security
      rt = fromRight defaultRuntimeConfig runtime
      vaultPath = maybe (vaultFilePath (sePaths env)) T.unpack (scVaultPath sec)
  vaultExists <- doesFileExist vaultPath
  identityReadable <- case scVaultIdentity sec of
    Nothing -> pure Nothing
    Just raw -> Just <$> doesFileExist (T.unpack raw)
  keyOpensVault <- probeKeyFit env sec vaultPath vaultExists identityReadable
  repos <- try @SomeException (rrhList (seRepoRegistry env))
  let (repoCount, repoProblem) = case repos of
        Right (Right rs) -> (length rs, False)
        _                -> (0, True)
  eMachines <- loadMachinesConfig (sePaths env)
  let (machineCount, reachedCount, machinesUnreadable) = case eMachines of
        Left _ -> (0, 0, True)
        Right mc ->
          let reg = resolveMachines (allowLocalhostFromSecurity sec) (sePaths env) mc
          in (Map.size (mcMachines mc), length (reachedMachines mc reg), False)
      localRecorded = maybe False uefcLocalExecutionRecorded (scUntrustedExec sec)
  state <- deriveSetupState SetupInputs
    { siPaths = sePaths env
    , siRuntime = rt
    , siSecurity = sec
    , siSecurityProblem = either (Just . summariseConfigProblem) (const Nothing) security
    , siHandle = mhandle
    , siVaultFileExists = vaultExists
    , siIdentityReadable = identityReadable
    , siKeyOpensVault = keyOpensVault
    , siConfiguredProviders = seProviders env
    , siOllamaReadiness = readiness
    , siRepoCount = repoCount
    , siRepoProblem = repoProblem
    , siMachineCount = machineCount
    , siReachedMachines = reachedCount
    , siMachinesUnreadable = machinesUnreadable
    , siLocalExecutionRecorded = localRecorded
    , siAllowLocalhost = allowLocalhostFromSecurity sec
    , siHardenedBuild = hardenBuild
    , siHome = takeDirectory (spHome (sePaths env))
    }
  pure (setupJsonNoStore status200 (setupStateJson state))

-- | Does the recorded identity actually decrypt the vault file?
--
-- The three facts the classifier used before were proxies (a handle exists,
-- the file exists, the identity is readable); a readable key belonging to a
-- different vault passed all three and was reported ready (#431). This is the
-- one fact that answers it, and it is deliberately 'Nothing' when it cannot be
-- known cheaply:
--
-- * no vault file, or no readable identity — nothing to test;
-- * a YubiKey vault — listing it would block on a physical touch, and the
--   wizard must never make a token blink merely to paint a page.
--
-- The probe always reads with 'UnlockOnDemand' from a fresh handle, so a
-- @startup@-mode vault is not reported as a key mismatch just because its
-- cache has not been unlocked.
probeKeyFit
  :: SetupEnv
  -> SecurityConfig
  -> FilePath
  -> Bool
  -> Maybe Bool
  -> IO (Maybe Bool)
probeKeyFit env sec vaultPath vaultExists identityReadable
  | not vaultExists = pure Nothing
  | identityReadable /= Just True = pure Nothing
  | scVaultKeyType sec == Just "yubikey" = pure Nothing
  | otherwise = case (scVaultRecipient sec, scVaultIdentity sec) of
      (Just recipient, Just identity) -> do
        built <- seMk (pdEncryptor (sdProvision (seDeps env)))
          (AgeRecipient recipient) (AgeIdentity identity)
        case built of
          Left _ -> pure Nothing
          Right enc -> do
            let vaultCfg = VaultConfig
                  { vcPath = vaultPath
                  , vcKeyType = fromMaybe "unknown" (scVaultKeyType sec)
                  , vcUnlock = UnlockOnDemand
                  }
            h <- openVault vaultCfg enc
            result <- try @SomeException (vhList h)
            pure (Just (case result of
              Right (Right _) -> True
              _               -> False))
      _ -> pure Nothing

setupStateJson :: SetupState -> Value
setupStateJson state = object
  [ "required_complete" .= ssRequiredComplete state
  , "steps" .= map stepJson (ssSteps state)
  , "providers" .= map cardJson (ssProviders state)
  , "machine_count" .= ssMachineCount state
  , "reached_machines" .= ssReachedMachines state
  , "machines_unreadable" .= ssMachinesUnreadable state
  , "local_execution_recorded" .= leRecorded (ssLocalExecution state)
  , "allow_localhost" .= leAllow (ssLocalExecution state)
  , "hardened_build" .= ssHardenedBuild state
  ]
  where
    stepJson step = object
      [ "id" .= stId step
      , "required" .= stRequired step
      , "status" .= statusText (stStatus step)
      , "code" .= stCode step
      , "detail" .= stDetail step
      , "actions" .= stActions step
      ]
    cardJson card = object $
      [ "id" .= pcId card
      , "label" .= pcLabel card
      , "configured" .= pcConfigured card
      , "requires_base_url" .= pcRequiresBaseUrl card
      , "requires_name" .= pcRequiresName card
      , "isDefault" .= pcIsDefault card
      , "default_model" .= pcDefaultModel card
      , "models" .= pcModels card
      , "model" .= pcModel card
      , "base_url" .= pcAddress card
      ]
      <> readinessKeys card

    readinessKeys card = case pcReadiness card of
      Nothing -> []
      Just st ->
        [ "readiness" .= readinessWire st ]
        <> case st of
             RdReady n -> [ "readiness_models" .= n ]
             _         -> []

statusText :: StepStatus -> Text
statusText status = case status of
  StepReady -> "ready"
  StepPending -> "pending"
  StepBlocked -> "blocked"

summariseConfigProblem :: Text -> Text
summariseConfigProblem raw =
  let firstLine = case T.lines raw of
        [] -> "unparseable"
        (line:_) -> line
  in T.take 200 (T.strip firstLine)

handleVaultCreate :: SetupEnv -> Request -> IO Response
handleVaultCreate env req
  | not (isJsonRequest req) =
      pure (setupErr status415 "content type must be application/json" Nothing)
  | otherwise = do
      body <- collectBodyLimited maxSetupBodyBytes req
      case body of
        Left () -> pure (setupErr status413 "request body exceeds 8 KiB" Nothing)
        Right raw -> case A.eitherDecodeStrict' raw of
          Left _ -> pure (setupErr status400 "request body is not valid JSON" Nothing)
          Right value -> do
            parsed <- parseVaultSpec value
            case parsed of
              Left err -> pure (provisionErrorResponse Nothing err)
              Right spec -> do
                outcome <- provisionVault
                  (sePaths env) (seHandleRef env) (sdProvision (seDeps env)) spec
                pure $ case outcome of
                  Left err -> provisionErrorResponse (Just spec) err
                  Right done -> setupJsonNoStore status201 (object
                    [ "recipient" .= poRecipient done
                    , "key_type" .= poKeyType done
                    ])

handleVaultUseKey :: SetupEnv -> Request -> IO Response
handleVaultUseKey env req
  | not (isJsonRequest req) =
      pure (setupErr status415 "content type must be application/json" Nothing)
  | otherwise = do
      body <- collectBodyLimited maxSetupBodyBytes req
      case body of
        Left () -> pure (setupErr status413 "request body exceeds 8 KiB" Nothing)
        Right raw -> case A.eitherDecodeStrict' raw of
          Left _ -> pure (setupErr status400 "request body is not valid JSON" Nothing)
          Right value -> do
            parsed <- parseRecoveryKey value
            case parsed of
              Left err -> pure (provisionErrorResponse Nothing err)
              Right key -> do
                outcome <- provisionExistingKey
                  (sePaths env) (seHandleRef env) (sdProvision (seDeps env)) key
                pure $ case outcome of
                  Left err -> provisionErrorResponse Nothing err
                  Right done -> setupJsonNoStore status200 (object
                    [ "recipient" .= poRecipient done
                    , "key_type" .= poKeyType done
                    ])

data RecoveryBody = RecoveryBodyPath Text | RecoveryBodyText Text

parseRecoveryKey :: Value -> IO (Either ProvisionError RecoveryKey)
parseRecoveryKey value = case parseMaybe parseRecoveryBody value of
  Nothing -> pure (Left (ProvisionInvalidInput
    "send exactly one of identity_path or identity_text"))
  Just (RecoveryBodyPath raw) -> do
    path <- mkVaultIdentityPath (T.unpack raw)
    pure $ case path of
      Left err -> Left (ProvisionInvalidInput ("identity_path: " <> err))
      Right valid -> Right (RecoveryKeyPath valid)
  Just (RecoveryBodyText raw)
    | T.null (T.strip raw) ->
        pure (Left (ProvisionInvalidInput "identity_text: the pasted key is empty"))
    | otherwise -> pure (Right (RecoveryKeyText raw))

parseRecoveryBody :: Value -> Parser RecoveryBody
parseRecoveryBody = withObject "vault key" $ \o -> do
  mPath <- o .:? "identity_path"
  mText <- o .:? "identity_text"
  case (mPath, mText) of
    (Just path, Nothing) -> pure (RecoveryBodyPath path)
    (Nothing, Just text) -> pure (RecoveryBodyText text)
    _ -> fail "send exactly one of identity_path or identity_text"

handleVaultStartOver :: SetupEnv -> Request -> IO Response
handleVaultStartOver env req
  | not (isJsonRequest req) =
      pure (setupErr status415 "content type must be application/json" Nothing)
  | otherwise = do
      body <- collectBodyLimited maxSetupBodyBytes req
      case body of
        Left () -> pure (setupErr status413 "request body exceeds 8 KiB" Nothing)
        Right raw -> case A.eitherDecodeStrict' raw of
          Left _ -> pure (setupErr status400 "request body is not valid JSON" Nothing)
          Right value -> do
            parsed <- parseVaultSpec value
            case parsed of
              Left err -> pure (provisionErrorResponse Nothing err)
              Right spec -> do
                outcome <- startOverVault
                  (sePaths env) (seHandleRef env) (sdProvision (seDeps env)) spec
                pure $ case outcome of
                  Left err -> provisionErrorResponse (Just spec) err
                  Right (done, aside) -> setupJsonNoStore status201 (object (
                    [ "recipient" .= poRecipient done
                    , "key_type" .= poKeyType done
                    ] <> maybe [] (\p -> ["moved_to" .= T.pack (takeFileName p)]) aside))

provisionErrorResponse :: Maybe VaultSpec -> ProvisionError -> Response
provisionErrorResponse spec err =
  let (reason, mHint) = renderProvisionError err
      st = statusForProvisionError err
  in setupErrCode st (provisionErrorCode spec err st) reason mHint

provisionErrorCode :: Maybe VaultSpec -> ProvisionError -> Status -> ApiErrorCode
provisionErrorCode spec err st = case err of
  ProvisionAlreadyExists       -> ErrVaultExists
  ProvisionInProgress          -> ErrSetupInProgress
  ProvisionKeygenMissing _
    | hardwareKey              -> codeForStatus st
    | otherwise                -> ErrAgeMissing
  ProvisionNeedsTty _          -> ErrNeedsTerminal
  ProvisionRoundTripFailed _
    | hardwareKey              -> ErrKeyNoAnswer
    | otherwise                -> ErrKeyCheckFailed
  ProvisionVaultUnreadable     -> ErrVaultUnreadable
  ProvisionKeyMismatch         -> ErrKeyCheckFailed
  ProvisionConfigWriteFailed _ -> ErrConfigWriteFailed
  ProvisionInvalidInput _      -> codeForStatus st
  ProvisionKeygenFailed _      -> codeForStatus st
  ProvisionVaultInitFailed     -> codeForStatus st
  where
    hardwareKey = case spec of
      Just VaultSpecYubiKey {} -> True
      _ -> False

statusForProvisionError :: ProvisionError -> Status
statusForProvisionError err = case err of
  ProvisionInvalidInput _      -> status400
  ProvisionAlreadyExists       -> status409
  ProvisionInProgress          -> status409
  ProvisionKeygenMissing _     -> status422
  ProvisionNeedsTty _          -> status422
  ProvisionRoundTripFailed _   -> status422
  ProvisionKeygenFailed _      -> status422
  ProvisionVaultInitFailed     -> status500
  ProvisionVaultUnreadable     -> status500
  ProvisionKeyMismatch         -> status422
  ProvisionConfigWriteFailed _ -> status500

handleVaultReopen :: SetupEnv -> IO Response
handleVaultReopen env = do
  let lockPath = pdLockPath (sdProvision (seDeps env))
  result <- withSetupLock lockPath (reopenAction env)
  pure (either (provisionErrorResponse Nothing) id result)

reopenAction :: SetupEnv -> IO (Either ProvisionError Response)
reopenAction env = do
  security <- loadSecurityConfig (seSecurityPath env)
  case security of
    Left _ ->
      pure (Left (ProvisionConfigWriteFailed "security.toml could not be read"))
    Right sec -> case (scVaultRecipient sec, scVaultIdentity sec) of
      (Just recipient, Just identity) ->
        reopenConfigured env sec recipient identity
      _ -> pure (Right (setupErr status409
        "no vault key is recorded"
        (Just "run /vault setup in `seal tui`, then Re-check")))

reopenConfigured
  :: SetupEnv -> SecurityConfig -> Text -> Text
  -> IO (Either ProvisionError Response)
reopenConfigured env sec recipient identity = do
  let vaultPath = maybe (vaultFilePath (sePaths env)) T.unpack (scVaultPath sec)
      keyType = fromMaybe "unknown" (scVaultKeyType sec)
      mode = parseUnlockMode (scVaultUnlock sec)
  exists <- doesFileExist vaultPath
  if not exists
    then pure (Right (setupErr status409
      "the vault file does not exist yet"
      (Just "use the \"resume\" backend to create it")))
    else do
      encryptor <- seMk (pdEncryptor (sdProvision (seDeps env)))
        (AgeRecipient recipient) (AgeIdentity identity)
      case encryptor of
        Left _ -> pure (Right (setupErrCode status422 ErrKeyCheckFailed
          "the recorded vault key cannot be loaded"
          (Just "restore the identity file named in ~/.seal/security.toml, or re-run /vault setup in `seal tui`")))
        Right enc -> do
          handle <- openVault
            (VaultConfig { vcPath = vaultPath, vcKeyType = keyType, vcUnlock = mode })
            enc
          when (mode == UnlockStartup) (void (vhUnlock handle))
          listResult <- vhList handle
          case listResult of
            Left _ -> pure (Right (setupErrCode status422 ErrVaultUnreadable
              "the vault file cannot be opened with the recorded key"
              (Just "if it holds no secrets yet: mv ~/.seal/config/vault/vault.age \
                    \~/.seal/config/vault/vault.age.bak, then Re-check; otherwise \
                    \restore the matching identity file")))
            Right _ -> do
              writeIORef (seHandleRef env) (Just handle)
              withMVar machineKeysLock $ \_ -> do
                recoverPendingMachineKeyPromotions (sePaths env) (Just handle)
                sweepPendingMachineKeys (sePaths env) (Just handle)
              pure (Right (setupJson status200 (object
                [ "opened" .= True
                , "key_type" .= keyType
                , "locked" .= (False :: Bool)
                ])))

handleSetupLocalExecution :: SetupEnv -> Request -> IO Response
handleSetupLocalExecution env req
  | not (isJsonRequest req) =
      pure (setupErr status415 "content type must be application/json" Nothing)
  | otherwise = do
      body <- collectBodyLimited maxSetupBodyBytes req
      case body of
        Left () -> pure (setupErr status413 "request body exceeds 8 KiB" Nothing)
        Right raw -> case A.eitherDecodeStrict' raw of
          Left _ -> pure (setupErr status400 "request body is not valid JSON" Nothing)
          Right value -> case parseMaybe (withObject "local execution" (.: "allow_localhost")) value of
            Nothing -> pure (setupErr status400 "send {\"allow_localhost\": true|false}" Nothing)
            Just allow
              | allow && hardenBuild ->
                  pure (setupErrCode status422 ErrHardenedBuild
                    "this build has no local executor (remote-only-untrusted): commands can only run on machines you add"
                    Nothing)
              | otherwise -> do
                  result <- sdRecordLocalExecution (seDeps env) allow
                  case result of
                    Left _ -> pure (setupErrCode status500 ErrInternal
                      "the local-execution choice could not be written"
                      (Just "check that ~/.seal/security.toml is writable, then try again"))
                    Right (Left LocalExecutionRecorded) ->
                      pure (setupErrCode status409 ErrSetupRecorded
                        "the local-execution choice has already been recorded"
                        (Just "change allow_localhost in ~/.seal/security.toml and restart seal serve"))
                    Right (Right recorded) -> do
                      promoted <- if recorded then pure (Right Nothing)
                        else promoteDefault (sePaths env)
                      pure $ case promoted of
                        Left _ -> setupJsonNoStore status200 (object
                          [ "allow_localhost" .= recorded
                          , "local_execution_recorded" .= True
                          , "default_machine" .= (Nothing :: Maybe Text)
                          , "default_error" .= True
                          ])
                        Right mdef -> setupJsonNoStore status200 (object
                          [ "allow_localhost" .= recorded
                          , "local_execution_recorded" .= True
                          , "default_machine" .= mdef
                          ])

promoteDefault :: SealPaths -> IO (Either Text (Maybe Text))
promoteDefault paths = do
  loaded <- loadMachinesConfig paths
  case loaded of
    Left err -> pure (Left err)
    Right cfg
      | isJust (mcDefault cfg) -> pure (Right Nothing)
      | otherwise -> do
          let reg = resolveMachines False paths cfg
              picks = reachedMachines cfg reg
          case picks of
            [] -> pure (Right Nothing)
            (nm : _) -> do
              let named = machineNameText nm
              written <- saveMachinesConfig paths cfg { mcDefault = Just named }
              pure $ case written of
                Left err -> Left err
                Right () -> Right (Just named)

handleProviderTest :: SetupEnv -> (Either FailureCause () -> IO ()) -> Text -> Request -> IO Response
handleProviderTest env onTested rawName req = do
  runtime <- loadRuntimeConfig (seConfigPath env)
  let cfg = fromRight defaultRuntimeConfig runtime
      known = isJust (parseProvider rawName)
                || rawName `elem` customProviderNames cfg
  if not known
    then pure (setupErr status400
      ("unknown provider: " <> rawName)
      (Just "known providers: anthropic, ollama, ollama-cloud, openrouter, openai, or a configured OpenAI-compatible instance"))
    else do
      mhandle <- readIORef (seHandleRef env)
      case mhandle of
        Nothing -> pure (setupErr status500
          "the vault is not open"
          (Just "create the vault (or reopen it) before testing a provider"))
        Just _ -> do
          model <- testModel env rawName req
          resolved <- sdResolveProvider (seDeps env) rawName model
          case resolved of
            Left _ -> do
              onTested (Left CauseProviderUnresolved)
              pure (pingFailed CauseProviderUnresolved)
            Right provider -> do
              started <- getMonotonicTimeNSec
              listed <- listSome provider
              ended <- getMonotonicTimeNSec
              let asked = asksProvider provider
                  latencyMs = (ended - started) `div` 1000000
              case listed of
                Right models | asked -> lmRemember (sdListedModels (seDeps env)) rawName models
                _ -> pure ()
              keyCheck <- case listed of
                Right _ | asked -> checkSome provider
                _ -> pure KeyProvenByList
              let verified = asked && keyCheck `elem` [KeyProvenByList, KeyAccepted]
              let failure = case (listed, keyCheck) of
                    (Left err, _) -> Just (testFailureCause err)
                    (Right _, KeyRejected err) -> Just (testFailureCause err)
                    _ -> Nothing
              case failure of
                Just cause -> onTested (Left cause)
                Nothing -> when verified (onTested (Right ()))
              pure $ case (listed, keyCheck) of
                (Left err, _) -> pingFailed (testFailureCause err)
                (Right _, KeyRejected err) -> pingFailed (testFailureCause err)
                (Right models, _) -> setupJson status200 (object (
                  [ "ok" .= True
                  , "detail" .= ("credentials resolved" :: Text)
                  , "models" .= length models
                  , "verified" .= verified
                  ] <> [ "latencyMs" .= latencyMs | verified ]
                    <> [ "modelNames" .= capListed models | asked ]))

checkSome :: SomeProvider -> IO KeyCheck
checkSome (SomeProvider p) = checkKey p

asksProvider :: SomeProvider -> Bool
asksProvider (SomeProvider p) = modelListAsksProvider p

pingFailed :: FailureCause -> Response
pingFailed cause = setupJson status200 (object
  [ "ok" .= False
  , "cause" .= causeWire cause
  , "error" .= headlineFor cause
  ])

testFailureCause :: Text -> FailureCause
testFailureCause err
  | any (`T.isInfixOf` err) unusable = CauseUnusableResponse
  | otherwise = classifyProviderError err
  where
    unusable =
      [ "could not read the model list"
      , "returned no model list"
      , "model list has entries without an id"
      ]

testModel :: SetupEnv -> Text -> Request -> IO ModelId
testModel env name req = do
  raw <- collectBodyLimited maxSetupBodyBytes req
  let fromBody = case raw of
        Right bytes -> case A.eitherDecodeStrict' bytes of
          Right (A.Object o) -> case KeyMap.lookup (Key.fromText "model") o of
            Just (A.String m) | not (T.null (T.strip m)) -> Just (T.strip m)
            _ -> Nothing
          _ -> Nothing
        Left () -> Nothing
  case fromBody of
    Just m -> pure (ModelId m)
    Nothing -> do
      runtime <- loadRuntimeConfig (seConfigPath env)
      let cfg = fromRight defaultRuntimeConfig runtime
          ModelId fallback = resolveDefaultModelForName cfg name
      pure $ ModelId $ fromMaybe fallback (rcDefaultModel cfg)

maxSetupBodyBytes :: Int
maxSetupBodyBytes = 8192

collectBodyLimited :: Int -> Request -> IO (Either () ByteString)
collectBodyLimited limit req = go 0 []
  where
    go !bytes acc = do
      chunk <- getRequestBodyChunk req
      if BC.null chunk
        then pure (Right (BS.concat (reverse acc)))
        else
          let bytes' = bytes + BS.length chunk
          in if bytes' > limit
               then pure (Left ())
               else go bytes' (chunk : acc)

isJsonRequest :: Request -> Bool
isJsonRequest req = case lookup hContentType (requestHeaders req) of
  Nothing -> False
  Just raw ->
    let mediaType = T.toCaseFold (T.strip (T.takeWhile (/= ';') (decodeHeader raw)))
    in mediaType == "application/json"
  where
    decodeHeader = TE.decodeUtf8Lenient

setupJson :: Status -> Value -> Response
setupJson st = responseLBS st [jsonHeader] . A.encode

-- | A JSON response that must never be cached, and never sniffed: the wizard's
-- state describes system configuration, and a stale copy would tell the user to
-- redo a finished step.
setupJsonNoStore :: Status -> Value -> Response
setupJsonNoStore st =
  responseLBS st [jsonHeader, noStoreHeader, noSniffHeader] . A.encode

setupErr :: Status -> Text -> Maybe Text -> Response
setupErr st = setupErrCode st (codeForStatus st)

setupErrCode :: Status -> ApiErrorCode -> Text -> Maybe Text -> Response
setupErrCode st code err mHint = setupJson st $ object $
  ["error" .= err, "code" .= code] <> maybe [] (\h -> ["hint" .= h]) mHint

jsonHeader :: Header
jsonHeader = (mkHN "Content-Type", "application/json")

noStoreHeader :: Header
noStoreHeader = (mkHN "Cache-Control", "no-store")

noSniffHeader :: Header
noSniffHeader = (mkHN "X-Content-Type-Options", "nosniff")

mkHN :: String -> HeaderName
mkHN = CI.mk . BC.pack
