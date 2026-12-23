{-# LANGUAGE OverloadedStrings #-}
-- | Pure context window management: token estimation and message truncation.
--
-- The agent loop ('Seal.Agent.Loop') calls these functions before building a
-- 'CompletionRequest' to ensure the conversation fits within the model's
-- context window. All functions are pure — no IO, no 'AgentEnv' dependency —
-- so they can be tested independently.
module Seal.Agent.ContextTruncation
  ( estimateTokenCount
  , RequestPlan (..)
  , planRequest
  , ImageCostModel (..)
  , imageCostModelFor
  , imageTokenEstimate
  , legacyImageTokens
  , truncateMessages
  , aggressiveTruncate
  , TruncationConfig (..)
  , defaultTruncationConfig
  , aggressiveKeepCount
  , truncationNotice
  , ContextOccupancy (..)
  , ContextWarning (..)
  , contextWarning
  , renderContextWarning
  , compactCount
  ) where

import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Attachment (AttachmentRef (..), ImageSize (..))
import Seal.Providers.Class
import Seal.Providers.ContextWindow (modelContextWindow)
import Seal.Agent.Injection (Injection (..), injectionMarker)

-- | Configuration for the truncation strategy.
data TruncationConfig = TruncationConfig
  { tcKeepRecent :: Int
    -- ^ The number of most-recent messages to always preserve (the "active
    -- context window"). Default: 20.
  , tcMinKeep :: Int
    -- ^ The minimum number of messages to keep, even if they exceed the
    -- budget. Prevents pathological cases where even the last few messages
    -- are too large. Default: 2.
  , tcImageCost :: ImageCostModel
    -- ^ How the model in use counts an image. Default: 'ImageCostUnknown'.
  }

-- | Default truncation config: keep 20 recent messages, minimum 2.
defaultTruncationConfig :: TruncationConfig
defaultTruncationConfig = TruncationConfig
  { tcKeepRecent = 20
  , tcMinKeep = 2
  , tcImageCost = ImageCostUnknown
  }

-- | How a provider's model counts an attached image in its context.
data ImageCostModel
  = ImageCostAnthropic
  | ImageCostOpenAI
  | ImageCostUnknown
    -- ^ the larger of the two estimates, so trimming does not undercount
  deriving stock (Eq, Show)

-- | The cost model for a provider label and model id. Claude models (also
-- through a router, e.g. @anthropic/claude-...@) count like Anthropic; GPT
-- and o-series models like OpenAI; anything else is unknown.
imageCostModelFor :: Text -> Text -> ImageCostModel
imageCostModelFor provider model
  | T.toLower provider == "anthropic" || "claude" `T.isInfixOf` m = ImageCostAnthropic
  | "openai/" `T.isPrefixOf` m || "gpt-" `T.isInfixOf` m
    || any (`T.isPrefixOf` bare) ["o1", "o3", "o4"] = ImageCostOpenAI
  | otherwise = ImageCostUnknown
  where
    m = T.toLower model
    bare = T.takeWhileEnd (/= '/') m

-- | The fixed cost counted for an image whose size is not known (a
-- reference recorded before sizes were kept).
legacyImageTokens :: Int
legacyImageTokens = 1600

-- | Estimated tokens for one image. These are estimates from each
-- provider's published sizing rules as understood here, not exact counts:
--
-- * Anthropic: the image is scaled down to at most 1568 px on its long side,
--   then costs about width × height / 750 tokens, capped near 1600.
-- * OpenAI (high detail): fit within 2048 × 2048, scale the short side down
--   to 768 px, then 170 tokens per 512 px tile plus 85.
-- * Unknown: the larger of the two.
imageTokenEstimate :: ImageCostModel -> Maybe ImageSize -> Int
imageTokenEstimate _ Nothing = legacyImageTokens
imageTokenEstimate costModel (Just (ImageSize w0 h0)) = case costModel of
  ImageCostAnthropic -> anthropic
  ImageCostOpenAI -> openai
  ImageCostUnknown -> max anthropic openai
  where
    w = max 1 w0
    h = max 1 h0
    scaled :: Double -> (Double, Double) -> (Double, Double)
    scaled f (a, b) = if f < 1 then (a * f, b * f) else (a, b)
    dims = (fromIntegral w, fromIntegral h) :: (Double, Double)
    anthropic =
      let (aw, ah) = scaled (1568 / uncurry max dims) dims
      in max 1 (min legacyImageTokens (ceiling (aw * ah / 750)))
    openai =
      let fitted = scaled (2048 / uncurry max dims) dims
          (ow, oh) = scaled (768 / uncurry min fitted) fitted
          tiles = (ceiling (ow / 512) :: Int) * ceiling (oh / 512)
      in 85 + 170 * tiles

-- | The number of messages to keep in aggressive truncation mode (used
-- for prompt-too-long error recovery).
aggressiveKeepCount :: Int
aggressiveKeepCount = 5

-- | The synthetic message inserted when older context is truncated, so the
-- model knows history is missing. Uses 'User' role because the provider-
-- agnostic 'Message' type has no @System@ role (system prompt is a separate
-- 'crSystem' field).
truncationNotice :: Text
truncationNotice = injectionMarker InTruncationNotice

tshow :: Show a => a -> Text
tshow = T.pack . show

-- | What one turn's context use came to. The two figures travel together so a
-- caller cannot transpose them: both are 'Int's, and @-Wall@ cannot see a swap
-- between two same-typed positional arguments.
data ContextOccupancy = ContextOccupancy
  { _contextOccupancy_used   :: !Int
  , _contextOccupancy_window :: !Int
  } deriving stock (Eq, Show)

-- | A context-use figure worth telling the person about.
data ContextWarning = ContextWarning
  { _contextWarning_percent :: !Int
    -- ^ 0 to 100: rounded half up, and clamped (a response can take the
    -- measurement above the window).
  , _contextWarning_used    :: !Int
  , _contextWarning_window  :: !Int
  } deriving stock (Eq, Show)

-- | The warning for a turn that just ended, or 'Nothing' when none is due.
-- 'Nothing' for a threshold outside 1..100, an unknown window (0 or less —
-- there is no percentage to warn about), or a turn whose usage was never
-- measured.
--
-- The percentage is rounded the way the web status bar rounds it
-- (@Math.round@ in @frontend/src/core/sessions/model.ts@): half up, not
-- truncated. Flooring would show 80% here and 81% in the status bar at
-- @161000/200000@, and at a threshold of 81 the bar would say 81% while no
-- warning arrived.
contextWarning :: Int -> Maybe ContextOccupancy -> Maybe ContextWarning
contextWarning threshold mOcc
  | threshold < 1 || threshold > 100 = Nothing
  | otherwise = case mOcc of
      Nothing -> Nothing
      Just (ContextOccupancy used window)
        | window <= 0 -> Nothing
        | used < 0    -> Nothing
        | percent >= threshold -> Just (ContextWarning percent used window)
        | otherwise -> Nothing
        where
          -- Exact half-up for any window, odd or even: the doubled form
          -- avoids the off-by-one an odd @window `div` 2@ would introduce on
          -- an exact tie. Clamped, because @used@ can exceed @window@ (a long
          -- output after a nearly-full input).
          percent = min 100 ((2 * used * 100 + window) `div` (2 * window))

-- | The sentence every surface shows: identical on the web transcript, Signal
-- and Telegram. One line, no markdown — the chat platforms show it raw.
--
-- The figure is produced here, on the server, from three 'Int's, so a model
-- key, a file path or a prompt fragment cannot reach the text: the type has
-- nowhere to put one.
renderContextWarning :: ContextWarning -> Text
renderContextWarning (ContextWarning percent used window) =
  "This session is at " <> tshow percent <> "% of the model's context window ("
    <> compactCount used <> " of " <> compactCount window
    <> "). Older messages may start being dropped. Start a new session when you \
       \can."

-- | A token count in the form the status bar shows it: no unit below 1000, then
-- one decimal below 1000 of a unit, then no decimal, promoting @k@ → @M@ → @B@.
-- Mirrors @compactCount@ in @frontend/src/core/sessions/model.ts@.
compactCount :: Int -> Text
compactCount n
  | n < 1000 = tshow n
  | otherwise = go (fromIntegral n / 1000 :: Double) ("k" :: Text) ["M", "B"]
  where
    go :: Double -> Text -> [Text] -> Text
    go shown unit units = case units of
      (next : rest) | tenths shown >= 10000 -> go (fromIntegral (tenths shown) / 10000) next rest
      _                                     -> trim shown <> unit
    -- The status bar's @Math.round(n / 100) / 10@: one decimal place, kept in
    -- tenths so the comparisons stay integral.
    tenths :: Double -> Integer
    tenths x = round (x * 10)
    trim :: Double -> Text
    trim x
      | tenths x `mod` 10 == 0 = tshow (tenths x `div` 10)
      | otherwise = T.pack (show (fromIntegral (tenths x) / 10 :: Double))

-- | Estimate the token count for a completion request's components: system
-- prompt + tool definitions + messages. Uses the chars/4 approximation
-- (the standard rough estimate; a proper tokenizer is out of scope for MVP);
-- images count by 'imageTokenEstimate'.
estimateTokenCount :: ImageCostModel -> Maybe Text -> [Message] -> [ToolDefinition] -> Int
estimateTokenCount imageCost mSystem msgs tools =
  systemTokens + toolTokens + messageTokens
  where
    systemTokens = maybe 0 textTokens mSystem
    toolTokens = sum (map toolTokens' tools)
    messageTokens = sum (map messageTokens' msgs)
    -- chars / 4, minimum 1 for non-empty text
    textTokens t = if T.null t then 0 else max 1 (T.length t `div` 4)
    -- Estimate tool tokens from JSON encoding (tool definitions are already
    -- ToJSON; their wire size is what the provider sees).
    toolTokens' td =
      let bs = A.encode td
          charLen = BL.length bs
      in if charLen == 0 then 0 else max 1 (fromIntegral charLen `div` 4)
    -- Sum the text/thinking/tool content of a message.
    messageTokens' (Message _ blocks) =
      sum (map blockTokens' blocks)
    blockTokens' (CbText t) = textTokens t
    blockTokens' (CbThinking t) = textTokens t
    blockTokens' (CbToolUse _ _ v) =
      let bs = A.encode v
          charLen = BL.length bs
      in if charLen == 0 then 0 else max 1 (fromIntegral charLen `div` 4)
    blockTokens' (CbToolResult _ parts _) =
      sum (map partTokens' parts)
    -- An image costs by its size; a file is only its note.
    blockTokens' (CbAttachment ref d) = case attachmentPart ref d of
      PartImage _ _ -> imageTokenEstimate imageCost (_attachmentRef_pixels ref)
      PartText t -> textTokens t
    partTokens' (TrpText t) = textTokens t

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
  , rpEstimate   :: !Int            -- ^ estimateTokenCount over system+tools+messages
  , rpMaxTokens  :: !Int            -- ^ the output cap asked for
  , rpBudget     :: !(Maybe Int)    -- ^ window - cap - system - tools; Nothing when window = 0
  , rpTruncate   :: !Bool           -- ^ needsTruncation
  , rpKept       :: !Int            -- ^ length of rpSend (pre-closeOpenToolCalls, notice included)
  , rpTotal      :: !Int            -- ^ length of the messages passed in
  , rpDropped    :: !Int            -- ^ messages dropped (0 unless the notice was inserted)
  , rpSend       :: ![Message]      -- ^ what the loop sends (truncated when rpTruncate)
  } deriving stock (Eq, Show)

-- | The context-window decision for one completion request: whether the
-- messages must be truncated to fit, what to send, and the figures that
-- decision rested on. The loop and the analysis both call this — the
-- analysis never re-implements the estimate or the truncation, so the
-- numbers cannot drift as the loop's arithmetic changes.
planRequest
  :: ImageCostModel -> Text -> Maybe Text -> [Message] -> [ToolDefinition]
  -> Int -> RequestPlan
planRequest imageCost modelText mSystem msgs tools maxTokens = RequestPlan
  { rpModel     = modelText
  , rpWindow    = contextWindow
  , rpImageCost = imageCost
  , rpEstimate  = totalEstimate
  , rpMaxTokens = maxTokens
  , rpBudget    = budget
  , rpTruncate  = needsTruncation
  , rpKept      = length sendMsgs
  , rpTotal     = length msgs
  -- Detect the notice BY VALUE: a length comparison misfires when the list
  -- shrinks below its own length (notice : tcMinKeep = 3 for an 8-message
  -- list reads as "not longer", so dropped would print 0).
  , rpDropped   = case sendMsgs of
                    (m : _) | m == truncationNoticeMsg -> length msgs - (length sendMsgs - 1)
                    _ -> 0
  , rpSend      = sendMsgs
  }
  where
    contextWindow  = modelContextWindow modelText
    totalEstimate  = estimateTokenCount imageCost mSystem msgs tools
    -- Nothing when the window is unknown: truncation cannot fire, and a
    -- computed "budget" would be a large negative number.
    budget
      | contextWindow <= 0 = Nothing
      | otherwise = Just (contextWindow - maxTokens
                             - estimateTokenCount imageCost mSystem [] tools)
    needsTruncation = contextWindow > 0
      && totalEstimate > contextWindow - maxTokens
    sendMsgs = if needsTruncation
                 then truncateMessages defaultTruncationConfig { tcImageCost = imageCost }
                        (contextWindow - maxTokens
                           - estimateTokenCount imageCost mSystem [] tools)
                        msgs
                 else msgs

-- | Truncate the message list to fit within the given token budget (for
-- the message portion only — system and tools are accounted for separately
-- by the caller). When messages fit, they are returned unchanged. When they
-- don't, the oldest messages are dropped from the middle, a synthetic
-- truncation notice is inserted, and the most recent messages are preserved.
-- The last tool-use + tool-result pair is never split (if the tool-result
-- is kept, the preceding tool-use is also kept).
truncateMessages :: TruncationConfig -> Int -> [Message] -> [Message]
truncateMessages cfg budget msgs
  | currentTokens <= budget = msgs
  | otherwise = truncated
  where
    currentTokens = estimateTokenCount (tcImageCost cfg) Nothing msgs []
    -- Take the last tcKeepRecent messages, but ensure we don't split a
    -- tool-use/tool-result pair. If the first kept message is a tool-result
    -- (User with CbToolResult), include the preceding message too.
    keepN = tcKeepRecent cfg
    rawKept = takeEnd keepN msgs
    kept = alignToolPair (dropEnd keepN msgs) rawKept
    -- Check if the kept messages fit; if not, progressively drop from front
    keptTokens = estimateTokenCount (tcImageCost cfg) Nothing kept []
    finalKept = if keptTokens <= budget
                  then kept
                  else shrinkToFit (tcImageCost cfg) budget (tcMinKeep cfg) kept
    -- Insert the truncation notice before the kept messages
    truncated = truncationNoticeMsg : finalKept

-- | Aggressively truncate: keep only the last 'aggressiveKeepCount' messages.
-- Used for prompt-too-long error recovery, where we need to shrink the
-- context as much as possible in one shot. No truncation notice is inserted
-- (the caller handles messaging).
aggressiveTruncate :: [Message] -> [Message]
aggressiveTruncate msgs
  | length msgs <= aggressiveKeepCount = msgs
  | otherwise = alignToolPair dropped (takeEnd aggressiveKeepCount msgs)
  where
    dropped = dropEnd aggressiveKeepCount msgs

-- | If the first message in @kept@ is a tool-result (User role with
-- CbToolResult blocks), include the preceding message from @dropped@ (the
-- Assistant message with the matching tool-use). This prevents splitting a
-- tool-use/tool-result pair across the truncation boundary.
alignToolPair :: [Message] -> [Message] -> [Message]
alignToolPair dropped kept =
  case kept of
    (m : _) | isToolResult m ->
      case takeEnd 1 dropped of
        (prev : _) | isToolUse prev -> prev : kept
        _ -> kept
    _ -> kept

-- | Shrink the message list from the front until it fits within the budget,
-- but never below minKeep messages.
shrinkToFit :: ImageCostModel -> Int -> Int -> [Message] -> [Message]
shrinkToFit imageCost budget minKeep = go
  where
    go ms
      | length ms <= minKeep = ms
      | estimateTokenCount imageCost Nothing ms [] <= budget = ms
      | otherwise = go (dropOne ms)

-- | Drop one message from the front. If the dropped message was a tool-use
-- whose matching tool-result is the next message, drop both to avoid
-- leaving an orphaned tool-result.
dropOne :: [Message] -> [Message]
dropOne [] = []
dropOne (m : rest)
  | isToolUse m = case rest of
      (m2 : _) | isToolResult m2 -> drop 1 rest
      _ -> rest
  | otherwise = rest

-- | The truncation notice as a 'Message' (User role).
truncationNoticeMsg :: Message
truncationNoticeMsg = textMsg User truncationNotice

-- | Check if a message is a tool-result (User role with CbToolResult blocks).
isToolResult :: Message -> Bool
isToolResult (Message User blocks) = any isResultBlock blocks
  where isResultBlock CbToolResult{} = True
        isResultBlock _ = False
isToolResult _ = False

-- | Check if a message is a tool-use (Assistant role with CbToolUse blocks).
isToolUse :: Message -> Bool
isToolUse (Message Assistant blocks) = any isUseBlock blocks
  where isUseBlock CbToolUse{} = True
        isUseBlock _ = False
isToolUse _ = False

-- | Take the last @n@ elements of a list.
takeEnd :: Int -> [a] -> [a]
takeEnd n xs = drop (max 0 (length xs - n)) xs

-- | Drop the last @n@ elements of a list.
dropEnd :: Int -> [a] -> [a]
dropEnd n xs = take (max 0 (length xs - n)) xs
