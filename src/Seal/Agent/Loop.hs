{-# LANGUAGE OverloadedStrings #-}
-- | The turn loop: user message -> provider completion -> opcode dispatch ->
-- tool results -> repeat until no tool calls, then emit the final text. Fed only
-- after Seal.Ingest has classified input as a PlainMessage. Bounded by aeMaxTurns.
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

-- | The five non-completion outcomes 'notifyStop' can deliver, as a
-- classification of the exact text the loop produces. Kept beside the
-- literals it classifies so the two cannot drift apart; the delegation
-- worker consumes it as the residual classifier when the final-answer
-- fanout never fired (see 'Seal.Agent.Runtime.Delegation.Worker').
data ChildStopKind
  = CskMaxTurns
  | CskProviderError
  | CskRetryExhausted
  | CskTruncation
  | CskAbort
  deriving stock (Eq, Show)

-- | What a stopped reply ends with in the chat channels: alone when no text
-- had arrived, else after the partial text and a blank line.
stoppedMarker :: Text
stoppedMarker = "(stopped)"

-- | The chat text of a reply stopped after @partial@ arrived.
stoppedNotice :: Text -> Text
stoppedNotice partial
  | T.null (T.strip partial) = stoppedMarker
  | otherwise = partial <> "\n\n" <> stoppedMarker

-- | Classify a stop text produced by this module's 'notifyStop' sites.
-- Exactly the five markers below match; a genuine final answer (and any
-- other text) yields 'Nothing'. The abort marker is checked exactly
-- first, so an answer that merely /mentions/ @\"(stopped)\"@ inside a
-- longer text does not classify (the truncation and max-turns markers
-- are unambiguous prefixes/infixes of their own notices).
childStopKind :: Text -> Maybe ChildStopKind
childStopKind t
  | t == stoppedMarker || ("\n\n" <> stoppedMarker) `T.isSuffixOf` t = Just CskAbort
  | "(stopped: reached the " `T.isInfixOf` t = Just CskMaxTurns
  | "(stopped: response truncated at the " `T.isInfixOf` t = Just CskTruncation
  | "provider error: " `T.isInfixOf` t = Just CskProviderError
  | "The model returned an unusable response" `T.isInfixOf` t = Just CskRetryExhausted
  | otherwise = Nothing

-- The three provider-notice markers are delivered as @prefix <> notice@
-- (the @provider/model> @ channel tag), and the truncation notice is
-- appended after any partial text — so the markers are /infixes/ of the
-- delivered text, never prefixes. The classifier matches infixes for
-- that reason; the residual path never sees genuine final answers
-- (those always flip aeStopFanoutDone first).


-- | The output-token cap sent to the provider on every completion request.
-- Raised to 65536 so agents generating large documents (design docs, plans,
-- multi-file patches) have sufficient headroom and are less likely to hit
-- 'StopMaxTokens'. This alone does not fix truncation handling — the loop
-- must still handle 'StopMaxTokens' explicitly (see 'go') — but it reduces
-- the frequency. The provider will clamp to its own model-specific limit.
defaultMaxTokens :: Int
defaultMaxTokens = 65536

-- | How many times the confirmation gate re-prompts on an unrecognized
-- reply before denying the call with a truthful \"no answer given\". A
-- non-answer is never recorded or cached as a human rejection.
gateRePromptLimit :: Int
gateRePromptLimit = 3

-- | Why a gated call was denied WITHOUT a human decision. The recorded
-- evidence distinguishes these from an explicit human rejection, and none
-- of them is cached in the approval cache.
data DenialReason
  = DrNoAnswer      -- ^ re-prompts exhausted without a recognizable reply
  | DrTimedOut      -- ^ the approval prompt timed out
  | DrCancelled     -- ^ the approval prompt was cancelled (session teardown)
  | DrChildNoPrompt -- ^ a child agent cannot prompt; denied by policy
  deriving stock (Eq, Show)

-- | The wire text recorded in the denial-evidence entry's @denial.reason@.
denialReasonText :: DenialReason -> Text
denialReasonText DrNoAnswer      = "no_answer"
denialReasonText DrTimedOut      = "timed_out"
denialReasonText DrCancelled     = "cancelled"
denialReasonText DrChildNoPrompt = "child_no_prompt"

-- | The synthetic user message appended after a 'StopMaxTokens' truncation
-- with no tool calls, asking the model to continue exactly where it left off
-- without repeating prior text. Mirrors Hermes' @_get_continuation_prompt@.
continuationPrompt :: Text
continuationPrompt = injectionMarker InContinuation

-- | Record how a response ended (@completed@, @stopped@ or @max_turns@) in
-- its entry's @erMeta@.
responseOutcome :: Text -> Map.Map Text Value -> Map.Map Text Value
responseOutcome outcome = Map.insert "outcome" (String outcome)

-- | Build the request @erMeta@: a @channel@ key (always present), a
-- @userId@ key when the inbound message carried an authenticated sender id,
-- and a @conversationId@ key when 'aeMessageSource' is present. The channel
-- name comes from the 'MessageSource' when present (the true chat-channel
-- tag, e.g. @"telegram"@) and otherwise falls back to 'aeChannel' (web/CLI).
-- This is the single place channel provenance is stamped into the
-- transcript, so every turn is attributed regardless of the source channel.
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

-- | 'runTurn' for a message that carries attachments. The user message holds
-- one 'CbAttachment' per attachment, then the text (left out when empty, so
-- an attachments-only message sends no empty text block).
runTurnWithAttachments :: AgentEnv -> Text -> [AttachmentRef] -> App ()
runTurnWithAttachments env = runTurnWithCompletions env (pure [])

-- | 'runTurnWithAttachments' with a drain for background sub-agent
-- completions.
--
-- @drainCompletions@ is called before EVERY model request, so a sub-agent
-- that finishes while the turn is already running is delivered in the next
-- request of that same turn. Draining only at turn start
-- ('Seal.Core.TurnEngine.runTurnBody') left a completion that arrived
-- mid-turn waiting for the next turn — and when the parent was polling for
-- it, no next turn ever came. That is the stranding in
-- @docs/plans/2026-10-22-subagent-completion-delivery-diagnosis.md@ §4
-- (session 20261204-040229-700: three completions, never delivered).
--
-- The drained messages are carried in the loop's own conversation rather
-- than written to the transcript behind its back, so the writer's
-- positional diff stays aligned by construction (diagnosis §6, option C).
-- | The per-turn latches the loop's re-entries share (see
-- 'runTurnWithCompletions'): the every-turn context warning, the person's
-- answer to the context-window question, and the provider-measured context
-- anchor.
data TurnLatches = TurnLatches
  { tlWarned :: !(IORef Bool)
    -- ^ the every-turn context warning already fired this turn
  , tlChoice :: !(IORef (Maybe ChoiceOutcome))
    -- ^ the person's context-window answer this turn (asked once)
  , tlAnchor :: !(IORef (Maybe ContextAnchor))
    -- ^ the last provider-reported input measurement, refreshed per response
  }

