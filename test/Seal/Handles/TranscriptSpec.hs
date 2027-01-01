{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
module Seal.Handles.TranscriptSpec (spec) where

import Control.Exception (try, evaluate, throwIO, fromException, SomeException)
import Data.Aeson (object, (.=))
import Data.Aeson qualified as Aeson
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BS8
import Data.Either (isLeft)
import Data.Maybe (isJust, isNothing)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (getCurrentTime, UTCTime)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Timeout (timeout)
import Test.Hspec

import Seal.Providers.Class
  ( ContentBlock (..), Message (..), pattern Message, Role (..), ToolResultPart (..)
  , ToolChoice (..), ToolDefinition (..) )
import Seal.Core.Types (OpName (..), ToolCallId (..), ModelId (..))
import Seal.Transcript.Entries
  ( EntryKind (..), EntryRecord (..), EnvelopeDelta (..), emptyEnvelopeDelta )
import Seal.Transcript.Types
import Seal.Handles.Transcript
import Seal.Transcript.TurnFailure (FailureCause (..), classify, tfCause)

mkEntry :: IO TranscriptEntry
mkEntry = do
  now <- getCurrentTime
  pure TranscriptEntry
    { teId = "e1"
    , teTimestamp = now
    , teModel = Nothing
    , teDirection = Request
    , tePayload = object ["x" .= (1 :: Int)]
    , teDurationMs = Nothing
    , teCorrelation = Nothing
    , teConvLen = Nothing
    , teMeta = Map.empty
    }

mkEntryRecord :: Int -> IO EntryRecord
mkEntryRecord convLen = do
  now <- getCurrentTime
  pure EntryRecord
    { erId = "r1"
    , erTimestamp = now
    , erKind = EKRequest
    , erConvLen = convLen
    , erEnvelope = Just emptyEnvelopeDelta
    , erUsage = Nothing
    , erStop = Nothing
    , erDurationMs = Nothing
    , erHarness = Nothing
    , erCorrelation = Nothing
    , erMeta = Map.empty
    }

mkEntryRecordAt :: UTCTime -> EntryKind -> Int -> Maybe EnvelopeDelta -> EntryRecord
mkEntryRecordAt ts kind convLen env = EntryRecord
  { erId = "r1"
  , erTimestamp = ts
  , erKind = kind
  , erConvLen = convLen
  , erEnvelope = env
  , erUsage = Nothing
  , erStop = Nothing
  , erDurationMs = Nothing
  , erHarness = Nothing
  , erCorrelation = Nothing
  , erMeta = Map.empty
  }

mkCompletionEntry :: Int -> IO EntryRecord
mkCompletionEntry injected = do
  now <- getCurrentTime
  pure EntryRecord
    { erId = "h1"
    , erTimestamp = now
    , erKind = EKHarness
    , erConvLen = injected
    , erEnvelope = Nothing
    , erUsage = Nothing
    , erStop = Nothing
    , erDurationMs = Nothing
    , erHarness = Just completionHarnessTag
    , erCorrelation = Nothing
    , erMeta = Map.empty
    }

bulkMessage :: Int -> Message
bulkMessage n = Message User [CbText (T.replicate n "x")]

spec :: Spec
spec = describe "Seal.Handles.Transcript" $ do
  describe "recordSessionNoticeEntry (the context-window notice)" $ do
    it "writes one zero-delta EKHarness entry carrying sessionNotice" $ do
      (h, readState) <- fakeIndexedTranscript
      recordSessionNoticeEntry h "Request not sent: no choice was made."
      (conv, entries) <- readState
      length conv `shouldBe` 0
      length entries `shouldBe` 1
      case entries of
        [e] -> do
          erKind e `shouldBe` EKHarness
          erConvLen e `shouldBe` 0
          erHarness e `shouldBe` Just "session-notice"
          Map.lookup "sessionNotice" (erMeta e)
            `shouldBe` Just (Aeson.String "Request not sent: no choice was made.")
        _ -> expectationFailure "expected one entry"

    it "does not move the cursor: a later write with convLen N keeps it N" $ do
      (h, readState) <- fakeIndexedTranscript
      let msg = Message User [CbText "hi"]
      e1 <- mkEntryRecordAtAt EKRequest 1
      itwRecordAndAck h (IndexedTranscriptWrite [msg] e1)
      recordSessionNoticeEntry h "notice"
      e2 <- mkEntryRecordAtAt EKResponse 2
      itwRecordAndAck h (IndexedTranscriptWrite [msg, msg] e2)
      (conv, entries) <- readState
      length conv `shouldBe` 2
      length entries `shouldBe` 3
      map erConvLen entries `shouldBe` [1, 0, 2]

    it "a notice survives a fresh readEntries (reload/restart)" $ do
      withSystemTempDirectory "seal-notice" $ \dir ->
        withIndexedTranscript dir $ \h -> do
          recordSessionNoticeEntry h "the notice sentence"
          entries <- readEntries (dir </> "entries.jsonl")
          case entries of
            [e] -> Map.lookup "sessionNotice" (erMeta e)
                     `shouldBe` Just (Aeson.String "the notice sentence")
            _ -> expectationFailure "expected the notice entry on re-read"

  describe "legacy single-file" $ do
    it "recordAndAck durably appends one JSONL line per entry" $
      withSystemTempDirectory "seal-tx" $ \dir -> do
        let path = dir </> "transcript.jsonl"
        e <- mkEntry
        withTranscript path $ \h -> do
          recordAndAck h e
          recordAndAck h e
        contents <- BS8.readFile path
        length (BS8.lines contents) `shouldBe` 2

    it "drains a recordAsync entry queued just before scope exit" $
      withSystemTempDirectory "seal-tx" $ \dir -> do
        let path = dir </> "transcript.jsonl"
        e <- mkEntry
        withTranscript path $ \h ->
          recordAsync h e
        contents <- BS8.readFile path
        length (BS8.lines contents) `shouldBe` 1

    it "fakeTranscript records invocation order for assertions" $ do
      (h, readLog) <- fakeTranscript
      e <- mkEntry
      recordAndAck h e
      logged <- readLog
      map teId logged `shouldBe` ["e1"]

  describe "indexed transcript format" $ do
    it "writes conversation.jsonl and entries.jsonl with one line each per write" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        e <- mkEntryRecord 1
        let conv = [Message User [CbText "hello"]]
        withIndexedTranscript dir $ \h -> do
          itwRecordAndAck h (IndexedTranscriptWrite conv e)
        convContents <- BS8.readFile (dir </> "conversation.jsonl")
        entriesContents <- BS8.readFile (dir </> "entries.jsonl")
        length (BS8.lines convContents) `shouldBe` 1
        length (BS8.lines entriesContents) `shouldBe` 1

    it "grows conversation.jsonl by deltas across turns" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        e1 <- mkEntryRecord 1
        e2 <- mkEntryRecord 2
        let turn1 = [Message User [CbText "a"]]
            turn2 = turn1 <> [Message Assistant [CbText "b"]]
        withIndexedTranscript dir $ \h -> do
          itwRecordAndAck h (IndexedTranscriptWrite turn1 e1)
          itwRecordAndAck h (IndexedTranscriptWrite turn2 e2)
        convContents <- BS8.readFile (dir </> "conversation.jsonl")
        length (BS8.lines convContents) `shouldBe` 2

    it "redacts CbToolResult parts from secret-producing opcodes so secret values never reach disk" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        e <- mkEntryRecord 2
        let secret = TrpText "super-secret-api-key"
            toolUse = Message Assistant [CbToolUse (ToolCallId "tc1") (OpName "SECRET_MANAGE") (object [])]
            resultMsg = Message User [CbToolResult (ToolCallId "tc1") [secret] False]
        withIndexedTranscript dir $ \h -> do
          itwSetSecretOps h (Set.fromList [OpName "SECRET_MANAGE"])
          itwRecordAndAck h (IndexedTranscriptWrite [toolUse, resultMsg] e)
        convContents <- BS8.readFile (dir </> "conversation.jsonl")
        BS8.unpack convContents `shouldNotContain` "super-secret-api-key"
        BS8.unpack convContents `shouldContain` "<redacted:secret>"

    it "does NOT redact CbToolResult parts from non-secret opcodes (e.g. SHELL_EXEC)" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        e <- mkEntryRecord 2
        let output = TrpText "total used free\n4096 2048 2048"
            toolUse = Message Assistant [CbToolUse (ToolCallId "tc1") (OpName "SHELL_EXEC") (object ["command" .= ("free -h" :: String)])]
            resultMsg = Message User [CbToolResult (ToolCallId "tc1") [output] False]
        withIndexedTranscript dir $ \h -> do
          itwSetSecretOps h (Set.fromList [OpName "SECRET_MANAGE"])
          itwRecordAndAck h (IndexedTranscriptWrite [toolUse, resultMsg] e)
        convContents <- BS8.readFile (dir </> "conversation.jsonl")
        BS8.unpack convContents `shouldContain` "total used free"
        BS8.unpack convContents `shouldNotContain` "<redacted:secret>"

    it "readConversation / readEntries round-trip the written data" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        e <- mkEntryRecord 2
        let conv = [Message User [CbText "hi"], Message Assistant [CbText "bye"]]
        withIndexedTranscript dir $ \h -> do
          itwRecordAndAck h (IndexedTranscriptWrite conv e)
          msgs <- itwReadConversation h
          case msgs of
            (m : _) -> msgRole m `shouldBe` User
            []      -> expectationFailure "no messages read back"
        withIndexedTranscript dir $ \h -> do
          es <- itwReadEntries h
          case es of
            (r : _) -> erId r `shouldBe` "r1"
            []      -> expectationFailure "no entries read back"

    it "fakeIndexedTranscript records writes in memory" $ do
      (h, readState) <- fakeIndexedTranscript
      e <- mkEntryRecord 1
      let conv = [Message User [CbText "hi"]]
      itwRecordAndAck h (IndexedTranscriptWrite conv e)
      (msgs, _entries) <- readState
      length msgs `shouldBe` 1
      length _entries `shouldBe` 1

    it "itwIsAlive returns True for a healthy daemon" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        e <- mkEntryRecord 1
        withIndexedTranscript dir $ \h -> do
          itwRecordAndAck h (IndexedTranscriptWrite [Message User [CbText "x"]] e)
          alive <- itwIsAlive h
          alive `shouldBe` True

    it "itwIsAlive returns True for fakeIndexedTranscript" $ do
      (h, _) <- fakeIndexedTranscript
      alive <- itwIsAlive h
      alive `shouldBe` True

    it "TranscriptError is an Exception" $ do
      let e = TranscriptError "test error" Nothing
      result <- try (evaluate (e :: TranscriptError) >> throwIO e) :: IO (Either SomeException ())
      case result of
        Left ex -> case fromException ex :: Maybe TranscriptError of
          Just (TranscriptError msg _) -> msg `shouldBe` "test error"
          Nothing -> expectationFailure "exception was not a TranscriptError"
        Right _ -> expectationFailure "expected an exception but got none"

    it "itwRecordAndAck raises TranscriptError after the writer is closed" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        e <- mkEntryRecord 1
        withIndexedTranscript dir $ \h -> do
          itwRecordAndAck h (IndexedTranscriptWrite [Message User [CbText "ok"]] e)
          alive <- itwIsAlive h
          alive `shouldBe` True
          itwCloseTranscript h
          alive' <- itwIsAlive h
          alive' `shouldBe` False
          r <- try (itwRecordAndAck h (IndexedTranscriptWrite [Message User [CbText "x"]] e))
          case r of
            Left (TranscriptError msg _) -> msg `shouldSatisfy` T.isInfixOf "dead"
            Right _ -> expectationFailure "expected a TranscriptError but got none"

    it "itwLastFailure exposes the daemon's fatal cause after it dies" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        e <- mkEntryRecord 1
        let badText = TE.decodeUtf8 (BS.pack [0xe8])
        withIndexedTranscript dir $ \h -> do
          _ <- try (itwRecordAndAck h (IndexedTranscriptWrite [Message User [CbText badText]] e))
                 :: IO (Either SomeException ())
          mInner <- itwLastFailure h
          case mInner of
            Nothing -> expectationFailure "expected the daemon's fatal cause to be recorded"
            Just inner ->
              tfCause (classify Nothing inner "r") `shouldBe` CauseUnicode

    it "itwLastFailure is Nothing for a healthy writer" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        e <- mkEntryRecord 1
        withIndexedTranscript dir $ \h -> do
          itwRecordAndAck h (IndexedTranscriptWrite [Message User [CbText "ok"]] e)
          itwLastFailure h >>= \m -> m `shouldSatisfy` isNothing

    it "fakeIndexedTranscript reports no failure" $ do
      (h, _) <- fakeIndexedTranscript
      itwLastFailure h >>= \m -> m `shouldSatisfy` isNothing

    it "leaving the bracket terminates promptly when the writer died mid-turn" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        e <- mkEntryRecord 1
        let badText = TE.decodeUtf8 (BS.pack [0xe8])
        outcome <- timeout 5000000 $
          withIndexedTranscript dir $ \h -> do
            r <- try (itwRecordAndAck h (IndexedTranscriptWrite [Message User [CbText badText]] e)) :: IO (Either SomeException ())
            r `shouldSatisfy` isLeft
            alive <- itwIsAlive h
            alive `shouldBe` False
        outcome `shouldSatisfy` isJust

    it "emits a minimal envelope delta (only changed fields) on the second request" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        let sys = Just ("you are helpful" :: Text)
            tools = [] :: [ToolDefinition]
            env0 = emptyEnvelopeDelta
              { edModel = Just (ModelId "m1")
              , edSystem = Just sys
              , edTools = Just tools
              , edToolChoice = Just ToolAuto
              , edMaxTokens = Just 1024
              }
        now1 <- getCurrentTime
        let e1 = mkEntryRecordAt now1 EKRequest 1 (Just env0)
        now2 <- getCurrentTime
        let e2 = mkEntryRecordAt now2 EKRequest 2 (Just env0)
            turn1 = [Message User [CbText "q1"]]
            turn2 = turn1 <> [Message Assistant [CbText "a1"], Message User [CbText "q2"]]
        withIndexedTranscript dir $ \h -> do
          itwRecordAndAck h (IndexedTranscriptWrite turn1 e1)
          itwRecordAndAck h (IndexedTranscriptWrite turn2 e2)
        entriesContents <- BS8.readFile (dir </> "entries.jsonl")
        let entryLines = BS8.lines entriesContents
        length entryLines `shouldBe` 2
        -- The second line must NOT contain an "envelope" key (the delta was
        -- empty, so the writer omits it entirely).
        BS8.unpack (entryLines !! 1) `shouldNotContain` "\"envelope\""

    it "does not duplicate the conversation when a secret result is followed by another write" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        e1 <- mkEntryRecord 2
        e2 <- mkEntryRecord 3
        let secret = TrpText "super-secret-api-key"
            toolUse = Message Assistant
              [CbToolUse (ToolCallId "tc1") (OpName "SECRET_MANAGE") (object [])]
            resultMsg = Message User
              [CbToolResult (ToolCallId "tc1") [secret] False]
            convA = [toolUse, resultMsg]
            convB = convA <> [Message Assistant [CbText "ok"]]
        withIndexedTranscript dir $ \h -> do
          itwSetSecretOps h (Set.fromList [OpName "SECRET_MANAGE"])
          itwRecordAndAck h (IndexedTranscriptWrite convA e1)
          itwRecordAndAck h (IndexedTranscriptWrite convB e2)
        convContents <- BS8.readFile (dir </> "conversation.jsonl")
        length (BS8.lines convContents) `shouldBe` 3
        -- The secret must never appear on disk.
        BS8.unpack convContents `shouldNotContain` "super-secret-api-key"
        BS8.unpack convContents `shouldContain` "<redacted:secret>"
        BS8.unpack convContents `shouldContain` "ok"

    it "does not duplicate the conversation when itsWritten diverges from incoming" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        now1 <- getCurrentTime
        let e1 = mkEntryRecordAt now1 EKRequest 2 Nothing
            conv1 = [Message User [CbText "a"], Message Assistant [CbText "b"]]
        now2 <- getCurrentTime
        let e2 = mkEntryRecordAt now2 EKRequest 4 Nothing
            conv2 = [ Message User [CbText "a"]
                    , Message Assistant [CbText "CHANGED"]
                    , Message User [CbText "c"]
                    , Message Assistant [CbText "d"]
                    ]
        withIndexedTranscript dir $ \h -> do
          itwRecordAndAck h (IndexedTranscriptWrite conv1 e1)
          itwRecordAndAck h (IndexedTranscriptWrite conv2 e2)
        convContents <- BS8.readFile (dir </> "conversation.jsonl")
        length (BS8.lines convContents) `shouldBe` 4
        BS8.unpack convContents `shouldContain` "\"a\""
        BS8.unpack convContents `shouldContain` "\"b\""
        BS8.unpack convContents `shouldContain` "\"c\""
        BS8.unpack convContents `shouldContain` "\"d\""

  describe "completion-delivery diagnostics" $ do
    it "counts a read that misses a completion injection the writer was asked to record" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        completionEntry <- mkCompletionEntry 1
        let prior = [Message User [CbText "q1"]]
            injected = [Message User [CbText "[subagent x completed]"]]
            bulk = [bulkMessage 4000 | _ <- [1 :: Int .. 400]]
        withIndexedTranscript dir $ \h -> do
          bulkEntry <- mkEntryRecordAtAt EKHarness 400
          itwRecordAsync h (IndexedTranscriptWrite bulk bulkEntry)
          itwRecordAsync h (IndexedTranscriptWrite (prior <> injected) completionEntry)
          snapshot <- itwReadConversation h
          diag <- itwDiagnostics h
          tdInjectedTailMisses diag `shouldSatisfy` (> 0)
          any (`elem` injected) snapshot `shouldBe` False

    it "does not count a read that sees the completion injection" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        completionEntry <- mkCompletionEntry 1
        let prior = [Message User [CbText "q1"]]
            injected = [Message User [CbText "[subagent x completed]"]]
        withIndexedTranscript dir $ \h -> do
          priorEntry <- mkEntryRecordAtAt EKRequest 1
          itwRecordAndAck h (IndexedTranscriptWrite prior priorEntry)
          itwRecordAndAck h (IndexedTranscriptWrite (prior <> injected) completionEntry)
          snapshot <- itwReadConversation h
          any (`elem` injected) snapshot `shouldBe` True
          diag <- itwDiagnostics h
          tdInjectedTailMisses diag `shouldBe` 0

    it "counts a write whose conversation is shorter than the writer's" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        completionEntry <- mkCompletionEntry 2
        let prior = [Message User [CbText "q1"]]
            injected = [ Message User [CbText "[subagent a completed]"]
                       , Message User [CbText "[subagent b completed]"] ]
            callerList = prior <> [Message User [CbText "."]]
        withIndexedTranscript dir $ \h -> do
          priorEntry <- mkEntryRecordAtAt EKRequest 1
          itwRecordAndAck h (IndexedTranscriptWrite prior priorEntry)
          itwRecordAndAck h (IndexedTranscriptWrite (prior <> injected) completionEntry)
          callerEntry <- mkEntryRecordAtAt EKRequest 2
          itwRecordAndAck h (IndexedTranscriptWrite callerList callerEntry)
          diag <- itwDiagnostics h
          tdDesyncEvents diag `shouldSatisfy` (> 0)
          tdDesyncDroppedMessages diag `shouldSatisfy` (> 0)

    it "counts a write whose conversation is the same length but different content" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        completionEntry <- mkCompletionEntry 1
        let prior = [Message User [CbText "q1"]]
            injected = [Message User [CbText "[subagent a completed]"]]
            callerList = prior <> [Message User [CbText "."]]
        withIndexedTranscript dir $ \h -> do
          priorEntry <- mkEntryRecordAtAt EKRequest 1
          itwRecordAndAck h (IndexedTranscriptWrite prior priorEntry)
          itwRecordAndAck h (IndexedTranscriptWrite (prior <> injected) completionEntry)
          callerEntry <- mkEntryRecordAtAt EKRequest 2
          itwRecordAndAck h (IndexedTranscriptWrite callerList callerEntry)
          diag <- itwDiagnostics h
          tdDesyncEvents diag `shouldSatisfy` (> 0)
          tdDesyncDroppedMessages diag `shouldBe` 0

    it "does not count a desync for aligned writes" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        withIndexedTranscript dir $ \h -> do
          let conv1 = [Message User [CbText "q1"]]
              conv2 = conv1 <> [Message Assistant [CbText "a1"]]
              conv3 = conv2 <> [Message User [CbText "q2"]]
          e1 <- mkEntryRecordAtAt EKRequest 1
          e2 <- mkEntryRecordAtAt EKResponse 2
          e3 <- mkEntryRecordAtAt EKRequest 3
          itwRecordAndAck h (IndexedTranscriptWrite conv1 e1)
          itwRecordAndAck h (IndexedTranscriptWrite conv2 e2)
          itwRecordAndAck h (IndexedTranscriptWrite conv3 e3)
          diag <- itwDiagnostics h
          tdDesyncEvents diag `shouldBe` 0
          tdDesyncDroppedMessages diag `shouldBe` 0
          recorded <- itwRecordedLength h
          recorded `shouldBe` 3

    it "R4: a durable handoff is visible to the next reader, even when the writer is busy" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        completionEntry <- mkCompletionEntry 1
        let injected = [Message User [CbText "[subagent x completed]"]]
            bulk = [bulkMessage 4000 | _ <- [1 .. (400 :: Int)]]
        withIndexedTranscript dir $ \h -> do
          bulkEntry <- mkEntryRecordAtAt EKHarness (length bulk)
          itwRecordAsync h (IndexedTranscriptWrite bulk bulkEntry)
          itwRecordAndAck h (IndexedTranscriptWrite (bulk <> injected) completionEntry)
          modelContext <- itwReadConversation h
          any (`elem` injected) modelContext `shouldBe` True

    it "does not count a desync for a write that carries no conversation messages" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        withIndexedTranscript dir $ \h -> do
          let conv1 = [Message User [CbText "q1"]]
              conv2 = conv1 <> [Message Assistant [CbText "a1"]]
          e1 <- mkEntryRecordAtAt EKRequest 1
          itwRecordAndAck h (IndexedTranscriptWrite conv1 e1)
          e2 <- mkEntryRecordAtAt EKResponse 2
          itwRecordAndAck h (IndexedTranscriptWrite conv2 e2)
          e3 <- mkEntryRecordAtAt EKRequest 0
          itwRecordAndAck h (IndexedTranscriptWrite [] e3)
          diag <- itwDiagnostics h
          tdDesyncEvents diag `shouldBe` 0
          tdDesyncDroppedMessages diag `shouldBe` 0

    it "does not count a desync for a write of a different conversation" $
      withSystemTempDirectory "seal-indexed-tx" $ \dir -> do
        withIndexedTranscript dir $ \h -> do
          let conv1 = [Message User [CbText "q1"]]
              conv2 = conv1 <> [Message Assistant [CbText "a1"]]
              notice = [Message Assistant [CbText "Model set to x"]]
          e1 <- mkEntryRecordAtAt EKRequest 1
          itwRecordAndAck h (IndexedTranscriptWrite conv1 e1)
          e2 <- mkEntryRecordAtAt EKResponse 2
          itwRecordAndAck h (IndexedTranscriptWrite conv2 e2)
          e3 <- mkEntryRecordAtAt EKResponse 1
          itwRecordAndAck h (IndexedTranscriptWrite notice e3)
          diag <- itwDiagnostics h
          tdDesyncEvents diag `shouldBe` 0
          tdDesyncDroppedMessages diag `shouldBe` 0

mkEntryRecordAtAt :: EntryKind -> Int -> IO EntryRecord
mkEntryRecordAtAt kind convLen = do
  now <- getCurrentTime
  pure EntryRecord
    { erId = "r1"
    , erTimestamp = now
    , erKind = kind
    , erConvLen = convLen
    , erEnvelope = Nothing
    , erUsage = Nothing
    , erStop = Nothing
    , erDurationMs = Nothing
    , erHarness = Nothing
    , erCorrelation = Nothing
    , erMeta = Map.empty
    }
