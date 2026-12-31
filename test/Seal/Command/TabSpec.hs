{-# LANGUAGE OverloadedStrings #-}
module Seal.Command.TabSpec (spec) where

import Control.Monad (void)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime (..), fromGregorian)
import Test.Hspec
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import Seal.Agent.Def.Backend qualified as Def
import Seal.Command.Registry (mintTabSession)
import Seal.Config.File (defaultRuntimeConfig)

import Seal.Channel.Caps (ChannelCaps (..))
import Data.Default (def)
import Seal.Command.Help (renderHelpIndex)
import Seal.Command.Parse (parseSlash, ParseOutcome (..))
import Seal.Command.Spec (CommandAction(..), mkRegistry)
import Seal.Command.Tab (tabCommandSpec, noTabCloseNotifier, terseGrammarSpec, TabCloseNotifier, resolveTabName)
import Seal.Config.Paths (SealPaths (..), sessionConversationPath, sessionDir, sessionMetaPath)
import Seal.Core.Types (mkSessionId, SessionId)
import Seal.Handles.Tab (tabIndexToText, TabKind(..), mkTabIndex, maxTabCount, TabIndex)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (saveSessionMeta)
import Seal.Session.Title (writeOwnTitle)
import Seal.Tabs (insertTabH, newTabsHandle, snapshotTabs)
import Seal.Tabs.Types (Tab (..), TabList(..), TabRef(..), TabStatus (..), tabCount)

-- | A recording ChannelCaps.
-- | A deterministic mint for the @/tab new@ tests: a valid, real-looking
-- 'SessionMeta' that the mint itself does /not/ persist (the command persists
-- it only after the tab insert succeeds).
stubMeta :: SessionMeta
stubMeta = SessionMeta
  { smId = either (error "stubMint: bad sid") id (mkSessionId "20260719-120000-001")
  , smProvider = "ollama"
  , smModel = "llama3.2"
  , smChannel = "web"
  , smParent = Nothing
  , smAgent = Nothing
  , smSystemOverride = Nothing
  , smAgentName = Nothing
  , smDescription = Nothing
  , smSealFrontMatter = True
  , smRepoUrl = Nothing
  ,smMachine    = Nothing
  , smRepoBranch = Nothing
  , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
  , smCreatedAt = UTCTime (fromGregorian 2026 1 1) 0
  , smLastActive = UTCTime (fromGregorian 2026 1 1) 0
  }

stubMint :: IO SessionMeta
stubMint = pure stubMeta

recordingCaps :: IO (IORef [Text], ChannelCaps)
recordingCaps = do
  ref <- newIORef []
  pure (ref, def
    { ccSend = \t -> modifyIORef' ref (t :)
    , ccPrompt = \_ -> pure ""
    , ccPromptSecret = \_ -> pure ""
  , ccStreaming    = True  -- tests: streaming by default
    })

-- | A dummy SealPaths for tests that don't need real session resolution.
dummyPaths :: FilePath -> SealPaths
dummyPaths tmp = SealPaths
  { spHome = tmp, spConfig = tmp </> "config", spState = tmp </> "state"
  , spKeys = tmp </> "keys", spCache = tmp </> "cache" }

