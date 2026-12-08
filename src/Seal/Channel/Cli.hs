{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
-- | Haskeline-backed CLI TUI channel. Plain (non-slash) input is routed through
-- the agent loop ('runTurn'); slash commands and rejections flow through the
-- existing command registry.
module Seal.Channel.Cli
  ( runCliTui
  , interpretDisposition
  , handlePlain
  , resolveSessionProvider
  , mkSessionAgentEnv
  , TurnEnv (..)
  , untrustedIOFromSecurity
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
  ( SecurityConfig, allowLocalhostFromSecurity, loadSecurityConfig )
#if defined(REMOTE_ONLY_UNTRUSTED)
-- Only the hardened boot path runs the check (see its call site), so these are
-- unused — and unused imports are errors under -Werror — in a default build.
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
#if !defined(REMOTE_ONLY_UNTRUSTED)
import Seal.Tools.Exec.UntrustedIO
  ( mkLocalUntrustedIO, mkRemoteUntrustedIOStub, UntrustedIO )
#else
import Seal.Tools.Exec.UntrustedIO (mkRemoteUntrustedIOStub, UntrustedIO)
#endif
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
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.SourceControl.Registry (RepoRegistryHandle)
import Seal.Security.Policy (AutonomyLevel (..))
import Seal.Tabs (TabsHandle, focusTabH, insertTabH, removeTabH, renameTabH, snapshotTabs)
import Seal.Tabs.Types (TabSlashCommand (..), ForceMode (..), tabCount, tlTabs, Tab(..), TabRef (..), lookupByRef)
import Seal.Handles.AskReply
  ( AskKind (..), AskOutcome (..), AskReply (..), ApprovalScope (..), AskReplyStore
  , deliverNextAnswerResolvedAny
  , askGate, askHumanWithOptions, formatQuestionWithOptions, newApprovalCache
  , sentinelCancelled, sentinelTimedOut )
import Seal.Handles.Tab (tabIndexToChar, TabKind (..))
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

-- | Map a 'Disposition' to its channel effect.
--
-- Extracted for testability: callers supply a 'ChannelCaps' and a handler for
-- plain (agent-bound) text; no Haskeline context is required. Routing plain
-- text through an injected handler keeps this function testable without a live
-- provider.
interpretDisposition :: ChannelCaps -> (Text -> IO ()) -> Disposition -> IO ()
interpretDisposition caps plainHandler d = do
  mFollowUp <- case d of
    DispatchAction a -> runCommandAction a caps
    ShowText t       -> ccSend caps t >> pure Nothing
    PlainMessage t   -> plainHandler t >> pure Nothing
    Rejected msg     -> ccSend caps msg >> pure Nothing
  for_ mFollowUp plainHandler

-- | Drive one plain-text turn through the agent loop. The seam the wiring test
-- asserts against: a 'PlainMessage' becomes @runApp env (runTurn agentEnv t)@.
-- Catches exceptions (including 'TranscriptError' from a dead writer daemon)
-- so the TUI reports the error instead of crashing.
handlePlain :: AgentEnv -> Env -> Text -> IO ()
handlePlain agentEnv env t = do
  eResult <- withExceptionLogging (envLogger env) (aeLogPath agentEnv) "plain" $
    runApp env (runTurn agentEnv t)
  case eResult of
    Left errMsg -> ccSend (aeCaps agentEnv) ("turn failed: " <> errMsg)
    Right _     -> pure ()

-- | Resolve the active session's provider from the vault, or explain why not.
-- Key bytes never surface: 'resolveProvider' returns an opaque 'SomeProvider'.
--
-- 'resolveSessionProvider' and 'resolveDefProvider' are defined in
-- 'Seal.Command.Provider' and re-exported here for backwards compatibility.

-- | A parameter object bundling the per-turn inputs to 'mkSessionAgentEnv'.
-- The 22 positional arguments are collected into one record so call sites
-- construct it with named-field syntax (no positional-counting mistakes)
-- and future additions are a one-field change. This is the W3 step-1
-- mechanical refactor: no behavior change, just argument bundling.
--
-- 'TurnEnv' and 'mkSessionAgentEnv' are defined in 'Seal.Agent.Env' (next
-- to 'AgentEnv') and re-exported here for backwards compatibility with
-- existing import sites.

-- | Run the Haskeline TUI loop.
--
-- History is persisted at @\<state\>\/history@; the agent transcript is written
-- under the session directory (@\<state\>\/sessions\/\<id\>\/transcript.jsonl@).
-- EOF (Ctrl-D) exits. The provider and model are resolved from the active
-- session on every turn so mid-session @\/model use@ changes take effect
-- immediately.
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
    -- An unparseable security.toml is already reported and degraded to defaults
    -- below; the hardened check then sees the default and refuses, which is the
    -- safe direction.
    Left _ -> case enforceRemoteOnly (untrustedExecConfigFromSecurity defaultSecurityConfig) of
      Left err -> ioError (userError (T.unpack err))
      Right () -> pure ()
#endif
  let allowLocal = either (const True) allowLocalhostFromSecurity eSecCfg
      -- The channel's CloneDeps need to know whether the untrusted plane is a
      -- different machine, because the deploy-key clone path only needs agent
      -- forwarding and a remote known_hosts temp file when it is. A local
      -- executor means it is not. (Before this feature this read "was the
      -- section present", which conflated "configured for remote" with "runs
      -- remotely".)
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
              pure (maybe "" T.pack mLine)
        , ccPromptSecret = \prompt ->
            runInputT innerSettings $ do
              mPass <- getPassword (Just '*') (T.unpack prompt)
              pure (maybe "" T.pack mPass)
        }
      -- TOFU host-key adoption: use the CLI prompt to ask the human.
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
  -- Startup diagnostic: show which provider+model the active session will use
  -- for plain-text turns (resolved from config at session creation), and the
  -- bound default agent (if any).
  let agentLine = case smAgent active0 of
        Nothing -> ""
        Just aid -> "  agent: " <> agentDefIdText aid
      -- Appended AFTER the agent line, per the pinned order (T-STR-9): an
      -- agent-free session still ends with the machine.
      machineLine = case smMachine active0 of
        Nothing -> ""
        Just nm -> "  machine: " <> machineNameText nm
  ccSend caps ("session: " <> smProvider active0 <> " / " <> smModel active0
                 <> agentLine <> machineLine)
  let skillBackend     = bSkills backends
      agentDefBackend   = bAgentDefs backends
    -- The /bg runner: mint a fresh persisted session from the config
    -- defaults, build a ChannelCaps whose ccPrompt routes through askHuman
    -- (notify = print the question via ccSend, so the confirmation appears
    -- at the > prompt), and fork a turn against a bg-session-scoped ISA
    -- registry. The fork lets the CLI loop keep reading input; the loop's
    -- deliverNextAnswerAny routes the next line as the confirmation answer.
    -- The assistant reply is delivered via the bg caps' ccSend (println).
    -- No tab/cursor state is touched. The bg session's ISA registry is
    -- built per-invocation (its own sid, its own transcript bracket) —
    -- unchanged by the per-turn refactor.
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
                    -- A cancelled/timed-out gate: the sentinel the loop
                    -- maps to a truthful denial.
                    (AkGate, Left AoTimedOut) -> pure sentinelTimedOut
                    (AkGate, Left _) -> pure sentinelCancelled
                    -- ASK_HUMAN: no reply (today's behavior).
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
      -- The /call dispatcher: dispatch an opcode against the active
      -- session's ISA registry + transcript under Full autonomy (the
      -- operator is the approver by typing /call). Returns the
      -- structured DispatchError/OpResult for the command to render.
      -- Rebuilt per invocation via `withCliTurn` so a `/new` swap of
      -- `srActive` flows the new sid's transcript + isaReg into the
      -- dispatch.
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
              , tdBroker       = Nothing  -- CLI has no WS broker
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
        -- Requirement 5: the failure reads the same here as in the web
        -- transcript (headline + cause + reference), and says so -- the
        -- live path previously sent the message bare, with no prefix.
        for_ (toError outcome) (\msg -> ccSend caps ("turn failed: " <> msg))
  runInputT hlSettings (loop caps plainHandler tabsH registryWithBg)
  where
    loop :: ChannelCaps -> (Text -> IO ()) -> TabsHandle -> Registry -> InputT IO ()
    loop caps plainHandler th reg = do
      -- Ctrl-C handler: on interrupt, abort the active session's in-flight
      -- tool call (design Task 7 — CLI abort wiring). The interrupt is
      -- caught here (not propagated), so the loop continues; the next
      -- getInputLine re-prompts. The active session's abort flag is set
      -- via the SessionAbortRegistry.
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
        Nothing   -> pure ()   -- EOF / Ctrl-D
        Just line -> do
          -- A forked /bg turn may have registered a pending confirmation
          -- (askHuman) for its background session. Deliver the next input
          -- line as that answer before any normal routing; if no ask is
          -- pending, deliverNextAnswerAny returns False and the line is
          -- routed normally. This mirrors the per-session deliverNextAnswer
          -- the inbox-driven channels run at the top of their loop, but is
          -- session-agnostic because the CLI has one input stream serving
          -- the active session plus any /bg background sessions.
          (_resolved, delivered) <- liftIO $ deliverNextAnswerResolvedAny askReply (T.pack line)
          if delivered
            then loop caps plainHandler th reg
            else do
              case Seal.Routing.Route.route (T.pack line) of
                Right (Seal.Routing.Route.Focus idx) -> liftIO (focusTabH th idx) >>= \r -> liftIO $ ccSend caps (case r of Left e -> "focus: " <> e; Right _ -> "focused tab " <> T.singleton (tabIndexToChar idx))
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
                  -- /new is registered as a CommandSpec in the registry
                  -- (the CLI tracks "current" via srActive, not a cursor),
                  -- so re-route to the registry path below. Falling
                  -- through by re-parsing as SlashCommand.
                  d <- liftIO $ ingest reg chain (RawInbound (T.pack line))
                  liftIO $ interpretDisposition caps plainHandler d
                Right (Seal.Routing.Route.SlashCommand _) -> do
                  d <- liftIO $ ingest reg chain (RawInbound (T.pack line))
                  liftIO $ interpretDisposition caps plainHandler d
                Right (Seal.Routing.Route.Plain t) -> liftIO $ plainHandler t
                Left (Seal.Routing.Route.ParseError e) -> liftIO $ ccSend caps e
              loop caps plainHandler th reg

-- | Handle a parsed 'TabSlashCommand' by mutating the 'TabsHandle' and
-- replying via the channel caps. Pure-ish (the handle mutations are STM).
--
-- NOTE: The CLI tracks the active session via 'srActive', not a per-conversation
-- cursor. @\/tab focus@ here only validates the index — it does NOT change
-- which session the next message goes to (the CLI uses 'srActive' for that).
-- The inbox-driven channels ('runChannelLoop') intercept @\/tab focus@ and
-- update the cursor there.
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
        ccSend caps ("tab " <> T.singleton (tabIndexToChar i) <> " created")
  TabCloseCmd idx force -> do
    r <- removeTabH tabsH idx
    case r of
      Left e  -> ccSend caps (if force == Force then "force close: " <> e else "close failed: " <> e)
      Right _ -> ccSend caps ("tab " <> T.singleton (tabIndexToChar idx) <> " closed")
  TabFocusCmd idx -> do
    r <- focusTabH tabsH idx
    case r of
      Left e  -> ccSend caps ("focus failed: " <> e)
      Right _ -> ccSend caps ("focused tab " <> T.singleton (tabIndexToChar idx))
  TabResumeCmd sid -> do
    r <- insertTabH tabsH (BoundSession sid) KindAi Nothing
    case r of
      Left e  -> ccSend caps ("resume failed: " <> e)
      Right i -> ccSend caps ("tab " <> T.singleton (tabIndexToChar i) <> " resumed")
  TabRenameCmd idx name -> do
    r <- renameTabH tabsH idx name
    case r of
      Left e  -> ccSend caps ("rename failed: " <> e)
      Right _ -> ccSend caps ("tab " <> T.singleton (tabIndexToChar idx) <> " renamed to " <> name)
-- | Render one tab as a single line: @<index>  <kind>  [label]@.
-- | Render one tab line: @\<index\>  \<Kind\>  \<label\>  \<machine\>@.
--
-- __The machine comes from the caller, not from 'Tab'.__ A 'Tab' is bound to a
-- session id; resolving that to a machine needs the session's @session.json@,
-- which is IO and belongs at the call site. Passing @Maybe MachineName@ keeps
-- this function pure and total, and 'Nothing' is a real state (a legacy session
-- with no recorded machine) that must render as "no machine column" rather than
-- as either a blank column or a fabricated name.
renderTab :: Maybe MachineName -> Tab -> Text
renderTab mMachine t =
  T.singleton (tabIndexToChar (tIndex t)) <> "  " <> T.pack (show (tKind t))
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

-- | 'machineOfSession' for a 'Tab', whose session id lives in its ref.
machineOfSessionRef :: SealPaths -> Tab -> IO (Maybe MachineName)
machineOfSessionRef paths t = case tRef t of
  BoundHarness _ -> pure Nothing
  BoundSession sid -> machineOfSession paths sid

-- | Resolve the untrusted-execution 'UntrustedIO' capability handle from the
-- 'SecurityConfig' and the local workspace root.
--
-- __This only answers the local question now.__ Every remote machine's
-- coordinates live in @machines.toml@, so there is no single remote for this
-- function to build: with @allow_localhost@ on it yields the local executor,
-- and with it off it fail-closes. Callers that need a specific machine go
-- through 'Seal.Session.Workdir.mkSessionExec' (which resolves the registry) or
-- the per-call routing in 'Seal.ISA.Dispatch'.
--
-- Before this feature the off-arm here built the *one* remote from
-- @[untrusted_execution.remote]@. That is what named machines replace.
untrustedIOFromSecurity :: WorkspaceRoot -> SecurityConfig -> UntrustedIO
untrustedIOFromSecurity wsRoot cfg
  | allowLocalhostFromSecurity cfg = defaultHandle
  | otherwise                      = mkRemoteUntrustedIOStub
  where
#if !defined(REMOTE_ONLY_UNTRUSTED)
    defaultHandle = mkLocalUntrustedIO wsRoot
#else
    defaultHandle = mkRemoteUntrustedIOStub  -- local executor absent; fail-closed
    _ = wsRoot  -- keep wsRoot referenced under the flag (unused when local absent)
#endif

-- The CLI security policy and bin allow-list are now centralized in
-- 'Seal.Core.TurnEngine.buildSessionRegistry' (the unified ISA registry
-- builder). The CLI no longer defines its own 'cliSecurityPolicy' or
-- 'binAllowList' — it passes 'autonomy' to the unified builder, which
-- constructs 'Policy.SecurityPolicy Policy.AllowAll autonomy' internally.
