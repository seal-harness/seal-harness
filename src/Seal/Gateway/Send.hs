{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.Send
  ( SendDeps (..)
  , SendOutcome (..)
  , sendOutcomeJson
  , sendOutcomeJsonForTurn
  , handleSend
  , handleSendTurn
  , handleSendTurnWithAttachments
  , handleSendPlain
  , parseSendAttachments
  , newTurnId
  , mkSendMessageSource
  , mkWebMessageSource
  , mkAgentMessageSource
  , parseSendBody
  , SendMode (..)
  , parseSendMode
  , plainTurn
  , plainTurnWithCaps
  , handleSetupRepo
  , setupRepoInput
  , validateSetupRepoArgs
  , ensureTabForSession
  , handleAnswerDelivery
  , handleAnswerTextDelivery
  , parseAnswerBody
  , handleAskCancel
  , cancelSessionQuestions
  , webCallDispatcher
  , sendSubagentAgain
  , mkWebTurnDeps
  , mkWebTurnDepsFor
  , mkHostKeyAdoptionWeb
  , parseTrustReply
  , hostKeyConfirmWeb
  , webAskCaps
  , webTurnCaps
  -- Exported for the session-mark negative test: a synthetic wake-up turn
  -- must not reactivate a parked session (design §5.1, §9.2).
  , wakeIdleSession
  , SessionWakeMutex
  , newSessionWakeMutex
  ) where

import Control.Concurrent.MVar (MVar, modifyMVar_, newMVar, readMVar, tryTakeMVar, putMVar)
import Control.Concurrent.STM (TVar, newTVarIO, readTVar, readTVarIO, writeTVar, atomically)
import Control.Exception (finally, onException)
import Control.Monad (unless, void, when)
import Data.Foldable (for_, toList)
import Data.Aeson (Value, object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as BL
import Data.IORef (atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Timeout (timeout)
import Data.Time (UTCTime, getCurrentTime)
import Network.HTTP.Client (Manager)
import Network.HTTP.Types (mkStatus, statusCode)

import Seal.Agent.Def.Types (AgentDef)
import Seal.Agent.Injection (idleWakeText)
import Seal.Agent.Runtime.Delegation (ChildProviderInfo)
import Seal.Channels.Chat.RateLimit (StreamProgressConfig (..), shouldEdit)
import Seal.Channel.Caps (AskPrompt (..), ChannelCaps (..))
import Data.Default (def)
import Seal.Channel.Cli
  ( Backends (..) )
import Seal.Command.Provider (ProviderRuntime (..))
import Seal.Command.Call (CallDispatcher, callCommandSpec, renderDispatchError)
import Seal.Command.Skill (skillCommandSpec)

import Seal.Command.Model (modelCommandSpecForSession, mkModelTranscriptWriter)
import Seal.Command.Stop (stopCommandSpecForSession, mkStopTranscriptWriter)
import Seal.Command.Spec (CommandAction (..), CommandName (..), CommandSpec (..), Registry, mkRegistry, registrySpecs)
import Seal.Config.Paths (SealPaths, configFilePath, sessionLogPath)
import Seal.Config.File
  ( defaultRetrievalMaxScanBytes, loadRuntimeConfig, retrievalMaxScanBytes )
import Seal.Types.Config (defaultConfig)
import Seal.Types.Env (mkEnv)
import Seal.Types.App (runApp)
import Seal.ISA.Opcode (OpResult (..), localBackend, opRun)
import Seal.Core.TurnEngine
  (TurnDeps (..), TurnAdapter (..), TurnFailureNotice,
   TurnOutcome (..), runSessionTurn, runSessionTurnWithAttachments, sessionSkillBackend,
   shouldAutoTab)
import qualified Seal.Core.TurnEngine as TurnEngine
import Seal.ISA.Ops.Session (SessionSendDeps (..))
import Seal.Core.ChannelKind (ChannelKind (Agent, Background), channelKindFromText)
import Seal.Core.MessageSource (MessageSource (..), mkConversationId, mkMessageSource, mkUserId)
import Seal.Core.Types (ModelId (..), OpName (..), PlainSendRequest (..), SessionId, sessionIdText, SendMode (..), SendPlainOutcome (..))
import Seal.Git.Repo (ConfigRepo)
import Seal.Handles.AskReply
  ( AskId, ApprovalCache, ApprovalScope (..), AskKind (..), AskOutcome (..), QuestionOption (..)
  , AskReply (..), AskReplyStore
  , askGate, askHumanWithOptions, askIdText, cancelAsk, deliverAnswer
  , gateDeliveryWord, lookupAskKind, parseAskId, sentinelCancelled, sentinelTimedOut
  , deliverNextAnswerResolvedId, approvalScopeText, parseApprovalScope
  , cancelSessionAsks, pendingForSession, PendingQuestionInfo (..) )
import Seal.Handles.Transcript (pendingCompletionCount)
import Seal.Handles.Tab (TabKind (KindProvider), tabIndexToText)
import Seal.Ingest (Disposition (..), PreprocessChain, RawInbound (..), ingest)
import Seal.Tabs (TabsHandle, ensureTabForSession, ensureTabUnlessClosed, snapshotTabs)
import Seal.Tabs.Types (Tab (..), TabRef (..), lookupByRef)
import Seal.ISA.Ops.Repo (parseSetupRepoInput)
import Seal.Tools.Args (BranchName, branchNameText)
import Seal.Providers.Class
  ( SomeProvider, ToolResultPart (..) )
import Seal.Harness.Registry (HarnessRegistry)
import Seal.Harness.Tmux (TmuxRunner)
import Seal.Routing.Route (ParseError (..), RoutingDecision (..), route)
import Seal.Gateway.ApiError (apiErrorJson, codeForStatus)
import Seal.Attachment (AttachmentLimits (..), AttachmentRef)
import Seal.Gateway.Attachments
  ( AttachmentError (..), AttachmentStore, attachmentErrorJson, attachmentErrorStatus
  , loadAttachmentLimits, takeAttachments )
import Seal.Gateway.Broadcast
  ( broadcastListsSnapshot, broadcastNeedsYou, broadcastToolCall, broadcastTurnEnded, broadcastTurnPhase
  , broadcastTurnStarting, broadcastTurnsStopping )
import Seal.Gateway.StreamBroker
  ( StreamBroker, BrokerEvent (..), LiveReply (..), TurnEnd (..), TurnPhase (..), broadcast
  , clearLiveReply, setLiveReply )
import Seal.Harness.Id (harnessIdToText, newHarnessId)
import Seal.Gateway.Transcript (firstUserMessageSnippetFast)
import Seal.Config.Machines (machineNameText)
import Seal.ISA.Registry (secretOpcodes)
import Seal.SourceControl.Registry (RepoRegistryHandle)
import Seal.SourceControl.AgentRegistry (AgentRegistryHandle)
import qualified Seal.Security.Policy as Policy (AutonomyLevel (..))
import Seal.Session.ExecCache (SessionExecCache)
import Seal.Session.Meta (SessionMeta (..), readSessionMeta)
import Seal.Session.Store (SessionRuntime (..), reactivateForMessage)
import Seal.Session.Lock
  ( ReplyRegistry, replyFanout, replyFanoutMessage
  , SessionLocks, sessionTurnInFlight )
import Seal.Session.Log (appendSessionLog)
import Seal.Tools.Exec.Abort (SessionAbortRegistry, lookupOrCreateAbortFlag, stopCount)
import Seal.ISA.RepeatDetect (SessionRepeatRegistry)
import Seal.Tools.Exec.HostKeyAdoption
  ( HostKeyAdoption, defaultHostKeyPaths, isSelfKeyBlob, probeHostKey, queryPinnedHost )
import qualified Seal.Tools.Exec.HostKeyAdoption as HKA
import Seal.Tools.Exec.HostKeyAdoption.Internal
  ( AdoptionState, HostKeyAdoptionConfig (..), newHostKeyAdoption )
import Seal.Tools.Exec.Remote (RemoteRunner)
import Seal.ISA.Ops.Agent (AgentWorkerBuilder, agentStartOp)
import Seal.Logging.Logger (SealLogger)
import Seal.Logging.Exceptions (forkIOLogged, withExceptionLogging)
import Seal.Vault.Commands (VaultRuntime (..))

import Katip (Severity (..), ls)
import Seal.Logging.Global (globalLogIO)

data SendDeps = SendDeps
  { sdPaths      :: SealPaths
  , sdVault      :: VaultRuntime
  , sdRepoReg    :: RepoRegistryHandle
  , sdAgentReg   :: AgentRegistryHandle
  , sdProvider   :: ProviderRuntime
  , sdSession    :: SessionRuntime
  , sdBackends   :: Backends
  , sdConfigRepo :: ConfigRepo
  , sdPreprocess :: PreprocessChain
  , sdRegistry   :: Registry
  , sdResolve    :: SessionMeta -> IO (Either Text (SomeProvider, ModelId))
  , sdAutonomy   :: Policy.AutonomyLevel
  , sdBroker     :: Maybe StreamBroker
  , sdHarnessRegistry :: HarnessRegistry
  , sdTmuxRunner  :: TmuxRunner
  , sdHttpManager :: Maybe Manager
  , sdAskReply :: AskReplyStore
  , sdApprovals :: ApprovalCache
  , sdReplies :: ReplyRegistry
  , sdLocks :: SessionLocks
  , sdAbortReg :: SessionAbortRegistry
  , sdRepeatReg :: SessionRepeatRegistry
  , sdTabsHandle :: TabsHandle
    -- ^ The shared tab handle. 'handleSend' auto-tabs the session after a
    -- successful turn (W2 invariant 2: any message sent to a session with
    -- no active tab creates one). Sourced from server-validated 'SessionMeta'
    -- only — never from raw client strings.
  , sdLogger :: SealLogger
  , sdIsRemote :: Bool
  , sdExecCache :: SessionExecCache
  , sdRemoteRunner :: Maybe RemoteRunner
  , sdAttachments :: AttachmentStore
  , sdHostKeyAdoption :: Maybe (SessionId -> IO HostKeyAdoption)
  , sdMkWorker :: Maybe AgentWorkerBuilder
  , sdResolveProviderOverride
      :: Maybe (AgentDef -> IO (Either Text (SomeProvider, ModelId, ChildProviderInfo)))
  , sdMkWorkerStubDepth :: Int
  , sdWakeMutex :: SessionWakeMutex
  , sdTurnComplete :: SessionId -> Either Text () -> IO ()
    -- ^ Called exactly once when a plain turn settles, with its outcome, so a
    -- caller that spawned the session (the cron fire delegate) can record a
    -- terminal state. Runs in the turn's forked body, including on the path
    -- where the turn threw. No-op for surfaces that do not track turn outcomes.
  , sdEnableIdleWake :: Bool
  , sdOnTurnFailure :: Maybe (TurnFailureNotice -> IO ())
  , sdOnProviderAnswered :: Maybe (IO ())
  }

replaceCallSkillSpecs :: Registry -> CommandSpec -> CommandSpec -> CommandSpec -> CommandSpec -> Registry
replaceCallSkillSpecs baseReg skillSpec callSpec stopSpec modelSpec =
  mkRegistry (filter notPerRequestSpec (registrySpecs baseReg) <> [skillSpec, callSpec, stopSpec, modelSpec])
  where
    notPerRequestSpec s = let CommandName n = csName s in n `notElem` ["call", "skill", "stop", "model"]

mkWebTurnDeps :: SendDeps -> TurnDeps
mkWebTurnDeps deps = TurnDeps
  { tdPaths        = sdPaths deps
  , tdVault        = sdVault deps
  , tdProvider     = sdProvider deps
  , tdResolve      = sdResolve deps
  , tdRepoReg      = sdRepoReg deps
  , tdAgentReg     = sdAgentReg deps
  , tdAutonomy     = sdAutonomy deps
  , tdBroker       = sdBroker deps
  , tdHarnessReg   = sdHarnessRegistry deps
  , tdTmuxRunner   = sdTmuxRunner deps
  , tdHttpManager  = sdHttpManager deps
  , tdApprovals    = sdApprovals deps
  , tdReplies      = sdReplies deps
  , tdLocks        = sdLocks deps
  , tdAbortReg     = sdAbortReg deps
  , tdRepeatReg    = sdRepeatReg deps
  , tdTabsHandle   = sdTabsHandle deps
  , tdLogger       = sdLogger deps
  , tdIsRemote     = sdIsRemote deps
  , tdBaseBackends = sdBackends deps
  , tdExecCache    = sdExecCache deps
  , tdRemoteRunner = sdRemoteRunner deps
  , tdHostKeyAdoption = Nothing
  , tdMkWorker    = sdMkWorker deps
  , tdResolveProviderOverride = sdResolveProviderOverride deps
  , tdMkWorkerStubDepth = sdMkWorkerStubDepth deps
  , tdOnIdleCompletion = if sdEnableIdleWake deps then Just (wakeIdleSession deps) else Nothing
  , tdOnTurnEnd = if sdEnableIdleWake deps then Just (wakeOnPendingCompletions deps) else Nothing
  , tdOnTurnFailure = sdOnTurnFailure deps
  , tdOnProviderAnswered = sdOnProviderAnswered deps
  , tdSessionSend = SessionSendDeps
      { ssdSend = Just $ \req -> do
          tid <- newTurnId
          handleSendPlain deps tid (psrMode req) (psrTo req)
            (mkAgentMessageSource (psrFrom req)) (psrMessage req)
      }
  }

mkWebTurnDepsFor :: SendDeps -> SessionId -> IO TurnDeps
mkWebTurnDepsFor deps sid = do
  mAdopt <- traverse ($ sid) (sdHostKeyAdoption deps)
  pure (mkWebTurnDeps deps) { tdHostKeyAdoption = mAdopt }

mkHostKeyAdoptionWeb
  :: AdoptionState -> Maybe StreamBroker -> AskReplyStore
  -> SessionId -> IO HostKeyAdoption
mkHostKeyAdoptionWeb st broker store sid =
  pure (newHostKeyAdoption st sid HostKeyAdoptionConfig
    { hkcProbe     = probeHostKey
    , hkcPinLookup = queryPinnedHost
    , hkcSelfKey   = isSelfKeyBlob defaultHostKeyPaths
    , hkcConfirm   = confirm
    , hkcNotify    = notify
    })
  where
    confirm _ = hostKeyConfirmWeb broker store sid
    notify _ name =
      for_ broker $ \b -> broadcast b (BeEntryRecorded sid (object
        [ "id" .= ("adoption-" <> machineNameText name)
        , "role" .= ("assistant" :: Text)
        , "content" .= ("pinned host key for machine \"" <> machineNameText name <> "\".")
        ]))

hostKeyConfirmWeb :: Maybe StreamBroker -> AskReplyStore -> SessionId -> Text -> IO HKA.ConfirmOutcome
hostKeyConfirmWeb broker store sid prompt = do
  r <- timeout (120 * 1000000)
         (askHumanWithOptions store sid prompt opts (announceAsk broker store sid prompt opts AkAskHuman)
            `finally` reportSessionAsks broker store sid)
  pure $ case r of
    Nothing -> HKA.ConfirmTimedOut
    Just (Left AoTimedOut) -> HKA.ConfirmTimedOut
    Just (Left _) -> HKA.Rejected
    Just (Right t) -> if parseTrustReply t then HKA.Confirmed else HKA.Rejected
  where
    opts = [ QuestionOption "Trust this key" "Trust this key"
           , QuestionOption "Reject" "Reject" ]

announceAsk :: Maybe StreamBroker -> AskReplyStore -> SessionId -> Text -> [QuestionOption] -> AskKind -> AskId -> IO ()
announceAsk mBroker store sid q opts kind qid = for_ mBroker $ \broker -> do
  broadcast broker (BeAsk sid (object
    [ "id" .= askIdText qid
    , "question" .= q
    , "options" .= opts
    , "kind" .= kind
    ]))
  reportSessionAsks mBroker store sid

reportSessionAsks :: Maybe StreamBroker -> AskReplyStore -> SessionId -> IO ()
reportSessionAsks mBroker store sid = do
  open <- pendingForSession store sid
  broadcastNeedsYou mBroker sid
    (length [ () | p <- open, pqiKind p == AkAskHuman ])
    (length [ () | p <- open, pqiKind p == AkGate ])

parseTrustReply :: Text -> Bool
parseTrustReply t =
  T.toLower (T.strip t) `elem`
    ["y", "yes", "trust", "trust this key"]

newtype SessionWakeMutex = SessionWakeMutex (TVar (Map SessionId (MVar ())))

newSessionWakeMutex :: IO SessionWakeMutex
newSessionWakeMutex = SessionWakeMutex <$> newTVarIO Map.empty

tryAcquireWake :: SessionWakeMutex -> SessionId -> IO Bool
tryAcquireWake (SessionWakeMutex tv) sid = do
  mv <- do
    m <- readTVarIO tv
    case Map.lookup sid m of
      Just l  -> pure l
      Nothing -> do
        l <- newMVar ()
        atomically $ do
          m' <- readTVar tv
          case Map.lookup sid m' of
            Just existing -> pure existing
            Nothing -> do
              writeTVar tv (Map.insert sid l m')
              pure l
  isJust <$> tryTakeMVar mv

releaseWake :: SessionWakeMutex -> SessionId -> IO ()
releaseWake (SessionWakeMutex tv) sid = do
  m <- readTVarIO tv
  case Map.lookup sid m of
    Nothing -> pure ()
    Just mv -> putMVar mv ()

maxWakeTurns :: Int
maxWakeTurns = 10

wakeOnPendingCompletions :: SendDeps -> SessionId -> IO ()
wakeOnPendingCompletions deps sid = do
  pending <- pendingCompletionCount (sdPaths deps) sid
  when (pending > 0) $ do
    globalLogIO DebugS (ls ("[idle-diag] turn ended with " <> T.pack (show pending)
      <> " pending sub-agent completion(s): waking sid=" <> sessionIdText sid))
    wakeIdleSession deps sid

wakeIdleSession :: SendDeps -> SessionId -> IO ()
wakeIdleSession deps sid = loop (0 :: Int)
  where
    loop :: Int -> IO ()
    loop wakeTurns = do
      inFlight <- sessionTurnInFlight (sdLocks deps) sid
      globalLogIO DebugS (ls ("[idle-diag] wakeIdleSession: sid=" <> sessionIdText sid
        <> " inFlight=" <> (if inFlight then "true" else "false")))
      if inFlight
        then logSkipped "turn in flight"
        else do
          acquired <- tryAcquireWake (sdWakeMutex deps) sid
          globalLogIO DebugS (ls ("[idle-diag] wakeIdleSession: sid=" <> sessionIdText sid
            <> " wakeMutexAcquired=" <> (if acquired then "true" else "false")))
          if not acquired
            then logSkipped "wake mutex held"
            else
              if wakeTurns >= maxWakeTurns
                then do
                  releaseWake (sdWakeMutex deps) sid
                  pending <- pendingCompletionCount (sdPaths deps) sid
                  globalLogIO WarningS
                    (ls ("[completion-diag] wake-up chain stopped after " <> T.pack (show maxWakeTurns)
                      <> " consecutive wake-up turns with " <> T.pack (show pending)
                      <> " sub-agent completion(s) still pending for sid=" <> sessionIdText sid
                      <> " — no wake-up is scheduled for them"))
                  appendSessionLog (Just (sessionLogPath (sdPaths deps) sid)) "WARN"
                    ("[completion-diag] wake-up chain stopped after " <> T.pack (show maxWakeTurns)
                      <> " consecutive wake-up turns with " <> T.pack (show pending)
                      <> " sub-agent completion(s) still pending; no wake-up is scheduled for them")
                else do
                  mMeta <- loadSessionMeta (sdPaths deps) sid
                  case mMeta of
                    Nothing -> releaseWake (sdWakeMutex deps) sid
                    Just meta -> do
                      globalLogIO DebugS (ls ("[idle-diag] wakeIdleSession: triggering synthetic turn for sid=" <> sessionIdText sid))
                      caps <- webAskCaps (sdBroker deps) (sdAskReply deps) sid
                      td <- mkWebTurnDepsFor deps sid
                      let adapter = mkWebTurnAdapter deps td caps
                      -- The synthetic message is a minimal prompt; the real
                      -- content the LLM sees comes from the sidecar completions
                      -- injected by runTurnBody.
                      --
                      -- [D3] The mutex is released even when the synthetic
                      -- turn throws: an exception in the turn must not leak
                      -- the per-session wake mutex for the lifetime of the
                      -- process (every later completion would then skip
                      -- with "wake mutex held" and the session could never
                      -- be woken again). The release also happens BEFORE
                      -- the re-check, so a follow-up frame (this loop's
                      -- next iteration, or a concurrent wake) can acquire
                      -- it.
                      -- [WU-5 DoD 3] The lists broadcast also happens inside
                      -- the finally: the wake turn is where a session names
                      -- itself, so subscribers must be told even when the
                      -- synthetic turn throws.
                      _ <- runSessionTurn td adapter meta Nothing idleWakeText
                             `finally` (releaseWake (sdWakeMutex deps) sid
                                        >> triggerBroadcast deps)
                      globalLogIO DebugS (ls ("[idle-diag] wakeIdleSession: synthetic turn completed for sid=" <> sessionIdText sid))
                      pending <- pendingCompletionCount (sdPaths deps) sid
                      when (pending > 0) $ do
                        globalLogIO DebugS (ls ("[idle-diag] wakeIdleSession: " <> T.pack (show pending)
                          <> " sub-agent completion(s) arrived during the wake-up turn: follow-up wake for sid="
                          <> sessionIdText sid))
                        loop (wakeTurns + 1)

    logSkipped :: Text -> IO ()
    logSkipped reason = do
      pendingCount <- pendingCompletionCount (sdPaths deps) sid
      globalLogIO WarningS
        (ls ("[idle-diag] wakeIdleSession: skipping (" <> reason <> ") sid=" <> sessionIdText sid
          <> " pendingCompletions=" <> T.pack (show pendingCount)))
      appendSessionLog (Just (sessionLogPath (sdPaths deps) sid)) "WARN"
        ("[idle-diag] wakeIdleSession: skipping (" <> reason <> "); pendingCompletions="
          <> T.pack (show pendingCount)
          <> " — they stay in the sidecar until a wake-up delivers them")
mkWebTurnAdapter :: SendDeps -> TurnDeps -> ChannelCaps -> TurnAdapter
mkWebTurnAdapter deps td caps = TurnAdapter
  { taCaps          = caps
  , taPreTurn       = \sid _meta t -> replyFanoutMessage (sdReplies deps) sid "web" t
  , taChannelLabel  = const "web"
  , taOnStop        = Just . replyFanout (sdReplies deps)
  , taOnToolCall    = Just $ \sid opName input ->
      broadcastToolCall (sdBroker deps) sid opName
        (TE.decodeUtf8 (BL.toStrict (A.encode input)))
        secretOpcodes
  , taOnTextDelta   = Nothing
  , taOnUserMessage = const (Just (pure ()))
  , taPostTurn      = \_ _ -> pure ()
  , taStartWiring   = \sessionBackends sid appEnv eCfg operatorCeiling _meta ->
      TurnEngine.buildStartWiring td sessionBackends sid appEnv eCfg operatorCeiling "web"
  , taAcceptedStops = Nothing
  , taOnTurnStart   = pure ()
  }

data SendOutcome
  = SendSlash Text (Maybe SessionId)
  | SendAssistant
  | SendAnswer Text
  | SendError Int Text
  | SendAttachmentError AttachmentError
  deriving stock (Eq, Show)

sendOutcomeJson :: SendOutcome -> (Int, Value)
sendOutcomeJson = \case
  SendSlash t mSid ->
    (200, object
      [ "kind" .= ("slash" :: Text)
      , "response" .= t
      , "session_id" .= (sessionIdText <$> mSid)
      ])
  SendAssistant  -> (200, object [ "kind" .= ("assistant" :: Text), "response" .= ("" :: Text) ])
  SendAnswer a   ->
    (200, object [ "kind" .= ("answer" :: Text), "response" .= ("✓ " <> a) ])
  SendError c m  -> (c, apiErrorJson (codeForStatus (mkStatus c "")) m)
  SendAttachmentError e ->
    (statusCode (attachmentErrorStatus e), attachmentErrorJson e)

sendOutcomeJsonForTurn :: Text -> SendOutcome -> (Int, Value)
sendOutcomeJsonForTurn tid outcome = case (outcome, sendOutcomeJson outcome) of
  (SendAssistant, (c, A.Object o)) -> (c, A.Object (KeyMap.insert (Key.fromText "turnId") (A.String tid) o))
  (_, r) -> r

newTurnId :: IO Text
newTurnId = ("t_" <>) . harnessIdToText <$> newHarnessId

mkSendMessageSource :: Maybe Text -> Maybe Text -> Maybe Text -> Maybe MessageSource
mkSendMessageSource mChannel mUserId mConversationId = do
  chText <- mChannel
  cidText <- mConversationId
  kind <- channelKindFromText chText
  cid <- either (const Nothing) Just (mkConversationId cidText)
  uid <- case mUserId of
    Nothing     -> Just Nothing
    Just uidTxt -> Just <$> either (const Nothing) Just (mkUserId uidTxt)
  either (const Nothing) Just (mkMessageSource cid kind uid mempty)

mkWebMessageSource :: SessionId -> Maybe Text -> Maybe Text -> Maybe MessageSource
mkWebMessageSource sid mPasskey mIp = do
  cid <- either (const Nothing) Just (mkConversationId ("web:" <> sessionIdText sid))
  kind <- channelKindFromText "web"
  uid <- case mPasskey of
    Nothing -> Just Nothing
    Just p  -> Just <$> either (const Nothing) Just (mkUserId p)
  let open = case mIp of
        Nothing -> Map.empty
        Just ip -> Map.singleton "clientIp" ip
  either (const Nothing) Just (mkMessageSource cid kind uid open)

-- | Mint the 'MessageSource' for a message one session sent another with
-- @SESSION_SEND@.
--
-- The sending agent's session id is the one thing that makes such a message
-- attributable: without it the message arrives in the receiving transcript
-- indistinguishable from something the operator typed, and the model in the
-- receiving session is told a person said it. So the channel is 'Agent'
-- (never the receiving surface's own kind), the sender is the @userId@, and
-- the conversation id is @agent:\<sender session id\>@ — server-derived from
-- the id the opcode already holds, never from message text, so it keeps the
-- invariant in 'Seal.Gateway.Types.MessageSource'.
--
-- 'Nothing' when the id cannot form a conversation id (only possible for a
-- session id longer than 'maxConversationIdLen', since the two charsets
-- overlap and 'SessionId' already excludes a leading dot). The caller sends
-- the message unattributed rather than refusing it: provenance is
-- attribution, not authorization, and losing it must not lose the message.
mkAgentMessageSource :: SessionId -> Maybe MessageSource
mkAgentMessageSource fromSid = do
  cid <- either (const Nothing) Just (mkConversationId ("agent:" <> sessionIdText fromSid))
  uid <- either (const Nothing) Just (mkUserId (sessionIdText fromSid))
  either (const Nothing) Just (mkMessageSource cid Agent (Just uid) mempty)

parseSendBody :: BL.ByteString -> (Text, Maybe MessageSource)
parseSendBody body =
  case A.decode body :: Maybe Value of
    Just (A.Object o) ->
      ( messageText (KeyMap.lookup (Key.fromText "message") o)
      , mkSendMessageSource
          (asText (KeyMap.lookup (Key.fromText "channel") o))
          (asText (KeyMap.lookup (Key.fromText "userId") o))
          (asText (KeyMap.lookup (Key.fromText "conversationId") o)) )
    _ -> ("", Nothing)
  where
    asText (Just (A.String t)) = Just t
    asText _                   = Nothing
    messageText (Just (A.String t)) = t
    messageText _                   = ""

parseSendAttachments :: BL.ByteString -> Either Text [Text]
parseSendAttachments body = case A.decode body :: Maybe Value of
  Just (A.Object o) -> case KeyMap.lookup (Key.fromText "attachments") o of
    Nothing -> Right []
    Just A.Null -> Right []
    Just (A.Array xs) -> traverse asId (toList xs)
    Just _ -> Left "attachments must be a list of attachment ids"
  _ -> Right []
  where
    asId (A.String t) = Right t
    asId _ = Left "attachments must be a list of attachment ids"

parseSendMode :: BL.ByteString -> SendMode
parseSendMode body = case A.decode body :: Maybe Value of
  Just (A.Object o) | KeyMap.lookup (Key.fromText "mode") o == Just (A.String "queue") -> SendQueued
  _ -> SendAnswersQuestion

-- | Handle POST /api/sessions/:id/send. Loads the session meta by id, routes
-- the text, runs the turn, and returns the 'SendOutcome'. A missing session
-- -> 404; an unknown provider / vault error -> 400; an internal failure ->
-- 500 (logged to stderr).
--
-- A @Plain@ message is offered to the session's pending @ASK_HUMAN@ question
-- first: if one is open, the text is delivered as the answer and the result
-- is 'SendAnswer' (no turn is started, and @ask_resolved@ is broadcast). This
-- is the only way a channel without answer buttons can reply, and it keeps
-- the message from queueing behind the write lock the blocked turn holds.
--
-- After a successful 'Plain'/'SlashCommand'/'NewSession' turn (any outcome
-- that is NOT 'SendError'), auto-tabs the session via
-- 'ensureTabForSession' (W2 invariant 2). The 'TabCommand'/'Focus'/'Inject'
-- routes return 'SendSlash' but no message was sent — they are explicitly
-- excluded from auto-tabbing. The auto-tab is gated on
-- 'Seal.Core.TurnEngine.shouldAutoTab' exactly as the turn engine's own is, so
-- a @\/bg@ session (@channel="bg"@) stays headless.
handleSend :: SendDeps -> SessionId -> Maybe MessageSource -> Text -> IO SendOutcome
handleSend deps sid mSrc rawText = do
  tid <- newTurnId
  handleSendTurn deps tid SendAnswersQuestion sid mSrc rawText

handleSendTurn :: SendDeps -> Text -> SendMode -> SessionId -> Maybe MessageSource -> Text -> IO SendOutcome
handleSendTurn deps tid mode sid mSrc rawText =
  handleSendTurnWithAttachments deps tid mode sid mSrc rawText []

handleSendTurnWithAttachments
  :: SendDeps -> Text -> SendMode -> SessionId -> Maybe MessageSource -> Text -> [Text]
  -> IO SendOutcome
handleSendTurnWithAttachments deps tid mode sid mSrc rawText attachmentIds = do
  mMeta <- loadSessionMeta (sdPaths deps) sid
  case mMeta of
    Nothing -> pure (SendError 404 "session not found")
    Just meta | not (null attachmentIds) -> case route rawText of
      Right (Plain t) -> do
        noteInboundMessage deps meta
        limits <- loadAttachmentLimits (configFilePath (sdPaths deps))
        taken <- takeAttachments (sdAttachments deps) (_attachmentLimits_maxFilesPerMessage limits) (smId meta) attachmentIds
        case taken of
          Left e -> pure (SendAttachmentError e)
          Right refs -> startPlainTurnWith deps tid meta mSrc t refs
      _ -> pure (SendAttachmentError (AttBadRequest "attachments can only be sent with a plain message"))
    Just meta -> case route rawText of
      Left (ParseError e) -> pure (SendSlash e Nothing)
      Right (Plain t) -> do
        noteInboundMessage deps meta
        mAnswered <- case mode of
          SendQueued -> pure Nothing
          SendAnswersQuestion
            | mayAnswer mSrc -> deliverNextAnswerResolvedId (sdAskReply deps) (smId meta) t
            | otherwise -> pure Nothing
        case mAnswered of
          Just (qid, answer, True) -> do
            broadcastAskResolved (sdBroker deps) (smId meta) qid "answered"
            pure (SendAnswer answer)
          _ -> startPlainTurn deps tid meta mSrc t
      Right (SlashCommand cmdName) -> do
        r <- runSlash deps meta mSrc rawText
        case r of
          SendError _ _ -> pure r
          _            -> do
            unless (isTabCommand cmdName) $
              when (shouldAutoTab meta) $
                ensureTabUnlessClosed (sdPaths deps) (sdTabsHandle deps) KindProvider (smId meta)
            triggerBroadcast deps
            pure r
      Right (NewSession _args) -> do
        r <- runSlash deps meta mSrc rawText
        case r of
          SendError _ _ -> pure r
          _            -> do
            when (shouldAutoTab meta) $
              ensureTabUnlessClosed (sdPaths deps) (sdTabsHandle deps) KindProvider (smId meta)
            triggerBroadcast deps
            pure r
      Right (TabCommand _)   -> pure (SendSlash "(tab commands are not supported over the web send endpoint)" Nothing)
      Right CurrentTab        -> do
        tl <- snapshotTabs (sdTabsHandle deps)
        pure $ case lookupByRef tl (BoundSession (smId meta)) of
          Just t  -> SendSlash (renderWebTab t) Nothing
          Nothing -> SendSlash "no current tab" Nothing
      Right (Focus _)        -> pure (SendSlash "(focus is a tab-level operation; use the sidebar)" Nothing)
      Right (Inject _ _)    -> pure (SendSlash "(inject is a tab-level operation; use the sidebar)" Nothing)

startPlainTurn :: SendDeps -> Text -> SessionMeta -> Maybe MessageSource -> Text -> IO SendOutcome
startPlainTurn deps tid meta mSrc t = startPlainTurnWith deps tid meta mSrc t []

startPlainTurnWith :: SendDeps -> Text -> SessionMeta -> Maybe MessageSource -> Text -> [AttachmentRef] -> IO SendOutcome
startPlainTurnWith deps tid meta mSrc t attachments = do
  let sid' = smId meta
      endTurn = broadcastTurnEnded (sdBroker deps) sid' tid
  abortFlag <- lookupOrCreateAbortFlag (sdAbortReg deps) sid'
  stops <- stopCount abortFlag
  broadcastTurnStarting (sdBroker deps) sid' tid
  void (forkIOLogged (sdLogger deps) "plainTurn" (do
    er <- withExceptionLogging (sdLogger deps) (Just (sessionLogPath (sdPaths deps) sid')) "plainTurn"
            (plainTurnAccepted deps tid meta mSrc (Just stops) t attachments)
          `onException` endTurn TurnFailed
    stopsNow <- stopCount abortFlag
    endTurn $ case er of
      Right (Right ()) | stopsNow > stops -> TurnStopped
                       | otherwise -> TurnCompleted
      _ -> TurnFailed
    case er of
      Left e -> sdTurnComplete deps sid' (Left (T.pack (show e)))
      Right (Left e) -> sdTurnComplete deps sid' (Left e)
      Right (Right ()) -> do
        sdTurnComplete deps sid' (Right ())
        when (shouldAutoTab meta) $
          ensureTabUnlessClosed (sdPaths deps) (sdTabsHandle deps) KindProvider sid'
        triggerBroadcast deps
    ))
  pure SendAssistant

-- | Send a plain text message without slash routing. Used by @SESSION_SEND@.
-- Handles answer-mode (offer the text as a pending-question answer first),
-- then starts a plain turn. Does NOT handle slash commands or attachments.
-- Returns a slim 'SendPlainOutcome' (not the full web-path 'SendOutcome').
-- | May this inbound message answer a pending question?
--
-- A message another session sent (@SESSION_SEND@ stamps an 'Agent' source) or
-- a background wake must never answer a person's question — the context-window
-- choice among them (someone other than the person must not be able to decide
-- to compact). A source-less send ('Nothing') is treated as a person: that is
-- the pre-existing rule on every other gateway path.
mayAnswer :: Maybe MessageSource -> Bool
mayAnswer Nothing = True
mayAnswer (Just ms) = msChannelKind ms `notElem` [Agent, Background]

handleSendPlain :: SendDeps -> Text -> SendMode -> SessionId -> Maybe MessageSource -> Text -> IO SendPlainOutcome
handleSendPlain deps tid mode sid mSrc t = do
  mMeta <- loadSessionMeta (sdPaths deps) sid
  case mMeta of
    Nothing -> pure (SPOError "session not found")
    Just meta -> do
      noteInboundMessage deps meta
      mAnswered <- case mode of
        SendQueued -> pure Nothing
        SendAnswersQuestion
          | mayAnswer mSrc -> deliverNextAnswerResolvedId (sdAskReply deps) (smId meta) t
          | otherwise -> pure Nothing
      case mAnswered of
        Just (qid, answer, True) -> do
          broadcastAskResolved (sdBroker deps) (smId meta) qid "answered"
          pure (SPOAnswered answer)
        _ -> do
          inFlight <- sessionTurnInFlight (sdLocks deps) (smId meta)
          void (startPlainTurn deps tid meta mSrc t)
          pure (if inFlight then SPOQueued else SPOStarted)

renderWebTab :: Tab -> Text
renderWebTab t =
  tabIndexToText (tIndex t) <> "  " <> T.pack (show (tKind t))
    <> maybe "" ("  " <>) (tLabel t)

isTabCommand :: Text -> Bool
isTabCommand cmdName =
  let headWord = T.takeWhile (/= ' ') (T.strip cmdName)
  in T.toCaseFold headWord == "tab"

triggerBroadcast :: SendDeps -> IO ()
triggerBroadcast deps =
  case sdBroker deps of
    Nothing     -> pure ()
    Just broker -> broadcastListsSnapshot broker (sdTabsHandle deps) (sdPaths deps)

-- | A person's message always wins: bring a marked session back to @active@,
-- grant it a tab and tell the other clients, before the turn runs.
--
-- This lives at message /ingress/, not at turn start. Two reasons, both
-- requirements: answering a pending question delivers a message without
-- starting a turn, and a synthetic turn ('wakeIdleSession', a sub-agent
-- completion) starts a turn with no message — a completion must not resurrect
-- a session the operator put away.
--
-- Callers invoke it only in a @Right (Plain t)@ arm, never before 'route': a
-- slash command is not a message, and @/tab@ keeps owning its own tab
-- lifecycle.
noteInboundMessage :: SendDeps -> SessionMeta -> IO ()
noteInboundMessage deps meta = do
  changed <- reactivateForMessage (sdPaths deps) (smId meta)
  when changed $ do
    when (shouldAutoTab meta) $
      ensureTabUnlessClosed (sdPaths deps) (sdTabsHandle deps) KindProvider (smId meta)
    triggerBroadcast deps

loadSessionMeta :: SealPaths -> SessionId -> IO (Maybe SessionMeta)
loadSessionMeta = readSessionMeta

plainTurn :: SendDeps -> SessionMeta -> Maybe MessageSource -> Text -> IO (Either Text ())
plainTurn deps meta mSrc t = do
  tid <- newTurnId
  plainTurnAccepted deps tid meta mSrc Nothing t []

plainTurnAccepted :: SendDeps -> Text -> SessionMeta -> Maybe MessageSource -> Maybe Int -> Text -> [AttachmentRef] -> IO (Either Text ())
plainTurnAccepted deps tid meta mSrc mStops t attachments = do
  td <- mkWebTurnDepsFor deps (smId meta)
  caps <- webTurnCaps (sdBroker deps) (sdAskReply deps) (smId meta) (Just tid)
  untitled <- isNothing <$> firstUserMessageSnippetFast (sdPaths deps) (smId meta)
  let base = mkWebTurnAdapter deps td caps
      adapter = base
        { taAcceptedStops = mStops
        , taOnTurnStart = broadcastTurnPhase (sdBroker deps) (smId meta) tid TurnRunning
        , taOnUserMessage = if untitled then const (Just (triggerBroadcast deps)) else taOnUserMessage base
        }
  outcome <- runSessionTurnWithAttachments td adapter meta mSrc t attachments
  pure (case toError outcome of
          Just err -> Left err
          Nothing  -> Right ())

sendSubagentAgain
  :: SendDeps -> SessionId -> Text -> Text
  -> IO (Either Text ())
sendSubagentAgain deps parentSid agentId goal = do
  mMeta <- loadSessionMeta (sdPaths deps) parentSid
  case mMeta of
    Nothing -> pure (Left "session not found")
    Just meta -> sendWith meta
  where
    sendWith meta = do
      td <- mkWebTurnDepsFor deps parentSid
      caps <- webTurnCaps (sdBroker deps) (sdAskReply deps) parentSid Nothing
      let adapter = mkWebTurnAdapter deps td caps
      appEnv <- mkEnv (sdLogger deps) defaultConfig
      eCfg <- loadRuntimeConfig (prConfigPath (sdProvider deps))
      let operatorCeiling = either (const defaultRetrievalMaxScanBytes) retrievalMaxScanBytes eCfg
          wiring = taStartWiring adapter (sdBackends deps) parentSid appEnv eCfg operatorCeiling meta
      r <- runApp appEnv $ opRun (agentStartOp wiring) localBackend (object
            [ "id" .= agentId
            , "goal" .= goal
            ])
      pure $ if orIsError r
        then Left (T.intercalate "\n" [ t | TrpText t <- orParts r ])
        else Right ()

runSlash :: SendDeps -> SessionMeta -> Maybe MessageSource -> Text -> IO SendOutcome
runSlash deps meta mSrc fullLine = do
  outVar <- newMVar ([] :: [Text])
  askCaps <- webAskCaps (sdBroker deps) (sdAskReply deps) (smId meta)
  let caps = askCaps { ccSend = \t' -> modifyMVar_ outVar (\acc -> pure (acc <> [t'])) }
      sid = smId meta
  td <- mkWebTurnDepsFor deps sid
  let
      perRequestCallDispatcher = webCallDispatcher deps td sid
  sessionSkills <- sessionSkillBackend td sid
  let perRequestRegistry = replaceCallSkillSpecs (sdRegistry deps)
        (skillCommandSpec sessionSkills perRequestCallDispatcher)
        (callCommandSpec perRequestCallDispatcher)
        (stopCommandSpecForSession (sdAbortReg deps) (bRunRecords (sdBackends deps)) sid
           (\s -> broadcastTurnsStopping (sdBroker deps) s >> cancelSessionQuestions deps s)
           (mkStopTranscriptWriter (sdPaths deps) (sdLocks deps) (sdBroker deps)))
        (modelCommandSpecForSession (sdProvider deps) (sdPaths deps) (pure sid)
           (mkModelTranscriptWriter (sdPaths deps) (sdLocks deps) (sdBroker deps)))
  activeBefore <- readIORef (srActive (sdSession deps))
  d <- ingest perRequestRegistry (sdPreprocess deps) (RawInbound fullLine)
  case d of
    DispatchAction (CommandAction act) -> do
      mFollowUp <- act caps
      chunks <- readMVar outVar
      mNewSid <- newSessionIdIfChangedFrom deps (smId activeBefore)
      case mFollowUp of
        Just t -> do
          _ <- plainTurnWithCaps deps meta mSrc caps t
          pure (SendSlash (T.intercalate "\n" chunks) mNewSid)
        Nothing -> pure (SendSlash (T.intercalate "\n" chunks) mNewSid)
    ShowText t -> pure (SendSlash t Nothing)
    Rejected t -> pure (SendError 400 t)
    PlainMessage t -> do
      er <- plainTurnWithCaps deps meta mSrc caps t
      case er of
        Left err -> pure (SendError 400 err)
        Right () -> do
          chunks <- readMVar outVar
          pure (SendSlash (T.intercalate "\n" chunks) Nothing)

newSessionIdIfChangedFrom :: SendDeps -> SessionId -> IO (Maybe SessionId)
newSessionIdIfChangedFrom deps beforeSid = do
  active <- readIORef (srActive (sdSession deps))
  if smId active == beforeSid
    then pure Nothing
    else pure (Just (smId active))

plainTurnWithCaps :: SendDeps -> SessionMeta -> Maybe MessageSource -> ChannelCaps -> Text -> IO (Either Text ())
plainTurnWithCaps deps meta mSrc caps t = do
  td <- mkWebTurnDepsFor deps (smId meta)
  let adapter = mkWebTurnAdapter deps td caps
  outcome <- runSessionTurn td adapter meta mSrc t
  pure (case toError outcome of
          Just err -> Left err
          Nothing  -> Right ())

webCallDispatcher :: SendDeps -> TurnDeps -> SessionId -> CallDispatcher
webCallDispatcher deps td sid callOpName val = do
  caps <- webAskCaps (sdBroker deps) (sdAskReply deps) sid
  TurnEngine.callDispatcher td caps sid "web" callOpName val

webAskCaps
  :: Maybe StreamBroker -> AskReplyStore -> SessionId -> IO ChannelCaps
webAskCaps mBroker store sid = webTurnCaps mBroker store sid Nothing

data LiveResponse = LiveResponse
  { _liveResponse_id :: !(Maybe Text)
  , _liveResponse_rev :: !Int
  , _liveResponse_text :: !Text
  }

webTurnCaps
  :: Maybe StreamBroker -> AskReplyStore -> SessionId -> Maybe Text -> IO ChannelCaps
webTurnCaps mBroker store sid mTurnId = do
  accRef <- newIORef ("" :: Text)
  respRef <- newIORef LiveResponse { _liveResponse_id = Nothing, _liveResponse_rev = 0, _liveResponse_text = "" }
  shownRef <- newIORef ("" :: Text)
  lastEditRef <- newIORef (Nothing :: Maybe UTCTime)
  lastLenRef <- newIORef (0 :: Int)
  let caps = def
        { ccSend = \delta -> case mBroker of
            Nothing -> pure ()
            Just broker -> do
              acc <- atomicModifyIORef' accRef (\a -> (a <> delta, a <> delta))
              _ <- atomicModifyIORef' respRef (\r -> (r { _liveResponse_text = _liveResponse_text r <> delta }, ()))
              now <- getCurrentTime
              mLast <- readIORef lastEditRef
              lastLen <- readIORef lastLenRef
              let newLen = T.length acc - lastLen
              when (shouldEdit streamUpdateConfig now mLast newLen) $ do
                live <- atomicModifyIORef' respRef (\r ->
                  let r' = r { _liveResponse_rev = _liveResponse_rev r + 1 } in (r', r'))
                for_ ((,) <$> _liveResponse_id live <*> mTurnId) $ \(rid, tid) ->
                  setLiveReply broker sid LiveReply
                    { _liveReply_responseId = rid, _liveReply_turnId = Just tid
                    , _liveReply_rev = _liveResponse_rev live, _liveReply_text = _liveResponse_text live }
                broadcast broker (BeEntryUpdate sid (streamingEntryJson
                  (_liveResponse_text live) acc (_liveResponse_id live) mTurnId (_liveResponse_rev live)))
                writeIORef shownRef (_liveResponse_text live)
                writeIORef lastEditRef (Just now)
                writeIORef lastLenRef (T.length acc)
        , ccResponseStart = do
            rid <- ("r_" <>) . harnessIdToText <$> newHarnessId
            writeIORef respRef LiveResponse { _liveResponse_id = Just rid, _liveResponse_rev = 0, _liveResponse_text = "" }
            writeIORef shownRef ""
            for_ mBroker (`clearLiveReply` sid)
            pure (Map.fromList (("responseId", A.String rid) : [ ("turnId", A.String t) | Just t <- [mTurnId] ]))
        , ccResponseRestart = do
            r <- readIORef respRef
            let dead = _liveResponse_text r
            shown <- readIORef shownRef
            writeIORef shownRef ""
            acc <- atomicModifyIORef' accRef (\a ->
              let a' = if dead `T.isSuffixOf` a then T.dropEnd (T.length dead) a else a
              in (a', a'))
            writeIORef respRef r { _liveResponse_text = "" }
            writeIORef lastEditRef Nothing
            writeIORef lastLenRef (T.length acc)
            unless (T.null shown) $ for_ mBroker $ \broker -> do
              live <- atomicModifyIORef' respRef (\x ->
                let x' = x { _liveResponse_rev = _liveResponse_rev x + 1 } in (x', x'))
              for_ ((,) <$> _liveResponse_id live <*> mTurnId) $ \(rid, tid) ->
                setLiveReply broker sid LiveReply
                  { _liveReply_responseId = rid, _liveReply_turnId = Just tid
                  , _liveReply_rev = _liveResponse_rev live, _liveReply_text = "" }
              broadcast broker (BeEntryUpdate sid (streamingEntryJson
                "" acc (_liveResponse_id live) mTurnId (_liveResponse_rev live)))
        , ccPrompt = \(AskPrompt q opts kind) -> do
            askIdRef <- newIORef (Nothing :: Maybe AskId)
            let notify qid = do
                  writeIORef askIdRef (Just qid)
                  announceAsk mBroker store sid q opts kind qid
                reportNeedsYou = reportSessionAsks mBroker store sid
                cleanup = do
                  mQid <- readIORef askIdRef
                  for_ mQid $ \qid -> do
                    _ <- cancelAsk store qid
                    broadcastAskResolved mBroker sid qid "cancelled"
            outcome <- ((case kind of
              AkGate -> askGate store sid q Nothing notify
              AkAskHuman -> do
                r <- askHumanWithOptions store sid q opts notify
                pure (fmap (AskReply ScopeOnce) r))
              `onException` cleanup)
              `finally` reportNeedsYou
            pure $ case (kind, outcome) of
              (_, Right ar) -> arText ar
              (AkGate, Left AoTimedOut) -> sentinelTimedOut
              (AkGate, Left _) -> sentinelCancelled
              (AkAskHuman, Left AoTimedOut) -> "(timed out — no answer given)"
              (AkAskHuman, Left AoCancelled) -> "(cancelled — no answer given)"
              (AkAskHuman, Left AoAnswered) -> "(no answer given)"
        }
  pure caps

streamUpdateConfig :: StreamProgressConfig
streamUpdateConfig = StreamProgressConfig
  { spcEnabled = True
  , spcEditIntervalMs = 1500
  , spcBufferThreshold = 80
  , spcCursor = "\x2589"
  }

streamingEntryJson :: Text -> Text -> Maybe Text -> Maybe Text -> Int -> Value
streamingEntryJson text turnText mResponseId mTurnId rev = object
  [ "id"        .= ("streaming" :: Text)
  , "turnText"  .= turnText
  , "responseId" .= mResponseId
  , "turnId"    .= mTurnId
  , "rev"       .= rev
  , "timestamp" .= ("" :: Text)
  , "direction" .= ("response" :: Text)
  , "payload"   .= object
      [ "content" .= [object ["type" .= ("text" :: Text), "text" .= text]]
      ]
  , "harness"   .= (Nothing :: Maybe Text)
  , "model"     .= (Nothing :: Maybe Text)
  , "channel"   .= (Nothing :: Maybe Text)
  , "userId"    .= (Nothing :: Maybe Text)
  , "internal"  .= (Nothing :: Maybe Bool)
  , "raw"       .= ("" :: Text)
  ]

cancelSessionQuestions :: SendDeps -> SessionId -> IO ()
cancelSessionQuestions deps sid = do
  open <- pendingForSession (sdAskReply deps) sid
  cancelSessionAsks (sdAskReply deps) sid
  for_ open $ \q -> broadcastAskResolved (sdBroker deps) sid (pqiId q) "cancelled"

broadcastAskResolved
  :: Maybe StreamBroker -> SessionId -> AskId -> Text -> IO ()
broadcastAskResolved mBroker sid qid resolution =
  case mBroker of
    Nothing -> pure ()
    Just broker ->
      broadcast broker (BeAskResolved sid (object
        [ "id" .= askIdText qid
        , "resolution" .= resolution
        ]))

handleSetupRepo :: SendDeps -> SessionId -> Text -> Maybe Text -> IO (Either Text Text)
handleSetupRepo deps sid url mBranch =
  case validateSetupRepoArgs url mBranch of
    Left err -> pure (Left err)
    Right (cleanUrl, validBranch) -> do
      mMeta <- loadSessionMeta (sdPaths deps) sid
      case mMeta of
        Nothing -> pure (Left "session not found")
        Just _targetMeta -> do
          td <- mkWebTurnDepsFor deps sid
          let dispatcher = webCallDispatcher deps td sid
              payload = setupRepoInput cleanUrl (fmap branchNameText validBranch)
          res <- dispatcher (OpName "SETUP_REPO") payload
          case res of
            Left dErr -> pure (Left ("SETUP_REPO dispatch failed: " <> renderDispatchError dErr))
            Right opRes ->
              if orIsError opRes
                then pure (Left (opResultText opRes))
                else pure (Right (opResultText opRes))

setupRepoInput :: Text -> Maybe Text -> Value
setupRepoInput url mBranch =
  case fmap T.strip mBranch of
    Just b | not (T.null b) -> object ["url" .= url, "branch" .= b]
    _                       -> object ["url" .= url]

validateSetupRepoArgs :: Text -> Maybe Text -> Either Text (Text, Maybe BranchName)
validateSetupRepoArgs url mBranch = parseSetupRepoInput (setupRepoInput url mBranch)

opResultText :: OpResult -> Text
opResultText r = T.intercalate "\n" [ t | TrpText t <- orParts r ]

handleAnswerDelivery
  :: SendDeps -> SessionId -> Text -> ApprovalScope -> IO (Either Text Bool)
handleAnswerDelivery deps sid qidTxt scope =
  case parseAskId qidTxt of
    Left e -> pure (Left e)
    Right qid -> do
      let reply = AskReply scope (approvalScopeText scope)
      accepted <- deliverAnswer (sdAskReply deps) qid reply
      when accepted $ do
        broadcastAskResolved (sdBroker deps) sid qid "answered"
        mMeta <- loadSessionMeta (sdPaths deps) sid
        for_ mMeta (noteInboundMessage deps)
      pure (Right accepted)

handleAnswerTextDelivery
  :: SendDeps -> SessionId -> Text -> Text -> IO (Either Text Bool)
handleAnswerTextDelivery deps sid qidTxt answerText =
  case parseAskId qidTxt of
    Left e -> pure (Left e)
    Right qid -> do
      mKind <- lookupAskKind (sdAskReply deps) qid
      let accept reply = do
            accepted <- deliverAnswer (sdAskReply deps) qid reply
            when accepted $ do
              broadcastAskResolved (sdBroker deps) sid qid "answered"
              mMeta <- loadSessionMeta (sdPaths deps) sid
              for_ mMeta (noteInboundMessage deps)
            pure (Right accepted)
      case mKind of
        Just AkGate ->
          case gateDeliveryWord answerText of
            Just scope -> accept (AskReply scope (approvalScopeText scope))
            Nothing -> pure (Left "gate questions accept only approval scope words (e.g. 'allow once', 'reject')")
        _ -> accept (AskReply ScopeOnce answerText)

parseAnswerBody :: BL.ByteString -> Either Text (Either ApprovalScope Text)
parseAnswerBody body =
  case A.decode body :: Maybe A.Value of
    Just (A.Object o) ->
      let mScope  = KeyMap.lookup (Key.fromText "scope") o
          mAnswer = KeyMap.lookup (Key.fromText "answer") o
      in case (mScope, mAnswer) of
        (Just (A.String t), Nothing) ->
          case parseApprovalScope t of
            Right scope -> Right (Left scope)
            Left e -> Left e
        (Nothing, Just (A.String t)) -> Right (Right t)
        (Just _, Just _) -> Left "ambiguous: send either {scope} or {answer}, not both"
        (Nothing, Nothing) -> Left "missing 'scope' or 'answer' field"
        (Just _, Nothing) -> Left "invalid 'scope' field (expected a string)"
        (Nothing, Just _) -> Left "invalid 'answer' field (expected a string)"
    _ -> Left "invalid JSON body"

handleAskCancel
  :: SendDeps -> SessionId -> Text -> IO (Either Text Bool)
handleAskCancel deps sid qidTxt =
  case parseAskId qidTxt of
    Left e -> pure (Left e)
    Right qid -> do
      mKind <- lookupAskKind (sdAskReply deps) qid
      case mKind of
        Just AkGate -> do
          accepted <- deliverAnswer (sdAskReply deps) qid
                       (AskReply ScopeRejected (approvalScopeText ScopeRejected))
          when accepted $
            broadcastAskResolved (sdBroker deps) sid qid "rejected"
          pure (Right accepted)
        _ -> do
          cancelled <- cancelAsk (sdAskReply deps) qid
          when cancelled $
            broadcastAskResolved (sdBroker deps) sid qid "cancelled"
          pure (Right cancelled)
