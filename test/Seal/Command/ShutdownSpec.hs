{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeApplications #-}
module Seal.Command.ShutdownSpec (spec) where

import Control.Concurrent (myThreadId)
import Control.Exception (AsyncException (..), try)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.Text (Text)
import Data.Text qualified as T
import System.Exit (ExitCode (..))
import Test.Hspec

import Katip (Severity (..), Scribe (..), permitItem, jsonFormat, Verbosity (V2))

import Seal.Agent.Def.Types (AgentDefId (..), mkAgentDefId)
import Seal.Agent.Runtime.Delegation (SubagentId (..))
import Seal.Agent.Runtime.Registry
  ( AgentRuntime, newAgentRuntime, registerRunningAgent, listAgents )
import Data.ByteString qualified as BS

import Seal.Command.Shutdown
  ( decodeSigtermSender, handleServeInterrupt, isLiveSubagent
  , renderLiveSubagents, shutdownExitCode, shutdownHeadline, sigtermMarker )
import Seal.Core.Types (SessionId, mkSystemSessionId)
import Seal.Logging.Logger (SealLogger, closeSealLogger, newSealLoggerWithScribe)

sampleDefId :: AgentDefId
sampleDefId = case mkAgentDefId "reviewer" of
  Right aid -> aid
  Left _    -> AgentDefId "reviewer"

parentSession :: SessionId
parentSession = mkSystemSessionId "20260101-000000-001"

childSession :: SessionId
childSession = mkSystemSessionId "20260101-000100-002"

mkCaptureScribe :: IO (Scribe, IORef [Text])
mkCaptureScribe = do
  ref <- newIORef []
  let scribe = Scribe
        { liPush = \item ->
            let rendered = jsonFormat False V2 item
            in modifyIORef' ref (T.pack (show rendered) :)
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

registerSampleChild :: AgentRuntime -> IO ()
registerSampleChild rt = do
  tid <- myThreadId
  registerRunningAgent rt sampleDefId (SubagentId "reviewer-deadbeef")
    parentSession childSession 1 tid

spec :: Spec
spec = describe "Seal.Command.Shutdown" $ do
  describe "handleServeInterrupt" $ do
    it "logs a shutdown marker naming the live sub-agent, then exits 130" $ do
      rt <- newAgentRuntime
      registerSampleChild rt
      ref <- newIORef (Just rt)
      (exit, logs) <- withCaptureLogger $ \logger ->
        try @ExitCode (handleServeInterrupt logger ref UserInterrupt)
      exit `shouldBe` Left (ExitFailure 130)
      logs `shouldSatisfy` any ("SIGINT received (Ctrl-C)" `T.isInfixOf`)
      logs `shouldSatisfy` any
        ("1 live sub-agent will be killed with this process" `T.isInfixOf`)
      logs `shouldSatisfy` any ("reviewer-deadbeef" `T.isInfixOf`)
      logs `shouldSatisfy` any ("20260101-000100-002" `T.isInfixOf`)

    it "reports 'no live sub-agents' when the runtime has none" $ do
      rt <- newAgentRuntime
      ref <- newIORef (Just rt)
      (exit, logs) <- withCaptureLogger $ \logger ->
        try @ExitCode (handleServeInterrupt logger ref UserInterrupt)
      exit `shouldBe` Left (ExitFailure 130)
      logs `shouldSatisfy` any ("no live sub-agents" `T.isInfixOf`)

    it "says so when interrupted before the runtime existed" $ do
      ref <- newIORef Nothing
      (exit, logs) <- withCaptureLogger $ \logger ->
        try @ExitCode (handleServeInterrupt logger ref UserInterrupt)
      exit `shouldBe` Left (ExitFailure 130)
      logs `shouldSatisfy` any ("startup" `T.isInfixOf`)

    it "re-raises other async exceptions instead of swallowing them" $ do
      ref <- newIORef Nothing
      (raised, _logs) <- withCaptureLogger $ \logger ->
        try @AsyncException (handleServeInterrupt logger ref ThreadKilled)
      raised `shouldBe` Left ThreadKilled

  describe "renderLiveSubagents" $ do
    it "renders one line per live child with its id, sessions, depth and status" $ do
      rt <- newAgentRuntime
      registerSampleChild rt
      insts <- listAgents rt
      renderLiveSubagents insts `shouldBe`
        [ "  sub-agent reviewer-deadbeef parent=20260101-000000-001\
          \ child=20260101-000100-002 depth=1 status=running" ]

    it "counts only children whose worker thread is still alive" $ do
      rt <- newAgentRuntime
      registerSampleChild rt
      insts <- listAgents rt
      map isLiveSubagent insts `shouldBe` [True]

  describe "shutdownExitCode" $ do
    it "is 128 + SIGINT(2), so scripts see an interrupted server, not a clean exit" $
      shutdownExitCode `shouldBe` ExitFailure 130

  describe "shutdownHeadline" $ do
    it "keeps the SIGINT wording" $
      shutdownHeadline "SIGINT received (Ctrl-C)" 0
        `shouldBe` "SIGINT received (Ctrl-C); shutting down: no live sub-agents"

    it "names SIGTERM when the server was terminated by signal 15" $
      shutdownHeadline "SIGTERM received (signal 15)" 0
        `shouldSatisfy` ("SIGTERM received (signal 15)" `T.isInfixOf`)

    it "counts live sub-agents in the SIGTERM headline" $
      shutdownHeadline "SIGTERM received (signal 15)" 2
        `shouldSatisfy` ("2 live sub-agents will be killed" `T.isInfixOf`)

  describe "SIGTERM sender capture" $ do
    it "decodes the 12-byte little-endian signal, pid and uid record" $
      decodeSigtermSender (BS.pack [15,0,0,0, 0x39,0x30,0,0, 0xf5,0x01,0,0])
        `shouldBe` Just (15, 12345, 501)

    it "rejects a short record" $
      decodeSigtermSender (BS.pack [15,0,0,0]) `shouldBe` Nothing

    it "names the sender pid and uid in the log marker" $
      sigtermMarker 12345 501
        `shouldBe` "SIGTERM received (signal 15) from pid=12345 uid=501"
