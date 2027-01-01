module Seal.TestHelpers.FreePort
  ( withFreePort
  ) where

import System.Random (randomRIO)

withFreePort :: (Int -> IO a) -> IO a
withFreePort action = do
  port <- randomRIO (49152, 65535)
  action port