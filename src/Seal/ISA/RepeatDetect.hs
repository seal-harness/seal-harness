{-# LANGUAGE OverloadedStrings #-}
module Seal.ISA.RepeatDetect
  (
    RepeatVerdict (..)
  , RepeatTrack
  , newRepeatTrack
  , recordCall
  , SessionRepeatRegistry
  , newSessionRepeatRegistry
  , lookupOrCreateRepeatTrack
  , repeatScope
  , repeatWarnNote
  , repeatBlockedMessage
  , repeatWindowCapacity
  , canonicalKey
  , stepWindow
  , windowVerdict
  ) where

import Control.Concurrent.STM
  ( TVar, atomically, newTVarIO, readTVar, readTVarIO, writeTVar )
import Data.Aeson (Value)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)

import Seal.Core.Types (OpName (..), SessionId)
import Seal.Core.RepeatKey (canonicalKey)

data RepeatVerdict
  = RvAllow
  | RvWarn
  | RvBlock
  deriving (Eq, Show)

repeatWindowCapacity :: Int
repeatWindowCapacity = 16

repeatScope :: Set OpName
repeatScope = Set.fromList [OpName "SESSION_MANAGE", OpName "SESSION_GET"]

repeatWarnNote :: Text
repeatWarnNote =
  "[note: repeated identical session read — no new information expected]"

repeatBlockedMessage :: OpName -> Text
repeatBlockedMessage (OpName name) =
  "blocked: repeated identical " <> name
  <> " call — refine the request or move on; no new information is expected from repeating it"

stepWindow :: Text -> [Text] -> [Text]
stepWindow key window = take repeatWindowCapacity (key : window)

windowVerdict :: Text -> [Text] -> RepeatVerdict
windowVerdict key windowAfterPush = case countIn key windowAfterPush of
  n | n >= 4    -> RvBlock
    | n >= 2    -> RvWarn
    | otherwise -> RvAllow

countIn :: Text -> [Text] -> Int
countIn key = length . filter (== key)

newtype RepeatTrack = RepeatTrack (TVar [Text])

newRepeatTrack :: IO RepeatTrack
newRepeatTrack = RepeatTrack <$> newTVarIO []

recordCall :: RepeatTrack -> OpName -> Value -> IO RepeatVerdict
recordCall (RepeatTrack tv) name input = do
  let key = canonicalKey name input
  window <- atomically $ do
    old <- readTVar tv
    let new = stepWindow key old
    writeTVar tv new
    pure new
  pure (windowVerdict key window)

newtype SessionRepeatRegistry = SessionRepeatRegistry (TVar (Map SessionId RepeatTrack))

newSessionRepeatRegistry :: IO SessionRepeatRegistry
newSessionRepeatRegistry = SessionRepeatRegistry <$> newTVarIO Map.empty

lookupOrCreateRepeatTrack :: SessionRepeatRegistry -> SessionId -> IO RepeatTrack
lookupOrCreateRepeatTrack (SessionRepeatRegistry tv) sid = do
  m <- readTVarIO tv
  case Map.lookup sid m of
    Just track -> pure track
    Nothing -> do
      track <- newRepeatTrack
      atomically $ do
        m' <- readTVar tv
        let track' = fromMaybe track (Map.lookup sid m')
        writeTVar tv (Map.insert sid track' m')
        pure track'