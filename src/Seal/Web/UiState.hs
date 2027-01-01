{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DerivingStrategies #-}
module Seal.Web.UiState
  ( UiState (..)
  , LastOptions (..)
  , UiStateHandle
  , newUiStateHandle
  , getUiState
  , setLastOptions
  , addCustomModel
  , addRepoHistory
  ) where

import Control.Concurrent.MVar (MVar, modifyMVar_, newMVar, readMVar)
import Data.Aeson
  ( FromJSON (..), ToJSON (..), object, withObject, (.:), (.:?), (.!=), (.=) )
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)
import System.Directory
  ( createDirectoryIfMissing, doesFileExist, renameFile )
import System.FilePath ((</>), takeDirectory)

import Katip (Severity (..))
import Seal.Config.Paths (SealPaths (..))
import Seal.Logging.Global (globalLogIO)

data UiState = UiState
  { usLastOptions  :: Maybe LastOptions
  , usCustomModels :: [Text]
  , usRepoHistory :: [Text]
  } deriving stock (Eq, Show, Generic)

data LastOptions = LastOptions
  { loKind          :: Text
  , loProvider      :: Text
  , loModel         :: Text
  , loUseCustomModel :: Bool
  , loFlavour       :: Text
  , loCustomBinary  :: Text
  , loAttachSession :: Text
  , loAttachWindow  :: Text
  , loAttachManual  :: Bool
  , loRepo          :: Text
  } deriving stock (Eq, Show, Generic)

instance ToJSON UiState where
  toJSON s = object
    [ "last_options"  .= usLastOptions s
    , "custom_models" .= usCustomModels s
    , "repo_history"  .= usRepoHistory s
    ]

instance FromJSON UiState where
  parseJSON = withObject "UiState" $ \o -> UiState
    <$> o .:? "last_options"
    <*> o .:? "custom_models" .!= []
    <*> o .:? "repo_history" .!= []

instance ToJSON LastOptions where
  toJSON o = object
    [ "kind"           .= loKind o
    , "provider"       .= loProvider o
    , "model"          .= loModel o
    , "useCustomModel" .= loUseCustomModel o
    , "flavour"        .= loFlavour o
    , "customBinary"   .= loCustomBinary o
    , "attachSession"  .= loAttachSession o
    , "attachWindow"   .= loAttachWindow o
    , "attachManual"   .= loAttachManual o
    , "repo"           .= loRepo o
    ]

instance FromJSON LastOptions where
  parseJSON = withObject "LastOptions" $ \o -> LastOptions
    <$> o .:  "kind"
    <*> o .:? "provider"       .!= ""
    <*> o .:? "model"          .!= ""
    <*> o .:? "useCustomModel" .!= False
    <*> o .:? "flavour"        .!= "claude-code"
    <*> o .:? "customBinary"   .!= ""
    <*> o .:? "attachSession"  .!= ""
    <*> o .:? "attachWindow"   .!= ""
    <*> o .:? "attachManual"   .!= False
    <*> o .:? "repo"           .!= ""

maxCustomModels :: Int
maxCustomModels = 32

maxRepoHistory :: Int
maxRepoHistory = 32

data UiStateHandle = UiStateHandle
  { uhPath  :: FilePath
  , uhState :: MVar UiState
  }

newUiStateHandle :: SealPaths -> IO UiStateHandle
newUiStateHandle paths = do
  let path = spState paths </> "ui_state.json"
  mState <- loadUiState path
  ref <- newMVar mState
  pure UiStateHandle { uhPath = path, uhState = ref }

getUiState :: UiStateHandle -> IO UiState
getUiState h = readMVar (uhState h)

setLastOptions :: UiStateHandle -> LastOptions -> IO ()
setLastOptions h opts =
  modifyMVar_ (uhState h) $ \s -> do
    let next = s { usLastOptions = Just opts }
    persistUiState (uhPath h) next
    pure next

addCustomModel :: UiStateHandle -> Text -> IO ()
addCustomModel h raw =
  modifyMVar_ (uhState h) $ \s -> do
    let trimmed = T.strip raw
        next = if T.null trimmed
                 then s
                 else s { usCustomModels = dedupe trimmed (usCustomModels s) }
    persistUiState (uhPath h) next
    pure next
  where
    dedupe x xs = take maxCustomModels (x : filter (/= x) xs)

addRepoHistory :: UiStateHandle -> Text -> IO ()
addRepoHistory h raw =
  modifyMVar_ (uhState h) $ \s -> do
    let trimmed = T.strip raw
        next = if T.null trimmed
                 then s
                 else s { usRepoHistory = dedupe trimmed (usRepoHistory s) }
    persistUiState (uhPath h) next
    pure next
  where
    dedupe x xs = take maxRepoHistory (x : filter (/= x) xs)

emptyUiState :: UiState
emptyUiState = UiState { usLastOptions = Nothing, usCustomModels = [], usRepoHistory = [] }

loadUiState :: FilePath -> IO UiState
loadUiState path = do
  exists <- doesFileExist path
  if not exists
    then pure emptyUiState
    else do
      bs <- BL.readFile path
      case A.decode bs :: Maybe UiState of
        Just s  -> pure s
        Nothing -> do
          globalLogIO WarningS "could not parse ui_state.json; using empty UI state"
          pure emptyUiState

persistUiState :: FilePath -> UiState -> IO ()
persistUiState path s = do
  createDirectoryIfMissing True (takeDirectory path)
  let tmp = path <> ".tmp"
  BL.writeFile tmp (A.encode s)
  renameFile tmp path