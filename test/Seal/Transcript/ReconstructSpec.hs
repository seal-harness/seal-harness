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

-- | An 'EKHarness' entry mirroring the dispatcher's shape: convLen=0 (no
-- conversation lines added), the opcode name + input in erMeta.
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

-- | A 'EKHarness' entry for a SKILL_LOAD invocation (no approval key).
-- Used to verify 'harnessPayload' includes @op@ in the base payload even
-- when there is no approval metadata (the v1 surface for /skill load).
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

-- | A 'EKHarness' entry carrying the machine and call id the dispatcher
-- writes (issue #477), so 'harnessPayload' can be shown to surface both.
machineHarnessEntry :: Int -> EntryRecord
machineHarnessEntry convLen = (harnessEntry convLen)
  { erMeta = Map.fromList
      [ ("op", object ["name" .= String "SHELL_EXEC"])
      , ("machine", String "local")
      , ("callId", String "c1")
      ]
  }

-- | The same, but with an @approval@ key — the second construction site in
-- 'harnessPayload'. The machine must ride there too: an approved call ran
-- somewhere like any other.
approvalHarnessEntry :: Int -> EntryRecord
approvalHarnessEntry convLen = (harnessEntry convLen)
  { erMeta = Map.fromList
      [ ("op", object ["name" .= String "SHELL_EXEC"])
      , ("machine", String "local")
      , ("callId", String "c2")
      , ("approval", object ["scope" .= String "session"])
      ]
  }

-- | Whether the payload actually CARRIES the key. A @null@ value is not a
-- pass: the gateway filter keys on key presence, so an emitted
-- @"machine": null@ would look like a machine to the filter.
hasPayloadKey :: String -> TranscriptEntry -> Bool
hasPayloadKey k te = case payloadField k te of
  Nothing       -> False
  Just Null     -> False
  Just _        -> True

-- | Pull a field out of a 'TranscriptEntry' payload (assumed to be an object).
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
    -- The frontend deduplicates Tools rows independently. Reconstruct must
    -- NOT re-include the tools array in every request payload when it's
    -- unchanged from the prior request — only the first request carries
    -- the full tools array; subsequent requests omit the `tools` key so the
    -- frontend skips the Tools row for those entries.
    let conv = [ Message User [CbText "a"], Message Assistant [CbText "b"], Message User [CbText "c"] ]
        tools = [ToolDefinition (OpName "SHELL_EXEC") "run a command" Null]
        entries =
          [ reqEntry emptyEnvelopeDelta { edTools = Just tools } 1
          , respEntry 2
          , reqEntry emptyEnvelopeDelta 3  -- no delta → inherit tools
          ]
    case reconstruct conv entries of
      [e1, _, e3] -> do
        -- First request: tools present.
        payloadField "tools" e1 `shouldSatisfy` isJust
        -- Second request: tools OMITTED (unchanged from prior).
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

  -- Regression: erConvLen is ABSOLUTE (the total conversation length at that
  -- point), not a relative count of new lines. The reconstruct fold must
  -- slice @conv[start:end]@ (take (end - start) (drop start)), NOT
  -- @take end (drop start)@ — the latter takes @end@ elements after @start@,
  -- bleeding into the next turn's messages. For a response at convLen=2 with
  -- start=1, @take 2 (drop 1)@ returns 2 elements (the assistant reply AND
  -- the next user message), so the frontend renders the next user's prompt
  -- underneath the first assistant response.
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
        -- The first response must carry ONLY the first assistant message
        -- ("hi there"), not the next user message ("what is 2+2?").
        case payloadField "content" resp1 of
          Just (A.Array arr) -> do
            length arr `shouldBe` 1
            case V.toList arr of
              [blk] -> case blk of
                A.Object o | KeyMap.lookup (Key.fromText "contents") o == Just (A.String "hi there") -> pure ()
                other -> expectationFailure ("expected 'hi there' CbText block, got " ++ show other)
              other -> expectationFailure ("expected 1 element, got " ++ show other)
          other -> expectationFailure ("expected a content array, got " ++ show other)
        -- The first request carries the delta at convLen=1 with start=0:
        -- just the first user message ("hello").
        case payloadField "messages" req1 of
          Just (A.Array arr) -> length arr `shouldBe` 1
          other -> expectationFailure ("expected a messages array, got " ++ show other)
        -- The second request carries ONLY the new message added since the
        -- prior turn (start=2, end=3): the user message "what is 2+2?".
        -- The cumulative conversation history (the prior user+assistant
        -- pair) is NOT re-embedded — that's the whole point of the
        -- indexed transcript delta format. Re-embedding the full prefix at every
        -- request would be O(N²) in the conversation length (a 146-turn
        -- session would ship ~5,000 redundant message copies, turning
        -- 280KB on disk into ~18MB on the wire). The envelope still
        -- reflects the effective state at this turn, so "View raw JSON"
        -- shows what the provider was configured with; the messages
        -- array shows what was newly sent.
        case payloadField "messages" req2 of
          Just (A.Array arr) -> length arr `shouldBe` 1
          other -> expectationFailure ("expected a 1-element messages array, got " ++ show other)
      other -> expectationFailure ("expected 4 entries, got " ++ show (length other))

  -- Regression: an 'EKHarness' entry (an opcode invocation, e.g. FILE_READ)
  -- has convLen=0 and adds no conversation lines. The reconstruct fold must
  -- NOT reset the conversation cursor (start) to 0 on such an entry — doing
  -- so makes the next response entry's slice (take end (drop 0 conv)) return
  -- the ENTIRE conversation, which the frontend renders as one giant duplicate
  -- response row containing all prior user + assistant messages. The harness
  -- entry must preserve the cursor so the following response slices only its
  -- own new assistant content.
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
        -- The final response must carry only the content blocks added since
        -- the prior turn (the tool_result + the final assistant text = 2
        -- blocks), not the entire conversation. Before the fix it carried
        -- all 7 content blocks from all 6 conversation lines.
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

  -- v1 /skill load: a SKILL_LOAD EKHarness entry has no approval key.
  -- harnessPayload must still include "op" in the base payload so the
  -- frontend filter (reconEntryToFrontend) can whitelist it. Before the
  -- fix, "op" was only included in the approval branch.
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

  -- ------------------------------------------------------------------
  -- Model attribution
  -- ------------------------------------------------------------------
  --
  -- The web transcript view labels each LLM message with the model that
  -- generated it (e.g. "claude-sonnet-4-5"), not the useless constant
  -- "Assistant". The label is the frontend entry's top-level @model@
  -- field, which 'Seal.Gateway.Transcript.reconEntryToFrontend' fills
  -- from 'teModel'. Reconstruction is the only place that knows the
  -- effective envelope per turn, so it must stamp the model onto every
  -- request/response entry. A response carries the model of the request
  -- that produced it.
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
          -- The response is attributed to the model in effect at its
          -- paired request (the response entry carries no envelope).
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
      -- Opcode-invocation and compaction entries are not LLM messages;
      -- attributing them to a model would be a lie.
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

  -- ------------------------------------------------------------------
  -- Streaming reconstruction equivalence
  -- ------------------------------------------------------------------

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
        -- Write conversation file
        BS.writeFile convPath (BS8.concat (map (\m -> encodeConvLine (ConvLine m) <> "\n") conv))
        -- Build index
        _ <- buildIndex convPath idxPath
        -- Run streaming reconstruction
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
                      , harnessEntry 0    -- convLen=0, cursor preserved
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
                      , compactionEntry 2   -- compaction at convLen=2
                      , reqEntry emptyEnvelopeDelta 3
                      ]
            expected = reconstruct conv entries
        BS.writeFile convPath (BS8.concat (map (\m -> encodeConvLine (ConvLine m) <> "\n") conv))
        _ <- buildIndex convPath idxPath
        actual <- reconstructStreaming convPath idxPath entries
        actual `shouldBe` expected

    -- WU-2 regression: a harness entry that DOES add a conversation line
    -- (a skill load / setup-repo result appends an Assistant message, and
    -- records erConvLen = 1 — a DELTA). Before the fix, the streaming path
    -- read the absolute range [., erConvLen) and left `start` unadvanced,
    -- so the harness message was dropped whenever start > 0 and the
    -- following response re-read the wrong slice.
    it "honours a NON-ZERO harness delta (skill-load adds a conversation line)" $
      withSystemTempDirectory "seal-recon" $ \dir -> do
        let convPath = dir <> "/conversation.jsonl"
            idxPath  = dir <> "/conversation.idx"
            conv = [ Message User [CbText "hi"]
                   , Message Assistant [CbText "hello"]
                     -- the line a skill load appends:
                   , Message Assistant [CbText "skill body"]
                   , Message User [CbText "next"]
                   , Message Assistant [CbText "reply"]
                   ]
            entries = [ reqEntry emptyEnvelopeDelta 1
                      , respEntry 2
                      , skillLoadHarnessEntry 1   -- DELTA of 1 line
                      , reqEntry emptyEnvelopeDelta 4
                      , respEntry 5
                      ]
            expected = reconstruct conv entries
        BS.writeFile convPath (BS8.concat (map (\m -> encodeConvLine (ConvLine m) <> "\n") conv))
        _ <- buildIndex convPath idxPath
        actual <- reconstructStreaming convPath idxPath entries
        actual `shouldBe` expected
        -- The harness row must carry the anchor just after its own line.
        fmap teConvLen (listToMaybe actual)
          `shouldBe` Just (Just 1)

  -- ------------------------------------------------------------------
  -- Issue #477: the machine and the tool-call id ride on the harness
  -- payload, so the gateway can pair each with its tool call.
  -- ------------------------------------------------------------------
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
          -- The KEY must be absent, not merely null: the gateway filter keys
          -- on key presence, so an emitted "machine": null would look like a
          -- machine (and a "failure": null would look like a failure).
          hasPayloadKey "machine" te `shouldBe` False
          hasPayloadKey "callId" te `shouldBe` False
          -- and prove the key really is absent, not present-as-null
          case decode (encode (tePayload te)) :: Maybe Value of
            Just (Object o) -> do
              KeyMap.member (Key.fromString "machine") o `shouldBe` False
              KeyMap.member (Key.fromString "callId") o `shouldBe` False
            other -> expectationFailure ("expected object payload, got " ++ show other)
        other -> expectationFailure ("expected 1 entry, got " ++ show (length other))

    it "emits both on the APPROVAL branch too" $ do
      -- harnessPayload has two construction sites; the approval one lists its
      -- fields separately, so a machine added to only the base site would be
      -- dropped for every approved call.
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
