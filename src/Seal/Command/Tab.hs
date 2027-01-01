{-# LANGUAGE OverloadedStrings #-}
module Seal.Command.Tab
  ( tabCommandSpec
  , TabCloseNotifier
  , noTabCloseNotifier
  , terseGrammarSpec
  , resolveTabName
  ) where

import Data.Text (Text)
import Options.Applicative
import System.Directory (doesFileExist)

import Seal.Channel.Caps (ChannelCaps (..))
import Seal.Command.Spec
  ( Availability (..), CommandAction (..), CommandGroup (..), commandAction
  , CommandName (..), CommandSpec (..) )
import Seal.Config.Paths (SealPaths, sessionMetaPath)
import Seal.Core.Types (mkSessionId, sessionIdText)
import Seal.Gateway.Transcript (firstUserMessageSnippet)
import Seal.Handles.Tab (mkTabIndex, TabIndex, TabKind (..), tabIndexToText)
import Seal.Routing.Route (terseSynopsis)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (saveSessionMeta)
import Seal.Session.Title (readOwnTitle)
import Seal.Tabs (TabsHandle, insertTabH, removeTabH, renameTabH, focusTabH, snapshotTabs)
import Seal.Tabs.Types (Tab (..), TabList (..), TabRef (..), tabCount)
import Seal.Util.StrictIO (decodeFileStrict)

type TabCloseNotifier = TabRef -> IO ()

noTabCloseNotifier :: TabCloseNotifier
noTabCloseNotifier _ = pure ()

tabCommandSpec :: SealPaths -> TabsHandle -> TabCloseNotifier
               -> IO SessionMeta -> CommandSpec
tabCommandSpec paths h closeNotifier mint = CommandSpec
  { csName         = CommandName "tab"
  , csAliases      = []
  , csGroup        = GroupGeneral
  , csSynopsis     = "Show current tab, or manage tabs (list/new/close/focus/resume/rename)"
  , csParserInfo   = tabParserInfo paths h closeNotifier mint
  , csAvailability = AlwaysAvailable
  }

terseGrammarSpec :: CommandSpec
terseGrammarSpec = CommandSpec
  { csName         = CommandName "N"
  , csAliases      = []
  , csGroup        = GroupGeneral
  , csSynopsis     = terseSynopsis
  , csParserInfo   = info (pure (commandAction (const (pure ())))) (progDesc "Terse tab switching")
  , csAvailability = AlwaysAvailable
  }

tabParserInfo :: SealPaths -> TabsHandle -> TabCloseNotifier
              -> IO SessionMeta -> ParserInfo CommandAction
tabParserInfo paths h closeNotifier mint =
  info (tabParser paths h closeNotifier mint <**> helper)
    (  progDesc "Manage tabs"
    <> header   "tab — manage tabs (new/list/close/focus/resume/rename)"
    )

tabParser :: SealPaths -> TabsHandle -> TabCloseNotifier
          -> IO SessionMeta -> Parser CommandAction
tabParser paths h closeNotifier mint = hsubparser
  $  command "list"   (info (pure (listCmd paths h))   (progDesc "List all tabs"))
  <> command "new"    (info (newCmd paths h mint <$> optional kindArg)
                                 (progDesc "Create a new tab bound to a fresh session"))
  <> command "close"  (info (closeCmd h closeNotifier <$> tabIndexArg <*> forceFlag)
                                 (progDesc "Close a tab by index (compacts the list)"))
  <> command "focus"  (info (focusCmd h <$> tabIndexArg)
                                 (progDesc "Focus a tab by index"))
  <> command "resume" (info (resumeCmd h <$> sessionArg)
                                 (progDesc "Resume a session into a new tab"))
  <> command "rename" (info (renameCmd h <$> tabIndexArg <*> nameArg)
                                 (progDesc "Rename a tab by index"))
  <> metavar "COMMAND"

listCmd :: SealPaths -> TabsHandle -> CommandAction
listCmd paths h = commandAction $ \caps -> do
  tl <- snapshotTabs h
  if tabCount tl == 0
    then ccSend caps "no tabs"
    else do
      names <- mapM (resolveTabName paths) (tlTabs tl)
      mapM_ (ccSend caps . uncurry renderTabLine) (zip names (tlTabs tl))

resolveTabName :: SealPaths -> Tab -> IO (Maybe Text)
resolveTabName paths t
  | Just label <- tLabel t = pure (Just label)
  | BoundSession sid <- tRef t = do
      let mp = sessionMetaPath paths sid
      exists <- doesFileExist mp
      if not exists
        then pure Nothing
        else do
          mMeta <- decodeFileStrict mp :: IO (Maybe SessionMeta)
          case mMeta >>= smDescription of
            Just desc -> pure (Just desc)
            Nothing -> do
              mOwn <- readOwnTitle paths sid
              case mOwn of
                Just title -> pure (Just title)
                Nothing    -> firstUserMessageSnippet paths sid
  | otherwise = pure Nothing

newCmd :: SealPaths -> TabsHandle -> IO SessionMeta -> Maybe Text -> CommandAction
newCmd paths h mint _mKind = commandAction $ \caps -> do
  meta <- mint
  r <- insertTabH h (BoundSession (smId meta)) KindProvider Nothing
  case r of
    Left e  -> ccSend caps ("tab new failed: " <> e)
    Right i -> do
      saveSessionMeta paths meta
      ccSend caps ("tab " <> tabIndexToText i <> " created")

closeCmd :: TabsHandle -> TabCloseNotifier -> Int -> Bool -> CommandAction
closeCmd h closeNotifier idx force = commandAction $ \caps -> do
  case mkTabIndex idx of
    Left e  -> ccSend caps ("invalid index: " <> e)
    Right i -> do
      mRef <- tabRefAtIndex h i
      r <- removeTabH h i
      case r of
        Left e  -> if force then ccSend caps ("force close: " <> e) else ccSend caps ("close failed: " <> e)
        Right _ -> do
          ccSend caps ("tab " <> tabIndexToText i <> " closed")
          maybe (pure ()) closeNotifier mRef

tabRefAtIndex :: TabsHandle -> Seal.Handles.Tab.TabIndex -> IO (Maybe TabRef)
tabRefAtIndex h i = do
  tl <- snapshotTabs h
  pure (tRef <$> lookupTab tl i)
  where
    lookupTab tl idx = go (tlTabs tl)
      where
        go [] = Nothing
        go (t:rest) | tIndex t == idx = Just t
                    | otherwise       = go rest

focusCmd :: TabsHandle -> Int -> CommandAction
focusCmd h idx = commandAction $ \caps -> do
  case mkTabIndex idx of
    Left e  -> ccSend caps ("invalid index: " <> e)
    Right i -> do
      r <- focusTabH h i
      case r of
        Left e  -> ccSend caps ("focus failed: " <> e)
        Right _ -> ccSend caps ("focused tab " <> tabIndexToText i)

resumeCmd :: TabsHandle -> Text -> CommandAction
resumeCmd h sidText = commandAction $ \caps -> do
  case mkSessionId sidText of
    Left e  -> ccSend caps ("invalid session id: " <> e)
    Right s -> do
      r <- insertTabH h (BoundSession s) KindAi Nothing
      case r of
        Left e  -> ccSend caps ("resume failed: " <> e)
        Right i -> ccSend caps ("tab " <> tabIndexToText i <> " resumed")

renameCmd :: TabsHandle -> Int -> Text -> CommandAction
renameCmd h idx name = commandAction $ \caps -> do
  case mkTabIndex idx of
    Left e  -> ccSend caps ("invalid index: " <> e)
    Right i -> do
      r <- renameTabH h i name
      case r of
        Left e  -> ccSend caps ("rename failed: " <> e)
        Right _ -> ccSend caps ("tab " <> tabIndexToText i <> " renamed to " <> name)

renderTabLine :: Maybe Text -> Tab -> Text
renderTabLine mName t =
  tabIndexToText (tIndex t) <> "  "
    <> maybe "" ("  " <>) mName
    <> "  " <> refText (tRef t)
  where
    refText (BoundSession s)  = "session:" <> sessionIdText s
    refText (BoundHarness _)  = "harness:<id>"

kindArg :: Parser Text
kindArg = strArgument (metavar "KIND" <> help "Tab kind (ai|provider|harness|shell|ssh|tmux)")

tabIndexArg :: Parser Int
tabIndexArg = argument auto (metavar "N" <> help "Tab index (0-655; the terse form is also accepted via /N)")

sessionArg :: Parser Text
sessionArg = strArgument (metavar "SESSION_ID" <> help "Session id to resume")

nameArg :: Parser Text
nameArg = strArgument (metavar "NAME" <> help "New tab name")

forceFlag :: Parser Bool
forceFlag = switch (long "force" <> help "Force the operation even if it would fail")