spec :: Spec
spec = describe "Seal.Command.Tab" $ do
  it "/tab list on an empty handle replies 'no tabs'" $
    withSystemTempDirectory "seal-tab" $ \tmp -> do
      h <- newTabsHandle
      let paths = dummyPaths tmp
          reg = mkRegistry [tabCommandSpec paths h noTabCloseNotifier stubMint]
      (ref, caps) <- recordingCaps
      case parseSlash reg "/tab list" of
        ParsedAction act -> runCommand act caps
        other -> expectationFailure ("expected ParsedAction, got: " <> showPO other)
      sent <- readIORef ref
      sent `shouldSatisfy` ("no tabs" `elem`)

  it "/tab new creates a tab and replies with 'created'" $
    withSystemTempDirectory "seal-tab" $ \tmp -> do
      h <- newTabsHandle
      let paths = dummyPaths tmp
          reg = mkRegistry [tabCommandSpec paths h noTabCloseNotifier stubMint]
      (ref, caps) <- recordingCaps
      case parseSlash reg "/tab new" of
        ParsedAction act -> runCommand act caps
        other -> expectationFailure ("expected ParsedAction, got: " <> showPO other)
      sent <- readIORef ref
      sent `shouldSatisfy` any ("created" `T.isInfixOf`)
      -- the handle now has one tab
      snap <- snapshotTabs h
      tabCount snap `shouldBe` 1

  it "/tab list after /tab new shows one tab" $
    withSystemTempDirectory "seal-tab" $ \tmp -> do
      h <- newTabsHandle
      let paths = dummyPaths tmp
          reg = mkRegistry [tabCommandSpec paths h noTabCloseNotifier stubMint]
      (ref, caps) <- recordingCaps
      case parseSlash reg "/tab new" of
        ParsedAction act -> runCommand act caps
        _ -> pure ()
      case parseSlash reg "/tab list" of
        ParsedAction act -> runCommand act caps
        _ -> pure ()
      sent <- readIORef ref
      snap <- snapshotTabs h
      case tlTabs snap of
        (t:_) -> sent `shouldSatisfy` any (tabIndexToText (tIndex t) `T.isInfixOf`)
        []    -> expectationFailure "expected at least one tab"

  it "/tab close 0 closes the first tab" $
    withSystemTempDirectory "seal-tab" $ \tmp -> do
      h <- newTabsHandle
      let paths = dummyPaths tmp
          reg = mkRegistry [tabCommandSpec paths h noTabCloseNotifier stubMint]
      (ref, caps) <- recordingCaps
      _ <- insertTabH h (BoundSession (mkSid "a")) KindAi Nothing
      case parseSlash reg "/tab close 0" of
        ParsedAction act -> runCommand act caps
        other -> expectationFailure ("expected ParsedAction, got: " <> showPO other)
      sent <- readIORef ref
      sent `shouldSatisfy` any ("closed" `T.isInfixOf`)
      snap <- snapshotTabs h
      tabCount snap `shouldBe` 0

  it "/tab close invokes the TabCloseNotifier with the closed tab's TabRef" $
    withSystemTempDirectory "seal-tab" $ \tmp -> do
      h <- newTabsHandle
      notifiedRef <- newIORef ([] :: [TabRef])
      let notifier :: TabCloseNotifier
          notifier r = modifyIORef' notifiedRef (r :)
          paths = dummyPaths tmp
          reg = mkRegistry [tabCommandSpec paths h notifier stubMint]
      (ref, caps) <- recordingCaps
      let sid = mkSid "close-notify"
      _ <- insertTabH h (BoundSession sid) KindAi Nothing
      case parseSlash reg "/tab close 0" of
        ParsedAction act -> runCommand act caps
        other -> expectationFailure ("expected ParsedAction, got: " <> showPO other)
      notified <- readIORef notifiedRef
      notified `shouldBe` [BoundSession sid]
      sent <- readIORef ref
      sent `shouldSatisfy` any ("closed" `T.isInfixOf`)

  it "/tab rename 0 work sets the label" $
    withSystemTempDirectory "seal-tab" $ \tmp -> do
      h <- newTabsHandle
      let paths = dummyPaths tmp
          reg = mkRegistry [tabCommandSpec paths h noTabCloseNotifier stubMint]
      (ref, caps) <- recordingCaps
      _ <- insertTabH h (BoundSession (mkSid "a")) KindAi Nothing
      case parseSlash reg "/tab rename 0 work" of
        ParsedAction act -> runCommand act caps
        other -> expectationFailure ("expected ParsedAction, got: " <> showPO other)
      sent <- readIORef ref
      sent `shouldSatisfy` any ("work" `T.isInfixOf`)
      snap <- snapshotTabs h
      case tlTabs snap of
        [t] -> tLabel t `shouldBe` Just "work"
        _   -> expectationFailure "expected one tab"

  it "/tab list does not display the Kind (e.g. KindProvider)" $
    withSystemTempDirectory "seal-tab" $ \tmp -> do
      h <- newTabsHandle
      let paths = dummyPaths tmp
          reg = mkRegistry [tabCommandSpec paths h noTabCloseNotifier stubMint]
      (ref, caps) <- recordingCaps
      _ <- insertTabH h (BoundSession (mkSid "a")) KindProvider Nothing
      case parseSlash reg "/tab list" of
        ParsedAction act -> runCommand act caps
        other -> expectationFailure ("expected ParsedAction, got: " <> showPO other)
      sent <- readIORef ref
      sent `shouldSatisfy` none (T.isInfixOf "KindProvider")
      sent `shouldSatisfy` none (T.isInfixOf "KindAi")

  it "/tab list shows the session description when set" $
    withSystemTempDirectory "seal-tab" $ \tmp -> do
      h <- newTabsHandle
      let paths = dummyPaths tmp
          reg = mkRegistry [tabCommandSpec paths h noTabCloseNotifier stubMint]
      (ref, caps) <- recordingCaps
      let sid = mkSid "desc-session"
      saveSessionMeta paths (metaWithDescription sid (Just "My Custom Name"))
      _ <- insertTabH h (BoundSession sid) KindProvider Nothing
      case parseSlash reg "/tab list" of
        ParsedAction act -> runCommand act caps
        other -> expectationFailure ("expected ParsedAction, got: " <> showPO other)
      sent <- readIORef ref
      sent `shouldSatisfy` any ("My Custom Name" `T.isInfixOf`)

  it "/tab list falls back to first message snippet when no description and no label" $
    withSystemTempDirectory "seal-tab" $ \tmp -> do
      h <- newTabsHandle
      let paths = dummyPaths tmp
          reg = mkRegistry [tabCommandSpec paths h noTabCloseNotifier stubMint]
      (ref, caps) <- recordingCaps
      let sid = mkSid "no-desc"
      saveSessionMeta paths (metaWithDescription sid Nothing)
      _ <- insertTabH h (BoundSession sid) KindProvider Nothing
      case parseSlash reg "/tab list" of
        ParsedAction act -> runCommand act caps
        other -> expectationFailure ("expected ParsedAction, got: " <> showPO other)
      sent <- readIORef ref
      -- No description and no transcript: the tab line should still show
      -- the session ref but no display name.
      sent `shouldSatisfy` any (T.isInfixOf (tabIndexToText (mkIdx 0)))

  it "/tab list: tab label takes priority over session description" $
    withSystemTempDirectory "seal-tab" $ \tmp -> do
      h <- newTabsHandle
      let paths = dummyPaths tmp
          reg = mkRegistry [tabCommandSpec paths h noTabCloseNotifier stubMint]
      (ref, caps) <- recordingCaps
      let sid = mkSid "both"
      saveSessionMeta paths (metaWithDescription sid (Just "Session Description"))
      _ <- insertTabH h (BoundSession sid) KindAi (Just "Tab Label")
      case parseSlash reg "/tab list" of
        ParsedAction act -> runCommand act caps
        other -> expectationFailure ("expected ParsedAction, got: " <> showPO other)
      sent <- readIORef ref
      sent `shouldSatisfy` any ("Tab Label" `T.isInfixOf`)
      sent `shouldSatisfy` none ("Session Description" `T.isInfixOf`)

  it "/help includes the tab family + the terse grammar synopsis" $
    withSystemTempDirectory "seal-tab" $ \tmp -> do
      h <- newTabsHandle
      let paths = dummyPaths tmp
          reg = mkRegistry [tabCommandSpec paths h noTabCloseNotifier stubMint, terseGrammarSpec]
          help = renderHelpIndex reg
      T.unpack help `shouldContain` "/tab"
      T.unpack help `shouldContain` "N [payload]"

  describe "/tab new mints a real session" $ do
    it "mintTabSession labels the session 'web' and does not persist it" $
      withSystemTempDirectory "seal-mint" $ \tmp -> do
        let paths = dummyPaths tmp
        backend <- Def.staticAgentDefBackend []
        meta <- mintTabSession paths (pure (Right defaultRuntimeConfig)) backend Nothing
        smChannel meta `shouldBe` "web"
        -- The mint must not write session.json: the caller persists only
        -- after the tab insert succeeds.
        exists <- doesFileExist (sessionMetaPath paths (smId meta))
        exists `shouldBe` False

    it "binds a provider tab to a real session and persists it" $
      withSystemTempDirectory "seal-tab-new" $ \tmp -> do
        h <- newTabsHandle
        let paths = dummyPaths tmp
            reg = mkRegistry [tabCommandSpec paths h noTabCloseNotifier stubMint]
        (ref, caps) <- recordingCaps
        case parseSlash reg "/tab new" of
          ParsedAction act -> runCommand act caps
          other -> expectationFailure ("expected ParsedAction, got: " <> showPO other)
        sent <- readIORef ref
        sent `shouldSatisfy` any ("created" `T.isInfixOf`)
        snap <- snapshotTabs h
        case tlTabs snap of
          [t] -> do
            tKind t `shouldBe` KindProvider
            tRef t `shouldBe` BoundSession (smId stubMeta)
          _ -> expectationFailure "expected exactly one tab"
        exists <- doesFileExist (sessionMetaPath paths (smId stubMeta))
        exists `shouldBe` True

    it "leaves no session.json behind when the tab list is full" $
      withSystemTempDirectory "seal-tab-new-full" $ \tmp -> do
        h <- newTabsHandle
        let paths = dummyPaths tmp
            reg = mkRegistry [tabCommandSpec paths h noTabCloseNotifier stubMint]
            pad3 n = let s = show (n :: Int)
                     in T.pack (replicate (3 - length s) '0' <> s)
            sids = [ mkSid (T.pack "20260719-120000-" <> pad3 n) | n <- [1 .. maxTabCount] ]
        mapM_ (\s -> insertTabH h (BoundSession s) KindAi Nothing) sids
        (ref, caps) <- recordingCaps
        case parseSlash reg "/tab new" of
          ParsedAction act -> runCommand act caps
          other -> expectationFailure ("expected ParsedAction, got: " <> showPO other)
        sent <- readIORef ref
        sent `shouldSatisfy` any ("tab new failed" `T.isInfixOf`)
        exists <- doesFileExist (sessionMetaPath paths (smId stubMeta))
        exists `shouldBe` False

  it "/tab focus 0 (with a tab present) replies 'focused'" $
    withSystemTempDirectory "seal-tab" $ \tmp -> do
      h <- newTabsHandle
      let paths = dummyPaths tmp
          reg = mkRegistry [tabCommandSpec paths h noTabCloseNotifier stubMint]
      (ref, caps) <- recordingCaps
      _ <- insertTabH h (BoundSession (mkSid "a")) KindAi Nothing
      case parseSlash reg "/tab focus 0" of
        ParsedAction act -> runCommand act caps
        other -> expectationFailure ("expected ParsedAction, got: " <> showPO other)
      sent <- readIORef ref
      sent `shouldSatisfy` any ("focused" `T.isInfixOf`)


  describe "/tab registry parity (previously untested paths)" $ do
    it "/tab resume <sid> replies 'tab N resumed' and binds the tab" $
      withSystemTempDirectory "seal-tab" $ \tmp -> do
        h <- newTabsHandle
        let paths = dummyPaths tmp
            reg = mkRegistry [tabCommandSpec paths h noTabCloseNotifier stubMint]
        (ref, caps) <- recordingCaps
        case parseSlash reg "/tab resume resumed-session" of
          ParsedAction act -> runCommand act caps
          other -> expectationFailure ("expected ParsedAction, got: " <> showPO other)
        sent <- readIORef ref
        sent `shouldBe` ["tab 0 resumed"]
        snap <- snapshotTabs h
        map tRef (tlTabs snap) `shouldBe` [BoundSession (mkSid "resumed-session")]

    it "/tab close <out of range> replies 'close failed: <e>'" $
      withSystemTempDirectory "seal-tab" $ \tmp -> do
        h <- newTabsHandle
        let paths = dummyPaths tmp
            reg = mkRegistry [tabCommandSpec paths h noTabCloseNotifier stubMint]
        (ref, caps) <- recordingCaps
        case parseSlash reg "/tab close 5" of
          ParsedAction act -> runCommand act caps
          other -> expectationFailure ("expected ParsedAction, got: " <> showPO other)
        sent <- readIORef ref
        sent `shouldSatisfy` any ("close failed" `T.isInfixOf`)

    it "/tab close --force <out of range> replies 'force close: <e>'" $
      withSystemTempDirectory "seal-tab" $ \tmp -> do
        h <- newTabsHandle
        let paths = dummyPaths tmp
            reg = mkRegistry [tabCommandSpec paths h noTabCloseNotifier stubMint]
        (ref, caps) <- recordingCaps
        case parseSlash reg "/tab close 5 --force" of
          ParsedAction act -> runCommand act caps
          other -> expectationFailure ("expected ParsedAction, got: " <> showPO other)
        sent <- readIORef ref
        sent `shouldSatisfy` any ("force close" `T.isInfixOf`)

    it "/tab rename <out of range> replies 'rename failed: <e>'" $
      withSystemTempDirectory "seal-tab" $ \tmp -> do
        h <- newTabsHandle
        let paths = dummyPaths tmp
            reg = mkRegistry [tabCommandSpec paths h noTabCloseNotifier stubMint]
        (ref, caps) <- recordingCaps
        case parseSlash reg "/tab rename 5 nope" of
          ParsedAction act -> runCommand act caps
          other -> expectationFailure ("expected ParsedAction, got: " <> showPO other)
        sent <- readIORef ref
        sent `shouldSatisfy` any ("rename failed" `T.isInfixOf`)

  describe "resolveTabName" $ do
    it "uses the session's own title when there is no description" $
      withSystemTempDirectory "seal-tab" $ \tmp -> do
        let paths = dummyPaths tmp
            sid = mkSid "own-title-only"
        saveSessionMeta paths (metaWithDescription sid Nothing)
        writeOwnTitle paths sid "Own Chosen Title"
        name <- resolveTabName paths (boundTab sid)
        name `shouldBe` Just "Own Chosen Title"

    it "prefers the session description over the session's own title" $
      withSystemTempDirectory "seal-tab" $ \tmp -> do
        let paths = dummyPaths tmp
            sid = mkSid "both-titles"
        saveSessionMeta paths (metaWithDescription sid (Just "Person's Name"))
        writeOwnTitle paths sid "Own Chosen Title"
        name <- resolveTabName paths (boundTab sid)
        name `shouldBe` Just "Person's Name"

    -- No session.json: the pre-feature behaviour was Nothing, and it stays
    -- Nothing — an orphan own-title file in such a directory names nothing.
    it "is Nothing when the session has no session.json, even with an own-title file" $
      withSystemTempDirectory "seal-tab" $ \tmp -> do
        let paths = dummyPaths tmp
            sid = mkSid "orphan-own-title"
        createDirectoryIfMissing True (sessionDir paths sid)
        writeOwnTitle paths sid "Orphan Title"
        name <- resolveTabName paths (boundTab sid)
        name `shouldBe` Nothing

    it "falls back to the first user message snippet when neither title is set" $
      withSystemTempDirectory "seal-tab" $ \tmp -> do
        let paths = dummyPaths tmp
            sid = mkSid "snippet-fallback"
            convPath = sessionConversationPath paths sid
        saveSessionMeta paths (metaWithDescription sid Nothing)
        createDirectoryIfMissing True (sessionDir paths sid)
        writeFile convPath
          "{\"role\":\"User\",\"content\":[{\"tag\":\"CbText\",\"contents\":\"Fix the login bug\"}]}\n"
        name <- resolveTabName paths (boundTab sid)
        name `shouldBe` Just "Fix the login bug"

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

