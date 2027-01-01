{-# LANGUAGE OverloadedStrings #-}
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

data ImageCostModel
  = ImageCostAnthropic
  | ImageCostOpenAI
  | ImageCostUnknown
  deriving stock (Eq, Show)

imageCostModelFor :: Text -> Text -> ImageCostModel
imageCostModelFor provider model
  | T.toLower provider == "anthropic" || "claude" `T.isInfixOf` m = ImageCostAnthropic
  | "openai/" `T.isPrefixOf` m || "gpt-" `T.isInfixOf` m
    || any (`T.isPrefixOf` bare) ["o1", "o3", "o4"] = ImageCostOpenAI
  | otherwise = ImageCostUnknown
  where
    m = T.toLower model
    bare = T.takeWhileEnd (/= '/') m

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

tokenCostFor :: Text -> Text -> TokenCost
tokenCostFor provider model =
  TokenCost (imageCostModelFor provider model) (thinkingOnWireFor provider)

legacyImageTokens :: Int
legacyImageTokens = 1600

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

data ContextOccupancy = ContextOccupancy
  { _contextOccupancy_used   :: !Int
  , _contextOccupancy_window :: !Int
  } deriving stock (Eq, Show)

data ContextWarning = ContextWarning
  { _contextWarning_percent :: !Int
  , _contextWarning_used    :: !Int
  , _contextWarning_window  :: !Int
  } deriving stock (Eq, Show)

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
          percent = min 100 ((2 * used * 100 + window) `div` (2 * window))

renderContextWarning :: ContextWarning -> Text
renderContextWarning (ContextWarning percent used window) =
  "This session is at " <> tshow percent <> "% of the model's context window ("
    <> compactCount used <> " of " <> compactCount window
    <> "). Older messages may start being dropped. Start a new session when you \
       \can."

compactCount :: Int -> Text
compactCount n
  | n < 1000 = tshow n
  | otherwise = go (fromIntegral n / 1000 :: Double) ("k" :: Text) ["M", "B"]
  where
    go :: Double -> Text -> [Text] -> Text
    go shown unit units = case units of
      (next : rest) | tenths shown >= 10000 -> go (fromIntegral (tenths shown) / 10000) next rest
      _                                     -> trim shown <> unit
    tenths :: Double -> Integer
    tenths x = round (x * 10)
    trim :: Double -> Text
    trim x
      | tenths x `mod` 10 == 0 = tshow (tenths x `div` 10)
      | otherwise = T.pack (show (fromIntegral (tenths x) / 10 :: Double))

estimateTokenCount :: TokenCost -> Maybe Text -> [Message] -> [ToolDefinition] -> Int
estimateTokenCount cost mSystem msgs tools =
  systemTokens + toolTokens + messageTokens
  where
    systemTokens = maybe 0 textTokens mSystem
    toolTokens = sum (map toolTokens' tools)
    messageTokens = sum (map messageTokens' msgs)
    textTokens t = if T.null t then 0 else max 1 (T.length t `div` 4)
    toolTokens' td =
      let bs = A.encode td
          charLen = BL.length bs
      in if charLen == 0 then 0 else max 1 (fromIntegral charLen `div` 4)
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
    blockTokens' (CbAttachment ref d) = case attachmentPart ref d of
      PartImage _ _ -> imageTokenEstimate (_tokenCost_image cost) (_attachmentRef_pixels ref)
      PartText t -> textTokens t
    partTokens' (TrpText t) = textTokens t
