{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Cursor
  ( CursorStore
  , newPersistingCursorStore
  , newPersistingCursorStoreWith
  , seedCursorStore
  , cursorClearAll
  , snapshotCursor
  ) where

import Control.Concurrent.STM (TVar, atomically, newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Exception (SomeException, catch)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T

import Katip (Severity (..), ls)
import Seal.Channels.Cursor.Persist (saveCursorMap)
import Seal.Logging.Global (globalLogIO)
import Seal.Tabs.Types (TabRef)

data CursorStore = CursorStore
  { csVar  :: TVar (Map ConversationKey TabRef)
  , csSave :: Maybe (IO ())
  , csLock :: MVar ()
  }

type ConversationKey = (Text, Text)

newPersistingCursorStore :: FilePath -> IO CursorStore
newPersistingCursorStore path = do
  tv <- newTVarIO Map.empty
  lock <- newMVar ()
  let store = CursorStore { csVar = tv, csSave = Just (saveAction store), csLock = lock }
      saveAction s = saveCursorMap path =<< snapshotCursor s
  pure store

newPersistingCursorStoreWith :: (Map ConversationKey TabRef -> IO ()) -> IO CursorStore
newPersistingCursorStoreWith saveFn = do
  tv <- newTVarIO Map.empty
  lock <- newMVar ()
  let store = CursorStore { csVar = tv, csSave = Just (saveAction store), csLock = lock }
      saveAction s = saveFn =<< snapshotCursor s
  pure store

seedCursorStore :: CursorStore -> Map ConversationKey TabRef -> IO ()
seedCursorStore s m = atomically (writeTVar (csVar s) m)

snapshotCursor :: CursorStore -> IO (Map ConversationKey TabRef)
snapshotCursor s = readTVarIO (csVar s)

cursorClearAll :: CursorStore -> TabRef -> IO ()
cursorClearAll s ref =
  withMVar (csLock s) $ \_ -> do
    atomically $ do
      m <- readTVar (csVar s)
      writeTVar (csVar s) (Map.filter (/= ref) m)
    persistCursor s

persistCursor :: CursorStore -> IO ()
persistCursor s =
  case csSave s of
    Nothing  -> pure ()
    Just act -> act `catch` \e ->
      globalLogIO WarningS ("[persist] cursors.json save failed: " <> ls (T.pack (show (e :: SomeException))))
