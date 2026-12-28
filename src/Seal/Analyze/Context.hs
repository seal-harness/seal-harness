{-# LANGUAGE OverloadedStrings #-}
-- | The context analysis (design §3): the conversation ledger, the block-kind
-- table, the calibration of the loop's estimate against the provider's
-- recorded usage, the truncation replay, and the loop-health counters.
--
-- Pure: no IO in any signature, and the module imports no IO module (the
-- guard asserts it). The conversation reader lives in the IO layer
-- ('Seal.Command.Analyze').
--
-- The truncation replay **calls the agent loop's own decision function**
-- ('Seal.Agent.ContextCompaction.planRequest') — it does not re-implement the
-- estimate or the compaction decision, so the numbers cannot drift as the
-- loop's arithmetic changes (requirements decision 3).
module Seal.Analyze.Context
  ( ContextResult (..)
  , emptyContextResult
  , MsgRow (..)
  , KindRow (..)
  , CalibRow (..)
  , TruncRow (..)
  , LoopHealth (..)
  , emptyLoopHealth
  , analyseContext
  , attributeMessages
  , messageBytes
  , messageTags
  , messageRoleOf
  , kindRowName
  ) where

import Data.Aeson (Value (..))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.List (sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Agent.ContextCompaction
  ( Checkpoint (..), ContextAnchor (..), RequestPlan (..), checkpointFromMeta,
    isMeasurement, planRequest )
import Seal.Agent.ContextUsage
  ( TokenCost (..), estimateTokenCount, tokenCostFor )
import Seal.Analyze.Types (BlockTag (..), MessageRole (..), blockTagText )
import Seal.Core.RepeatKey (canonicalKey)
import Seal.Core.Types (ModelId (..), OpName (..))
import Seal.Providers.Class
import Seal.Transcript.Entries
  ( Envelope (..), EntryKind (..), EntryRecord (..), effectiveEnvelope )

-- | One message of the conversation, as the ledger sees it: its index, its
-- role, its block kinds (a closed ADT — never a block's text), its byte size
-- and the loop's own token estimate for it alone.
data MsgRow = MsgRow
  { mrIndex     :: !Int
  , mrRole      :: !MessageRole
  , mrBlocks    :: ![BlockTag]
  , mrBytes     :: !Int
  , mrEstTokens :: !Int
  } deriving stock (Eq, Show)

-- | One row of the block-kind table (design §3.4).
data KindRow = KindRow
  { krName      :: !Text
  , krBytes     :: !(Maybe Int)  -- ^ 'Nothing' when there is no byte span (@system@, @tool-definitions@)
  , krEstTokens :: !Int
  } deriving stock (Eq, Show)

-- | One calibration row: the estimate of what was SENT against the provider's
-- recorded input (design §3.5).
data CalibRow = CalibRow
  { crRequest   :: !Int
  , crEstimate  :: !Int          -- ^ the estimate of what was sent (rpSend + system + tools)
  , crFull      :: !Int          -- ^ the full-conversation estimate (rpEstimate)
  , crRecorded  :: !Int          -- ^ the provider's usage.input for this request
  , crTruncated :: !Bool
  , crRatio     :: !Double       -- ^ crEstimate / crRecorded
  , crAnchored  :: !Bool         -- ^ the decision used a provider-reported anchor
  } deriving stock (Eq, Show)

-- | One truncation-replay row: what 'planRequest' decided for a real request
-- (design §3.6).
data TruncRow = TruncRow
  { trRequest   :: !Int
  , trConvLen   :: !Int
  , trEstimate  :: !Int
  , trWindow    :: !Int
  , trBudget    :: !(Maybe Int)
  , trKept      :: !Int
  , trDropped   :: !Int
  , trTruncated :: !Bool
  } deriving stock (Eq, Show)

-- | §11 loop health (design §3.7): capped turns, repeated calls, failed calls.
data LoopHealth = LoopHealth
  { lhMaxTurns    :: ![Int]              -- ^ message index at each max_turns response
  , lhRepeats     :: ![(Text, Int, Int)] -- ^ (opcode, invocations, redundant)
  , lhRepeatExtra :: !Int                -- ^ invocations beyond the first, all opcodes
  , lhFailedByOp  :: ![(Text, Int)]      -- ^ (opcode, count)
  , lhCapValue    :: !(Maybe Int)        -- ^ the derived turn cap (requests in a capped turn)
  } deriving stock (Eq, Show)

emptyLoopHealth :: LoopHealth
emptyLoopHealth = LoopHealth
  { lhMaxTurns = []
  , lhRepeats = []
  , lhRepeatExtra = 0
  , lhFailedByOp = []
  , lhCapValue = Nothing
  }

-- | Everything the context analysis computes for one source.
data ContextResult = ContextResult
  { ctxMessages        :: ![MsgRow]
  , ctxKinds           :: ![KindRow]
  , ctxCalibration     :: ![CalibRow]
  , ctxTruncations     :: ![TruncRow]
  , ctxLoopHealth      :: !LoopHealth
  , ctxAbsentConv      :: !Bool          -- ^ this source has no conversation.jsonl
  , ctxPreambleCount   :: !Int           -- ^ requests with no usable message prefix
  , ctxUnknownModels   :: !Int           -- ^ requests with no effective model
  , ctxAttributionNote :: !(Maybe Int)   -- ^ lines the writer left unattributed
  , ctxThinkingSent    :: !Bool          -- ^ the provider's encoder sends CbThinking
  } deriving stock (Eq, Show)

emptyContextResult :: ContextResult
emptyContextResult = ContextResult
  { ctxMessages = []
  , ctxKinds = []
  , ctxCalibration = []
  , ctxTruncations = []
  , ctxLoopHealth = emptyLoopHealth
  , ctxAbsentConv = False
  , ctxPreambleCount = 0
  , ctxUnknownModels = 0
  , ctxAttributionNote = Nothing
  , ctxThinkingSent = True
  }

-- | The role of a message, as the closed ADT.
messageRoleOf :: Message -> MessageRole
messageRoleOf (Message User _)      = RoleUser
messageRoleOf (Message Assistant _) = RoleAssistant

-- | The block kinds of a message, in order (never its text).
messageTags :: Message -> [BlockTag]
messageTags (Message _ blocks) = map tagOf blocks
  where
    tagOf (CbText _)     = TagText
    tagOf (CbThinking _) = TagThinking
    tagOf CbToolUse{}    = TagToolUse
    tagOf CbToolResult{} = TagToolResult
    tagOf CbAttachment{} = TagAttachment

-- | The byte size of a message's content: text and thinking length, a tool
-- result's parts — **counted, never emitted**. (A tool use's input and an
-- attachment's reference carry no text length this module reads.)
messageBytes :: Message -> Int
messageBytes (Message _ blocks) = sum (map blockBytes blocks)
  where
    blockBytes (CbText t) = T.length t
    blockBytes (CbThinking t) = T.length t
    blockBytes (CbToolResult _ parts _) = sum (map partBytes parts)
    blockBytes _ = 0
    partBytes (TrpText t) = T.length t

-- | The kind-table name of a block tag.
kindRowName :: BlockTag -> Text
kindRowName = blockTagText

-- | Which conversation.jsonl lines each entry created, by the writer's own
-- rule (design §3.2): a harness entry's @erConvLen@ is a delta, every other
-- kind's is a cursor that never rewinds. Returns @(message index, creator)@
-- pairs in order.
attributeMessages :: [EntryRecord] -> [(Int, EntryRecord)]
attributeMessages = go 0
  where
    go _ [] = []
    go written (e : es) =
      let n = newLines written e
          out = [ (written + k, e) | k <- [0 .. n - 1] ]
      in out ++ go (written + n) es

    newLines written e
      | erKind e == EKHarness = max 0 (erConvLen e)
      | otherwise = max 0 (erConvLen e - written)

-- | One source's full context analysis.
analyseContext
  :: Text               -- ^ the provider label (for 'imageCostModelFor')
  -> [EntryRecord]      -- ^ the entries
  -> [Message]          -- ^ the decoded conversation
  -> ContextResult
analyseContext providerLabel entries msgs =
  ContextResult
    { ctxMessages = ledger
    , ctxKinds = kindRows envs ledger
    , ctxCalibration = calibration cost providerLabel envs msgs
    , ctxTruncations = truncReplay cost providerLabel envs msgs
    , ctxLoopHealth = loopHealthOf entries
    , ctxAbsentConv = False
    , ctxPreambleCount = length [ () | (e, _) <- envs, erKind e == EKRequest
                                     , erConvLen e == 0 ]
    , ctxUnknownModels = length [ () | (e, env) <- envs, erKind e == EKRequest
                                     , erConvLen e > 0, unknownModel env ]
    , ctxAttributionNote = note
    , ctxThinkingSent = _tokenCost_thinking cost
    }
  where
    envs = effectiveEnvelope defaultEnv entries
    cost = tokenCostFor providerLabel (firstModelText envs)
    ledger = zipWith (mkMsgRow cost) [0 ..] msgs
    attributed = length (attributeMessages entries)
    note = if attributed == length msgs
             then Nothing
             else Just (length msgs - attributed)

defaultEnv :: Envelope
defaultEnv = Envelope (ModelId "") Nothing [] ToolAuto 0

firstModelText :: [(EntryRecord, Envelope)] -> Text
firstModelText envs = case [ m | (_, env) <- envs, let ModelId m = envModel env
                              , not (T.null m) ] of
  (m : _) -> m
  []      -> ""

unknownModel :: Envelope -> Bool
unknownModel env = let ModelId m = envModel env in T.null m

mkMsgRow :: TokenCost -> Int -> Message -> MsgRow
mkMsgRow cost i m = MsgRow
  { mrIndex = i
  , mrRole = messageRoleOf m
  , mrBlocks = messageTags m
  , mrBytes = messageBytes m
  , mrEstTokens = estimateTokenCount cost Nothing [m] []
  }

-- | The block-kind table: one row per tag in the conversation (largest
-- first), plus @system@ and @tool-definitions@ from the first envelope.
kindRows :: [(EntryRecord, Envelope)] -> [MsgRow] -> [KindRow]
kindRows envs ledger =
  sortOn (negate . krEstTokens) convRows <> synthetic
  where
    tags = [minBound .. maxBound] :: [BlockTag]
    convRows =
      [ KindRow (kindRowName t) (Just (sumBytes t)) (sumTokens t) | t <- tags ]
    sumBytes t = sum [ mrBytes r | r <- ledger, t `elem` mrBlocks r ]
    sumTokens t = sum [ mrEstTokens r | r <- ledger, t `elem` mrBlocks r ]
    firstEnv = case [ env | (e, env) <- envs, erKind e == EKRequest ] of
      (env : _) -> Just env
      []        -> Nothing
    synthetic = case firstEnv of
      Nothing -> []
      Just env ->
        [ KindRow "system" Nothing (textTokens (fromMaybe "" (envSystem env)))
        , KindRow "tool-definitions" Nothing (toolTokens (envTools env)) ]
    textTokens t = if T.null t then 0 else max 1 (T.length t `div` 4)
    toolTokens = length

-- | The provider-reported anchor in effect at each entry, derived the same
-- way as the loop's seed: the newest response with a positive input count,
-- reset when a compaction folds the history.
anchorTriples
  :: Text
  -> [(EntryRecord, Envelope)]
  -> [(EntryRecord, Envelope, Maybe ContextAnchor)]
anchorTriples providerLabel = go (ReplayAnchor Nothing Nothing)
  where
    go _ [] = []
    go st ((e, env) : rest) =
      (e, env, _replayAnchor_anchor st)
        : go (step st e env) rest
    step st e env = case erKind e of
      EKCompaction -> ReplayAnchor Nothing
        (cpKeptFrom <$> checkpointFromMeta (erMeta e))
      EKResponse -> case erUsage e of
        Just usage | isMeasurement usage -> ReplayAnchor
          { _replayAnchor_anchor = Just ContextAnchor
              { caTokens   = uInput usage
              , caFrom     = erConvLen e - 1
              , caProvider = providerLabel
              , caModel    = envModel env
              , caSystem   = envSystem env
              , caTools    = envTools env
              , caKeptFrom = _replayAnchor_keptFrom st
              }
          , _replayAnchor_keptFrom = _replayAnchor_keptFrom st
          }
        _ -> st
      _ -> st

data ReplayAnchor = ReplayAnchor
  { _replayAnchor_anchor   :: !(Maybe ContextAnchor)
  , _replayAnchor_keptFrom :: !(Maybe Int)
  }

-- | The truncation replay: 'planRequest' per real request (convLen > 0), in
-- request order (design §3.6). The preamble (@convLen = 0@) is excluded, and
-- the plan is computed over the @convLen@ prefix of the conversation — the
-- messages that were actually in context at that request.
truncReplay :: TokenCost -> Text -> [(EntryRecord, Envelope)] -> [Message] -> [TruncRow]
truncReplay cost providerLabel envs msgs =
  go 1 (anchorTriples providerLabel envs)
  where
    go _ [] = []
    go n ((e, env, mAnchor) : rest)
      | erKind e == EKRequest && erConvLen e > 0 =
          let prefix = take (erConvLen e) msgs
              plan = planRequest cost providerLabel (modelText env)
                       (envSystem env) prefix (envTools env)
                       (envMaxTokens env) mAnchor
              row = TruncRow
                { trRequest = n
                , trConvLen = erConvLen e
                , trEstimate = rpEstimate plan
                , trWindow = rpWindow plan
                , trBudget = rpBudget plan
                , trKept = rpKept plan
                , trDropped = rpDropped plan
                , trTruncated = rpTruncate plan
                }
          in row : go (n + 1) rest
      | otherwise = go n rest

modelText :: Envelope -> Text
modelText env = let ModelId m = envModel env in m

-- | The calibration: the estimate of what was sent against the recorded
-- usage.input (design §3.5). A response is paired with the nearest
-- preceding request only if no other response intervened.
calibration :: TokenCost -> Text -> [(EntryRecord, Envelope)] -> [Message] -> [CalibRow]
calibration cost providerLabel envs msgs =
  map mkRow (pairResponses (anchorTriples providerLabel envs))
  where
    mkRow (n, req, mAnchor, resp) =
      let env = snd req
          prefix = take (erConvLen (fst req)) msgs
          plan = planRequest cost providerLabel (modelText env)
                   (envSystem env) prefix (envTools env)
                   (envMaxTokens env) mAnchor
          recorded = maybe 0 uInput (erUsage (fst resp))
          estSent = estimateTokenCount cost (envSystem env) (rpSend plan)
                      (envTools env)
          ratio = if recorded <= 0 then 0 else fromIntegral estSent / fromIntegral recorded
      in CalibRow
           { crRequest = n
           , crEstimate = estSent
           , crFull = rpEstimate plan
           , crRecorded = recorded
           , crTruncated = rpTruncate plan
           , crRatio = ratio
           , crAnchored = rpAnchored plan
           }

-- | Pair each response with the nearest preceding request, only if no other
-- response intervened (design §3.5).
pairResponses
  :: [(EntryRecord, Envelope, Maybe ContextAnchor)]
  -> [(Int, (EntryRecord, Envelope), Maybe ContextAnchor, (EntryRecord, Envelope))]
pairResponses = go 1 Nothing []
  where
    go _ _ acc [] = reverse acc
    go n mPending acc ((e, env, mAnchor) : rest)
      | erKind e == EKRequest && erConvLen e > 0 =
          go (n + 1) (Just (n, (e, env), mAnchor)) acc rest
      | erKind e == EKResponse =
          case mPending of
            Just (n', req, anchor) ->
              let acc' = case erUsage e of
                           Just _  -> (n', req, anchor, (e, env)) : acc
                           Nothing -> acc
              in go n Nothing acc' rest
            Nothing -> go n Nothing acc rest
      | otherwise = go n mPending acc rest

-- | §11 loop health (design §3.7).
loopHealthOf :: [EntryRecord] -> LoopHealth
loopHealthOf entries = LoopHealth
  { lhMaxTurns = maxTurns
  , lhRepeats = repeats
  , lhRepeatExtra = sum [ redundant | (_, _, redundant) <- repeats ]
  , lhFailedByOp = failed
  , lhCapValue = capValue
  }
  where
    -- the turn cap: the number of requests in a capped turn (between its
    -- turn-start and the max_turns response). Nothing when no turn capped.
    capValue = case [ requestsInCappedTurn i | (i, e) <- zip [0 ..] entries
                                            , erKind e == EKResponse
                                            , outcomeIs e == Just "max_turns" ] of
      (n : _) -> Just n
      []      -> Nothing
    requestsInCappedTurn i =
      let before = reverse (take i entries)
          fromStart = takeWhile (not . isTurnStart) before
          turnStart = take 1 (dropWhile (not . isTurnStart) before)
      in length [ () | e <- turnStart <> reverse fromStart, erKind e == EKRequest ]
    isTurnStart e = erKind e == EKRequest && erJust (erEnvelope e)
    erJust (Just _) = True
    erJust Nothing = False
    maxTurns = [ erConvLen e | e <- entries, erKind e == EKResponse
                             , outcomeIs e == Just "max_turns" ]
    invocations = [ (op, input) | e <- entries, erKind e == EKHarness
                                , not (isResultEntry e)
                                , justOp <- [opNameOf e], Just op <- [justOp]
                                , justInput <- [inputOf e], Just input <- [justInput] ]
    byOp :: Map Text [Text]
    byOp = Map.fromListWith (<>)
      [ (op, [canonicalKey (OpName op) input]) | (op, input) <- invocations ]
    repeats = sortOn (\(_, n, _) -> negate n)
      [ (op, length keys, length keys - Set.size (Set.fromList keys))
      | (op, keys) <- Map.toList byOp ]
    failed = Map.toList (Map.fromListWith (+)
      [ (op, 1 :: Int) | e <- entries, erKind e == EKHarness
                       , hasFailure e
                       , justOp <- [opNameOf e], Just op <- [justOp] ])

outcomeIs :: EntryRecord -> Maybe Text
outcomeIs e = case Map.lookup "outcome" (erMeta e) of
  Just (String o) -> Just o
  _               -> Nothing

opNameOf :: EntryRecord -> Maybe Text
opNameOf e = case Map.lookup "op" (erMeta e) of
  Just (Object o) -> case KeyMap.lookup (Key.fromText "name") o of
    Just (String nm) -> Just nm
    _                -> Nothing
  _ -> Nothing

-- | The input of an *invocation* entry: those carrying an @input@ and no
-- @result@ (a result entry is the secondary half and adds nothing).
inputOf :: EntryRecord -> Maybe Value
inputOf e = case Map.lookup "input" (erMeta e) of
  Just v | not (isResultEntry e) -> Just v
  _ -> Nothing

isResultEntry :: EntryRecord -> Bool
isResultEntry e = Map.member "result" (erMeta e)

hasFailure :: EntryRecord -> Bool
hasFailure e = Map.member "error" (erMeta e) || Map.member "timeout_s" (erMeta e)
