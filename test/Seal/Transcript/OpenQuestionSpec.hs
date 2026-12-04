{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
module Seal.Transcript.OpenQuestionSpec (spec) where

import Data.Aeson (object)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Time (getCurrentTime)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Core.Types (OpName (..), ToolCallId (..), mkSystemSessionId)
import Seal.Gateway.Broadcast (restoreOpenQuestions)
import Seal.Gateway.StreamBroker (addLiveTurn, needsYouSessions, newStreamBroker)
import Seal.Handles.Transcript
import Seal.Providers.Class (ContentBlock (..), Message, pattern Message, Role (..), ToolResultPart (..))
import Seal.Transcript.Entries
import Seal.Transcript.OpenQuestion

asked, answered, otherTool :: [Message]
asked = [Message User [CbText "go"], Message Assistant [CbText "hm", call (OpName "ASK_HUMAN")]]
answered = asked <> [Message User [CbToolResult (ToolCallId "c1") [TrpText "yes"] False]]
otherTool = [Message User [CbText "go"], Message Assistant [call (OpName "FILE_READ")]]

call :: OpName -> ContentBlock
call name = CbToolUse (ToolCallId "c1") name (object [])

save :: FilePath -> [Message] -> IO ()
save dir msgs = do
  createDirectoryIfMissing True dir
  now <- getCurrentTime
  withIndexedTranscript dir $ \h -> itwRecordAndAck h $ IndexedTranscriptWrite msgs EntryRecord
    { erId = "e1", erTimestamp = now, erKind = EKResponse, erConvLen = length msgs
    , erEnvelope = Nothing, erUsage = Nothing, erStop = Nothing
    , erDurationMs = Nothing, erHarness = Nothing, erCorrelation = Nothing
    , erMeta = Map.empty }

spec :: Spec
spec = describe "Seal.Transcript.OpenQuestion" $ do
  describe "waitsForAnswer" $ do
    it "is True when the agent's question is the newest message" $
      waitsForAnswer asked `shouldBe` True
    it "is False once it was answered, for other tools, and for no messages" $
      map waitsForAnswer [answered, otherTool, []] `shouldBe` [False, False, False]

  it "lists the saved sessions that wait, leaving out the rest" $
    withSystemTempDirectory "seal-openq" $ \root -> do
      save (root </> "asked") asked
      save (root </> "answered") answered
      createDirectoryIfMissing True (root </> "empty")
      sessionsWaitingForAnswer root `shouldReturn` Set.fromList ["asked"]
      sessionsWaitingForAnswer (root </> "missing") `shouldReturn` Set.empty

  it "a session left asking needs the person until its next turn" $
    withSystemTempDirectory "seal-openq" $ \root -> do
      save (root </> "asked") asked
      broker <- newStreamBroker 4
      restoreOpenQuestions broker root
      let sid = mkSystemSessionId "asked"
      needsYouSessions broker `shouldReturn` Set.singleton sid
      _ <- addLiveTurn broker sid "t_1"
      needsYouSessions broker `shouldReturn` Set.empty
