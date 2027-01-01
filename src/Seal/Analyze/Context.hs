{-# LANGUAGE OverloadedStrings #-}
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

data MsgRow = MsgRow
  { mrIndex     :: !Int
  , mrRole      :: !MessageRole
  , mrBlocks    :: ![BlockTag]
  , mrBytes     :: !Int
  , mrEstTokens :: !Int
  } deriving stock (Eq, Show)

data KindRow = KindRow
  { krName      :: !Text
  , krBytes     :: !(Maybe Int)
  , krEstTokens :: !Int
  } deriving stock (Eq, Show)

data CalibRow = CalibRow
  { crRequest   :: !Int
  , crEstimate  :: !Int
  , crFull      :: !Int
  , crRecorded  :: !Int
  , crTruncated :: !Bool
  , crRatio     :: !Double
  , crAnchored  :: !Bool
  } deriving stock (Eq, Show)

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

data LoopHealth = LoopHealth
  { lhMaxTurns    :: ![Int]
  , lhRepeats     :: ![(Text, Int, Int)]
  , lhRepeatExtra :: !Int
  , lhFailedByOp  :: ![(Text, Int)]
  , lhCapValue    :: !(Maybe Int)
  } deriving stock (Eq, Show)

emptyLoopHealth :: LoopHealth
emptyLoopHealth = LoopHealth
  { lhMaxTurns = []
  , lhRepeats = []
  , lhRepeatExtra = 0
  , lhFailedByOp = []
  , lhCapValue = Nothing
  }

data ContextResult = ContextResult
  { ctxMessages        :: ![MsgRow]
  , ctxKinds           :: ![KindRow]
  , ctxCalibration     :: ![CalibRow]
  , ctxTruncations     :: ![TruncRow]
  , ctxLoopHealth      :: !LoopHealth
  , ctxAbsentConv      :: !Bool
  , ctxPreambleCount   :: !Int
  , ctxUnknownModels   :: !Int
  , ctxAttributionNote :: !(Maybe Int)
  , ctxThinkingSent    :: !Bool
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

messageRoleOf :: Message -> MessageRole
messageRoleOf (Message User _)      = RoleUser
messageRoleOf (Message Assistant _) = RoleAssistant

messageTags :: Message -> [BlockTag]
messageTags (Message _ blocks) = map tagOf blocks
  where
    tagOf (CbText _)     = TagText
    tagOf (CbThinking _) = TagThinking
    tagOf CbToolUse{}    = TagToolUse
    tagOf CbToolResult{} = TagToolResult
    tagOf CbAttachment{} = TagAttachment

messageBytes :: Message -> Int
messageBytes (Message _ blocks) = sum (map blockBytes blocks)
  where
    blockBytes (CbText t) = T.length t
    blockBytes (CbThinking t) = T.length t
    blockBytes (CbToolResult _ parts _) = sum (map partBytes parts)
    blockBytes _ = 0
    partBytes (TrpText t) = T.length t

kindRowName :: BlockTag -> Text
kindRowName = blockTagText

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

analyseContext
  :: Text
  -> [EntryRecord]
  -> [Message]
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

loopHealthOf :: [EntryRecord] -> LoopHealth
loopHealthOf entries = LoopHealth
  { lhMaxTurns = maxTurns
  , lhRepeats = repeats
  , lhRepeatExtra = sum [ redundant | (_, _, redundant) <- repeats ]
  , lhFailedByOp = failed
  , lhCapValue = capValue
  }
  where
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

inputOf :: EntryRecord -> Maybe Value
inputOf e = case Map.lookup "input" (erMeta e) of
  Just v | not (isResultEntry e) -> Just v
  _ -> Nothing

isResultEntry :: EntryRecord -> Bool
isResultEntry e = Map.member "result" (erMeta e)

hasFailure :: EntryRecord -> Bool
hasFailure e = Map.member "error" (erMeta e) || Map.member "timeout_s" (erMeta e)