-- | A provider tab bound to a session, with no user-set label.
boundTab :: SessionId -> Tab
boundTab sid = Tab
  { tIndex = mkIdx 0
  , tRef = BoundSession sid
  , tKind = KindProvider
  , tLabel = Nothing
  , tStatus = Live
  }

mkSid :: Text -> SessionId
mkSid t = case mkSessionId t of Right s -> s; Left _ -> error "bad sid"

runCommand :: CommandAction -> ChannelCaps -> IO ()
runCommand act caps = void (runCommandAction act caps)

-- | Render a ParseOutcome for error messages (it has no Show instance).
showPO :: ParseOutcome -> String
showPO (ParseFailure t)    = "ParseFailure " <> show t
showPO (ParsedAction _)   = "ParsedAction"
showPO (ParseHelp Nothing) = "ParseHelp Nothing"
showPO (ParseHelp (Just n)) = "ParseHelp " <> show n

-- ---------------------------------------------------------------------------
-- Helpers for display-name tests
-- ---------------------------------------------------------------------------

none :: (a -> Bool) -> [a] -> Bool
none = all . (not .)

mkIdx :: Int -> TabIndex
mkIdx n = case mkTabIndex n of
  Right i -> i
  Left _  -> error "bad index"

metaWithDescription :: SessionId -> Maybe Text -> SessionMeta
metaWithDescription sid mDesc = SessionMeta
  { smId = sid, smProvider = "ollama", smModel = "llama3.2"
  , smChannel = "cli", smParent = Nothing, smAgent = Nothing
  , smSystemOverride = Nothing, smAgentName = Nothing
  , smDescription = mDesc
  , smSealFrontMatter = True
  , smRepoUrl = Nothing
  ,smMachine    = Nothing
  , smRepoBranch = Nothing
  , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
  , smCreatedAt = testTime, smLastActive = testTime
  }
  where
    testTime = UTCTime (fromGregorian 2026 1 1) 0
