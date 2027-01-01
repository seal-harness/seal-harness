{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.Loop
  ( runTurn
  , runTurnWithAttachments
  , runTurnWithCompletions
  , defaultMaxTokens
  , gateRePromptLimit
  , ChildStopKind (..)
  , childStopKind
  , aggregateStreamEvents
  , stripToolCallXml, findAllInvokeCalls
  , requestMeta
  ) where

import Control.Exception (SomeException, catch, throwIO)
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race)
import Control.Monad (unless, when)
import Data.Maybe (isJust)
import Control.Monad.IO.Class (liftIO)
import Data.Aeson (Value (..), object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Lazy.Char8 qualified as BLC
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime, getCurrentTime, diffUTCTime)
import qualified System.IO as IO
import Seal.Agent.Env (AgentEnv (..))
import Seal.Agent.Images (ImageCache, ImageLoader (..), loadImages, newImageCache)
import Seal.Attachment (AttachmentRef)
import Seal.Agent.StreamTimeout
import Seal.Agent.Injection (Injection (..), injectionMarker)
import Seal.Agent.ContextUsage
  ( TokenCost (..), estimateTokenCount, imageCostModelFor )
import Seal.Agent.VccCompaction (VccConfig, vccCompaction)
import Seal.Agent.ContextCompaction
  ( Checkpoint (..), CompactionChunk (..), CompactionConfig (..), CompactionReason (..),
    CompactionPlan (..), CompactionResult (..), ContextAnchor (..),
    SummaryCheckpoint, RequestPlan (..),
    anchorFor, checkpointMessage, checkpointMeta, compactionConfigFor,
    compactionSystemPrompt,
    finalizeCompaction, isMeasurement, mergeSummaryPrompt,
    newestAnchor, newestCheckpoint, parseCheckpoint, planCompaction, planRequest,
    usableWindowTokens )

import Seal.Core.ChannelKind (channelKindToText)
import Seal.Core.MessageSource
  ( MessageSource (..), conversationIdText, userIdText )
import Seal.Core.Types (ModelId (..), OpName (..), ToolCallId (..), TrustLevel (..), sessionIdText)
import Seal.Agent.ContextChoice
  ( ChoiceAnswer (..), contextBlocked, contextTooLargeWarning
  , choicePromptOptions, choicePromptQuestion, noticeAutoHandoff
  , noticeCompact, noticeHandoffFailed, noticeManualHandoff, noticeNoChoice
  , noticeUnattended, parseChoice, ChoiceOutcome (..) )
import Seal.Channel.Caps (AskPrompt (..), ChannelCaps (..))
import Seal.Handles.AskReply
  ( ApprovalScope (..), AskKind (..), checkApproval, recordApproval
  , noPromptReply, parseGateReply, sentinelCancelled, sentinelTimedOut )
import Seal.Handles.Transcript
  ( IndexedTranscriptHandle (..), IndexedTranscriptWrite (..), redactMessages )
import Seal.ISA.Dispatch (DispatchError (..), dispatch)
import Seal.Audit.Log (globalAuditWrite)
import Seal.Audit.Predicate (shouldAudit, extractAction, extractTargetId)
import Seal.Tools.Exec.Abort (beginTurn, isAborted)
import Seal.Tools.Exec.UIO.Internal (UIOEnv (..))
import Seal.Tools.Exec.UntrustedIO (UntrustedIO (..), renderUntrustedErr)
import Seal.Tools.Timeout (ToolError (..), ToolTimeoutConfig (..), renderToolError)
import Seal.Tools.OutputLog
  ( CallLog (..), OutputSink (..), allocateCallLog, loggedOpcode, referenceLine )
