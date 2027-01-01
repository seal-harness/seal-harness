{-# LANGUAGE OverloadedStrings #-}
module Seal.Session.Lock
  ( SessionLocks
  , newSessionLocks
  , withSessionLock
  , tryWithSessionLock
  , sessionTurnInFlight
  , ReplyRegistry
  , newReplyRegistry
  , replySubscribe
  , replyFanout
  , replyFanoutMessage
  , replySubscriberCount
  , replyIsSubscribed
  ) where

import Control.Concurrent.MVar
  ( MVar, newMVar, putMVar, tryReadMVar, tryTakeMVar, withMVar )
import Control.Concurrent.STM (TVar, atomically, newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Exception (IOException, catch, finally, mask)
import Data.Foldable (for_)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isNothing)
import Data.Text (Text)
import Data.Text qualified as T

import Katip (Severity (..), ls)
import Seal.Core.Types (SessionId)
import Seal.Handles.Channel (ChannelHandle (..))
import Seal.Logging.Global (globalLogIO)

newtype SessionLocks = SessionLocks (TVar (Map SessionId (MVar ())))

newSessionLocks :: IO SessionLocks
newSessionLocks = SessionLocks <$> newTVarIO Map.empty

withSessionLock :: SessionLocks -> SessionId -> IO a -> IO a
withSessionLock locks sid action = do
  lock <- sessionLock locks sid
  withMVar lock (const action)

-- | Run the action under the session's lock only if the lock is free right
-- now; 'Nothing' (and the action never runs) while a turn holds it. Used by
-- writers that must not add entries beside a running turn. The lock is
-- released when the action returns or throws.
tryWithSessionLock :: SessionLocks -> SessionId -> IO a -> IO (Maybe a)
tryWithSessionLock locks sid action = do
  lock <- sessionLock locks sid
  mask $ \restore -> do
    got <- tryTakeMVar lock
    case got of
      Nothing -> pure Nothing
      Just () -> (Just <$> restore action) `finally` putMVar lock ()

sessionLock :: SessionLocks -> SessionId -> IO (MVar ())
sessionLock (SessionLocks tv) sid = do
  m <- readTVarIO tv
  case Map.lookup sid m of
    Just l  -> pure l
    Nothing -> do
      l <- newMVar ()
      atomically $ do
        m' <- readTVar tv
        case Map.lookup sid m' of
          Just existing -> pure existing
          Nothing -> do
            writeTVar tv (Map.insert sid l m')
            pure l

sessionTurnInFlight :: SessionLocks -> SessionId -> IO Bool
sessionTurnInFlight (SessionLocks tv) sid = do
  m <- readTVarIO tv
  case Map.lookup sid m of
    Nothing -> pure False
    Just lock -> do
      mFilled <- tryReadMVar lock
      pure (isNothing mFilled)

data ReplySink = ReplySink
  { rsHandle :: ChannelHandle
  , rsLabel  :: Text
  }

newtype ReplyRegistry = ReplyRegistry (TVar (Map SessionId [ReplySink]))

newReplyRegistry :: IO ReplyRegistry
newReplyRegistry = ReplyRegistry <$> newTVarIO Map.empty

replySubscribe
  :: ReplyRegistry -> ChannelHandle -> SessionId
  -> IO ()
replySubscribe (ReplyRegistry tv) h sid = do
  let sink = ReplySink h (chLabel h)
  atomically $ do
    m <- readTVar tv
    -- Remove any existing sink with the same channel label from ALL
    -- other sessions first (at-most-one-session-per-handle invariant).
    let m' = Map.map (filter (\s -> rsLabel s /= rsLabel sink)) m
        sinks = Map.findWithDefault [] sid m'
        sinks' = sink : filter (\s -> rsLabel s /= rsLabel sink) sinks
    writeTVar tv (Map.insert sid sinks' (Map.filter (not . null) m'))
  pure ()

replyFanout :: ReplyRegistry -> SessionId -> Text -> IO ()
replyFanout (ReplyRegistry tv) sid text = do
  m <- readTVarIO tv
  for_ (Map.lookup sid m) $ \sinks ->
    mapM_ (\sink -> safeSend (rsHandle sink) text) sinks
  where
    safeSend h t = chSend h t `catch` \e ->
      globalLogIO WarningS ("reply fanout: send failed: " <> ls (T.pack (show (e :: IOException))))

replyFanoutMessage
  :: ReplyRegistry -> SessionId -> Text -> Text -> IO ()
replyFanoutMessage (ReplyRegistry tv) sid senderLabel text = do
  m <- readTVarIO tv
  for_ (Map.lookup sid m) $ \sinks ->
    mapM_ (\sink ->
      if rsLabel sink == senderLabel
        then pure ()
        else safeSend (rsHandle sink) ("[" <> senderLabel <> "] " <> text))
      sinks
  where
    safeSend h t = chSend h t `catch` \e ->
      globalLogIO WarningS ("message fanout: send failed: " <> ls (T.pack (show (e :: IOException))))

replySubscriberCount :: ReplyRegistry -> SessionId -> IO Int
replySubscriberCount (ReplyRegistry tv) sid =
  maybe 0 length . Map.lookup sid <$> readTVarIO tv

replyIsSubscribed :: ReplyRegistry -> Text -> SessionId -> IO Bool
replyIsSubscribed (ReplyRegistry tv) label sid = do
  m <- readTVarIO tv
  case Map.lookup sid m of
    Nothing  -> pure False
    Just sinks -> pure (any (\s -> rsLabel s == label) sinks)

