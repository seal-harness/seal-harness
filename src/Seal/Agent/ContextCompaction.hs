{-# LANGUAGE OverloadedStrings #-}
-- | Pure context compaction: the planning half of a lossy checkpoint.
--
-- This module ports the best-in-class pieces of the harness compaction
-- algorithms into one pure pipeline. It never calls a provider and never
-- mutates a transcript. 'planCompaction' inspects the history and produces a
-- 'CompactionPlan' (what to prune, what to keep verbatim, what to summarize,
-- and the prompts for the summarizer). 'finalizeCompaction' takes the
-- summarizer's structured checkpoint and produces a 'CompactionResult' — the
-- pieces a caller can splice into the next request.
--
-- The pipeline, cheapest first:
--
-- 1. Prune old tool-result bodies (no model call), keeping the call metadata
--    and the tail of the output.
-- 2. Protect the head of the conversation verbatim, and keep a recent tail
--    selected by token budget rather than a message count. Cuts are only made
--    at safe manipulation indices, so a tool-use/tool-result pair is never
--    split.
-- 3. Quote human user messages from the middle verbatim (very long ones keep
--    their opening and point at the transcript).
-- 4. Summarize the remaining middle with a fixed schema, chunked to fit the
--    auxiliary model's window, merging a previous checkpoint in place.
-- 5. Reject a compaction that did not actually shrink the context.
--
-- The caller owns the model call, the transcript event, the memory-flush
-- turn, and replaying the triggering user message on overflow; this module
-- owns only the deterministic decision making.
module Seal.Agent.ContextCompaction
  ( -- * Configuration
    CompactionConfig (..)
  , defaultCompactionConfig
  , compactionConfigFor
    -- * When to compact
  , CompactionReason (..)
  , usableWindowTokens
  , compactionTriggerTokens
  , compactionDue
  , memoryFlushDue
    -- * Request replay
  , RequestPlan (..)
  , ContextAnchor (..)
  , AnchorCover (..)
  , anchorFor
  , newestAnchor
  , isMeasurement
  , planRequest
    -- * Structured checkpoint
  , SummarySection (..)
  , summarySchema
  , summarySectionTag
  , SummaryCheckpoint (..)
  , emptySummaryCheckpoint
  , mergeCheckpoints
  , renderCheckpoint
  , parseCheckpoint
    -- * Planning
  , CompactionChunk (..)
  , CompactionPlan (..)
  , planCompaction
  , pruneOldToolResults
  , selectVerbatimUserMessages
  , selectTail
  , safeCutIndices
  , summaryPrompt
  , mergeSummaryTemplate
  , mergeSummaryPrompt
    -- * Finalizing
  , CompactionResult (..)
  , finalizeCompaction
    -- * Durable checkpoint entry
  , Checkpoint (..)
  , checkpointMessage
  , checkpointMeta
  , checkpointFromMeta
  , newestCheckpoint
  , compactionSystemPrompt
    -- * Helpers
  , elideToolText
  ) where

import Data.Aeson (Value)
import Data.Aeson qualified as A
import Data.List (find)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Lazy qualified as TL
import Data.Text.Lazy.Encoding qualified as TLE

import Seal.Agent.ContextUsage
  ( ImageCostModel (..), TokenCost (..), estimateTokenCount )
import Seal.Agent.Injection
  ( Author (..), MessageContext (..), checkpointCloseLine,
    checkpointOpenLine, classifyMessage )
import Seal.Attachment (attachmentNote)
import Seal.Core.Types (ModelId (..), OpName (..), ToolCallId (..))
import Seal.Transcript.Entries
  ( Envelope (..), EntryKind (..), EntryRecord (..), effectiveEnvelope )
import Seal.Providers.Class
  ( ContentBlock (..), Message (..), MessageOrigin (..), Role (..)
  , ToolChoice (..), ToolDefinition, ToolResultPart (..), Usage (..)
  , noImageData, textMsg )
import Seal.Providers.ContextWindow (modelContextWindow, modelMaxOutputTokens)

-- ---------------------------------------------------------------------------
-- Configuration
-- ---------------------------------------------------------------------------

-- | Everything the compaction planner needs to know. Derived thresholds are
-- computed from the context window and output reserve, so a window with a
-- large output allowance does not compact at a misleading percentage of the
-- raw window.
data CompactionConfig = CompactionConfig
  { _compactionConfig_contextWindow :: !Int
    -- ^ The model's total context window.
  , _compactionConfig_outputReserve :: !Int
    -- ^ Tokens reserved for the model's reply. Subtracted before the
    -- occupancy percentage is computed.
  , _compactionConfig_safetyReserve :: !Int
    -- ^ Extra free-token floor at the top of the usable window. The trigger
    -- is @min(triggerPercent of usable, usable - safetyReserve)@.
  , _compactionConfig_triggerPercent :: !Int
    -- ^ Percentage of the usable window at which compaction is due.
  , _compactionConfig_keepRecentTokens :: !Int
    -- ^ Token budget of the verbatim recent tail.
  , _compactionConfig_overflowTailTokens :: !Int
    -- ^ Smaller tail budget used after a provider prompt-too-long error.
  , _compactionConfig_tailMinMessages :: !Int
    -- ^ Floor on the number of messages in the recent tail, applied at a
    -- safe boundary.
  , _compactionConfig_headProtectMessages :: !Int
    -- ^ Leading messages kept verbatim. The boundary is advanced if needed
    -- so a tool pair is not split.
  , _compactionConfig_pruneKeepRecentToolResults :: !Int
    -- ^ The most recent tool results of this count are left unpruned.
  , _compactionConfig_pruneToolResultMinChars :: !Int
    -- ^ Tool-result text at or below this size is left alone by pruning.
  , _compactionConfig_toolResultPreviewLines :: !Int
    -- ^ Lines of a pruned tool result that are kept.
  , _compactionConfig_toolResultPreviewChars :: !Int
    -- ^ Character cap on the kept preview of a pruned tool result.
  , _compactionConfig_maxVerbatimUserChars :: !Int
    -- ^ Longest user message quoted verbatim. @<= 0@ disables the cap.
  , _compactionConfig_summaryWindow :: !Int
    -- ^ Context window of the auxiliary summarizer model.
  , _compactionConfig_summarySafetyMargin :: !Double
    -- ^ Multiplier applied to the summarizer budget.
  , _compactionConfig_chunkBaseRatio :: !Double
    -- ^ Target share of the summarizer window per chunk.
  , _compactionConfig_chunkMinRatio :: !Double
    -- ^ Smallest share of the summarizer window used for a chunk budget.
  , _compactionConfig_memoryFlushEnabled :: !Bool
    -- ^ Whether a durable-memory flush should run before a summarization.
  , _compactionConfig_memoryFlushSoftMarginTokens :: !Int
    -- ^ How many tokens before the compaction trigger the memory flush is due.
  , _compactionConfig_minimumSavingsTokens :: !Int
    -- ^ A finalized compaction must save at least this many tokens (and in
    -- every case must strictly shrink).
  , _compactionConfig_imageCost :: ImageCostModel
    -- ^ Image token-cost model used by the shared estimator.
  } deriving stock (Eq, Show)

-- | Sensible defaults: 85% of the usable window, a 20k-token verbatim tail,
-- 3 protected head messages, pruning of all but the last 3 tool results,
-- and a 128k-token auxiliary summarizer window.
defaultCompactionConfig :: CompactionConfig
defaultCompactionConfig = CompactionConfig
  { _compactionConfig_contextWindow = 200000
  , _compactionConfig_outputReserve = 32000
  , _compactionConfig_safetyReserve = 0
  , _compactionConfig_triggerPercent = 85
  , _compactionConfig_keepRecentTokens = 20000
  , _compactionConfig_overflowTailTokens = 4000
  , _compactionConfig_tailMinMessages = 2
  , _compactionConfig_headProtectMessages = 3
  , _compactionConfig_pruneKeepRecentToolResults = 3
  , _compactionConfig_pruneToolResultMinChars = 200
  , _compactionConfig_toolResultPreviewLines = 30
  , _compactionConfig_toolResultPreviewChars = 4000
  , _compactionConfig_maxVerbatimUserChars = 2000
  , _compactionConfig_summaryWindow = 128000
  , _compactionConfig_summarySafetyMargin = 1.2
  , _compactionConfig_chunkBaseRatio = 0.4
  , _compactionConfig_chunkMinRatio = 0.15
  , _compactionConfig_memoryFlushEnabled = True
  , _compactionConfig_memoryFlushSoftMarginTokens = 4000
  , _compactionConfig_minimumSavingsTokens = 0
  , _compactionConfig_imageCost = ImageCostUnknown
  }

-- | Build the compaction policy for a model: its context window (a conservative
-- 128k when unknown), an output reserve capped by the model's table entry, and
-- a recent-tail budget of at most 20k tokens.
compactionConfigFor :: Int -> Text -> ImageCostModel -> CompactionConfig
compactionConfigFor maxOutputCap modelText imageCost =
  defaultCompactionConfig
    { _compactionConfig_contextWindow = window
    , _compactionConfig_outputReserve = cap
    , _compactionConfig_keepRecentTokens = min 20000 (max 1 (window `div` 4))
    , _compactionConfig_summaryWindow = min 128000 window
    , _compactionConfig_imageCost = imageCost
    }
  where
    known = modelContextWindow modelText
    window = if known > 0 then known else 128000
    cap = case modelMaxOutputTokens modelText of
      0 -> min maxOutputCap (max 1 (window `div` 4))
      n -> min maxOutputCap n

-- | Why compaction was considered.
data CompactionReason
  = CompactThreshold
  | CompactOverflow
  | CompactManual
  deriving stock (Eq, Show)

-- | Tokens genuinely available to the conversation: the window less the
-- model's output reserve.
usableWindowTokens :: CompactionConfig -> Int
usableWindowTokens cfg =
  max 0 (_compactionConfig_contextWindow cfg - _compactionConfig_outputReserve cfg)

-- | The occupancy at which compaction is due. This is
-- @min(triggerPercent% of the usable window, usable - safetyReserve)@ — never
-- a fixed percentage of the raw window.
compactionTriggerTokens :: CompactionConfig -> Int
compactionTriggerTokens cfg =
  min byPercent byReserve
  where
    usable = usableWindowTokens cfg
    percent = clamp 1 100 (_compactionConfig_triggerPercent cfg)
    byPercent = (usable * percent) `div` 100
    byReserve = max 0 (usable - max 0 (_compactionConfig_safetyReserve cfg))

-- | 'Just CompactThreshold' once occupancy reaches the trigger, else
-- 'Nothing'. A negative occupancy is treated as zero.
compactionDue :: CompactionConfig -> Int -> Maybe CompactionReason
compactionDue cfg used
  | used < 0 = Nothing
  | used >= compactionTriggerTokens cfg = Just CompactThreshold
  | otherwise = Nothing

-- | Whether a durable-memory flush should run ahead of compaction. The flush
-- fires a soft margin before the compaction trigger so the good stuff is
-- saved while the cache is still warm and before summarization is forced.
memoryFlushDue :: CompactionConfig -> Int -> Bool
memoryFlushDue cfg used =
  _compactionConfig_memoryFlushEnabled cfg
    && used >= max 0 (compactionTriggerTokens cfg
                        - max 0 (_compactionConfig_memoryFlushSoftMarginTokens cfg))

-- ---------------------------------------------------------------------------
-- Request replay
-- ---------------------------------------------------------------------------

-- | A token count the provider itself reported, and the request shape it was
-- measured on. Usable only for that shape: the provider, model, system
-- prompt, tool set and checkpoint must all be unchanged since, and the message
-- it covered must still be in the conversation.
data ContextAnchor = ContextAnchor
  { caTokens   :: !Int               -- ^ the provider's reported input (uInput)
  , caFrom     :: !Int               -- ^ conversation index the next message starts at
  , caProvider :: !Text
  , caModel    :: !ModelId
  , caSystem   :: !(Maybe Text)
  , caTools    :: ![ToolDefinition]
  , caKeptFrom :: !(Maybe Int)       -- ^ the checkpoint in view when measured, if any
  } deriving stock (Eq, Show)

-- | What an anchor still covers: the token count, and where its delta starts.
-- A record, not a pair: @ContextOccupancy@ in 'ContextUsage' exists precisely
-- because two same-typed positional arguments can be transposed silently.
data AnchorCover = AnchorCover
  { acTokens :: !Int
  , acFrom   :: !Int
  } deriving stock (Eq, Show)

-- | The part of an anchor that is about this request: 'Nothing' when it does
-- not describe it.
anchorFor
  :: ContextAnchor -> Text -> ModelId -> Maybe Text -> [ToolDefinition]
  -> Maybe Int            -- ^ the checkpoint in view now, if any (its keptFrom)
  -> Int                  -- ^ the conversation length now
  -> Maybe AnchorCover
anchorFor anchor provider model mSystem tools mKeptFrom convLen
  | caProvider anchor /= provider = Nothing
  | caModel anchor /= model = Nothing
  | caSystem anchor /= mSystem = Nothing
  | caTools anchor /= tools = Nothing
  | caKeptFrom anchor /= mKeptFrom = Nothing
  | from < 0 || from > convLen = Nothing
  | otherwise = Just (AnchorCover (caTokens anchor) from)
  where
    from = caFrom anchor

-- | A reported input count is a measurement when it is positive. Zero is the
-- local Ollama path ending a stream without a usage frame (see
-- 'lastNonZeroUsageTokens'); a response that only reported output tokens tells
-- us nothing about the input.
isMeasurement :: Usage -> Bool
isMeasurement u = uInput u > 0

-- | The newest usable anchor in the entry stream, seeded at turn start. A
-- compaction invalidates every older anchor, so the walk stops at the newest
-- @EKCompaction@; a response after it is taken only when the checkpoint in
-- view matches. The provider label is not recorded on entries, so it is left
-- empty here and stamped by the caller that knows it.
newestAnchor :: [EntryRecord] -> Maybe ContextAnchor
newestAnchor entries =
  case [ (e, env, usage)
       | (e, env) <- reverse relevantEnvs
       , erKind e == EKResponse
       , Just usage <- [erUsage e]
       , isMeasurement usage
       ] of
    ((e, env, usage) : _) -> Just ContextAnchor
      { caTokens   = uInput usage
      , caFrom     = erConvLen e - 1
      , caProvider = ""
      , caModel    = envModel env
      , caSystem   = envSystem env
      , caTools    = envTools env
      , caKeptFrom = keptFrom
      }
    [] -> Nothing
  where
    (keptFrom, relevant) = splitAfterLastCompaction entries
    allEnvs = effectiveEnvelope defaultEnvelope entries
    dropCount = max 0 (length entries - length relevant)
    relevantEnvs = drop dropCount allEnvs

defaultEnvelope :: Envelope
defaultEnvelope = Envelope (ModelId "") Nothing [] ToolAuto 0

-- | Split the entry stream at its newest @EKCompaction@: the checkpoint kept
-- position in effect after it (if parseable), and the entries newer than it.
splitAfterLastCompaction :: [EntryRecord] -> (Maybe Int, [EntryRecord])
splitAfterLastCompaction = finish . foldl' step (Nothing, [])
  where
    step (kept, revAfter) e
      | erKind e == EKCompaction =
          (cpKeptFrom <$> checkpointFromMeta (erMeta e), [])
      | otherwise = (kept, e : revAfter)
    finish (kept, revAfter) = (kept, reverse revAfter)

-- | Everything the loop decides about one request's context window, and
-- everything the analysis needs to report on it. Pure: no IO, no AgentEnv.
--
-- 'rpMaxTokens' is the output cap the caller is about to ask for; the loop
-- passes 'Seal.Agent.Loop.defaultMaxTokens', the analysis passes the recorded
-- @envMaxTokens@. It is an argument rather than a constant so that this
-- module never needs to import 'Seal.Agent.Loop' (which imports this module —
-- that would be a cycle).
data RequestPlan = RequestPlan
  { rpModel      :: !Text
  , rpWindow     :: !Int            -- ^ the model's context window (0 = unknown)
  , rpImageCost  :: !ImageCostModel
  , rpEstimate   :: !Int            -- ^ the figure the decision compared
  , rpAnchored   :: !Bool           -- ^ the decision used a provider-reported anchor
  , rpMaxTokens  :: !Int            -- ^ the output cap asked for
  , rpBudget     :: !(Maybe Int)    -- ^ trigger budget for messages; Nothing when window = 0
  , rpTruncate   :: !Bool           -- ^ compaction is due for this request
  , rpKept       :: !Int            -- ^ length of rpSend (checkpoint included)
  , rpTotal      :: !Int            -- ^ length of the messages passed in
  , rpDropped    :: !Int            -- ^ messages folded away (0 when not compacting)
  , rpSend       :: ![Message]      -- ^ the request view the loop would send
  } deriving stock (Eq, Show)

-- | The context-window decision for one completion request: whether the
-- request view must be compacted, what would be sent, and the figures that
-- decision rested on. The loop and the analysis both call the compaction
-- planner, so the numbers cannot drift as the loop's arithmetic changes.
planRequest
  :: TokenCost -> Text -> Text -> Maybe Text -> [Message] -> [ToolDefinition]
  -> Int -> Maybe ContextAnchor -> RequestPlan
planRequest cost provider modelText mSystem msgs tools maxTokens mAnchor = RequestPlan
  { rpModel     = modelText
  , rpWindow    = contextWindow
  , rpImageCost = _tokenCost_image cost
  , rpEstimate  = totalEstimate
  , rpAnchored  = isJust cover
  , rpMaxTokens = maxTokens
  , rpBudget    = budget
  , rpTruncate  = due
  , rpKept      = length sendMsgs
  , rpTotal     = length msgs
  , rpDropped   = droppedCount
  , rpSend      = sendMsgs
  }
  where
    cfg = compactionConfigFor maxTokens modelText (_tokenCost_image cost)
    contextWindow = modelContextWindow modelText
    cover = mAnchor >>= \anchor ->
      anchorFor anchor provider (ModelId modelText) mSystem tools
        (caKeptFrom anchor) (length msgs)
    totalEstimate = case cover of
      Just c ->
        acTokens c
          + estimateTokenCount cost Nothing (drop (acFrom c) msgs) []
      Nothing -> estimateTokenCount cost mSystem msgs tools
    systemTools = estimateTokenCount cost mSystem [] tools
    -- Nothing when the window is unknown: compaction cannot fire, and a
    -- computed "budget" would be a large negative number.
    budget
      | contextWindow <= 0 = Nothing
      | otherwise = Just (compactionTriggerTokens cfg - systemTools)
    -- Same unknown-window guard the loop applies before consulting the
    -- compaction decision.
    due = contextWindow > 0 && isJust (compactionDue cfg totalEstimate)
    plan = planCompaction cfg CompactThreshold Nothing msgs
    tailMsgs = _compactionPlan_tail plan
    foldedCount = max 0 (length msgs - length tailMsgs)
    -- Without calling the summarizer the checkpoint text is unknown; the
    -- placeholder carries the marker while the verbatim tail is the real view.
    sendMsgs
      | due = checkpointMessage "" foldedCount : tailMsgs
      | otherwise = msgs
    droppedCount
      | due = foldedCount
      | otherwise = 0

-- ---------------------------------------------------------------------------
-- Structured checkpoint
-- ---------------------------------------------------------------------------

-- | The fixed checkpoint schema. Every field is part of the contract; the
-- order here is the order rendered into the prompt and checkpoint text.
data SummarySection
  = SummaryObjective
  | SummaryActiveTasks
  | SummaryLastUserRequest
  | SummaryDecisions
  | SummaryFiles
  | SummaryErrors
  | SummaryConstraints
  | SummaryRemainingWork
  | SummaryNextStep
  deriving stock (Eq, Ord, Show, Enum, Bounded)

-- | Every section in a stable order.
summarySchema :: [SummarySection]
summarySchema = [minBound .. maxBound]

-- | The XML-ish tag used for a section in prompts and checkpoint text.
summarySectionTag :: SummarySection -> Text
summarySectionTag = \case
  SummaryObjective -> "objective"
  SummaryActiveTasks -> "active_tasks"
  SummaryLastUserRequest -> "last_user_request"
  SummaryDecisions -> "decisions"
  SummaryFiles -> "files"
  SummaryErrors -> "errors"
  SummaryConstraints -> "constraints"
  SummaryRemainingWork -> "remaining_work"
  SummaryNextStep -> "next_step"

summarySectionDescription :: SummarySection -> Text
summarySectionDescription = \case
  SummaryObjective -> "What the user is ultimately trying to achieve."
  SummaryActiveTasks -> "Active tasks with status, including batch progress such as 5/17."
  SummaryLastUserRequest -> "The user's most recent request, quoted verbatim."
  SummaryDecisions -> "Decisions made and their rationale; keep recent over older."
  SummaryFiles -> "Files touched, created, read, or changed and their current state."
  SummaryErrors -> "Errors encountered and fixes applied or still needed."
  SummaryConstraints -> "TODOs, constraints, commitments, and things not to break."
  SummaryRemainingWork -> "Work still outstanding."
  SummaryNextStep -> "The immediate next action."

-- | A structured checkpoint whose sections are keyed by the fixed schema.
newtype SummaryCheckpoint = SummaryCheckpoint
  { _summaryCheckpoint_sections :: Map SummarySection Text
  } deriving stock (Eq, Show)

-- | No facts yet.
emptySummaryCheckpoint :: SummaryCheckpoint
emptySummaryCheckpoint = SummaryCheckpoint Map.empty

-- | Update @previous@ in place with @fresh@: a non-empty fresh section wins,
-- an empty or missing fresh section keeps the previous value. This is how an
-- incremental compaction avoids summary-of-summary drift.
mergeCheckpoints :: SummaryCheckpoint -> SummaryCheckpoint -> SummaryCheckpoint
mergeCheckpoints previous fresh =
  SummaryCheckpoint (Map.unionWith keepFresh (sections previous) (sections fresh))
  where
    sections = _summaryCheckpoint_sections
    keepFresh old new = if T.null (T.strip new) then old else new

checkpointIsEmpty :: SummaryCheckpoint -> Bool
checkpointIsEmpty (SummaryCheckpoint sections) =
  all
    (\sec -> maybe True (T.null . T.strip) (Map.lookup sec sections))
    summarySchema

-- | Render the checkpoint as a drop-in @<state_snapshot>@ block. An entirely
-- empty checkpoint renders as the empty text, so an unneeded checkpoint does
-- not add a fixed overhead to the context estimate.
renderCheckpoint :: SummaryCheckpoint -> Text
renderCheckpoint cp@(SummaryCheckpoint sections)
  | checkpointIsEmpty cp = ""
  | otherwise =
      T.intercalate "\n" $
        ["<state_snapshot>"]
        <> [ "<" <> tag <> ">\n"
               <> T.strip (Map.findWithDefault "" sec sections)
               <> "\n</" <> tag <> ">"
           | sec <- summarySchema
           , let tag = summarySectionTag sec
           ]
        <> ["</state_snapshot>"]

-- | Parse a @<state_snapshot>@ block back into a checkpoint. Missing sections
-- become empty strings; a missing or unterminated @<state_snapshot>@ is an
-- error because the summarizer did not follow the schema.
parseCheckpoint :: Text -> Either Text SummaryCheckpoint
parseCheckpoint input = do
  snapshot <- maybe (Left "missing <state_snapshot> in summary") Right
    (extractTag "state_snapshot" input)
  pure (SummaryCheckpoint (Map.fromList
    [ (sec, T.strip (fromMaybe "" (extractTag (summarySectionTag sec) snapshot)))
    | sec <- summarySchema
    ]))

-- | Extract the text between @<tag>@ and @</tag>@. Nested markup inside a
-- section is left intact; only the first matching pair is considered.
extractTag :: Text -> Text -> Maybe Text
extractTag tag body =
  let open = "<" <> tag <> ">"
      close = "</" <> tag <> ">"
      (_, afterOpen) = T.breakOn open body
  in if T.null afterOpen
       then Nothing
       else
         let rest = T.drop (T.length open) afterOpen
             (inside, afterClose) = T.breakOn close rest
         in if T.null afterClose then Nothing else Just inside

-- ---------------------------------------------------------------------------
-- Planning
-- ---------------------------------------------------------------------------

-- | One summarizer call's chunk: the messages it covers and the prompt that
-- asks for the fixed-schema checkpoint of that slice.
data CompactionChunk = CompactionChunk
  { _compactionChunk_messages :: [Message]
  , _compactionChunk_tokens :: !Int
  , _compactionChunk_index :: !Int
  , _compactionChunk_total :: !Int
  , _compactionChunk_prompt :: Text
  } deriving stock (Eq, Show)

-- | The deterministic plan for one compaction. Nothing here has called a
-- model yet.
data CompactionPlan = CompactionPlan
  { _compactionPlan_reason :: !CompactionReason
  , _compactionPlan_originalTokens :: !Int
  , _compactionPlan_prunedMessages :: [Message]
  , _compactionPlan_prunedTokens :: !Int
  , _compactionPlan_head :: [Message]
  , _compactionPlan_toSummarize :: [Message]
  , _compactionPlan_tail :: [Message]
  , _compactionPlan_preservedUserMessages :: [Message]
  , _compactionPlan_previousSummary :: Maybe SummaryCheckpoint
  , _compactionPlan_chunks :: [CompactionChunk]
  , _compactionPlan_mergePrompt :: Maybe Text
  , _compactionPlan_memoryFlushRequired :: !Bool
  } deriving stock (Eq, Show)

-- | Build the plan: prune cheaply, split head / middle / tail at safe
-- boundaries, preserve human user messages from the middle, and chunk the
-- rest for the summarizer.
planCompaction
  :: CompactionConfig
  -> CompactionReason
  -> Maybe SummaryCheckpoint
  -> [Message]
  -> CompactionPlan
planCompaction cfg reason previousSummary msgs =
  CompactionPlan
    { _compactionPlan_reason = reason
    , _compactionPlan_originalTokens = originalTokens
    , _compactionPlan_prunedMessages = pruned
    , _compactionPlan_prunedTokens = prunedTokens
    , _compactionPlan_head = headMsgs
    , _compactionPlan_toSummarize = middle
    , _compactionPlan_tail = tailMsgs
    , _compactionPlan_preservedUserMessages = userMessages
    , _compactionPlan_previousSummary = previousSummary
    , _compactionPlan_chunks = chunks
    , _compactionPlan_mergePrompt = mergePrompt
    , _compactionPlan_memoryFlushRequired = memoryFlush
    }
  where
    originalTokens = msgTokens cfg msgs
    pruned = pruneOldToolResults cfg msgs
    prunedTokens = msgTokens cfg pruned
    (headMsgs, rest) = splitHead cfg pruned
    tailMsgs = selectTail cfg reason rest
    middle = take (length rest - length tailMsgs) rest
    userMessages = selectVerbatimUserMessages cfg middle
    chunks = buildChunks cfg previousSummary middle
    totalChunks = length chunks
    mergePrompt =
      if totalChunks > 1
        then Just (mergeSummaryTemplate previousSummary)
        else Nothing
    memoryFlush =
      _compactionConfig_memoryFlushEnabled cfg && not (null middle)

-- | Build chunks with their prompts. A single chunk receives the previous
-- checkpoint directly; a multi-chunk plan puts it in the merge prompt.
buildChunks
  :: CompactionConfig
  -> Maybe SummaryCheckpoint
  -> [Message]
  -> [CompactionChunk]
buildChunks cfg previousSummary msgs =
  [ CompactionChunk
      { _compactionChunk_messages = chunkMsgs
      , _compactionChunk_tokens = msgTokens cfg chunkMsgs
      , _compactionChunk_index = index
      , _compactionChunk_total = total
      , _compactionChunk_prompt =
          summaryPrompt cfg chunkPrevious index total chunkMsgs
      }
  | (index, chunkMsgs) <- zip [1 ..] rawChunks
  ]
  where
    rawChunks = splitIntoChunks cfg msgs
    total = length rawChunks
    chunkPrevious = if total == 1 then previousSummary else Nothing

-- | Prune old tool-result bodies without calling a model. The most recent
-- 'pruneKeepRecentToolResults' result messages are left alone; older result
-- bodies become a short tail plus a pointer to the full output. The tool-call
-- id and error flag are preserved.
pruneOldToolResults :: CompactionConfig -> [Message] -> [Message]
pruneOldToolResults cfg = reverse . go 0 . reverse
  where
    keepRecent = max 0 (_compactionConfig_pruneKeepRecentToolResults cfg)
    go _ [] = []
    go seen (m : rest)
      | hasToolResult m
      , seen < keepRecent = m : go (seen + 1) rest
      | hasToolResult m = pruneMessage m : go seen rest
      | otherwise = m : go seen rest
    pruneMessage m = m { msgContent = map pruneBlock (msgContent m) }
    pruneBlock CbToolResult { cbForId, cbParts, cbIsError } =
      CbToolResult cbForId (map prunePart cbParts) cbIsError
    pruneBlock block = block
    prunePart (TrpText t) = TrpText (elideToolText cfg t)

hasToolResult :: Message -> Bool
hasToolResult msg = any isResultBlock (msgContent msg)
  where
    isResultBlock CbToolResult {} = True
    isResultBlock _ = False

-- | Elide one tool-result body. Text at or below the configured minimum is
-- returned unchanged; otherwise keep the last 'toolResultPreviewLines' lines,
-- capped by 'toolResultPreviewChars', behind an explanatory header. The
-- result is guaranteed not to be longer than the original text.
elideToolText :: CompactionConfig -> Text -> Text
elideToolText cfg text
  | textLength <= max 0 (_compactionConfig_pruneToolResultMinChars cfg) = text
  | textLength <= headerLength + 2 = text
  | otherwise = header <> "\n" <> kept
  where
    textLength = T.length text
    linesKept = takeEndList (max 0 (_compactionConfig_toolResultPreviewLines cfg))
      (T.lines text)
    joined = T.intercalate "\n" linesKept
    shownLines = length linesKept
    header =
      "[tool output elided - " <> tshow textLength
        <> " chars; full output is in the transcript; showing last "
        <> tshow shownLines <> " lines]"
    headerLength = T.length header
    cap = max 0 (min (_compactionConfig_toolResultPreviewChars cfg)
                   (textLength - headerLength - 2))
    kept = takeEndChars cap joined

-- | Select human-authored user messages to quote verbatim in the compacted
-- context. Harness-injected user messages and tool-result-only messages are
-- not human intent and are left out. Very long messages keep their opening
-- with a pointer to the full text.
selectVerbatimUserMessages :: CompactionConfig -> [Message] -> [Message]
selectVerbatimUserMessages cfg = map keepUserBlocks . filter isHumanUserMessage
  where
    keepUserBlocks msg =
      msg { msgContent =
              [ trimBlock cfg block
              | (author, block) <- classifyMessage transcriptContext msg
              , author == AuthorUser
              ] }

transcriptContext :: MessageContext
transcriptContext = MessageContext False

isHumanUserMessage :: Message -> Bool
isHumanUserMessage msg =
  msgRole msg == User
    && any ((== AuthorUser) . fst)
         (classifyMessage transcriptContext msg)

-- | A user message with long text capped (and attachments stripped to their
-- reference so an old image cannot blow the context). Used by the summarizer
-- prompt; the full text remains in the transcript.
trimMessageForPrompt :: CompactionConfig -> Message -> Message
trimMessageForPrompt cfg msg
  | msgRole msg == User = msg { msgContent = map (trimBlock cfg) (msgContent msg) }
  | otherwise = msg

trimBlock :: CompactionConfig -> ContentBlock -> ContentBlock
trimBlock cfg = \case
  CbText text -> CbText (trimLongUserText cfg text)
  CbAttachment ref _ -> CbAttachment ref noImageData
  other -> other

trimLongUserText :: CompactionConfig -> Text -> Text
trimLongUserText cfg text
  | maxChars <= 0 || T.length text <= maxChars = text
  | otherwise =
      T.take maxChars text
        <> "\n[user message truncated after " <> tshow maxChars <> " of "
        <> tshow (T.length text)
        <> " chars; full text remains in the transcript]"
  where
    maxChars = _compactionConfig_maxVerbatimUserChars cfg

-- | Split the history into head (protected verbatim), middle (summarized),
-- and tail (recent verbatim). The head boundary advances to the next safe
-- manipulation index if the configured count would split a tool pair.
splitHead :: CompactionConfig -> [Message] -> ([Message], [Message])
splitHead cfg msgs =
  splitAt headCount msgs
  where
    count = length msgs
    target = clamp 0 count (_compactionConfig_headProtectMessages cfg)
    cuts = safeCutIndices msgs
    headCount = fromMaybe count (find (>= target) cuts)

-- | Select a suffix of @msgs@ chosen by token budget, not message count.
-- Whole turns (starting at a human user message or the start of the slice)
-- are taken from the end while they fit. If the newest turn alone is larger
-- than the budget, it is split at the latest safe boundary that keeps the
-- suffix within budget (or at least the last atomic unit). The
-- 'tailMinMessages' floor is then applied at a safe boundary.
selectTail :: CompactionConfig -> CompactionReason -> [Message] -> [Message]
selectTail cfg reason msgs
  | null msgs = []
  | otherwise = drop start msgs
  where
    count = length msgs
    safe = safeCutIndices msgs
    boundaries =
      0
        : [ i
          | (i, m) <- zip [0 ..] msgs
          , i > 0
          , isHumanUserMessage m
          , i `elem` safe
          ]
        <> [count]
    turns = turnRanges boundaries
    perMessage = [ msgTokens cfg [m] | m <- msgs ]
    budget = effectiveTailBudget cfg reason
    rangeTokens lo hi = sum (take (hi - lo) (drop lo perMessage))
    startByBudget = pickTailStart budget rangeTokens safe count turns
    start = enforceMinTail cfg count safe startByBudget

-- | The tail budget is smaller after an overflow: the emergency path keeps
-- only the most recent exchange(s) and retries.
effectiveTailBudget :: CompactionConfig -> CompactionReason -> Int
effectiveTailBudget cfg reason =
  max 0 $ case reason of
    CompactOverflow -> min (_compactionConfig_keepRecentTokens cfg)
                            (_compactionConfig_overflowTailTokens cfg)
    _ -> _compactionConfig_keepRecentTokens cfg

pickTailStart
  :: Int
  -> (Int -> Int -> Int)
  -> [Int]
  -> Int
  -> [(Int, Int)]
  -> Int
pickTailStart budget rangeTokens safe count turns =
  case reverse turns of
    [] -> count
    (lastTurn : earlierReversed) ->
      let (lastStart, lastEnd) = lastTurn
          lastTokens = rangeTokens lastStart lastEnd
      in if lastTokens > budget
           then splitTurn lastStart lastEnd
           else pickEarlier earlierReversed lastStart lastTokens
  where
    splitTurn start end =
      let fits =
            [ c
            | c <- safe
            , c >= start
            , c < end
            , rangeTokens c end <= budget
            ]
          interior = [ c | c <- safe, c >= start, c < end ]
      in case fits of
          (c : _) -> c
          [] -> foldl' (\_ c -> c) start interior
    pickEarlier [] start _ = start
    pickEarlier ((start, end) : rest) currentStart currentTokens =
      let tokens = rangeTokens start end
      in if currentTokens + tokens <= budget
           then pickEarlier rest start (currentTokens + tokens)
           else currentStart

enforceMinTail :: CompactionConfig -> Int -> [Int] -> Int -> Int
enforceMinTail cfg count safe start =
  if minMessages <= 0 || count - start >= minMessages
    then start
    else min start best
  where
    minMessages = max 0 (_compactionConfig_tailMinMessages cfg)
    limit = count - minMessages
    candidates = [ c | c <- safe, c <= limit ]
    best = foldl' (\_ c -> c) 0 candidates

-- | Turn ranges from sorted boundaries.
turnRanges :: [Int] -> [(Int, Int)]
turnRanges [] = []
turnRanges [_] = []
turnRanges (a : b : rest) = (a, b) : turnRanges (b : rest)

-- | Cut positions that do not split a tool-use/tool-result pair. A cut @c@
-- means the first @c@ messages are before the cut; every pair stays entirely
-- on one side.
safeCutIndices :: [Message] -> [Int]
safeCutIndices msgs =
  [ c
  | c <- [0 .. count]
  , all (\(lo, hi) -> not (lo < c && c <= hi)) spans
  ]
  where
    count = length msgs
    indexed = zip [0 ..] msgs
    uses =
      [ (cid, i)
      | (i, m) <- indexed
      , CbToolUse cid _ _ <- msgContent m
      ]
    results =
      Map.fromList
        [ (cid, i)
        | (i, m) <- indexed
        , CbToolResult cid _ _ <- msgContent m
        ]
    spans =
      [ (min useIndex resultIndex, max useIndex resultIndex)
      | (cid, useIndex) <- uses
      , Just resultIndex <- [Map.lookup cid results]
      ]

-- | Chunk budget derived from the auxiliary model's window: the base ratio,
-- divided by the safety margin, floored at the minimum ratio.
chunkBudget :: CompactionConfig -> Int
chunkBudget cfg =
  max 1 (floor (max minShare baseShare))
  where
    window = fromIntegral (max 1 (_compactionConfig_summaryWindow cfg)) :: Double
    margin = max 0.01 (_compactionConfig_summarySafetyMargin cfg)
    baseRatio = max 0 (_compactionConfig_chunkBaseRatio cfg)
    minRatio = max 0 (_compactionConfig_chunkMinRatio cfg)
    baseShare = window * baseRatio / margin
    minShare = window * minRatio

-- | Split messages into chunks no larger than 'chunkBudget', cutting only at
-- safe boundaries. A single atomic unit larger than the budget is kept whole
-- (never split a tool pair).
splitIntoChunks :: CompactionConfig -> [Message] -> [[Message]]
splitIntoChunks cfg msgs
  | null msgs = []
  | msgTokens cfg msgs <= budget = [msgs]
  | otherwise = chunk : splitIntoChunks cfg rest
  where
    budget = chunkBudget cfg
    count = length msgs
    safe = safeCutIndices msgs
    interior = [ c | c <- safe, c > 0, c < count ]
    fits =
      [ c
      | c <- interior
      , msgTokens cfg (take c msgs) <= budget
      ]
    cut = case reverse fits of
      (c : _) -> c
      [] -> case interior of
        (c : _) -> c
        [] -> count
    (chunk, rest) = splitAt cut msgs

-- ---------------------------------------------------------------------------
-- Summary prompts
-- ---------------------------------------------------------------------------

-- | The prompt for one summarizer chunk. The output must be a single
-- @<state_snapshot>@ using the fixed schema; the previous checkpoint, when
-- present, is updated in place.
summaryPrompt
  :: CompactionConfig
  -> Maybe SummaryCheckpoint
  -> Int
  -> Int
  -> [Message]
  -> Text
summaryPrompt cfg previous index total msgs =
  T.intercalate "\n"
    [ "Write a compact, durable checkpoint of the conversation excerpt below."
    , "Do not call tools. Think privately inside <scratchpad>...</scratchpad>, \
      \then output exactly one <state_snapshot>...</state_snapshot> using the \
      \schema below. Do not add prose outside the snapshot."
    , partInstruction
    , previousInstruction previous
    , mustPreserveText
    , schemaText
    , previousBlock previous
    , "<conversation>"
    , renderConversation cfg msgs
    , "</conversation>"
    ]
  where
    partInstruction
      | total > 1 =
          "This is part " <> tshow index <> " of " <> tshow total
            <> ". Summarize only this part; the parts are merged afterwards."
      | otherwise = ""

-- | Instructions for merging chunk summaries (or updating a previous
-- checkpoint) without losing the things the model cannot reconstruct.
mergeSummaryTemplate :: Maybe SummaryCheckpoint -> Text
mergeSummaryTemplate previous =
  T.intercalate "\n"
    [ "Merge the part summaries into one durable checkpoint."
    , "Do not call tools. Think privately inside <scratchpad>...</scratchpad>, \
      \then output exactly one <state_snapshot>...</state_snapshot> using the \
      \schema below. Do not add prose outside the snapshot."
    , previousInstruction previous
    , mustPreserveText
    , schemaText
    , previousBlock previous
    ]

-- | A complete merge prompt for the actual chunk summary texts.
mergeSummaryPrompt :: Maybe SummaryCheckpoint -> [Text] -> Text
mergeSummaryPrompt previous parts =
  T.intercalate "\n"
    ( [ mergeSummaryTemplate previous
      , "<part_summaries>"
      ]
      <> [ "<part_summary index=\"" <> tshow index <> "\">\n"
             <> part <> "\n</part_summary>"
         | (index, part) <- zip [1 :: Int ..] parts
         ]
      <> ["</part_summaries>"]
    )

previousInstruction :: Maybe SummaryCheckpoint -> Text
previousInstruction = \case
  Nothing -> ""
  Just _ ->
    "A previous checkpoint is provided. Update it in place: keep still-valid \
    \facts, replace stale ones, and prefer recent information over older."

previousBlock :: Maybe SummaryCheckpoint -> Text
previousBlock = \case
  Nothing -> ""
  Just cp -> case renderCheckpoint cp of
    "" -> ""
    rendered -> "<previous_checkpoint>\n" <> rendered <> "\n</previous_checkpoint>"

mustPreserveText :: Text
mustPreserveText =
  T.intercalate "\n"
    [ "MUST PRESERVE:"
    , "- Active tasks and their status, including batch progress such as 5/17."
    , "- The user's last request."
    , "- Decisions and their rationale."
    , "- TODOs, constraints, commitments, and things that must not break."
    , "- Files touched and their state; errors and the fixes applied or pending."
    , "- Identifiers verbatim: UUIDs, hashes, tokens, hostnames, IPs, ports, \
      \URLs, and filenames."
    , "- Prefer recent information over older information when they conflict."
    ]

schemaText :: Text
schemaText =
  T.intercalate "\n" $
    ["The <state_snapshot> schema:"]
    <> [ "<" <> summarySectionTag sec <> ">: "
           <> summarySectionDescription sec
       | sec <- summarySchema
       ]
    <> ["Keep every section tag, even if its value is empty."]

renderConversation :: CompactionConfig -> [Message] -> Text
renderConversation cfg msgs =
  T.intercalate "\n\n" (map renderOne msgs)
  where
    renderOne msg =
      let trimmed = trimMessageForPrompt cfg msg
          header = roleText (msgRole trimmed) <> originText (msgOrigin trimmed)
      in header <> "\n"
           <> T.intercalate "\n" (map renderBlock (msgContent trimmed))
    roleText User = "User"
    roleText Assistant = "Assistant"
    originText Nothing = ""
    originText (Just origin) =
      " [from " <> moChannel origin
        <> maybe "" (":" <>) (moUserId origin)
        <> "]"
    renderBlock = \case
      CbText text -> text
      CbThinking text -> "[thinking]\n" <> text
      CbToolUse cid name input ->
        "[tool_use id=" <> toolCallIdText cid
          <> " name=" <> opNameText name <> "]\n"
          <> jsonText input
      CbToolResult cid parts isError ->
        "[tool_result id=" <> toolCallIdText cid
          <> " error=" <> boolText isError <> "]\n"
          <> T.intercalate "\n" [part | TrpText part <- parts]
      CbAttachment ref _ -> "[attachment] " <> attachmentNote ref

-- ---------------------------------------------------------------------------
-- Finalizing
-- ---------------------------------------------------------------------------

-- | The compacted context pieces after a summarizer call has returned. A
-- caller splices these around its own summary marker; this module does not
-- invent a transcript message or modify the transcript.
data CompactionResult = CompactionResult
  { _compactionResult_summary :: SummaryCheckpoint
  , _compactionResult_checkpointText :: Text
  , _compactionResult_head :: [Message]
  , _compactionResult_preservedUserMessages :: [Message]
  , _compactionResult_tail :: [Message]
  , _compactionResult_originalTokens :: !Int
  , _compactionResult_prunedTokens :: !Int
  , _compactionResult_projectedTokens :: !Int
  } deriving stock (Eq, Show)

-- | Merge the fresh checkpoint into the previous one and compute the final
-- context size. Returns 'Left' when the result would not strictly shrink (or
-- would not save the configured minimum), so a caller can refuse to replace
-- a working context with a non-improving summary.
finalizeCompaction
  :: CompactionConfig
  -> CompactionPlan
  -> SummaryCheckpoint
  -> Either Text CompactionResult
finalizeCompaction cfg plan freshSummary =
  if savings >= minimumSavings && savings > 0
    then Right CompactionResult
      { _compactionResult_summary = merged
      , _compactionResult_checkpointText = checkpointText
      , _compactionResult_head = headMsgs
      , _compactionResult_preservedUserMessages = userMessages
      , _compactionResult_tail = tailMsgs
      , _compactionResult_originalTokens = original
      , _compactionResult_prunedTokens = _compactionPlan_prunedTokens plan
      , _compactionResult_projectedTokens = projected
      }
    else Left
      ( "compaction did not reduce context tokens (saved " <> tshow savings
          <> ", required at least " <> tshow (max 1 minimumSavings) <> ")" )
  where
    previous = fromMaybe emptySummaryCheckpoint
      (_compactionPlan_previousSummary plan)
    merged = mergeCheckpoints previous freshSummary
    checkpointText = renderCheckpoint merged
    headMsgs = _compactionPlan_head plan
    userMessages = _compactionPlan_preservedUserMessages plan
    tailMsgs = _compactionPlan_tail plan
    projected =
      msgTokens cfg headMsgs
        + msgTokens cfg userMessages
        + textTokens checkpointText
        + msgTokens cfg tailMsgs
    original = _compactionPlan_originalTokens plan
    savings = original - projected
    minimumSavings = max 0 (_compactionConfig_minimumSavingsTokens cfg)

-- ---------------------------------------------------------------------------
-- Durable checkpoint entry
-- ---------------------------------------------------------------------------

-- | A checkpoint as persisted in an @EKCompaction@ entry's @erMeta@: the
-- rendered summary, how many messages this checkpoint folded, and the
-- conversation index where the verbatim tail begins.
data Checkpoint = Checkpoint
  { cpSummary :: !Text
  , cpFolded :: !Int
  , cpKeptFrom :: !Int
  } deriving stock (Eq, Show)

-- | The three-line user-role checkpoint message the model sees in place of the
-- folded history. It is bracketed by the injection markers so the harness can
-- recognise it as its own on later reads.
checkpointMessage :: Text -> Int -> Message
checkpointMessage summary folded =
  textMsg User (T.intercalate "\n"
    [ checkpointOpenLine <> tshow folded <> " messages summarized]"
    , summary
    , checkpointCloseLine
    ])

-- | The @erMeta@ payload written on the @EKCompaction@ entry.
checkpointMeta :: Checkpoint -> Map Text Value
checkpointMeta cp = Map.fromList
  [ ("checkpoint.summary", A.toJSON (cpSummary cp))
  , ("checkpoint.folded", A.toJSON (cpFolded cp))
  , ("checkpoint.keptFrom", A.toJSON (cpKeptFrom cp))
  ]

-- | The newest valid checkpoint in the entry stream. A malformed entry, an
-- entry with an out-of-range @keptFrom@, or an older build's empty @erMeta@ is
-- ignored: the session behaves as if it had no checkpoint.
newestCheckpoint :: [EntryRecord] -> Int -> Maybe Checkpoint
newestCheckpoint entries priorLen =
  case [ cp
       | e <- reverse entries
       , erKind e == EKCompaction
       , Just cp <- [checkpointFromMeta (erMeta e)]
       , cpKeptFrom cp >= 0
       , cpKeptFrom cp <= priorLen
       ] of
    (cp : _) -> Just cp
    [] -> Nothing

checkpointFromMeta :: Map Text Value -> Maybe Checkpoint
checkpointFromMeta meta = do
  summary <- case Map.lookup "checkpoint.summary" meta of
    Just (A.String t) | not (T.null (T.strip t)) -> Just t
    _ -> Nothing
  folded <- lookupInt "checkpoint.folded"
  keptFrom <- lookupInt "checkpoint.keptFrom"
  if folded < 0 || keptFrom < 0
    then Nothing
    else Just (Checkpoint summary folded keptFrom)
  where
    lookupInt key = case Map.lookup key meta of
      Just v -> case A.fromJSON v of
        A.Success n -> Just (n :: Int)
        A.Error _ -> Nothing
      Nothing -> Nothing

-- | The fixed system prompt for the auxiliary summarizer call. The detailed
-- chunk instructions and schema ride in the user prompt.
compactionSystemPrompt :: Text
compactionSystemPrompt =
  "You write durable, compact checkpoints of a conversation so another model \
  \can continue the work. Follow the supplied schema exactly. Do not call \
  \tools and do not add prose outside the <state_snapshot> block."

-- ---------------------------------------------------------------------------
-- Small shared helpers
-- ---------------------------------------------------------------------------

msgTokens :: CompactionConfig -> [Message] -> Int
msgTokens cfg msgs =
  estimateTokenCount (TokenCost (_compactionConfig_imageCost cfg) True) Nothing msgs []

textTokens :: Text -> Int
textTokens text = if T.null text then 0 else max 1 (T.length text `div` 4)

tshow :: Show a => a -> Text
tshow = T.pack . show

clamp :: Ord a => a -> a -> a -> a
clamp lo hi = max lo . min hi

toolCallIdText :: ToolCallId -> Text
toolCallIdText (ToolCallId t) = t

opNameText :: OpName -> Text
opNameText (OpName t) = t

boolText :: Bool -> Text
boolText True = "true"
boolText False = "false"

jsonText :: Value -> Text
jsonText = TL.toStrict . TLE.decodeUtf8 . A.encode

takeEndList :: Int -> [a] -> [a]
takeEndList n xs = drop (max 0 (length xs - n)) xs

takeEndChars :: Int -> Text -> Text
takeEndChars n text = T.drop (max 0 (T.length text - n)) text
