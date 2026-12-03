{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
module Seal.Transcript.InFlightSpec (spec) where

import Control.Exception (ErrorCall (..), throwIO, try)
import Data.Aeson (Result (..), fromJSON, object, (.=))
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Time (getCurrentTime)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Core.Types (OpName (..), ToolCallId (..))
import Seal.Handles.Transcript
import Seal.Providers.Class (ContentBlock (..), pattern Message, Role (..))
import Seal.Transcript.Entries
import Seal.Transcript.InFlight
import Seal.Transcript.TurnFailure

-- | A session directory whose transcript holds one user message, like a turn
-- that stored the person's message and then died.
seedAskedSession :: FilePath -> IO ()
seedAskedSession dir = do
  createDirectoryIfMissing True dir
  now <- getCurrentTime
  let entry = EntryRecord
        { erId = "req-1", erTimestamp = now, erKind = EKRequest, erConvLen = 1
        , erEnvelope = Nothing, erUsage = Nothing, erStop = Nothing
        , erDurationMs = Nothing, erHarness = Nothing, erCorrelation = Nothing
        , erMeta = Map.empty }
  withIndexedTranscript dir $ \h ->
    itwRecordAndAck h (IndexedTranscriptWrite [Message User [CbText "slow: write a long report"]] entry)

entriesOf :: FilePath -> IO [EntryRecord]
entriesOf dir = withIndexedTranscript dir itwReadEntries

failureOf :: EntryRecord -> Maybe TurnFailure
failureOf e = case fromJSON <$> Map.lookup "failure" (erMeta e) of
  Just (Success f) -> Just f
  _ -> Nothing

-- | Like 'seedAskedSession', with the agent's reply asking the person something.
seedQuestion :: FilePath -> IO ()
seedQuestion dir = do
  seedAskedSession dir
  now <- getCurrentTime
  withIndexedTranscript dir $ \h -> do
    prior <- itwReadConversation h
    let ask = Message Assistant [CbToolUse (ToolCallId "c1") (OpName "ASK_HUMAN") (object ["question" .= ("Go on?" :: Text)])]
        entry = EntryRecord
          { erId = "res-1", erTimestamp = now, erKind = EKResponse, erConvLen = 2
          , erEnvelope = Nothing, erUsage = Nothing, erStop = Nothing
          , erDurationMs = Nothing, erHarness = Nothing, erCorrelation = Nothing
          , erMeta = Map.empty }
    itwRecordAndAck h (IndexedTranscriptWrite (prior <> [ask]) entry)

spec :: Spec
spec = describe "Seal.Transcript.InFlight" $ do
  describe "withTurnInFlight" $ do
    it "marks the turn in flight while it runs and clears it when it returns" $
      withSystemTempDirectory "seal-inflight" $ \dir -> do
        during <- withTurnInFlight dir (doesFileExist (turnInFlightPath dir))
        during `shouldBe` True
        doesFileExist (turnInFlightPath dir) `shouldReturn` False

    it "clears the mark when the turn throws" $
      withSystemTempDirectory "seal-inflight" $ \dir -> do
        r <- try (withTurnInFlight dir (throwIO (ErrorCall "boom") :: IO ()))
        r `shouldBe` Left (ErrorCall "boom")
        doesFileExist (turnInFlightPath dir) `shouldReturn` False

  describe "repairInterruptedTurns" $ do
    it "writes one interrupted failure entry for a session left in flight" $
      withSystemTempDirectory "seal-inflight" $ \root -> do
        let dir = root </> "s1"
        seedAskedSession dir
        writeFile (turnInFlightPath dir) "entry-abc"
        repaired <- repairInterruptedTurns root
        map fst repaired `shouldBe` ["s1"]
        es <- entriesOf dir
        map erHarness es `shouldBe` [Nothing, Just "turn-failure"]
        let failureEntry = last es
        erId failureEntry `shouldBe` "entry-abc"
        tfCause <$> failureOf failureEntry `shouldBe` Just CauseInterrupted
        tfHeadline <$> failureOf failureEntry `shouldBe` Just "the turn was cut off when Seal stopped"
        doesFileExist (turnInFlightPath dir) `shouldReturn` False
        -- The model is told on the next turn: one conversation line after the message.
        conv <- withIndexedTranscript dir itwReadConversation
        length conv `shouldBe` 2

    it "writes nothing more on a second start" $
      withSystemTempDirectory "seal-inflight" $ \root -> do
        let dir = root </> "s1"
        seedAskedSession dir
        writeFile (turnInFlightPath dir) "entry-abc"
        _ <- repairInterruptedTurns root
        again <- repairInterruptedTurns root
        again `shouldBe` []
        length <$> entriesOf dir `shouldReturn` 2

    it "does not write the entry twice when the last start stopped before clearing the mark" $
      withSystemTempDirectory "seal-inflight" $ \root -> do
        let dir = root </> "s1"
        seedAskedSession dir
        writeFile (turnInFlightPath dir) "entry-abc"
        _ <- repairInterruptedTurns root
        -- As if the process died after the entry and before the mark went.
        writeFile (turnInFlightPath dir) "entry-abc"
        _ <- repairInterruptedTurns root
        length <$> entriesOf dir `shouldReturn` 2
        doesFileExist (turnInFlightPath dir) `shouldReturn` False

    it "records no failure for a turn that only waited for the person's answer" $
      withSystemTempDirectory "seal-inflight" $ \root -> do
        let dir = root </> "s1"
        seedQuestion dir
        writeFile (turnInFlightPath dir) "entry-abc"
        repaired <- repairInterruptedTurns root
        repaired `shouldBe` []
        map erHarness <$> entriesOf dir `shouldReturn` [Nothing, Nothing]
        doesFileExist (turnInFlightPath dir) `shouldReturn` False

    it "leaves a session that finished its turn alone" $
      withSystemTempDirectory "seal-inflight" $ \root -> do
        let dir = root </> "s2"
        seedAskedSession dir
        repaired <- repairInterruptedTurns root
        repaired `shouldBe` []
        length <$> entriesOf dir `shouldReturn` 1

    it "is a no-op when there is no sessions directory" $
      withSystemTempDirectory "seal-inflight" $ \root ->
        repairInterruptedTurns (root </> "missing") `shouldReturn` []

  describe "the interrupted cause" $
    it "round-trips through its wire tag" $ do
      causeWire CauseInterrupted `shouldBe` "interrupted"
      parseCause "interrupted" `shouldBe` CauseInterrupted
