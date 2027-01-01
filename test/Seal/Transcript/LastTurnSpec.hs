{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
module Seal.Transcript.LastTurnSpec (spec) where

import Data.Aeson qualified as A
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Time (UTCTime, getCurrentTime)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Handles.Transcript
import Seal.Providers.Class (ContentBlock (..), pattern Message, Role (..))
import Seal.Transcript.Entries
import Seal.Transcript.InFlight
import Seal.Transcript.LastTurn
import Seal.Transcript.TurnFailure

entry :: UTCTime -> EntryKind -> Maybe Text -> EntryRecord
entry now kind harness = EntryRecord
  { erId = "", erTimestamp = now, erKind = kind, erConvLen = 1
  , erEnvelope = Nothing, erUsage = Nothing, erStop = Nothing
  , erDurationMs = Nothing, erHarness = harness, erCorrelation = Nothing
  , erMeta = Map.empty }

failure :: TurnFailure
failure = TurnFailure "the model provider returned an error" CauseProviderError "abc12345"

-- | One turn: the person's message, then either a reply or a failure.
turn :: FilePath -> Bool -> IO ()
turn dir failed = do
  createDirectoryIfMissing True dir
  now <- getCurrentTime
  withIndexedTranscript dir $ \h -> do
    prior <- itwReadConversation h
    let asked = prior <> [Message User [CbText "hello"]]
    itwRecordAndAck h (IndexedTranscriptWrite asked (entry now EKRequest Nothing))
    if failed
      then recordTurnFailureEntry h "" now failure
      else itwRecordAndAck h
        (IndexedTranscriptWrite (asked <> [Message Assistant [CbText "hi"]]) (entry now EKResponse Nothing))

spec :: Spec
spec = describe "Seal.Transcript.LastTurn" $ do
  describe "lastTurnFailed" $ do
    it "is False for a session with no turns" $
      lastTurnFailed [] `shouldBe` False

    it "is True when the newest turn ended in a failure" $ do
      now <- getCurrentTime
      lastTurnFailed
        [ entry now EKRequest Nothing, entry now EKResponse Nothing
        , entry now EKRequest Nothing, entry now EKHarness (Just "turn-failure") ]
        `shouldBe` True

    it "is False once a later turn got a reply" $ do
      now <- getCurrentTime
      lastTurnFailed
        [ entry now EKRequest Nothing, entry now EKHarness (Just "turn-failure")
        , entry now EKRequest Nothing, entry now EKResponse Nothing ]
        `shouldBe` False

    it "is True for a turn that failed after a tool step got a reply" $ do
      now <- getCurrentTime
      lastTurnFailed
        [ entry now EKRequest Nothing, entry now EKResponse Nothing
        , entry now EKHarness (Just "turn-failure") ]
        `shouldBe` True

    it "ignores other harness entries written after the failure" $ do
      now <- getCurrentTime
      lastTurnFailed
        [ entry now EKRequest Nothing, entry now EKHarness (Just "turn-failure")
        , entry now EKHarness (Just "subagent-completion"), entry now EKCompaction Nothing ]
        `shouldBe` True

  describe "sessionsWithFailedLastTurn" $ do
    it "lists the sessions whose saved last turn failed" $
      withSystemTempDirectory "seal-lastturn" $ \root -> do
        turn (root </> "fail-then-ok") True
        turn (root </> "fail-then-ok") False
        turn (root </> "ok-then-fail") False
        turn (root </> "ok-then-fail") True
        turn (root </> "ok") False
        createDirectoryIfMissing True (root </> "empty")
        sessionsWithFailedLastTurn root `shouldReturn` Set.fromList ["ok-then-fail"]

    it "counts a turn cut off when Seal stopped, once it is recorded at start-up" $
      withSystemTempDirectory "seal-lastturn" $ \root -> do
        let dir = root </> "cut-off"
        turn dir False
        now <- getCurrentTime
        withIndexedTranscript dir $ \h -> do
          prior <- itwReadConversation h
          itwRecordAndAck h (IndexedTranscriptWrite (prior <> [Message User [CbText "slow"]]) (entry now EKRequest Nothing))
        writeFile (turnInFlightPath dir) "entry-abc"
        _ <- repairInterruptedTurns root
        sessionsWithFailedLastTurn root `shouldReturn` Set.fromList ["cut-off"]

    it "is empty when there is no sessions folder" $
      withSystemTempDirectory "seal-lastturn" $ \root ->
        sessionsWithFailedLastTurn (root </> "missing") `shouldReturn` Set.empty

  describe "sessionLastTurnFailed" $
    it "follows the session's newest turn" $
      withSystemTempDirectory "seal-lastturn" $ \root -> do
        let dir = root </> "s"
        turn dir True
        sessionLastTurnFailed dir `shouldReturn` True
        turn dir False
        sessionLastTurnFailed dir `shouldReturn` False

  describe "lastTurnCause / sessionLastTurnCause" $ do
    it "names the cause of the newest failed turn from the closed vocabulary" $ do
      now <- getCurrentTime
      let failedEntry = (entry now EKHarness (Just "turn-failure"))
            { erMeta = Map.fromList
                [ ("headline", A.String (tfHeadline failure))
                , ("failure", A.toJSON failure) ] }
      lastTurnCause [entry now EKRequest Nothing, failedEntry]
        `shouldBe` Just CauseProviderError

    it "is Nothing when the newest turn ended well" $ do
      now <- getCurrentTime
      lastTurnCause
        [ entry now EKRequest Nothing
        , entry now EKHarness (Just "turn-failure")
        , entry now EKRequest Nothing
        , entry now EKResponse Nothing ]
        `shouldBe` Nothing

    it "is Nothing when the failure entry carries no decodable cause" $ do
      now <- getCurrentTime
      lastTurnCause [ entry now EKRequest Nothing, entry now EKHarness (Just "turn-failure") ]
        `shouldBe` Nothing

    it "reads it from the session's transcript" $
      withSystemTempDirectory "seal-lastturn-cause" $ \root -> do
        let dir = root </> "s"
        turn dir True
        sessionLastTurnCause dir `shouldReturn` Just CauseProviderError
        turn dir False
        sessionLastTurnCause dir `shouldReturn` Nothing