runTurnWithCompletions :: AgentEnv -> IO [Message] -> Text -> [AttachmentRef] -> App ()
runTurnWithCompletions env drainCompletions userText attachments = do
  -- Clear the per-turn abort flag at turn entry, before any tool call; a
  -- mid-turn abort keeps the flag set until the next turn begins. A Stop
  -- that arrived after this message was accepted (while the turn waited
  -- for the session) is kept, and the turn ends as stopped without calling
  -- the model.
  liftIO (beginTurn (aeAbortFlag env))
  -- Load the prior conversation from disk so the model sees the full history
  -- (not just this turn's new message). The indexed transcript writer's diff-based
  -- appender requires the incoming message list to be a prefix-extension of
  -- the on-disk conversation; without the prior messages, the diff falls back
  -- to re-appending the whole list every iteration, corrupting
  -- @conversation.jsonl@ with duplicate user + assistant lines.
  prior <- liftIO (itwReadConversation (aeTranscript env))
  entries <- liftIO (itwReadEntries (aeTranscript env))
  let mCheckpoint0 = newestCheckpoint entries (length prior)
  -- Attach the inbound message's provenance (channel + sender) to the user
  -- message itself. 'conversation.jsonl' lines are canonical 'Message'
  -- encodings, so the writer persists the origin with the line and every
  -- later read gets it back — that per-message origin is what lets the model
  -- tell senders apart in a group chat, long after this turn is over. The
  -- text stays exactly as the user typed it (see 'Seal.Transcript.Origin':
  -- the tag is rendered into the provider request, never into the file).
  let userBlocks = [CbAttachment r noImageData | r <- attachments]
                   <> [CbText userText | not (T.null userText) || null attachments]
      userMsg = (Message User userBlocks)
                  { msgOrigin = originFromSource <$> aeMessageSource env }
      turn0   = prior <> [userMsg]
  -- Record the initial user message as a Request entry. The envelope delta
  -- carries the full envelope in effect for this turn (model / system / tools
  -- / maxTokens), so reconstruction can rebuild the exact CompletionRequest.
  -- The request's @erMeta@ carries the channel (from the message source when
  -- present, else the arrival channel) plus the source's conversation id and
  -- sender user id, so the transcript records who sent it on which channel.
  -- @erConvLen@ is the full
  -- conversation length in effect at this request (prior + new user message),
  -- so reconstruction can slice the right prefix from @conversation.jsonl@.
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
    -- When a caller wants to react to the user message being durable
    -- (e.g. the /bg path broadcasts a lists snapshot so the sidebar shows
    -- the session name immediately), record it with itwRecordAndAck
    -- (synchronously fsync'd) and run the hook. Otherwise keep the async
    -- write (no fsync latency at turn start). In the fsync path, also fire
    -- the per-entry broadcast hook (aeOnEntry) so the web frontend sees the
    -- user's message appear live — without this, the user message is
    -- written but never broadcast, so the transcript area stays blank
    -- until the first response entry lands (after the full LLM stream
    -- completes). The async path skips aeOnEntry because the entry may
    -- not be on disk yet (the read would return stale data).
    case aeOnUserMessage env of
      Just after -> do
        itwRecordAndAck (aeTranscript env) (IndexedTranscriptWrite turn0 entry)
        liftIO after
        liftIO (aeOnEntry env)
      Nothing ->
        itwRecordAsync (aeTranscript env) (IndexedTranscriptWrite turn0 entry)
  -- Attached images are read once per turn, however many model calls it
  -- makes ('Seal.Agent.Images').
  imageCache <- liftIO newImageCache
  -- Per-turn latches (a fresh set each turn): the every-turn context
  -- warning fires once per turn, and the context-window question is asked
  -- once per turn — both survive the loop's re-entries (tool iterations, a
  -- degenerate retry).
  warnedRef <- liftIO (newIORef False)
  choiceRef <- liftIO (newIORef (Nothing :: Maybe ChoiceOutcome))
  -- Seed the anchor from the provider's last recorded measurement. Entries
  -- do not record the provider label, so stamp the current one.
  let seedAnchor = fmap (\a -> a { caProvider = aeProviderLabel env })
                       (newestAnchor entries)
  anchorRef <- liftIO (newIORef seedAnchor)
  go entries (TurnLatches warnedRef choiceRef anchorRef) imageCache (aeMaxTurns env) 0 turn0 mCheckpoint0
  where
    -- | Fan out the final user-visible text to every chat channel subscribed
    -- to the session ('aeOnStop'). This does NOT call 'ccSend' (the arrival
    -- channel); the stop branches handle that separately, guarded by
    -- 'alreadySentText' so the arrival channel doesn't get double-delivered
    -- when text was already streamed.
    notifyStop :: Text -> IO ()
    notifyStop text =
      case aeOnStop env of
        Just fanout -> fanout text
        Nothing     -> pure ()
    -- | Deliver the final user-visible text on the normal final-answer
    -- branch. Three delivery regimes (exactly one must fire):
    --
    -- 1. @aeOnStop@ wired (web + inbox channels): the fan-out sends to
    --    EVERY subscribed channel — including the arrival one — so
    --    'ccSend' would double-deliver (the duplicate-final-message bug).
    --    Flips 'aeStopFanoutDone' so the engine's bracket cleanup skips
    --    the redundant 'fanoutLastReply' re-send.
    -- 2. @aeOnStop = Nothing@ + streaming caps ('ccStreaming' = True):
    --    the text was ALREADY delivered live via per-delta 'ccSend' during
    --    the stream — re-sending the full text would double-deliver.
    -- 3. @aeOnStop = Nothing@ + non-streaming caps (tests): nothing was
    --    streamed, so 'ccSend' is the only delivery.
    deliverFinal :: Bool -> Text -> IO ()
    deliverFinal streamed text =
      case aeOnStop env of
        Just fanout -> do
          fanout text
          writeIORef (aeStopFanoutDone env) True
        Nothing
          | streamed  -> pure ()
          | otherwise -> ccSend (aeCaps env) text
    -- | Deliver a stopped reply. With the fan-out wired (web + inbox
    -- channels) the chat channels get the notice once and the engine's
    -- cleanup does not send the saved text again; nothing goes to
    -- 'ccSend', which on the web would preview a stray reply after the
    -- saved one. Without it, the arrival channel gets the marker (after
    -- the streamed text) or the whole notice.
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
      -- Deliver any sub-agent completion that arrived since the last
      -- request (see 'runTurnWithCompletions').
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
      -- Context compaction: when the request approaches the model's usable
      -- window, replace the older history with a model-written checkpoint
      -- instead of silently dropping messages. The full conversation stays on
      -- disk; only the request view is compacted.
      anchorNow <- liftIO (readIORef (tlAnchor latches))
      let tools = registryToolDefs' (aeOnDemandSchemas env) (aeRegistry env)
          ModelId modelText = aeModel env
          providerLabel = aeProviderLabel env
          imageCost = imageCostModelFor providerLabel modelText
          cost = TokenCost imageCost (replaysThinkingSome (aeProvider env))
          cfg = compactionConfigFor defaultMaxTokens modelText imageCost
          view0 = viewWithCheckpoint mCheckpoint msgs
          -- The anchor is accepted only when it still describes this request:
          -- the same provider, model, system prompt, tool set and checkpoint.
          validAnchor = case anchorNow of
            Just a
              | isJust (anchorFor a providerLabel (aeModel env)
                  (aeSystem env) tools
                  (cpKeptFrom <$> mCheckpoint) (length msgs)) -> Just a
            _ -> Nothing
          plan = planRequest cost providerLabel modelText (aeSystem env)
                   view0 tools defaultMaxTokens validAnchor
          -- Models with an unknown context window skip compaction, as they
          -- skipped truncation before.
          due = modelContextWindow modelText > 0 && rpTruncate plan
      -- After a recorded no-choice, remind the person on every turn whose
      -- request would still not fit — once per turn (the latch), not per
      -- tool iteration.
      when (contextBlocked entries0 && due) $ liftIO $ do
        alreadyWarned <- readIORef (tlWarned latches)
        unless alreadyWarned $ do
          writeIORef (tlWarned latches) True
          ccContextNotice (aeCaps env) contextTooLargeWarning
      -- The context-window choice: only the person decides.
      -- 'Nothing' = the turn ends here without sending a request.
      -- The question is asked at most once per turn: a re-entry (a tool
      -- iteration, a degenerate retry) reuses the outcome the person already
      -- gave, so they are never asked twice inside one turn.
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
                  -- The notice is only true when the compaction actually
                  -- happened: the summarizer may have failed (nothing
                  -- summarised) and the uncompacted view is sent instead.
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
        Nothing -> pure ()   -- the turn ended here; nothing is sent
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
                  -- Stream the completion, aggregating events into ContentBlocks. Text
                  -- deltas are broadcast live via ccSend (CLI/Telegram/Signal) so the
                  -- user sees incremental output. This replaces the blocking
                  -- providerCompleteWithRetry call — the first token arrives in ~2s
                  -- instead of waiting for the entire response (which could take 74+s
                  -- for large contexts on remote models, hitting the 90s timeout).
                  -- Events are collected in an IORef so we can reconstruct the final
                  -- ContentBlocks for the transcript entry after the stream completes.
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
                        -- Every event feeds the watchdog's progress accounting; the
                        -- idle window counts from the LAST chunk of any kind.
                        evNow <- getCurrentTime
                        modifyIORef' progressRef (noteStreamEvent evNow ev)
                        modifyIORef' collectedRef (++ [ev])
                        pure True
                      -- A retried stream attempt starts from nothing. The attempt that
                      -- died may have streamed text and even a whole tool call; neither
                      -- is kept — a fresh accumulator means the transcript records only
                      -- what the attempt that finished produced, and no tool call from a
                      -- dead attempt is ever dispatched. The channel is told to restart
                      -- its live preview so the person sees one answer, not the dead
                      -- attempt's text followed by the retry's.
                      onAttempt :: Int -> IO (StreamEvent -> IO Bool)
                      onAttempt attempt = do
                        when (attempt > 0) $ do
                          writeIORef collectedRef []
                          ccResponseRestart (aeCaps env)
                        pure onEvent
                  -- Race the provider stream against BOTH the abort-poll and the
                  -- [stream_timeout] watchdog. The watchdog enforces two windows: the
                  -- idle window (no chunk for N seconds — a genuinely stalled
                  -- connection) and the total-cap backstop (a stream that never
                  -- finishes). Unlike the flat 5-minute System.Timeout this replaces
                  -- (#369), a response that is actively streaming is never killed by
                  -- the idle window, and a kill reports what actually happened
                  -- (chunks, bytes, elapsed, provider/model) via 'renderStreamKill' —
                  -- the old message claimed "no data" for what was in fact a
                  -- total-duration cap. The watchdog subsumes that cap entirely; no
                  -- outer timeout remains. The abort-poll keeps its 100ms interval
                  -- (matching the tool-call poll, ttcAbortPollMicros) so a /stop
                  -- (web POST /api/sessions/:id/stop, CLI Ctrl+C, channel /stop)
                  -- still interrupts the in-flight LLM call, not just tool calls; when
                  -- abort wins the race, the stream is cancelled and a "(stopped)"
                  -- message is recorded — the user can immediately send a new prompt.
                  let abortPoll = do
                        aborted <- isAborted (aeAbortFlag env)
                        if aborted then pure () else do
                          threadDelay 100_000
                          abortPoll
                  -- Already stopped (before the turn started, or during the last tool
                  -- call): don't call the model at all.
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
                      -- Distinguish a user-initiated stop from a genuine provider
                      -- error. "(stopped)" is the abort-signal message; everything
                      -- else is a provider failure.
                      let isStop = err == "(stopped)"
                          cause = classifyProviderError err
                      unless isStop $ logProviderError (aeLogPath env) err
                      appendDebugResponseError (aeDebugResponsePath env) n err
                      events <- readIORef collectedRef
                      let partial = T.concat [ t | StreamTextChunk t <- events ]
                          noText = T.null (T.strip partial)
                          -- Save the text that had arrived as this turn's reply.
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
                      -- A provider failure fails the turn: the engine records a
                      -- turn-failure entry with a fixed sentence for the cause. The
                      -- provider's text rides on the exception to the failure listener
                      -- (cleaned of secrets there), never into the transcript. A reply that
                      -- broke off first keeps the text the person already saw.
                      unless isStop $ do
                        when (cause == CauseReplyBrokeOff && not noText) $ savePartial "broke-off" partial
                        throwIO (ProviderFailed cause (Just err))
                      -- Keep the text that had arrived; "(stopped)" only when none had.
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
                              -- Out of retries: a failed turn, recorded by the engine
                              -- with a fixed sentence.
                              logRetryExhausted (aeLogPath env) (aeMaxModelRetries env) "degenerate response"
                              throwIO (ProviderFailed CauseUnusableResponse Nothing)
                        else handleResponse entries0 latches imageCache env tStart n lenContinue msgs mCheckpoint' resp respMeta streamSends

    -- | End the turn without building or sending a request (a context-window
    -- choice that sends nothing). The durable record is the session-notice
    -- entry the caller already wrote; nothing is added to the conversation.
    -- Flips 'aeStopFanoutDone' so the engine's cleanup does not fan out a
    -- stale reply, and fires 'aeOnEntry' so the web sees the notice live.
    endTurnWithoutRequest :: App ()
    endTurnWithoutRequest = liftIO $ do
      writeIORef (aeStopFanoutDone env) True
      aeOnEntry env

    -- | The request view after applying a checkpoint: the checkpoint message
    -- followed by the verbatim tail from @keptFrom@ onward. The full
    -- conversation on disk is never rewritten.
    viewWithCheckpoint :: Maybe Checkpoint -> [Message] -> [Message]
    viewWithCheckpoint Nothing msgs = msgs
    viewWithCheckpoint (Just cp) msgs =
      checkpointMessage (cpSummary cp) (cpFolded cp)
        : drop (max 0 (cpKeptFrom cp)) msgs

    -- | Redact secret-bearing material before it reaches the summarizer: secret
    -- opcode results are replaced by the writer's redactor and a secret opcode's
    -- tool-use input is dropped entirely (the value lives in the input, not the
    -- result).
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

    -- | Compaction for one request view. Returns the new checkpoint on success;
    -- on a summarizer failure it logs a WARN and returns 'Nothing' so the
    -- caller keeps the uncompacted view (the trigger is below the hard limit,
    -- so the request can still fit).
    compactConversation
      :: CompactionConfig -> Maybe Checkpoint -> [Message]
      -> App (Maybe Checkpoint)
    compactConversation cfg mCheckpoint conv = do
      let cpOldFrom = maybe 0 cpKeptFrom mCheckpoint
          foldBase = drop cpOldFrom conv
      case aeVccCompaction env of
        Just vccCfg -> compactConversationVcc cfg vccCfg cpOldFrom mCheckpoint foldBase conv
        Nothing -> compactConversationLlm cfg mCheckpoint conv cpOldFrom foldBase

    -- | Deterministic VCC compaction: no model call. Builds the structured
    -- summary from the folded window, merges the previous summary, and records
    -- the same durable EKCompaction checkpoint entry the LLM path records.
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
              -- The kept tail is still over the usable window (typically a
              -- single long turn or a huge recent tool section). The LLM path
              -- cuts inside the tail by token budget, so let it handle this.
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
      -- Switching VCC off after a VCC checkpoint: parseCheckpoint rejects the
      -- VCC text, so the previous summary is dropped and a fresh LLM
      -- checkpoint is written (documented in CHANGELOG). Switching VCC on
      -- after an LLM checkpoint treats that text as the previous brief; the
      -- VCC merge trims long briefs to its line budget.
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

    -- | Run the summarizer over the plan's chunks and return the parsed
    -- checkpoint. Multi-chunk plans merge the part summaries first.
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

    -- | One summarizer call, retried on transient provider errors using the
    -- same retry policy as the main request.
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

    -- | One streaming summarizer call, raced with the abort poll and the same
    -- stream watchdog the main request uses.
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

    -- | Handle a completed provider response: record it to the transcript,
    -- then branch on tool calls vs final text vs StopMaxTokens. When
    -- @alreadySentText@ is True, the text was already streamed live via
    -- ccSend (streaming path) — don't re-send the full text, only send the
    -- prefix / truncation notice if applicable.
    handleResponse :: [EntryRecord] -> TurnLatches -> ImageCache -> AgentEnv -> UTCTime -> Int -> Int -> [Message] -> Maybe Checkpoint -> CompletionResponse -> Map.Map Text Value -> Bool -> App ()
    handleResponse entries0 latches imageCache env' tStart n lenContinue msgs mCheckpoint resp respMeta alreadySentText = do
      -- Refresh the context anchor from the provider's reported input. A
      -- non-measurement (zero input) leaves the previous anchor alone.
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
      -- Record the provider response.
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
                      -- Mark as internal so the frontend hides the
                      -- synthetic continuation prompt from the chat view.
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
                  -- The truncation notice is always sent to the arrival
                  -- channel (it's new information — the user needs to know
                  -- the turn was truncated), even if the partial text was
                  -- already streamed.
                  ccSend (aeCaps env') (prefix <> combined)
                  notifyStop (prefix <> combined)
                else do
                  -- Normal final answer: delivered via 'deliverFinal' —
                  -- the 'aeOnStop' fan-out (which reaches EVERY subscribed
                  -- channel including the arrival one) when wired, or
                  -- 'ccSend' for non-streaming caps with no fan-out.
                  -- Sending via BOTH would double-deliver. Streaming caps
                  -- with no fan-out already saw the text live (skip).
                  -- Degenerate response detection: no tool calls, no text,
                  -- and not a truncation case. Log a warning so the
                  -- operator can see this in seal.log.
                  when (null texts) $
                    logDegenerateResponse (aeLogPath env') (rsStop resp) (rsContent resp)
                  deliverFinal alreadySentText (prefix <> T.intercalate "\n" texts)
        else do
          dispatched <- mapM dispatchOne toolUses
          let results = map fst dispatched
              -- The calls an abort cut short are not counted at all (they
              -- never came back); the calls beside them did come back.
              interrupted = Set.fromList
                [ i | (CbToolUse i _ _, True) <- zip toolUses (map snd dispatched) ]
              tally = tallyOf interrupted toolUses results
          -- Abort guard: if a tool call was aborted mid-flight (the user
          -- clicked stop, set the abort flag), terminate the turn
          -- immediately instead of feeding the aborted tool results back
          -- to the LLM and continuing. Without this guard the loop would
          -- recurse into `go`, the LLM would emit a follow-up response,
          -- and the tab would stay "thinking" until that response
          -- completes — the user-visible stop button would appear to do
          -- nothing. Mirrors the stream-abort `Left "(stopped)"` path
          -- above so the bracket cleanup fires the idle broadcast.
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
              -- | Turn-counter reset after a blocking opcode (ASK_HUMAN).
              -- When the human replies to a blocking opcode, their answer is
              -- new information — equivalent to a new user message. The
              -- turns spent building up to the question should not count
              -- against the post-answer budget. If any of the dispatched
              -- tool calls was a blocking opcode, reset the counter to
              -- 'aeMaxTurns' so the agent has a full turn budget to act on
              -- the human's reply.
              let hadBlocking = any isBlockingTool toolUses
                  nextN = if hadBlocking then aeMaxTurns env' else n - 1
              go entries0 latches imageCache nextN 0 (msgs <> [assistantMsg, resultMsg]) mCheckpoint

    -- | Whether a dispatch error is the abort the stop button set: the
    -- dispatcher renders a cancelled call as 'renderToolError' /ToolAborted/.
    -- Only that exact sentence means "never came back" — any other failure is
    -- a real failure and is counted as one.
    wasAborted :: OpName -> DispatchError -> Bool
    wasAborted name (ExecFailed txt) = txt == renderToolError name ToolAborted
    wasAborted _ _ = False

    -- | Check whether a tool-use block targets a blocking opcode (ASK_HUMAN).
    isBlockingTool :: ContentBlock -> Bool
    isBlockingTool (CbToolUse _ name _) =
      maybe False opBlocking (lookupOp (aeRegistry env) name)
    isBlockingTool _ = False

    -- | Run one tool call: the result block, and whether an abort cut the
    -- call short (it never came back, so it is not counted in the tally).
    dispatchOne :: ContentBlock -> App (ContentBlock, Bool)
    dispatchOne (CbToolUse tcid name input) = do
      let mOp = lookupOp (aeRegistry env) name
      -- Notify the stream progress manager (if wired) that a tool call
      -- is about to dispatch. This sends/edits the tool-progress bubble
      -- on chat channels, so the user sees which tools are running.
      liftIO $ aeOnToolCall env name input
      mConfirmed <- checkConfirmation name mOp input
      -- No-progress repeat detection (session-read hardening WU4).
      -- In-scope session reads ('repeatScope') are keyed by (opcode,
      -- encoded input) into the session's sliding window
      -- ('aeRepeatTrack'). 2nd–3rd identical call within the window
      -- warns (dispatch proceeds, a note is prepended to the result
      -- parts); ≥4th is blocked outright — the op is never dispatched.
      -- A denied call never reached execution, so it is not recorded.
      -- Ops outside the scope are untouched.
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
      -- Cross-session audit log: record mutating evolutionary-store
      -- opcodes (SKILL_MANAGE write/delete, AGENT_DEF_MANAGE write/delete,
      -- SECRET_MANAGE put/delete, MEMORY_MANAGE write/archive). Only fires
      -- on successful (non-error) dispatches. The git hash is fetched from
      -- the config repo at write time by the audit sink. Best-effort: a
      -- failure in the audit log never crashes the turn.
      when (not isErr && shouldAudit name (extractAction input)) $
        liftIO $ do
          now <- getCurrentTime
          globalAuditWrite now (Just (aeSession env)) name
                     (extractAction input) (extractTargetId input)
      liftIO (logToolDispatch (aeLogPath env) name isErr partCount)
      pure (result, interrupted)
      where
        -- | The human-confirmation gate. 'Full' autonomy (@--yolo@) bypasses
        -- the gate. 'Supervised' checks the approval cache first; on a miss,
        -- prompts the human via 'ccPrompt' (the reply text is the approval
        -- scope's wire form: @"once"@, @"for_session"@, @"always"@, or
        -- @"rejected"@ on the web; on the CLI, @"y"/@"yes"@ → 'ScopeOnce',
        -- anything else → 'ScopeRejected'). On a hit, records the approval
        -- scope in the transcript, then proceeds (or denies for 'ScopeRejected').
        -- Trusted opcodes skip the gate.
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
                          -- ScopeOnce is never cached (recordApproval is a
                          -- no-op for it), so this branch is unreachable.
                          -- If it somehow appears, treat it as a cache miss.
                          recordApprovalEvidence opName' input' ScopeOnce
                          pure (Right ())
                        Nothing -> do
                          let prompt = buildConfirmationPrompt opName' input'
                          -- The confirmation gate's prompt (Allow <NAME>
                          -- <JSON>? [y/N]) is NOT model text, so it must be
                          -- sent to the channel. ccPrompt no longer sends
                          -- (the model already streamed ASK_HUMAN text), so
                          -- we send here.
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
        -- | The deny text for an explicit human rejection, naming the
        -- actual opcode — no hardcoded opcode prefix.
        deniedByHumanText :: OpName -> Text
        deniedByHumanText (OpName n) = n <> " rejected by human"
        -- | Prompt the human for the confirmation gate up to @n@ times.
        -- The channel caps return sentinel texts for non-human outcomes
        -- (a child agent's no-prompt capability, timeout, cancellation);
        -- each maps to an immediate truthful denial recorded with its own
        -- reason — never as a human rejection, never cached. An
        -- unrecognized reply is a non-answer: re-prompt, and after the
        -- limit deny truthfully with \"no answer given\".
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
            -- "<OP> <text>" — the opcode-named truthful denial shape.
            deniedByHumanText' (OpName n) t = n <> " " <> t
            -- "<OP>: <text>" — the child-policy denial shape.
            opColonText (OpName n) t = n <> ": " <> t
        buildConfirmationPrompt :: OpName -> Value -> Text
        buildConfirmationPrompt (OpName n) inp =
          "Allow " <> n <> " " <> T.pack (BLC.unpack (A.encode inp)) <> "? [y/N] "
        -- | Record an EKHarness entry in the transcript carrying the opcode
        -- name, input, and approval scope as evidence of the human's
        -- decision. This is separate from the dispatcher's own entry (which
        -- records the invocation, not the approval).
        -- | Prepend the no-progress warning note to a dispatched result's
        -- parts when the repeat detector flagged this call. The note is
        -- model-visible only (a tool-result part); nothing content-bearing
        -- is added to the recorded metadata.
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
        -- | Record an EKHarness entry carrying the opcode name, input, and
        -- the denial reason — evidence of a NON-human denial. Distinct from
        -- 'recordApprovalEvidence': no approval scope is written, so the
        -- transcript never attributes these denials to a human decision.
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
    dispatchOne other = pure (other, False)  -- non-tool blocks never reach dispatchOne

-- | Is a provider error text transient (worth retrying)? Transport failures
-- (the common "Ollama not running" case), rate limits (HTTP 429), and server
-- errors (HTTP 5xx) are transient — the daemon might come back, a rate limit
-- might clear, a 5xx might be a transient upstream fault. Auth errors (401),
-- bad requests (400), and decode failures are permanent — retrying wastes
-- time and delays surfacing the real problem to the user.
isTransientError :: Text -> Bool
isTransientError err =
  any (`T.isInfixOf` err) transientMarkers
  where
    transientMarkers =
      [ "could not reach"           -- Ollama transport failure
      , "connection or transport error"  -- Anthropic transport failure
      , "HTTP 429"                  -- rate limit (Anthropic + Ollama)
      , "HTTP 500"                  -- server error
      , "HTTP 502"                  -- bad gateway
      , "HTTP 503"                  -- service unavailable
      , "HTTP 504"                  -- gateway timeout
      ]
-- | Exponential backoff delay in milliseconds. base * 2^(attempt-1),
-- capped at 30 seconds.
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

-- | When the debug-responses flag is set, append the exact raw stream
-- events + outcome + aggregated response as one JSONL line to
-- @responses.jsonl@. Best-effort: IO errors are swallowed.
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

-- | Error-case variant: log the error text for a failed turn (stream
-- returned 'Left err'). Best-effort.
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

-- | Compute the millisecond difference between two 'UTCTime' timestamps
-- (for turn-duration logging).
msDiff :: UTCTime -> UTCTime -> Integer
msDiff start end = round (realToFrac (diffUTCTime end start) * 1000 :: Double)

-- | Aggregate a list of 'StreamEvent's (collected during streaming) into a
-- 'CompletionResponse' for the transcript. Text chunks are concatenated into
-- a single 'CbText' block (with stray tool-call XML stripped — see
-- 'stripToolCallXml'); tool-call start/end pairs become 'CbToolUse'
-- blocks. The stop reason + usage come from the 'StreamOutcome'.
aggregateStreamEvents :: [StreamEvent] -> StreamOutcome -> CompletionResponse
aggregateStreamEvents events outcome =
  CompletionResponse blocks (soStop outcome) (soUsage outcome)
  where
    textChunks = [t | StreamTextChunk t <- events]
    thinkingChunks = [t | StreamThinkingChunk t <- events]
    -- When the provider didn't emit structured tool_calls but the text
    -- contains XML-style invoke blocks (observed with GLM via Ollama),
    -- extract them as CbToolUse blocks before stripping tags.
    (xmlCalls, cleanedText) = case textChunks of
      [] -> ([], "")
      _ -> parseXmlToolCalls 0 (T.intercalate "" textChunks)
    textBlocks = [CbText cleanedText | not (null textChunks)]
    thinkingBlocks = [CbThinking (T.intercalate "" thinkingChunks)
                     | not (null thinkingChunks)]
    toolBlocks = xmlCalls <> [CbToolUse tcid name args
                | StreamToolEnd tcid name args <- events]
    -- Thinking blocks come before text blocks (matching the model's
    -- generation order: reasoning first, then visible output).
    blocks = thinkingBlocks <> textBlocks <> toolBlocks

-- | Upper bound on how far back a truncation-tail scan looks (chars). The
-- tail of a StopMaxTokens response can contain a partial tool-call XML
-- opening tag (e.g. @\<invoke name="FILE_RE@); if the continuation prepends
-- the last chunk of the prior text (which carries that partial tag) to the
-- new stream's first chunk, the strip below would otherwise have to rescan
-- the entire continuation text. Cap the re-scan window so stripping stays
-- O(1) amortized per continuation.
maxPartialTagScan :: Int
maxPartialTagScan = 512

-- | Strip leaked tool-call XML from streamed assistant text.
--
-- Some provider stacks (observed with GLM via Ollama's cloud endpoint, in
-- sessions 20260831-162314-870 / 20260831-162806-923) occasionally emit a
-- tool call as XML in the text stream instead of a structured tool_calls
-- chunk — e.g. @\<invoke name="FILE_READ">\<^arg_key>path\<^\/arg_key>...\<\/invoke>@.
-- If that text lands in the transcript as @CbText@ it (a) confuses the
-- model on subsequent turns (it reads its own half-parsed tool call as
-- prose) and (b) renders as garbage in the frontend. When the provider
-- ALSO surfaces the structured @tool_calls@ for the same call (the normal
-- case), the XML is redundant; when it does not, the call is unactionable
-- markup either way. Strip it, but leave normal prose (including literal
-- XML in fenced code contexts that doesn't match the tool-call shape) alone.
--
-- Stripped shapes (case-insensitive, allow whitespace around tags):
--
--   * a complete @\<invoke name="..."\>...\<\/invoke>@ block
--   * orphan @\<\/invoke>@ / @\<function_calls>@ / @\<\/function_calls>@ /
--     @\<tool_call>@ / @\<\/tool_call>@ tags

-- | Fallback parser for XML-style tool calls that some models (notably
-- GLM via Ollama) emit in the text content field instead of the
-- structured tool_calls field. When the text contains proper invoke
-- blocks (with a name attribute and arg_key/arg_value parameters), this
-- extracts them as CbToolUse blocks. The text is always cleaned by
-- stripToolCallXml (which removes all invoke blocks, including extracted
-- ones), so the returned text never contains garbled parameter values.
parseXmlToolCalls :: Int -> Text -> ([ContentBlock], Text)
parseXmlToolCalls startIdx txt =
  let calls = findAllInvokeCalls startIdx txt
  in (calls, stripToolCallXml txt)

-- | Scan the text for all proper invoke blocks with a name attribute
-- and arg_key/arg_value parameters. Returns only the extracted calls;
-- the text is not modified (stripToolCallXml handles tag removal).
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
                     -- Not a proper invoke tag; advance past this match
                     go (T.drop 1 afterName) idx
    -- Try to extract name="..." and the block body. Returns Nothing when
    -- the tag doesn't have a proper name attribute.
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
    -- Extract arg_key/arg_value pairs from the block body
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
  let -- 0. Remove complete blocks FIRST: an intact closer at the tail
      -- must not be mistaken for a truncation cut by the partial-tail
      -- scan below (which would otherwise eat real content).
      t2 = dropBlocks "<invoke" "</invoke>"
                  (dropToolCallBlock t0)
      -- 1. Drop a trailing partial opening tag (a StopMaxTokens cut can
      --    leave e.g. an unfinished '<invoke na' at the end of the text).
      t1b = dropTrailingPartialTag t2
      -- 2. Remove orphan tags (unterminated blocks whose opener was cut,
      --    or a stray close tag the provider emitted).
      t3 = T.replace oInvokeClose "" t1b
      t4 = T.replace oFcOpen "" t3
      t5 = T.replace oFcClose "" t4
      t6 = T.replace oToolOpen "" t5

      t7 = T.replace oToolClose "" t6
      -- 3. Remove orphan param key+value spans (leaked args wrap key/value
      --    in arg_key/arg_value tags; when the surrounding <invoke> block
      --    was already removed these are strays). We must remove the ENTIRE
      --    key+value span (not just the tags), otherwise the bare key/value
      --    text is left concatenated — producing garbled output like
      --    "binarygitargs[...]cwdseal-harness".
      t11 = dropOrphanParamSpans t7
      -- 5. Remove a trailing unterminated opener (its closer was never
      --    emitted, e.g. a truncation cut mid-block): if an opener
      --    appears in the last maxPartialTagScan chars and no closer
      --    follows it, drop from the opener to the end of the text.
      t12 = dropTrailingUnterminated t11
  in t12
  where
    oInvokeClose = "</invoke>"
    oFcOpen      = "<function_calls>"
    oFcClose     = "</function_calls>"
    oToolOpen    = "<tool_call>"
    oToolClose   = "</tool_call>"

-- | Remove a complete @\<tool_call>...\<tool_call>\/tool_call\>@ span. The opener
-- carries no attributes, so this is a plain two-marker scan (unlike
-- 'dropBlocks', whose attribute handling misfires on JSON bodies that
-- contain no '@<@' but do contain a close tag later in the text).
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
                   | T.null afterCloseRest -> acc  -- no close: leave
                 (_, afterClose)           -> go (before <> T.drop (T.length close) afterClose)

-- | Remove orphan param key+value spans (ARGE...ARGEARGE...ARGE).
-- When the model emits arg_key/arg_value tags WITHOUT a surrounding
-- <invoke> block, the 'dropBlocks' pass doesn't fire (no <invoke> to
-- match). The old code just stripped the tags themselves, leaving the
-- bare key/value text concatenated — producing garbled output like
-- "binarygitargs[...]cwdseal-harness". This function removes the
-- ENTIRE key+value span: from the arg_key opener through the
-- arg_value closer, including the tags and the content between them.
--
-- The scan is non-greedy: each ARGE...ARGE is the key, and the
-- immediately following ARGE...ARGE is its value. The pair is removed
-- as a unit. This handles both well-formed pairs and the common case
-- where the model emits several key/value pairs in sequence.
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
                             -- No key close tag — just strip the open tag
                             -- and continue (defensive: shouldn't happen
                             -- with well-formed input, but don't loop).
                             dropCompleteSpans (before <> T.drop (T.length pkOpen) rest)
                         | otherwise ->
                             let afterPkClose = T.drop (T.length pkClose) afterPkCloseRest
                             in case T.breakOn pvOpen afterPkClose of
                                  (_, rest2)
                                    | T.null rest2 ->
                                        -- No value open tag — strip up to
                                        -- here and continue.
                                        dropCompleteSpans before
                                    | otherwise ->
                                        let afterPvOpen = T.drop (T.length pvOpen) rest2
                                        in case T.breakOn pvClose afterPvOpen of
                                             (_, afterPvCloseRest)
                                               | T.null afterPvCloseRest ->
                                                   -- No value close — strip
                                                   -- everything from the key
                                                   -- open onward.
                                                   dropCompleteSpans before
                                               | otherwise ->
                                                   -- Complete key+value pair
                                                   -- found: drop it all and
                                                   -- continue scanning.
                                                   dropCompleteSpans before

    -- Pass 2: remove orphan closing tags + their content. When the model
    -- omits the opening arg_key tag but emits closing arg_key + arg_value
    -- pair, strip from any pkClose through the following pvClose.
    dropOrphanClosers acc
      | T.null acc = acc
      | otherwise =
          case T.breakOn pkClose acc of
            (_before, rest)
              | T.null rest -> acc
              | otherwise ->
                  -- Found a closing arg_key without a preceding opening.
                  -- Strip EVERYTHING from the start through the next
                  -- closing arg_value (the text before the closing
                  -- arg_key is the key value that lost its opening tag;
                  -- it's part of the malformed tool call, not prose).
                  let afterPkClose = T.drop (T.length pkClose) rest
                  in case T.breakOn pvClose afterPkClose of
                       (_, afterPvCloseRest)
                         | T.null afterPvCloseRest ->
                             dropOrphanClosers afterPkClose
                         | otherwise ->
                             dropOrphanClosers (T.drop (T.length pvClose) afterPvCloseRest)

-- | Remove every complete @open ... close@ span (non-greedy: up to the
-- FIRST closing tag), including the tags themselves. Unterminated blocks
-- are left alone (the orphan-tag pass handles their remnants).
dropBlocks :: Text -> Text -> Text -> Text
dropBlocks open close = go
  where
    go acc = case breakOnTag acc of
      Nothing -> acc
      Just (before, afterOpenTag) ->
        case T.breakOn close afterOpenTag of
          (_, afterCloseRest)
            | T.null afterCloseRest -> acc  -- no close: leave as-is
          (_, afterClose)           -> go (before <> T.drop (T.length close) afterClose)
    -- Find the open tag (with any attributes up to its closing '>') and
    -- return (text before it, text after the tag's '>').
    breakOnTag acc = case T.breakOn open acc of
      (before, rest)
        | T.null rest -> Nothing
        | otherwise   ->
            let afterName = T.drop (T.length open) rest
            in case T.breakOn ">" afterName of
                 (attrs, gtRest)
                   -- attrs is everything up to the first '>' — treat it
                   -- as the tag's attribute list only when it contains
                   -- no other '<' (a nested '<' means this '>' closes a
                   -- LATER tag, not this opener; the match was a false
                   -- positive on e.g. '<tool_call>{...json...}'.
                   | T.isInfixOf "<" attrs -> Nothing
                   | T.null gtRest          -> Nothing  -- no '>' at all
                   | otherwise              -> Just (before, T.drop 1 gtRest)

-- | If a tool-call opener (@<invoke@, @<function_calls@, @<tool_call@)
-- appears within the last 'maxPartialTagScan' chars and NO closer follows
-- it, the tail is an unterminated leaked tool call — drop from the opener
-- to the end of the text. Catches blocks the provider broke across a
-- truncation boundary (opener present, close never emitted).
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

-- | Drop a truncated tool-call XML tag at the very end of the text (a
-- StopMaxTokens cut can leave an unfinished tag as the final characters).
-- Only the last 'maxPartialTagScan' chars are scanned: a final unmatched
-- '<' that would begin one of the known tool-call tag names (case-
-- insensitive) is cut, along with everything after it. A '<' in prose
-- ("5 < 6") never matches a known tag-name prefix, so ordinary text is
-- untouched.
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
    -- The text right after '<' begins a known tag name AND the name is
    -- followed by a tag-ish boundary (whitespace, '>', '/', or end of
    -- text). A hyphen (as in prose like "<invoke-ish>") disqualifies it —
    -- that's an ordinary word, not a tag.
    tagStart after tag =
      case T.stripPrefix tag after of
        Nothing   -> False
        Just rest -> case T.uncons rest of
          Nothing     -> True  -- cut exactly after the tag name
          Just (c, _) -> c == ' ' || c == '>' || c == '/' || c == '\t' || c == '\n' || c == '\r'
    -- the last '<' within the trailing scan window (global index), if any
    ltIdx =
      let window = T.takeEnd maxPartialTagScan t
          base   = T.length t - T.length window
      in case [base + i | i <- reverse [0 .. T.length window - 1], T.index window i == '<'] of
           (i : _) -> Just i
           []      -> Nothing
