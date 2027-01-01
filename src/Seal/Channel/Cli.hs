{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Channel.Cli
  ( runCliTui
  , interpretDisposition
  , handlePlain
  , resolveSessionProvider
  , mkSessionAgentEnv
  , cliPromptReply
  , cliTurnError
  , TurnEnv (..)
  , Backends (..)
  , newBackends
  ) where

import Control.Exception (IOException, try)
import Control.Monad (void)
import Data.Foldable (for_)
import Control.Monad.IO.Class (liftIO)
import Data.Aeson (Value)
import Data.Either (fromRight)
import Data.IORef (readIORef)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import System.Console.Haskeline
  ( InputT
  , Settings (..)
  , defaultSettings
  , getInputLine
  , getPassword
  , handleInterrupt
  , noCompletion
  , runInputT
  , withInterrupt
  )
import System.FilePath ((</>))

import Seal.Agent.Env (AgentEnv (..), TurnEnv (..), mkSessionAgentEnv)
import Seal.Agent.Loop (runTurn)
import Seal.Channel.Caps (AskPrompt (..), ChannelCaps (..))
import Data.Default (def)
import Seal.Command.Background (BgRunner (..), backgroundCommandSpec)
import Seal.Command.Call (callCommandSpec)
import Seal.Command.Skill (skillCommandSpec)
import Seal.Command.Provider (ProviderRuntime (..), resolveSessionProvider)
import Seal.Command.Registry (mintTabSession)
import Seal.Command.Spec
  ( CommandAction (..), Registry, mkRegistry, registrySpecs )
import Seal.Config.File (defaultRuntimeConfig, loadRuntimeConfig)
import Seal.Config.Security
  ( allowLocalhostFromSecurity, loadSecurityConfig )
#if defined(REMOTE_ONLY_UNTRUSTED)
import Seal.Config.Security
  ( defaultSecurityConfig, untrustedExecConfigFromSecurity )
import Seal.Tools.Exec.Untrusted (enforceRemoteOnly)
#endif
import Seal.Config.Machines (MachineName, machineNameText)
import Seal.Config.Paths (SealPaths (..), securityFilePath)
import Seal.Core.Backends (Backends (..), newBackends)
import Seal.Core.TurnEngine (TurnDeps (..), TurnAdapter (..), TurnOutcome (..), runSessionTurn)
import Seal.ISA.Ops.Session (SessionSendDeps (..))
import qualified Seal.Core.TurnEngine as TurnEngine
import Seal.Core.Types (SessionId, OpName (..))
import Seal.Ingest (Disposition (..), PreprocessChain, RawInbound (..), ingest)
import Seal.Tools.Exec.HostKeyAdoption (HostKeyAdoption)
import qualified Seal.Tools.Exec.HostKeyAdoption as HKA
import Seal.Tools.Exec.HostKeyAdoption.Internal
  ( cliHostKeyAdoptionConfig, newAdoptionState, newHostKeyAdoption )
import Seal.Tools.Exec.Abort (SessionAbortRegistry, setSessionAbort)
import Seal.ISA.RepeatDetect (SessionRepeatRegistry)
import Seal.Agent.Def.Types (agentDefIdText)
import Seal.Routing.Route qualified
import Seal.Session.ExecCache (newSessionExecCache)
import Seal.Session.Lock (SessionLocks, newReplyRegistry)
import Seal.SourceControl.Registry (RepoRegistryHandle)
import Seal.Security.Policy (AutonomyLevel (..))
import Seal.Tabs (TabsHandle, focusTabH, insertTabH, removeTabH, renameTabH, snapshotTabs)
import Seal.Tabs.Types (TabSlashCommand (..), ForceMode (..), tabCount, tlTabs, Tab(..), TabRef (..), lookupByRef)
import Seal.Handles.AskReply
  ( AskKind (..), AskOutcome (..), AskReply (..), ApprovalScope (..), AskReplyStore
  , QuestionOption, deliverNextAnswerResolvedAny
  , askGate, askHumanWithOptions, formatQuestionWithOptions, newApprovalCache
  , resolveOptionIndex, sentinelCancelled, sentinelTimedOut )
import Seal.Handles.Tab (tabIndexToText, TabKind (..))
import Seal.Session.Meta (SessionMeta (..), readSessionMeta)
import Seal.Session.Store
  ( SessionRuntime (..), defaultSessionSelection
  , newSession, resolveDefaultAgent, saveSessionMeta )
import Seal.Types.App (runApp)
import Seal.Logging.Logger (SealLogger)
import Seal.Logging.Exceptions (forkIOLogged, withExceptionLogging)
import Seal.Types.Env (Env, envLogger)
import Seal.SourceControl.AgentRegistry (AgentRegistryHandle)
import Seal.Vault.Commands (VaultRuntime (..))
import Seal.Harness.Registry (HarnessRegistry)
import Seal.Harness.Tmux (TmuxRunner)

cliPromptReply :: [QuestionOption] -> Maybe String -> Text
cliPromptReply opts mLine = resolveOptionIndex (maybe "" T.pack mLine) opts

cliTurnError :: Text -> Text
cliTurnError msg
  | "Turn failed" `T.isPrefixOf` msg = msg
  | otherwise = "turn failed: " <> msg

interpretDisposition :: ChannelCaps -> (Text -> IO ()) -> Disposition -> IO ()
interpretDisposition caps plainHandler d = do
  mFollowUp <- case d of
    DispatchAction a -> runCommandAction a caps
    ShowText t       -> ccSend caps t >> pure Nothing
    PlainMessage t   -> plainHandler t >> pure Nothing
    Rejected msg     -> ccSend caps msg >> pure Nothing
  for_ mFollowUp plainHandler

handlePlain :: AgentEnv -> Env -> Text -> IO ()
handlePlain agentEnv env t = do
  eResult <- withExceptionLogging (envLogger env) (aeLogPath agentEnv) "plain" $
    runApp env (runTurn agentEnv t)
  case eResult of
    Left errMsg -> ccSend (aeCaps agentEnv) ("turn failed: " <> errMsg)
    Right _     -> pure ()

runCliTui
  :: SealPaths -> VaultRuntime -> RepoRegistryHandle -> AgentRegistryHandle -> ProviderRuntime -> SessionRuntime
  -> Registry -> PreprocessChain -> Backends -> TabsHandle -> AutonomyLevel
  -> AskReplyStore -> SealLogger -> HarnessRegistry -> TmuxRunner
  -> SessionAbortRegistry -> SessionRepeatRegistry -> SessionLocks -> IO ()
runCliTui paths rt repoReg agentReg pr sr registry chain backends tabsH autonomy askReply logger harnessReg tmuxRunner abortReg repeatReg locks = do
  approvals <- newApprovalCache
  replies <- newReplyRegistry
  execCache <- newSessionExecCache
  active0 <- readIORef (srActive sr)
  eSecCfg <- loadSecurityConfig (securityFilePath paths)
  -- The @-f remote-only-untrusted@ startup check, in the CLI boot path.
  --
  -- __CPP-gated on the flag, and it MUST be.__ A default build HAS the local
  -- executor, so @allow_localhost = true@ is a configuration it honours — and
  -- the shipped @security.toml@ leaves @[untrusted_execution]@ absent, which
  -- defaults to @true@. Running this check unconditionally refuses to start on
  -- every fresh install. Both boot paths gate it (here and
  -- 'Seal.Command.Serve'); before this feature the check had no call site.
#if defined(REMOTE_ONLY_UNTRUSTED)
  case eSecCfg of
    Right secCfg -> case enforceRemoteOnly (untrustedExecConfigFromSecurity secCfg) of
      Left err -> ioError (userError (T.unpack err))
      Right () -> pure ()
    Left _ -> case enforceRemoteOnly (untrustedExecConfigFromSecurity defaultSecurityConfig) of
      Left err -> ioError (userError (T.unpack err))
      Right () -> pure ()
#endif
  let allowLocal = either (const True) allowLocalhostFromSecurity eSecCfg
      isRemote = not allowLocal
      histFile       = spState paths </> "history"
      innerSettings  = (defaultSettings :: Settings IO) { complete = noCompletion }
      hlSettings     = innerSettings { historyFile = Just histFile }
      caps = def
        { ccSend         = putStrLn . T.unpack
       , ccShowHuman    = putStrLn . T.unpack
        , ccPrompt       = \(AskPrompt prompt opts _) ->
            runInputT innerSettings $ do
              mLine <- getInputLine (T.unpack (formatQuestionWithOptions prompt opts))
              pure (cliPromptReply opts mLine)
        , ccPromptSecret = \prompt ->
            runInputT innerSettings $ do
              mPass <- getPassword (Just '*') (T.unpack prompt)
              pure (maybe "" T.pack mPass)
        }
      confirmHostKey :: SessionId -> Text -> IO HKA.ConfirmOutcome
      confirmHostKey _ prompt = do
        reply <- ccPrompt caps (AskPrompt prompt [] AkAskHuman)
        let lower = T.toLower (T.strip reply)
        pure (if lower == "y" || lower == "yes" then HKA.Confirmed else HKA.Rejected)
  adoptionState <- newAdoptionState
  let hostKeyAdoption :: Maybe HostKeyAdoption
      hostKeyAdoption =
        Just (newHostKeyAdoption adoptionState (smId active0)
               (cliHostKeyAdoptionConfig confirmHostKey notifyHostKey))
      notifyHostKey :: SessionId -> MachineName -> IO ()
      notifyHostKey _ name =
        ccShowHuman caps ("pinned host key for machine \"" <> machineNameText name <> "\".")
  let agentLine = case smAgent active0 of
        Nothing -> ""
        Just aid -> "  agent: " <> agentDefIdText aid
      machineLine = case smMachine active0 of
        Nothing -> ""
        Just nm -> "  machine: " <> machineNameText nm
  ccSend caps ("session: " <> smProvider active0 <> " / " <> smModel active0
                 <> agentLine <> machineLine)
  let skillBackend     = bSkills backends
      agentDefBackend   = bAgentDefs backends
      bgRunner = BgRunner $ \prompt -> do
        cfg <- fromRight defaultRuntimeConfig <$> loadRuntimeConfig (prConfigPath pr)
        (mAgent, mProv, mModel) <- resolveDefaultAgent agentDefBackend cfg
        let (cfgProv, cfgModel) = defaultSessionSelection cfg
            provider = fromMaybe cfgProv mProv
            model    = fromMaybe cfgModel mModel
        meta <- newSession paths provider model "bg" mAgent Nothing
        let bgSid = smId meta
            bgCaps = def
              { ccSend = ccSend caps
              , ccShowHuman = ccShowHuman caps
              , ccPrompt = \(AskPrompt q opts kind) -> do
                  let notify _qid = ccSend caps (formatQuestionWithOptions q opts)
                  outcome <- case kind of
                    AkGate -> askGate askReply bgSid q Nothing notify
                    AkAskHuman -> do
                      r <- askHumanWithOptions askReply bgSid q opts notify
                      pure (fmap (AskReply ScopeOnce) r)
                  case (kind, outcome) of
                    (_, Right ar) -> pure (arText ar)
                    (AkGate, Left AoTimedOut) -> pure sentinelTimedOut
                    (AkGate, Left _) -> pure sentinelCancelled
                    (AkAskHuman, Left _) -> pure ""
              , ccPromptSecret = ccPromptSecret caps
              }
            td = TurnDeps
              { tdPaths        = paths
              , tdVault        = rt
              , tdProvider     = pr
              , tdResolve      = resolveSessionProvider pr
              , tdRepoReg      = repoReg
              , tdAgentReg     = agentReg
              , tdAutonomy     = autonomy
              , tdBroker       = Nothing
              , tdHarnessReg   = harnessReg
              , tdTmuxRunner   = tmuxRunner
              , tdHttpManager  = Just (prManager pr)
              , tdApprovals    = approvals
              , tdReplies      = replies
              , tdLocks        = locks
              , tdAbortReg     = abortReg
              , tdRepeatReg    = repeatReg
              , tdTabsHandle   = tabsH
              , tdLogger       = logger
              , tdIsRemote     = isRemote
              , tdBaseBackends = backends
              , tdExecCache    = execCache
              , tdRemoteRunner = Nothing
              , tdHostKeyAdoption = hostKeyAdoption
              , tdMkWorker    = Nothing
              , tdResolveProviderOverride = Nothing
              , tdMkWorkerStubDepth = 2
              , tdOnIdleCompletion = Nothing
              , tdOnTurnEnd = Nothing
              , tdOnTurnFailure = Nothing
              , tdOnProviderAnswered = Nothing
              , tdSessionSend = SessionSendDeps { ssdSend = Nothing }
              }
            bgAdapter = TurnAdapter
              { taCaps          = bgCaps
              , taPreTurn       = \_ _ _ -> pure ()
              , taChannelLabel  = smChannel
              , taOnStop        = const Nothing
  , taOnToolCall    = Nothing :: Maybe (SessionId -> OpName -> Value -> IO ())
  , taOnTextDelta   = Nothing
              , taOnUserMessage = const Nothing
              , taPostTurn      = \_ _ -> pure ()
              , taStartWiring   = \sessionBackends sid appEnv' eCfg' opCeiling m ->
                  TurnEngine.buildStartWiring td sessionBackends sid appEnv' eCfg' opCeiling (smChannel m)
              , taAcceptedStops = Nothing
              , taOnTurnStart = pure ()
              }
        void (forkIOLogged (tdLogger td) "bg" (do
          outcome <- runSessionTurn td bgAdapter meta Nothing prompt
          case toError outcome of
            Just err -> ccSend caps ("bg failed: " <> err)
            Nothing  -> pure ()))
      registryWithBg = mkRegistry (registrySpecs registry <> [backgroundCommandSpec bgRunner, callCommandSpec callDispatcher, skillCommandSpec skillBackend callDispatcher])
      callDispatcher callOpName val = do
        meta <- readIORef (srActive sr)
        let sid = smId meta
            td = TurnDeps
              { tdPaths        = paths
              , tdVault        = rt
              , tdProvider     = pr
              , tdResolve      = resolveSessionProvider pr
              , tdRepoReg      = repoReg
              , tdAgentReg     = agentReg
              , tdAutonomy     = autonomy
              , tdBroker       = Nothing
              , tdHarnessReg   = harnessReg
              , tdTmuxRunner   = tmuxRunner
              , tdHttpManager  = Just (prManager pr)
              , tdApprovals    = approvals
              , tdReplies      = replies
              , tdLocks        = locks
              , tdAbortReg     = abortReg
              , tdRepeatReg    = repeatReg
              , tdTabsHandle   = tabsH
              , tdLogger       = logger
              , tdIsRemote     = isRemote
              , tdBaseBackends = backends
              , tdExecCache    = execCache
              , tdRemoteRunner = Nothing
              , tdHostKeyAdoption = hostKeyAdoption
              , tdMkWorker    = Nothing
              , tdResolveProviderOverride = Nothing
              , tdMkWorkerStubDepth = 2
              , tdOnIdleCompletion = Nothing
              , tdOnTurnEnd = Nothing
              , tdOnTurnFailure = Nothing
              , tdOnProviderAnswered = Nothing
              , tdSessionSend = SessionSendDeps { ssdSend = Nothing }
              }
        TurnEngine.callDispatcher td caps sid "cli" callOpName val
      plainHandler t = do
        meta <- readIORef (srActive sr)
        let td = TurnDeps
              { tdPaths        = paths
              , tdVault        = rt
              , tdProvider     = pr
              , tdResolve      = resolveSessionProvider pr
              , tdRepoReg      = repoReg
              , tdAgentReg     = agentReg
              , tdAutonomy     = autonomy
              , tdBroker       = Nothing
              , tdHarnessReg   = harnessReg
              , tdTmuxRunner   = tmuxRunner
              , tdHttpManager  = Just (prManager pr)
              , tdApprovals    = approvals
              , tdReplies      = replies
              , tdLocks        = locks
              , tdAbortReg     = abortReg
              , tdRepeatReg    = repeatReg
              , tdTabsHandle   = tabsH
              , tdLogger       = logger
              , tdIsRemote     = isRemote
              , tdBaseBackends = backends
              , tdExecCache    = execCache
              , tdRemoteRunner = Nothing
              , tdHostKeyAdoption = hostKeyAdoption
              , tdMkWorker    = Nothing
              , tdResolveProviderOverride = Nothing
              , tdMkWorkerStubDepth = 2
              , tdOnIdleCompletion = Nothing
              , tdOnTurnEnd = Nothing
              , tdOnTurnFailure = Nothing
              , tdOnProviderAnswered = Nothing
              , tdSessionSend = SessionSendDeps { ssdSend = Nothing }
              }
            adapter = TurnAdapter
              { taCaps          = caps
              , taPreTurn       = \_ _ _ -> pure ()
              , taChannelLabel  = const "cli"
              , taOnStop        = const Nothing
  , taOnToolCall    = Nothing :: Maybe (SessionId -> OpName -> Value -> IO ())
  , taOnTextDelta   = Nothing
              , taOnUserMessage = const Nothing
              , taPostTurn      = \_ _ -> pure ()
              , taStartWiring   = \sessionBackends sid appEnv' eCfg' opCeiling _meta ->
                  TurnEngine.buildStartWiring td sessionBackends sid appEnv' eCfg' opCeiling "cli"
              , taAcceptedStops = Nothing
              , taOnTurnStart = pure ()
              }
        outcome <- runSessionTurn td adapter meta Nothing t
        for_ (toError outcome) (ccSend caps . cliTurnError)
  runInputT hlSettings (loop caps plainHandler tabsH registryWithBg)
  where
    loop :: ChannelCaps -> (Text -> IO ()) -> TabsHandle -> Registry -> InputT IO ()
    loop caps plainHandler th reg = do
      mLine <- withInterrupt
        (handleInterrupt
          (liftIO $ do
            active <- readIORef (srActive sr)
            setSessionAbort abortReg (smId active)
            ccSend caps "interrupted (in-flight tool call aborted)"
            pure Nothing
          )
          (getInputLine "> "))
      case mLine of
        Nothing   -> pure ()
        Just line -> do
          (_resolved, delivered) <- liftIO $ deliverNextAnswerResolvedAny askReply (T.pack line)
          if delivered
            then loop caps plainHandler th reg
            else do
              case Seal.Routing.Route.route (T.pack line) of
                Right (Seal.Routing.Route.Focus idx) -> liftIO (focusTabH th idx) >>= \r -> liftIO $ ccSend caps (case r of Left e -> "focus: " <> e; Right _ -> "focused tab " <> tabIndexToText idx)
                Right (Seal.Routing.Route.Inject idx payload) -> liftIO $ do
                  _ <- focusTabH th idx
                  plainHandler payload
                Right (Seal.Routing.Route.TabCommand tsc) ->
                  liftIO (handleTabCommand paths caps th
                            (mintTabSession paths (loadRuntimeConfig (prConfigPath pr)) (bAgentDefs backends) Nothing)
                            tsc)
                Right Seal.Routing.Route.CurrentTab -> liftIO $ do
                  active <- readIORef (srActive sr)
                  tl <- snapshotTabs th
                  case lookupByRef tl (BoundSession (smId active)) of
                    Just t  -> do
                      mM <- machineOfSession paths (smId active)
                      ccSend caps (renderTab mM t)
                    Nothing -> ccSend caps "no current tab"
                Right (Seal.Routing.Route.NewSession _args) -> do
                  d <- liftIO $ ingest reg chain (RawInbound (T.pack line))
                  liftIO $ interpretDisposition caps plainHandler d
                Right (Seal.Routing.Route.SlashCommand _) -> do
                  d <- liftIO $ ingest reg chain (RawInbound (T.pack line))
                  liftIO $ interpretDisposition caps plainHandler d
                Right (Seal.Routing.Route.Plain t) -> liftIO $ plainHandler t
                Left (Seal.Routing.Route.ParseError e) -> liftIO $ ccSend caps e
              loop caps plainHandler th reg

handleTabCommand :: SealPaths -> ChannelCaps -> TabsHandle -> IO SessionMeta
                 -> TabSlashCommand -> IO ()
handleTabCommand paths caps tabsH mint = \case
  TabListCmd -> do
    tl <- snapshotTabs tabsH
    if tabCount tl == 0
      then ccSend caps "no tabs"
      else mapM_ (\t -> do
                    mM <- machineOfSessionRef paths t
                    ccSend caps (renderTab mM t)) (tlTabs tl)
  TabNewCmd _mKind -> do
    meta <- mint
    r <- insertTabH tabsH (BoundSession (smId meta)) KindProvider Nothing
    case r of
      Left e  -> ccSend caps ("tab new failed: " <> e)
      Right i -> do
        saveSessionMeta paths meta
        ccSend caps ("tab " <> tabIndexToText i <> " created")
  TabCloseCmd idx force -> do
    r <- removeTabH tabsH idx
    case r of
      Left e  -> ccSend caps (if force == Force then "force close: " <> e else "close failed: " <> e)
      Right _ -> ccSend caps ("tab " <> tabIndexToText idx <> " closed")
  TabFocusCmd idx -> do
    r <- focusTabH tabsH idx
    case r of
      Left e  -> ccSend caps ("focus failed: " <> e)
      Right _ -> ccSend caps ("focused tab " <> tabIndexToText idx)
  TabResumeCmd sid -> do
    r <- insertTabH tabsH (BoundSession sid) KindAi Nothing
    case r of
      Left e  -> ccSend caps ("resume failed: " <> e)
      Right i -> ccSend caps ("tab " <> tabIndexToText i <> " resumed")
  TabRenameCmd idx name -> do
    r <- renameTabH tabsH idx name
    case r of
      Left e  -> ccSend caps ("rename failed: " <> e)
      Right _ -> ccSend caps ("tab " <> tabIndexToText idx <> " renamed to " <> name)
renderTab :: Maybe MachineName -> Tab -> Text
renderTab mMachine t =
  tabIndexToText (tIndex t) <> "  " <> T.pack (show (tKind t))
    <> maybe "" ("  " <>) (tLabel t)
    <> maybe "" (("  " <>) . machineNameText) mMachine

-- | The machine a session was recorded on, read from its @session.json@.
--
-- 'Nothing' for a legacy session that recorded no machine AND for one whose id
-- has no @session.json@ (a tab bound to a session that was deleted on disk).
-- Both render as "no machine column", which is honest: the tab line should not
-- assert a machine the session never recorded.
--
-- Fail-soft rather than propagating: this feeds a display line, and a read
-- error must not take down @\/tab list@.
machineOfSession :: SealPaths -> SessionId -> IO (Maybe MachineName)
machineOfSession paths sid = do
  eMeta <- try (readSessionMeta paths sid) :: IO (Either IOException (Maybe SessionMeta))
  pure $ case eMeta of
    Left _        -> Nothing
    Right Nothing -> Nothing
    Right (Just m) -> smMachine m

machineOfSessionRef :: SealPaths -> Tab -> IO (Maybe MachineName)
machineOfSessionRef paths t = case tRef t of
  BoundHarness _ -> pure Nothing
  BoundSession sid -> machineOfSession paths sid
