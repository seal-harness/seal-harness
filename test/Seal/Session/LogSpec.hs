{-# LANGUAGE OverloadedStrings #-}
module Seal.Session.LogSpec (spec) where

import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Text (Text)
import Data.Text qualified as T
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Katip (Severity (..), Scribe (..), jsonFormat, permitItem, Verbosity (V2))

import Seal.Core.Types (mkSessionId)
import Seal.Logging.Global (setGlobalLogger, unsetGlobalLogger)
import Seal.Logging.Logger (closeSealLogger, newSealLoggerWithScribe)
import Seal.Session.Log

spec :: Spec
spec = describe "Seal.Session.Log" $ do

  it "appendSessionLog Nothing is a no-op (no file written)" $
    withSystemTempDirectory "seal-log" $ \tmp -> do
      let path = tmp </> "seal.log"
      appendSessionLog Nothing "INFO" "hello"
      doesFileExist path `shouldReturn` False

  it "appendSessionLog Just writes a timestamped line to the file" $
    withSystemTempDirectory "seal-log" $ \tmp -> do
      let path = tmp </> "seal.log"
      appendSessionLog (Just path) "INFO" "hello world"
      doesFileExist path `shouldReturn` True

  it "appendSessionLog is append-only (multiple calls accumulate)" $
    withSystemTempDirectory "seal-log" $ \tmp -> do
      let path = tmp </> "seal.log"
      appendSessionLog (Just path) "TURN" "start"
      appendSessionLog (Just path) "TURN" "end"
      appendSessionLog (Just path) "ERROR" "boom"
      content <- readFile path
      length (lines content) `shouldBe` 3
      -- Each line has the [LEVEL] tag
      content `shouldContain` "[TURN]"
      content `shouldContain` "[ERROR]"

  it "appendSessionLog swallows IO errors (best-effort, never throws)" $
    withSystemTempDirectory "seal-log" $ \tmp -> do
      let path = tmp </> "nonexistent_subdir" </> "seal.log"
      appendSessionLog (Just path) "INFO" "should not throw"
      doesFileExist path `shouldReturn` False

  it "logTurnStart writes a TURN start line with turn count" $
    withSystemTempDirectory "seal-log" $ \tmp -> do
      let path = tmp </> "seal.log"
      logTurnStart (Just path) 12
      content <- readFile path
      content `shouldContain` "[TURN]"
      content `shouldContain` "start"
      content `shouldContain` "12"

  it "logTurnError writes an ERROR line with the exception text" $
    withSystemTempDirectory "seal-log" $ \tmp -> do
      let path = tmp </> "seal.log"
      logTurnError (Just path) "some exception: divide by zero"
      content <- readFile path
      content `shouldContain` "[ERROR]"
      content `shouldContain` "turn failed"
      content `shouldContain` "divide by zero"

  it "logMaxTurns writes a WARN line" $
    withSystemTempDirectory "seal-log" $ \tmp -> do
      let path = tmp </> "seal.log"
      logMaxTurns (Just path)
      content <- readFile path
      content `shouldContain` "[WARN]"
      content `shouldContain` "too many tool turns"

  describe "context truncation" $ do
    let sid = either (error "sid") id (mkSessionId "20261219-225206-751")
        event = TruncationEvent
          { _truncationEvent_session = sid
          , _truncationEvent_model = "deepseek-v4.1-flash:1214"
          , _truncationEvent_window = 1000000
          , _truncationEvent_estimated = 1200000
          , _truncationEvent_budget = 903680
          , _truncationEvent_messages = 2681
          , _truncationEvent_kept = 20
          }

    it "writes a WARN line naming the session, model and figures" $
      withSystemTempDirectory "seal-log" $ \tmp -> do
        let path = tmp </> "seal.log"
        logContextTruncation (Just path) event
        content <- readFile path
        content `shouldContain` "[WARN]"
        content `shouldContain` "20261219-225206-751"
        content `shouldContain` "deepseek-v4.1-flash:1214"
        content `shouldContain` "1000000"
        content `shouldContain` "1200000"
        content `shouldContain` "903680"
        content `shouldContain` "2681"
        content `shouldContain` "20"

    it "also warns on the process-global logger, with the session id" $
      withSystemTempDirectory "seal-log" $ \tmp -> do
        let path = tmp </> "seal.log"
        (_, lines_) <- withCaptureGlobalLogger' (logContextTruncation (Just path) event)
        let allText = T.unlines lines_
        allText `shouldSatisfy` T.isInfixOf "20261219-225206-751"
        allText `shouldSatisfy` T.isInfixOf "truncat"

    it "writes nothing when the session log is disabled" $
      withSystemTempDirectory "seal-log" $ \tmp -> do
        let path = tmp </> "seal.log"
        (_, lines_) <- withCaptureGlobalLogger' (logContextTruncation Nothing event)
        -- The global warning still fires; no session log file is created.
        doesFileExist path `shouldReturn` False
        T.unlines lines_ `shouldSatisfy` T.isInfixOf "20261219-225206-751"

-- | A capture-logger wrapper, mirroring the one in RemoteSpec.
withCaptureGlobalLogger' :: IO a -> IO (a, [Text])
withCaptureGlobalLogger' action = do
  ref <- newIORef []
  let scribe = Scribe
        { liPush = \item -> do
            let rendered = jsonFormat False V2 item
            modifyIORef' ref (T.pack (show rendered) :)
        , scribePermitItem = permitItem DebugS
        , scribeFinalizer = pure ()
        }
  logger <- newSealLoggerWithScribe scribe DebugS
  setGlobalLogger logger
  result <- action
  closeSealLogger logger
  lines_ <- readIORef ref
  unsetGlobalLogger
  pure (result, reverse lines_)
