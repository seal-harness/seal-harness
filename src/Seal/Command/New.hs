{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Command.New
  ( NewDeps (..)
  , newCommandSpec
  , renderNewConfirmation
  , NewArgs (..)
  , parseNewArgs
  , emptyNewArgs
  , resolveRepoUrl
  ) where

import Data.Maybe (fromMaybe, listToMaybe)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Options.Applicative
  ( Parser, ParserInfo, info, helper, progDesc, header, optional, short, long
  , strOption, metavar, help, (<**>) )

import Seal.Channel.Caps (ChannelCaps (..))
import Seal.Channel.Cli (Backends (..))
import Seal.Config.Machines
  ( MachineName, MachineRegistry (..), localMachineName, machineNameText
  , mkMachineName )
import Seal.Command.Spec
  ( Availability (..), CommandAction (..), CommandGroup (..), commandAction
  , CommandName (..), CommandSpec (..) )
import Seal.Config.File (RuntimeConfig)
import Seal.Config.Paths (SealPaths)
import Seal.Core.Types (SessionId, sessionIdText)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (newSession)
import Seal.SourceControl.Repo (SourceRepo (..), mkRepoId, srUrl)
import Seal.SourceControl.Registry (RepoRegistryHandle (..))

import Seal.Gateway.Types.NewArgs
  ( NewArgs (..), emptyNewArgs, parseNewArgs
  , renderNewSessionConfirmation )

resolveRepoUrl :: RepoRegistryHandle -> Text -> IO Text
resolveRepoUrl regH raw = do
  eRepos <- rrhList regH
  case eRepos of
    Right repos | Just repo <- matchById repos -> pure (srUrl repo)
    _ -> pure raw
  where
    matchById repos = do
      rid <- either (const Nothing) Just (mkRepoId (T.strip raw))
      listToMaybe [ r | r <- repos, srId r == rid ]

data NewDeps = NewDeps
  { ndPaths        :: SealPaths
  , ndCfg          :: IO RuntimeConfig
  , ndAgentDefs    :: Backends
  , ndChannelLabel :: Text
  , ndOldMeta      :: IO SessionMeta
  , ndInsertTab     :: ChannelCaps -> SessionMeta -> IO SessionId
  , ndSetupRepo    :: Maybe (SessionId -> Text -> Maybe Text -> IO (Either Text Text))
  , ndRepoReg      :: Maybe RepoRegistryHandle
  , ndMachines     :: IO (Either Text MachineRegistry)
  }

newCommandSpec :: NewDeps -> CommandSpec
newCommandSpec deps = CommandSpec
  { csName         = CommandName "new"
  , csAliases      = []
  , csGroup        = GroupSession
  , csSynopsis     = "Start a new tab with a fresh session (optional -p/-m/-r/-b overrides)"
  , csParserInfo   = newParserInfo deps
  , csAvailability = AlwaysAvailable
  }

newParserInfo :: NewDeps -> ParserInfo CommandAction
newParserInfo deps =
  info
    ( newCmd deps
        <$> optional providerOpt
        <*> optional modelOpt
        <*> optional repoOpt
        <*> optional machineOpt
        <*> optional branchOpt
        <**> helper )
    (  progDesc "Start a new tab with a fresh session (optional -p/-m/-r/-b overrides)"
    <> header   "new — start a new tab with a fresh session (old session kept in /session list)"
    )

providerOpt :: Parser Text
providerOpt = strOption
  (  long "provider"
  <> short 'p'
  <> metavar "PROVIDER"
  <> help "Provider override (default: config default)"
  )

modelOpt :: Parser Text
modelOpt = strOption
  (  long "model"
  <> short 'm'
  <> metavar "MODEL"
  <> help "Model override (default: config default)"
  )

repoOpt :: Parser Text
repoOpt = strOption
  (  long "repo"
  <> short 'r'
  <> metavar "REPO"
  <> help "Repo ID (from /repo list) or git URL to clone into the session (default: none)"
  )

machineOpt :: Parser Text
machineOpt = strOption
  (  long "machine"
  <> short 'x'
  <> metavar "MACHINE"
  <> help "Execution machine for this session (default: the configured default)"
  )

branchOpt :: Parser Text
branchOpt = strOption
  (  long "branch"
  <> short 'b'
  <> metavar "BRANCH"
  <> help "Branch or tag to check out when cloning the -r repo (default: the remote's default branch)"
  )

newCmd
  :: NewDeps -> Maybe Text -> Maybe Text -> Maybe Text -> Maybe Text
  -> Maybe Text -> CommandAction
newCmd deps mProvider mModel mRepo mMachine mBranch = commandAction $ \caps -> do
  eMachine <- resolveMachineArg deps mMachine
  case eMachine of
    Left err -> ccSend caps err
    Right machine -> do
      oldMeta <- ndOldMeta deps
      let args = NewArgs
            { naProvider = mProvider
            , naModel    = mModel
            , naRepo     = mRepo
            , naMachine  = mMachine
            , naBranch   = mBranch
            }
      meta <- mintNewSessionWith args oldMeta deps machine
      oldSid <- ndInsertTab deps caps meta
      case (naRepo args, ndSetupRepo deps) of
        (Just repoVal, Just setupFn) -> do
          repoUrl <- resolveRepoUrlMaybe deps repoVal
          eRes <- setupFn (smId meta) repoUrl (naBranch args)
          case eRes of
            Left err -> ccSend caps ("repo setup failed: " <> err)
            Right _  -> pure ()
        _ -> pure ()
      ccSend caps (renderNewConfirmation meta oldSid)

resolveMachineArg :: NewDeps -> Maybe Text -> IO (Either Text (Maybe MachineName))
resolveMachineArg deps = \case
  Nothing -> pure (Right Nothing)
  Just raw -> do
    eReg <- ndMachines deps
    pure $ case eReg of
      Left err -> Left ("could not read machines.toml: " <> err)
      Right reg -> case mkMachineName raw of
        Right nm
          | Map.member nm (regMachines reg) -> Right (Just nm)
          | nm == localMachineName -> Left (notSelectableMsg raw reg)
          | otherwise -> Left (notSelectableMsg raw reg)
        Left _ | raw == "local" ->
          if Map.member localMachineName (regMachines reg)
            then Right (Just localMachineName)
            else Left (notSelectableMsg raw reg)
        Left _ -> Left (notSelectableMsg raw reg)
  where
    notSelectableMsg raw reg =
      "unknown execution machine \"" <> raw <> "\". Selectable machines: "
        <> T.intercalate ", "
             ([ machineNameText nm | nm <- Map.keys (regMachines reg) ])
        <> "."

resolveRepoUrlMaybe :: NewDeps -> Text -> IO Text
resolveRepoUrlMaybe deps raw =
  case ndRepoReg deps of
    Just regH -> resolveRepoUrl regH raw
    Nothing   -> pure raw

mintNewSessionWith
  :: NewArgs -> SessionMeta -> NewDeps -> Maybe MachineName -> IO SessionMeta
mintNewSessionWith args oldMeta deps =
  newSession (ndPaths deps) provider model (ndChannelLabel deps)
             (smAgent oldMeta)
  where
    provider = fromMaybe (smProvider oldMeta) (naProvider args)
    model    = fromMaybe (smModel oldMeta) (naModel args)

renderNewConfirmation :: SessionMeta -> SessionId -> Text
renderNewConfirmation meta oldSid =
  renderNewSessionConfirmation
    (sessionIdText (smId meta))
    (smProvider meta)
    (smModel meta)
    (sessionIdText oldSid)
