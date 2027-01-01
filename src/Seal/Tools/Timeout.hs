{-# LANGUAGE OverloadedStrings #-}
module Seal.Tools.Timeout
  ( Microseconds (..)
  , ToolTimeoutConfig (..)
  , ToolError (..)
  , defaultToolTimeoutConfig
  , extractPerCallTimeout
  , computeRetryDelay
  , shouldRetry
  , errorClass
  , renderToolError
  ) where

import Data.Aeson (Value)
import Data.Aeson qualified as A
import Data.Aeson.Types (parseMaybe)
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Core.Types (OpName (..))

newtype Microseconds = Microseconds
  { unMicroseconds :: Int
  } deriving stock (Eq, Ord, Show)

data ToolTimeoutConfig = ToolTimeoutConfig
  { ttcDefaultSeconds  :: !Int
  , ttcMaxSeconds      :: !Int
  , ttcRetryMax        :: !Int
  , ttcRetryBaseMicros :: !Int
  , ttcRetryFactor     :: !Double
  , ttcKillGraceMicros :: !Int
  , ttcMaxOutputBytes  :: !Int
  , ttcAbortPollMicros :: !Int
  } deriving stock (Eq, Show)

defaultToolTimeoutConfig :: ToolTimeoutConfig
defaultToolTimeoutConfig = ToolTimeoutConfig
  { ttcDefaultSeconds  = 120
  , ttcMaxSeconds      = 600
  , ttcRetryMax        = 3
  , ttcRetryBaseMicros = 2_000_000
  , ttcRetryFactor     = 2.0
  , ttcKillGraceMicros = 5_000_000
  , ttcMaxOutputBytes  = 50_000
  , ttcAbortPollMicros = 100_000
  }

data ToolError
  = ToolTimeout Int
  | ToolAborted
  | ToolIOError Text
  | ToolRetriesExhausted ToolError
  deriving stock (Eq, Show)

extractPerCallTimeout :: Value -> ToolTimeoutConfig -> Microseconds
extractPerCallTimeout input cfg =
  case parseMaybe (A.withObject "input" (A..: "timeout")) input of
    Nothing -> defaultMicros
    Just v -> case A.fromJSON @Int v of
      A.Error _ -> defaultMicros
      A.Success n
        | n <= 0    -> defaultMicros
        | n > maxS  -> maxMicros
        | otherwise -> Microseconds (n * 1_000_000)
  where
    maxS = ttcMaxSeconds cfg
    defaultMicros = Microseconds (ttcDefaultSeconds cfg * 1_000_000)
    maxMicros = Microseconds (maxS * 1_000_000)

computeRetryDelay :: ToolTimeoutConfig -> Int -> Microseconds
computeRetryDelay cfg attempt =
  let base = fromIntegral (ttcRetryBaseMicros cfg) :: Double
      factor = ttcRetryFactor cfg
      raw = base * factor ^ attempt
      clamped = if raw > fromIntegral (maxBound :: Int)
                then maxBound
                else round raw
  in Microseconds clamped

-- | Whether to retry on a given 'ToolError'. Retry only on transient
-- failures (timeout, IO error). Do NOT retry on abort (user cancelled —
-- respect immediately) or on retries-exhausted (already exhausted).
shouldRetry :: ToolError -> Bool
shouldRetry (ToolTimeout _)        = True
shouldRetry (ToolIOError _)         = True
shouldRetry ToolAborted             = False
shouldRetry (ToolRetriesExhausted _) = False

errorClass :: ToolError -> Text
errorClass (ToolTimeout _)          = "timeout"
errorClass ToolAborted              = "aborted"
errorClass (ToolIOError _)          = "io"
errorClass (ToolRetriesExhausted _) = "retries_exhausted"

renderToolError :: OpName -> ToolError -> Text
renderToolError (OpName name) = \case
  ToolTimeout s ->
    name <> " timed out after " <> T.pack (show s) <> "s. If this command is expected to take longer, retry with a larger timeout value."
  ToolAborted ->
    name <> " was aborted by the user."
  ToolIOError msg ->
    name <> " failed with an IO error: " <> msg
  ToolRetriesExhausted innerErr ->
    name <> " failed after " <> T.pack (show (ttcRetryMax defaultToolTimeoutConfig)) <> " retries (last error: " <> innerRender innerErr <> ")."
  where
    innerRender (ToolTimeout s)    = "timed out after " <> T.pack (show s) <> "s"
    innerRender (ToolIOError m)    = "IO error: " <> m
    innerRender ToolAborted        = "aborted"
    innerRender (ToolRetriesExhausted _) = "retries exhausted"