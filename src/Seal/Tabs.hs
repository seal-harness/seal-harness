{-# LANGUAGE OverloadedStrings #-}
module Seal.Tabs
  ( TabsHandle (..)
  , newTabsHandle
  , newPersistingTabsHandle
  , seedTabsHandle
  , snapshotTabs
  , insertTabH
  , removeTabH
  , renameTabH
  , rebindTabH
  , focusTabH
  , ensureTabForSession
  , ensureTabUnlessClosed
  , closeTabForSession
  ) where

import Control.Concurrent.STM (TVar, atomically, newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Exception (SomeException, catch)
import Data.Text (Text)
import Data.Text qualified as T
import Katip (Severity (..), ls)
import Seal.Config.Paths (SealPaths)
import Seal.Core.Types (SessionId, sessionIdText)
import Seal.Session.Mark (markAllowsTab, readSessionMark)
import Seal.Handles.Tab (TabIndex, TabKind)
import Seal.Logging.Global (globalLogIO)
import Seal.Tabs.Persist (saveTabList)
import Seal.Tabs.Types
  ( Tab (..), TabList (..), TabRef (..), emptyTabList, insertTab
  , removeTab, renameTab, rebindTab, tabCount )

data TabsHandle = TabsHandle
  { thVar  :: TVar TabList
  , thSave :: Maybe (IO ())
  }

newTabsHandle :: IO TabsHandle
newTabsHandle = TabsHandle <$> newTVarIO emptyTabList <*> pure Nothing

newPersistingTabsHandle :: FilePath -> IO TabsHandle
newPersistingTabsHandle path = do
  tv <- newTVarIO emptyTabList
  let h = TabsHandle { thVar = tv, thSave = Just (snapshotTabs h >>= saveTabList path) }
  pure h

snapshotTabs :: TabsHandle -> IO TabList
snapshotTabs h = readTVarIO (thVar h)

seedTabsHandle :: TabsHandle -> TabList -> IO ()
seedTabsHandle h tl = atomically (writeTVar (thVar h) tl)

insertTabH :: TabsHandle -> TabRef -> TabKind -> Maybe Text -> IO (Either Text TabIndex)
insertTabH h ref kind label = do
  r <- atomically $ do
    let tv = thVar h
    tl <- readTVar tv
    case insertTab ref kind label tl of
      Left e        -> pure (Left e)
      Right tl' -> do
        writeTVar tv tl'
        case tlTabs tl' of
          []     -> pure (Left "insert succeeded but list is empty (unreachable)")
          (t:_)  -> pure (Right (tIndex t))
  persistIf h r

removeTabH :: TabsHandle -> TabIndex -> IO (Either Text ())
removeTabH h idx = do
  r <- atomically $ do
    let tv = thVar h
    tl <- readTVar tv
    case removeTab tl idx of
      Left e       -> pure (Left e)
      Right tl' -> writeTVar tv tl' >> pure (Right ())
  persistIf h r

renameTabH :: TabsHandle -> TabIndex -> Text -> IO (Either Text ())
renameTabH h idx name = do
  r <- atomically $ do
    let tv = thVar h
    tl <- readTVar tv
    case renameTab tl idx name of
      Left e       -> pure (Left e)
      Right tl' -> writeTVar tv tl' >> pure (Right ())
  persistIf h r

rebindTabH :: TabsHandle -> TabIndex -> TabRef -> IO (Either Text ())
rebindTabH h idx newRef = do
  r <- atomically $ do
    let tv = thVar h
    tl <- readTVar tv
    case rebindTab idx newRef tl of
      Left e       -> pure (Left e)
      Right tl' -> writeTVar tv tl' >> pure (Right ())
  persistIf h r

focusTabH :: TabsHandle -> TabIndex -> IO (Either Text ())
focusTabH h idx = atomically $ do
  let tv = thVar h
  tl <- readTVar tv
  if tabCount tl > 0 && idx `elem` map tIndex (tlTabs tl)
    then pure (Right ())
    else pure (Left "tab index out of range")

persistIf :: TabsHandle -> Either a b -> IO (Either a b)
persistIf h r = do
  case r of
    Left _  -> pure ()
    Right _ -> case thSave h of
      Nothing  -> pure ()
      Just act -> act `catch` \e -> globalLogIO WarningS ("[persist] tabs.json save failed: " <> ls (T.pack (show (e :: SomeException))))
  pure r

ensureTabForSession :: TabsHandle -> TabKind -> SessionId -> IO ()
ensureTabForSession tabsH kind sid = do
  tl <- snapshotTabs tabsH
  let alreadyBound = any (\t -> tRef t == BoundSession sid) (tlTabs tl)
  if alreadyBound
    then pure ()
    else do
      r <- insertTabH tabsH (BoundSession sid) kind Nothing
      case r of
        Left e -> globalLogIO WarningS ("[auto-tab] could not insert tab for " <> ls (sessionIdText sid) <> ": " <> ls e)
        Right _ -> pure ()
-- | 'ensureTabForSession', except that a filed session gets no tab: one
-- marked @on_hold@ / @done@ / @abandoned@. The mark file is read now, not
-- taken from a meta loaded when the turn began, so a session filed while its
-- turn ran stays closed when the turn ends.
--
-- Choosing a mark closes the session's tab; this is what keeps it closed when
-- something later tries to grant the tab back (a background turn finishing).
-- An absent or unreadable mark file allows the tab: no mark means nothing to
-- respect, and an odd file must never silently stop every auto-tab.
ensureTabUnlessClosed :: SealPaths -> TabsHandle -> TabKind -> SessionId -> IO ()
ensureTabUnlessClosed paths tabsH kind sid = do
  mark <- readSessionMark paths sid
  if not (markAllowsTab mark)
    then pure ()
    else ensureTabForSession tabsH kind sid

closeTabForSession :: TabsHandle -> SessionId -> IO Bool
closeTabForSession h sid = do
  r <- atomically $ do
    let tv = thVar h
    tl <- readTVar tv
    case [ tIndex t | t <- tlTabs tl, tRef t == BoundSession sid ] of
      [] -> pure (Left ())
      (idx : _) -> case removeTab tl idx of
        Left _ -> pure (Left ())
        Right tl' -> writeTVar tv tl' >> pure (Right ())
  _ <- persistIf h r
  pure (either (const False) (const True) r)
