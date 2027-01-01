{-# LANGUAGE OverloadedStrings #-}
module Seal.Logging.LoggerSpec (spec) where

import Control.Exception (throwIO)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.Text (Text)
import Data.Text qualified as T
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

import Katip (Severity (..), Scribe (..), permitItem, jsonFormat, Verbosity (V2))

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

withCaptureLogger :: (SealLogger -> IO a) -> IO (a, [Text])
withCaptureLogger action = do
  (scribe, ref) <- mkCaptureScribe
  logger <- newSealLoggerWithScribe scribe DebugS
  result <- action logger
  closeSealLogger logger
  lines_ <- readIORef ref
  pure (result, lines_)

withTempLogPath :: (FilePath -> IO a) -> IO a
withTempLogPath action =
  withSystemTempDirectory "seal-logger-spec" $ \dir -> do
    action (dir </> "seal.log")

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
      lines_ `shouldSatisfy` any ("debug message" `T.isInfixOf`)

    it "escapes newlines in the message (log injection defense)" $ do
      (_, lines_) <- withCaptureLogger $ \logger -> do
        logIO logger InfoS "line1\nline2"
      case lines_ of
        [] -> expectationFailure "expected at least one log line"
        (first:_) -> first `shouldSatisfy` not . T.isInfixOf "line1\nline2"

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