module Seal.Types.Env
  ( Env(..)
  , mkEnv
  ) where

import Control.Lens
import Data.Text (Text)

import Seal.Logging.Logger (SealLogger)
import Seal.Types.Config

data Env = Env
  { envLogLevel :: !Text
  , envLogger :: !SealLogger
  }

mkEnv :: SealLogger -> Config -> IO Env
mkEnv logger cfg = pure Env
  { envLogLevel = view config_logLevel cfg
  , envLogger = logger
  }
