{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.ContextCompaction
  (
    CompactionConfig (..)
  , defaultCompactionConfig
  , compactionConfigFor
  , CompactionReason (..)
  , usableWindowTokens
  , compactionTriggerTokens
  , compactionDue
  , memoryFlushDue
  , RequestPlan (..)
  , ContextAnchor (..)
  , AnchorCover (..)
  , anchorFor
  , newestAnchor
  , isMeasurement
  , planRequest
  , SummarySection (..)
  , summarySchema
  , summarySectionTag
  , SummaryCheckpoint (..)
  , emptySummaryCheckpoint
  , mergeCheckpoints
  , renderCheckpoint
  , parseCheckpoint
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
  , CompactionResult (..)
  , finalizeCompaction
  , Checkpoint (..)
  , checkpointMessage
  , checkpointMeta
  , checkpointFromMeta
  , newestCheckpoint
  , compactionSystemPrompt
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

data CompactionConfig = CompactionConfig
  { _compactionConfig_contextWindow :: !Int
  , _compactionConfig_outputReserve :: !Int
  , _compactionConfig_safetyReserve :: !Int
  , _compactionConfig_triggerPercent :: !Int
  , _compactionConfig_keepRecentTokens :: !Int
  , _compactionConfig_overflowTailTokens :: !Int
  , _compactionConfig_tailMinMessages :: !Int
  , _compactionConfig_headProtectMessages :: !Int
  , _compactionConfig_pruneKeepRecentToolResults :: !Int
  , _compactionConfig_pruneToolResultMinChars :: !Int
  , _compactionConfig_toolResultPreviewLines :: !Int
  , _compactionConfig_toolResultPreviewChars :: !Int
  , _compactionConfig_maxVerbatimUserChars :: !Int
  , _compactionConfig_summaryWindow :: !Int
  , _compactionConfig_summarySafetyMargin :: !Double
  , _compactionConfig_chunkBaseRatio :: !Double
  , _compactionConfig_chunkMinRatio :: !Double
  , _compactionConfig_memoryFlushEnabled :: !Bool
  , _compactionConfig_memoryFlushSoftMarginTokens :: !Int
  , _compactionConfig_minimumSavingsTokens :: !Int
  , _compactionConfig_imageCost :: ImageCostModel
  } deriving stock (Eq, Show)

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

data CompactionReason
  = CompactThreshold
  | CompactOverflow
  | CompactManual
  deriving stock (Eq, Show)

usableWindowTokens :: CompactionConfig -> Int
usableWindowTokens cfg =
  max 0 (_compactionConfig_contextWindow cfg - _compactionConfig_outputReserve cfg)

compactionTriggerTokens :: CompactionConfig -> Int
compactionTriggerTokens cfg =
  min byPercent byReserve
  where
    usable = usableWindowTokens cfg
    percent = clamp 1 100 (_compactionConfig_triggerPercent cfg)
    byPercent = (usable * percent) `div` 100
    byReserve = max 0 (usable - max 0 (_compactionConfig_safetyReserve cfg))

compactionDue :: CompactionConfig -> Int -> Maybe CompactionReason
compactionDue cfg used
  | used < 0 = Nothing
  | used >= compactionTriggerTokens cfg = Just CompactThreshold
  | otherwise = Nothing

memoryFlushDue :: CompactionConfig -> Int -> Bool
memoryFlushDue cfg used =
  _compactionConfig_memoryFlushEnabled cfg
    && used >= max 0 (compactionTriggerTokens cfg
                        - max 0 (_compactionConfig_memoryFlushSoftMarginTokens cfg))

data ContextAnchor = ContextAnchor
  { caTokens   :: !Int
  , caFrom     :: !Int
  , caProvider :: !Text
  , caModel    :: !ModelId
  , caSystem   :: !(Maybe Text)
  , caTools    :: ![ToolDefinition]
  , caKeptFrom :: !(Maybe Int)
  } deriving stock (Eq, Show)

data AnchorCover = AnchorCover
  { acTokens :: !Int
  , acFrom   :: !Int
  } deriving stock (Eq, Show)

anchorFor
  :: ContextAnchor -> Text -> ModelId -> Maybe Text -> [ToolDefinition]
  -> Maybe Int
  -> Int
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

isMeasurement :: Usage -> Bool
isMeasurement u = uInput u > 0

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

splitAfterLastCompaction :: [EntryRecord] -> (Maybe Int, [EntryRecord])
splitAfterLastCompaction = finish . foldl' step (Nothing, [])
  where
    step (kept, revAfter) e
      | erKind e == EKCompaction =
          (cpKeptFrom <$> checkpointFromMeta (erMeta e), [])
      | otherwise = (kept, e : revAfter)
    finish (kept, revAfter) = (kept, reverse revAfter)

data RequestPlan = RequestPlan
  { rpModel      :: !Text
  , rpWindow     :: !Int
  , rpImageCost  :: !ImageCostModel
  , rpEstimate   :: !Int
  , rpAnchored   :: !Bool
  , rpMaxTokens  :: !Int
  , rpBudget     :: !(Maybe Int)
  , rpTruncate   :: !Bool
  , rpKept       :: !Int
  , rpTotal      :: !Int
  , rpDropped    :: !Int
  , rpSend       :: ![Message]
  } deriving stock (Eq, Show)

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
    budget
      | contextWindow <= 0 = Nothing
      | otherwise = Just (compactionTriggerTokens cfg - systemTools)
    due = contextWindow > 0 && isJust (compactionDue cfg totalEstimate)
    plan = planCompaction cfg CompactThreshold Nothing msgs
    tailMsgs = _compactionPlan_tail plan
    foldedCount = max 0 (length msgs - length tailMsgs)
    sendMsgs
      | due = checkpointMessage "" foldedCount : tailMsgs
      | otherwise = msgs
    droppedCount
      | due = foldedCount
      | otherwise = 0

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

summarySchema :: [SummarySection]
summarySchema = [minBound .. maxBound]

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

newtype SummaryCheckpoint = SummaryCheckpoint
  { _summaryCheckpoint_sections :: Map SummarySection Text
  } deriving stock (Eq, Show)

emptySummaryCheckpoint :: SummaryCheckpoint
emptySummaryCheckpoint = SummaryCheckpoint Map.empty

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

parseCheckpoint :: Text -> Either Text SummaryCheckpoint
parseCheckpoint input = do
  snapshot <- maybe (Left "missing <state_snapshot> in summary") Right
    (extractTag "state_snapshot" input)
  pure (SummaryCheckpoint (Map.fromList
    [ (sec, T.strip (fromMaybe "" (extractTag (summarySectionTag sec) snapshot)))
    | sec <- summarySchema
    ]))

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

data CompactionChunk = CompactionChunk
  { _compactionChunk_messages :: [Message]
  , _compactionChunk_tokens :: !Int
  , _compactionChunk_index :: !Int
  , _compactionChunk_total :: !Int
  , _compactionChunk_prompt :: Text
  } deriving stock (Eq, Show)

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

splitHead :: CompactionConfig -> [Message] -> ([Message], [Message])
splitHead cfg msgs =
  splitAt headCount msgs
  where
    count = length msgs
    target = clamp 0 count (_compactionConfig_headProtectMessages cfg)
    cuts = safeCutIndices msgs
    headCount = fromMaybe count (find (>= target) cuts)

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

data Checkpoint = Checkpoint
  { cpSummary :: !Text
  , cpFolded :: !Int
  , cpKeptFrom :: !Int
  } deriving stock (Eq, Show)

checkpointMessage :: Text -> Int -> Message
checkpointMessage summary folded =
  textMsg User (T.intercalate "\n"
    [ checkpointOpenLine <> tshow folded <> " messages summarized]"
    , summary
    , checkpointCloseLine
    ])

checkpointMeta :: Checkpoint -> Map Text Value
checkpointMeta cp = Map.fromList
  [ ("checkpoint.summary", A.toJSON (cpSummary cp))
  , ("checkpoint.folded", A.toJSON (cpFolded cp))
  , ("checkpoint.keptFrom", A.toJSON (cpKeptFrom cp))
  ]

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

compactionSystemPrompt :: Text
compactionSystemPrompt =
  "You write durable, compact checkpoints of a conversation so another model \
  \can continue the work. Follow the supplied schema exactly. Do not call \
  \tools and do not add prose outside the <state_snapshot> block."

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
