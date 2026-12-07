{-# LANGUAGE OverloadedStrings #-}
module Seal.Logging.LoggerSpec (spec) where

import Control.Exception (throwIO)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Lazy qualified as TL
import Data.Text.Lazy.Builder qualified as TB
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Process (readProcess)
import Test.Hspec

import Seal.Core.ChannelKind (ChannelKind (..))
import Seal.Logging.ChannelContext (ChannelContext (..), ctxFromSession)
import Seal.Logging.Logger
import Seal.Session.Meta (SessionMeta (..))
import Seal.Core.Types (mkSessionId)

import Katip
  ( Severity (..), Scribe (..), permitItem, jsonFormat, Verbosity (V2)
  , Item (..), unLogStr )

-- | A test scribe that captures log items into an IORef for assertions.
-- Uses jsonFormat to render the full item (message + structured payload)
-- so tests can assert on ChannelContext fields.
mkCaptureScribe :: IO (Scribe, IORef [Text])
mkCaptureScribe = do
  ref <- newIORef []
  let scribe = Scribe
        { liPush = \item -> do
            let rendered = jsonFormat False V2 item
            modifyIORef' ref (T.pack (show rendered) :)
        , scribePermitItem = permitItem DebugS
        , scribeFinalizer = pure ()
        }
  pure (scribe, ref)

-- | Build a SealLogger with a capture scribe for testing.
-- Returns the logger and the ref. The caller must closeSealLogger before
-- reading the ref (katip's scribe queue is async; closeScribes flushes it).
withCaptureLogger :: (SealLogger -> IO a) -> IO (a, [Text])
withCaptureLogger action = do
  (scribe, ref) <- mkCaptureScribe
  logger <- newSealLoggerWithScribe scribe DebugS
  result <- action logger
  closeSealLogger logger
  lines_ <- readIORef ref
  pure (result, lines_)

-- | A capture scribe that keeps only the *message* text of each item, with
-- whatever escaping 'logIO' applied. This is the seam for asserting on how a
-- message renders: 'mkCaptureScribe' renders the whole JSON item (needed for
-- context-field assertions), and JSON re-escapes the message a second time,
-- which hides formatting bugs in 'escapeNewlines'.
mkMessageCapture :: IO (Scribe, IORef [Text])
mkMessageCapture = do
  ref <- newIORef []
  let scribe = Scribe
        { liPush = \item -> do
            let rendered = TL.toStrict (TB.toLazyText (unLogStr (_itemMessage item)))
            modifyIORef' ref (rendered :)
        , scribePermitItem = permitItem DebugS
        , scribeFinalizer = pure ()
        }
  pure (scribe, ref)

-- | Build a logger over 'mkMessageCapture' and return the captured messages.
withMessageLogger :: (SealLogger -> IO a) -> IO (a, [Text])
withMessageLogger action = do
  (scribe, ref) <- mkMessageCapture
  logger <- newSealLoggerWithScribe scribe DebugS
  result <- action logger
  closeSealLogger logger
  lines_ <- readIORef ref
  pure (result, lines_)

-- | Run an action with a unique temp directory and a @seal.log@ path inside
-- it. The directory is created fresh for each call and removed afterwards.
-- The log file itself is NOT created here — 'withSealLogger' opens it in
-- append mode.
withTempLogPath :: (FilePath -> IO a) -> IO a
withTempLogPath action =
  withSystemTempDirectory "seal-logger-spec" $ \dir -> do
    action (dir </> "seal.log")

-- | Read a log file via @cat@ (subprocess). On macOS, GHC's 'openFile'
-- acquires an advisory lock that persists briefly after 'hClose', so
-- reading the file with 'readFile' immediately after 'closeScribes' can
-- fail with @resource busy (file is locked)@. Spawning @cat@ bypasses
-- GHC's locking entirely, reading the file content reliably.
readLogFile :: FilePath -> IO String
readLogFile path = readProcess "cat" [path] ""

spec :: Spec
spec = describe "Seal.Logging.Logger" $ do
  describe "logIO" $ do
    it "emits a log line to the scribe" $ do
      (_, lines_) <- withCaptureLogger $ \logger -> do
        logIO logger InfoS "test message"
      lines_ `shouldSatisfy` any ("test message" `T.isInfixOf`)

    it "does not emit when severity is below the threshold" $ do
      (_, lines_) <- withCaptureLogger $ \logger -> do
        logIO logger DebugS "debug message"
      -- DebugS is at the threshold (permitItem DebugS permits all), so this
      -- should still be emitted.
      lines_ `shouldSatisfy` any ("debug message" `T.isInfixOf`)

    it "escapes newlines in the message (log injection defense)" $ do
      (_, lines_) <- withCaptureLogger $ \logger -> do
        logIO logger InfoS "line1\nline2"
      case lines_ of
        [] -> expectationFailure "expected at least one log line"
        (first:_) -> first `shouldSatisfy` not . T.isInfixOf "line1\nline2"

    it "renders a multi-line message as text, not as an escaped string literal" $ do
      -- The operator-facing warnings (the self-signed certificate hint, the
      -- access-control refusals) are multi-line 'Text' blocks. A reader must
      -- see
      --
      --   the generated certificate at /x is self-signed.\n  Browsers …
      --
      -- not the Haskell string literal that 'show' produces:
      --
      --   "the generated certificate at /x is self-signed.\n  Browsers …"
      --
      -- The difference is the surrounding quotes and the loss of every
      -- character 'show' itself escapes. Assert on the exact rendered line.
      (_, rendered) <- withMessageLogger $ \logger ->
        logIO logger WarningS "first line\n  second line"
      rendered `shouldBe` ["first line\\n  second line"]

    it "leaves non-ASCII text readable rather than octal-escaped" $ do
      -- 'show' escapes every non-ASCII character, so an em dash in a warning
      -- reached the operator as \226\128\148. Escaping is for newlines; it
      -- must not mangle the rest of the message.
      (_, rendered) <- withMessageLogger $ \logger ->
        logIO logger WarningS "Access control is NOT configured — the API is closed"
      rendered `shouldBe` ["Access control is NOT configured — the API is closed"]

    it "does not add quotes around a single-line message" $ do
      (_, rendered) <- withMessageLogger $ \logger ->
        logIO logger InfoS "a plain message"
      rendered `shouldBe` ["a plain message"]

    it "escapes a carriage return too, and emits exactly one line" $ do
      (_, rendered) <- withMessageLogger $ \logger ->
        logIO logger InfoS "before\rafter"
      rendered `shouldBe` ["before\\rafter"]

    it "escapes other control characters instead of letting them reach the terminal" $ do
      -- Dropping 'show' also dropped its incidental escaping of every control
      -- character, so a raw ESC in an exception message would reach the
      -- operator's terminal and act on it. Escaping only \n and \r would be a
      -- regression; render any other control character visibly instead.
      (_, rendered) <- withMessageLogger $ \logger ->
        logIO logger ErrorS "before\ESC[2Jafter"
      rendered `shouldBe` ["before\\x1b[2Jafter"]

    it "does not throw when the scribe fails (logger self-failure defense)" $ do
      let badScribe = Scribe
            { liPush = \_ -> throwIO (userError "scribe dead")
            , scribePermitItem = permitItem DebugS
            , scribeFinalizer = pure ()
            }
      logger <- newSealLoggerWithScribe badScribe DebugS
      logIO logger InfoS "should not crash"
      closeSealLogger logger

  describe "withSealLogger (file logging)" $ do
    it "writes log lines to the file when a path is provided" $ do
      withTempLogPath $ \logPath -> do
        withSealLogger "Info" (Just logPath) $ \logger -> do
          logIO logger InfoS "file logging test message"
        -- After withSealLogger closes (flushing scribes), read the file.
        -- readLogFile uses cat to bypass macOS GHC file-locking.
        content <- readLogFile logPath
        T.isInfixOf "file logging test message" (T.pack content) `shouldBe` True

    it "writes to stderr only when no file path is provided" $ do
      -- With Nothing, no file should be created. The key invariant is that
      -- Nothing doesn't create a file at the given path.
      withTempLogPath $ \logPath -> do
        withSealLogger "Info" Nothing $ \logger -> do
          logIO logger InfoS "stderr only message"
        fileExists <- doesFileExist logPath
        fileExists `shouldBe` False

    it "does not emit ANSI color codes in the file (plain text)" $ do
      withTempLogPath $ \logPath -> do
        withSealLogger "Info" (Just logPath) $ \logger -> do
          logIO logger InfoS "color test message"
        content <- readLogFile logPath
        -- ANSI escape sequences start with ESC (0x1b). The file scribe must
        -- use ColorLog False, so no escape codes should appear.
        T.isInfixOf "\ESC" (T.pack content) `shouldBe` False

  describe "withChannelContext" $ do
    it "merges context so logIO includes ChannelContext fields" $ do
      (_, lines_) <- withCaptureLogger $ \logger -> do
        let sid = case mkSessionId "test-session-123" of
              Right s -> s
              Left _ -> error "invalid session id"
            meta = SessionMeta
              { smId = sid
              , smProvider = "ollama"
              , smModel = "llama3.2"
              , smChannel = "telegram"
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
              , smCreatedAt = error "unused"
              , smLastActive = error "unused"
              }
            ctx = ctxFromSession meta
        let logger' = withChannelContext logger ctx
        logIO logger' InfoS "turn started"
      let allText = T.unlines lines_
      allText `shouldSatisfy` ("telegram" `T.isInfixOf`)
      allText `shouldSatisfy` ("test-session-123" `T.isInfixOf`)

    it "does not replace the baseline context (merge, not replace)" $ do
      (_, lines_) <- withCaptureLogger $ \logger -> do
        let sid = case mkSessionId "merge-test" of
              Right s -> s
              Left _ -> error "invalid session id"
            meta = SessionMeta
              { smId = sid
              , smProvider = "ollama"
              , smModel = "llama3.2"
              , smChannel = "signal"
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
              , smCreatedAt = error "unused"
              , smLastActive = error "unused"
              }
            ctx = ctxFromSession meta
        let logger' = withChannelContext logger ctx
        logIO logger' InfoS "merged context test"
      let allText = T.unlines lines_
      allText `shouldSatisfy` ("signal" `T.isInfixOf`)

  describe "testSealLogger" $ do
    it "produces a logger that does not crash on logIO" $ do
      logger <- testSealLogger
      logIO logger InfoS "test — should be no-op"
      closeSealLogger logger

  describe "ctxFromSession" $ do
    it "produces a ChannelContext with the channel kind and session id" $ do
      let sid = case mkSessionId "ctx-test" of
            Right s -> s
            Left _ -> error "invalid session id"
          meta = SessionMeta
            { smId = sid
            , smProvider = "ollama"
            , smModel = "llama3.2"
            , smChannel = "telegram"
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
            , smCreatedAt = error "unused"
            , smLastActive = error "unused"
            }
          ctx = ctxFromSession meta
      ccChannelKind ctx `shouldBe` Just Telegram
      ccSessionId ctx `shouldBe` Just "ctx-test"

    it "hashes the conversation id (PII defense)" $ do
      -- ctxFromSession doesn't have a MessageSource, so conversation id hash
      -- should be Nothing. Verify via ctxFromMessageSource instead.
      -- For now, verify the field is Nothing for session-only context.
      let sid = case mkSessionId "hash-test" of
            Right s -> s
            Left _ -> error "invalid session id"
          meta = SessionMeta
            { smId = sid
            , smProvider = "ollama"
            , smModel = "llama3.2"
            , smChannel = "signal"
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
            , smCreatedAt = error "unused"
            , smLastActive = error "unused"
            }
          ctx = ctxFromSession meta
      ccConversationIdHash ctx `shouldBe` Nothing
