{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
module Seal.Transcript.ReconstructSpec (spec) where

import Data.Aeson (Value (..), decode, encode, object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BS8
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, listToMaybe)
import Data.Time (UTCTime (..), fromGregorian, secondsToDiffTime)
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import qualified Data.Vector as V

import Seal.Core.Types (ModelId (..), OpName (..), ToolCallId (..))
import Seal.Providers.Class
  ( ContentBlock (..), pattern Message, Role (..), ToolResultPart (..), Usage (..)
  , ToolDefinition (..) )
import Seal.TestHelpers.Arbitrary ()
import Seal.Transcript.Conv (ConvLine (..), encodeConvLine)
import Seal.Transcript.ConvIndex (buildIndex)
import Seal.Transcript.Entries
import Seal.Transcript.Reconstruct
import Seal.Transcript.Types (Direction (..), TranscriptEntry (..))

sampleTime :: UTCTime
sampleTime = UTCTime (fromGregorian 2026 7 5) (secondsToDiffTime 0)

reqEntry :: EnvelopeDelta -> Int -> EntryRecord
reqEntry d convLen = EntryRecord
  { erId = "r"
  , erTimestamp = sampleTime
  , erKind = EKRequest
  , erConvLen = convLen
  , erEnvelope = Just d
  , erUsage = Nothing
  , erStop = Nothing
  , erDurationMs = Nothing
  , erHarness = Nothing
  , erCorrelation = Nothing
  , erMeta = Map.empty
  }

respEntry :: Int -> EntryRecord
respEntry convLen = EntryRecord
  { erId = "p"
  , erTimestamp = sampleTime
  , erKind = EKResponse
  , erConvLen = convLen
  , erEnvelope = Nothing
  , erUsage = Just (Usage 1 2)
  , erStop = Nothing
  , erDurationMs = Just 10
  , erHarness = Nothing
  , erCorrelation = Nothing
  , erMeta = Map.empty
  }

compactionEntry :: Int -> EntryRecord
compactionEntry convLen = EntryRecord
  { erId = "c"
  , erTimestamp = sampleTime
  , erKind = EKCompaction
  , erConvLen = convLen
  , erEnvelope = Nothing
  , erUsage = Nothing
  , erStop = Nothing
  , erDurationMs = Nothing
  , erHarness = Nothing
  , erCorrelation = Nothing
  , erMeta = Map.empty
  }

harnessEntry :: Int -> EntryRecord
harnessEntry convLen = EntryRecord
  { erId = "h"
  , erTimestamp = sampleTime
  , erKind = EKHarness
  , erConvLen = convLen
  , erEnvelope = Nothing
  , erUsage = Nothing
  , erStop = Nothing
  , erDurationMs = Nothing
  , erHarness = Nothing
  , erCorrelation = Nothing
  , erMeta = Map.fromList [("op", object ["name" .= String "FILE_READ"])]
  }

skillLoadHarnessEntry :: Int -> EntryRecord
skillLoadHarnessEntry convLen = (harnessEntry convLen)
  { erMeta = Map.fromList
      [ ( "op"
        , object [ "name" .= String "SKILL_LOAD"
                 , "input" .= object ["id" .= String "greet"]
                 ]
        )
      ]
  }

machineHarnessEntry :: Int -> EntryRecord
machineHarnessEntry convLen = (harnessEntry convLen)
  { erMeta = Map.fromList
      [ ("op", object ["name" .= String "SHELL_EXEC"])
      , ("machine", String "local")
      , ("callId", String "c1")
      ]
  }

approvalHarnessEntry :: Int -> EntryRecord
approvalHarnessEntry convLen = (harnessEntry convLen)
  { erMeta = Map.fromList
      [ ("op", object ["name" .= String "SHELL_EXEC"])
      , ("machine", String "local")
      , ("callId", String "c2")
      , ("approval", object ["scope" .= String "session"])
      ]
  }

hasPayloadKey :: String -> TranscriptEntry -> Bool
hasPayloadKey k te = case payloadField k te of
  Nothing       -> False
  Just Null     -> False
  Just _        -> True

payloadField :: String -> TranscriptEntry -> Maybe Value
payloadField k te =
  case decode (encode (tePayload te)) :: Maybe Value of
    Just (Object o) -> KeyMap.lookup (Key.fromString k) o
    _ -> Nothing

spec :: Spec
spec = describe "Seal.Transcript.Reconstruct" $ do
  it "reconstructs a request entry with the conversation prefix + envelope" $ do
    let conv = [ Message User [CbText "hi"], Message Assistant [CbText "hello"] ]
        entries = [reqEntry emptyEnvelopeDelta 2]
    case reconstruct conv entries of
      [te] -> do
        teDirection te `shouldBe` Request
        teId te `shouldBe` "r"
        payloadField "messages" te `shouldSatisfy` isJustArray
      _ -> expectationFailure "expected exactly one reconstructed entry"

  it "reconstructs a response entry with the assistant content blocks" $ do
    let conv = [ Message User [CbText "hi"], Message Assistant [CbText "hello there"] ]
        entries = [ reqEntry emptyEnvelopeDelta 1, respEntry 2 ]
    case reconstruct conv entries of
      [_req, resp] -> do
        teDirection resp `shouldBe` Response
        payloadField "content" resp `shouldSatisfy` isJustArray
      _ -> expectationFailure "expected exactly two reconstructed entries"

  it "folds envelope deltas so a later request sees the updated model" $ do
    let conv = [ Message User [CbText "a"], Message Assistant [CbText "b"], Message User [CbText "c"] ]
        entries =
          [ reqEntry emptyEnvelopeDelta { edModel = Just (ModelId "m1") } 1
          , respEntry 2
          , reqEntry emptyEnvelopeDelta { edModel = Just (ModelId "m2") } 3
          ]
    case reconstruct conv entries of
      [e1, _, e3] -> do
        payloadField "model" e1 `shouldBe` Just (String "m1")
        payloadField "model" e3 `shouldBe` Just (String "m2")
      _ -> expectationFailure "expected exactly three reconstructed entries"

  it "omits the tools field from subsequent requests when unchanged (omit-if-unchanged)" $ do
    let conv = [ Message User [CbText "a"], Message Assistant [CbText "b"], Message User [CbText "c"] ]
        tools = [ToolDefinition (OpName "SHELL_EXEC") "run a command" Null]
        entries =
          [ reqEntry emptyEnvelopeDelta { edTools = Just tools } 1
          , respEntry 2
          , reqEntry emptyEnvelopeDelta 3
          ]
    case reconstruct conv entries of
      [e1, _, e3] -> do
        payloadField "tools" e1 `shouldSatisfy` isJust
        payloadField "tools" e3 `shouldBe` Nothing
      _ -> expectationFailure "expected exactly three reconstructed entries"

  it "includes the tools field when they change between requests" $ do
    let conv = [ Message User [CbText "a"], Message Assistant [CbText "b"], Message User [CbText "c"] ]
        tools1 = [ToolDefinition (OpName "SHELL_EXEC") "run a command" Null]
        tools2 = [ToolDefinition (OpName "FILE_READ") "read a file" Null]
        entries =
          [ reqEntry emptyEnvelopeDelta { edTools = Just tools1 } 1
          , respEntry 2
          , reqEntry emptyEnvelopeDelta { edTools = Just tools2 } 3
          ]
    case reconstruct conv entries of
      [e1, _, e3] -> do
        payloadField "tools" e1 `shouldSatisfy` isJust
        payloadField "tools" e3 `shouldSatisfy` isJust
      _ -> expectationFailure "expected exactly three reconstructed entries"

  it "compaction entries pass through as boundary markers" $
    case reconstruct [] [compactionEntry 1] of
      [te] -> do
        teDirection te `shouldBe` Request
        tePayload te `shouldBe` Null
      _ -> expectationFailure "expected exactly one reconstructed entry"

  it "reconstruction is total on empty inputs" $
    reconstruct [] [] `shouldBe` []

  it "a response entry's payload does not include the next turn's user message" $ do
    let conv =
          [ Message User [CbText "hello"]
          , Message Assistant [CbText "hi there"]
          , Message User [CbText "what is 2+2?"]
          , Message Assistant [CbText "it's 4"]
          ]
        entries =
          [ reqEntry  emptyEnvelopeDelta 1
          , respEntry 2
          , reqEntry  emptyEnvelopeDelta 3
          , respEntry 4
          ]
    case reconstruct conv entries of
      [req1, resp1, req2, _resp2] -> do
        case payloadField "content" resp1 of
          Just (A.Array arr) -> do
            length arr `shouldBe` 1
            case V.toList arr of
              [blk] -> case blk of
                A.Object o | KeyMap.lookup (Key.fromText "contents") o == Just (A.String "hi there") -> pure ()
                other -> expectationFailure ("expected 'hi there' CbText block, got " ++ show other)
              other -> expectationFailure ("expected 1 element, got " ++ show other)
          other -> expectationFailure ("expected a content array, got " ++ show other)
        case payloadField "messages" req1 of
          Just (A.Array arr) -> length arr `shouldBe` 1
          other -> expectationFailure ("expected a messages array, got " ++ show other)
        case payloadField "messages" req2 of
          Just (A.Array arr) -> length arr `shouldBe` 1
          other -> expectationFailure ("expected a 1-element messages array, got " ++ show other)
      other -> expectationFailure ("expected 4 entries, got " ++ show (length other))

  it "a harness entry with convLen=0 does not reset the conversation cursor" $ do
    let conv =
          [ Message User [CbText "hello"]
          , Message Assistant [CbText "hi there"]
          , Message User [CbText "what is 2+2?"]
          , Message Assistant [CbText "let me check", CbToolUse (ToolCallId "c0") (OpName "FILE_READ") (object ["path" .= String "/tmp/data"])]
          , Message User [CbToolResult (ToolCallId "c0") [TrpText "<redacted>"] True]
          , Message Assistant [CbText "it's 4"]
          ]
        entries =
          [ reqEntry  emptyEnvelopeDelta 1
          , respEntry 2
          , reqEntry  emptyEnvelopeDelta 3
          , respEntry 4
          , harnessEntry 0
          , respEntry 6
          ]
    case reconstruct conv entries of
      [_req1, _resp1, _req2, _resp2, _harness, resp3] -> do
        case payloadField "content" resp3 of
          Just (A.Array arr) -> length arr `shouldBe` 2
          other -> expectationFailure ("expected a 2-element content array, got " ++ show other)
      other -> expectationFailure ("expected 6 entries, got " ++ show (length other))

  it "a model-change note carries the new model and leaves the conversation cursor put" $ do
    let conv = [ Message User [CbText "hi"], Message Assistant [CbText "hello"] ]
        change = object ["provider" .= String "ollama", "model" .= String "fake:latest"]
        note = (harnessEntry 0)
          { erHarness = Just "model-change", erMeta = Map.fromList [("modelChange", change)] }
    case reconstruct conv [ reqEntry emptyEnvelopeDelta 1, note, respEntry 2 ] of
      [_, te, resp] -> do
        payloadField "modelChange" te `shouldBe` Just change
        payloadField "content" resp `shouldSatisfy` \case
          Just (A.Array arr) -> length arr == 1
          _ -> False
      other -> expectationFailure ("expected 3 entries, got " ++ show (length other))

  it "a stop note carries what was stopped and leaves the conversation cursor put" $ do
    let conv = [ Message User [CbText "hi"], Message Assistant [CbText "hello"] ]
        stopped = object ["cancelledRuns" .= (0 :: Int)]
        note = (harnessEntry 0)
          { erHarness = Just "stop", erMeta = Map.fromList [("stopNote", stopped)] }
    case reconstruct conv [ reqEntry emptyEnvelopeDelta 1, note, respEntry 2 ] of
      [_, te, resp] -> do
        payloadField "stopNote" te `shouldBe` Just stopped
        payloadField "content" resp `shouldSatisfy` \case
          Just (A.Array arr) -> length arr == 1
          _ -> False
      other -> expectationFailure ("expected 3 entries, got " ++ show (length other))

  it "harnessPayload includes op in the base payload (no approval key)" $ do
    let conv = [ Message User [CbText "load the greet skill"] ]
        entries = [ skillLoadHarnessEntry 0 ]
    case reconstruct conv entries of
      [te] -> do
        case payloadField "op" te of
          Just (Object opObj) ->
            case KeyMap.lookup (Key.fromString "name") opObj of
              Just (String n) -> n `shouldBe` "SKILL_LOAD"
              other -> expectationFailure ("expected op.name=SKILL_LOAD, got " ++ show other)
          other -> expectationFailure ("expected op object in payload, got " ++ show other)
      other -> expectationFailure ("expected 1 entry, got " ++ show (length other))

  describe "model attribution" $ do
    it "stamps the effective model onto request and response entries" $ do
      let conv = [ Message User [CbText "hi"]
                 , Message Assistant [CbText "hello"]
                 ]
          entries =
            [ reqEntry emptyEnvelopeDelta { edModel = Just (ModelId "claude-sonnet-4-5") } 1
            , respEntry 2
            ]
      case reconstruct conv entries of
        [req, resp] -> do
          teModel req `shouldBe` Just (ModelId "claude-sonnet-4-5")
          teModel resp `shouldBe` Just (ModelId "claude-sonnet-4-5")
        other -> expectationFailure ("expected 2 entries, got " ++ show (length other))

    it "follows a mid-session model change per entry" $ do
      let conv = [ Message User [CbText "a"]
                 , Message Assistant [CbText "b"]
                 , Message User [CbText "c"]
                 , Message Assistant [CbText "d"]
                 ]
          entries =
            [ reqEntry emptyEnvelopeDelta { edModel = Just (ModelId "model-one") } 1
            , respEntry 2
            , reqEntry emptyEnvelopeDelta { edModel = Just (ModelId "model-two") } 3
            , respEntry 4
            ]
      case reconstruct conv entries of
        [req1, resp1, req2, resp2] -> do
          teModel req1 `shouldBe` Just (ModelId "model-one")
          teModel resp1 `shouldBe` Just (ModelId "model-one")
          teModel req2 `shouldBe` Just (ModelId "model-two")
          teModel resp2 `shouldBe` Just (ModelId "model-two")
        other -> expectationFailure ("expected 4 entries, got " ++ show (length other))

    it "leaves harness and compaction entries without a model" $ do
      case reconstruct [] [harnessEntry 0, compactionEntry 1] of
        [h, c] -> do
          teModel h `shouldBe` Nothing
          teModel c `shouldBe` Nothing
        other -> expectationFailure ("expected 2 entries, got " ++ show (length other))

    it "does not attribute a blank model when the envelope carries none" $ do
      -- A request written with no envelope delta reconstructs against the
      -- neutral baseline, whose model is the empty string. The frontend
      -- uses this value as the message label, so an empty label must never
      -- be emitted — 'Nothing' lets it use its own fallback instead.
      let conv = [ Message User [CbText "a"]
                 , Message Assistant [CbText "b"]
                 ]
          entries = [ (reqEntry emptyEnvelopeDelta 1) { erEnvelope = Nothing }
                    , respEntry 2
                    ]
      case reconstruct conv entries of
        [req, resp] -> do
          teModel req `shouldBe` Nothing
          teModel resp `shouldBe` Nothing
        other -> expectationFailure ("expected 2 entries, got " ++ show (length other))

  describe "reconstructStreaming" $ do
    it "produces the same output as pure reconstruct for request/response pairs" $
      withSystemTempDirectory "seal-recon" $ \dir -> do
        let convPath = dir <> "/conversation.jsonl"
            idxPath  = dir <> "/conversation.idx"
            conv = [ Message User [CbText "hi"]
                   , Message Assistant [CbText "hello there"]
                   , Message User [CbText "how are you"]
                   , Message Assistant [CbText "good"]
                   ]
            entries = [ reqEntry emptyEnvelopeDelta 1
                      , respEntry 2
                      , reqEntry emptyEnvelopeDelta 3
                      , respEntry 4
                      ]
            expected = reconstruct conv entries
        BS.writeFile convPath (BS8.concat (map (\m -> encodeConvLine (ConvLine m) <> "\n") conv))
        _ <- buildIndex convPath idxPath
        actual <- reconstructStreaming convPath idxPath entries
        actual `shouldBe` expected

    it "handles harness entries with convLen=0 (preserves conversation cursor)" $
      withSystemTempDirectory "seal-recon" $ \dir -> do
        let convPath = dir <> "/conversation.jsonl"
            idxPath  = dir <> "/conversation.idx"
            conv = [ Message User [CbText "hi"]
                   , Message Assistant [CbText "hello"]
                   , Message User [CbText "run a tool"]
                   , Message Assistant [CbText "result"]
                   ]
            entries = [ reqEntry emptyEnvelopeDelta 1
                      , respEntry 2
                      , harnessEntry 0
                      , reqEntry emptyEnvelopeDelta 3
                      , respEntry 4
                      ]
            expected = reconstruct conv entries
        BS.writeFile convPath (BS8.concat (map (\m -> encodeConvLine (ConvLine m) <> "\n") conv))
        _ <- buildIndex convPath idxPath
        actual <- reconstructStreaming convPath idxPath entries
        actual `shouldBe` expected

    it "handles compaction entries (advances cursor to erConvLen)" $
      withSystemTempDirectory "seal-recon" $ \dir -> do
        let convPath = dir <> "/conversation.jsonl"
            idxPath  = dir <> "/conversation.idx"
            conv = [ Message User [CbText "a"]
                   , Message Assistant [CbText "b"]
                   , Message User [CbText "c"]
                   ]
            entries = [ reqEntry emptyEnvelopeDelta 1
                      , respEntry 2
                      , compactionEntry 2
                      , reqEntry emptyEnvelopeDelta 3
                      ]
            expected = reconstruct conv entries
        BS.writeFile convPath (BS8.concat (map (\m -> encodeConvLine (ConvLine m) <> "\n") conv))
        _ <- buildIndex convPath idxPath
        actual <- reconstructStreaming convPath idxPath entries
        actual `shouldBe` expected

    it "honours a NON-ZERO harness delta (skill-load adds a conversation line)" $
      withSystemTempDirectory "seal-recon" $ \dir -> do
        let convPath = dir <> "/conversation.jsonl"
            idxPath  = dir <> "/conversation.idx"
            conv = [ Message User [CbText "hi"]
                   , Message Assistant [CbText "hello"]
                   , Message Assistant [CbText "skill body"]
                   , Message User [CbText "next"]
                   , Message Assistant [CbText "reply"]
                   ]
            entries = [ reqEntry emptyEnvelopeDelta 1
                      , respEntry 2
                      , skillLoadHarnessEntry 1
                      , reqEntry emptyEnvelopeDelta 4
                      , respEntry 5
                      ]
            expected = reconstruct conv entries
        BS.writeFile convPath (BS8.concat (map (\m -> encodeConvLine (ConvLine m) <> "\n") conv))
        _ <- buildIndex convPath idxPath
        actual <- reconstructStreaming convPath idxPath entries
        actual `shouldBe` expected
        fmap teConvLen (listToMaybe actual)
          `shouldBe` Just (Just 1)

  describe "harnessPayload carries machine and callId" $ do

    it "emits both when erMeta has them" $ do
      let conv = [ Message User [CbText "run it"] ]
          entries = [ machineHarnessEntry 0 ]
      case reconstruct conv entries of
        [te] -> do
          payloadField "machine" te `shouldBe` Just (String "local")
          payloadField "callId" te `shouldBe` Just (String "c1")
        other -> expectationFailure ("expected 1 entry, got " ++ show (length other))

    it "omits BOTH keys entirely when erMeta has neither" $ do
      let conv = [ Message User [CbText "run it"] ]
          entries = [ harnessEntry 0 ]
      case reconstruct conv entries of
        [te] -> do
          hasPayloadKey "machine" te `shouldBe` False
          hasPayloadKey "callId" te `shouldBe` False
          case decode (encode (tePayload te)) :: Maybe Value of
            Just (Object o) -> do
              KeyMap.member (Key.fromString "machine") o `shouldBe` False
              KeyMap.member (Key.fromString "callId") o `shouldBe` False
            other -> expectationFailure ("expected object payload, got " ++ show other)
        other -> expectationFailure ("expected 1 entry, got " ++ show (length other))

    it "emits both on the APPROVAL branch too" $ do
      let conv = [ Message User [CbText "run it"] ]
          entries = [ approvalHarnessEntry 0 ]
      case reconstruct conv entries of
        [te] -> do
          payloadField "machine" te `shouldBe` Just (String "local")
          payloadField "callId" te `shouldBe` Just (String "c2")
        other -> expectationFailure ("expected 1 entry, got " ++ show (length other))

isJustArray :: Maybe Value -> Bool
isJustArray (Just (Array _)) = True
isJustArray _                = False
