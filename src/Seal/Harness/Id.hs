module Seal.Harness.Id
  ( HarnessId (..)
  , newHarnessId
  , parseHarnessId
  , harnessIdToText
  , isValidHarnessIdText
  ) where

import Data.Bits ((.&.), (.|.), complement)
import Data.Text qualified as T
import Data.UUID.Types qualified as U
import Data.Word (Word64)
import System.Random (randomIO)

import Seal.Gateway.Types.HarnessId

newHarnessId :: IO HarnessId
newHarnessId = do
  w1 <- randomIO
  w2 <- randomIO
  let v1 = (w1 .&. complement 0x0000F000) .|. (0x4000 :: Word64)
      v2 = (w2 .|. 0x8000000000000000) .&. complement 0x4000000000000000
  pure (HarnessId (T.pack (U.toString (U.fromWords64 v1 v2))))
