{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Harness.Registry
  ( HarnessOrigin (..)
  , Liveness (..)
  , HarnessEntry (..)
  , HarnessRegistry (..)
  , ObservedHarness (..)
  , newHarnessRegistry
  , insert
  , lookupById
  , lookupByLabel
  , modify
  , delete
  , snapshot
  , mergeReconcile
  ) where

import Control.Applicative ((<|>))
import Control.Concurrent.STM (STM, TVar, newTVarIO, readTVar, readTVarIO, writeTVar)
import Data.Aeson (FromJSON, ToJSON)
import Data.List (sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import GHC.Generics (Generic)

import Seal.Harness.Id (HarnessId)

data HarnessOrigin = HoSpawned | HoDiscovered | HoAdopted
  deriving stock (Eq, Show, Generic)
  deriving anyclass (ToJSON, FromJSON)

data Liveness = LvIdle | LvThinking | LvAwaitingInput | LvExited | LvOrphaned
  deriving stock (Eq, Show, Generic)
  deriving anyclass (ToJSON, FromJSON)

data HarnessEntry = HarnessEntry
  { heId          :: HarnessId
  , heLabel       :: Text
  , heOrigin      :: HarnessOrigin
  , heLiveness    :: Liveness
  , heTmuxCoord   :: Maybe Text
  , heFlavour     :: Maybe Text
  , heOrphanTicks :: Int
  } deriving stock (Eq, Show, Generic)
  deriving anyclass (ToJSON, FromJSON)

data ObservedHarness = ObservedHarness
  { ohId        :: HarnessId
  , ohLiveness  :: Liveness
  , ohTmuxCoord :: Maybe Text
  , ohFlavour   :: Maybe Text
  } deriving stock (Eq, Show)

newtype HarnessRegistry = HarnessRegistry (TVar (Map HarnessId HarnessEntry))

newHarnessRegistry :: IO HarnessRegistry
newHarnessRegistry = HarnessRegistry <$> newTVarIO Map.empty

insert :: HarnessRegistry -> HarnessEntry -> STM ()
insert (HarnessRegistry tv) e = writeTVar tv . Map.insert (heId e) e =<< readTVar tv

lookupById :: HarnessRegistry -> HarnessId -> STM (Maybe HarnessEntry)
lookupById (HarnessRegistry tv) hid = Map.lookup hid <$> readTVar tv

lookupByLabel :: HarnessRegistry -> Text -> STM (Maybe HarnessEntry)
lookupByLabel (HarnessRegistry tv) label = do
  es <- Map.elems <$> readTVar tv
  pure (es ? label)
  where
    es ? lbl = case filter (\e -> heLabel e == lbl) es of
      (e:_) -> Just e
      []    -> Nothing

modify :: HarnessRegistry -> HarnessId -> (HarnessEntry -> HarnessEntry) -> STM ()
modify (HarnessRegistry tv) hid f = do
  m <- readTVar tv
  case Map.lookup hid m of
    Just e  -> writeTVar tv (Map.insert hid (f e) m)
    Nothing -> pure ()

delete :: HarnessRegistry -> HarnessId -> STM ()
delete (HarnessRegistry tv) hid = writeTVar tv . Map.delete hid =<< readTVar tv

snapshot :: HarnessRegistry -> IO [HarnessEntry]
snapshot (HarnessRegistry tv) =
  sortOn heId . Map.elems <$> readTVarIO tv

mergeReconcile :: HarnessRegistry -> [ObservedHarness] -> STM [HarnessEntry]
mergeReconcile (HarnessRegistry tv) observed = do
  m0 <- readTVar tv
  let m1 = foldl applyObs m0 observed
  writeTVar tv m1
  pure [ e | e <- Map.elems m1, heId e `elem` map ohId observed ]
  where
    applyObs m oh =
      let hid = ohId oh
      in case Map.lookup hid m of
           Just e ->
             let ticks = if ohLiveness oh == LvOrphaned
                           then heOrphanTicks e + 1
                           else 0
                 e' = e { heLiveness    = ohLiveness oh
                        , heTmuxCoord   = ohTmuxCoord oh
                        , heFlavour     = ohFlavour oh <|> heFlavour e
                        , heOrphanTicks = ticks
                        }
             in Map.insert hid e' m
           Nothing ->
             Map.insert hid HarnessEntry
               { heId          = hid
               , heLabel       = "discovered"
               , heOrigin      = HoDiscovered
               , heLiveness    = ohLiveness oh
               , heTmuxCoord   = ohTmuxCoord oh
               , heFlavour     = ohFlavour oh
               , heOrphanTicks = 0
               } m