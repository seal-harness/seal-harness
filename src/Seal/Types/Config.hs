{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TemplateHaskell #-}
module Seal.Types.Config
  ( Config(..)
  , defaultConfig
  , pConfig
  , config_command, config_logLevel
  ) where

import Data.Text (Text)

import Configuration.Utils
import Control.Lens hiding ((.=))

import Seal.Types.Command

data Config = Config
  { _config_command :: !Command
  , _config_logLevel :: !Text
  } deriving (Eq, Show)

makeLenses ''Config

defaultConfig :: Config
defaultConfig = Config
  { _config_command = CommandNoOp
  , _config_logLevel = "Info"
  }

instance FromJSON (Config -> Config) where
  parseJSON = withObject "Config" $ \o -> id
    <$< config_logLevel ..: "log-level" % o

instance ToJSON Config where
  toJSON c = object
    [ "log-level" .= _config_logLevel c
    ]

pConfig :: MParser Config
pConfig = id
  <$< config_command .:: pCommand
  <*< config_logLevel .:: strOption
      ( long "log-level"
      <> help "Minimum log severity (Debug|Info|Notice|Warning|Error)" )
