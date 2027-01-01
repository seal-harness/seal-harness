{-# LANGUAGE OverloadedStrings #-}
-- | Pure context-window accounting: token estimation, image cost, and the
-- context-usage warning. No IO and no 'AgentEnv' dependency, so the functions
-- can be tested independently.
module Seal.Agent.ContextUsage
  ( estimateTokenCount
  , ImageCostModel (..)
  , imageCostModelFor
  , imageTokenEstimate
  , legacyImageTokens
  , TokenCost (..)
  , tokenCostFor
  , thinkingOnWireFor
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

-- | What a provider's request encoder charges our content in tokens: how an
-- image is counted, and whether 'CbThinking' reaches the wire at all.
data TokenCost = TokenCost
  { _tokenCost_image    :: !ImageCostModel
  , _tokenCost_thinking :: !Bool
  } deriving stock (Eq, Show)

-- | Whether a provider label's encoder sends 'CbThinking' blocks on replay.
-- A label table of literals because this module is io-free and must not pull
-- in 'Seal.Providers.Registry'; an unknown label (a named instance) defaults
-- to counted — over-estimating rather than under-estimating.
thinkingOnWireFor :: Text -> Bool
thinkingOnWireFor label = case T.toLower label of
  "anthropic"         -> True
  "ollama"            -> True
  "ollama-cloud"      -> False
  "openrouter"        -> False
  "openai"            -> False
  "openai-compatible" -> False
  _                   -> True

-- | The token cost for a provider label and model id.
tokenCostFor :: Text -> Text -> TokenCost
tokenCostFor provider model =
  TokenCost (imageCostModelFor provider model) (thinkingOnWireFor provider)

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
estimateTokenCount :: TokenCost -> Maybe Text -> [Message] -> [ToolDefinition] -> Int
estimateTokenCount cost mSystem msgs tools =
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
    blockTokens' (CbThinking t) =
      if _tokenCost_thinking cost then textTokens t else 0
    blockTokens' (CbToolUse _ _ v) =
      let bs = A.encode v
          charLen = BL.length bs
      in if charLen == 0 then 0 else max 1 (fromIntegral charLen `div` 4)
    blockTokens' (CbToolResult _ parts _) =
      sum (map partTokens' parts)
    -- An image costs by its size; a file is only its note.
    blockTokens' (CbAttachment ref d) = case attachmentPart ref d of
      PartImage _ _ -> imageTokenEstimate (_tokenCost_image cost) (_attachmentRef_pixels ref)
      PartText t -> textTokens t
    partTokens' (TrpText t) = textTokens t
