module Seal.Tools.Exec.Abort
  ( AbortFlag
  , newAbortFlag
  , isAborted
  , setAbort
  , clearAbort
  , stopCount
  , acceptedAfterStops
  , beginTurn
  , waitForAbort
  , SessionAbortRegistry
  , newSessionAbortRegistry
  , lookupOrCreateAbortFlag
  , setSessionAbort
  , clearSessionAbort
  ) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.STM
  ( TVar, atomically, newTVarIO, readTVar, readTVarIO, writeTVar )
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)

import Seal.Core.Types (SessionId)

data AbortFlag = AbortFlag
  { afState      :: !(IORef AbortState)
  , afAcceptedAt :: !(Maybe Int)
  }

data AbortState = AbortState
  { asSet   :: !Bool
  , asStops :: !Int
  }

newtype SessionAbortRegistry = SessionAbortRegistry (TVar (Map SessionId AbortFlag))

newAbortFlag :: IO AbortFlag
newAbortFlag = do
  ref <- newIORef AbortState { asSet = False, asStops = 0 }
  pure AbortFlag { afState = ref, afAcceptedAt = Nothing }

isAborted :: AbortFlag -> IO Bool
isAborted flag = asSet <$> readIORef (afState flag)

setAbort :: AbortFlag -> IO ()
setAbort flag = atomicModifyIORef' (afState flag) $ \s ->
  (s { asSet = True, asStops = asStops s + 1 }, ())

clearAbort :: AbortFlag -> IO ()
clearAbort flag = atomicModifyIORef' (afState flag) $ \s -> (s { asSet = False }, ())

stopCount :: AbortFlag -> IO Int
stopCount flag = asStops <$> readIORef (afState flag)

acceptedAfterStops :: Int -> AbortFlag -> AbortFlag
acceptedAfterStops n flag = flag { afAcceptedAt = Just n }

beginTurn :: AbortFlag -> IO ()
beginTurn flag = atomicModifyIORef' (afState flag) $ \s ->
  case afAcceptedAt flag of
    Just n | asStops s > n -> (s { asSet = True }, ())
    _                      -> (s { asSet = False }, ())

waitForAbort :: AbortFlag -> Int -> IO Bool
waitForAbort flag pollMicros = do
  aborted <- isAborted flag
  if aborted
    then pure True
    else do
      threadDelay pollMicros
      waitForAbort flag pollMicros

newSessionAbortRegistry :: IO SessionAbortRegistry
newSessionAbortRegistry = SessionAbortRegistry <$> newTVarIO Map.empty

lookupOrCreateAbortFlag :: SessionAbortRegistry -> SessionId -> IO AbortFlag
lookupOrCreateAbortFlag (SessionAbortRegistry tv) sid = do
  m <- readTVarIO tv
  case Map.lookup sid m of
    Just flag -> pure flag
    Nothing -> do
      flag <- newAbortFlag
      atomically $ do
        m' <- readTVar tv
        let flag' = fromMaybe flag (Map.lookup sid m')
        writeTVar tv (Map.insert sid flag' m')
        pure flag'

setSessionAbort :: SessionAbortRegistry -> SessionId -> IO ()
setSessionAbort reg sid = do
  flag <- lookupOrCreateAbortFlag reg sid
  setAbort flag

clearSessionAbort :: SessionAbortRegistry -> SessionId -> IO ()
clearSessionAbort reg sid = do
  flag <- lookupOrCreateAbortFlag reg sid
  clearAbort flag