import Seal.Tools.OutputTransform (applyTransform)
import Seal.ISA.Opcode (OpResult (..), Opcode, opAuthorize, opTrust, opBlocking)
import Seal.ISA.Registry (registryToolDefs', lookupOp, secretOpNames)
import Seal.ISA.RepeatDetect
  (RepeatVerdict (..), recordCall, repeatScope, repeatWarnNote, repeatBlockedMessage)
import Seal.Providers.Class
import Seal.Providers.ContextWindow (modelContextWindow)
import Seal.Security.Scrub (scrubDetail, scrubbedText)
import Seal.Security.Policy (AutonomyLevel (..))
import Seal.Session.Log
  ( appendSessionLog
  , logTurnStart, logTurnEnd, logProviderError, logMaxTurns
  , logTruncation, logTruncationGiveUp
  , maxLengthContinueRetries
  , logModelResponse, logStreamResult, logToolDispatch
  , logDegenerateResponse
  , logRetryAttempt, logRetryExhausted )
import Seal.Transcript.Entries
  ( EnvelopeDelta (..), EntryKind (..), EntryRecord (..) )
import Seal.Transcript.Origin (annotateOrigins, originFromSource)
import Seal.Transcript.ToolPairing (closeOpenToolCalls)
import Seal.Transcript.ToolTally (tallyOf, withTally)
import Seal.Transcript.TurnFailure (FailureCause (..), ProviderFailed (..), classifyProviderError)
import Seal.Types.App (App)

data ChildStopKind
  = CskMaxTurns
  | CskProviderError
  | CskRetryExhausted
  | CskTruncation
  | CskAbort
  deriving stock (Eq, Show)

stoppedMarker :: Text
stoppedMarker = "(stopped)"

stoppedNotice :: Text -> Text
stoppedNotice partial
  | T.null (T.strip partial) = stoppedMarker
  | otherwise = partial <> "\n\n" <> stoppedMarker

childStopKind :: Text -> Maybe ChildStopKind
childStopKind t
  | t == stoppedMarker || ("\n\n" <> stoppedMarker) `T.isSuffixOf` t = Just CskAbort
  | "(stopped: reached the " `T.isInfixOf` t = Just CskMaxTurns
  | "(stopped: response truncated at the " `T.isInfixOf` t = Just CskTruncation
  | "provider error: " `T.isInfixOf` t = Just CskProviderError
  | "The model returned an unusable response" `T.isInfixOf` t = Just CskRetryExhausted
  | otherwise = Nothing

defaultMaxTokens :: Int
defaultMaxTokens = 65536

gateRePromptLimit :: Int
gateRePromptLimit = 3

data DenialReason
  = DrNoAnswer
  | DrTimedOut
  | DrCancelled
  | DrChildNoPrompt
  deriving stock (Eq, Show)

denialReasonText :: DenialReason -> Text
denialReasonText DrNoAnswer      = "no_answer"
denialReasonText DrTimedOut      = "timed_out"
denialReasonText DrCancelled     = "cancelled"
denialReasonText DrChildNoPrompt = "child_no_prompt"

continuationPrompt :: Text
continuationPrompt = injectionMarker InContinuation

responseOutcome :: Text -> Map.Map Text Value -> Map.Map Text Value
responseOutcome outcome = Map.insert "outcome" (String outcome)

requestMeta :: Text -> Maybe MessageSource -> Map.Map Text Value
requestMeta fallbackChannel mSrc =
  Map.fromList $
    [ ("channel", String effectiveChannel) ] <> conversationIdField <> userIdField <> openFields
  where
    effectiveChannel = case mSrc of
      Nothing -> fallbackChannel
      Just ms -> channelKindToText (msChannelKind ms)
    conversationIdField = case mSrc of
      Nothing -> []
      Just ms -> [("conversationId", String (conversationIdText (msConversationId ms)))]
    userIdField = case mSrc >>= msUserId of
      Nothing -> []
      Just u  -> [("userId", String (userIdText u))]
    openFields = case mSrc of
      Nothing -> []
      Just ms -> [ (k, String v) | (k,v) <- Map.toList (msOpen ms) ]

runTurn :: AgentEnv -> Text -> App ()
runTurn env userText = runTurnWithAttachments env userText []

runTurnWithAttachments :: AgentEnv -> Text -> [AttachmentRef] -> App ()
runTurnWithAttachments env = runTurnWithCompletions env (pure [])

data TurnLatches = TurnLatches
  { tlWarned :: !(IORef Bool)
  , tlChoice :: !(IORef (Maybe ChoiceOutcome))
  , tlAnchor :: !(IORef (Maybe ContextAnchor))
  }

runTurnWithCompletions :: AgentEnv -> IO [Message] -> Text -> [AttachmentRef] -> App ()
runTurnWithCompletions env drainCompletions userText attachments = do
  liftIO (beginTurn (aeAbortFlag env))
  prior <- liftIO (itwReadConversation (aeTranscript env))
  entries <- liftIO (itwReadEntries (aeTranscript env))
  let mCheckpoint0 = newestCheckpoint entries (length prior)
  let userBlocks = [CbAttachment r noImageData | r <- attachments]
                   <> [CbText userText | not (T.null userText) || null attachments]
      userMsg = (Message User userBlocks)
                  { msgOrigin = originFromSource <$> aeMessageSource env }
      turn0   = prior <> [userMsg]
  liftIO $ do
    now <- getCurrentTime
    let env0 = EnvelopeDelta
          { edModel = Just (aeModel env)
          , edSystem = Just (aeSystem env)
          , edTools = Just (registryToolDefs' (aeOnDemandSchemas env) (aeRegistry env))
          , edToolChoice = Just ToolAuto
          , edMaxTokens = Just defaultMaxTokens
          }
        entry = EntryRecord
          { erId = ""
          , erTimestamp = now
          , erKind = EKRequest
          , erConvLen = length turn0
          , erEnvelope = Just env0
          , erUsage = Nothing
          , erStop = Nothing
          , erDurationMs = Nothing
          , erHarness = Nothing
          , erCorrelation = Nothing
          , erMeta = requestMeta (aeChannel env) (aeMessageSource env)
          }
    case aeOnUserMessage env of
      Just after -> do
        itwRecordAndAck (aeTranscript env) (IndexedTranscriptWrite turn0 entry)
        liftIO after
        liftIO (aeOnEntry env)
      Nothing ->
        itwRecordAsync (aeTranscript env) (IndexedTranscriptWrite turn0 entry)
  imageCache <- liftIO newImageCache
  warnedRef <- liftIO (newIORef False)
  choiceRef <- liftIO (newIORef (Nothing :: Maybe ChoiceOutcome))
  -- Seed the anchor from the provider's last recorded measurement. Entries
  -- do not record the provider label, so stamp the current one.
  let seedAnchor = fmap (\a -> a { caProvider = aeProviderLabel env })
                       (newestAnchor entries)
  anchorRef <- liftIO (newIORef seedAnchor)
  go entries (TurnLatches warnedRef choiceRef anchorRef) imageCache (aeMaxTurns env) 0 turn0 mCheckpoint0
  where
    notifyStop :: Text -> IO ()
    notifyStop text =
      case aeOnStop env of
        Just fanout -> fanout text
        Nothing     -> pure ()
    deliverFinal :: Bool -> Text -> IO ()
    deliverFinal streamed text =
      case aeOnStop env of
        Just fanout -> do
          fanout text
          writeIORef (aeStopFanoutDone env) True
        Nothing
          | streamed  -> pure ()
          | otherwise -> ccSend (aeCaps env) text
    deliverStopped :: Bool -> Text -> IO ()
    deliverStopped streamedPartial notice =
      case aeOnStop env of
        Just fanout -> do
          fanout notice
          writeIORef (aeStopFanoutDone env) True
        Nothing
          | streamedPartial && notice /= stoppedMarker -> ccSend (aeCaps env) ("\n\n" <> stoppedMarker)
          | otherwise -> ccSend (aeCaps env) notice
    imageLoader = ImageLoader
      { _imageLoader_supported = case aeProvider env of
          SomeProvider p -> supportsImages p (aeModel env)
      , _imageLoader_read = \name limit ->
          either (Left . renderUntrustedErr) Right
            <$> uioReadUpload (uieUntrustedIO (aeUIOEnv env)) name limit
      }
    go :: [EntryRecord] -> TurnLatches -> ImageCache -> Int -> Int -> [Message] -> Maybe Checkpoint -> App ()
    go entries0 latches ic n l m mCp = do
      completions <- liftIO drainCompletions
      let m' = if null completions then m else m <> completions
      goWithRetry entries0 latches ic n l m' mCp (aeMaxModelRetries env)

    goWithRetry :: [EntryRecord] -> TurnLatches -> ImageCache -> Int -> Int -> [Message] -> Maybe Checkpoint -> Int -> App ()
    goWithRetry _ _ _ 0 _ msgs _ _ = liftIO $ do
      logMaxTurns (aeLogPath env)
      let stopMsg = "(stopped: reached the " <> T.pack (show (aeMaxTurns env))
            <> "-turn limit for this message. Ask again to continue, "
            <> "or raise `max_turns` in config.toml.)"
          assistantMsg = Message Assistant [CbText stopMsg]
          conv = msgs <> [assistantMsg]
      now <- getCurrentTime
      let entry = EntryRecord
            { erId = ""
            , erTimestamp = now
            , erKind = EKResponse
            , erConvLen = length conv
            , erEnvelope = Nothing
            , erUsage = Nothing
            , erStop = Nothing
            , erDurationMs = Nothing
            , erHarness = Nothing
            , erCorrelation = Nothing
            , erMeta = responseOutcome "max_turns" Map.empty
            }
      itwRecordAndAck (aeTranscript env) (IndexedTranscriptWrite conv entry)
      aeOnEntry env
      ccSend (aeCaps env) stopMsg
      notifyStop stopMsg
    goWithRetry entries0 latches imageCache n lenContinue msgs mCheckpoint retriesRemaining = do
      liftIO (logTurnStart (aeLogPath env) n)
      tStart <- liftIO getCurrentTime
      anchorNow <- liftIO (readIORef (tlAnchor latches))
      let tools = registryToolDefs' (aeOnDemandSchemas env) (aeRegistry env)
          ModelId modelText = aeModel env
          providerLabel = aeProviderLabel env
          imageCost = imageCostModelFor providerLabel modelText
          cost = TokenCost imageCost (replaysThinkingSome (aeProvider env))
          cfg = compactionConfigFor defaultMaxTokens modelText imageCost
          view0 = viewWithCheckpoint mCheckpoint msgs
          validAnchor = case anchorNow of
            Just a
              | isJust (anchorFor a providerLabel (aeModel env)
                  (aeSystem env) tools
                  (cpKeptFrom <$> mCheckpoint) (length msgs)) -> Just a
            _ -> Nothing
          plan = planRequest cost providerLabel modelText (aeSystem env)
                   view0 tools defaultMaxTokens validAnchor
          due = modelContextWindow modelText > 0 && rpTruncate plan
      when (contextBlocked entries0 && due) $ liftIO $ do
        alreadyWarned <- readIORef (tlWarned latches)
        unless alreadyWarned $ do
          writeIORef (tlWarned latches) True
          ccContextNotice (aeCaps env) contextTooLargeWarning
      mSend <-
        if due
          then do
            mKnown <- liftIO (readIORef (tlChoice latches))
            answer <- case mKnown of
              Just outcome -> pure (Right outcome)
              Nothing -> do
                a <- liftIO (ccContextChoice (aeCaps env)
                              (AskPrompt choicePromptQuestion choicePromptOptions AkAskHuman))
                case a of
                  ChoiceNoPerson -> pure (Left ChoiceNoPerson)
                  ChoiceReply raw -> do
                    let oc = parseChoice raw
                    liftIO (writeIORef (tlChoice latches) (Just oc))
                    pure (Right oc)
            case answer of
              Left _ -> liftIO $ do
                ccContextNotice (aeCaps env) noticeUnattended
                throwIO (ProviderFailed CauseContextTooLarge Nothing)
              Right oc -> case oc of
                OutcomeCompact -> do
                  mNew <- compactConversation cfg mCheckpoint msgs
                  when (isJust mNew) $
                    liftIO (writeIORef (tlAnchor latches) Nothing)
                  let cp = if isJust mNew then mNew else mCheckpoint
                      view' = viewWithCheckpoint cp msgs
                      estimate' = estimateTokenCount cost (aeSystem env) view' tools
                  when (estimate' > usableWindowTokens cfg) $
                    liftIO (throwIO (ProviderFailed CauseContextTooLarge
                      (Just ("context still too large after compaction: "
                             <> T.pack (show estimate') <> " tokens for a "
                             <> T.pack (show (usableWindowTokens cfg)) <> "-token budget"))))
                  when (isJust mNew) $
                    liftIO (ccContextNotice (aeCaps env) noticeCompact)
                  pure (Just (cp, view'))
                OutcomeAutoHandoff -> do
                  let candidate = "Continue the work from session "
                        <> sessionIdText (aeSession env) <> ": " <> T.take 300 userText
                  mNewSid <- liftIO (ccContextHandoff (aeCaps env) candidate)
                  liftIO (ccContextNotice (aeCaps env)
                            (maybe noticeHandoffFailed noticeAutoHandoff mNewSid))
                  endTurnWithoutRequest
                  pure Nothing
                OutcomeManualHandoff -> do
                  liftIO (ccContextNotice (aeCaps env) noticeManualHandoff)
                  endTurnWithoutRequest
                  pure Nothing
                OutcomeNoChoice -> do
                  liftIO (ccContextNotice (aeCaps env) noticeNoChoice)
                  endTurnWithoutRequest
                  pure Nothing
          else pure (Just (mCheckpoint, view0))
      case mSend of
        Nothing -> pure ()
        Just (mCheckpoint', sendMsgs) -> do
          stoppedBefore <- liftIO (isAborted (aeAbortFlag env))
          if stoppedBefore
            then do
              liftIO $ do
                now <- getCurrentTime
                let assistantMsg = Message Assistant [CbText stoppedMarker]
                    conv = msgs <> [assistantMsg]
                    entry = EntryRecord
                      { erId = ""
                      , erTimestamp = now
                      , erKind = EKResponse
                      , erConvLen = length conv
                      , erEnvelope = Nothing
                      , erUsage = Nothing
                      , erStop = Nothing
                      , erDurationMs = Nothing
                      , erHarness = Nothing
                      , erCorrelation = Nothing
                      , erMeta = responseOutcome "stopped" Map.empty
                      }
                itwRecordAndAck (aeTranscript env) (IndexedTranscriptWrite conv entry)
                aeOnEntry env
              liftIO (deliverStopped False stoppedMarker)
            else do
                  let req0 = CompletionRequest
                              { crModel = aeModel env
                              , crSystem = aeSystem env
                              , crMessages = annotateOrigins (closeOpenToolCalls sendMsgs)
                              , crTools = tools
                              , crToolChoice = ToolAuto
                              , crMaxTokens = defaultMaxTokens
                              }
                  eLoaded <- liftIO (loadImages imageLoader imageCache req0)
                  req <- case eLoaded of
                    Left cause -> liftIO (throwIO (ProviderFailed cause Nothing))
                    Right r -> pure r
                  liftIO (appendDebugRequest (aeDebugRequestsPath env) req)
                  respMeta <- liftIO (ccResponseStart (aeCaps env))
                  collectedRef <- liftIO (newIORef ([] :: [StreamEvent]))
                  streamStart <- liftIO getCurrentTime
                  progressRef <- liftIO (newIORef (initialStreamProgress streamStart))
                  let streamSends = ccStreaming (aeCaps env)
                      isTransient = isTransientError
                      onEvent ev = do
                        case ev of
                          StreamTextChunk delta ->
                            case aeOnTextDelta env of
                              Just hook -> hook delta
                              Nothing
                                | streamSends -> ccSend (aeCaps env) delta
                                | otherwise   -> pure ()
                          _ -> pure ()
                        evNow <- getCurrentTime
                        modifyIORef' progressRef (noteStreamEvent evNow ev)
                        modifyIORef' collectedRef (++ [ev])
                        pure True
                      onAttempt :: Int -> IO (StreamEvent -> IO Bool)
                      onAttempt attempt = do
                        when (attempt > 0) $ do
                          writeIORef collectedRef []
                          ccResponseRestart (aeCaps env)
                        pure onEvent
                  let abortPoll = do
                        aborted <- isAborted (aeAbortFlag env)
                        if aborted then pure () else do
                          threadDelay 100_000
                          abortPoll
                  stoppedAlready <- liftIO (isAborted (aeAbortFlag env))
                  mResult <- if stoppedAlready then pure (Left ()) else
                    liftIO (race abortPoll
                              (race (runStreamWatchdog (aeStreamTimeout env) progressRef)
                                    (providerStreamWithRetry (aeProvider env) isTransient req onAttempt)))
                  estream <- liftIO $ case mResult of
                    Left ()           -> pure (Left "(stopped)")
                    Right (Right r)   -> pure r
                    Right (Left kill) -> do
                      killNow <- getCurrentTime
                      progressNow <- readIORef progressRef
                      let ModelId m = aeModel env
                      pure (Left (renderStreamKill (aeStreamTimeout env) kill killNow progressNow
                                    (aeProviderLabel env) m))
                  liftIO (logStreamResult (aeLogPath env) estream)
                  case estream of
                    Left err -> liftIO $ do
                      let isStop = err == "(stopped)"
                          cause = classifyProviderError err
                      unless isStop $ logProviderError (aeLogPath env) err
                      appendDebugResponseError (aeDebugResponsePath env) n err
                      events <- readIORef collectedRef
                      let partial = T.concat [ t | StreamTextChunk t <- events ]
                          noText = T.null (T.strip partial)
                          savePartial outcome text = do
                            let conv = msgs <> [Message Assistant [CbText text]]
                            now <- getCurrentTime
                            let entry = EntryRecord
                                  { erId = ""
                                  , erTimestamp = now
                                  , erKind = EKResponse
                                  , erConvLen = length conv
                                  , erEnvelope = Nothing
                                  , erUsage = Nothing
                                  , erStop = Nothing
                                  , erDurationMs = Nothing
                                  , erHarness = Nothing
                                  , erCorrelation = Nothing
                                  , erMeta = responseOutcome outcome respMeta
                                  }
                            itwRecordAndAck (aeTranscript env) (IndexedTranscriptWrite conv entry)
                            aeOnEntry env
                      unless isStop $ do
                        when (cause == CauseReplyBrokeOff && not noText) $ savePartial "broke-off" partial
                        throwIO (ProviderFailed cause (Just err))
                      savePartial "stopped" (if noText then stoppedMarker else partial)
                      deliverStopped (streamSends || isJust (aeOnTextDelta env)) (stoppedNotice partial)
                    Right outcome -> do
                      events <- liftIO (readIORef collectedRef)
                      let resp = aggregateStreamEvents events outcome
                      liftIO (logModelResponse (aeLogPath env) (rsStop resp) (rsContent resp))
                      liftIO (appendDebugResponse (aeDebugResponsePath env) n events outcome resp)
                      let toolUses = [b | b@CbToolUse{} <- rsContent resp]
                          texts = [t | CbText t <- rsContent resp]
                          isDegenerate = null toolUses && null texts && rsStop resp /= StopMaxTokens
                      if isDegenerate
                        then do
                          liftIO (logDegenerateResponse (aeLogPath env) (rsStop resp) (rsContent resp))
                          -- Degenerate: do NOT call handleResponse (preserves transcript
                          -- invariant). Retry with backoff or show user-facing error.
                          let retriesUsed = aeMaxModelRetries env - retriesRemaining
                              attempt = retriesUsed + 1
                          if retriesRemaining > 0
                            then do
                              let delayMs = backoffDelayMs (aeRetryBaseDelayMs env) attempt
                              liftIO (logRetryAttempt (aeLogPath env) attempt (aeMaxModelRetries env) "degenerate response" delayMs)
                              liftIO (threadDelay (delayMs * 1000))
                              goWithRetry entries0 latches imageCache n lenContinue msgs mCheckpoint' (retriesRemaining - 1)
                            else liftIO $ do
                              logRetryExhausted (aeLogPath env) (aeMaxModelRetries env) "degenerate response"
                              throwIO (ProviderFailed CauseUnusableResponse Nothing)
                        else handleResponse entries0 latches imageCache env tStart n lenContinue msgs mCheckpoint' resp respMeta streamSends

    endTurnWithoutRequest :: App ()
    endTurnWithoutRequest = liftIO $ do
      writeIORef (aeStopFanoutDone env) True
      aeOnEntry env

    viewWithCheckpoint :: Maybe Checkpoint -> [Message] -> [Message]
    viewWithCheckpoint Nothing msgs = msgs
    viewWithCheckpoint (Just cp) msgs =
      checkpointMessage (cpSummary cp) (cpFolded cp)
        : drop (max 0 (cpKeptFrom cp)) msgs

    redactForSummary :: AgentEnv -> [Message] -> [Message]
    redactForSummary env0 msgs =
      let ops = secretOpNames (aeRegistry env0)
          redacted = redactMessages ops msgs msgs
          stripSecretToolUses m = m { msgContent = map (stripBlock ops) (msgContent m) }
          stripBlock ops' b@(CbToolUse cid name _)
            | name `Set.member` ops' = CbToolUse cid name Null
            | otherwise = b
          stripBlock _ b = b
      in map stripSecretToolUses redacted

    compactConversation
      :: CompactionConfig -> Maybe Checkpoint -> [Message]
      -> App (Maybe Checkpoint)
    compactConversation cfg mCheckpoint conv = do
      let cpOldFrom = maybe 0 cpKeptFrom mCheckpoint
          foldBase = drop cpOldFrom conv
      case aeVccCompaction env of
        Just vccCfg -> compactConversationVcc cfg vccCfg cpOldFrom mCheckpoint foldBase conv
        Nothing -> compactConversationLlm cfg mCheckpoint conv cpOldFrom foldBase

    compactConversationVcc
      :: CompactionConfig -> VccConfig -> Int -> Maybe Checkpoint -> [Message] -> [Message]
      -> App (Maybe Checkpoint)
    compactConversationVcc cfg vccCfg cpOldFrom mCheckpoint foldBase conv =
      case vccCompaction vccCfg cpOldFrom (cpSummary <$> mCheckpoint) (redactForSummary env foldBase) of
        Nothing -> do
          liftIO (appendSessionLog (aeLogPath env) "WARN"
            "vcc compaction produced nothing; falling back to llm checkpoint")
          compactConversationLlm cfg mCheckpoint conv cpOldFrom foldBase
        Just (summaryText, absKeptFrom) -> do
          let folded = absKeptFrom - cpOldFrom
              cp = Checkpoint summaryText folded absKeptFrom
              tools = registryToolDefs' (aeOnDemandSchemas env) (aeRegistry env)
              ModelId modelText = aeModel env
              cost = TokenCost (imageCostModelFor (aeProviderLabel env) modelText)
                        (replaysThinkingSome (aeProvider env))
              estimateAfter = estimateTokenCount cost (aeSystem env)
                                (viewWithCheckpoint (Just cp) conv) tools
          if estimateAfter > usableWindowTokens cfg
            then do
              liftIO (appendSessionLog (aeLogPath env) "WARN"
                "vcc compaction tail still too large; falling back to llm checkpoint")
              compactConversationLlm cfg mCheckpoint conv cpOldFrom foldBase
            else do
              liftIO $ do
                now <- getCurrentTime
                let entry = EntryRecord
                      { erId = ""
                      , erTimestamp = now
                      , erKind = EKCompaction
                      , erConvLen = length conv
                      , erEnvelope = Nothing
                      , erUsage = Nothing
                      , erStop = Nothing
                      , erDurationMs = Nothing
                      , erHarness = Nothing
                      , erCorrelation = Nothing
                      , erMeta = checkpointMeta cp
                      }
                itwRecordAndAck (aeTranscript env) (IndexedTranscriptWrite conv entry)
                aeOnEntry env
              pure (Just cp)

    compactConversationLlm
      :: CompactionConfig -> Maybe Checkpoint -> [Message] -> Int -> [Message]
      -> App (Maybe Checkpoint)
    compactConversationLlm cfg mCheckpoint conv cpOldFrom foldBase = do
      let prevSummary = case mCheckpoint of
            Nothing -> Nothing
            Just cp -> either (const Nothing) Just (parseCheckpoint (cpSummary cp))
          redacted = redactForSummary env foldBase
          plan = planCompaction cfg CompactThreshold prevSummary redacted
          chunks = _compactionPlan_chunks plan
      if null chunks
        then do
          liftIO (appendSessionLog (aeLogPath env) "WARN" "context compaction skipped: nothing to summarize")
          pure Nothing
        else do
          eSummary <- liftIO (runSummaryPlan cfg prevSummary plan chunks)
          case eSummary of
            Left err -> do
              liftIO (appendSessionLog (aeLogPath env) "WARN" ("context compaction failed: " <> err))
              pure Nothing
            Right fresh ->
              case finalizeCompaction cfg plan fresh of
                Left err -> do
                  liftIO (appendSessionLog (aeLogPath env) "WARN" ("context compaction rejected: " <> err))
                  pure Nothing
                Right result ->
                  let summaryText = _compactionResult_checkpointText result
                  in if T.null (T.strip summaryText)
                       then do
                         liftIO (appendSessionLog (aeLogPath env) "WARN" "context compaction failed: empty summary")
                         pure Nothing
                       else do
                         let tailCount = length (_compactionResult_tail result)
                             relKeptFrom = max 0 (length foldBase - tailCount)
                             absKeptFrom = cpOldFrom + relKeptFrom
                             folded = absKeptFrom - cpOldFrom
                             cp = Checkpoint summaryText folded absKeptFrom
                         liftIO $ do
                           now <- getCurrentTime
                           let entry = EntryRecord
                                 { erId = ""
                                 , erTimestamp = now
                                 , erKind = EKCompaction
                                 , erConvLen = length conv
                                 , erEnvelope = Nothing
                                 , erUsage = Nothing
                                 , erStop = Nothing
                                 , erDurationMs = Nothing
                                 , erHarness = Nothing
                                 , erCorrelation = Nothing
                                 , erMeta = checkpointMeta cp
                                 }
                           itwRecordAndAck (aeTranscript env) (IndexedTranscriptWrite conv entry)
                           aeOnEntry env
                         pure (Just cp)

    runSummaryPlan
      :: CompactionConfig -> Maybe SummaryCheckpoint -> CompactionPlan
      -> [CompactionChunk] -> IO (Either Text SummaryCheckpoint)
    runSummaryPlan _cfg prevSummary _plan = goChunks []
      where
        scrub = scrubbedText . scrubDetail (Just [])
        goChunks acc [] = case reverse acc of
          [] -> pure (Left "summarizer produced no chunks")
          [single] -> pure (parseCheckpoint (scrub single))
          parts -> do
            r <- callSummarizerWithRetry 0 (mergeSummaryPrompt prevSummary (map scrub parts))
            pure (r >>= parseCheckpoint)
        goChunks acc (ch : rest) = do
          r <- callSummarizerWithRetry 0 (_compactionChunk_prompt ch)
          case r of
            Left err -> pure (Left err)
            Right txt -> goChunks (txt : acc) rest

    callSummarizerWithRetry :: Int -> Text -> IO (Either Text Text)
    callSummarizerWithRetry attempt prompt = do
      r <- callSummarizerOnce prompt
      case r of
        Right txt -> pure (Right txt)
        Left err -> do
          aborted <- isAborted (aeAbortFlag env)
          if aborted
            then pure (Left "(stopped)")
            else if isTransientError err && attempt < aeMaxModelRetries env
              then do
                let delayMs = backoffDelayMs (aeRetryBaseDelayMs env) (attempt + 1)
                logRetryAttempt (aeLogPath env) (attempt + 1)
                  (aeMaxModelRetries env) "compaction summary" delayMs
                threadDelay (delayMs * 1000)
                callSummarizerWithRetry (attempt + 1) prompt
              else pure (Left err)

    callSummarizerOnce :: Text -> IO (Either Text Text)
    callSummarizerOnce prompt = do
      let req = CompletionRequest
            { crModel = aeModel env
            , crSystem = Just compactionSystemPrompt
            , crMessages = [Message User [CbText prompt]]
            , crTools = []
            , crToolChoice = ToolNone
            , crMaxTokens = 4096
            }
      eventsRef <- newIORef ([] :: [Text])
      start <- getCurrentTime
      progressRef <- newIORef (initialStreamProgress start)
      let onEvent ev = do
            case ev of
              StreamTextChunk t -> modifyIORef' eventsRef (++ [t])
              _ -> pure ()
            now <- getCurrentTime
            modifyIORef' progressRef (noteStreamEvent now ev)
            pure True
          abortPoll = do
            aborted <- isAborted (aeAbortFlag env)
            if aborted then pure () else threadDelay 100_000 >> abortPoll
          runProvider = case aeProvider env of
            SomeProvider p -> streamComplete p req onEvent
      stopped <- isAborted (aeAbortFlag env)
      mres <- if stopped then pure (Left ()) else
        race abortPoll (race (runStreamWatchdog (aeStreamTimeout env) progressRef)
                              runProvider)
      case mres of
        Left () -> pure (Left "(stopped)")
        Right (Left kill) -> do
          killNow <- getCurrentTime
          progressNow <- readIORef progressRef
          let ModelId m = aeModel env
          pure (Left (renderStreamKill (aeStreamTimeout env) kill killNow progressNow
                       (aeProviderLabel env) m))
        Right (Right (Right _outcome)) -> do
          parts <- readIORef eventsRef
          let txt = T.concat parts
          pure (if T.null (T.strip txt)
                  then Left "summarizer returned an empty summary"
                  else Right txt)
        Right (Right (Left err)) -> pure (Left err)

    handleResponse :: [EntryRecord] -> TurnLatches -> ImageCache -> AgentEnv -> UTCTime -> Int -> Int -> [Message] -> Maybe Checkpoint -> CompletionResponse -> Map.Map Text Value -> Bool -> App ()
    handleResponse entries0 latches imageCache env' tStart n lenContinue msgs mCheckpoint resp respMeta alreadySentText = do
      when (isMeasurement (rsUsage resp)) $ liftIO $ do
        let tools = registryToolDefs' (aeOnDemandSchemas env') (aeRegistry env')
        writeIORef (tlAnchor latches) $ Just ContextAnchor
          { caTokens   = uInput (rsUsage resp)
          , caFrom     = length msgs
          , caProvider = aeProviderLabel env'
          , caModel    = aeModel env'
          , caSystem   = aeSystem env'
          , caTools    = tools
          , caKeptFrom = cpKeptFrom <$> mCheckpoint
          }
      liftIO $ do
        now <- getCurrentTime
        let assistantMsg = Message Assistant (rsContent resp)
            conv = msgs <> [assistantMsg]
            entry = EntryRecord
              { erId = ""
              , erTimestamp = now
              , erKind = EKResponse
              , erConvLen = length conv
              , erEnvelope = Nothing
              , erUsage = Just (rsUsage resp)
              , erStop = Just (rsStop resp)
              , erDurationMs = Nothing
              , erHarness = Nothing
              , erCorrelation = Nothing
              , erMeta = responseOutcome "completed" respMeta
              }
        itwRecordAndAck (aeTranscript env') (IndexedTranscriptWrite conv entry)
        aeOnEntry env'
      let toolUses = [b | b@CbToolUse{} <- rsContent resp]
      if null toolUses
        then
          if rsStop resp == StopMaxTokens && lenContinue < maxLengthContinueRetries
            then do
              liftIO (logTruncation (aeLogPath env') (lenContinue + 1))
              let assistantMsg = Message Assistant (rsContent resp)
                  contMsg = textMsg User continuationPrompt
                  conv2 = msgs <> [assistantMsg, contMsg]
              liftIO $ do
                now2 <- getCurrentTime
                let entry2 = EntryRecord
                      { erId = ""
                      , erTimestamp = now2
                      , erKind = EKRequest
                      , erConvLen = length conv2
                      , erEnvelope = Nothing
                      , erUsage = Nothing
                      , erStop = Nothing
                      , erDurationMs = Nothing
                      , erHarness = Nothing
                      , erCorrelation = Nothing
                      , erMeta = Map.singleton "internal" (Bool True)
                      }
                itwRecordAndAck (aeTranscript env') (IndexedTranscriptWrite conv2 entry2)
                aeOnEntry env'
              tEnd <- liftIO getCurrentTime
              liftIO (logTurnEnd (aeLogPath env') (n - 1) (msDiff tStart tEnd))
              go entries0 latches imageCache (n - 1) (lenContinue + 1) conv2 mCheckpoint
            else liftIO $ do
              tEnd <- getCurrentTime
              logTurnEnd (aeLogPath env') (n - 1) (msDiff tStart tEnd)
              let texts = [t | CbText t <- rsContent resp]
                  ModelId m = aeModel env'
                  prefix = aeProviderLabel env' <> "/" <> m <> "> "
              if rsStop resp == StopMaxTokens
                then do
                  logTruncationGiveUp (aeLogPath env')
                  let notice = "(stopped: response truncated at the "
                        <> T.pack (show defaultMaxTokens)
                        <> "-token output limit after "
                        <> T.pack (show maxLengthContinueRetries)
                        <> " continuation attempts. Send any message to \
                        \continue.)"
                      combined = case texts of
                        [] -> notice
                        ts -> T.intercalate "\n" ts <> "\n\n" <> notice
                  ccSend (aeCaps env') (prefix <> combined)
                  notifyStop (prefix <> combined)
                else do
                  when (null texts) $
                    logDegenerateResponse (aeLogPath env') (rsStop resp) (rsContent resp)
                  deliverFinal alreadySentText (prefix <> T.intercalate "\n" texts)
        else do
          dispatched <- mapM dispatchOne toolUses
          let results = map fst dispatched
              interrupted = Set.fromList
                [ i | (CbToolUse i _ _, True) <- zip toolUses (map snd dispatched) ]
              tally = tallyOf interrupted toolUses results
          aborted <- liftIO (isAborted (aeAbortFlag env'))
          if aborted
            then liftIO $ do
              let stopMsg = stoppedMarker
                  assistantMsg = Message Assistant (rsContent resp)
                  resultMsg = Message User results
                  conv = msgs <> [assistantMsg, resultMsg]
                          <> [Message Assistant [CbText stopMsg]]
              now <- getCurrentTime
              let entry = EntryRecord
                    { erId = ""
                    , erTimestamp = now
                    , erKind = EKResponse
                    , erConvLen = length conv
                    , erEnvelope = Nothing
                    , erUsage = Nothing
                    , erStop = Nothing
                    , erDurationMs = Nothing
                    , erHarness = Nothing
                    , erCorrelation = Nothing
                    , erMeta = withTally tally (responseOutcome "stopped" Map.empty)
                    }
              itwRecordAndAck (aeTranscript env') (IndexedTranscriptWrite conv entry)
              aeOnEntry env'
              deliverStopped False stopMsg
            else do
              let assistantMsg = Message Assistant (rsContent resp)
                  resultMsg = Message User results
              liftIO $ do
                now2 <- getCurrentTime
                let conv2 = msgs <> [assistantMsg, resultMsg]
                    entry2 = EntryRecord
                      { erId = ""
                      , erTimestamp = now2
                      , erKind = EKRequest
                      , erConvLen = length conv2
                      , erEnvelope = Nothing
                      , erUsage = Nothing
                      , erStop = Nothing
                      , erDurationMs = Nothing
                      , erHarness = Nothing
                      , erCorrelation = Nothing
                      , erMeta = withTally tally Map.empty
                      }
                itwRecordAndAck (aeTranscript env') (IndexedTranscriptWrite conv2 entry2)
                aeOnEntry env'
              tEnd <- liftIO getCurrentTime
              liftIO (logTurnEnd (aeLogPath env') (n - 1) (msDiff tStart tEnd))
              let hadBlocking = any isBlockingTool toolUses
                  nextN = if hadBlocking then aeMaxTurns env' else n - 1
              go entries0 latches imageCache nextN 0 (msgs <> [assistantMsg, resultMsg]) mCheckpoint

    wasAborted :: OpName -> DispatchError -> Bool
    wasAborted name (ExecFailed txt) = txt == renderToolError name ToolAborted
    wasAborted _ _ = False

    isBlockingTool :: ContentBlock -> Bool
    isBlockingTool (CbToolUse _ name _) =
      maybe False opBlocking (lookupOp (aeRegistry env) name)
    isBlockingTool _ = False

    dispatchOne :: ContentBlock -> App (ContentBlock, Bool)
    dispatchOne (CbToolUse tcid name input) = do
      let mOp = lookupOp (aeRegistry env) name
      liftIO $ aeOnToolCall env name input
      mConfirmed <- checkConfirmation name mOp input
      mRepeat <- case mConfirmed of
        Left _ -> pure Nothing
        Right ()
          | Set.member name repeatScope ->
              Just <$> liftIO (recordCall (aeRepeatTrack env) name input)
          | otherwise -> pure Nothing
      (result, interrupted) <- case mRepeat of
        Just RvBlock ->
          pure (CbToolResult tcid [TrpText (repeatBlockedMessage name)] True, False)
        _ -> case mConfirmed of
          Left denyMsg ->
            pure (CbToolResult tcid [TrpText (T.pack (show (Denied denyMsg)))] True, False)
          Right () -> do
            eLog <- case ( loggedOpcode name input
                         , mOp >>= \op -> either (const Nothing) (const (Just ())) (opAuthorize op input)
                         , aeOutputLogDir env
                         ) of
              (True, Just (), Just dir) -> fmap (fmap Just) (liftIO (allocateCallLog dir))
              _ -> pure (Right Nothing :: Either Text (Maybe CallLog))
            case eLog of
              Left err ->
                pure (CbToolResult tcid [TrpText ("could not create output log: " <> err)] True, False)
              Right Nothing -> do
                res <- dispatch (aeRegistry env) (aeTranscript env) (aeBackend env) (aeUIOEnv env) (aeToolTimeout env) (aeAbortFlag env) (Just tcid) name input
                pure $ case res of
                  Left e -> (CbToolResult tcid [TrpText (T.pack (show e))] True, wasAborted name e)
                  Right r -> (CbToolResult tcid (prependRepeatNote mRepeat (orParts r)) (orIsError r), False)
              Right (Just cl) -> do
                wroteRef <- liftIO (newIORef False)
                let sink = OutputSink $ \chunk -> do
                      unless (BS.null chunk) (writeIORef wroteRef True)
                      clWrite cl chunk
                    callEnv = (aeUIOEnv env) { uieOutputSink = Just sink }
                res <- dispatch (aeRegistry env) (aeTranscript env) (aeBackend env) callEnv (aeToolTimeout env) (aeAbortFlag env) (Just tcid) name input
                wrote <- liftIO (readIORef wroteRef)
                let cap = ttcMaxOutputBytes (aeToolTimeout env)
                    transform cfg = applyTransform cfg cap (clPath cl)
                case res of
                  Left e@(ExecFailed txt) -> do
                    size <- liftIO $ do
                      unless wrote (clWrite cl (TE.encodeUtf8 txt))
                      clFinish cl
                    body <- liftIO (transform (aeOutputTransform env) size)
                    let modelText = referenceLine (clName cl) size <> "\n" <> body
                    pure (CbToolResult tcid (prependRepeatNote mRepeat [TrpText modelText]) True, wasAborted name e)
                  Left e -> do
                    _ <- liftIO (clFinish cl)
                    pure (CbToolResult tcid [TrpText (T.pack (show e))] True, wasAborted name e)
                  Right r -> do
                    size <- liftIO $ do
                      unless wrote $
                        clWrite cl (TE.encodeUtf8 (rawFallback (orParts r) (orTail r)))
                      clFinish cl
                    body <- liftIO (transform (aeOutputTransform env) size)
                    let modelText = referenceLine (clName cl) size <> "\n" <> body <> orTail r
                    pure (CbToolResult tcid (prependRepeatNote mRepeat [TrpText modelText]) (orIsError r), False)
      let (isErr, partCount) = case result of
            CbToolResult _ parts err -> (err, length parts)
            _ -> (False, 0)
      when (not isErr && shouldAudit name (extractAction input)) $
        liftIO $ do
          now <- getCurrentTime
          globalAuditWrite now (Just (aeSession env)) name
                     (extractAction input) (extractTargetId input)
      liftIO (logToolDispatch (aeLogPath env) name isErr partCount)
      pure (result, interrupted)
      where
        checkConfirmation :: OpName -> Maybe Opcode -> Value -> App (Either Text ())
        checkConfirmation opName' mOp input' =
          case aeAutonomy env of
            Full -> pure (Right ())
            _ ->
              case mOp of
                Nothing -> pure (Right ())
                Just op ->
                  case opTrust op of
                    Untrusted -> do
                      mCached <- liftIO (checkApproval (aeApprovals env) (aeSession env) opName')
                      case mCached of
                        Just ScopeRejected -> do
                          recordApprovalEvidence opName' input' ScopeRejected
                          pure (Left (deniedByHumanText opName'))
                        Just ScopeForSession -> do
                          recordApprovalEvidence opName' input' ScopeForSession
                          pure (Right ())
                        Just ScopeAlways -> do
                          recordApprovalEvidence opName' input' ScopeAlways
                          pure (Right ())
                        Just ScopeOnce -> do
                          recordApprovalEvidence opName' input' ScopeOnce
                          pure (Right ())
                        Nothing -> do
                          let prompt = buildConfirmationPrompt opName' input'
                          mScope <- gatePromptLoop opName' input' gateRePromptLimit prompt
                          case mScope of
                            Left denyMsg -> pure (Left denyMsg)
                            Right scope -> do
                              liftIO (recordApproval (aeApprovals env) (aeSession env) opName' scope)
                              recordApprovalEvidence opName' input' scope
                              case scope of
                                ScopeRejected -> pure (Left (deniedByHumanText opName'))
                                _ -> pure (Right ())
                    _ -> pure (Right ())
        deniedByHumanText :: OpName -> Text
        deniedByHumanText (OpName n) = n <> " rejected by human"
        gatePromptLoop :: OpName -> Value -> Int -> Text -> App (Either Text ApprovalScope)
        gatePromptLoop opName' input' remaining prompt
          | remaining <= 0 = do
              recordDenialEvidence opName' input' DrNoAnswer
              pure (Left (deniedByHumanText' opName' "no answer given after "
                          <> T.pack (show gateRePromptLimit) <> " prompts"))
          | otherwise = do
              liftIO (ccSend (aeCaps env) prompt)
              reply <- liftIO (ccPrompt (aeCaps env) (AskPrompt prompt [] AkGate))
              case reply of
                r | r == noPromptReply ->
                     denyNow DrChildNoPrompt
                         (opColonText opName' "child agents cannot prompt — denied by policy")
                  | r == sentinelTimedOut ->
                      denyNow DrTimedOut (deniedByHumanText' opName' "timed out waiting for approval")
                  | r == sentinelCancelled ->
                      denyNow DrCancelled (deniedByHumanText' opName' "cancelled")
                  | otherwise ->
                      case parseGateReply r of
                        Just scope -> pure (Right scope)
                        Nothing -> gatePromptLoop opName' input' (remaining - 1) prompt
          where
            denyNow reason denyText = do
              recordDenialEvidence opName' input' reason
              pure (Left denyText)
            deniedByHumanText' (OpName n) t = n <> " " <> t
            opColonText (OpName n) t = n <> ": " <> t
        buildConfirmationPrompt :: OpName -> Value -> Text
        buildConfirmationPrompt (OpName n) inp =
          "Allow " <> n <> " " <> T.pack (BLC.unpack (A.encode inp)) <> "? [y/N] "
        rawFallback :: [ToolResultPart] -> Text -> Text
        rawFallback parts tailT =
          let opText = T.intercalate "\n" [ t | TrpText t <- parts ]
          in case T.stripSuffix tailT opText of
               Just body | not (T.null tailT) -> body
               _ -> opText
        prependRepeatNote :: Maybe RepeatVerdict -> [ToolResultPart] -> [ToolResultPart]
        prependRepeatNote (Just RvWarn) parts = TrpText repeatWarnNote : parts
        prependRepeatNote _ parts = parts
        recordApprovalEvidence :: OpName -> Value -> ApprovalScope -> App ()
        recordApprovalEvidence opName' input' scope = liftIO $ do
          now <- getCurrentTime
          let entry = EntryRecord
                { erId = ""
                , erTimestamp = now
                , erKind = EKHarness
                , erConvLen = 0
                , erEnvelope = Nothing
                , erUsage = Nothing
                , erStop = Nothing
                , erDurationMs = Nothing
                , erHarness = Nothing
                , erCorrelation = Nothing
                , erMeta = Map.fromList
                    [ ("op", object ["name" .= opName'])
                    , ("input", input')
                    , ("approval", object ["scope" .= scope])
                    ]
                }
          itwRecordAndAck (aeTranscript env) (IndexedTranscriptWrite [] entry)
          aeOnEntry env
        recordDenialEvidence :: OpName -> Value -> DenialReason -> App ()
        recordDenialEvidence opName' input' reason = liftIO $ do
          now <- getCurrentTime
          let entry = EntryRecord
                { erId = ""
                , erTimestamp = now
                , erKind = EKHarness
                , erConvLen = 0
                , erEnvelope = Nothing
                , erUsage = Nothing
                , erStop = Nothing
                , erDurationMs = Nothing
                , erHarness = Nothing
                , erCorrelation = Nothing
                , erMeta = Map.fromList
                    [ ("op", object ["name" .= opName'])
                    , ("input", input')
                    , ("denial", object ["reason" .= denialReasonText reason])
                    ]
                }
          itwRecordAndAck (aeTranscript env) (IndexedTranscriptWrite [] entry)
          aeOnEntry env
    dispatchOne other = pure (other, False)

isTransientError :: Text -> Bool
isTransientError err =
  any (`T.isInfixOf` err) transientMarkers
  where
    transientMarkers =
      [ "could not reach"
      , "connection or transport error"
      , "HTTP 429"
      , "HTTP 500"
      , "HTTP 502"
      , "HTTP 503"
      , "HTTP 504"
      ]
backoffDelayMs :: Int -> Int -> Int
backoffDelayMs baseDelay attempt =
  min 30000 (baseDelay * (2 ^ (attempt - 1)))

-- | When the debug-transcript flag is set ('aeDebugRequestsPath' = 'Just path'),
-- append the full 'CompletionRequest' (one JSONL line, with trailing newline)
-- to @requests.jsonl@. The contract: each line is the complete request exactly
-- as sent to the LLM, including the full 'crMessages' history. When the path
-- is 'Nothing' (the default), this is a no-op. Best-effort: an IO error is
-- swallowed (the debug file must never break the agent loop).
appendDebugRequest :: Maybe FilePath -> CompletionRequest -> IO ()
appendDebugRequest Nothing _ = pure ()
appendDebugRequest (Just path) req =
  let line = BL.toStrict (A.encode req) <> "\n"
  in IO.withFile path IO.AppendMode (`BS.hPutStr` line)
     `catch` \(_ :: SomeException) -> pure ()

appendDebugResponse :: Maybe FilePath -> Int -> [StreamEvent]
                    -> StreamOutcome -> CompletionResponse -> IO ()
appendDebugResponse Nothing _ _ _ _ = pure ()
appendDebugResponse (Just path) turn events outcome resp = do
  now <- getCurrentTime
  let line = A.encode (A.object
        [ "ts" A..= now
        , "turn" A..= turn
        , "streamEvents" A..= events
        , "outcome" A..= outcome
        , "aggregated" A..= resp
        ]) <> "\n"
  IO.withFile path IO.AppendMode (`BS.hPutStr` BL.toStrict line)
    `catch` \(_ :: SomeException) -> pure ()

appendDebugResponseError :: Maybe FilePath -> Int -> Text -> IO ()
appendDebugResponseError Nothing _ _ = pure ()
appendDebugResponseError (Just path) turn err = do
  now <- getCurrentTime
  let line = A.encode (A.object
        [ "ts" A..= now
        , "turn" A..= turn
        , "error" A..= err
        ]) <> "\n"
  IO.withFile path IO.AppendMode (`BS.hPutStr` BL.toStrict line)
    `catch` \(_ :: SomeException) -> pure ()

msDiff :: UTCTime -> UTCTime -> Integer
msDiff start end = round (realToFrac (diffUTCTime end start) * 1000 :: Double)

aggregateStreamEvents :: [StreamEvent] -> StreamOutcome -> CompletionResponse
aggregateStreamEvents events outcome =
  CompletionResponse blocks (soStop outcome) (soUsage outcome)
  where
    textChunks = [t | StreamTextChunk t <- events]
    thinkingChunks = [t | StreamThinkingChunk t <- events]
    (xmlCalls, cleanedText) = case textChunks of
      [] -> ([], "")
      _ -> parseXmlToolCalls 0 (T.intercalate "" textChunks)
    textBlocks = [CbText cleanedText | not (null textChunks)]
    thinkingBlocks = [CbThinking (T.intercalate "" thinkingChunks)
                     | not (null thinkingChunks)]
    toolBlocks = xmlCalls <> [CbToolUse tcid name args
                | StreamToolEnd tcid name args <- events]
    blocks = thinkingBlocks <> textBlocks <> toolBlocks

maxPartialTagScan :: Int
maxPartialTagScan = 512

parseXmlToolCalls :: Int -> Text -> ([ContentBlock], Text)
parseXmlToolCalls startIdx txt =
  let calls = findAllInvokeCalls startIdx txt
  in (calls, stripToolCallXml txt)

findAllInvokeCalls :: Int -> Text -> [ContentBlock]
findAllInvokeCalls startIdx txt = go txt 0
  where
    invokeOpen = T.pack [toEnum 60, toEnum 105, toEnum 110, toEnum 118, toEnum 111, toEnum 107, toEnum 101]
    invokeClose = T.pack [toEnum 60, toEnum 47, toEnum 105, toEnum 110, toEnum 118, toEnum 111, toEnum 107, toEnum 101, toEnum 62]
    gt = toEnum 62
    quote = toEnum 34
    nameKey = T.pack [toEnum 110, toEnum 97, toEnum 109, toEnum 101]
    eqSign = toEnum 61
    akOpen = T.pack [toEnum 60, toEnum 97, toEnum 114, toEnum 103, toEnum 95, toEnum 107, toEnum 101, toEnum 121, toEnum 62]
    akClose = T.pack [toEnum 60, toEnum 47, toEnum 97, toEnum 114, toEnum 103, toEnum 95, toEnum 107, toEnum 101, toEnum 121, toEnum 62]
    avOpen = T.pack [toEnum 60, toEnum 97, toEnum 114, toEnum 103, toEnum 95, toEnum 118, toEnum 97, toEnum 108, toEnum 117, toEnum 101, toEnum 62]
    avClose = T.pack [toEnum 60, toEnum 47, toEnum 97, toEnum 114, toEnum 103, toEnum 95, toEnum 118, toEnum 97, toEnum 108, toEnum 117, toEnum 101, toEnum 62]
    go acc idx =
      case T.breakOn invokeOpen acc of
        (_, rest)
          | T.null rest -> []
          | otherwise ->
              let afterName = T.drop (T.length invokeOpen) rest
              in case tryExtractName afterName of
                   Just (toolName, body, afterBlock) ->
                     let params = extractParams body
                         argObj = A.object params
                     
                         tcid = ToolCallId (T.pack ("call_xml_" <> show (startIdx + idx)))
                         call = CbToolUse tcid (OpName toolName) argObj
                     in call : go afterBlock (idx + 1)
                   Nothing ->
                     go (T.drop 1 afterName) idx
    tryExtractName t =
      case T.breakOn (T.singleton gt) t of
        (attrs, rest)
          | T.null rest -> Nothing
          | otherwise ->
              case T.breakOn nameKey attrs of
                (_, namePart)
                  | T.null namePart -> Nothing
                  | otherwise ->
                      let afterNameKw = T.drop (T.length nameKey) namePart
                          trimmed = T.dropWhile (\c -> c == toEnum 32 || c == eqSign) afterNameKw
                      in case T.uncons trimmed of
                           Just (q, rest2) | q == quote ->
                            let (val, _) = T.breakOn (T.singleton quote) rest2
                             in case T.breakOn invokeClose (T.drop 1 rest) of
                                  (body, afterClose)
                                    | T.null afterClose -> Nothing
                                    | otherwise -> Just (val, body, T.drop (T.length invokeClose) afterClose)
                           _ -> Nothing
    extractParams t = goParams t []
      where
        goParams p acc =
          case T.breakOn akOpen p of
            (_, r)
              | T.null r -> reverse acc
              | otherwise ->
                  let afterAkO = T.drop (T.length akOpen) r
                      (keyStr, afterKey) = T.breakOn akClose afterAkO
                      afterAkC = T.drop (T.length akClose) afterKey
                      (_, avStart) = T.breakOn avOpen afterAkC
                      afterAvO = T.drop (T.length avOpen) avStart
                      (valStr, afterVal) = T.breakOn avClose afterAvO
                      afterAvC = T.drop (T.length avClose) afterVal
                      val = case A.decode (BL.fromStrict (TE.encodeUtf8 valStr)) of
                        Just v -> v
                        Nothing -> A.String valStr
                  in goParams afterAvC ((Key.fromText keyStr, val) : acc)
stripToolCallXml :: Text -> Text
stripToolCallXml t0 =
  let
      -- must not be mistaken for a truncation cut by the partial-tail
      -- scan below (which would otherwise eat real content).
      t2 = dropBlocks "<invoke" "</invoke>"
                  (dropToolCallBlock t0)
      t1b = dropTrailingPartialTag t2
      t3 = T.replace oInvokeClose "" t1b
      t4 = T.replace oFcOpen "" t3
      t5 = T.replace oFcClose "" t4
      t6 = T.replace oToolOpen "" t5

      t7 = T.replace oToolClose "" t6
      t11 = dropOrphanParamSpans t7
      t12 = dropTrailingUnterminated t11
  in t12
  where
    oInvokeClose = "</invoke>"
    oFcOpen      = "<function_calls>"
    oFcClose     = "</function_calls>"
    oToolOpen    = "<tool_call>"
    oToolClose   = "</tool_call>"

dropToolCallBlock :: Text -> Text
dropToolCallBlock = go
  where
    open = "<tool_call>"
    close = "</tool_call>"
    go acc = case T.breakOn open acc of
      (before, rest)
        | T.null rest -> acc
        | otherwise   ->
            let afterOpen = T.drop (T.length open) rest
            in case T.breakOn close afterOpen of
                 (_, afterCloseRest)
                   | T.null afterCloseRest -> acc
                 (_, afterClose)           -> go (before <> T.drop (T.length close) afterClose)

dropOrphanParamSpans :: Text -> Text
dropOrphanParamSpans t0 =
  let t1 = dropCompleteSpans t0
      t2 = dropOrphanClosers t1
  in t2
  where
    pkOpen  = "<arg_key>"
    pkClose = "</arg_key>"
    pvOpen  = "<arg_value>"
    pvClose = "</arg_value>"
    dropCompleteSpans acc
      | T.null acc = acc
      | otherwise =
          case T.breakOn pkOpen acc of
            (before, rest)
              | T.null rest -> acc
              | otherwise ->
                  let afterPkOpen = T.drop (T.length pkOpen) rest
                  in case T.breakOn pkClose afterPkOpen of
                       (_, afterPkCloseRest)
                         | T.null afterPkCloseRest ->
                             dropCompleteSpans (before <> T.drop (T.length pkOpen) rest)
                         | otherwise ->
                             let afterPkClose = T.drop (T.length pkClose) afterPkCloseRest
                             in case T.breakOn pvOpen afterPkClose of
                                  (_, rest2)
                                    | T.null rest2 ->
                                        dropCompleteSpans before
                                    | otherwise ->
                                        let afterPvOpen = T.drop (T.length pvOpen) rest2
                                        in case T.breakOn pvClose afterPvOpen of
                                             (_, afterPvCloseRest)
                                               | T.null afterPvCloseRest ->
                                                   dropCompleteSpans before
                                               | otherwise ->
                                                   dropCompleteSpans before

    dropOrphanClosers acc
      | T.null acc = acc
      | otherwise =
          case T.breakOn pkClose acc of
            (_before, rest)
              | T.null rest -> acc
              | otherwise ->
                  let afterPkClose = T.drop (T.length pkClose) rest
                  in case T.breakOn pvClose afterPkClose of
                       (_, afterPvCloseRest)
                         | T.null afterPvCloseRest ->
                             dropOrphanClosers afterPkClose
                         | otherwise ->
                             dropOrphanClosers (T.drop (T.length pvClose) afterPvCloseRest)

dropBlocks :: Text -> Text -> Text -> Text
dropBlocks open close = go
  where
    go acc = case breakOnTag acc of
      Nothing -> acc
      Just (before, afterOpenTag) ->
        case T.breakOn close afterOpenTag of
          (_, afterCloseRest)
            | T.null afterCloseRest -> acc
          (_, afterClose)           -> go (before <> T.drop (T.length close) afterClose)
    breakOnTag acc = case T.breakOn open acc of
      (before, rest)
        | T.null rest -> Nothing
        | otherwise   ->
            let afterName = T.drop (T.length open) rest
            in case T.breakOn ">" afterName of
                 (attrs, gtRest)
                   | T.isInfixOf "<" attrs -> Nothing
                   | T.null gtRest          -> Nothing
                   | otherwise              -> Just (before, T.drop 1 gtRest)

dropTrailingUnterminated :: Text -> Text
dropTrailingUnterminated t =
  case openIdx of
    Nothing -> t
    Just i ->
      let afterOpen = T.drop i t
      in if any (`T.isInfixOf` afterOpen) closers then t else T.take i t
  where
    closers = ["</invoke>", "</function_calls>", "</tool_call>"]
    openers = ["invoke", "function_calls", "tool_call"]
    -- the LAST opener occurrence inside the trailing window (global
    -- index, with a tag-ish boundary after the name — prose like
    -- "<invoke-ish" must not match)
    openIdx =
      let window = T.takeEnd maxPartialTagScan t
          base   = T.length t - T.length window
          hits   = [ (base + i, o)
                   | o <- openers
                   , i <- reverse [0 .. T.length window - (T.length o + 1)]
                   , T.index window i == '<'
                   , Just rest <- [T.stripPrefix o (T.drop (i + 1) window)]
                   , tagBoundary rest ]
      in case hits of
           []           -> Nothing
           ((i, _) : _) -> Just i
    tagBoundary rest = case T.uncons rest of
      Nothing     -> True
      Just (c, _) -> c == ' ' || c == '>' || c == '/' || c == '\t' || c == '\n' || c == '\r'

dropTrailingPartialTag :: Text -> Text
dropTrailingPartialTag t =
  case ltIdx of
    Nothing -> t
    Just i ->
      let afterLt = T.toLower (T.drop (i + 1) t)
      in if any (tagStart afterLt) tagPrefixes
           then T.take i t
           else t
  where
    tagPrefixes = ["invoke", "function_calls", "tool_call", "/invoke",
                   "/function_calls", "/tool_call"]
    tagStart after tag =
      case T.stripPrefix tag after of
        Nothing   -> False
        Just rest -> case T.uncons rest of
          Nothing     -> True
          Just (c, _) -> c == ' ' || c == '>' || c == '/' || c == '\t' || c == '\n' || c == '\r'
    ltIdx =
      let window = T.takeEnd maxPartialTagScan t
          base   = T.length t - T.length window
      in case [base + i | i <- reverse [0 .. T.length window - 1], T.index window i == '<'] of
           (i : _) -> Just i
           []      -> Nothing
